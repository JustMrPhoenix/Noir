local PANEL = {}
PANEL.SHOULD_VALIDATE = true
PANEL.VALIDATE_COOLDOWN = 0.5
-- Hacky rebind of the command palette to Ctrl+Shift+P, like VS Code.
PANEL.CUSTOM_JS = [[console.debug("Commiting keybind HACKS")
let keybind = editor._standaloneKeybindingService._getResolver()._lookupMap.get("editor.action.quickCommand")[0].resolvedKeybinding._chords[0];
keybind.ctrlKey = true;
keybind.shiftKey = true;
keybind.keyCode = 46; //monaco.KeyCode.KeyP
editor._standaloneKeybindingService.updateResolver();]]

local LANGUAGE_CHOICES = {
	{"Lua", "glua"},
	{"JS", "javascript"},
	{"JSON", "json"},
	{"HTML", "html"},
	{"CSS", "css"},
	{"SQLite", "sql"}
}
local LANGUAGE_LABELS = {}
for _, choice in ipairs(LANGUAGE_CHOICES) do
	LANGUAGE_LABELS[choice[2]] = choice[1]
end
local LANGUAGE_COMBO_WIDTH = 90
local addColumn = Noir.Utils.AddListColumn

function PANEL:Init()
	self:SetCookieName("NoirLuaEditor")
	self.HTMLPanel = self:Add("DHTML")
	self.HTMLPanel:Dock(FILL)
	self:SetupHTML()
	self.ErrorList = self:Add("DListView")
	self.ErrorList:Dock(BOTTOM)
	self.ErrorList:SetPaintBackground(false)
	self.ErrorList:SetMultiSelect(false)
	self.ErrorList:SetVisible(false)
	self.ErrorList:SetTall(0)
	local icon_column = addColumn(self.ErrorList, "")
	icon_column:SetMinWidth(16)
	icon_column:SetWidth(16)
	icon_column:SetMaxWidth(16)
	addColumn(self.ErrorList, "Message")
	addColumn(self.ErrorList, "Code"):SetMaxWidth(40)
	addColumn(self.ErrorList, "Line"):SetMaxWidth(25)
	self.ErrorList.DoDoubleClick = function(_, _, line)
		if not line.event then return end
		self:GotoLine(line.event.line)
	end

	self.StatusButton = self:Add("DButton")
	self.StatusButton:SetSkin("Noir")
	self.StatusButton:Dock(BOTTOM)
	self.StatusButton:SetHeight(20)
	self.StatusButton:SetColor(Color(255, 255, 255))
	self:SetStatus("Loading (Press here to reload)")
	self.StatusButton.DoClick = function()
		self.HTMLPanel:StopLoading()
		self:SetStatus("Loading (Press here to reload)")
		self:SetupHTML()
	end

	-- Positioned in OnSizeChanged so it sits over the status bar's right edge without
	-- fighting the docked layout.
	self.LanguageCombo = Noir.Utils.CreateLanguageCombo(self, LANGUAGE_CHOICES, function(langId)
		if self.SuppressLangSelect then return end
		self:SetLanguage(langId)
	end)

	self.Language = "glua"
	self.LanguageData = {}
	self.Code = ""
	self.LastEdit = CurTime()
	self.LastValidated = CurTime()
	self.Actions = {}
	self.LastReportEvents = {}
	self.Ready = false
end

function PANEL:RequestFocus()
	self.HTMLPanel:RequestFocus()
	if self.Ready then self:RunJS("if (window.editor) editor.focus();") end
end

-- Mirrors VS Code: if Monaco has anything Escape would clear, collapse it and stay
-- open, otherwise ask Lua to close the editor. The decision runs JS-side so there's no
-- async race on a cached selection count.
function PANEL:HandleEscape()
	if not self.Ready then
		if self.OnEscapeClose then self:OnEscapeClose() end
		return
	end

	self:RunJS([[(function(){
		var ed = window.editor;
		if (!ed) { gmodinterface.OnEscapeClose(); return; }
		var sels = ed.getSelections() || [];
		var clearable = sels.length > 1 || sels.some(function(s){
			return s.startLineNumber !== s.endLineNumber || s.startColumn !== s.endColumn;
		});
		if (clearable) {
			// setPosition removes secondary cursors and collapses the selection.
			ed.setPosition(ed.getPosition());
		} else {
			gmodinterface.OnEscapeClose();
		}
	})();]])
end

