local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.UI = Editor.UI or {}

-- Monaco and the REPL panels are DHTML and don't inherit the frame's alpha, so each
-- tab type sets its own. Applied to every session rather than just the active one, so
-- the shared Monaco panel stays in sync whichever tab is up.
function Editor.SetFocusAlpha(hasFocus)
	local a = hasFocus and 255 or 190
	if IsValid(Editor.Frame) then Editor.Frame:SetAlpha(a) end
	for _, session in ipairs(Editor.Sessions) do
		local def = Editor.TabTypes.Get(session)
		if def.SetAlpha then def.SetAlpha(session, a) end
	end
end

-- A DHTML child doesn't inherit the frame's alpha, so route its focus changes back
-- through SetFocusAlpha.
function Editor.WireFocusAlpha(htmlPanel)
	if not IsValid(htmlPanel) then return end
	htmlPanel.OnFocusChanged = function(_, hasFocus) Editor.SetFocusAlpha(hasFocus) end
end

-- Full-bleed content panels cover the title-bar area, so they double as drag handles
-- while the frame isn't maximized.
function Editor.WireFrameDrag(panel)
	panel.OnMousePressed = function(_, ...)
		if not Editor.Frame.Maximized then Editor.Frame:OnMousePressed(...) end
	end

	panel.OnMouseReleased = function(_, ...)
		if not Editor.Frame.Maximized then Editor.Frame:OnMouseReleased(...) end
	end
end

-- Gates the loading overlay. Bespoke panels are created inside monaco.OnReady, so this
-- naturally waits for Monaco first and then for each restored panel to catch up.
function Editor.AllPanelsReady()
	if not (IsValid(Editor.MonacoPanel) and Editor.MonacoPanel.Ready) then return false end
	for _, session in ipairs(Editor.Sessions) do
		local def = Editor.TabTypes.Get(session)
		if def.IsReady and not def.IsReady(session) then return false end
	end

	return true
end

