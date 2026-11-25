local FileSearch = Noir.FileSearch or {}
Noir.FileSearch = FileSearch

-- Reload-safety: tear down jobs and the driver hook from a previous load before the
-- functions below are redefined.
if FileSearch.CancelAll then FileSearch.CancelAll() end

-- "Find in Files": grep a string across every Lua file, locally and on the remote
-- server. file.Find does NOT recurse, so directories are walked manually with an
-- explicit stack inside a coroutine.
--
-- Each search runs discovery then scanning, rather than grepping as it walks, so the
-- file count is known up front and the progress bar can be determinate. Concurrent
-- searches all share one Think hook on a per-job per-frame budget.

FileSearch.DEFAULTS = {
	frameBudget = 0.008, -- seconds of work per frame, per job
	maxDepth = 32, -- guard against symlink loops / pathological trees
	maxResults = 5000, -- cap on matched lines
	maxFileSize = 2 * 1024 * 1024, -- skip files larger than this
	maxPreviewLen = 400
}

FileSearch.RemoteTimeout = 300

FileSearch.Jobs = FileSearch.Jobs or {} -- array of live jobs (this realm)
FileSearch.JobCounter = FileSearch.JobCounter or 0
FileSearch.ServerJobs = FileSearch.ServerJobs or {} -- server: requestId -> job

local HOOK_ID = "NoirFileSearchDriver"

-- `fileName` stays relative to the pathID root, including the "lua/" prefix under
-- GAME, so Editor.OpenFile can resolve it through Utils.FixFilePath.
function FileSearch.MakeResult(pathID, fileName, line, lineText, realm, previewLen)
	return {
		pathID = pathID,
		fileName = fileName,
		line = line,
		preview = string.sub((lineText or ""):gsub("\r$", ""), 1, previewLen or FileSearch.DEFAULTS.maxPreviewLen),
		realm = realm
	}
end

local function joinPath(dir, sub)
	if dir == "" then return sub end
	return dir .. "/" .. sub
end

