local Editor = Noir.Editor or {}
Noir.Editor = Editor
-- The Monaco DHTML page isn't rebuilt on a Lua-only reload, so monaco.OnReady won't
-- fire again to re-set this -- a surviving frame is still a ready one.
Editor.IsReady = (IsValid(Editor.Frame) and Editor.IsReady) or false
Editor.Sessions = Editor.Sessions or {}
Editor.SessionsByName = Editor.SessionsByName or {}
Editor.PendingOnReady = Editor.PendingOnReady or {}

-- The string values are stored on sessions and in sessions.json, so they must stay
-- stable. Console and SQL are "panel" sessions: they own a bespoke per-session panel
-- rather than a Monaco model.
Editor.SessionType = {
	Editor = "editor",
	Console = "console",
	SQL = "sql",
	Wiki = "wiki"
}

-- Each tab kind registers a def describing what it is -- icon, capabilities, content-
-- panel lifecycle -- so the rest of the editor never branches on `sessionType ==`.
-- Modelled on Editor.Sidebar.RegisterView. A def looks like:
--   Icon        function(session) -> string
--   caps        booleans, all defaulting to false:
--                 monaco    content is the shared Monaco panel, multiplexed via
--                           SetSession; false means a bespoke per-session panel
--                 file      file-backed: Save / Save As / Copy Path / Autorun apply
--                 run       participates in Editor.Run.Code
--                 rename    double-click / menu rename allowed
--                 entType   SWEP/SENT entity-type menu applies
--                 modified  close button shows the VSCode "unsaved" dot
--   Build       function(session, parent)  -- both incremental create and restore
--   Activate    function(session)
--   Deactivate  function(session)
--   Destroy     function(session)
--   SetAlpha    function(session, alpha)         optional
--   IsReady     function(session) -> bool        optional, gates the loading overlay
--   ContextMenu function(menu, session)          optional
--   CanRunOn    function(target) -> bool         optional, only meaningful with
--               caps.run. `target` is a realm string or a Player; absent means every
--               realm is allowed.
Editor.TabTypes = Editor.TabTypes or {}
Editor.TabTypes.Registry = Editor.TabTypes.Registry or {}
function Editor.TabTypes.Register(id, def)
	def.id = id
	def.caps = def.caps or {}
	Editor.TabTypes.Registry[id] = def
end

-- Drives both the run path and the greying-out of disallowed realms in the Run menu.
function Editor.TabTypes.CanRunOn(session, target)
	local def = Editor.TabTypes.Get(session)
	if not def.caps.run then return false end
	if def.CanRunOn then return def.CanRunOn(target) end
	return true
end

-- Unknown types fall back to the editor type, i.e. a plain Monaco document.
function Editor.TabTypes.Get(session)
	local id = istable(session) and (session.sessionType or Editor.SessionType.Editor) or session
	return Editor.TabTypes.Registry[id] or Editor.TabTypes.Registry[Editor.SessionType.Editor]
end

