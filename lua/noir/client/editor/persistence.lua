local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.Storage = Editor.Storage or {}

-- Seeded into a fresh install as the Welcome tab. Kept standard-Lua-parseable: the
-- in-editor luacheck can't lex GLua-only operators, so those are only mentioned in
-- comments. Its one lint warning is deliberate -- it demos the squiggles.
local WELCOME_CODE = [=[-- Welcome to Noir!
-- This tab is a quick tour of the editor. Press Ctrl+E (or use the Run menu)
-- to run it on yourself -- the output lands in the Main Console tab.

----------------------------------------------------------------------
-- Syntax highlighting
----------------------------------------------------------------------
-- Full GLua highlighting: keywords, every kind of number and string,
-- and GMod's extra operators (&&, || and != highlight too).
local hexNumber = 0xC0FFEE
local exponent = 1.5e2
local escapes = "tabs\tnewlines\nquotes\""
local longString = [[Long-bracket strings
span multiple lines]]

----------------------------------------------------------------------
-- Hover documentation
----------------------------------------------------------------------
-- Hover over a GMod function to get its arguments, return values and
-- wiki documentation. Try hook.Add, timer.Simple, IsValid and :Nick().
hook.Add("Think", "noir_demo", function() end)
hook.Remove("Think", "noir_demo")

timer.Simple(0, function()
	local ply = player.GetAll()[1]
	if IsValid(ply) then
		print("Hello, " .. ply:Nick())
	end
end)

----------------------------------------------------------------------
-- Code folding
----------------------------------------------------------------------
-- Hover over the line numbers and click the arrows to collapse any
-- block -- functions, tables, ifs:
local demo = {
	settings = {
		enabled = true,
		limits = {
			min = 1,
			max = 10,
		},
	},
	describe = function(self)
		local state = self.settings.enabled and "enabled" or "disabled"
		local limits = self.settings.limits
		return string.format("demo %s (%d-%d)", state, limits.min, limits.max)
	end,
}

----------------------------------------------------------------------
-- Linting
----------------------------------------------------------------------
-- luacheck checks the code as you type: problems get squiggly underlines
-- and are listed at the bottom of the editor. The variable below is
-- unused on purpose -- hover its underline:
local unusedVariable = 42

print(demo:describe(), hexNumber + exponent, escapes, longString)]=]

function Editor.Storage.QueueSave()
	Editor.MonacoPanel.OnSessions = function(_, sessions)
		Editor.Run.UpdateCOH()
		Editor.Storage.SaveJS(sessions)
	end

	Editor.MonacoPanel:GetSessions()
end

-- Live VGUI panels and run channels, stripped from the saved copy below. Each tab
-- type rebuilds them on restore.
-- DiskStamp and friends are re-derived from the file by Editor.Watch on load.
local TRANSIENT_SESSION_FIELDS = {"TabPanel", "ReplPanel", "DBPanel", "WikiPanel", "runChannels", "DiskStamp", "DiskConflict", "DiskDeleted"}

function Editor.Storage.SaveJS(jsSessionsData)
	local sessions = table.Copy(Editor.Sessions)
	local sessionsByName = {}
	for _, v in pairs(sessions) do
		sessionsByName[v.name] = v
	end

	for _, v in pairs(jsSessionsData) do
		if sessionsByName[v.name] then
			local session = sessionsByName[v.name]
			table.Merge(session, v)
			table.Merge(Editor.SessionsByName[v.name], v)
			session.SavedCode = nil
			-- Dropped only when the file can be re-read locally on restore; a remote
			-- tab's contents exist nowhere on this machine.
			if session.file and not session.Modified and not Noir.FileBrowse.IsRemote(session.realm) then session.code = nil end
		end
	end

	for _, v in pairs(sessions) do
		for _, field in ipairs(TRANSIENT_SESSION_FIELDS) do
			v[field] = nil
		end

		-- A Player realm is an entity and can't be serialised; that tab comes back as a
		-- plain scratch buffer rather than one silently pointed at a local path.
		if v.realm ~= nil and not isstring(v.realm) then
			v.realm, v.file = nil, nil
		end
	end

	file.Write(Noir.STORAGE_PATH .. "sessions.json", util.TableToJSON(sessions, Noir.DEBUG))
