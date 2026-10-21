local PanelExplorer = Noir.PanelExplorer or {}
Noir.PanelExplorer = PanelExplorer
local HOOK_ID = "NoirPanelExplorer"
local COLORS = {
	buttonPrimary = Color(17, 73, 113),
	buttonPrimaryHover = Color(25, 100, 150),
	buttonSecondary = Color(60, 60, 60),
	buttonSecondaryHover = Color(80, 80, 80),
	text = Color(200, 200, 200),
	dim = Color(130, 130, 130),
	outline = Color(0, 170, 255),
	pick = Color(120, 220, 120),
	overlay = Color(0, 0, 0, 50)
}

-- A deep VGUI tree is pathological, not normal; these only exist so a cycle or a
-- runaway addon can't hang the walk.
PanelExplorer.MaxDepth = 32
-- A loaded client sits around 30k panels (spawn icons dominate), and a full walk of
-- that costs ~35ms, so this is a backstop against a runaway tree rather than a budget.
PanelExplorer.MaxVisited = 200000
PanelExplorer.MaxResults = 500
-- Children built per expand. A spawn-icon grid holds hundreds, and building them all
-- as tree nodes costs more than it tells anyone.
PanelExplorer.MaxChildren = 250

PanelExplorer.FindModes = {
	{label = "Any", value = "any"},
	{label = "Class", value = "class"},
	{label = "Text", value = "text"},
	{label = "Lua", value = "lua"}
}

local PLACEHOLDERS = {
	any = "class or text, e.g. DHTML, *chat*",
	class = "class name, e.g. DFrame, Noir*",
	text = "button text / frame title",
	lua = "expr -> panel, e.g. Noir.Editor.MonacoPanel.HTMLPanel"
}

local HTML_ICON = "icon16/page_white_code.png"
local FRAME_ICON = "icon16/application.png"
local PANEL_ICON = "icon16/layout.png"
local HIDDEN_ICON = "icon16/layout_delete.png"
local MORE_ICON = "icon16/bullet_black.png"

-- The registered derma class says what a panel actually is; the engine one is
-- "Panel"/"LuaEditablePanel" for nearly everything.
function PanelExplorer.ClassOf(panel)
	if not IsValid(panel) then return "(removed)" end
	local class = panel.ClassName
	if not isstring(class) or class == "" then class = panel:GetName() end
	if not isstring(class) or class == "" then class = panel:GetClassName() end
	return class or "Panel"
end

-- A frame title, a button's caption -- whatever names this panel to a human. GetText
-- is an engine method every panel answers to, so it is called defensively. Raw, since
-- a find runs this over every panel on the client; Describe does the tidying.
function PanelExplorer.RawTextOf(panel)
	if not IsValid(panel) then return end
	if isfunction(panel.GetTitle) then
		local title = panel:GetTitle()
		if isstring(title) and title ~= "" then return title end
	end

	local ok, text = pcall(panel.GetText, panel)
	if not ok or not isstring(text) or text == "" then return end
	return text
end

function PanelExplorer.TextOf(panel)
	local text = PanelExplorer.RawTextOf(panel)
	if not text then return end
	text = text:gsub("[\r\n]+", " ")
	if #text > 32 then text = text:sub(1, 29) .. "..." end
	return text
end

function PanelExplorer.Describe(panel)
	if not IsValid(panel) then return "(removed)" end
	local label = PanelExplorer.ClassOf(panel)
	local text = PanelExplorer.TextOf(panel)
	if text then label = Format("%s \"%s\"", label, text) end
	local w, h = panel:GetSize()
	return Format("%s [%dx%d]", label, w, h)
end

function PanelExplorer.PathOf(panel)
	local parts = {}
	local node, hops = panel, 0
	while IsValid(node) and hops < 16 do
		table.insert(parts, 1, PanelExplorer.ClassOf(node))
		node = node:GetParent()
		hops = hops + 1
	end

	return table.concat(parts, " > ")
end

