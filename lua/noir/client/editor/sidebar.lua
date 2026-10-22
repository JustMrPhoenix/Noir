local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.Sidebar = Editor.Sidebar or {}

-- Each view contributes an activity-bar icon and lazily builds its content into the
-- shared sidebar container. The Explorer is registered at the bottom of this file.
-- A view def has these fields:
--   title    string  - shown in the sidebar header
--   icon     string  - activity-bar icon (Material path)
--   tooltip  string  - activity-bar button tooltip (defaults to title)
--   build    function(container) -> Panel  - called once, the first time it is shown
--   actions  table   - optional header buttons, each {icon, tooltip, onClick}
--   onShow   function(panel)  - optional, called whenever the view is revealed
--   onHide   function(panel)  - optional, called when the view is hidden (switched
--                              away from, or the sidebar collapsed)
--   popout   function  - optional; if set, right-clicking the activity-bar icon
--                        offers "Open in Window" which calls it (a standalone copy
--                        of the view, independent of the embedded sidebar instance)
Editor.Sidebar.Views = Editor.Sidebar.Views or {}
Editor.Sidebar.ViewOrder = Editor.Sidebar.ViewOrder or {}
function Editor.Sidebar.RegisterView(id, def)
	def.id = id
	local existing = Editor.Sidebar.Views[id]
	if existing then
		-- Re-registration on a script reload; drop the stale panel so it's rebuilt.
		if IsValid(existing.panel) then existing.panel:Remove() end
	else
		table.insert(Editor.Sidebar.ViewOrder, id)
	end

	Editor.Sidebar.Views[id] = def
	-- Reload case again: the frame already exists, so refresh the bar and rebuild this
	-- view's content if it's the active one.
	if IsValid(Editor.Sidebar.ActivityBar) then
		Editor.Sidebar.RebuildActivityBar()
		if Editor.Sidebar.ActiveView == id then Editor.Sidebar.ActivateView(id, true) end
	end
end

