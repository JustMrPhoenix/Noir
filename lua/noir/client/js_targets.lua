local JSTargets = Noir.JSTargets or {}
Noir.JSTargets = JSTargets

-- Eval id -> callback(kind, text). An id is only live between sending the snippet and
-- its terminal result, so nothing accumulates here.
JSTargets.Routes = JSTargets.Routes or {}
-- Probed document.title/location.href, keyed weakly so a closed panel drops out.
JSTargets.Info = JSTargets.Info or setmetatable({}, {__mode = "k"})
JSTargets.Counter = JSTargets.Counter or 0
JSTargets.PanelCount = JSTargets.PanelCount or 0

-- A result that never arrives (the page navigated or never loaded) would otherwise
-- pin its callback forever.
local ROUTE_TTL = 60
local PROBE_TTL = 5

JSTargets.Icons = {
	this = "icon16/application_xp_terminal.png",
	new = "icon16/application_add.png",
	panel = "icon16/application.png",
	lua = "icon16/script_code.png"
}

local menuTextColor = Color(200, 200, 200)

-- Method presence proves nothing here: every panel shares one metatable, so even a
-- DLabel answers to RunJavascript. The engine class name is the real test, and both a
-- derma DHTML and a bare engine HTML panel report "HtmlPanel".
function JSTargets.IsHTMLPanel(value)
	if not ispanel(value) or not IsValid(value) then return false end
	local class = value:GetClassName()
	return isstring(class) and (class:lower():find("html", 1, true) ~= nil or class == "Awesomium")
end

local function dispatch(id, kind, text)
	local route = JSTargets.Routes[id]
	if not route then return end
	-- An eval emits its console output first and then exactly one terminal result,
	-- after which the console detour is undone and nothing else can arrive.
	if kind == "return" or kind == "ERROR" then JSTargets.Routes[id] = nil end
	route(kind, text)
end

local function addRoute(callback, ttl)
	local id = "noirjs" .. JSTargets.Counter
	JSTargets.Counter = JSTargets.Counter + 1
	JSTargets.Routes[id] = callback
	timer.Simple(ttl, function() JSTargets.Routes[id] = nil end)
	return id
end

-- Installs the JS runtime and the result bridge. Both are cheap and the page may have
-- navigated since the last run, so this runs before every eval rather than once.
-- Returns false for a panel that can't call back into Lua.
function JSTargets.Prepare(panel)
	panel:RunJavascript(Noir.JSRuntime)
	if not isfunction(panel.AddFunction) then return false end
	panel:AddFunction("noirjs", "OnResult", dispatch)
	return true
end

-- Runs `code` in `panel`, streaming its console output and terminal result to
-- onResult(kind, text). Returns false when the panel can't report back, having run the
-- code anyway.
function JSTargets.Eval(panel, code, onResult)
	if not JSTargets.Prepare(panel) then
		panel:RunJavascript(code)
		return false
	end

	panel:RunJavascript(Noir.BuildJSEval(addRoute(onResult, ROUTE_TTL), code, true))
	return true
end

-- The editor's fire-and-forget counterpart: output goes to the page's own console,
-- which chromium prints to the game console.
function JSTargets.Run(panel, code)
	JSTargets.Prepare(panel)
	panel:RunJavascript(Noir.BuildJSEditorRun(code))
end

-- `ownPanel` is what a "this" target resolves to. Returns panel, or nil + reason.
function JSTargets.Resolve(target, ownPanel)
	local kind = target and target.kind or "this"
	if kind == "this" then
		if not JSTargets.IsHTMLPanel(ownPanel) then return nil, "this view has no HTML panel" end
		return ownPanel
	elseif kind == "panel" then
		if not JSTargets.IsHTMLPanel(target.panel) then return nil, "the selected panel no longer exists" end
		return target.panel
	elseif kind == "lua" then
		local ok, results = Noir.EvalCode(target.expr, "Noir.JSTargets")
		if not ok then return nil, Format("target expression failed: %s", tostring(results)) end
		local value = results[1]
		if not JSTargets.IsHTMLPanel(value) then
			return nil, Format("target expression did not return an HTML panel (got %s)", type(value))
		end

		return value
	end

	return nil, Format("unknown target kind '%s'", tostring(kind))
end