function PANEL:OnSizeChanged(w, h)
	if not IsValid(self.LanguageCombo) then return end
	self.LanguageCombo:SetSize(LANGUAGE_COMBO_WIDTH, 20)
	self.LanguageCombo:SetPos(w - LANGUAGE_COMBO_WIDTH - 14, h - 20)
end

-- glua enables luacheck validation; other languages skip it. Persisted on the session
-- so it survives reloads.
function PANEL:SetLanguage(langId)
	local session = Noir.Editor.ActiveSession
	if not session or Noir.Editor.Session.IsPanel(session) then return end
	self:RunJS("gmodinterface.SetLanguage(%q)", langId)
	self.Language = langId
	self.LanguageData = {}
	for _, v in pairs(self.avaliableLaungages or {}) do
		if v.id == langId then self.LanguageData = v end
	end

	session.language = langId
	Noir.Editor.Storage.QueueSave()
	self:ValidateCode()
end

function PANEL:UpdateLanguageCombo(langId)
	if not IsValid(self.LanguageCombo) then return end
	self.SuppressLangSelect = true
	self.LanguageCombo:SetValue(LANGUAGE_LABELS[langId] or langId or "Lua")
	self.SuppressLangSelect = false
end

function PANEL:SetStatus(text, color, prependTime)
	self.StatusButton:SetText((prependTime and Format("[%s] ", os.date("%H:%M:%S")) or "") .. text)
	self.StatusButton.BackgroundColor = color or self.StatusButton.BackgroundColor
end

function PANEL:RunJS(code, ...)
	local js = Format(code, ...)
	self.HTMLPanel:RunJavascript(js)
end

-- Both the editor's problem list and Monaco's markers. Anything that bails out of
-- validation has to come through here, or the previous tab's (or language's) findings
-- stay on screen as if they still applied.
function PANEL:ClearProblems()
	self.ErrorList:Clear()
	self.ErrorList:ClearSelection()
	self.LastReport = {errors = 0, warnings = 0, events = {}}
	self:SubmitLuaReport({})
end

