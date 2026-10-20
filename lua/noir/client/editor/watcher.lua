local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.Watch = Editor.Watch or {}

-- Watches the files behind open tabs for edits made outside the editor and follows
-- VS Code: an unmodified tab silently reloads, a modified one is flagged and the
-- conflict is raised on save instead of quietly clobbering the newer file.
Editor.Watch.DefaultInterval = 2
-- file.Time only has second resolution, so a same-second external write after a save
-- would look unchanged; the size is a cheap second opinion that catches most of it.
-- Readability is probed with file.Open rather than file.Exists, which disagrees with
-- it on mounted content (a base lua/ file reads fine but "doesn't exist"); nil means
-- really gone. Nothing is read, only the handle's size.
local function diskStamp(session)
	local path, name = session.file[1], session.file[2]
	local f = file.Open(name, "rb", path)
	if not f then return nil end
	local stamp = {
		time = file.Time(name, path) or 0,
		size = f:Size()
	}

	f:Close()
	return stamp
end

local function readFile(session)
	local f = file.Open(session.file[2], "rb", session.file[1])
	if not f then return nil end
	local size = f:Size()
	local content = size > 0 and f:Read(size) or ""
	f:Close()
	return content or ""
end

-- Remote tabs are deliberately not polled -- that would be a net round trip per tab
-- per tick -- so they get a single stat at save time instead (Editor.Watch.SaveRemote).
local function watchable(session)
	return session ~= nil and session.file ~= nil and not Editor.Session.IsPanel(session)
		and not Noir.FileBrowse.IsRemote(session.realm)
end

-- Records the file's current state as "what the editor last saw", clearing any
-- outstanding conflict. Call after every read or write the editor does itself. A
-- remote tab's stamp comes back with its read/write reply, so this only clears flags.
function Editor.Watch.Stamp(session)
	if not session then return end
	session.DiskConflict = nil
	session.DiskDeleted = nil
	if Noir.FileBrowse.IsRemote(session.realm) then return end
	session.DiskStamp = session.file and diskStamp(session) or nil
end

function Editor.Watch.Enabled()
	if not Noir.Dashboard then return true end
	return Noir.Dashboard.Get("Editor", "watchFileChanges") ~= false
end

-- True when the file on disk no longer matches the copy the editor last read or
-- wrote. Checked live at save time so a conflict isn't missed just because it landed
-- between two polls.
function Editor.Watch.HasConflict(session)
	if not watchable(session) or not session.DiskStamp then return false end
	local stamp = diskStamp(session)
	-- Deleted rather than changed: saving simply recreates it, nothing to lose.
	if not stamp then return false end
	return stamp.time ~= session.DiskStamp.time or stamp.size ~= session.DiskStamp.size
end