-- What owns the panel identifies it better than the panel itself does: every HTML
-- panel is a "DHTML" with the engine class "HtmlPanel", but its host is a DFrame with
-- a title or a named derma class (NoirReplPanel, ECChatTab, ...).
local function hostLabel(panel)
	local parent = panel:GetParent()
	local hops = 0
	while IsValid(parent) and hops < 5 do
		if isfunction(parent.GetTitle) then
			local title = parent:GetTitle()
			if isstring(title) and title ~= "" then return title end
		end

		if isstring(parent.ClassName) and parent.ClassName ~= "" then return parent.ClassName end
		parent = parent:GetParent()
		hops = hops + 1
	end

	return panel.ClassName or panel:GetClassName() or "HTML"
end

-- The tail is the part that tells two pages of one site apart, so overlong URLs lose
-- their front rather than their end. SetHTML pages have a base64 blob for a URL.
local function shortURL(url)
	if not isstring(url) or url == "" or url == "about:blank" then return end
	if url:find("^html/%?") or url:find("^data:") then return "inline html" end
	url = url:gsub("^%a+://", "")
	if #url > 32 then url = "..." .. url:sub(-29) end
	return url
end

local function shortTitle(title)
	if not isstring(title) or title == "" then return end
	if #title > 32 then title = title:sub(1, 29) .. "..." end
	return title
end