local function iconFor(panel)
	if Noir.JSTargets.IsHTMLPanel(panel) then return HTML_ICON end
	if not panel:IsVisible() then return HIDDEN_ICON end
	if isfunction(panel.GetTitle) then return FRAME_ICON end
	return PANEL_ICON
end

-- The REPL (and a `lua` JS target) reaches a panel by the global it is parked in.
function PanelExplorer.SaveAsGlobal(panel)
	if not IsValid(panel) then return end
	return Noir.Utils.SaveAsGlobal(panel, "_NOIR_PANEL")
end

local function isAncestor(ancestor, panel)
	local node, hops = panel, 0
	while IsValid(node) and hops < PanelExplorer.MaxDepth do
		if node == ancestor then return true end
		node = node:GetParent()
		hops = hops + 1
	end

	return false
end

--
-- Highlight: drawn in PostRenderVGUI so the outline lands on top of the panel it
-- describes rather than under every panel, which is where HUDPaint would put it.
--
PanelExplorer.Highlighted = PanelExplorer.Highlighted or nil

local function drawPanelOutline(panel, color, label)
	local x, y = panel:LocalToScreen(0, 0)
	local w, h = panel:GetSize()
	surface.SetDrawColor(color.r, color.g, color.b, 40)
	surface.DrawRect(x, y, w, h)
	surface.SetDrawColor(color.r, color.g, color.b, 200 + math.sin(CurTime() * 6) * 55)
	surface.DrawOutlinedRect(x, y, w, h, 2)
	if not label then return end
	-- Above the panel, or inside it when it is flush with the top of the screen.
	local ty = y > 16 and y - 14 or y + 2
	draw.SimpleText(label, "DermaDefault", x + 2, ty, color_white, TEXT_ALIGN_LEFT, TEXT_ALIGN_TOP)
end

local function renderHighlight()
	local panel = PanelExplorer.Highlighted
	if not IsValid(panel) then
		PanelExplorer.ClearHighlight()
		return
	end

	drawPanelOutline(panel, COLORS.outline, PanelExplorer.Describe(panel))
end

function PanelExplorer.SetHighlight(panel)
	if not IsValid(panel) then return PanelExplorer.ClearHighlight() end
	PanelExplorer.Highlighted = panel
	hook.Add("PostRenderVGUI", HOOK_ID .. "_Highlight", renderHighlight)
end

function PanelExplorer.ClearHighlight()
	PanelExplorer.Highlighted = nil
	hook.Remove("PostRenderVGUI", HOOK_ID .. "_Highlight")
end

--
-- Pick mode: follow the panel under the cursor. Clicks are deliberately left alone --
-- swallowing them would mean fighting VGUI for input, and clicking to pick would also
-- press whatever is underneath -- so Enter commits and Escape cancels.
--
PanelExplorer.Picking = false

local function stopPick(cancelled)
	if not PanelExplorer.Picking then return end
	local opts = PanelExplorer.PickOptions or {}
	PanelExplorer.Picking = false
	PanelExplorer.PickOptions = nil
	PanelExplorer.Hovered = nil
	hook.Remove("Think", HOOK_ID .. "_Pick")
	hook.Remove("PostRenderVGUI", HOOK_ID .. "_PickDraw")
	if cancelled and opts.onCancel then opts.onCancel() end
end

local function pickThink()
	local opts = PanelExplorer.PickOptions or {}
	-- Self-heal when the owning panel went away mid-pick rather than running forever.
	if not IsValid(opts.owner) then return stopPick(true) end
	if input.IsKeyDown(KEY_ESCAPE) then return stopPick(true) end
	local hovered = vgui.GetHoveredPanel()
	if IsValid(hovered) and not (IsValid(opts.ignore) and isAncestor(opts.ignore, hovered)) then
		PanelExplorer.Hovered = hovered
	end

	if not input.IsKeyDown(KEY_ENTER) and not input.IsKeyDown(KEY_PAD_ENTER) then return end
	local picked = PanelExplorer.Hovered
	stopPick(false)
	if IsValid(picked) and opts.onSelect then opts.onSelect(picked) end
end