-- A view can be hidden from the activity bar (VS Code's right-click menu). The hidden
-- set lives in the config so a bar the user pruned stays pruned across sessions.
function Editor.Sidebar.HiddenViews()
	if not Editor.Config then return {} end
	Editor.Config.hiddenSidebarViews = Editor.Config.hiddenSidebarViews or {}
	return Editor.Config.hiddenSidebarViews
end

function Editor.Sidebar.IsViewHidden(id)
	return Editor.Sidebar.HiddenViews()[id] == true
end

function Editor.Sidebar.VisibleViews()
	local out = {}
	for _, id in ipairs(Editor.Sidebar.ViewOrder) do
		if not Editor.Sidebar.IsViewHidden(id) then out[#out + 1] = id end
	end

	return out
end

-- Which view to show when the frame is (re)built: the one last active, unless it has
-- since been hidden or its module is gone. nil means every view is hidden.
function Editor.Sidebar.InitialView()
	local id = Editor.Config and Editor.Config.activeSidebarView
	if id and Editor.Sidebar.Views[id] and not Editor.Sidebar.IsViewHidden(id) then return id end
	return Editor.Sidebar.VisibleViews()[1]
end

function Editor.Sidebar.SetViewHidden(id, hidden)
	if not Editor.Sidebar.Views[id] then return end
	hidden = hidden and true or nil
	local hiddenSet = Editor.Sidebar.HiddenViews()
	if hiddenSet[id] == hidden then return end
	hiddenSet[id] = hidden
	Editor.Storage.SaveConfig()
	Editor.Sidebar.RebuildActivityBar()
	if not hidden then
		Editor.Sidebar.ActivateView(id)
		return
	end

	if Editor.Sidebar.ActiveView ~= id then return end
	-- The view that was on screen just went away: fall through to the next one, or
	-- collapse the sidebar when there is nothing left to put in it.
	local fallback = Editor.Sidebar.VisibleViews()[1]
	if fallback then
		Editor.Sidebar.ActivateView(fallback, true)
	elseif Editor.Config.sidebarVisible then
		Editor.Sidebar.Toggle()
	end
end

-- Shared by the activity-bar icons, the bar's empty space and the View menu, so the
-- checkmarks are always built against the current state rather than a cached menu.
function Editor.Sidebar.OpenActivityMenu(id)
	local menu = DermaMenu()
	menu:SetSkin("Noir")
	local def = id and Editor.Sidebar.Views[id]
	if def then
		if def.popout then
			Noir.Utils.AddMenuOption(menu, "Open in Window", function() def.popout() end, "icon16/application_get.png")
		end

		Noir.Utils.AddMenuOption(menu, Format("Hide '%s'", def.title or id), function()
			Editor.Sidebar.SetViewHidden(id, true)
		end, "icon16/cross.png")

		menu:AddSpacer():SetTall(5)
	end

	for _, viewId in ipairs(Editor.Sidebar.ViewOrder) do
		local view = Editor.Sidebar.Views[viewId]
		local hidden = Editor.Sidebar.IsViewHidden(viewId)
		local option = Noir.Utils.AddMenuOption(menu, view.title or viewId, function()
			Editor.Sidebar.SetViewHidden(viewId, not hidden)
		end)

		option:SetIsCheckable(true)
		option:SetChecked(not hidden)
	end

	menu:Open()
end

function Editor.Sidebar.RebuildActivityBar()
	local bar = Editor.Sidebar.ActivityBar
	if not IsValid(bar) then return end
	bar:Clear()
	bar:SetMouseInputEnabled(true)
	-- Right-clicking the empty space below the icons still gets at the view list, which
	-- is the only way back once every view has been hidden.
	bar.OnMousePressed = function(_, code)
		if code == MOUSE_RIGHT then Editor.Sidebar.OpenActivityMenu() end
	end

	Editor.Sidebar.ActivityButtons = {}
	for _, id in ipairs(Editor.Sidebar.VisibleViews()) do
		local def = Editor.Sidebar.Views[id]
		local btn = bar:Add("DButton")
		btn:Dock(TOP)
		btn:SetTall(44)
		btn:SetText("")
		btn:SetTooltip(def.tooltip or def.title or id)
		local icon = Material(def.icon or "icon16/bullet_white.png")
		btn.Paint = function(self, w, h)
			local active = Editor.Sidebar.ActiveView == id and Editor.Config.sidebarVisible
			if active then
				surface.SetDrawColor(0, 127, 212)
				surface.DrawRect(0, 0, 2, h)
			end

			if active or self:IsHovered() then
				surface.SetDrawColor(255, 255, 255, 18)
				surface.DrawRect(0, 0, w, h)
			end

			surface.SetDrawColor(255, 255, 255, (active or self:IsHovered()) and 255 or 150)
			surface.SetMaterial(icon)
			surface.DrawTexturedRect((w - 16) / 2, (h - 16) / 2, 16, 16)
		end

		btn.DoClick = function() Editor.Sidebar.ActivateView(id) end
		btn.DoRightClick = function() Editor.Sidebar.OpenActivityMenu(id) end

		Editor.Sidebar.ActivityButtons[id] = btn
	end
end

function Editor.Sidebar.RebuildActions(def)
	local holder = Editor.Sidebar.Actions
	if not IsValid(holder) then return end
	holder:Clear()
	local list = def and def.actions or {}
	holder:SetWide(#list * 24)
	for _, action in ipairs(list) do
		local btn = holder:Add("DButton")
		btn:Dock(RIGHT)
		btn:SetWide(24)
		btn:SetText("")
		btn:SetTooltip(action.tooltip)
		local icon = Material(action.icon)
		btn.Paint = function(self, w, h)
			surface.SetDrawColor(255, 255, 255, self:IsHovered() and 255 or 200)
			surface.SetMaterial(icon)
			surface.DrawTexturedRect((w - 16) / 2, (h - 16) / 2, 16, 16)
		end

		btn.DoClick = action.onClick
	end
end

-- `initial` is for frame setup: it suppresses the click-to-collapse toggle and
-- respects the saved visibility rather than forcing the sidebar open.
function Editor.Sidebar.ActivateView(id, initial)
	local def = Editor.Sidebar.Views[id]
	if not def then return end
	-- Asking for a hidden view by name (a keybind, the View menu) brings its icon back
	-- rather than silently doing nothing.
	if Editor.Sidebar.IsViewHidden(id) then
		Editor.Sidebar.HiddenViews()[id] = nil
		Editor.Sidebar.RebuildActivityBar()
	end

	-- Clicking the already-active icon collapses the sidebar, as VS Code does -- unless
	-- its panel is gone (a reload drops it), in which case the click should rebuild.
	if not initial and Editor.Sidebar.ActiveView == id and Editor.Config.sidebarVisible and IsValid(def.panel) then
		Editor.Sidebar.Toggle()
		return
	end

	if not IsValid(def.panel) then
		def.panel = def.build(Editor.Sidebar.Content)
		if IsValid(def.panel) then def.panel:Dock(FILL) end
	end

	local prev = Editor.Sidebar.Views[Editor.Sidebar.ActiveView]
	if prev and prev ~= def and IsValid(prev.panel) then
		prev.panel:SetVisible(false)
		if prev.onHide then prev.onHide(prev.panel) end
	end
	Editor.Sidebar.ActiveView = id
	if IsValid(def.panel) then def.panel:SetVisible(true) end
	if IsValid(Editor.Sidebar.HeaderLabel) then Editor.Sidebar.HeaderLabel:SetText(def.title or id) end
	Editor.Sidebar.RebuildActions(def)
	Editor.Config.activeSidebarView = id
	if not initial and not Editor.Config.sidebarVisible then
		Editor.Config.sidebarVisible = true
		Editor.Sidebar.Panel:SetVisible(true)
		if IsValid(Editor.Sidebar.Resizer) then Editor.Sidebar.Resizer:SetVisible(true) end
		Editor.Frame:InvalidateLayout()
	end

	Editor.Storage.SaveConfig()
	if def.onShow and Editor.Config.sidebarVisible then def.onShow(def.panel) end
end

-- A reload drops the active view's panel (RegisterView removes the stale one) while the
-- frame itself survives hidden, and the initial build only runs during frame
-- construction -- so reopening the editor would show an empty sidebar. Editor.Show
-- calls this to close that gap.
function Editor.Sidebar.EnsureActiveView()
	local id = Editor.Sidebar.ActiveView or Editor.Config.activeSidebarView
	if not id or Editor.Sidebar.IsViewHidden(id) then id = Editor.Sidebar.InitialView() end
	local def = id and Editor.Sidebar.Views[id]
	if not def or IsValid(def.panel) then return end
	Editor.Sidebar.ActivateView(id, true)
end

function Editor.Sidebar.Toggle()
	if not IsValid(Editor.Sidebar.Panel) then return end
	Editor.Config.sidebarVisible = Editor.Config.sidebarVisible == false
	Editor.Sidebar.Panel:SetVisible(Editor.Config.sidebarVisible)
	if IsValid(Editor.Sidebar.Resizer) then Editor.Sidebar.Resizer:SetVisible(Editor.Config.sidebarVisible) end
	Editor.Storage.SaveConfig()
	-- Reopening onto a view that was hidden while the sidebar was collapsed would show
	-- an empty panel; fall through to whatever is still on the bar.
	local active = Editor.Sidebar.ActiveView
	if Editor.Config.sidebarVisible and (not active or Editor.Sidebar.IsViewHidden(active)) then
		local fallback = Editor.Sidebar.InitialView()
		if fallback then
			Editor.Sidebar.ActivateView(fallback, true)
			Editor.Frame:InvalidateLayout()
			return
		end
	end

	local def = Editor.Sidebar.Views[active]
	if Editor.Config.sidebarVisible then
		if def and def.onShow then def.onShow(def.panel) end
	elseif def and def.onHide then
		def.onHide(def.panel)
	end

	Editor.Frame:InvalidateLayout()
end

-- Two independent selectors: which filesystem (the realm bar along the bottom) and
-- which root within it (the dropdown at the top). "auto" defers to the dashboard's
-- follow-active-file / default-root settings; anything else pins the root.
Editor.Sidebar.Roots = {
	{label = "Auto (follow active file)", value = "auto"},
	{label = "data/ (DATA)", value = "DATA"},
	{label = "lua/ (LUA)", value = "LUA"},
	{label = "Game + mounted (GAME)", value = "GAME"},
	{label = "garrysmod/ only (MOD)", value = "MOD"},
	{label = "Workshop addons (WORKSHOP)", value = "WORKSHOP"},
	{label = "Third party (THIRDPARTY)", value = "THIRDPARTY"},
	{label = "download/ (DOWNLOAD)", value = "DOWNLOAD"}
}

-- The server's filesystem is read through Noir.FileBrowse, which is superadmin-gated
-- and needs Noir running on the server.
Editor.Sidebar.Realms = {
	{label = "Local files", value = "self"},
	{label = "Server files", value = "server"}
}

function Editor.Sidebar.GetRealm()
	return (Editor.Config and Editor.Config.sidebarRealm) or "self"
end

-- Paths are already normalised by Utils.FixFilePath when opened, so a session's stored
-- path maps straight onto a root. With no file, or with following disabled, fall back
-- to the configurable default root. Returns realm, path.
function Editor.Sidebar.GetRoot(session)
	-- The realm bar is authoritative, so "auto" only ever decides the root -- and it
	-- can only follow a file that actually lives on the selected realm.
	local realm = Editor.Sidebar.GetRealm()
	local pinned = Editor.Config and Editor.Config.sidebarRoot
	if pinned and pinned ~= "auto" then return realm, pinned end
	local follow, default = true, "DATA"
	if Noir.Dashboard then
		local configured = Noir.Dashboard.Get("Editor", "sidebarFollowFile")
		if configured ~= nil then follow = configured end
		default = Noir.Dashboard.Get("Editor", "sidebarDefaultPath") or default
	end

	if follow and session and session.file and session.file[1] and (session.realm or "self") == realm then
		return realm, session.file[1]
	end

	return realm, default
end

function Editor.Sidebar.RootLabel(realm, path)
	if not Noir.FileBrowse.IsRemote(realm) then return path end
	return Format("%s: %s", Noir.FileBrowse.RealmLabel(realm), path)
end

function Editor.Sidebar.SetRootPath(value)
	Editor.Config.sidebarRoot = value
	Editor.Storage.SaveConfig()
	Editor.Sidebar.NavigateToActive(true)
end

function Editor.Sidebar.SetRealm(value)
	if Editor.Sidebar.GetRealm() == value then return end
	Editor.Config.sidebarRealm = value
	Editor.Storage.SaveConfig()
	Editor.Sidebar.NavigateToActive(true)
end

-- On "auto" the dropdown names the root it resolved to, so the label still answers
-- "what am I looking at".
function Editor.Sidebar.UpdateRootCombo()
	local combo = Editor.Sidebar.RootCombo
	if IsValid(Editor.Sidebar.RealmCombo) then
		for _, realm in ipairs(Editor.Sidebar.Realms) do
			if realm.value == Editor.Sidebar.GetRealm() then Editor.Sidebar.RealmCombo:SetValue(realm.label) end
		end
	end

	if not IsValid(combo) then return end
	local pinned = (Editor.Config and Editor.Config.sidebarRoot) or "auto"
	if pinned == "auto" then
		local _, path = Editor.Sidebar.GetRoot(Editor.ActiveSession)
		combo:SetValue(Format("Auto (%s)", Editor.Sidebar.Path or path))
		return
	end

	for _, root in ipairs(Editor.Sidebar.Roots) do
		if root.value == pinned then
			combo:SetValue(root.label)
			return
		end
	end

	combo:SetValue(pinned)
end

-- Expanded folders are remembered per root AND realm, so switching between them (or
-- restarting) brings each tree back the way it was left rather than collapsed.
Editor.Sidebar.MaxStoredRoots = 10
Editor.Sidebar.MaxStoredFolders = 120
function Editor.Sidebar.StateKey(realm, path)
	return Format("%s|%s", realm or Editor.Sidebar.Realm or "self", path or Editor.Sidebar.Path or "DATA")
end

function Editor.Sidebar.ExpandedFolders(key)
	if not Editor.Config then return {}, "" end
	Editor.Config.sidebarExpanded = Editor.Config.sidebarExpanded or {}
	key = key or Editor.Sidebar.StateKey()
	local list = Editor.Config.sidebarExpanded[key]
	if not istable(list) then
		list = {}
		Editor.Config.sidebarExpanded[key] = list
	end

	return list, key
end

-- Called from the tree's OnFolderExpanded. The root node (folder "") is always open
-- and isn't worth storing.
function Editor.Sidebar.NoteExpanded(folder, expanded)
	if Editor.Sidebar.RestoringTree then return end
	folder = string.Trim(folder or "", "/")
	if folder == "" then return end
	local list, key = Editor.Sidebar.ExpandedFolders()
	if key == "" then return end
	local at = table.KeyFromValue(list, folder)
	if expanded then
		if at then return end
		table.insert(list, folder)
		-- Oldest first, so trimming drops the least recently opened.
		while #list > Editor.Sidebar.MaxStoredFolders do table.remove(list, 1) end
	else
		if not at then return end
		table.remove(list, at)
		-- A collapsed parent implies its children are no longer visible either.
		for i = #list, 1, -1 do
			if string.StartWith(list[i], folder .. "/") then table.remove(list, i) end
		end

		if #list == 0 then Editor.Config.sidebarExpanded[key] = nil end
	end

	Editor.Sidebar.TrimStoredRoots()
	Editor.Storage.SaveConfig()
end

-- Keeps config.json from accumulating an entry for every root ever visited. There is
-- no access time to sort on, so the extras it drops are arbitrary -- only the root
-- currently on screen is protected.
function Editor.Sidebar.TrimStoredRoots()
	local stored = Editor.Config and Editor.Config.sidebarExpanded
	if not istable(stored) then return end
	local keys = {}
	for k in pairs(stored) do keys[#keys + 1] = k end
	if #keys <= Editor.Sidebar.MaxStoredRoots then return end
	table.sort(keys)
	local current = Editor.Sidebar.StateKey()
	for i = 1, #keys - Editor.Sidebar.MaxStoredRoots do
		if keys[i] ~= current then stored[keys[i]] = nil end
	end
end

-- Re-opens the remembered folders after a root is (re)built. Each Expand walks from
-- the root and populates lazily, so shallow paths are already done by the time their
-- children are asked for; the guard stops the re-expansion from being recorded as
-- fresh user input.
function Editor.Sidebar.RestoreTreeState()
	local root = Editor.Sidebar.Root
	if not IsValid(root) then return end
	local list = Editor.Sidebar.ExpandedFolders()
	if #list == 0 then return end
	local token = Editor.Sidebar.RestoreToken or 0
	for _, folder in ipairs(list) do
		Noir.FileTree.Expand(root, folder, function(node, partial)
			if token ~= (Editor.Sidebar.RestoreToken or 0) then return end
			-- The folder is gone from disk; stop remembering it.
			if partial then Editor.Sidebar.NoteExpanded(folder, false) return end
			if not IsValid(node) then return end
			Editor.Sidebar.RestoringTree = true
			node:SetExpanded(true, true)
			Editor.Sidebar.RestoringTree = false
		end)
	end
end

-- Folders populate over several frames, so this walks down asynchronously; the scroll
-- itself then happens in tree.Think, once layout has settled. The token guards against
-- a newer reveal (or a root change) landing while this one is still descending.
function Editor.Sidebar.RevealFile(folder, fileName)
	local root = Editor.Sidebar.Root
	if not IsValid(root) then return end
	Editor.Sidebar.RevealToken = (Editor.Sidebar.RevealToken or 0) + 1
	local token = Editor.Sidebar.RevealToken
	Noir.FileTree.Expand(root, folder, function(node)
		if token ~= Editor.Sidebar.RevealToken then return end
		if not IsValid(node) or not IsValid(Editor.Sidebar.Tree) then return end
		local target = node
		if fileName and fileName ~= "" then
			local child = Noir.FileTree.FindChild(node, string.GetFileFromFilename(fileName))
			if IsValid(child) then
				target = child
				Editor.Sidebar.Tree:SetSelectedItem(child)
			end
		end

		Editor.Sidebar.Tree.PendingScroll = target
	end)
end

function Editor.Sidebar.Collapse()
	local root = Editor.Sidebar.Root
	if not IsValid(root) then return end
	local function collapse(node)
		for _, child in ipairs(node.ChildNodes and node.ChildNodes:GetChildren() or {}) do
			collapse(child)
			child:SetExpanded(false)
		end
	end

	collapse(root)
	root:SetExpanded(true)
	local _, key = Editor.Sidebar.ExpandedFolders()
	if key ~= "" then
		Editor.Config.sidebarExpanded[key] = nil
		Editor.Storage.SaveConfig()
	end

	if IsValid(Editor.Sidebar.Tree.VBar) then Editor.Sidebar.Tree.VBar:SetScroll(0) end
end

function Editor.Sidebar.NavigateToActive(force)
	if not IsValid(Editor.Sidebar.Tree) then return end
	if not Editor.Sidebar.Panel:IsVisible() and not force then return end
	local session = Editor.ActiveSession
	local realm, path = Editor.Sidebar.GetRoot(session)
	local folder, fileName = "", nil
	if session and session.file and session.file[1] == path and (session.realm or "self") == realm then
		fileName = session.file[2]
		folder = string.Trim(string.GetPathFromFilename(fileName) or "", "/")
	end

	-- Only on a root change, so switching between files in the same root preserves the
	-- user's manually expanded folders.
	if force or Editor.Sidebar.Path ~= path or Editor.Sidebar.Realm ~= realm or not IsValid(Editor.Sidebar.Root) then
		local label = Editor.Sidebar.RootLabel(realm, path)
		Editor.Sidebar.Path, Editor.Sidebar.Realm = path, realm
		Editor.Sidebar.Root = Noir.FileTree.SetRoot(Editor.Sidebar.Tree, {
			pathID = path,
			folder = "",
			label = label,
			realm = realm
		})

		if IsValid(Editor.Sidebar.HeaderLabel) then Editor.Sidebar.HeaderLabel:SetText(label) end
		-- Invalidates any restore still walking the tree we just threw away.
		Editor.Sidebar.RestoreToken = (Editor.Sidebar.RestoreToken or 0) + 1
		Editor.Sidebar.RestoreTreeState()
	end

	Editor.Sidebar.UpdateRootCombo()
	Editor.Sidebar.Folder = folder
	Editor.Sidebar.RevealFile(folder, fileName)
end

Editor.Sidebar.RegisterView("explorer", {
	title = "Explorer",
	icon = "icon16/folder_explore.png",
	tooltip = "Explorer",
	-- The sidebar stays a lean tree; the full browser is the pop-out.
	popout = function() Noir.FileBrowser.Open(false, Editor.Sidebar.Realm) end,
	actions = {
		{
			icon = "icon16/arrow_refresh.png",
			tooltip = "Refresh",
			onClick = function() Editor.Sidebar.NavigateToActive(true) end
		},
		{
			icon = "icon16/arrow_in.png",
			tooltip = "Collapse all folders",
			onClick = function() Editor.Sidebar.Collapse() end
		}
	},
	onShow = function() Editor.Sidebar.NavigateToActive() end,
	build = function(container)
		local panel = container:Add("DPanel")
		panel:SetPaintBackground(false)
		local rootCombo = Noir.Utils.MakeCombo(panel, Editor.Sidebar.Roots, (Editor.Config and Editor.Config.sidebarRoot) or "auto")
		rootCombo:Dock(TOP)
		rootCombo:DockMargin(4, 4, 4, 4)
		rootCombo:SetTall(20)
		rootCombo:SetSortItems(false)
		rootCombo:SetTextColor(Color(200, 200, 200))
		rootCombo.OnSelect = function(_, _, _, value)
			rootCombo.NoirValue = value
			Editor.Sidebar.SetRootPath(value)
		end

		Editor.Sidebar.RootCombo = rootCombo
		-- Docked before the tree claims FILL. A persistent bar rather than an entry in
		-- the root list: the realm is a mode you stay in, not a place you navigate to.
		local realmCombo = Noir.Utils.MakeCombo(panel, Editor.Sidebar.Realms, Editor.Sidebar.GetRealm())
		realmCombo:Dock(BOTTOM)
		realmCombo:DockMargin(4, 2, 4, 4)
		realmCombo:SetTall(20)
		realmCombo:SetSortItems(false)
		realmCombo:SetTextColor(Color(200, 200, 200))
		realmCombo:SetTooltip("Browse this client's files, or the server's (needs Noir on the server, superadmin only)")
		realmCombo.OnSelect = function(_, _, _, value)
			realmCombo.NoirValue = value
			Editor.Sidebar.SetRealm(value)
		end

		Editor.Sidebar.RealmCombo = realmCombo
		Editor.Sidebar.UpdateRootCombo()
		local tree = panel:Add("DTree")
		tree:Dock(FILL)
		tree:SetPaintBackground(false)
		Editor.Sidebar.Tree = tree
		tree.OnFolderExpanded = function(node, expanded)
			Editor.Sidebar.NoteExpanded(node:GetFolder(), expanded)
		end

		-- Deferred to Think: node positions are only valid after the layout pass that
		-- follows the frame in which the parent folders were expanded.
		tree.Think = function(self)
			local target = self.PendingScroll
			if not IsValid(target) or not IsValid(self.VBar) then return end
			self.PendingScroll = nil
			local _, ty = target:LocalToScreen(0, 0)
			local _, treeY = self:LocalToScreen(0, 0)
			self.VBar:SetScroll(self.VBar:GetScroll() + (ty - treeY) - self:GetTall() * 0.5)
		end

		tree.DoClick = function(_, node)
			local fileName = node.GetFileName and node:GetFileName()
			if fileName and fileName ~= "" then
				Editor.OpenFile(Editor.Sidebar.Path, fileName, Editor.Sidebar.Realm)
				return
			end
		end

		tree.DoRightClick = function(_, node)
			local fileName = node.GetFileName and node:GetFileName()
			if not fileName or fileName == "" then return end
			local menu = DermaMenu()
			menu:SetSkin("Noir")
			Noir.Utils.AddMenuOption(menu, "Open", function() Editor.OpenFile(Editor.Sidebar.Path, fileName, Editor.Sidebar.Realm) end, "icon16/page.png")
			Noir.Utils.AddMenuOption(menu, "Copy Path", function()
				SetClipboardText(Noir.Utils.GetFilePath(Editor.Sidebar.Path, fileName))
			end, "icon16/page_white_copy.png")
			menu:Open()
		end

		return panel
	end
})
