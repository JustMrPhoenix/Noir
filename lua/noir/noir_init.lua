Noir = Noir or {}
Noir.DebugConvar = CreateConVar("noir_debug", "0", FCVAR_ARCHIVE, "Set debug mode of Noir lua editor", 0, 1)
Noir.DEBUG = Noir.DebugConvar:GetBool()
Noir.STORAGE_PATH = "noir/"
cvars.AddChangeCallback("noir_debug", function(cvar, old, new) Noir.DEBUG = Noir.DebugConvar:GetBool() end, "noirDebugToggle")
local reload = function(fullReload)
	if CLIENT then
		if IsValid(Noir.Editor.Frame) then Noir.Editor.Frame:Remove() end
		-- The menu-bar DermaMenus are detached from the frame, so they leak on every
		-- reload unless removed separately.
		if Noir.Editor.UI and Noir.Editor.UI.RemoveMenus then Noir.Editor.UI.RemoveMenus() end
		if IsValid(Noir.FileBrowser.Frame) then Noir.FileBrowser.Frame:Remove() end
		if IsValid(Noir.ReplFrame) then Noir.ReplFrame:Remove() end
		if IsValid(Noir.Dashboard) and IsValid(Noir.Dashboard.Frame) then Noir.Dashboard.Frame:Remove() end
		if Noir.FileSearch then
			Noir.FileSearch.CancelAll()
			if Noir.FileSearch.UI and IsValid(Noir.FileSearch.UI.Frame) then Noir.FileSearch.UI.Frame:Remove() end
		end

		if Noir.TableSearch then Noir.TableSearch.CancelAll() end

		if Noir.EntitySelector then
			Noir.EntitySelector.StopPickMode()
			Noir.EntitySelector.Close()
		end

		if fullReload then
			print("[Noir] Performing full reload, this may cause some issues " ..
				"if you have made changes to the environment or output format modules.")
			Noir = nil
		end
	end

	include("noir/noir_init.lua")
end

Noir.Reload = reload
if CLIENT then
	concommand.Add("noir_reload_cl", function(ply, cmd, args, argStr)
		if argStr ~= "full" then
			reload()
		else
			reload(true)
		end
	end, function() return {"noir_reload_cl full"} end, "Reload Noir lua editor")

	concommand.Add("noir_reload_skin", function() include("noir/client/skin.lua") end, nil, "Reload Noir skin")
else
	concommand.Add("noir_reload_sv", function(ply, cmd, args, argStr)
		if IsValid(ply) and not ply:IsSuperAdmin() then return end
		if argStr ~= "full" then
			reload()
		else
			reload(true)
		end
	end, function() return {"noir_reload_sv full"} end, "Reload Noir lua editor")
end

local function loadModule(path)
	local namesplit = path:Split("/")
	-- Any "client"/"server" segment counts, not just the immediate parent, so nested
	-- folders like client/editor/frame.lua resolve correctly.
	local state = "SH"
	if table.HasValue(namesplit, "client") then
		state = "CL"
	elseif table.HasValue(namesplit, "server") then
		if CLIENT then
			return
		end

		state = "SV"
	end

	if SERVER and state ~= "SV" then AddCSLuaFile(path) end
	if state == "CL" and SERVER then return end
	include(path)
end

function Noir.Load()
	if CLIENT and not (BRANCH ~= "dev" and BRANCH ~= "unknown") then
		print("[Noir] Please install chromium to use Noir lua editor")
		return
	end

	if CLIENT and not file.Exists(Noir.STORAGE_PATH, "DATA") then file.CreateDir(Noir.STORAGE_PATH) end
	require("luacheck")
	loadModule("logging.lua")
	loadModule("utils.lua")
	loadModule("network.lua")
	loadModule("execution.lua")
	loadModule("output_format.lua")
	loadModule("search.lua")
	loadModule("entity_create.lua")
	loadModule("environment.lua")
	loadModule("filesearch.lua")
	loadModule("filebrowse.lua")
	loadModule("tablesearch.lua")
	loadModule("entitysearch.lua")
	loadModule("entity_action.lua")
	loadModule("db.lua")
	loadModule("client/autocomplete.lua")
	loadModule("client/skin.lua")
	loadModule("client/gcompute_compat.lua")
	loadModule("client/luadev_compat.lua")
	loadModule("client/file_tree.lua")
	loadModule("client/file_browser.lua")
	loadModule("client/js_targets.lua")
	loadModule("client/monaco_panel.lua")
	loadModule("client/editor/init.lua")
	loadModule("client/editor/persistence.lua")
	loadModule("client/editor/sessions.lua")
	loadModule("client/editor/watcher.lua")
	loadModule("client/editor/console.lua")
	loadModule("client/editor/db_grid.lua")
	loadModule("client/editor/database.lua")
	loadModule("client/editor/wiki.lua")
	loadModule("client/editor/tabs.lua")
	loadModule("client/editor/menus.lua")
	loadModule("client/editor/sidebar.lua")
	loadModule("client/editor/run.lua")
	loadModule("client/editor/loading.lua")
	loadModule("client/editor/frame.lua")
	loadModule("client/repl.lua")
	loadModule("client/entity_highlight.lua")
	loadModule("client/entity_selector.lua")
	loadModule("client/panel_explorer.lua")
	loadModule("client/db_browser.lua")
	loadModule("client/dashboard.lua")
	loadModule("client/filesearch_ui.lua")
	loadModule("client/search_hud.lua")
	loadModule("client/autorun.lua")
	loadModule("ndl/load.lua")
	NDL.Load()
	Noir.Msg("Loaded!\n")
	-- Registered in a fixed order before any autorun script runs, so user tabs always
	-- land after ours.
	if CLIENT and Noir.FileSearch and Noir.FileSearch.UI then Noir.FileSearch.UI.RegisterDashboard() end
	if CLIENT and Noir.Editor then Noir.Editor.RegisterDashboard() end
	if CLIENT and Noir.Format then Noir.Format.RegisterDashboard() end
	if CLIENT and Noir.Autorun then Noir.Autorun.RegisterDashboard() end
	if CLIENT and Noir.Editor then Noir.Editor.Storage.FirstRunCheck() end
	if CLIENT and Noir.Autorun then Noir.Autorun.Initialize() end
	if CLIENT and Noir.Editor and Noir.Editor.PreloadConvar:GetBool() then Noir.Editor.Preload() end
end

if SERVER then
	AddCSLuaFile()
	for _, filename in ipairs(file.Find("lua/includes/modules/luacheck*", "GAME")) do
		AddCSLuaFile("includes/modules/" .. filename)
	end

	AddCSLuaFile("includes/modules/jit_decompiler2.lua")
end

Noir.Load()
