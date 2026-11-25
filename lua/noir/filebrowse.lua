local FileBrowse = Noir.FileBrowse or {}
Noir.FileBrowse = FileBrowse

-- Realm-agnostic file access: directory listings, reads, writes and stats that run
-- either on this client or, over a superadmin-gated `fileBrowse` channel, on the
-- server (or another client). Every entry point is callback-based so a caller can
-- treat local and remote identically -- the local path just calls back immediately.
--
-- Content crosses the wire base64-encoded: a Lua file is not guaranteed to be valid
-- UTF-8, and util.TableToJSON mangles what isn't.
FileBrowse.MaxReadSize = 4 * 1024 * 1024
-- A MaxReadSize reply is ~90 chunks staggered 0.2s apart, well past the default.
FileBrowse.Timeout = 60
-- How long a responder may spend proving which child folders are empty, so the tree
-- can hide their expanders. Partial answers are fine -- an unprobed folder just keeps
-- its expander -- so this stays a hard time cap rather than a count.
FileBrowse.ProbeBudget = 0.003
-- A single folder listing on a search path like GAME spans every mounted addon and
-- can cost more than the whole budget on its own (~4ms median, 16ms worst, measured).
-- The budget is only checked between probes, so one overrun is unavoidable -- this
-- makes sure it is never a queue of them.
FileBrowse.ProbeAbortCost = 0.002
-- Per-file date/size for a remote listing, which the browser window shows in columns.
FileBrowse.StatBudget = 0.012
-- Writes are confined to the data folder, exactly like a local save.
FileBrowse.WritablePath = "DATA"
function FileBrowse.IsRemote(realm)
	return realm ~= nil and realm ~= "self"
end

function FileBrowse.RealmLabel(realm)
	if not FileBrowse.IsRemote(realm) then return "Local" end
	if realm == "server" then return "Server" end
	if IsValid(realm) and realm.Nick then return realm:Nick() end
	return tostring(realm)
end

local function joinPath(folder, name)
	return string.Trim((folder or "") .. "/" .. name, "/")
end

-- file.Write won't make the folder, and file.CreateDir only makes the leaf.
local function ensureDir(fileName)
	local dir = string.GetPathFromFilename(fileName)
	if not dir or dir == "" then return end
	local built = ""
	for _, segment in ipairs(string.Explode("/", string.Trim(dir, "/"))) do
		if segment ~= "" then
			built = built == "" and segment or (built .. "/" .. segment)
			if not file.IsDir(built, "DATA") then file.CreateDir(built) end
		end
	end
end

-- file.Exists disagrees with file.Open on mounted content (a base lua/ file reads
-- fine but "doesn't exist"), and only the handle can be trusted. Nothing is read.
local function openSize(pathID, fileName)
	local f = file.Open(fileName, "rb", pathID)
	if not f then return nil end
	local size = f:Size()
	f:Close()
	return size
end

