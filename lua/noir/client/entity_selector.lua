local Highlight = Noir.EntityHighlight
local EntitySelector = Noir.EntitySelector or {}
Noir.EntitySelector = EntitySelector
local HOOK_ID = "NoirEntitySelector"
local COLORS = {
	buttonPrimary = Color(17, 73, 113),
	buttonPrimaryHover = Color(25, 100, 150),
	buttonSecondary = Color(60, 60, 60),
	buttonSecondaryHover = Color(80, 80, 80),
	text = Color(200, 200, 200),
	overlay = Color(0, 0, 0, 50),
	crosshair = Color(255, 255, 255, 200),
}

EntitySelector.Frame = nil
EntitySelector.PickMode = false
EntitySelector.PickOptions = nil
EntitySelector.HiddenPanels = nil
local function createFilterRow(parent, label, placeholder)
	local row = vgui.Create("DPanel", parent)
	row:Dock(TOP)
	row:SetTall(24)
	row:DockMargin(5, 5, 5, 0)
	row:SetPaintBackground(false)
	local lbl = vgui.Create("DLabel", row)
	lbl:SetText(label)
	lbl:SetTextColor(COLORS.text)
	lbl:Dock(LEFT)
	lbl:SetWide(46)
	local entry = vgui.Create("DTextEntry", row)
	entry:SetSkin("Noir")
	entry:Dock(FILL)
	entry:SetPlaceholderText(placeholder)
	return entry
end

local function createButton(parent, text, primary)
	local btn = vgui.Create("DButton", parent)
	btn:SetSkin("Noir")
	btn:SetText(text)
	btn.BackgroundColor = primary and COLORS.buttonPrimary or COLORS.buttonSecondary
	btn.HoveredColor = primary and COLORS.buttonPrimaryHover or COLORS.buttonSecondaryHover
	return btn
end

local REALM_CHOICES = {
	{label = "Local", value = "local"},
	{label = "Server", value = "server"},
	{label = "Both", value = "both"}
}

local function truncateModel(model, maxLen)
	if not model or #model <= maxLen then return model or "" end
	return "..." .. string.sub(model, -(maxLen - 3))
end

local makeCombo = Noir.Utils.MakeCombo

