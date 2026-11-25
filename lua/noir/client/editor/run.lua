local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.Run = Editor.Run or {}
-- Per-tab JavaScript target, kept off the session table: a panel reference can't go
-- into sessions.json, and a target is only meaningful while that panel lives.
Editor.Run.JSTargets = Editor.Run.JSTargets or setmetatable({}, {__mode = "k"})

function Editor.Run.GetJSTarget(session)
	return Editor.Run.JSTargets[session]
end

function Editor.Run.SetJSTarget(session, target)
	Editor.Run.JSTargets[session] = target
	-- The target can be set from the Panel Explorer with the editor closed.
	if not IsValid(Editor.MonacoPanel) then return end
	Editor.MonacoPanel:SetStatus(
		"JS target: " .. Noir.JSTargets.Label(target, "This editor view"),
		Color(70, 130, 200), true
	)
end

function Editor.Run.Code(target)
	-- Console and SQL tabs have their own input handling.
	if not Editor.ActiveSession or not Editor.TabTypes.Get(Editor.ActiveSession).caps.run then return end
	if not Editor.TabTypes.CanRunOn(Editor.ActiveSession, target) then
		Editor.MonacoPanel:SetStatus(Format("This tab can't run on '%s'", tostring(target)), Color(200, 150, 0), true)
		return
	end

	-- The run is deferred until Monaco hands back its live code, so hold a stable
	-- reference in case the user clicks elsewhere meanwhile.
	local session = Editor.ActiveSession
	Editor.Run.LastTarget = target
	Editor.Storage.QueueSave()

	-- OnCode is async over the DHTML bridge, so `session.code` can still hold the
	-- pre-paste value when a run follows a paste closely -- which showed up as the
	-- engine reporting "Invalid script - or too short".
	Editor.MonacoPanel:WithFreshSessions(function(sessions)
		if sessions then
			for _, v in ipairs(sessions) do
				if v.name == session.name then
					session.code = v.code
					break
				end
			end
		end

		Editor.Run.Execute(session, target)
	end)
end