function FileBrowse.IsEmptyFolder(pathID, folder, showFiles)
	local files, folders = file.Find(folder .. "/*", pathID)
	if folders then
		for _, name in ipairs(folders) do
			if name ~= "/" and name ~= "." and name ~= ".." then return false end
		end
	end

	return not (showFiles and files and #files > 0)
end

-- Returns name -> isEmpty for as many of `names` as fit in `budget` seconds. Names it
-- didn't get to are simply absent.
function FileBrowse.ProbeEmpty(pathID, folder, names, showFiles, budget)
	local empty = {}
	local deadline = SysTime() + (budget or FileBrowse.ProbeBudget)
	for _, name in ipairs(names) do
		if SysTime() >= deadline then break end
		local started = SysTime()
		empty[name] = FileBrowse.IsEmptyFolder(pathID, joinPath(folder, name), showFiles)
		if SysTime() - started > FileBrowse.ProbeAbortCost then break end
	end

	return empty
end

function FileBrowse.DoList(req)
	local folder = req.folder or ""
	local wildcard = req.wildcard or "*"
	local files, folders = file.Find(string.Trim(folder .. "/" .. wildcard, "/"), req.pathID)
	files, folders = files or {}, folders or {}
	for i = #folders, 1, -1 do
		local name = folders[i]
		if name == "/" or name == "." or name == ".." then table.remove(folders, i) end
	end

	local result = {ok = true, files = files, folders = folders}
	if req.probe then result.empty = FileBrowse.ProbeEmpty(req.pathID, folder, folders, req.showFiles ~= false) end
	-- Only a remote caller asks for these: a local listing stats its own rows as it
	-- builds them, spread over frames, which a single reply can't do. Budgeted for the
	-- same reason as the emptiness probe -- a partial answer beats a server hitch.
	if req.stats then
		result.stats = {}
		local deadline = SysTime() + (req.statBudget or FileBrowse.StatBudget)
		for _, name in ipairs(files) do
			if SysTime() >= deadline then break end
			local full = joinPath(folder, name)
			result.stats[name] = {
				time = file.Time(full, req.pathID) or 0,
				size = openSize(req.pathID, full) or 0
			}
		end
	end

	return result
end

function FileBrowse.DoRead(req)
	local f = file.Open(req.fileName, "rb", req.pathID)
	if not f then return {ok = false, error = "cannot open " .. tostring(req.fileName)} end
	local size = f:Size()
	if size > FileBrowse.MaxReadSize then
		f:Close()
		return {ok = false, error = Format("file is %s, over the %s transfer limit", string.NiceSize(size), string.NiceSize(FileBrowse.MaxReadSize))}
	end

	local content = size > 0 and f:Read(size) or ""
	f:Close()
	return {
		ok = true,
		content = util.Base64Encode(content or "", true),
		time = file.Time(req.fileName, req.pathID) or 0,
		size = size
	}
end

function FileBrowse.DoStat(req)
	local size = openSize(req.pathID, req.fileName)
	if not size then return {ok = true, exists = false} end
	return {
		ok = true,
		exists = true,
		time = file.Time(req.fileName, req.pathID) or 0,
		size = size
	}
end

function FileBrowse.DoWrite(req)
	if req.pathID ~= FileBrowse.WritablePath then
		return {ok = false, error = "can only write inside the data folder"}
	end

	local content = util.Base64Decode(req.content or "")
	if content == nil then return {ok = false, error = "malformed payload"} end
	ensureDir(req.fileName)
	file.Write(req.fileName, content)
	local size = openSize("DATA", req.fileName)
	if not size then return {ok = false, error = "write failed"} end
	return {
		ok = true,
		time = file.Time(req.fileName, "DATA") or 0,
		size = size
	}
end

FileBrowse.Modes = {
	list = FileBrowse.DoList,
	read = FileBrowse.DoRead,
	stat = FileBrowse.DoStat,
	write = FileBrowse.DoWrite
}

function FileBrowse.Handle(req)
	local handler = FileBrowse.Modes[req.mode or ""]
	if not handler then return {ok = false, error = "unknown mode " .. tostring(req.mode)} end
	local ok, result = pcall(handler, req)
	if not ok then return {ok = false, error = tostring(result)} end
	return result
end

-- No SERVER guard: browsing a specific client's files is legitimate, and the open is
-- superadmin-gated by the network layer like every other channel.
Noir.Network.ChannelHandlers["fileBrowse"] = {
	open = function(_, channelId, data)
		local req = util.JSONToTable(data.string) or {}
		Noir.Network.SendOnChannel(channelId, "result", util.TableToJSON(FileBrowse.Handle(req)))
	end
}

if not CLIENT then return end

-- `realm` is "self", "server", or a Player. Remote failures come back as a normal
-- {ok = false, error = ...} result rather than an exception, so every caller renders
-- them the same way whichever realm it asked.
function FileBrowse.Send(realm, req, onResult)
	if not FileBrowse.IsRemote(realm) then
		onResult(FileBrowse.Handle(req))
		return
	end

	if not Noir.Network.IsAvailable() then
		onResult({ok = false, error = Noir.Network.NoRemoteError})
		return
	end

	return Noir.Network.Request("fileBrowse", realm, util.TableToJSON(req), function(reply)
		onResult(util.JSONToTable(reply) or {ok = false, error = "malformed reply from target"})
	end, {timeout = FileBrowse.Timeout, onFail = function(reason) onResult({ok = false, error = reason}) end})
end

function FileBrowse.List(realm, pathID, folder, wildcard, showFiles, onResult)
	return FileBrowse.Send(realm, {
		mode = "list",
		pathID = pathID,
		folder = folder or "",
		wildcard = wildcard or "*",
		showFiles = showFiles,
		probe = true
	}, onResult)
end

-- Hands back the decoded contents on `result.content`, so callers never see base64.
function FileBrowse.Read(realm, pathID, fileName, onResult)
	return FileBrowse.Send(realm, {mode = "read", pathID = pathID, fileName = fileName}, function(result)
		if result.ok then result.content = util.Base64Decode(result.content or "") or "" end
		onResult(result)
	end)
end

function FileBrowse.Stat(realm, pathID, fileName, onResult)
	return FileBrowse.Send(realm, {mode = "stat", pathID = pathID, fileName = fileName}, onResult)
end

function FileBrowse.Write(realm, pathID, fileName, content, onResult)
	return FileBrowse.Send(realm, {
		mode = "write",
		pathID = pathID,
		fileName = fileName,
		content = util.Base64Encode(content or "", true)
	}, onResult)
end