end

function Editor.Storage.LoadConfig()
	local existing
	if file.Exists(Noir.STORAGE_PATH .. "config.json", "DATA") then
		existing = util.JSONToTable(file.Read(Noir.STORAGE_PATH .. "config.json") or "")
		if not istable(existing) then
			Noir.Warn("config.json is unreadable/corrupt, recreating defaults\n")
		end
	end

	if istable(existing) then
		Editor.Config = existing
	else
		Noir.Debug("config.json does not exist, creating new one")
		-- Clamped so it still fits smaller resolutions with some breathing room.
		local defaultW = math.min(1600, ScrW() - 160)
		local defaultH = math.min(900, ScrH() - 160)
		Editor.Config = {
			recentFiles = {},
			editorPosition = {math.floor((ScrW() - defaultW) / 2), math.floor((ScrH() - defaultH) / 2)},
			editorSize = {defaultW, defaultH},
			activeSession = "Welcome",
			sidebarRoot = "auto",
			sidebarRealm = "self",
			sidebarExpanded = {},
			sidebarVisible = true,
			sidebarWidth = 320,
			activeSidebarView = "explorer",
			hiddenSidebarViews = {}
		}

		if Noir.DEBUG then
			Editor.Config.recentFiles = {{"GAME", "gameinfo.txt"}, {"LUA", "includes/init.lua"}, {"DATA", Noir.STORAGE_PATH .. "config.json"}}
		end
		Editor.Storage.SaveConfig()
	end
end

function Editor.Storage.SaveConfig()
	file.Write(Noir.STORAGE_PATH .. "config.json", util.TableToJSON(Editor.Config, Noir.DEBUG))
end

-- A missing config.json means Noir has never run for this user, or noir_clearconfig
-- just wiped everything. Writing the default config immediately is what makes the
-- greeting one-shot.
function Editor.Storage.FirstRunCheck()
	if file.Exists(Noir.STORAGE_PATH .. "config.json", "DATA") then return end
	Editor.Storage.LoadConfig()
	local function greet()
		if not LocalPlayer():IsSuperAdmin() then return end
		Noir.PrintChat(
			"Looks like this is your first using Noir! Open the Lua editor with the ",
			Color(83, 187, 208), "noir_showeditor", color_white, " console command."
		)
	end

	if IsValid(LocalPlayer()) then
		-- Mid-session reset, so chat is usable right away.
		greet()
	else
		-- Noir.Load runs before the player is in-game, so a chat message sent now would
		-- never be seen. Wait for the world, plus a beat for the HUD.
		hook.Add("InitPostEntity", "NoirFirstRunGreeting", function()
			hook.Remove("InitPostEntity", "NoirFirstRunGreeting")
			timer.Simple(3, greet)
		end)
	end
end

function Editor.Storage.LoadSessions()
	local existing
	if file.Exists(Noir.STORAGE_PATH .. "sessions.json", "DATA") then
		existing = util.JSONToTable(file.Read(Noir.STORAGE_PATH .. "sessions.json") or "")
		if not istable(existing) then
			Noir.Warn("sessions.json is unreadable/corrupt, recreating defaults\n")
		end
	end

	if istable(existing) then
		Editor.Sessions = existing
	else
		Noir.Debug("sessions.json does not exist, creating new one")
		-- frame.lua's console-restore path builds the REPL panel for this session just
		-- like any other loaded from sessions.json.
		Editor.Sessions = {
			{
				name = "Main Console",
				code = "",
				sessionType = Editor.SessionType.Console,
				isMainConsole = true
			},
			{
				code = WELCOME_CODE,
				name = "Welcome"
			}
		}

		Editor.Storage.SaveSessions()
	end

	Editor.SessionsByName = {}
	for _, v in pairs(Editor.Sessions) do
		Editor.SessionsByName[v.name] = v
		if v.file and Noir.FileBrowse.IsRemote(v.realm) then
			-- Nothing to verify locally: the persisted copy stands until the tab is
			-- saved, which stats the remote first.
			v.SavedCode = v.Modified and v.SavedCode or v.code
		elseif v.file then
			if file.Exists(v.file[2], v.file[1]) then
				v.SavedCode = file.Read(v.file[2], v.file[1])
				if not v.Modified then v.code = v.SavedCode end
				Editor.Watch.Stamp(v)
			else
				v.file = nil
				v.code = "-- File does not exists anymore :c"
			end
		else
			v.SavedCode = ""
		end
	end