local function pickDraw()
	local w = ScrW()
	surface.SetDrawColor(COLORS.overlay)
	surface.DrawRect(0, 0, w, 44)
	draw.SimpleText(
		"Hover a panel | Enter to select | Esc to cancel", "DermaDefaultBold",
		w / 2, 14, color_white, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER
	)

	local hovered = PanelExplorer.Hovered
	if not IsValid(hovered) then return end
	draw.SimpleText(
		PanelExplorer.PathOf(hovered), "DermaDefault",
		w / 2, 32, COLORS.text, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER
	)

	drawPanelOutline(hovered, COLORS.pick, PanelExplorer.Describe(hovered))
end

-- opts: owner (self-heals when it dies), ignore (subtree to skip, i.e. the explorer
-- itself), onSelect, onCancel.
function PanelExplorer.StartPick(opts)
	stopPick(true)
	PanelExplorer.Picking = true
	PanelExplorer.PickOptions = opts or {}
	PanelExplorer.Hovered = nil
	hook.Add("Think", HOOK_ID .. "_Pick", pickThink)
	hook.Add("PostRenderVGUI", HOOK_ID .. "_PickDraw", pickDraw)
end

function PanelExplorer.StopPick()
	stopPick(true)
end

--
-- Find
--
-- Glob-ish, matching the entity search: `*` is a wildcard and the compare is a
-- case-insensitive substring. The query is prepared once and handed back as a closure
-- -- doing it per panel is what made a find over 30k panels cost 90ms.
local function makeMatcher(query)
	local wanted = string.lower(query)
	if not wanted:find("*", 1, true) then
		return function(text) return text ~= nil and string.find(string.lower(text), wanted, 1, true) ~= nil end
	end

	local pattern = string.gsub(wanted, "%*", ".*")
	return function(text) return text ~= nil and string.match(string.lower(text), pattern) ~= nil end
end

-- Depth-first over the whole VGUI tree, visiting every panel below `root`. Returns
-- the number visited, which is capped so a pathological tree can't hang the frame.
function PanelExplorer.Walk(root, visit)
	local visited = 0
	local aborted = false
	local function descend(panel, depth)
		if aborted or depth > PanelExplorer.MaxDepth then return end
		for _, child in ipairs(panel:GetChildren()) do
			if IsValid(child) then
				visited = visited + 1
				if visited > PanelExplorer.MaxVisited then
					aborted = true
					return
				end

				visit(child)
				descend(child, depth + 1)
			end
		end
	end

	descend(root, 0)
	return visited, aborted
end