-- Pick mode: select an entity from the 3D view.
local function drawPickModeHUD()
	if not EntitySelector.PickMode then return end
	-- Self-heal when the owning panel was removed mid-pick, rather than running forever.
	if EntitySelector.PickOwner and not IsValid(EntitySelector.PickOwner) then
		EntitySelector.StopPickMode()
		return
	end

	local w, h = ScrW(), ScrH()
	local cx, cy = w / 2, h / 2
	surface.SetDrawColor(COLORS.overlay)
	surface.DrawRect(0, 0, w, 60)
	draw.SimpleText(
		"Click on an entity to select it | Press ESC to cancel", "DermaDefault",
		cx, 30, color_white, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER
	)
	surface.SetDrawColor(COLORS.crosshair)
	surface.DrawRect(cx - 1, cy - 12, 2, 10)
	surface.DrawRect(cx - 1, cy + 2, 2, 10)
	surface.DrawRect(cx - 12, cy - 1, 10, 2)
	surface.DrawRect(cx + 2, cy - 1, 10, 2)
	local tr = LocalPlayer():GetEyeTrace()
	if IsValid(tr.Entity) and not tr.Entity:IsWorld() then
		local ent = tr.Entity
		Highlight.Set(ent)
		local info = string.format("%s [%d]", ent:GetClass(), ent:EntIndex())
		if ent:GetModel() then info = info .. "\n" .. ent:GetModel() end
		draw.SimpleText(info, "DermaDefault", cx, h - 80, color_white, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
	else
		Highlight.Clear()
	end
end

local function onPickModeClick(ply, bind, pressed)
	if not EntitySelector.PickMode then return end
	if bind ~= "+attack" or not pressed then return end
	local tr = LocalPlayer():GetEyeTrace()
	if not IsValid(tr.Entity) or tr.Entity:IsWorld() then return end
	local ent = tr.Entity
	local opts = EntitySelector.PickOptions
	if opts.filter and not opts.filter(ent) then return end
	EntitySelector.StopPickMode()
	if opts.onSelect then opts.onSelect(ent) end
	return true
end

local function onPickModeKey(ply, button)
	if not EntitySelector.PickMode or button ~= KEY_ESCAPE then return end
	local opts = EntitySelector.PickOptions
	EntitySelector.StopPickMode()
	if opts and opts.onCancel then opts.onCancel() end
end

function EntitySelector.StartPickMode(options)
	options = options or {}
	if EntitySelector.PickMode then EntitySelector.StopPickMode() end
	EntitySelector.PickMode = true
	EntitySelector.PickOptions = options
	-- Optional. If it goes invalid mid-pick the HUD hook stops pick mode, so the hooks
	-- and hidden-panel refs don't linger.
	EntitySelector.PickOwner = options.owner
	EntitySelector.HiddenPanels = {}
	for _, panel in ipairs(vgui.GetWorldPanel():GetChildren()) do
		if IsValid(panel) and panel:IsVisible() and panel:GetClassName() ~= "CGModBase" then
			table.insert(EntitySelector.HiddenPanels, panel)
			panel:SetVisible(false)
		end
	end

	gui.EnableScreenClicker(false)
	hook.Add("HUDPaint", HOOK_ID .. "_Pick", drawPickModeHUD)
	hook.Add("PlayerBindPress", HOOK_ID .. "_Bind", onPickModeClick)
	hook.Add("PlayerButtonDown", HOOK_ID .. "_Key", onPickModeKey)
end

function EntitySelector.StopPickMode()
	if not EntitySelector.PickMode then return end
	EntitySelector.PickMode = false
	Highlight.Clear()
	hook.Remove("HUDPaint", HOOK_ID .. "_Pick")
	hook.Remove("PlayerBindPress", HOOK_ID .. "_Bind")
	hook.Remove("PlayerButtonDown", HOOK_ID .. "_Key")
	if EntitySelector.HiddenPanels then
		for _, panel in ipairs(EntitySelector.HiddenPanels) do
			if IsValid(panel) then panel:SetVisible(true) end
		end

		EntitySelector.HiddenPanels = nil
	end

	EntitySelector.PickOptions = nil
	EntitySelector.PickOwner = nil
end

function EntitySelector.IsPickMode()
	return EntitySelector.PickMode == true
end

-- The search panel, reused in three hosts: the editor sidebar, a standalone window,
-- and a modal entity picker. Passing options.onSelect switches it into picker mode,
-- adding Select/Cancel. The layout docks top-down so it reflows between a narrow
-- sidebar and a wide window.
local PANEL = {}

function PANEL:Init()
	self:SetPaintBackground(false)
	self.Options = {}

	local filters = vgui.Create("DPanel", self)
	filters:Dock(TOP)
	filters:SetTall(99)
	filters:SetPaintBackground(false)
	self.ClassEntry = createFilterRow(filters, "Class:", "e.g. prop_physics, npc_*")
	self.ModelEntry = createFilterRow(filters, "Model:", "e.g. *barrel*, models/props/*")
	self.LuaEntry = createFilterRow(filters, "Lua:", "expr -> entity, e.g. E(\"bob\") or props()")

	local optRow = vgui.Create("DPanel", self)
	optRow:Dock(TOP)
	optRow:SetTall(24)
	optRow:DockMargin(5, 5, 5, 0)
	optRow:SetPaintBackground(false)
	self.RealmCombo = makeCombo(optRow, REALM_CHOICES, "local")
	self.RealmCombo:Dock(LEFT)
	self.RealmCombo:SetWide(70)
	self.RealmCombo:SetTooltip("Which realm to search: your client, the server (superadmin), or both")
	self.RadiusSlider = vgui.Create("DNumSlider", optRow)
	self.RadiusSlider:SetSkin("Noir")
	self.RadiusSlider:Dock(FILL)
	self.RadiusSlider:DockMargin(8, 0, 0, 0)
	self.RadiusSlider:SetMin(100)
	self.RadiusSlider:SetMax(5000)
	self.RadiusSlider:SetDecimals(0)
	self.RadiusSlider:SetValue(1000)
	self.RadiusSlider:SetText("Radius")
	self.RadiusSlider.Label:SetTextColor(COLORS.text)

	-- Manually laid out rather than docked so they distribute evenly across whatever
	-- width the host gives us.
	local btnRow = vgui.Create("DPanel", self)
	btnRow:Dock(TOP)
	btnRow:SetTall(26)
	btnRow:DockMargin(5, 5, 5, 0)
	btnRow:SetPaintBackground(false)
	local searchBtn = createButton(btnRow, "Search", true)
	local nearbyBtn = createButton(btnRow, "Nearby", false)
	local evalBtn = createButton(btnRow, "Eval", false)
	local pickBtn = createButton(btnRow, "Pick", false)
	pickBtn:SetTooltip("Pick an entity from your 3D view")
	local rowButtons = {searchBtn, nearbyBtn, evalBtn, pickBtn}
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
	bottom:SetTall(28)
	bottom:DockMargin(5, 5, 5, 5)
	bottom:SetPaintBackground(false)
	self.SelectBtn = createButton(bottom, "Select", true)
	self.SelectBtn:Dock(RIGHT)
	self.SelectBtn:SetWide(90)
	self.SelectBtn:SetVisible(false)
	self.CancelBtn = createButton(bottom, "Cancel", false)
	self.CancelBtn:Dock(RIGHT)
	self.CancelBtn:DockMargin(0, 0, 5, 0)
	self.CancelBtn:SetWide(70)
	self.CancelBtn:SetVisible(false)
	self.StatusLabel = vgui.Create("DLabel", bottom)
	self.StatusLabel:Dock(FILL)
	self.StatusLabel:SetTextColor(COLORS.text)
	self.StatusLabel:SetText("")

	self.ListView = vgui.Create("DListView", self)
	self.ListView:SetSkin("Noir")
	self.ListView:Dock(FILL)
	self.ListView:DockMargin(5, 5, 5, 0)
	self.ListView:SetMultiSelect(false)
	self.ListView:AddColumn("Realm"):SetFixedWidth(50)
	self.ListView:AddColumn("ID"):SetFixedWidth(44)
	self.ListView:AddColumn("Class")
	self.ListView:AddColumn("Model")
	self.ListView:AddColumn("Dist"):SetFixedWidth(52)

	searchBtn.DoClick = function()
		self:RunQuery("filter", {classFilter = self.ClassEntry:GetText():Trim(), modelFilter = self.ModelEntry:GetText():Trim()})
	end

	nearbyBtn.DoClick = function() self:RunQuery("nearby", {radius = self.RadiusSlider:GetValue()}) end
	evalBtn.DoClick = function() self:RunQuery("lua", {code = self.LuaEntry:GetText()}) end
	pickBtn.DoClick = function() self:StartPick() end
	self.LuaEntry.OnEnter = evalBtn.DoClick
	self.ClassEntry.OnEnter = searchBtn.DoClick
	self.ModelEntry.OnEnter = searchBtn.DoClick
	self.ListView.OnRowSelected = function(_, _, row) if IsValid(row.Entity) then Highlight.Set(row.Entity) end end
	self.ListView.DoDoubleClick = function(_, _, row) self:SelectEntity(row.Entity, row) end
	self.ListView.OnRowRightClick = function(_, _, row) self:OpenRowMenu(row) end
	self.ListView.OnCursorExited = function() Highlight.Clear() end
	self.SelectBtn.DoClick = function()
		local _, row = self.ListView:GetSelectedLine()
		if row then self:SelectEntity(row.Entity, row) end
	end

	self.CancelBtn.DoClick = function() if IsValid(self.HostFrame) then self.HostFrame:Remove() end end
end

-- options: filter, onSelect, onCancel. Passing onSelect switches into picker mode.
function PANEL:SetSearchOptions(options)
	self.Options = options or {}
	local picker = self.Options.onSelect ~= nil
	self.SelectBtn:SetVisible(picker)
	self.CancelBtn:SetVisible(picker)
	self:RunQuery("nearby", {radius = self.RadiusSlider:GetValue()})
end

function PANEL:Refresh()
	local last = self.LastQuery
	if last then
		self:RunQuery(last.mode, last.params)
	else
		self:RunQuery("nearby", {radius = self.RadiusSlider:GetValue()})
	end
end

-- Handles are resolved from the shared EntIndex, and distance is computed against the
-- local player so both realms' columns are comparable. A row for an entity not present
-- locally still shows, carrying a NULL handle.
function PANEL:AddResults(descriptors, realm)
	local plyPos = LocalPlayer():GetPos()
	local filter = self.Options.filter
	for _, d in ipairs(descriptors) do
		local ent = d.entity or Entity(d.index)
		-- The filter needs a live handle, so unverifiable rows are dropped.
		if not filter or (IsValid(ent) and filter(ent)) then
			local pos = IsValid(ent) and ent:GetPos() or Vector(d.x or 0, d.y or 0, d.z or 0)
			local line = self.ListView:AddLine(
				realm == "server" and "Server" or "Local",
				d.index, d.class, truncateModel(d.model, 40), math.floor(pos:Distance(plyPos))
			)

			line.Entity = ent
			line.Descriptor = d
			line.Realm = realm
		end
	end

	self.ListView:SortByColumn(5)
end

function PANEL:ClearHighlight()
	Highlight.Clear()
	if IsValid(self.ListView) then self.ListView:ClearSelection() end
end

function PANEL:RunQuery(mode, params)
	self.LastQuery = {mode = mode, params = params}
	-- De-select first: the previously highlighted row is about to vanish.
	Highlight.Clear()
	self.ListView:Clear()
	-- Drop any in-flight request so a late reply can't append to the list we just
	-- cleared.
	if self.PendingRemote then
		Noir.EntitySearch.SendCancel(self.PendingRemote)
		self.PendingRemote = nil
	end

	local target = self.RealmCombo.NoirValue or "local"
	local wantServer = target == "server" or target == "both"
	if target == "local" or target == "both" then
		local descriptors, err = Noir.EntitySearch.Gather({
			mode = mode,
			-- Consumed here, in the realm that gathered it, so the live handles come
			-- along -- a clientside-only entity can't be found by index later.
			handles = true,
			classFilter = params.classFilter,
			modelFilter = params.modelFilter,
			radius = params.radius,
			code = params.code,
			origin = LocalPlayer():GetPos(),
			runner = LocalPlayer()
		}, LocalPlayer())

		if err then
			self.StatusLabel:SetText("Local: " .. err)
			Noir.Error("Entity Search (local): ", err, "\n")
		else
			self:AddResults(descriptors, "local")
			if not wantServer then self.StatusLabel:SetText(Format("%d entities", #descriptors)) end
		end
	end

	if not wantServer then return end

	-- The server silently drops unauthorized requests, so the spinner needs a timeout.
	self.StatusLabel:SetText("Searching server...")
	local reqId
	reqId = Noir.EntitySearch.SendRemote({
		mode = mode,
		classFilter = params.classFilter,
		modelFilter = params.modelFilter,
		radius = params.radius,
		code = params.code
	}, {
		OnRemoteResults = function(decoded)
			if not IsValid(self) then return end
			self.PendingRemote = nil
			if decoded.error then
				self.StatusLabel:SetText("Server: " .. decoded.error)
				Noir.Error("Entity Search (server): ", decoded.error, "\n")
				return
			end

			local results = decoded.results or {}
			self:AddResults(results, "server")
			self.StatusLabel:SetText(Format("Server: %d entities", #results))
		end
	})

	-- nil means the request couldn't be sent at all, and SendRemote already logged why.
	-- Say so rather than leave "Searching server..." up for a reply that can't come.
	if not reqId then
		self.StatusLabel:SetText("Server: " .. Noir.Network.NoRemoteError)
		return
	end

	self.PendingRemote = reqId
	timer.Simple(5, function()
		if not IsValid(self) then return end
		if self.PendingRemote ~= reqId or not Noir.Network.IsRequestPending(reqId) then return end
		Noir.EntitySearch.SendCancel(reqId)
		self.PendingRemote = nil
		self.StatusLabel:SetText("Server search denied or timed out (needs superadmin)")
		Noir.Msg("Server entity search denied or timed out (needs superadmin)\n")
	end)
end

function PANEL:StartPick()
	-- StartPickMode hides and restores every top-level panel itself, so host visibility
	-- isn't ours to manage.
	EntitySelector.StartPickMode({
		owner = self,
		filter = self.Options.filter,
		onSelect = function(ent) self:SelectEntity(ent) end
	})
end

-- Picker mode fires onSelect and closes the host, which needs a live client handle.
-- Browse mode highlights the entity and echoes it into the Main Console. `row` carries
-- the descriptor and realm, so a server-only entity can still be evaluated remotely.
function PANEL:SelectEntity(ent, row)
	local opts = self.Options
	if opts.onSelect then
		if not IsValid(ent) then
			Noir.Msg("That entity isn't available on this client (server-only)\n")
			return
		end

		if opts.filter and not opts.filter(ent) then return end
		Highlight.Clear()
		self.Selecting = true
		opts.onSelect(ent)
		if IsValid(self.HostFrame) then self.HostFrame:Remove() end
		return
	end

	if IsValid(ent) then Highlight.Set(ent) end
	self:SendToConsole(ent, row)
end

-- An action that hands back a global's name puts it on the clipboard, since the point
-- of having one is typing it somewhere else.
function PANEL:TakeName(data)
	if not istable(data) or not isstring(data.name) then return "" end
	SetClipboardText(data.name)
	return " (copied)"
end

-- Both realms run the same registered action: the client applies it to its own copy
-- here, the server gets a bounded `entityAction` request. No Lua text is sent either
-- way.
function PANEL:ClientAction(action, ent, params)
	local ok, message, data = Noir.EntityAction.Apply(action, ent, params, LocalPlayer())
	self.StatusLabel:SetText(Format("Client: %s%s", message, self:TakeName(data)))
	if ok and Noir.EntityAction.Actions[action].mutates then self:ScheduleRefresh() end
end

function PANEL:ServerAction(action, index, params)
	self.StatusLabel:SetText(Format("Server: %s...", Noir.EntityAction.Actions[action].label:lower()))
	local sent = Noir.EntityAction.Send({
		action = action,
		index = index,
		params = params,
		onDone = function(result)
			if not IsValid(self) then return end
			self.StatusLabel:SetText(Format("Server: %s%s", result.message or "no answer", self:TakeName(result.data)))
			if result.ok and Noir.EntityAction.Actions[action].mutates then self:ScheduleRefresh() end
		end
	})

	-- nil means the request never went out; Send has already logged why.
	if not sent then self.StatusLabel:SetText("Server: " .. Noir.Network.NoRemoteError) end
end

-- A removed or moved entity makes its row stale, so re-run the query once the action
-- has had time to land.
function PANEL:ScheduleRefresh()
	timer.Simple(0.4, function() if IsValid(self) then self:Refresh() end end)
end

-- Client and server actions are both offered whatever realm the row came from: a
-- server entity usually has a client copy worth poking at, and removing that copy
-- locally is a legitimate thing to want.
function PANEL:OpenRowMenu(row)
	if not row then return end
	local index = row.Descriptor and row.Descriptor.index
	if not index then return end
	if IsValid(row.Entity) then Highlight.Set(row.Entity) end
	local menu = DermaMenu()
	menu:SetSkin("Noir")
	Noir.Utils.AddMenuOption(menu, "Send to console", function()
		self:SendToConsole(row.Entity, row)
	end, "icon16/application_xp_terminal.png")

	local aim = LocalPlayer():GetEyeTrace().HitPos
	local ent = row.Entity
	menu:AddSpacer()
	local clientBring = Noir.Utils.AddMenuOption(menu, "Bring here (client)", function()
		self:ClientAction("move", ent, {pos = aim})
	end, "icon16/arrow_down.png")

	local clientRemove = Noir.Utils.AddMenuOption(menu, "Remove (client)", function()
		Highlight.Clear()
		self:ClientAction("remove", ent)
	end, "icon16/cross.png")

	local clientGlobal = Noir.Utils.AddMenuOption(menu, "Save as global (client)", function()
		self:ClientAction("saveGlobal", ent)
	end, "icon16/tag_blue.png")

	clientGlobal:SetTooltip("Parks it in a _NOIR_ENT global for a client-realm REPL run")

	-- A networked entity is re-sent by the server a tick later, so a clientside move is
	-- only meaningful on something the client owns.
	clientBring:SetTooltip("Clientside only -- the server overrides it for a networked entity")
	if not IsValid(ent) then
		clientBring:SetDisabled(true)
		clientRemove:SetDisabled(true)
		clientGlobal:SetDisabled(true)
	end

	menu:AddSpacer()
	local serverBring = Noir.Utils.AddMenuOption(menu, "Bring here (server)", function()
		self:ServerAction("move", index, {pos = aim})
	end, "icon16/arrow_down.png")

	local serverRemove = Noir.Utils.AddMenuOption(menu, "Remove (server)", function()
		self:ServerAction("remove", index)
	end, "icon16/cross.png")

	local serverGlobal = Noir.Utils.AddMenuOption(menu, "Save as global (server)", function()
		self:ServerAction("saveGlobal", index)
	end, "icon16/tag_blue.png")

	serverGlobal:SetTooltip("Parks it in a _NOIR_ENT global on the server, for a server-realm REPL run")

	-- An index of -1 means the entity only exists on this client, so there is nothing
	-- for the server to act on.
	local serverReason
	if index < 0 then
		serverReason = "This entity only exists on your client"
	elseif not (Noir.Network.IsAvailable() or Noir.RemoteFallback()) then
		serverReason = Noir.Network.NoRemoteError
	end

	if serverReason then
		for _, option in ipairs({serverBring, serverRemove, serverGlobal}) do
			option:SetDisabled(true)
			option:SetTooltip(serverReason)
		end
	end

	menu:Open()
end

-- Evaluated on the entity's own realm, so a server row runs on the server. A
-- clientside-only entity has an index of -1 and so no expression that names it; it
-- gets parked in a global and that is evaluated instead.
function PANEL:SendToConsole(ent, row)
	if not (Noir.Editor and Noir.Editor.Console and Noir.Editor.Console.Evaluate) then return end
	local index = (row and row.Descriptor and row.Descriptor.index) or (IsValid(ent) and ent:EntIndex())
	if index and index > 0 then
		local target = (row and row.Realm == "server") and "server" or "self"
		Noir.Editor.Console.Evaluate(Format("Entity(%d)", index), target, "Entity")
		return
	end

	if not IsValid(ent) then return end
	local name = Noir.Utils.SaveAsGlobal(ent, "_NOIR_ENT")
	self.StatusLabel:SetText(Format("Client-only entity, saved as %s", name))
	Noir.Editor.Console.Evaluate(name, "self", "Entity")
end

function PANEL:OnRemove()
	Highlight.Clear()
	if self.PendingRemote then
		Noir.EntitySearch.SendCancel(self.PendingRemote)
		self.PendingRemote = nil
	end

	if EntitySelector.PickOwner == self then EntitySelector.StopPickMode() end
end

vgui.Register("NoirEntitySearch", PANEL, "DPanel")

-- Hosts the search panel in a DFrame: the modal entity picker, and the sidebar's
-- pop-out.
function EntitySelector.Open(options)
	options = options or {}
	if IsValid(EntitySelector.Frame) then EntitySelector.Frame:Remove() end
	local frame = Noir.Utils.CreateNoirWindow(options.title or "Entity Search", 640, 460)

	local content = vgui.Create("NoirEntitySearch", frame)
	content:Dock(FILL)
	content:DockMargin(4, 26, 4, 4)
	content.HostFrame = frame
	content:SetSearchOptions(options)
	frame.Content = content

	frame.OnRemove = function()
		EntitySelector.Frame = nil
		if options.onCancel and not content.Selecting then options.onCancel() end
	end

	EntitySelector.Frame = frame
	return frame
end

function EntitySelector.Close()
	EntitySelector.StopPickMode()
	Highlight.Clear()
	if IsValid(EntitySelector.Frame) then EntitySelector.Frame:Remove() end
end

-- `popout` is what makes the activity-bar right-click menu offer "Open in Window".
if Noir.Editor and Noir.Editor.Sidebar then
	Noir.Editor.Sidebar.RegisterView("entitysearch", {
		title = "Entities",
		icon = "icon16/brick.png",
		tooltip = "Entity Search",
		popout = function() EntitySelector.Open() end,
		-- Drop the in-world highlight when the view is hidden. Window close is handled
		-- by PANEL:OnRemove.
		onHide = function(panel) if IsValid(panel) then panel:ClearHighlight() end end,
		actions = {
			{
				icon = "icon16/arrow_refresh.png",
				tooltip = "Refresh",
				onClick = function()
					local def = Noir.Editor.Sidebar.Views["entitysearch"]
					if def and IsValid(def.panel) then def.panel:Refresh() end
				end
			}
		},
		build = function(container)
			local panel = vgui.Create("NoirEntitySearch", container)
			panel:SetSearchOptions({})
			return panel
		end
	})
end

return EntitySelector