-- Replaces the tab's contents and resets it to clean. `stamp` is supplied when the
-- contents came over the wire, since the caller already knows the time/size.
function Editor.Watch.ApplyContent(session, code, stamp)
	session.code = code
	session.SavedCode = code
	session.Modified = false
	if IsValid(Editor.MonacoPanel) and Editor.MonacoPanel.Ready then
		Editor.MonacoPanel:SetSessionCode(session.name, code)
	end

	Editor.Watch.Stamp(session)
	if stamp then session.DiskStamp = {time = stamp.time or 0, size = stamp.size or #code} end
	Editor.Session.Update(session.name)
	Editor.Storage.QueueSave()
end

-- Pulls the file back in, discarding whatever the tab held.
function Editor.Watch.Reload(session)
	if not watchable(session) then return false end
	local code = readFile(session)
	if not code then return false end
	Editor.Watch.ApplyContent(session, code)
	return true
end

function Editor.Watch.ReloadRemote(session, onDone)
	Noir.FileBrowse.Read(session.realm, session.file[1], session.file[2], function(result)
		if not result.ok then
			Noir.Error("Cant re-read ", Noir.Utils.GetFilePath(unpack(session.file)), ": ", tostring(result.error), "\n")
			if onDone then onDone(false) end
			return
		end

		Editor.Watch.ApplyContent(session, result.content, result)
		if onDone then onDone(true) end
	end)
end

function Editor.Watch.CheckSession(session)
	local stamp = diskStamp(session)
	if not stamp then
		if session.DiskDeleted then return end
		session.DiskDeleted = true
		session.DiskStamp = nil
		Editor.Session.Update(session.name)
		Noir.Warn(Noir.Utils.GetFilePath(unpack(session.file)), " was deleted on disk\n")
		return
	end

	local prev, wasDeleted = session.DiskStamp, session.DiskDeleted
	session.DiskStamp = stamp
	session.DiskDeleted = nil
	if not wasDeleted then
		-- No baseline yet (a session restored before the watcher saw it): this poll is
		-- the baseline, not a change.
		if not prev then return end
		if prev.time == stamp.time and prev.size == stamp.size then return end
	end

	local label = Noir.Utils.GetFilePath(unpack(session.file))
	if session.Modified then
		if session.DiskConflict then return end
		session.DiskConflict = true
		Editor.Session.Update(session.name)
		Noir.Warn(label, " changed on disk and this tab has unsaved edits; saving will ask what to do\n")
		return
	end

	if Editor.Watch.Reload(session) then
		Noir.Msg("Reloaded ", Color(0, 200, 0), label, color_white, " (changed on disk)\n")
	end
end

function Editor.Watch.Poll()
	if not Editor.Watch.Enabled() then return end
	for _, session in ipairs(Editor.Sessions) do
		if watchable(session) then Editor.Watch.CheckSession(session) end
	end
end

-- Save-time gate. Returns true when it took over -- the caller must stop, since the
-- user's answer decides whether the write happens at all. `retry` re-runs the save
-- with the conflict cleared; `callback` is the save's own completion callback.
function Editor.Watch.GuardSave(session, retry, callback)
	if not Editor.Watch.Enabled() then return false end
	if not (session.DiskConflict or Editor.Watch.HasConflict(session)) then return false end
	local label = Noir.Utils.GetFilePath(unpack(session.file))
	Derma_Query(
		label .. " has changed on disk since you opened it.\nOverwrite it with this tab's contents?",
		"File changed on disk",
		"Overwrite", function()
			-- Re-baseline first, or the retried save would just re-raise this dialog.
			Editor.Watch.Stamp(session)
			retry()
		end,
		"Discard my changes", function()
			Editor.Watch.Reload(session)
			if callback then callback(false, session.name) end
		end,
		"Cancel", function() if callback then callback(false, session.name) end end
	):SetSkin("Noir")

	return true
end

-- The remote counterpart of GuardSave + the DATA write in Editor.Session.Save. One
-- stat decides whether the server's copy moved under us; the dialog wording and the
-- three outcomes match the local path exactly.
function Editor.Watch.SaveRemote(session, callback)
	local path, fileName = session.file[1], session.file[2]
	local function done(ok) if callback then callback(ok, session.name, fileName) end end
	local function write()
		Noir.FileBrowse.Write(session.realm, path, fileName, session.code, function(result)
			if not result.ok then
				Derma_Message("Could not save to the " .. Noir.FileBrowse.RealmLabel(session.realm) .. ":\n" .. tostring(result.error), "Save failed", "Ok"):SetSkin("Noir")
				done(false)
				return
			end

			session.SavedCode = session.code
			session.Modified = false
			session.DiskConflict = nil
			session.DiskStamp = {time = result.time or 0, size = result.size or #session.code}
			Editor.Session.Update(session.name)
			done(true)
		end)
	end

	if not Editor.Watch.Enabled() then
		write()
		return
	end

	local label = Format("%s %s", Noir.FileBrowse.RealmLabel(session.realm), Noir.Utils.GetFilePath(path, fileName))
	Noir.FileBrowse.Stat(session.realm, path, fileName, function(result)
		local prev = session.DiskStamp
		local moved = result.ok and result.exists and prev ~= nil
			and (result.time ~= prev.time or result.size ~= prev.size)
		if not (moved or session.DiskConflict) then
			write()
			return
		end

		Derma_Query(
			label .. " has changed since you opened it.\nOverwrite it with this tab's contents?",
			"File changed on disk",
			"Overwrite", function()
				session.DiskConflict = nil
				session.DiskStamp = {time = result.time or 0, size = result.size or 0}
				write()
			end,
			"Discard my changes", function()
				Editor.Watch.ReloadRemote(session)
				done(false)
			end,
			"Cancel", function() done(false) end
		):SetSkin("Noir")
	end)
end

function Editor.Watch.Restart()
	local interval = Noir.Dashboard and Noir.Dashboard.Get("Editor", "watchInterval")
	timer.Create("NoirEditorFileWatch", isnumber(interval) and interval or Editor.Watch.DefaultInterval, 0, Editor.Watch.Poll)
end

Editor.Watch.Restart()