function Editor.RegisterActions(panel)
	panel:AddAction("fileNew", "File: New File", function() Editor.Session.Create() end, "Mod.CtrlCmd | Key.KeyN")
	panel:AddAction("fileOpen", "File: Open File...", function() Noir.FileBrowser.Open(true) end, "Mod.CtrlCmd | Key.KeyO")
	panel:AddAction("fileReopenClosed", "File: Reopen Closed Editor", function() Editor.Session.ReopenClosed() end, "Mod.CtrlCmd | Mod.Shift | Key.KeyT")
	panel:AddAction("fileSave", "File: Save", function() Editor.Session.Save() end, "Mod.CtrlCmd | Key.KeyS")
	panel:AddAction("fileSaveAs", "File: Save As...", function() Editor.Session.SaveAs() end, "Mod.CtrlCmd | Mod.Shift | Key.KeyS")
	panel:AddAction("sessionClose", "Close tab", function()
		if not Editor.ActiveSession then return end
		Editor.Session.CloseTab(Editor.ActiveSession.name)
	end, "Mod.CtrlCmd | Key.KeyW")

	panel:AddAction("runOnSelf", "Lua: Run on self", function() Editor.Run.Code("self") end)
	panel:AddAction("runOnServer", "Lua: Run on server", function() Editor.Run.Code("server") end)
	panel:AddAction("runOnShared", "Lua: Run on shared", function() Editor.Run.Code("shared") end)
	panel:AddAction("runOnClients", "Lua: Run on clients", function() Editor.Run.Code("clients") end)
	panel:AddAction("quickRun", "Lua: Run on last target", function() Editor.Run.Code(Editor.Run.LastTarget or "self") end, "Mod.CtrlCmd | Key.KeyE")
	panel:AddAction("cycleTabs", "Cycle tabs", function() Editor.Tab.Cycle(1) end, "Mod.CtrlCmd | Key.Tab")
	panel:AddAction("cycleTabsBack", "Cycle tabs (reverse)", function() Editor.Tab.Cycle(-1) end, "Mod.CtrlCmd | Mod.Shift | Key.Tab")
	for i = 1, 9 do
		panel:AddAction("switchToTab" .. i, "Switch to tab " .. i, function() Editor.Tab.SwitchTo(i) end, "Mod.Alt | Key.Digit" .. i)
	end

	-- Capability-guarded so it's a no-op on the Monaco editor panel, which shares this
	-- action registration.
	panel:AddAction("replSwitchJS", "Console: Switch to JavaScript", function(p)
		if p.SwitchLanguage then p:SwitchLanguage("javascript") end
	end, "Mod.CtrlCmd | Mod.Alt | Key.KeyJ")

	-- Wipes the persisted history for this console's current language, then refreshes
	-- the frontend so Up-arrow stops offering the cleared entries.
	if panel.LoadHistory then
		panel:AddAction("replClearHistory", "Console: Clear command history", function(p)
			local removed = Editor.Storage.ClearReplHistory(p.Language)
			p:LoadHistory()
			if p.SetStatus then p:SetStatus("Cleared " .. removed .. " history entries", Color(150, 100, 0), true) end
		end)
	end

	-- Only on an empty input line -- the `replInputEmpty` precondition otherwise falls
	-- through to Monaco's default Tab. Gated so plain Tab is never bound in the editor.
	if panel.CycleTarget then
		panel:AddAction("cycleReplTarget", "Console: Cycle run target",
			function(p) p:CycleTarget(1) end, "Key.Tab", "replInputEmpty")
		panel:AddAction("cycleReplTargetBack", "Console: Cycle run target (reverse)",
			function(p) p:CycleTarget(-1) end, "Mod.Shift | Key.Tab", "replInputEmpty")
	end
	panel:AddAction("newConsole", "Noir: New Console Tab", function()
		local session = Editor.Console.CreateTab()
		Editor.Tab.SetActive(session.name)
	end, "Mod.CtrlCmd | Mod.Shift | Key.Backquote")
	panel:AddAction("toggleConsole", "Noir: Toggle Console Tab", function() Editor.Console.Toggle() end, "Mod.CtrlCmd | Mod.Shift | Key.KeyC")
	panel:AddAction("toggleSidebar", "View: Toggle Sidebar", function() Editor.Sidebar.Toggle() end, "Mod.CtrlCmd | Key.KeyB")
	panel:AddAction("runAutorun", "Noir: Run Autorun Scripts", function() if Noir.Autorun then Noir.Autorun.RunAll() end end)
	panel:AddAction("openEntitySelector", "Noir: Show Entity Search", function() Editor.Sidebar.ActivateView("entitysearch") end, "Mod.CtrlCmd | Mod.Shift | Key.KeyE")
	panel:AddAction("openPanelExplorer", "Noir: Show Panel Explorer", function() Editor.Sidebar.ActivateView("panels") end, "Mod.CtrlCmd | Mod.Shift | Key.KeyU")
	panel:AddAction("openDashboard", "Noir: Open Dashboard", function() Noir.Dashboard.Show() end, "Mod.CtrlCmd | Mod.Shift | Key.KeyD")
	panel:AddAction("openFindInFiles", "Noir: Find in Files", function() Noir.FileSearch.UI.Show() end, "Mod.CtrlCmd | Mod.Shift | Key.KeyF")
	panel:AddAction("openWiki", "Noir: Open GMod Wiki", function() Editor.Wiki.Show() end)
end

function Editor.Show()
	if coh then coh.StartChat() end
	if IsValid(Editor.Frame) then
		-- Files may well have moved while the editor was closed; don't make the user
		-- wait out a poll interval to find out.
		Editor.Watch.Poll()
		Editor.Sidebar.EnsureActiveView()
		Editor.Frame:Show()
		Editor.Frame:MakePopup()
		return
	end

	Editor.UI.CreateFrame()
end

Editor.PreloadConvar = CreateConVar("noir_preload", "0", FCVAR_ARCHIVE, "Silently preload the Noir editor in the background on load to warm the Monaco page", 0, 1)

-- Build the frame hidden, purely to warm the DHTML page before the first open.
function Editor.Preload()
	if IsValid(Editor.Frame) then return end
	-- Noir.Load runs before derma has registered its controls, so building the frame
	-- now would just fail; wait for the world like the first-run greeting does.
	if not vgui.GetControlTable("DFrame") then
		hook.Add("InitPostEntity", "NoirEditorPreload", function()
			hook.Remove("InitPostEntity", "NoirEditorPreload")
			Editor.Preload()
		end)
		return
	end

	Editor.UI.CreateFrame(true)
end

cvars.AddChangeCallback("noir_preload", function(_, _, new)
	if tobool(new) then Editor.Preload() end
end, "noirPreloadToggle")