function PANEL:ValidateCode()
	self.LastValidated = CurTime()
	if self.Code == "" then
		self:ClearProblems()
		self:SetStatus("Validated", Color(0, 150, 0))
		return
	end

	if self.Language ~= "glua" then
		self:ClearProblems()
		local langName = self.Language
		if self.LanguageData.aliases and #self.LanguageData.aliases then langName = self.LanguageData.aliases[1] end
		self:SetStatus(("No validation (%s)"):format(langName), Color(0, 150, 0), true)
		return
	end

	if not luacheck then
		self:ClearProblems()
		self:SetStatus("No validation: luacheck not found", Color(0, 150, 0), true)
		return
	end

	local succ, ret = pcall(function()
		local report = luacheck.get_report(self.Code)
		return luacheck.filter.filter({report})
	end)

	local events = succ and ret[1] or {}
	Noir.Debug("Validation", succ, events)
	if succ and #events > 0 then
		if #events == 1 and tostring(events[1].code)[1] == "0" then
			self:SetStatus(Format("Error: %s at line %s", events[1].msg, events[1].line), Color(150, 0, 0), true)
		elseif #events > 0 then
			self:SetStatus(Format("Has %i issue(s)", #events), Color(204, 167, 0), true)
		end
	elseif succ and #events == 0 then
		self:SetStatus("Validated. No issues", Color(0, 150, 0), true)
	end

	local reportInfo = {
		errors = 0,
		warnings = 0
	}

	if succ then
		local luaReportEvents = {}
		self.ErrorList:Clear()
		self.ErrorList:ClearSelection()
		for _, event in pairs(events) do
			local code = tostring(event.code)
			local isError = code[1] == "0"
			local message = luacheck.get_message(event)
			if isError then
				reportInfo.errors = reportInfo.errors + 1
			else
				reportInfo.warnings = reportInfo.warnings + 1
			end

			local reportEvent = {
				message = message,
				isError = isError,
				line = event.line,
				startColumn = event.column,
				endColumn = event.end_column,
				luacheckCode = code,
			}

			table.insert(luaReportEvents, reportEvent)
			local icon = vgui.Create("DImage", self.ErrorList)
			icon:SetImage(isError and "icon16/cancel.png" or "icon16/error.png")
			local line = self.ErrorList:AddLine(icon, message, code, event.line)
			line.event = reportEvent
		end

		reportInfo.events = luaReportEvents
		self.LastReport = reportInfo
		self:SubmitLuaReport(luaReportEvents)
	else
		self:ClearProblems()
	end

	if self.OnValidation then self:OnValidation(succ, reportInfo) end
end

function PANEL:SubmitLuaReport(events)
	self.LastReportEvents = events
	self:RunJS([[gmodinterface.SubmitLuaReport(%s)]], util.TableToJSON({
		events = events
	}))
end

function PANEL:AddLuaError(msg, errorLine)
	local icon = vgui.Create("DImage", self.ErrorList)
	icon:SetImage("icon16/cancel.png")
	local line = self.ErrorList:AddLine(icon, msg, "", errorLine)
	local reportEvent = {
		message = msg,
		isError = true,
		line = tonumber(errorLine),
		startColumn = 0,
		endColumn = 100,
		luacheckCode = "000"
	}

	line.event = reportEvent
	Noir.Debug("AddLuaError", reportEvent, line, msg)
	table.insert(self.LastReportEvents, reportEvent)
	self:SubmitLuaReport(self.LastReportEvents)
end

function PANEL:ToggleErrorList()
	local isVisible = not self.ErrorList:IsVisible()
	self.ErrorList:SetVisible(isVisible)
	self.ErrorList:SetTall(isVisible and 100 or 0)
	self:InvalidateLayout()
end

function PANEL:JS_OnReady()
	self:RunJS(Noir.Autocomplete.GetJSWithState("Client"))
	self:RunJS(self.CUSTOM_JS)
	-- Monaco only makes a `@path/to/file.lua` reference clickable once it has asked
	-- whether the file exists; answers are cached JS-side.
	self:RunJS("gmodinterface.EnableLinkValidation()")
	self:SetStatus("Ready", Color(0, 150, 0))
	self.Ready = true
	self.StatusButton.DoClick = function() self:ToggleErrorList() end
	if self.OnReady then self:OnReady() end
end

function PANEL:JS_OnEscapeClose()
	if self.OnEscapeClose then self:OnEscapeClose() end
end

function PANEL:JS_OnCode(code)
	self.Code = code
	self.LastEdit = CurTime()
	if self.OnCode then self:OnCode(code) end
end

function PANEL:Think()
	if self.SHOULD_VALIDATE and self.LastEdit + self.VALIDATE_COOLDOWN < CurTime() and self.LastValidated < self.LastEdit then
		self:ValidateCode()
	end
end

function PANEL:OnLog(...)
	Noir.Msg("[", Color(0, 0, 150), "Editor", Color(255, 255, 255), "] ", ..., "\n")
end

function PANEL:AddJSCallback(name)
	self.HTMLPanel:AddFunction("gmodinterface", name, function(...)
		Noir.Debug("JS Callback: " .. name, ...)
		self["JS_" .. name](self, ...)
	end)
end

function PANEL:AddAction(id, label, callback, keyBindings)
	self.Actions[id] = callback
	if isstring(keyBindings) then keyBindings = {keyBindings} end
	self:RunJS([[gmodinterface.AddAction(%s)]], util.TableToJSON({
		id = id,
		label = label,
		keyBindings = keyBindings
	}))
end

function PANEL:JS_OnAction(id)
	if self.OnAction then self:OnAction(id) end
	self.Actions[id](self, id)
end

function PANEL:SetCode(code, keepViewState)
	keepViewState = keepViewState or false
	self:RunJS([[gmodinterface.SetCode("%s", %s)]], code:JavascriptSafe(), keepViewState)
end

function PANEL:SetSessionCode(sessionName, code)
	self:RunJS([[gmodinterface.SetSessionCode("%s", "%s")]], sessionName:JavascriptSafe(), code:JavascriptSafe())
end

function PANEL:AddSnippet(name, code)
	self:RunJS([[gmodinterface.AddSnippet("%s","%s")]], name:JavascriptSafe(), code:JavascriptSafe())
end

function PANEL:RenameSession(newName, oldName)
	oldName = oldName or ""
	self:RunJS([[gmodinterface.RenameSession("%s","%s")]], newName:JavascriptSafe(), oldName:JavascriptSafe())
end

function PANEL:SetSession(sessionName)
	self:RunJS([[gmodinterface.SetSession("%s")]], sessionName:JavascriptSafe())
end

function PANEL:GotoLine(line)
	self:RunJS("gmodinterface.GotoLine(%s)", line)
end

function PANEL:CreateSession(session)
	self:RunJS([[gmodinterface.CreateSession(%s)]], util.TableToJSON(session))
end

function PANEL:CloseSession(sessionName, switchTo)
	switchTo = switchTo or ""
	self:RunJS([[gmodinterface.CloseSession("%s","%s")]], sessionName:JavascriptSafe(), switchTo:JavascriptSafe())
end

function PANEL:LoadSessions(sessions, newActive)
	newActive = newActive or ""
	self:RunJS([[gmodinterface.LoadSessions(%s,"%s")]], util.TableToJSON(sessions), newActive:JavascriptSafe())
end

-- PLEASE NOTE: This function DOES NOT return sessions
function PANEL:GetSessions()
	self:RunJS([[gmodinterface.GetSessions()]])
end

-- GetSessions calls SaveSession first, so the active session's `code` is the live
-- editor value. The run path needs this because OnCode is async over the DHTML bridge,
-- so a run right after a paste would otherwise read the pre-paste value. Calls back
-- with nil if Monaco isn't ready.
function PANEL:WithFreshSessions(callback)
	if not self.Ready then callback(nil) return end
	self.SessionsCallbacks = self.SessionsCallbacks or {}
	table.insert(self.SessionsCallbacks, callback)
	self:GetSessions()
end

function PANEL:JS_OnSessions(sessions)
	if self.OnSessions then self:OnSessions(sessions) end
	if self.SessionsCallbacks and #self.SessionsCallbacks > 0 then
		local callbacks = self.SessionsCallbacks
		self.SessionsCallbacks = {}
		for _, cb in ipairs(callbacks) do cb(sessions) end
	end
end

function PANEL:JS_OnSessionSet(session)
	self.Language = session.language
	if self.avaliableLaungages then
		for _, v in pairs(self.avaliableLaungages) do
			if v.id == session.language then self.LanguageData = v end
		end
	end

	self:UpdateLanguageCombo(session.language)
	if self.OnSessionSet then self:OnSessionSet(session) end
	self:JS_OnCode(session.code)
	-- Straight away rather than on the edit cooldown: the list on screen still belongs
	-- to the tab we just left.
	self:ValidateCode()
end

function PANEL:JS_OnLanguages(_, languages)
	self.avaliableLaungages = languages
end

function PANEL:JS_OnFileExistsRequest(path, requestId)
	self:ProvideFileExists(requestId, Noir.Utils.FileReadable("GAME", path))
end

function PANEL:ProvideFileExists(requestId, exists)
	self:RunJS("gmodinterface.ProvideFileExists(%d, %s)", requestId, exists and "true" or "false")
end

-- Called after files are created or deleted, so a stale "missing" answer doesn't keep
-- a valid reference un-clickable.
function PANEL:ClearFileExistsCache()
	if not self.Ready then return end
	self:RunJS("gmodinterface.ClearFileExistsCache()")
end

function PANEL:JS_OnThemesLoaded()
end

function PANEL:SetAlpha(alpha)
	if not self.Ready then return end
	alpha = alpha / 255
	self:RunJS([[document.getElementsByTagName("body")[0].style.opacity = %f]], alpha)
end

function PANEL:SetupHTML()
	self.URL = Noir.Utils.MonacoURL()
	self.HTMLPanel:OpenURL(self.URL)
	self.HTMLPanel:RunJavascript([[window.__noirOrigConsole = { log: console.log, warn: console.warn, debug: console.debug, error: console.error };]])
	self.HTMLPanel:RunJavascript(Noir.JSRuntime)
	self:AddJSCallback("OnReady")
	Noir.Utils.WireHTMLConsole(self.HTMLPanel, function(...) self:OnLog(...) end)
	self.HTMLPanel:AddFunction("gmodinterface", "OpenURL", function(url)
		Noir.Debug("OpenURL", url)
		if self.OnOpenURL then
			self:OnOpenURL(url)
		elseif Noir.Editor then
			Noir.Editor.OpenURL(url)
		else
			gui.OpenURL(url)
		end
	end)

	self:AddJSCallback("OnCode")
	self:AddJSCallback("OnAction")
	self:AddJSCallback("OnEscapeClose")
	self:AddJSCallback("OnSessions")
	self:AddJSCallback("OnSessionSet")
	self:AddJSCallback("OnLanguages")
	self:AddJSCallback("OnThemesLoaded")
	self:AddJSCallback("OnFileExistsRequest")
end

vgui.Register("NoirMonacoEditor", PANEL, "EditablePanel")