function JSTargets.Describe(panel)
	if not IsValid(panel) then return "(panel closed)" end
	local info = JSTargets.Info[panel] or {}
	local w, h = panel:GetSize()
	local detail = {}
	detail[#detail + 1] = shortTitle(info.title)
	detail[#detail + 1] = shortURL(info.url)
	detail[#detail + 1] = Format("%dx%d", w, h)
	if not panel:IsVisible() then detail[#detail + 1] = "hidden" end
	return Format("%s (%s)", hostLabel(panel), table.concat(detail, ", "))
end

-- `maxLen` trims the result for a narrow combobox or a menu entry; the full text is
-- still worth showing in a tooltip.
function JSTargets.Label(target, thisLabel, maxLen)
	local kind = target and target.kind or "this"
	local label
	if kind == "this" then
		label = thisLabel or "This view"
	elseif kind == "panel" then
		label = IsValid(target.panel) and (target.label or JSTargets.Describe(target.panel)) or "(panel closed)"
	elseif kind == "lua" then
		label = "Lua: " .. tostring(target.expr)
	else
		label = tostring(kind)
	end

	if maxLen and #label > maxLen then label = label:sub(1, maxLen - 3) .. "..." end
	return label
end

function JSTargets.Icon(target)
	return JSTargets.Icons[target and target.kind or "this"] or JSTargets.Icons.this
end

-- There is no registry of live panels, so the tree is walked from the root.
function JSTargets.Discover()
	local found = {}
	local function walk(panel, depth)
		if depth > 32 then return end
		for _, child in ipairs(panel:GetChildren()) do
			if JSTargets.IsHTMLPanel(child) then found[#found + 1] = child end
			walk(child, depth + 1)
		end
	end

	walk(vgui.GetWorldPanel(), 0)
	return found
end

-- document.title/location.href can only be read from inside the page, so a listing
-- fills them in asynchronously.
function JSTargets.Probe(panel, onInfo)
	if not isfunction(panel.AddFunction) then return end
	JSTargets.Prepare(panel)
	local id = addRoute(function(kind, text)
		if kind ~= "return" then return end
		local info = util.JSONToTable(text or "")
		if not istable(info) or not IsValid(panel) then return end
		JSTargets.Info[panel] = info
		if onInfo then onInfo(info) end
	end, PROBE_TTL)

	panel:RunJavascript(Noir.BuildJSEval(id, "JSON.stringify({title: document.title, url: location.href})", false))
end

-- A blank page to throw output at, as a standalone window.
function JSTargets.NewPanel()
	JSTargets.PanelCount = JSTargets.PanelCount + 1
	local name = "JS Panel " .. JSTargets.PanelCount
	local frame = Noir.Utils.CreateNoirWindow("Noir " .. name, 640, 480)
	-- An output surface: keyboard focus stays with whatever opened it.
	frame:SetKeyboardInputEnabled(false)
	local html = frame:Add("DHTML")
	html:Dock(FILL)
	html:SetHTML(Format(
		[[<!DOCTYPE html><html><head><meta charset="utf-8"><title>%s</title></head>]] ..
		[[<body style="margin:0;background:#1e1e1e;color:#ddd;font:13px sans-serif"></body></html>]],
		name
	))

	JSTargets.Prepare(html)
	return html, name
end

function JSTargets.PromptLua(current, onSelect)
	local default = (current and current.kind == "lua" and current.expr) or "Noir.Editor.MonacoPanel.HTMLPanel"
	Derma_StringRequest(
		"JavaScript target", "Lua expression returning an HTML panel", default,
		function(text)
			text = string.Trim(text or "")
			if text == "" then return end
			local target = {kind = "lua", expr = text}
			-- Resolved now so a typo surfaces here rather than at run time. It is
			-- re-resolved on every run, so a panel built later still works.
			local panel, err = JSTargets.Resolve(target)
			if not panel then
				Derma_Message("Could not resolve target:\n" .. err, "JavaScript target", "Ok"):SetSkin("Noir")
				return
			end

			onSelect(target)
		end
	):SetSkin("Noir")
end

-- Points whichever JavaScript surface the editor is focused on at `target`: a console
-- tab's REPL, the active Monaco tab, or a standalone REPL window. Returns false and a
-- reason when there is nothing JavaScript-shaped to point. Used by the Panel Explorer.
function JSTargets.SetOnActiveTab(target)
	local Editor = Noir.Editor
	local session = Editor and Editor.ActiveSession
	local repl = session and session.ReplPanel
	if IsValid(repl) then
		if repl.Language ~= "javascript" then return false, Format("console '%s' isn't in JavaScript mode", session.name) end
		repl:SetJSTarget(target)
		return true, session.name
	end

	if session and session.language == "javascript" then
		Editor.Run.SetJSTarget(session, target)
		return true, session.name
	end

	local standalone = Noir.ReplFrame and Noir.ReplFrame.Repl
	if IsValid(standalone) and standalone.Language == "javascript" then
		standalone:SetJSTarget(target)
		return true, "REPL"
	end

	if session then return false, Format("tab '%s' isn't a JavaScript tab", session.name) end
	return false, "no JavaScript tab or console is open"
end

-- Fills `menu` with the target choices. opts: {current, thisLabel, onSelect}.
function JSTargets.FillMenu(menu, opts)
	local onSelect = opts.onSelect
	Noir.Utils.AddMenuOption(menu, opts.thisLabel or "This view", function()
		onSelect({kind = "this"})
	end, JSTargets.Icons.this)

	Noir.Utils.AddMenuOption(menu, "New empty panel", function()
		local panel, name = JSTargets.NewPanel()
		onSelect({kind = "panel", panel = panel, label = name})
	end, JSTargets.Icons.new)

	local panels = JSTargets.Discover()
	local submenu, option = menu:AddSubMenu(Format("HTML panels (%d)", #panels))
	option:SetIcon(JSTargets.Icons.panel)
	option:SetTextColor(menuTextColor)
	submenu:SetDeleteSelf(false)
	submenu:SetSkin("Noir")
	if #panels == 0 then
		Noir.Utils.AddMenuOption(submenu, "None found", function() end):SetDisabled(true)
	end

	for _, panel in ipairs(panels) do
		local entry = Noir.Utils.AddMenuOption(submenu, JSTargets.Describe(panel), function()
			onSelect({kind = "panel", panel = panel, label = JSTargets.Describe(panel)})
		end, JSTargets.Icons.panel)

		-- The page title only comes back asynchronously, so the entry relabels itself
		-- while the menu is still open.
		JSTargets.Probe(panel, function()
			if not IsValid(entry) then return end
			entry:SetText(JSTargets.Describe(panel))
			if IsValid(submenu) then submenu:InvalidateLayout(true) end
		end)
	end

	Noir.Utils.AddMenuOption(menu, "Lua expression...", function()
		JSTargets.PromptLua(opts.current, onSelect)
	end, JSTargets.Icons.lua)

	-- The explorer sets the target on the active tab itself, which is the tab this menu
	-- was opened from.
	if not Noir.PanelExplorer then return end
	Noir.Utils.AddMenuOption(menu, "Find in Panel Explorer...", function()
		Noir.PanelExplorer.Open()
	end, "icon16/layout.png")
end
