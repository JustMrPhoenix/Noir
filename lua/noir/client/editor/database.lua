local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.Database = Editor.Database or {}
Editor.Database.Sessions = Editor.Database.Sessions or {}
Editor.Database.Counter = Editor.Database.Counter or 0

-- A NoirReplPanel locked to SQLite. It inherits the whole REPL and only layers on the
-- SQL-specific behaviour, so the base REPL stays language-agnostic: the sql model and
-- prompt, a single-realm target selector, and live table/column completions fed from
-- the target realm's cached DB schema.
local SQLREPL = {}
SQLREPL.Base = "NoirReplPanel"

function SQLREPL:Init()
	self.BaseClass.Init(self)
	self.SingleRealm = true -- FillMenu drops clients/shared: a query hits one DB
	if IsValid(self.LanguageCombo) then self.LanguageCombo:SetVisible(false) end

	-- SwitchLanguage from the default glua resets output/history/autocomplete and
	-- swaps the prompt to "sql>".
	local function applySQL()
		if not IsValid(self) then return end
		self:SwitchLanguage("sql")
		self:RunJS("if (replinterface.EnableDynamicAutocomplete) replinterface.EnableDynamicAutocomplete(500)")
	end

	if self.Ready then
		applySQL()
	else
		local prev = self.OnReady
		self.OnReady = function(p)
			if prev then prev(p) end
			applySQL()
		end
	end
end

function SQLREPL:SetupHTML()
	self.BaseClass.SetupHTML(self)
	self:AddJSCallback("OnAutocompleteRequest")
end

-- BuildCompletions warms the schema cache and returns {} until it's ready, so the
-- frontend falls back to its static list in the meantime.
function SQLREPL:JS_OnAutocompleteRequest(context, requestId)
	context = context or {}
	local items = context.language == "sql" and Noir.DB.BuildCompletions(self.Target or "self", context) or {}
	local json = #items > 0 and util.TableToJSON(items) or "[]"
	self:RunJS("if (window.replinterface && replinterface.ProvideAutocompleteItems) replinterface.ProvideAutocompleteItems(%d, %s)", requestId, json)
end

vgui.Register("NoirSqlReplPanel", SQLREPL, "NoirReplPanel")

-- The SQL tab: a bespoke per-session panel rather than a Monaco document, hosting a
-- NoirSqlReplPanel with its OnCode re-pointed at DB queries, above a DListView of the
-- returned rows.
local PANEL = {}

function PANEL:Paint(w, h)
	surface.SetDrawColor(36, 36, 36)
	surface.DrawRect(0, 0, w, h)
end

function PANEL:Init()
	local divider = vgui.Create("DVerticalDivider", self)
	divider:Dock(FILL)
	divider:SetTopHeight(220)
	divider:SetTopMin(80)
	divider:SetBottomMin(80)
	divider:SetDividerHeight(6)
	self.Divider = divider

	-- Parented to the divider explicitly: SetTop only positions the child.
	local repl = vgui.Create("NoirSqlReplPanel", divider)
	-- Setting the instance field shadows PANEL:OnCode, routing submitted lines to our
	-- query runner instead of the Lua run channel.
	repl.OnCode = function(_, code) self:RunSQL(code, true) end
	-- The DHTML doesn't inherit the frame's alpha, so without this, clicking into it
	-- leaves the whole editor dimmed.
	Editor.WireFocusAlpha(repl.HTMLPanel)
	self.ReplPanel = repl
	divider:SetTop(repl)

	self:BuildResults({columns = {}, rows = {}})
end

function PANEL:RequestFocus()
	if IsValid(self.ReplPanel) then self.ReplPanel:RequestFocus() end
end

-- DListView has no clean "drop all columns" call, so the whole list is rebuilt per
-- query.
function PANEL:BuildResults(res)
	if IsValid(self.ResultsTable) then self.ResultsTable:Remove() end
	local list = vgui.Create("DListView", self.Divider)
	list:SetSkin("Noir")
	list:SetMultiSelect(false)
	local columns = res.columns or {}
	if #columns == 0 then
		list:AddColumn("result")
	else
		for _, col in ipairs(columns) do
			list:AddColumn(col)
		end
	end

	for _, row in ipairs(res.rows or {}) do
		local cells = {}
		for i, col in ipairs(columns) do
			local v = row[col]
			cells[i] = v == nil and "" or tostring(v)
		end

		list:AddLine(unpack(cells))
	end

	self.ResultsTable = list
	self.Divider:SetBottom(list)
end

-- `asAnswer` closes the REPL's input fold, so it's set for a typed submission and
-- clear for a programmatic run, which echoes the query as plain output instead.
function PANEL:RunSQL(code, asAnswer)
	local repl = self.ReplPanel
	code = isstring(code) and code or ""
	if string.Trim(code) == "" then
		if asAnswer then
			repl.AnswerPending = true
			repl:AppendAnswer("")
		end

		return
	end

	-- Only typed submissions enter the history; a programmatic run isn't user input.
	if asAnswer then
		repl.AnswerPending = true
		Editor.Storage.AddReplHistory(repl.Language or "sql", code)
	end

	local target = repl.Target or "self"
	Noir.DB.SendQuery(target, code, function(res) self:ShowResult(res, asAnswer) end)
end