local function grepFile(job, fileName)
	job.scanned = job.scanned + 1
	local f = file.Open(fileName, "rb", job.pathID)
	if not f then return end
	local size = f:Size()
	if size > job.maxFileSize then
		f:Close()
		return
	end

	local content = f:Read(size) or ""
	f:Close()
	if content == "" then return end
	-- A NUL byte is a reliable enough binary heuristic.
	if string.find(content, "\0", 1, true) then return end

	local needle = job.caseInsensitive and job.queryLower or job.query
	local lines = string.Explode("\n", content)
	for i = 1, #lines do
		local line = lines[i]
		local hay = job.caseInsensitive and line:lower() or line
		if string.find(hay, needle, 1, true) then
			local result = FileSearch.MakeResult(job.pathID, fileName, i, line, job.realm, job.maxPreviewLen)
			job.results[#job.results + 1] = result
			job.matched = job.matched + 1
			if job.onResult then job.onResult(job, result) end
			if job.matched >= job.maxResults then return end
		end
	end
end

local function searchCoroutine(job)
	-- Phase 1: discovery.
	job.phase = "discovering"
	while #job.stack > 0 do
		if job.cancelled then return end
		local node = table.remove(job.stack)
		job.dirsVisited = job.dirsVisited + 1
		job.currentDir = node.dir
		if node.depth <= job.maxDepth then
			local files = file.Find(joinPath(node.dir, job.glob), job.pathID) or {}
			local _, dirs = file.Find(joinPath(node.dir, "*"), job.pathID)
			for _, d in ipairs(dirs or {}) do
				job.stack[#job.stack + 1] = {dir = joinPath(node.dir, d), depth = node.depth + 1}
			end

			for _, fn in ipairs(files) do
				job.fileQueue[#job.fileQueue + 1] = joinPath(node.dir, fn)
			end
		end

		coroutine.yield()
	end

	-- Phase 2: scanning, with a known total so progress is real.
	job.total = #job.fileQueue
	job.phase = "scanning"
	for i = 1, job.total do
		if job.cancelled then return end
		job.fileIndex = i
		grepFile(job, job.fileQueue[i])
		if job.matched >= job.maxResults then return end
		coroutine.yield()
	end
end

-- Returns (fraction 0..1, indeterminate bool); only scanning is determinate.
function FileSearch.JobProgress(job)
	if job.phase == "scanning" and job.total and job.total > 0 then
		return job.fileIndex / job.total, false
	end

	if job.phase == "done" then return 1, false end
	return 0, true
end

function FileSearch.DriveJob(job)
	local start = SysTime()
	while job.running and coroutine.status(job.co) ~= "dead" do
		local ok, err = coroutine.resume(job.co)
		if not ok then
			Noir.Error("FileSearch worker error: ", tostring(err), "\n")
			FileSearch.Finish(job, false)
			return
		end

		if SysTime() - start > job.frameBudget then break end
	end

	if job.onProgress then job.onProgress(job) end
	if coroutine.status(job.co) == "dead" then FileSearch.Finish(job, true) end
end

local function driveAll()
	local jobs = FileSearch.Jobs
	-- Reverse so Finish() removing the current job doesn't skip its neighbour.
	for i = #jobs, 1, -1 do
		local job = jobs[i]
		if job and job.running then FileSearch.DriveJob(job) end
	end
end

function FileSearch.StartDriver()
	hook.Add("Think", HOOK_ID, driveAll)
end

function FileSearch.StopDriver()
	hook.Remove("Think", HOOK_ID)
end

local function removeJob(job)
	for i = #FileSearch.Jobs, 1, -1 do
		if FileSearch.Jobs[i] == job then
			table.remove(FileSearch.Jobs, i)
			break
		end
	end

	if #FileSearch.Jobs == 0 then FileSearch.StopDriver() end
end

-- opts: query, caseInsensitive, rootDir, glob, pathID, realm, frameBudget, maxDepth,
-- maxResults, maxFileSize, maxPreviewLen, onProgress(job), onResult(job, result),
-- onDone(job, completed).
function FileSearch.Start(opts)
	if not opts.query or opts.query == "" then
		Noir.Error("FileSearch: empty query\n")
		return
	end

	local d = FileSearch.DEFAULTS
	FileSearch.JobCounter = FileSearch.JobCounter + 1
	local job = {
		id = FileSearch.JobCounter,
		query = opts.query,
		queryLower = string.lower(opts.query),
		caseInsensitive = opts.caseInsensitive ~= false,
		rootDir = opts.rootDir or "",
		glob = opts.glob or "*.lua",
		pathID = opts.pathID or "GAME",
		realm = opts.realm or "local",
		frameBudget = opts.frameBudget or d.frameBudget,
		maxDepth = opts.maxDepth or d.maxDepth,
		maxResults = opts.maxResults or d.maxResults,
		maxFileSize = opts.maxFileSize or d.maxFileSize,
		maxPreviewLen = opts.maxPreviewLen or d.maxPreviewLen,
		onProgress = opts.onProgress,
		onResult = opts.onResult,
		onDone = opts.onDone,
		phase = "discovering",
		stack = {{dir = opts.rootDir or "", depth = 0}},
		fileQueue = {},
		fileIndex = 0,
		total = 0,
		results = {},
		scanned = 0,
		matched = 0,
		dirsVisited = 0,
		currentDir = "",
		running = true,
		cancelled = false
	}

	job.co = coroutine.create(function() searchCoroutine(job) end)
	FileSearch.Jobs[#FileSearch.Jobs + 1] = job
	if #FileSearch.Jobs == 1 then FileSearch.StartDriver() end
	return job
end

function FileSearch.Finish(job, completed)
	if job.finished then return end
	job.finished = true
	job.running = false
	job.phase = "done"
	removeJob(job)
	if job.onDone then job.onDone(job, completed) end
end

-- Does NOT fire onDone, since the caller initiated this.
function FileSearch.CancelJob(job)
	if not job then return end
	job.cancelled = true
	job.running = false
	job.finished = true
	removeJob(job)
end

function FileSearch.CancelAll()
	for _, job in ipairs(FileSearch.Jobs) do
		job.cancelled = true
		job.running = false
		job.finished = true
	end

	FileSearch.Jobs = {}
	FileSearch.ServerJobs = {}
	FileSearch.StopDriver()
end

-- A remote search runs the worker on the server with the CLIENT's performance
-- settings, shipping results back on the same channel. The open is superadmin-gated.
Noir.Network.ChannelHandlers["fileSearch"] = {
	open = function(sender, channelId, data)
		if not SERVER then return end
		local req = util.JSONToTable(data.string) or {}
		local job = FileSearch.Start({
			query = req.query,
			caseInsensitive = req.caseInsensitive,
			rootDir = req.rootDir,
			glob = req.glob,
			pathID = req.pathID,
			frameBudget = req.frameBudget,
			maxDepth = req.maxDepth,
			maxResults = req.maxResults,
			maxFileSize = req.maxFileSize,
			maxPreviewLen = req.maxPreviewLen,
			realm = "server",
			onDone = function(doneJob, completed)
				FileSearch.ServerJobs[channelId] = nil
				local payload = util.TableToJSON({
					results = doneJob.results,
					completed = completed,
					scanned = doneJob.scanned,
					matched = doneJob.matched
				})

				Noir.Network.SendOnChannel(channelId, "result", payload)
			end
		})

		if job then FileSearch.ServerJobs[channelId] = job end
	end,
	-- The client either got its results or disconnected; either way, abort the job.
	close = function(channelId)
		if not SERVER then return end
		local job = FileSearch.ServerJobs[channelId]
		if job then
			FileSearch.CancelJob(job)
			FileSearch.ServerJobs[channelId] = nil
		end
	end
}

-- Calls ctx.OnRemoteResults{results, completed, scanned, matched} when the server
-- replies. Returns the request id, for FileSearch.SendCancel / IsRequestPending.
function FileSearch.SendRemote(opts, ctx)
	-- No fallback runtime can grep the server's files, so report and bail rather than
	-- open a channel that can't be sent.
	if not Noir.Network.CanReach("server", "Find in Files (server)") then return end
	local payload = util.TableToJSON({
		query = opts.query,
		caseInsensitive = opts.caseInsensitive,
		rootDir = opts.rootDir,
		glob = opts.glob,
		pathID = opts.pathID,
		frameBudget = opts.frameBudget,
		maxDepth = opts.maxDepth,
		maxResults = opts.maxResults,
		maxFileSize = opts.maxFileSize,
		maxPreviewLen = opts.maxPreviewLen
	})

	-- A grep of every Lua file on a loaded server far outruns the default request
	-- timeout, and only the final reply lands, so this is the whole search's budget.
	return Noir.Network.Request("fileSearch", "server", payload, function(reply)
		if ctx.OnRemoteResults then ctx.OnRemoteResults(util.JSONToTable(reply) or {}) end
	end, {timeout = FileSearch.RemoteTimeout, onFail = function(reason)
		if ctx.OnRemoteResults then ctx.OnRemoteResults({results = {}, completed = false, error = reason}) end
	end})
end

-- The close relays to the server, whose close handler cancels the running job.
function FileSearch.SendCancel(requestId)
	Noir.Network.CancelRequest(requestId)
end
