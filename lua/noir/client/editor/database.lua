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
	-- No BaseClass.Init call: vgui.Create builds the base panel first and runs its Init
	-- itself, so calling it again would leave a second DHTML, status bar and target
	-- combobox behind. That pass resolved methods against the base, though, so the
	-- callback our SetupHTML override adds has to be registered here.
	self:AddJSCallback("OnAutocompleteRequest")
	self.SingleRealm = true -- FillMenu drops clients/shared: a query hits one DB
	if IsValid(self.LanguageCombo) then self.LanguageCombo:SetVisible(false) end

	-- Claimed before anything can run, not switched into later. Going through
	-- SwitchLanguage would prompt ("Switching language clears this console") as soon as
	-- the tab had echoed a query, because JS_OnReady flushes buffered output before it
	-- fires OnReady -- and accepting the prompt would then Reset() that output away.
	self.Language = "sql"

	-- The frontend half of the same thing, once the page can receive it. JS_OnReady has
	-- already loaded the Lua autocomplete state by this point, so it's reset here.
	local function applySQL()
		if not IsValid(self) then return end
		self:RunJS("replinterface.SetLanguage(%q)", "sql")
		self:RunJS("replinterface.ResetAutocompletion()")
		self:RunJS("if (replinterface.EnableDynamicAutocomplete) replinterface.EnableDynamicAutocomplete(500)")
		self:UpdateTargetCombo()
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

-- Only reached when the status button reloads the page; the first pass goes through
-- the base's own Init.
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
-- NoirSqlReplPanel with its OnCode re-pointed at DB queries, above a NoirDBGrid of the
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

	local grid = vgui.Create("NoirDBGrid", divider)
	grid.OnLog = function(_, text) self:Echo(text) end
	grid.OnFollow = function(_, query) self:Echo("-- " .. query) self:RunSQL(query, false) end
	grid.OnApplied = function(_, res, stmts) self:OnBatchApplied(res, stmts) end
	self.Grid = grid
	divider:SetBottom(grid)
end

function PANEL:RequestFocus()
	if IsValid(self.ReplPanel) then self.ReplPanel:RequestFocus() end
end

function PANEL:Echo(text)
	if IsValid(self.ReplPanel) then self.ReplPanel:AppendText(text) end
end

function PANEL:GetTarget()
	return IsValid(self.ReplPanel) and self.ReplPanel.Target or "self"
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

	self.LastQuery = code
	local target = self:GetTarget()
	local schema = Noir.DB.GetCachedSchema(target)
	if schema then
		self:Dispatch(code, asAnswer, target, schema)
		return
	end

	-- Editability is decided from the schema, so a cold cache is worth one round-trip
	-- before the query itself.
	Noir.DB.SendSchema(target, function(fetched)
		if IsValid(self) then self:Dispatch(code, asAnswer, target, fetched or {tables = {}}) end
	end)
end

-- Re-runs whatever produced the current grid, used to refresh after applying edits.
function PANEL:Refresh()
	if self.LastQuery then self:RunSQL(self.LastQuery, false) end
end

function PANEL:Dispatch(code, asAnswer, target, schema)
	local name = Noir.DB.AnalyzeSelect(code)
	local tbl = name and Noir.DB.FindTable(schema, name)
	-- Carrying the rowid is what lets the grid key an UPDATE back to a row the user
	-- never selected a key for.
	local query = (tbl and tbl.rowid) and Noir.DB.AddRowIdToSelect(code) or code

	Noir.DB.SendQuery(target, query, function(res)
		if not IsValid(self) then return end
		res = res or {}
		-- A failure on a rewritten query may be the rewrite's fault, so the user's own
		-- query gets a read-only second chance before the error is reported.
		if not res.ok and query ~= code then
			Noir.DB.SendQuery(target, code, function(plain)
				if IsValid(self) then self:ShowResult(plain, asAnswer, {target = target, schema = schema, tableName = name, query = code}) end
			end)

			return
		end

		-- DDL and writes typed into the REPL can invalidate what the grid and
		-- autocomplete believe the schema to be.
		if res.ok and not name then Noir.DB.InvalidateSchema(target) end
		self:ShowResult(res, asAnswer, {target = target, schema = schema, table = tbl, tableName = name, query = code})
	end)
end

function PANEL:ShowResult(res, asAnswer, ctx)
	res = res or {}
	local repl = self.ReplPanel
	if not IsValid(repl) then return end
	if not res.ok then
		repl:SetStatus("SQL error", Color(150, 0, 0), true)
		local segs = {"--[[sql]] ", Color(230, 120, 120), tostring(res.error or "error"), false}
		if asAnswer then repl:AppendColoredAnswer(segs) else repl:AppendColored(segs) end
		self.Grid:SetResult({columns = {}, rows = {}})
		return
	end

	local count = res.rowCount or 0
	local summary = res.message or Format("%d row%s", count, count == 1 and "" or "s")
	repl:SetStatus(summary, Color(0, 150, 0), true)
	local line = "--[[sql]] " .. summary
	if asAnswer then repl:AppendAnswer(line) else repl:AppendText(line) end
	self.Grid:SetResult(res, ctx)
end

function PANEL:OnBatchApplied(res, stmts)
	local repl = self.ReplPanel
	if not IsValid(repl) then return end
	if not res.ok then
		repl:SetStatus("Apply failed", Color(150, 0, 0), true)
		repl:AppendColored({
			"--[[sql]] apply failed: ", Color(230, 120, 120), tostring(res.error or "error"), false,
			"\n" .. tostring(res.failedStatement or "")
		})

		return
	end

	repl:SetStatus(res.message or "applied", Color(0, 150, 0), true)
	repl:AppendText(Format("--[[sql]] applied %d statement%s, rolled nothing back", #stmts, #stmts == 1 and "" or "s"))
	self:Refresh()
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
		panel:Echo("-- " .. query)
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