end

function Editor.Storage.SaveSessions()
	file.Write(Noir.STORAGE_PATH .. "sessions.json", util.TableToJSON(Editor.Sessions, Noir.DEBUG))
end

-- REPL command history, stored newest-first and kept separately per language.
local REPL_HISTORY_FILE = Noir.STORAGE_PATH .. "repl_history.json"
-- JavaScript, SQL, and Lua as the default for anything else.
local function NormalizeReplLang(language)
	if language == "javascript" then return "javascript" end
	if language == "sql" then return "sql" end
	return "glua"
end

function Editor.Storage.LoadReplHistory()
	Editor.ReplHistory = {glua = {}, javascript = {}, sql = {}}
	if not file.Exists(REPL_HISTORY_FILE, "DATA") then return end
	local data = util.JSONToTable(file.Read(REPL_HISTORY_FILE) or "")
	if not istable(data) then return end
	if istable(data.glua) then Editor.ReplHistory.glua = data.glua end
	if istable(data.javascript) then Editor.ReplHistory.javascript = data.javascript end
	if istable(data.sql) then Editor.ReplHistory.sql = data.sql end
end

function Editor.Storage.SaveReplHistory()
	file.Write(REPL_HISTORY_FILE, util.TableToJSON(Editor.ReplHistory, Noir.DEBUG))
end

-- Read live from the dashboard so limit changes apply immediately.
function Editor.Storage.GetReplHistoryLimit()
	local limit = Noir.Dashboard and Noir.Dashboard.Get("Editor", "replHistoryLimit")
	return isnumber(limit) and limit or 100
end

function Editor.Storage.GetReplHistory(language)
	return Editor.ReplHistory[NormalizeReplLang(language)] or {}
end

function Editor.Storage.AddReplHistory(language, code)
	if Noir.Dashboard and Noir.Dashboard.Get("Editor", "replHistoryPersist") == false then return end
	code = string.Trim(code or "")
	if code == "" then return end
	language = NormalizeReplLang(language)
	local hist = Editor.ReplHistory[language] or {}
	Editor.ReplHistory[language] = hist
	-- Drop any prior identical entry so the newest use floats to the top.
	for i = #hist, 1, -1 do
		if hist[i] == code then table.remove(hist, i) end
	end

	table.insert(hist, 1, code)
	local limit = Editor.Storage.GetReplHistoryLimit()
	while #hist > limit do table.remove(hist) end
	Editor.Storage.SaveReplHistory()
end

-- Omit `language` to clear every history. Returns how many entries went.
function Editor.Storage.ClearReplHistory(language)
	local removed = 0
	if language then
		language = NormalizeReplLang(language)
		local hist = Editor.ReplHistory[language]
		removed = hist and #hist or 0
		Editor.ReplHistory[language] = {}
	else
		for lang, hist in pairs(Editor.ReplHistory or {}) do
			removed = removed + #hist
			Editor.ReplHistory[lang] = {}
		end
	end

	Editor.Storage.SaveReplHistory()
	return removed
end

function Editor.Storage.TrimReplHistory()
	local limit = Editor.Storage.GetReplHistoryLimit()
	for _, hist in pairs(Editor.ReplHistory or {}) do
		while #hist > limit do table.remove(hist) end
	end

	Editor.Storage.SaveReplHistory()
end

Editor.Storage.LoadReplHistory()
