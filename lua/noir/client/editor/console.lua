local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.Console = Editor.Console or {}
Editor.Console.Sessions = {}
Editor.Console.Main = nil -- receives all script output
Editor.Console.Counter = 0

-- Shared by CreateTab and the session-restore path, so both apply the persisted
-- language and run target identically.
function Editor.Console.BuildPanel(session, parent)
	parent = parent or Editor.Frame
	if not IsValid(parent) then return end
	local replPanel = vgui.Create("NoirReplPanel", parent)
	replPanel:DockMargin(0, 0, -5, -5)
	replPanel:Dock(FILL)
	replPanel:SetVisible(false)
	replPanel:SetCursor("sizenwse")
	session.ReplPanel = replPanel
	replPanel.IsMainConsole = session.isMainConsole or false
	replPanel.Session = session
	Editor.Console.ApplySessionLanguage(replPanel, session)
	Editor.Console.ApplySessionTarget(replPanel, session)
	Editor.WireFrameDrag(replPanel)
	Editor.WireFocusAlpha(replPanel.HTMLPanel)
	Editor.Console.Sessions[session.name] = session
	if session.isMainConsole then Editor.Console.Main = session end
	return replPanel
end

function Editor.Console.CreateTab(consoleName, isMain)
	if not consoleName then
		if isMain then
			consoleName = "Main Console"
		else
			Editor.Console.Counter = Editor.Console.Counter + 1
			consoleName = "Console " .. Editor.Console.Counter
		end
	end

	if Editor.SessionsByName[consoleName] then
		Editor.Tab.SetActive(consoleName)
		return Editor.SessionsByName[consoleName]
	end

	local session = {
		name = consoleName,
		code = "",
		sessionType = Editor.SessionType.Console,
		SavedCode = "",
		isMainConsole = isMain or false
	}

	return Editor.Tab.Open(session)
end

-- Deferred until the panel's HTML is ready, since SetLanguage is a JS call.
-- replPanel.Language is set up front so the JS run path is active first.
function Editor.Console.ApplySessionLanguage(replPanel, session)
	local langId = session.language
	if not langId or langId == "glua" then return end
	replPanel.Language = langId
	replPanel:UpdateLanguageCombo(langId)
	replPanel:UpdateTargetCombo()
	local function apply()
		replPanel:RunJS("replinterface.SetLanguage(%q)", langId)
		replPanel:RunJS("replinterface.ResetAutocompletion()")
	end

	if replPanel.Ready then
		apply()
	else
		local prevOnReady = replPanel.OnReady
		replPanel.OnReady = function(pnl)
			if prevOnReady then prevOnReady(pnl) end
			apply()
		end
	end
end

-- Deferred until the panel is ready, since SetTarget issues JS autocomplete calls.
-- Lua-only: the run target is a Lua concept and would clobber a JS console's
-- autocomplete state.
function Editor.Console.ApplySessionTarget(replPanel, session)
	local target = session.target
	if not target or target == "self" then return end
	if session.language and session.language ~= "glua" then return end
	local function apply()
		replPanel:ApplyTarget(target)
	end

	if replPanel.Ready then
		apply()
	else
		local prevOnReady = replPanel.OnReady
		replPanel.OnReady = function(pnl)
			if prevOnReady then prevOnReady(pnl) end
			apply()
		end
	end
end

function Editor.Console.ShowMain()
	if not Editor.IsReady then
		table.insert(Editor.PendingOnReady, Editor.Console.ShowMain)
		return
	end

	if not Editor.Console.Main then Editor.Console.CreateTab("Main Console", true) end
	Editor.Tab.SetActive("Main Console")
end

function Editor.Console.Show(consoleName)
	if consoleName and Editor.SessionsByName[consoleName] then
		Editor.Tab.SetActive(consoleName)
	else
		Editor.Console.ShowMain()
	end
end

function Editor.Console.Toggle()
	if Editor.ActiveSession and Editor.ActiveSession.sessionType == Editor.SessionType.Console then
		for _, s in ipairs(Editor.Sessions) do
			if not Editor.Session.IsPanel(s) then
				Editor.Tab.SetActive(s.name)
				return
			end
		end
	else
		Editor.Console.ShowMain()
	end
end

-- Ensure* rather than Get* because of the lazy-creation side effect.
function Editor.Console.EnsureMainPanel()
	if not Editor.Console.Main then Editor.Console.CreateTab("Main Console", true) end
	return Editor.Console.Main and Editor.Console.Main.ReplPanel
end

function Editor.Console.FocusMain()
	if Editor.Console.Main then Editor.Tab.SetActive(Editor.Console.Main.name) end
end

-- Evaluate a one-shot expression on `target` and echo its result into the Main
-- Console, exactly like an editor run. The channel is torn down once the result
-- arrives, so this is for bounded expressions on a single realm -- use the editor Run
-- path for streaming or multi-target runs.
function Editor.Console.Evaluate(code, target, label)
	local panel = Editor.Console.EnsureMainPanel()
	if not panel then return end
	target = target or "self"
	label = label or "Noir.eval"
	-- Expression form so a bare value is returned and shown rather than run as a
	-- statement that yields nothing.
	if isfunction(CompileString("return " .. code, label, false)) then code = "return " .. code end
	local id = Noir.Network.OpenChannel("runCode", target)
	if not id then return end
	Noir.Environment.RegisterHandler(function(sender, channelId, message, data)
		Noir.Utils.ForwardPanelMessage(panel, target, label, sender, channelId, message, data)
		if message == "run" then Noir.Network.CloseChannel(channelId) end
	end, id)
	Noir.OnRunRefused(id, function(reason)
		panel:AppendText(Format("--[[Could not evaluate on %s: %s]]", Noir.TargetLabel(target), reason))
	end)

	-- SendCode throws on an unreachable target, and Evaluate is called straight from UI
	-- handlers, so report it in the console rather than erroring out of them.
	local ok, err = pcall(Noir.SendCode, code, target, label, id)
	if not ok then
		Noir.Network.CloseChannel(id)
		panel:AppendText(Format("--[[Could not evaluate on %s: %s]]", Noir.TargetLabel(target), tostring(err)))
		return
	end

	Editor.Console.FocusMain()
	return id
end

function Editor.ShowMainConsole() return Editor.Console.ShowMain() end

-- A bespoke per-session panel with none of the editor capabilities. Its close button
-- reads "Hide" for parity with the old UI.
Editor.TabTypes.Register(Editor.SessionType.Console, {
	closeTooltip = "Hide",
	caps = {},
	Icon = function() return "icon16/application_xp_terminal.png" end,
	Build = function(session, parent) Editor.Console.BuildPanel(session, parent) end,
	Activate = function(session)
		if IsValid(session.ReplPanel) then
			session.ReplPanel:SetVisible(true)
			session.ReplPanel:RequestFocus()
		end
	end,
	UpdateCOH = function(session)
		if IsValid(session.ReplPanel) then session.ReplPanel:UpdateCOH() end
	end,
	Deactivate = function(session)
		if IsValid(session.ReplPanel) then session.ReplPanel:SetVisible(false) end
	end,
	Destroy = function(session)
		if IsValid(session.ReplPanel) then session.ReplPanel:Remove() end
		session.ReplPanel = nil
		Editor.Console.Sessions[session.name] = nil
		if Editor.Console.Main == session then Editor.Console.Main = nil end
	end,
	SetAlpha = function(session, alpha)
		if IsValid(session.ReplPanel) then session.ReplPanel:SetAlpha(alpha) end
	end,
	IsReady = function(session)
		return not IsValid(session.ReplPanel) or session.ReplPanel.Ready
	end
})