-- Called from Noir.Load(), since this module loads before dashboard.lua.
function Editor.RegisterDashboard()
	if not Noir.Dashboard then return end
	if Editor.DashboardRegistered then Noir.Dashboard.Unregister("Editor") end
	Noir.Dashboard.Register("Editor", {
		{
			key = "sidebarFollowFile",
			type = "bool",
			label = "Sidebar follows active file",
			description = "Switch the explorer root to where the active file lives (DATA / LUA / GAME) and scroll to it. When off, the explorer always shows the default root below.",
			category = "Explorer",
			default = true
		},
		{
			key = "sidebarDefaultPath",
			type = "dropdown",
			label = "Default root folder",
			description = "Root folder shown when no file is open, or when 'follows active file' is off.",
			category = "Explorer",
			default = "DATA",
			options = {
				{
					label = "Data (garrysmod/data)",
					value = "DATA"
				},
				{
					label = "Lua",
					value = "LUA"
				},
				{
					label = "Game (garrysmod)",
					value = "GAME"
				}
			}
		},
		{
			key = "saveDefaultFolder",
			type = "string",
			label = "Default save folder",
			description = "Folder the Save As dialog opens in, relative to garrysmod/data (for example \"noir/scripts\"). Leave empty to reopen wherever you last saved. Only the data folder is writable, so this is always inside it.",
			category = "Files",
			default = ""
		},
		{
			key = "watchFileChanges",
			type = "bool",
			label = "Detect external file changes",
			description = "Poll open files for edits made outside the editor. An untouched tab reloads itself; a tab with unsaved edits is flagged and asks before overwriting the newer file on save.",
			category = "Files",
			default = true
		},
		{
			key = "watchInterval",
			type = "number",
			label = "Check interval (seconds)",
			description = "How often open files are checked for external changes.",
			category = "Files",
			default = 2,
			min = 1,
			max = 60
		},
		{
			key = "wikiInEditor",
			type = "bool",
			label = "Open wiki links in the editor",
			description = "Garry's Mod wiki links -- from Monaco's hover docs, the REPL, or any other addon -- open as an editor tab instead of in the Steam browser.",
			category = "Wiki",
			default = true
		},
		{
			key = "wikiReuseTab",
			type = "bool",
			label = "Reuse the open wiki tab",
			description = "Follow a wiki link in the tab that is already open rather than adding another one. A page that is already open is always just activated.",
			category = "Wiki",
			default = true
		},
		{
			key = "wikiSourceLinks",
			type = "bool",
			label = "Open source links as local files",
			description = "A wiki \"View source\" link points into Facepunch/garrysmod on GitHub, whose paths are your own garrysmod folder. Open the file from disk at the linked line instead. Falls back to the browser when the file isn\'t there.",
			category = "Wiki",
			default = true
		},
		{
			key = "replHistoryPersist",
			type = "bool",
			label = "Remember REPL history",
			description = "Save console/REPL command history between sessions. Lua and JavaScript keep separate histories.",
			category = "REPL",
			default = true
		},
		{
			key = "replHistoryLimit",
			type = "number",
			label = "Max history entries",
			description = "How many past commands to keep per language. Oldest entries are dropped once the limit is reached.",
			category = "REPL",
			default = 100,
			min = 1,
			max = 10000
		}
	}, {
		icon = "icon16/application_side_tree.png",
		description = "Editor and file explorer settings"
	})

	local function refresh() Editor.Sidebar.NavigateToActive(true) end
	Noir.Dashboard.OnChange("Editor", "sidebarFollowFile", refresh)
	Noir.Dashboard.OnChange("Editor", "sidebarDefaultPath", refresh)
	Noir.Dashboard.OnChange("Editor", "replHistoryLimit", function() Editor.Storage.TrimReplHistory() end)
	Noir.Dashboard.OnChange("Editor", "watchInterval", function() Editor.Watch.Restart() end)
	-- The watcher's own load-time Restart ran before the dashboard existed, so it is
	-- still on the default interval.
	Editor.Watch.Restart()
	Editor.DashboardRegistered = true
end

concommand.Add("noir_clearconfig", function()
	file.Delete(Noir.STORAGE_PATH .. "config.json")
	file.Delete(Noir.STORAGE_PATH .. "sessions.json")
	file.Delete(Noir.STORAGE_PATH .. "dashboard.json")
	file.Delete(Noir.STORAGE_PATH .. "autorun.json")
	Editor.Config = nil
	Editor.Sessions = {}
	Editor.SessionsByName = {}
	Noir.Reload()
end)

concommand.Add("noir_showeditor", function(ply, cmd, args) Editor.Show() end)
function Editor.CloseEditor()
	if Noir.Editor.Frame and Noir.Editor.Frame:IsVisible() then
		Noir.Editor.Frame:Hide()
		if coh then coh.FinishChat() end
		gui.HideGameUI()
	end
end

-- OnPauseMenuShow fires on the key press *before* the menu opens, so returning false
-- suppresses it entirely with no flash. Returning nil lets it open normally.
hook.Add("OnPauseMenuShow", "NoirEditorClose", function()
	if not (Noir.Editor.Frame and Noir.Editor.Frame:IsVisible()) then return end

	-- Monaco gets first refusal so Escape clears multi-cursors and selections the way
	-- VS Code does; it calls back via OnEscapeClose once there's nothing left to clear.
	local monaco = Editor.MonacoPanel
	if IsValid(monaco) and monaco.Ready and not Editor.Session.IsPanel(Editor.ActiveSession) then
		monaco:HandleEscape()
	else
		Editor.CloseEditor()
	end

	return false
end)