-- With `preload` the frame is built but kept hidden -- no MakePopup, no input grab, no
-- game-UI dimming -- purely to warm the DHTML pages. Editor.Show() reuses it and makes
-- it a popup on demand.
function Editor.UI.CreateFrame(preload)
	-- A lot of hacky vgui below, chasing the VS Code look.
	if not Editor.Config or Noir.DEBUG then Editor.Storage.LoadConfig() end
	local frame = vgui.Create("DFrame")
	frame:SetSkin("Noir")
	frame:SetMinHeight(300)
	frame:SetMinWidth(300)
	frame.lblTitle:SetVisible(false)
	frame:SetDeleteOnClose(false)
	frame:SetDraggable(true)
	frame:SetSizable(true)
	if preload then
		frame:SetVisible(false)
	else
		frame:MakePopup()
	end

	frame.btnMinim:SetVisible(false)
	frame.PerformLayout = function()
		frame.btnClose:SetPos(frame:GetWide() - 31, 0)
		frame.btnClose:SetSize(31, 24)
		frame.btnMaxim:SetPos(frame:GetWide() - 31 * 2, 0)
		frame.btnMaxim:SetSize(31, 24)
	end

	frame.Maximized = false
	frame.btnMaxim:SetDisabled(false)
	frame.btnMaxim.DoClick = function()
		if frame.Maximized then
			frame.Maximized = false
			frame:SetPos(unpack(Editor.Config.editorPosition))
			frame:SetSize(unpack(Editor.Config.editorSize))
		else
			frame.Maximized = true
			Editor.Config.editorSize = {frame:GetSize()}
			Editor.Config.editorPosition = {frame:GetPos()}
			frame:SetPos(0, 0)
			frame:SetSize(ScrW(), ScrH())
		end

		frame:SetDraggable(not frame.Maximized)
		frame:SetSizable(not frame.Maximized)
	end

	frame:SetPos(unpack(Editor.Config.editorPosition))
	frame:SetSize(unpack(Editor.Config.editorSize))
	frame:SetTitle("[Noir Lua Editor]")
	frame.OnSizeChanged = function(_, w, h)
		if frame.Maximized then return end
		Editor.Config.editorSize = {w, h}
		Editor.Config.editorPosition = {frame:GetPos()}
		Editor.Storage.SaveConfig()
	end

	frame.OnClose = function()
		Editor.Config.editorSize = {frame:GetSize()}
		Editor.Config.editorPosition = {frame:GetPos()}
		Editor.Storage.SaveConfig()
		Editor.Storage.QueueSave()
		CloseDermaMenus()
		if coh then coh.FinishChat() end
	end

	local oMousePressed = frame.OnMousePressed
	-- A hack to enable double clicking on frame header
	frame.OnMousePressed = function(_, mousecode)
		local _, screenY = frame:LocalToScreen(0, 0)
		if mousecode == MOUSE_LEFT then
			if frame.LastClickTime and SysTime() - frame.LastClickTime < 0.2 and screenY - gui.MouseY() < 24 then
				frame.btnMaxim:DoClick()
				return
			end

			frame.LastClickTime = SysTime()
		end

		oMousePressed(frame, mousecode)
	end

	Editor.Frame = frame
	Editor.UI.BuildMenuBar(frame)

	-- Activity bar (one icon button per registered view) plus the sidebar hosting the
	-- active view. Both dock LEFT, activity bar first so it sits furthest left, and both
	-- before the tab scroller so they span the full content height and the tab strip only
	-- covers the editor area to their right.
	local activityBar = frame:Add("DPanel")
	activityBar:SetSkin("Noir")
	activityBar:SetWide(44)
	activityBar:Dock(LEFT)
	-- The frame insets content ~5px, so negative margins pull the bar flush against its
	-- border -- the same compensation the Monaco and scroller panels use.
	activityBar:DockMargin(-5, 0, 0, -5)
	activityBar:SetBackgroundColor(Color(45, 45, 45))
	Editor.Sidebar.ActivityBar = activityBar
	local sidebar = frame:Add("DPanel")
	sidebar:SetSkin("Noir")
	sidebar:SetWide(Editor.Config.sidebarWidth or 320)
	sidebar:Dock(LEFT)
	sidebar:DockMargin(0, 0, 0, -5)
	sidebar:SetBackgroundColor(Color(37, 37, 38))
	Editor.Sidebar.Panel = sidebar
	local sidebarHeader = sidebar:Add("DPanel")
	sidebarHeader:Dock(TOP)
	sidebarHeader:SetTall(24)
	sidebarHeader:SetBackgroundColor(Color(30, 30, 30))
	-- Docked RIGHT first so the title label takes the remaining FILL space.
	local hideBtn = sidebarHeader:Add("DButton")
	hideBtn:Dock(RIGHT)
	hideBtn:SetText("")
	hideBtn:SetWide(24)
	hideBtn:SetTooltip("Hide sidebar")
	local hideIcon = Material("icon16/application_side_contract.png")
	hideBtn.Paint = function(_, w, h)
		surface.SetDrawColor(255, 255, 255)
		surface.SetMaterial(hideIcon)
		surface.DrawTexturedRect((w - 16) / 2, (h - 16) / 2, 16, 16)
	end

	hideBtn.DoClick = function() Editor.Sidebar.Toggle() end
	local headerActions = sidebarHeader:Add("DPanel")
	headerActions:Dock(RIGHT)
	headerActions:SetWide(0)
	headerActions:SetPaintBackground(false)
	Editor.Sidebar.Actions = headerActions
	local sidebarLabel = sidebarHeader:Add("DLabel")
	sidebarLabel:Dock(FILL)
	sidebarLabel:DockMargin(8, 0, 0, 0)
	sidebarLabel:SetTextColor(Color(200, 200, 200))
	sidebarLabel:SetText("")
	Editor.Sidebar.HeaderLabel = sidebarLabel
	local sidebarContent = sidebar:Add("DPanel")
	sidebarContent:Dock(FILL)
	sidebarContent:SetPaintBackground(false)
	Editor.Sidebar.Content = sidebarContent
	sidebar:SetVisible(Editor.Config.sidebarVisible ~= false)
	-- Docked LEFT right after the sidebar so it sits on its right edge.
	local resizer = frame:Add("DPanel")
	resizer:SetWide(4)
	resizer:Dock(LEFT)
	resizer:DockMargin(0, 0, 0, -5)
	resizer:SetPaintBackground(false)
	resizer:SetCursor("sizewe")
	resizer:SetVisible(Editor.Config.sidebarVisible ~= false)
	Editor.Sidebar.Resizer = resizer
	resizer.Paint = function(self, w, h)
		if not (self.Dragging or self:IsHovered()) then return end
		surface.SetDrawColor(0, 122, 204, self.Dragging and 255 or 160)
		surface.DrawRect(w / 2 - 1, 0, 2, h)
	end

	resizer.OnMousePressed = function(self)
		self.Dragging = true
		self:MouseCapture(true)
	end

	resizer.OnMouseReleased = function(self)
		if not self.Dragging then return end
		self.Dragging = false
		self:MouseCapture(false)
		Editor.Storage.SaveConfig()
	end

	resizer.Think = function(self)
		if not self.Dragging then return end
		local minW, maxW = 180, math.max(180, frame:GetWide() - activityBar:GetWide() - 200)
		local sidebarX = sidebar:LocalToScreen(0, 0)
		local mouseX = gui.MouseX()
		local newW = math.Clamp(mouseX - sidebarX, minW, maxW)
		Editor.Config.sidebarWidth = newW
		sidebar:SetWide(newW)
		frame:InvalidateLayout()
	end

	Editor.Sidebar.RebuildActivityBar()
	local initialView = Editor.Sidebar.InitialView()
	if initialView then Editor.Sidebar.ActivateView(initialView, true) end
	local scroller = frame:Add("DHorizontalScroller")
	scroller:Dock(TOP)
	scroller:DockMargin(0, -5, -5, 0)
	scroller:SetTall(36)
	scroller:SetUseLiveDrag(true)
	scroller:SetOverlap(-2)
	scroller:MakeDroppable("TabsDrop")
	scroller.Paint = function(_, w, h)
		surface.SetDrawColor(42, 42, 42)
		surface.DrawRect(0, 0, w, h)
	end

	-- Only drawn while the strip overflows. Bumped to full opacity by
	-- Editor.Tab.BumpScrollIndicator, held visible while hovered, and faded out
	-- otherwise. In PaintOver so it sits on top of the tab panels.
	scroller.ScrollIndicatorAlpha = 0
	scroller.PaintOver = function(self, w, h)
		local canvas = self.pnlCanvas
		if not IsValid(canvas) then return end
		local content = canvas:GetWide()
		if content <= w then
			self.ScrollIndicatorAlpha = 0
			return
		end

		if self:IsHovered() or self:IsChildHovered() then
			self.ScrollIndicatorAlpha = 255
			self.ScrollIndicatorHold = CurTime() + 0.5
		elseif (self.ScrollIndicatorHold or 0) < CurTime() then
			self.ScrollIndicatorAlpha = math.max(0, (self.ScrollIndicatorAlpha or 0) - FrameTime() * 600)
		end

		local alpha = self.ScrollIndicatorAlpha or 0
		if alpha <= 0 then return end
		local maxOffset = content - w
		local offset = math.Clamp(self.OffsetX or 0, 0, maxOffset)
		local barW = math.max(24, w * (w / content))
		local barX = (w - barW) * (offset / maxOffset)
		surface.SetDrawColor(168, 168, 168, alpha)
		surface.DrawRect(barX, h - 3, barW, 3)
	end

	scroller.OnDragModified = function()
		Editor.Sessions = {}
		for _, v in pairs(scroller.Panels) do
			table.insert(Editor.Sessions, v.Session)
		end

		Editor.Storage.QueueSave()
	end

	Editor.Tab.Scroller = scroller
	Editor.Tab.Panels = {}
	local monaco = frame:Add("NoirMonacoEditor")
	monaco:DockMargin(0, 0, -5, -5)
	monaco:Dock(FILL)
	Editor.MonacoPanel = monaco
	monaco.OnEscapeClose = function() Editor.CloseEditor() end
	monaco.StatusButton:DockMargin(0, 0, 108, 0)
	monaco.ErrorList:DockMargin(0, 0, 14, 0)
	monaco:SetCursor("sizenwse")
	Editor.WireFrameDrag(monaco)
	monaco.OnReady = function()
		-- Clear tabs and bespoke panels left by a previous build (script reload).
		-- Teardown goes through each session's tab type, so a new type needs no branch
		-- here. Monaco sessions are rebuilt by LoadSessions below, so they're skipped.
		for _, tab in ipairs(Editor.Tab.Panels or {}) do
			if IsValid(tab) then tab:Remove() end
		end

		Editor.Tab.Panels = {}
		for _, session in ipairs(Editor.Sessions or {}) do
			local def = Editor.TabTypes.Get(session)
			if not def.caps.monaco and def.Destroy then def.Destroy(session) end
		end

		Editor.Storage.LoadSessions()
		for _, session in ipairs(Editor.Sessions) do
			Editor.Tab.Add(session)
			-- Editor sessions go to Monaco in a batch via LoadSessions below, so only the
			-- panel sessions build here. SQL tabs reopen empty -- only their name, target
			-- and history persist.
			local def = Editor.TabTypes.Get(session)
			if not def.caps.monaco and def.Build then def.Build(session, frame) end
		end

		Editor.IsReady = true
		for _, fn in ipairs(Editor.PendingOnReady) do
			fn()
		end

		Editor.PendingOnReady = {}
		local activeSession = Editor.Config.activeSession
		if not activeSession or not Editor.SessionsByName[activeSession] then
			activeSession = Editor.Sessions[1] and Editor.Sessions[1].name or "Welcome"
			Editor.Config.activeSession = activeSession
		end

		local editorSessions = {}
		for _, session in ipairs(Editor.Sessions) do
			if not Editor.Session.IsPanel(session) then table.insert(editorSessions, session) end
		end

		-- Pointing Monaco's newActive at a panel tab triggers a JS-side "Cant find
		-- session named ..." error, so hand it the first editor session instead.
		-- Editor.Tab.SetActive below still shows the correct panel.
		local monacoActive = activeSession
		local activeObj = Editor.SessionsByName[activeSession]
		if not activeObj or Editor.Session.IsPanel(activeObj) then
			monacoActive = editorSessions[1] and editorSessions[1].name or nil
		end

		monaco:LoadSessions(editorSessions, monacoActive)
		-- noJS: Monaco already has the session from LoadSessions.
		Editor.Tab.SetActive(activeSession, true)
		Editor.RegisterActions(monaco)
		monaco:RequestFocus()
	end

	monaco.OnSessionSet = function(_, session)
		if not monaco.Ready then return end
		if session.name == "Unnamed" then
			local panelActive = Editor.Session.IsPanel(Editor.ActiveSession)
			if not panelActive then Noir.Error("Something went wrong, creating an empty session\n") end
			local created = Editor.Session.Create()
			if panelActive and created then Editor.Tab.SuppressActivate = created.name end
			monaco:CloseSession("Unnamed")
		elseif Editor.Tab.SuppressActivate == session.name then
			Editor.Tab.SuppressActivate = nil
		else
			Editor.Tab.SetActive(session.name, true)
		end
	end

	monaco.OnCode = function(_, code)
		if not Editor.ActiveSession then return end
		-- Monaco is hidden while a panel tab is active, so anything arriving here is a
		-- background model swap rather than a user edit.
		if Editor.Session.IsPanel(Editor.ActiveSession) then return end
		local modified = Editor.ActiveSession.SavedCode ~= code
		Editor.ActiveSession.code = code
		Editor.ActiveSession.Modified = modified
		Editor.Session.Update(Editor.ActiveSession.name, true)
		Editor.Run.UpdateCOH()
	end

	Editor.WireFocusAlpha(monaco.HTMLPanel)
	monaco.OnOpenURL = function(_, url)
		if Editor.OpenFileURL(url) then return end
		gui.OpenURL(url)
	end
	monaco.OnValidation = function() Editor.Run.UpdateCOH() end
	frame.OnFocusChanged = function(_, hasFocus)
		Editor.Config.editorSize = {frame:GetSize()}
		Editor.SetFocusAlpha(hasFocus)
	end

	local loadingOverlay = frame:Add("NoirLoadingOverlay")
	loadingOverlay:SetReadyCheck(Editor.AllPanelsReady)
	Editor.LoadingOverlay = loadingOverlay
end