function PANEL:ShowResult(res, asAnswer)
	res = res or {}
	local repl = self.ReplPanel
	if not IsValid(repl) then return end
	if not res.ok then
		repl:SetStatus("SQL error", Color(150, 0, 0), true)
		local segs = {"--[[sql]] ", Color(230, 120, 120), tostring(res.error or "error"), false}
		if asAnswer then repl:AppendColoredAnswer(segs) else repl:AppendColored(segs) end
		self:BuildResults({columns = {}, rows = {}})
		return
	end

	local count = res.rowCount or 0
	local summary = res.message or Format("%d row%s", count, count == 1 and "" or "s")
	repl:SetStatus(summary, Color(0, 150, 0), true)
	local line = "--[[sql]] " .. summary
	if asAnswer then repl:AppendAnswer(line) else repl:AppendText(line) end
	self:BuildResults(res)
end

vgui.Register("NoirDatabaseTab", PANEL, "DPanel")

-- Session lifecycle, mirroring Editor.Console. SQL tabs are transient -- see
-- persistence.lua.

-- Applied to the REPL's Target eagerly so a query fires on the right realm even before
-- the frontend is ready, then reflected in the combobox once it is.
function Editor.Database.SetPanelTarget(panel, target)
	local repl = panel.ReplPanel
	if not IsValid(repl) then return end
	repl.Target = target -- source of truth for RunSQL, set eagerly
	Noir.DB.PrefetchSchema(target)
	local function apply()
		if not IsValid(repl) then return end
		if isstring(target) then
			repl:ApplyTarget(target)
		elseif IsValid(target) and target:IsPlayer() then
			repl:SetTarget(target:Nick(), target, target:IsSuperAdmin() and "icon16/user_suit.png" or "icon16/user.png")
		end
	end

	if repl.Ready then
		apply()
	else
		local prev = repl.OnReady
		repl.OnReady = function(p)
			if prev then prev(p) end
			apply()
		end
	end
end

-- Driven by the sql tab type's Build, for both live create and session restore.
-- `target` overrides the panel's run realm, defaulting to session.target.
function Editor.Database.BuildPanel(session, parent, target)
	parent = parent or Editor.Frame
	if not IsValid(parent) then return end
	local panel = vgui.Create("NoirDatabaseTab", parent)
	panel:DockMargin(0, 0, -5, -5)
	panel:Dock(FILL)
	panel:SetVisible(false)
	panel.Session = session
	panel.ReplPanel.Session = session
	session.DBPanel = panel
	Editor.Database.Sessions[session.name] = session
	Editor.Database.SetPanelTarget(panel, target or session.target or "self")
	return panel
end

function Editor.Database.CreateTab(name, target)
	target = target or "self"
	if not name then
		Editor.Database.Counter = Editor.Database.Counter + 1
		name = "SQL " .. Editor.Database.Counter
	end

	if Editor.SessionsByName[name] then
		Editor.Tab.SetActive(name)
		return Editor.SessionsByName[name]
	end

	local session = {
		name = name,
		code = "",
		sessionType = Editor.SessionType.SQL,
		SavedCode = "",
		target = isstring(target) and target or "self"
	}

	Editor.Tab.Open(session)
	-- A live Player target can't be persisted, so session.target stays "self" and the
	-- real target is applied to the freshly built panel.
	if not isstring(target) and IsValid(session.DBPanel) then
		Editor.Database.SetPanelTarget(session.DBPanel, target)
	end

	return session
end

function Editor.Database.NewTab(target)
	Editor.Show()
	local session = Editor.Database.CreateTab(nil, target)
	Editor.Tab.SetActive(session.name)
	return session
end

-- The active tab if it's SQL, else the first open SQL tab, else nil.
function Editor.Database.GetReuseSession()
	if Editor.ActiveSession and Editor.ActiveSession.sessionType == Editor.SessionType.SQL then
		return Editor.ActiveSession
	end

	for _, s in ipairs(Editor.Sessions) do
		if s.sessionType == Editor.SessionType.SQL then return s end
	end
end

-- Reuses an open SQL tab where there is one, points it at `target`, then echoes and
-- runs the query. Used by the schema tree's double-click action.
function Editor.Database.OpenQueryTab(target, query, runNow)
	Editor.Show()
	local session = Editor.Database.GetReuseSession() or Editor.Database.CreateTab(nil, target)
	Editor.Tab.SetActive(session.name)
	local panel = session.DBPanel
	if IsValid(panel) and target then Editor.Database.SetPanelTarget(panel, target) end
	if runNow and IsValid(panel) and isstring(query) then
		panel.ReplPanel:AppendText("-- " .. query)
		panel:RunSQL(query, false)
	end

	return session
end

-- A bespoke per-session panel with none of the editor capabilities.
Editor.TabTypes.Register(Editor.SessionType.SQL, {
	caps = {},
	Icon = function() return "icon16/database.png" end,
	Build = function(session, parent) Editor.Database.BuildPanel(session, parent, session.target) end,
	Activate = function(session)
		if IsValid(session.DBPanel) then
			session.DBPanel:SetVisible(true)
			session.DBPanel:RequestFocus()
		end
	end,
	UpdateCOH = function(session)
		if IsValid(session.DBPanel) and IsValid(session.DBPanel.ReplPanel) then
			session.DBPanel.ReplPanel:UpdateCOH()
		end
	end,
	Deactivate = function(session)
		if IsValid(session.DBPanel) then session.DBPanel:SetVisible(false) end
	end,
	Destroy = function(session)
		if IsValid(session.DBPanel) then session.DBPanel:Remove() end
		session.DBPanel = nil
		Editor.Database.Sessions[session.name] = nil
	end,
	SetAlpha = function(session, alpha)
		if IsValid(session.DBPanel) and IsValid(session.DBPanel.ReplPanel) then
			session.DBPanel.ReplPanel:SetAlpha(alpha)
		end
	end,
	IsReady = function(session)
		local panel = session.DBPanel
		return not IsValid(panel) or not IsValid(panel.ReplPanel) or panel.ReplPanel.Ready
	end
})

return Editor.Database