function Editor.Run.Execute(session, target)
	-- JS never leaves this client, so the realm `target` is ignored; the tab's own JS
	-- target picks which HTML panel runs it, defaulting to the editor's view.
	-- JSTargets.Run swaps in the original console for the run, so output prints plainly
	-- rather than through the Editor's "[Editor]"-prefixed overrides.
	if session.language == "javascript" then
		local jsTarget = Editor.Run.GetJSTarget(session)
		local panel, err = Noir.JSTargets.Resolve(jsTarget, Editor.MonacoPanel.HTMLPanel)
		if not panel then
			Editor.MonacoPanel:SetStatus(Format("Could not run JavaScript: %s", err), Color(150, 0, 0), true)
			return
		end

		Noir.JSTargets.Run(panel, session.code)
		Editor.MonacoPanel:SetStatus(
			Format("Ran as JavaScript in %s (output in game console)", Noir.JSTargets.Label(jsTarget, "this editor view")),
			Color(0, 150, 0), true
		)

		return
	end

	local targets
	if target == "clients" then
		targets = #player.GetHumans()
	elseif target == "shared" then
		targets = #player.GetHumans() + 1
	else
		targets = 1
	end

	local id = Noir.Network.OpenChannel("runCode", target)
	if not id then
		Editor.MonacoPanel:SetStatus("Could not send code! See console for details", Color(150, 0, 0))
		return
	end

	-- Each run channel may keep replying, so they're held until the session closes and
	-- torn down together.
	session.runChannels = session.runChannels or {}
	session.runChannels[id] = target

	local totalRan = 0
	local hasError = false
	Noir.OnRunRefused(id, function(reason, channelId)
		hasError = true
		session.runChannels[channelId] = nil
		Editor.MonacoPanel:SetStatus(Format("Refused by %s: %s", Noir.TargetLabel(target), reason), Color(150, 0, 0), true)
	end)

	Noir.Environment.RegisterHandler(function(sender, channelId, _, data)
		totalRan = totalRan + 1
		local done, returns, ok = Noir.Environment.DecodeRunResult(data)
		if not ok then
			hasError = true
			Noir.Error("Received invalid response from ", sender == Entity(0) and "SERVER" or tostring(sender), "\nData: ", data, "\n")
			return
		end

		local senderName = sender == Entity(0) and "SERVER" or tostring(sender)
		if not done then
			hasError = true
			local msg, line = Noir.Utils.ParseLuaError(returns, session.name)
			if CLIENT and sender == LocalPlayer() then
				Editor.MonacoPanel:AddLuaError(msg, line)
				Editor.MonacoPanel:SetStatus(Format("Error: %s at line %s", msg, line), Color(150, 0, 0), true)
			else
				Editor.MonacoPanel:AddLuaError(Format("[%s] %s", senderName, msg), line)
				Editor.MonacoPanel:SetStatus(Format("[%s] Error: %s at line %s", senderName, msg, line), Color(150, 0, 0), true)
			end
		elseif not hasError then
			local fb = Noir.RemoteFallbackSuffix(target)
			if targets ~= 1 then
				Editor.MonacoPanel:SetStatus(Format("[%i/%i] Ran on %s successfully%s", totalRan, targets, senderName, fb), Color(0, 150, 0), true)
			else
				Editor.MonacoPanel:SetStatus(Format("Ran on %s successfully%s", senderName, fb), Color(0, 150, 0), true)
			end
		end
	end, id, "run")

	local replPanel = Editor.Console.EnsureMainPanel()
	if replPanel then
		local sessionName = session.name
		local runStartTime = SysTime()
		local hasFocused = false
		Noir.Environment.RegisterHandler(function(sender, channelId, message, data)
			local done, returns = Noir.Environment.DecodeRunResult(data)
			if message == "run" and done and returns == "nil" then return end
			local displayname = Format("%s[%s]", sessionName, table.concat({string.match(id, "(%x%x)%x+(%x%x)$")}, ".."))
			if targets ~= 1 then displayname = displayname .. "-" .. (sender == Entity(0) and "SERVER" or tostring(sender)) end
			Noir.Utils.ForwardPanelMessage(replPanel, target, displayname, sender, channelId, message, data)
			-- Only steal focus for output that arrives right after the run.
			if not hasFocused and (SysTime() - runStartTime) < 1 then
				hasFocused = true
				Editor.Console.FocusMain()
			end
		end, id)
	end

	-- Self runs resolve instantly, so only a remote one needs an in-flight indicator.
	-- A SWEP/SENT warning below may override it, which is intended.
	if target ~= "self" then
		Editor.MonacoPanel:SetStatus(
			Format("Sending to %s...%s", Noir.TargetLabel(target), Noir.RemoteFallbackSuffix(target)),
			Color(70, 130, 200), true
		)
	end

	-- Flags the run so the target realm wraps the body in Start/End. Registering needs
	-- both realms, hence the nudge toward Shared.
	local entType = Editor.Session.GetEntType(session)
	local runOpts
	if entType then
		runOpts = {
			entType = entType,
			entClass = Editor.Session.GetEntClass(session),
			spawn = false
		}

		if target ~= "shared" then
			Editor.MonacoPanel:SetStatus(
				Format("%s tab: run on Shared to register on client + server", entType),
				Color(200, 150, 0), true
			)
		end
	end

	-- SendCode throws on an unreachable remote target. Execute runs from a keybind or
	-- the Monaco code callback, where an uncaught error would spam the console and leave
	-- the tab looking like it ran.
	local ok, err = pcall(Noir.SendCode, session.code, target, session.name, id, runOpts)
	if not ok then
		Editor.MonacoPanel:SetStatus(Format("Could not run: %s", tostring(err)), Color(150, 0, 0), true)
		session.runChannels[id] = nil
		Noir.Network.CloseChannel(id)
	end
end

function Editor.Run.UpdateCOH()
	if not coh or not Editor.ActiveSession then return end
	-- Console and SQL tabs push their own COH, so bail for them -- otherwise a Monaco
	-- validation event clobbers their title with editor stats.
	if not Editor.TabTypes.Get(Editor.ActiveSession).caps.monaco then return end
	local cohText = Format(
		"%d Tab(s) - Current: %s\n%d line(s)",
		#Editor.Sessions, Editor.ActiveSession.name, #string.Split(Editor.ActiveSession.code, "\n")
	)
	if Editor.MonacoPanel and Editor.MonacoPanel.LastReport then
		if Editor.MonacoPanel.LastReport.errors ~= 0 then
			cohText = cohText .. "; Contains errors :c"
		else
			cohText = cohText .. Format("; %d warning(s)", Editor.MonacoPanel.LastReport.warnings)
		end
	end

	coh.SendTypedMessage(Noir.Utils.CenterCOHTitle(cohText, "[Noir Editor]"))
end