-- Same contract as the entity search's Lua mode: the snippet may return a panel or a
-- collection of them.
function PanelExplorer.RunSnippet(code)
	if not code or string.Trim(code) == "" then return nil, "empty Lua snippet" end
	local ok, returns = Noir.EvalCode(code, "NoirPanelExplorer")
	if not ok then return nil, tostring(returns) end
	local found = {}
	for _, value in ipairs(returns) do
		if ispanel(value) then
			if IsValid(value) then found[#found + 1] = value end
		elseif istable(value) then
			for _, child in pairs(value) do
				if ispanel(child) and IsValid(child) then found[#found + 1] = child end
				if #found >= PanelExplorer.MaxResults then break end
			end
		end

		if #found >= PanelExplorer.MaxResults then break end
	end

	if #found == 0 then
		local first = returns[1]
		if ispanel(first) then return nil, "snippet returned an invalid panel" end
		return nil, Format("snippet did not evaluate to a panel (got %s)", type(first))
	end

	return found
end

-- Returns `results, aborted` -- aborted meaning the walk hit MaxVisited and the list
-- may be short -- or `nil, false, reason`. `visibleOnly` drops hidden panels, of which
-- a loaded client has thousands.
function PanelExplorer.Find(mode, query, visibleOnly)
	if mode == "lua" then
		local found, err = PanelExplorer.RunSnippet(query)
		if not found then return nil, false, err end
		return found, false
	end

	if not query or string.Trim(query) == "" then return nil, false, "nothing to search for" end
	local matches = makeMatcher(query)
	local results = {}
	local _, aborted = PanelExplorer.Walk(vgui.GetWorldPanel(), function(panel)
		if #results >= PanelExplorer.MaxResults then return end
		if visibleOnly and not panel:IsVisible() then return end
		local hit
		if mode == "text" then
			hit = matches(PanelExplorer.RawTextOf(panel))
		else
			hit = matches(PanelExplorer.ClassOf(panel))
			if not hit and mode ~= "class" then hit = matches(PanelExplorer.RawTextOf(panel)) end
		end

		if hit then results[#results + 1] = panel end
	end)

	if #results == 0 then return nil, aborted, aborted and "no matches (search was cut short)" or "no matches" end
	return results, aborted
end

--
-- The explorer panel, hosted in the editor sidebar and in a standalone window.
--
local function createButton(parent, text, primary)
	local btn = vgui.Create("DButton", parent)
	btn:SetSkin("Noir")
	btn:SetText(text)
	btn.BackgroundColor = primary and COLORS.buttonPrimary or COLORS.buttonSecondary
	btn.HoveredColor = primary and COLORS.buttonPrimaryHover or COLORS.buttonSecondaryHover
	return btn
end

local PANEL = {}

function PANEL:Init()
	self:SetPaintBackground(false)

	local findRow = vgui.Create("DPanel", self)
	findRow:Dock(TOP)
	findRow:SetTall(24)
	findRow:DockMargin(5, 5, 5, 0)
	findRow:SetPaintBackground(false)
	self.ModeCombo = Noir.Utils.MakeCombo(findRow, PanelExplorer.FindModes, "any")
	self.ModeCombo:Dock(LEFT)
	self.ModeCombo:SetWide(70)
	self.ModeCombo:SetTooltip("What the find box matches on. Lua evaluates an expression returning panel(s)")
	self.FindEntry = vgui.Create("DTextEntry", findRow)
	self.FindEntry:SetSkin("Noir")
	self.FindEntry:Dock(FILL)
	self.FindEntry:DockMargin(5, 0, 0, 0)
	self.FindEntry:SetPlaceholderText(PLACEHOLDERS.any)

	local optRow = vgui.Create("DPanel", self)
	optRow:Dock(TOP)
	optRow:SetTall(20)
	optRow:DockMargin(5, 4, 5, 0)
	optRow:SetPaintBackground(false)
	self.VisibleOnly = vgui.Create("DCheckBoxLabel", optRow)
	self.VisibleOnly:SetSkin("Noir")
	self.VisibleOnly:Dock(LEFT)
	self.VisibleOnly:SetWide(110)
	self.VisibleOnly:SetText("Visible only")
	self.VisibleOnly:SetTextColor(COLORS.text)
	self.VisibleOnly:SetValue(false)
	self.VisibleOnly:SetTooltip("Hide panels that aren't currently drawn")

	local btnRow = vgui.Create("DPanel", self)
	btnRow:Dock(TOP)
	btnRow:SetTall(26)
	btnRow:DockMargin(5, 5, 5, 0)
	btnRow:SetPaintBackground(false)
	local findBtn = createButton(btnRow, "Find", true)
	local browseBtn = createButton(btnRow, "Browse", false)
	browseBtn:SetTooltip("Back to the full panel tree")
	local pickBtn = createButton(btnRow, "Pick", false)
	pickBtn:SetTooltip("Pick a panel by hovering it on screen")
	local rowButtons = {findBtn, browseBtn, pickBtn}
	btnRow.PerformLayout = function(_, w, h)
		local gap, n = 4, #rowButtons
		local bw = (w - gap * (n - 1)) / n
		for i, b in ipairs(rowButtons) do
			b:SetPos((i - 1) * (bw + gap), 0)
			b:SetSize(bw, h)
		end
	end

	local bottom = vgui.Create("DPanel", self)
	bottom:Dock(BOTTOM)
	bottom:SetTall(20)
	bottom:DockMargin(5, 5, 5, 5)
	bottom:SetPaintBackground(false)
	self.StatusLabel = vgui.Create("DLabel", bottom)
	self.StatusLabel:Dock(FILL)
	self.StatusLabel:SetTextColor(COLORS.text)
	self.StatusLabel:SetText("")

	self.Tree = vgui.Create("DTree", self)
	self.Tree:SetSkin("Noir")
	self.Tree:Dock(FILL)
	self.Tree:DockMargin(5, 5, 5, 0)
	-- DTree dispatches every node click to the root's DoClick/DoRightClick; a
	-- tree.DoDoubleClick assignment would be silently dead.
	-- Selection is DTree's own doing (InternalDoClick selects before dispatching), so
	-- this only mirrors it into the highlight. DTree has no DoDoubleClick worth the
	-- name (every click lands here), so the second click inside the node's own 0.3s
	-- window is the double click, and consuming it stops the node also toggling.
	self.Tree.DoClick = function(_, node)
		self:SelectNode(node)
		local doubled = self.LastClickNode == node and (SysTime() - (self.LastClickTime or 0)) < 0.3
		self.LastClickNode, self.LastClickTime = node, SysTime()
		if not doubled then return false end
		self.LastClickNode = nil
		self:SendToConsole(node.NoirPanel)
		return true
	end

	self.Tree.DoRightClick = function(_, node)
		self:SelectNode(node)
		self:OpenMenu(node)
		return true
	end

	findBtn.DoClick = function() self:RunFind() end
	browseBtn.DoClick = function() self:Browse() end
	pickBtn.DoClick = function() self:StartPick() end
	self.FindEntry.OnEnter = function() self:RunFind() end
	self.ModeCombo.OnSelect = function(_, _, _, value)
		self.ModeCombo.NoirValue = value
		self.FindEntry:SetPlaceholderText(PLACEHOLDERS[value] or "")
	end

	self.VisibleOnly.OnChange = function() self:Refresh() end
	self:Browse()
end

function PANEL:SetStatus(text)
	if IsValid(self.StatusLabel) then self.StatusLabel:SetText(text or "") end
end

function PANEL:ClearHighlight()
	PanelExplorer.ClearHighlight()
	if IsValid(self.Tree) then self.Tree:SetSelectedItem(nil) end
end

-- The host frame (or the sidebar container) this explorer lives in, so pick mode can
-- ignore its own UI.
function PANEL:HostRoot()
	return IsValid(self.HostFrame) and self.HostFrame or self
end

function PANEL:MakeNode(parentNode, panel)
	local node = parentNode:AddNode(PanelExplorer.Describe(panel), iconFor(panel))
	node.NoirPanel = panel
	node.Label:SetTooltip(PanelExplorer.PathOf(panel))
	if not panel:IsVisible() then node.Label:SetTextColor(COLORS.dim) end
	if #panel:GetChildren() > 0 then
		-- DTree_Node:SetExpanded returns before populating when a node has no ChildNodes
		-- layout yet, so a lazy node has to be given one up front.
		node:CreateChildNodes()
		node:SetForceShowExpander(true)
	end
	-- The hook DTree_Node:SetExpanded consults before expanding. Population is
	-- synchronous, so it always reports "go ahead and expand" afterwards.
	node.PopulateChildrenAndSelf = function(n)
		if not n.NoirPopulated then self:PopulateNode(n) end
		return false
	end

	return node
end

function PANEL:PopulateNode(node)
	node.NoirPopulated = true
	local panel = node.NoirPanel
	if not IsValid(panel) then return end
	local children = {}
	for _, child in ipairs(panel:GetChildren()) do
		if IsValid(child) and not (self.VisibleOnly:GetChecked() and not child:IsVisible()) then
			children[#children + 1] = child
		end
	end

	local shown = math.min(#children, PanelExplorer.MaxChildren)
	for i = 1, shown do
		self:MakeNode(node, children[i])
	end

	if #children > shown then
		local more = node:AddNode(Format("... %d more", #children - shown), MORE_ICON)
		more.Label:SetTextColor(COLORS.dim)
	end

	if #children == 0 then node:SetForceShowExpander(false) end
end

-- The full hierarchy, lazily: a node's children are built the first time it opens.
function PANEL:Browse()
	self.Mode = "browse"
	PanelExplorer.ClearHighlight()
	self.Tree:Clear()
	local world = vgui.GetWorldPanel()
	local root = self:MakeNode(self.Tree, world)
	root:SetText("World Panel")
	root:SetExpanded(true)
	self:SetStatus(Format("%d top-level panels", #world:GetChildren()))
end

function PANEL:RunFind()
	local mode = self.ModeCombo.NoirValue or "any"
	local query = self.FindEntry:GetText()
	local results, aborted, err = PanelExplorer.Find(mode, query, self.VisibleOnly:GetChecked())
	if not results then
		self:SetStatus(err)
		return
	end

	self.Mode = "find"
	PanelExplorer.ClearHighlight()
	self.Tree:Clear()
	-- Results are flat: each keeps its own expander, so a match can still be drilled
	-- into, and its place in the tree rides along as the node's tooltip.
	local root = self.Tree:AddNode(Format("Results (%d)", #results), "icon16/magnifier.png")
	for _, panel in ipairs(results) do
		self:MakeNode(root, panel)
	end

	root:SetExpanded(true)

	local capped = ""
	if #results >= PanelExplorer.MaxResults then
		capped = Format(" (capped at %d)", PanelExplorer.MaxResults)
	elseif aborted then
		capped = " (search cut short)"
	end

	self:SetStatus(Format("%d match(es)%s", #results, capped))
end

function PANEL:Refresh()
	if self.Mode == "find" then
		self:RunFind()
	else
		self:Browse()
	end
end

function PANEL:SelectNode(node)
	if not IsValid(node) then return end
	local panel = node.NoirPanel
	if not IsValid(panel) then
		self:SetStatus("That panel no longer exists")
		return
	end

	self.Tree:SetSelectedItem(node)
	PanelExplorer.SetHighlight(panel)
	self:SetStatus(PanelExplorer.PathOf(panel))
end

function PANEL:StartPick()
	PanelExplorer.StartPick({
		owner = self,
		ignore = self:HostRoot(),
		onSelect = function(panel) self:RevealPanel(panel) end,
		onCancel = function() if IsValid(self) then self:SetStatus("Pick cancelled") end end
	})

	self:SetStatus("Hover a panel, press Enter to select")
end

-- A picked or otherwise external panel is shown as a one-entry result list, which
-- also makes it the selection the context menu acts on.
function PANEL:RevealPanel(panel)
	if not IsValid(self) or not IsValid(panel) then return end
	self.Mode = "find"
	self.Tree:Clear()
	local root = self.Tree:AddNode("Picked", "icon16/cursor.png")
	local node = self:MakeNode(root, panel)
	root:SetExpanded(true)
	self:SelectNode(node)
end

-- The panel's counterpart to the entity search's double-click: park it in a global and
-- evaluate that name in the Main Console, so the REPL has a handle on it.
function PANEL:SendToConsole(panel)
	if not IsValid(panel) then return end
	local name = PanelExplorer.SaveAsGlobal(panel)
	if not (Noir.Editor and Noir.Editor.Console and Noir.Editor.Console.Evaluate) then
		self:SetStatus(Format("Saved as %s (no console to send it to)", name))
		return
	end

	Noir.Editor.Console.Evaluate(name, "self", "Panel")
	self:SetStatus(Format("Sent to console as %s", name))
end

function PANEL:SetAsJSTarget(panel)
	local target = {kind = "panel", panel = panel, label = PanelExplorer.Describe(panel)}
	local ok, info = Noir.JSTargets.SetOnActiveTab(target)
	if not ok then
		self:SetStatus("Can't set JS target: " .. info)
		return
	end

	self:SetStatus(Format("JS target of '%s' set to %s", info, target.label))
end

function PANEL:OpenMenu(node)
	local panel = node and node.NoirPanel
	if not IsValid(panel) then return end
	local menu = DermaMenu()
	menu:SetSkin("Noir")
	local jsOption = Noir.Utils.AddMenuOption(menu, "Set as JS target", function()
		self:SetAsJSTarget(panel)
	end, HTML_ICON)

	if not Noir.JSTargets.IsHTMLPanel(panel) then
		jsOption:SetDisabled(true)
		jsOption:SetTooltip("Only an HTML panel can run JavaScript")
	end

	Noir.Utils.AddMenuOption(menu, "Send to console", function()
		self:SendToConsole(panel)
	end, "icon16/application_xp_terminal.png")

	Noir.Utils.AddMenuOption(menu, "Save as global variable", function()
		local name = PanelExplorer.SaveAsGlobal(panel)
		SetClipboardText(name)
		self:SetStatus(Format("Saved as %s (copied)", name))
	end, "icon16/tag_blue.png")

	menu:AddSpacer()
	local visible = panel:IsVisible()
	Noir.Utils.AddMenuOption(menu, visible and "Hide" or "Show", function()
		if not IsValid(panel) then return end
		panel:SetVisible(not visible)
		self:Refresh()
	end, visible and HIDDEN_ICON or "icon16/eye.png")

	Noir.Utils.AddMenuOption(menu, "Bring to front", function()
		if IsValid(panel) then panel:MoveToFront() end
	end, "icon16/arrow_up.png")

	Noir.Utils.AddMenuOption(menu, "Copy class name", function()
		SetClipboardText(PanelExplorer.ClassOf(panel))
	end, "icon16/page_copy.png")

	menu:AddSpacer()
	Noir.Utils.AddMenuOption(menu, "Remove", function()
		if not IsValid(panel) then return end
		Derma_Query(
			Format("Remove %s?\nThis cannot be undone.", PanelExplorer.Describe(panel)), "Remove panel",
			"Remove", function()
				if not IsValid(panel) then return end
				PanelExplorer.ClearHighlight()
				panel:Remove()
				if IsValid(self) then self:Refresh() end
			end,
			"Cancel", function() end
		):SetSkin("Noir")
	end, "icon16/cross.png")

	menu:Open()
end

function PANEL:OnRemove()
	PanelExplorer.ClearHighlight()
	if PanelExplorer.PickOptions and PanelExplorer.PickOptions.owner == self then PanelExplorer.StopPick() end
end

vgui.Register("NoirPanelExplorer", PANEL, "DPanel")

function PanelExplorer.Open()
	if IsValid(PanelExplorer.Frame) then PanelExplorer.Frame:Remove() end
	local frame = Noir.Utils.CreateNoirWindow("Panel Explorer", 720, 520)
	local content = vgui.Create("NoirPanelExplorer", frame)
	content:Dock(FILL)
	content:DockMargin(4, 26, 4, 4)
	content.HostFrame = frame
	frame.Content = content
	frame.OnRemove = function() PanelExplorer.Frame = nil end
	PanelExplorer.Frame = frame
	return frame
end

function PanelExplorer.Close()
	PanelExplorer.StopPick()
	PanelExplorer.ClearHighlight()
	if IsValid(PanelExplorer.Frame) then PanelExplorer.Frame:Remove() end
end

if Noir.Editor and Noir.Editor.Sidebar then
	Noir.Editor.Sidebar.RegisterView("panels", {
		title = "Panels",
		icon = "icon16/layout.png",
		tooltip = "Panel Explorer",
		popout = function() PanelExplorer.Open() end,
		-- Drop the on-screen outline when the view is hidden; window close goes through
		-- PANEL:OnRemove.
		onHide = function(panel) if IsValid(panel) then panel:ClearHighlight() end end,
		actions = {
			{
				icon = "icon16/arrow_refresh.png",
				tooltip = "Refresh",
				onClick = function()
					local def = Noir.Editor.Sidebar.Views["panels"]
					if def and IsValid(def.panel) then def.panel:Refresh() end
				end
			}
		},
		build = function(container)
			return vgui.Create("NoirPanelExplorer", container)
		end
	})
end

return PanelExplorer
