local Editor = Noir.Editor or {}
Noir.Editor = Editor

-- The result grid of a SQL tab. Beyond rendering rows it buffers edits -- cell writes,
-- row inserts and row deletes -- without touching the database, then emits them as one
-- transaction when applied, so a half-finished edit never half-lands.
--
-- A result set is only editable when it came from a plain single-table SELECT and every
-- row can be keyed: by the table's rowid (which Editor.Database rewrites into the query
-- under Noir.DB.RowIdAlias) or, for a WITHOUT ROWID table, by its primary key columns.

local DB = Noir.DB

local EDITED_COLOR = Color(120, 95, 25)
local INSERT_COLOR = Color(35, 85, 45)
local DELETE_COLOR = Color(95, 35, 35)
local NULL_COLOR = Color(130, 130, 140)
local BAR_COLOR = Color(42, 42, 42)
local DIRTY_TEXT = Color(230, 190, 90)
local CLEAN_TEXT = Color(150, 150, 150)

local PANEL = {}

function PANEL:Init()
	self:SetPaintBackground(false)

	local bar = vgui.Create("DPanel", self)
	bar:Dock(BOTTOM)
	bar:SetTall(24)
	bar:SetVisible(false)
	bar.Paint = function(_, w, h)
		surface.SetDrawColor(BAR_COLOR)
		surface.DrawRect(0, 0, w, h)
		surface.SetDrawColor(55, 55, 61)
		surface.DrawLine(0, 0, w, 0)
	end

	self.Bar = bar

	self.AddButton = self:BarButton(bar, LEFT, "Add Row", "icon16/add.png", function() self:AddRow() end)
	self.DeleteButton = self:BarButton(bar, LEFT, "Delete", "icon16/delete.png", function() self:DeleteSelected() end)
	self.ApplyButton = self:BarButton(bar, RIGHT, "Apply", "icon16/accept.png", function() self:Apply() end)
	self.RevertButton = self:BarButton(bar, RIGHT, "Revert", "icon16/arrow_undo.png", function() self:Revert() end)
	self.PreviewButton = self:BarButton(bar, RIGHT, "Preview SQL", "icon16/script.png", function() self:Preview() end)

	local status = vgui.Create("DLabel", bar)
	status:Dock(FILL)
	status:DockMargin(8, 0, 8, 0)
	status:SetContentAlignment(4)
	self.Status = status

	self:Reset()
	self:SetResult({columns = {}, rows = {}})
end

function PANEL:BarButton(bar, dock, text, icon, onClick)
	local btn = vgui.Create("DButton", bar)
	btn:SetSkin("Noir")
	btn:Dock(dock)
	btn:DockMargin(2, 2, 2, 2)
	btn:SetText(text)
	btn:SetIcon(icon)
	btn:SizeToContentsX(16)
	btn.DoClick = onClick
	return btn
end

function PANEL:Reset()
	self.Edits = {}
	self.Deletes = {}
	self.RowOrder = {}
	self.LineInfo = {}
	self.InsertCounter = 0
	self:CloseEditor()
end

function PANEL:IsDirty()
	return self:PendingCount() > 0
end

function PANEL:PendingCount()
	local n = 0
	for key, cols in pairs(self.Edits) do
		if not self.Deletes[key] and next(cols) then n = n + 1 end
	end

	for _ in pairs(self.Deletes) do n = n + 1 end
	for _, info in ipairs(self.RowOrder) do
		if info.kind == "insert" then n = n + 1 end
	end

	return n
end

--- Result rendering ---------------------------------------------------------

-- `ctx` carries what makes the result editable: {target, query, schema}. Anything it
-- can't prove maps back to single rows of one table leaves the grid read-only.
function PANEL:SetResult(res, ctx)
	res = res or {}
	ctx = ctx or {}
	self:Reset()
	self.Context = ctx
	self.Schema = ctx.schema
	self.Table = nil
	self.KeyColumns = nil
	self.Editable = false
	self.ReadOnlyReason = ctx.tableName
		and Format("Read-only: %s is not a table in this schema", ctx.tableName)
		or "Read-only: not a single-table SELECT"

	local columns = res.columns or {}
	local tbl = ctx.table
	if tbl then
		self.Table = tbl
		-- RunQuery derives columns from the rows, so an empty table yields none; the
		-- schema stands in, which is what lets a first row be inserted into one.
		columns = #columns > 0 and self:OrderColumns(columns, tbl) or self:SchemaColumns(tbl)
		self.KeyColumns = self:ResolveKeys(res.columns or {}, tbl)
		if self.KeyColumns then
			self.Editable = true
		elseif (res.rowCount or 0) == 0 then
			self.KeyColumns = {}
			self.Editable = true
		else
			self.ReadOnlyReason = "Read-only: " .. tbl.name .. " rows can't be uniquely keyed"
		end
	end

	self.DisplayColumns = columns
	self.HasResult = #columns > 0
	self:BuildList(res)
	self:UpdateBar()
end

function PANEL:SchemaColumns(tbl)
	local names = {}
	for _, col in ipairs(tbl.columns or {}) do names[#names + 1] = col.name end
	return names
end

-- sql.Query loses the SELECT's column order, so a known table's own order is restored
-- and anything unrecognised trails it.
function PANEL:OrderColumns(columns, tbl)
	local present, ordered = {}, {}
	for _, name in ipairs(columns) do
		if name ~= DB.RowIdAlias then present[string.lower(name)] = name end
	end

	for _, col in ipairs(tbl.columns or {}) do
		local actual = present[string.lower(col.name or "")]
		if actual then
			ordered[#ordered + 1] = actual
			present[string.lower(col.name)] = nil
		end
	end

	for _, name in ipairs(columns) do
		if present[string.lower(name)] then
			ordered[#ordered + 1] = name
			present[string.lower(name)] = nil
		end
	end

	return ordered
end

-- Returns a list of {column, field, type} -- `column` is what the WHERE clause names,
-- `field` the key under which the row carries its value.
function PANEL:ResolveKeys(resultColumns, tbl)
	local has = {}
	for _, name in ipairs(resultColumns) do has[string.lower(name)] = name end

	if has[string.lower(DB.RowIdAlias)] then
		return {{column = "rowid", field = DB.RowIdAlias, type = "INTEGER"}}
	end

	local keys = {}
	for _, col in ipairs(tbl.columns or {}) do
		if (tonumber(col.pk) or 0) > 0 then
			local actual = has[string.lower(col.name or "")]
			if not actual then return nil end
			keys[#keys + 1] = {column = col.name, field = actual, type = col.type}
		end
	end

	return #keys > 0 and keys or nil
end

-- DListView has no clean "drop all columns" call, so the whole list is rebuilt per
-- query.
function PANEL:BuildList(res)
	if IsValid(self.List) then self.List:Remove() end
	local list = vgui.Create("DListView", self)
	list:Dock(FILL)
	list:SetSkin("Noir")
	list:SetMultiSelect(true)
	self.List = list

	local columns = self.DisplayColumns or {}
	if #columns == 0 then
		list:AddColumn("result")
	else
		for _, name in ipairs(columns) do
			self:AddHeader(list, name)
		end
	end

	for _, row in ipairs(res.rows or {}) do
		self:AddRowLine(row)
	end

	list.DoDoubleClick = function(_, _, line) self:OnCellActivated(line) end
	list.OnRowRightClick = function(_, _, line) self:OpenCellMenu(line) end
end

-- The header carries the column's relations: a trailing arrow when it points somewhere,
-- and the full type/key/relation detail in the tooltip.
function PANEL:AddHeader(list, name)
	local tbl = self.Table
	local col = tbl and DB.FindColumn(tbl, name)
	local fk = tbl and DB.FindForeignKey(tbl, name)
	local label = name
	if fk then label = label .. "  →" end
	local column = Noir.Utils.AddListColumn(list, label)

	local lines = {name}
	if col then
		if col.type then lines[1] = lines[1] .. " : " .. col.type end
		if (tonumber(col.pk) or 0) > 0 then lines[#lines + 1] = "PRIMARY KEY" end
		if col.notnull then lines[#lines + 1] = "NOT NULL" end
		if col.default then lines[#lines + 1] = "DEFAULT " .. tostring(col.default) end
	end

	if fk then
		local to = DB.ResolveFKTarget(self.Schema, fk)
		local rel = "→ " .. fk.table .. "." .. to
		if fk.onDelete then rel = rel .. "  (ON DELETE " .. fk.onDelete .. ")" end
		lines[#lines + 1] = rel
	end

	for _, ref in ipairs((tbl or {}).refs or {}) do
		if string.lower(ref.to or "") == string.lower(name) then
			lines[#lines + 1] = "← " .. ref.table .. "." .. ref.from
		end
	end

	column.Header:SetTooltip(table.concat(lines, "\n"))
	return column
end

function PANEL:AddRowLine(row)
	local info = {kind = "row", row = row}
	info.key = self:RowKey(row)
	return self:AttachLine(info)
end

function PANEL:AttachLine(info)
	local count = math.max(#(self.DisplayColumns or {}), 1)
	local cells = {}
	for i = 1, count do
		local name = (self.DisplayColumns or {})[i]
		cells[i] = name and self:DisplayValue(info, name) or ""
	end

	local line = self.List:AddLine(unpack(cells, 1, count))
	info.line = line
	self.LineInfo[line] = info
	self.RowOrder[#self.RowOrder + 1] = info
	line.PaintOver = function(ln, w, h) self:PaintLineOverlay(ln, w, h) end
	return info
end

-- Concatenated key values, so a row survives being re-sorted or re-rendered.
function PANEL:RowKey(row)
	if not self.KeyColumns then return nil end
	local parts = {}
	for _, key in ipairs(self.KeyColumns) do
		parts[#parts + 1] = tostring(row[key.field])
	end

	return table.concat(parts, "\1")
end

function PANEL:PendingFor(info)
	if info.kind == "insert" then return info.values end
	return self.Edits[info.key]
end

-- Second return is whether the value is a buffered edit rather than what the DB holds.
function PANEL:CellValue(info, colName)
	local pending = self:PendingFor(info)
	local cell = pending and pending[colName]
	if cell then return cell.value, true end
	if info.kind == "insert" then return nil, false end
	return info.row[colName], false
end

function PANEL:DisplayValue(info, colName)
	local value = self:CellValue(info, colName)
	return value == nil and "NULL" or tostring(value)
end

function PANEL:PaintLineOverlay(line, w, h)
	local info = self.LineInfo[line]
	if not info then return end
	if self.Deletes[info.key] then
		surface.SetDrawColor(DELETE_COLOR.r, DELETE_COLOR.g, DELETE_COLOR.b, 110)
		surface.DrawRect(0, 0, w, h)
		surface.SetDrawColor(220, 140, 140, 190)
		surface.DrawLine(2, h / 2, w - 2, h / 2)
		return
	end

	if info.kind == "insert" then
		surface.SetDrawColor(INSERT_COLOR.r, INSERT_COLOR.g, INSERT_COLOR.b, 110)
		surface.DrawRect(0, 0, w, h)
		return
	end

	local pending = self.Edits[info.key]
	if not pending then return end
	for i, name in ipairs(self.DisplayColumns or {}) do
		if pending[name] then
			local cell = line.Columns and line.Columns[i]
			if IsValid(cell) then
				surface.SetDrawColor(EDITED_COLOR.r, EDITED_COLOR.g, EDITED_COLOR.b, 120)
				surface.DrawRect(cell:GetX(), 0, cell:GetWide(), h)
			end
		end
	end
end

function PANEL:RefreshLine(info)
	if not IsValid(info.line) then return end
	for i, name in ipairs(self.DisplayColumns or {}) do
		local value, edited = self:CellValue(info, name)
		info.line:SetColumnText(i, value == nil and "NULL" or tostring(value))
		local cell = info.line.Columns[i]
		if IsValid(cell) then
			if value == nil then
				cell:SetTextColor(NULL_COLOR)
			else
				cell:SetTextColor(edited and DIRTY_TEXT or nil)
			end
		end
	end
end

--- Cell editing -------------------------------------------------------------

function PANEL:ColumnAtCursor(line)
	local mouseX = line:ScreenToLocal(gui.MousePos())
	for i, cell in ipairs(line.Columns or {}) do
		if mouseX >= cell:GetX() and mouseX < cell:GetX() + cell:GetWide() then return i end
	end
end

function PANEL:OnCellActivated(line)
	local index = self:ColumnAtCursor(line)
	if index then self:BeginEdit(line, index) end
end

function PANEL:CloseEditor()
	local entry = self.CellEditor
	self.CellEditor = nil
	if IsValid(entry) then
		entry.Closing = true
		entry:Remove()
	end
end

function PANEL:BeginEdit(line, index)
	if not self.Editable then return end
	local info = self.LineInfo[line]
	local colName = (self.DisplayColumns or {})[index]
	if not info or not colName or self.Deletes[info.key] then return end
	local cell = line.Columns and line.Columns[index]
	if not IsValid(cell) then return end
	self:CloseEditor()

	local entry = vgui.Create("DTextEntry", line)
	entry:SetSkin("Noir")
	entry:SetPos(cell:GetX(), 0)
	entry:SetSize(cell:GetWide(), line:GetTall())
	local current = self:CellValue(info, colName)
	entry:SetText(current == nil and "" or tostring(current))
	entry:RequestFocus()
	entry:SelectAllText()
	self.CellEditor = entry

	-- Closing can arrive from Enter, focus loss or Escape; the flag keeps the three
	-- from re-entering each other.
	local function finish(commit)
		if entry.Closing then return end
		entry.Closing = true
		if commit then self:SetCell(info, colName, entry:GetValue()) end
		if self.CellEditor == entry then self.CellEditor = nil end
		entry:Remove()
	end

	entry.OnEnter = function() finish(true) end
	entry.OnLoseFocus = function() finish(true) end
	entry.OnKeyCodeTyped = function(_, code)
		if code == KEY_ESCAPE then
			finish(false)
			return true
		end
	end
end

-- `value` of nil means SQL NULL. Writing a cell back to what the database already holds
-- drops the buffered edit rather than queueing a no-op UPDATE.
function PANEL:SetCell(info, colName, value)
	if info.kind == "insert" then
		info.values[colName] = {value = value}
	else
		local original = info.row[colName]
		local pending = self.Edits[info.key]
		if (original == nil and value == nil) or (original ~= nil and value ~= nil and tostring(original) == tostring(value)) then
			if pending then pending[colName] = nil end
		else
			pending = pending or {}
			pending[colName] = {value = value}
			self.Edits[info.key] = pending
		end
	end

	self:RefreshLine(info)
	self:UpdateBar()
end

function PANEL:OpenCellMenu(line)
	local info = self.LineInfo[line]
	if not info then return end
	local index = self:ColumnAtCursor(line)
	local colName = index and (self.DisplayColumns or {})[index]
	local menu = DermaMenu()
	menu:SetSkin("Noir")

	if colName then
		local value = self:CellValue(info, colName)
		Noir.Utils.AddMenuOption(menu, "Copy value", function()
			SetClipboardText(value == nil and "NULL" or tostring(value))
		end, "icon16/page_copy.png")

		self:AddRelationOptions(menu, colName, value)
	end

	if self.Editable then
		if colName then
			menu:AddSpacer()
			Noir.Utils.AddMenuOption(menu, "Edit cell", function() self:BeginEdit(line, index) end, "icon16/pencil.png")
			Noir.Utils.AddMenuOption(menu, "Set NULL", function() self:SetCell(info, colName, nil) end, "icon16/bullet_white.png")
			local pending = self:PendingFor(info)
			if pending and pending[colName] and info.kind ~= "insert" then
				Noir.Utils.AddMenuOption(menu, "Revert cell", function()
					pending[colName] = nil
					self:RefreshLine(info)
					self:UpdateBar()
				end, "icon16/arrow_undo.png")
			end
		end

		menu:AddSpacer()
		Noir.Utils.AddMenuOption(menu, "Duplicate as new row", function() self:AddRow(info) end, "icon16/page_copy.png")
		if info.kind == "insert" then
			Noir.Utils.AddMenuOption(menu, "Discard new row", function() self:DiscardInsert(info) end, "icon16/cancel.png")
		elseif self.Deletes[info.key] then
			Noir.Utils.AddMenuOption(menu, "Keep row", function() self:SetDeleted(info, false) end, "icon16/arrow_undo.png")
		else
			Noir.Utils.AddMenuOption(menu, "Delete row", function() self:SetDeleted(info, true) end, "icon16/delete.png")
		end
	end

	menu:Open()
end

-- Foreign keys both ways: follow this cell to the row it points at, and list the rows
-- in other tables pointing back at it.
function PANEL:AddRelationOptions(menu, colName, value)
	local tbl = self.Table
	if not tbl or not self.OnFollow then return end
	local added = false

	local fk = DB.FindForeignKey(tbl, colName)
	if fk then
		local to = DB.ResolveFKTarget(self.Schema, fk)
		local target = DB.FindTable(self.Schema, fk.table)
		local colType = target and (DB.FindColumn(target, to) or {}).type
		menu:AddSpacer()
		added = true
		Noir.Utils.AddMenuOption(menu, Format("Go to %s.%s", fk.table, to), function()
			self.OnFollow(self, Format("SELECT * FROM %s WHERE %s = %s LIMIT 50", DB.Ident(fk.table), DB.Ident(to), DB.Literal(value, colType)))
		end, "icon16/arrow_right.png")
	end

	for _, ref in ipairs(tbl.refs or {}) do
		if string.lower(ref.to or "") == string.lower(colName) then
			if not added then
				menu:AddSpacer()
				added = true
			end

			local source = DB.FindTable(self.Schema, ref.table)
			local colType = source and (DB.FindColumn(source, ref.from) or {}).type
			Noir.Utils.AddMenuOption(menu, Format("Find in %s.%s", ref.table, ref.from), function()
				self.OnFollow(self, Format("SELECT * FROM %s WHERE %s = %s LIMIT 50", DB.Ident(ref.table), DB.Ident(ref.from), DB.Literal(value, colType)))
			end, "icon16/arrow_left.png")
		end
	end
end

--- Row insert / delete ------------------------------------------------------

-- `source` seeds the new row from an existing one, minus its key columns.
function PANEL:AddRow(source)
	if not self.Editable then return end
	self.InsertCounter = self.InsertCounter + 1
	local info = {kind = "insert", key = "+" .. self.InsertCounter, values = {}}

	if source then
		-- Both the row key and the table's declared primary key are left out: copying
		-- either would make the INSERT collide with the row being duplicated.
		local keyed = {}
		for _, key in ipairs(self.KeyColumns or {}) do keyed[string.lower(key.column)] = true end
		for _, col in ipairs((self.Table or {}).columns or {}) do
			if (tonumber(col.pk) or 0) > 0 then keyed[string.lower(col.name or "")] = true end
		end

		for _, name in ipairs(self.DisplayColumns or {}) do
			if not keyed[string.lower(name)] then
				info.values[name] = {value = self:CellValue(source, name)}
			end
		end
	end

	self:AttachLine(info)
	self:RefreshLine(info)
	self:UpdateBar()
	if IsValid(self.List) then self.List:ClearSelection() end
	return info
end

function PANEL:DiscardInsert(info)
	for i, entry in ipairs(self.RowOrder) do
		if entry == info then
			table.remove(self.RowOrder, i)
			break
		end
	end

	if IsValid(info.line) then
		self.LineInfo[info.line] = nil
		self.List:RemoveLine(info.line:GetID())
	end

	self:UpdateBar()
end

function PANEL:SetDeleted(info, deleted)
	if info.kind == "insert" then
		if deleted then self:DiscardInsert(info) end
		return
	end

	self.Deletes[info.key] = deleted or nil
	self:UpdateBar()
end

function PANEL:DeleteSelected()
	if not self.Editable then return end
	for _, line in ipairs(IsValid(self.List) and self.List:GetSelected() or {}) do
		local info = self.LineInfo[line]
		-- Toggles, so hitting Delete twice on a row puts it back.
		if info then self:SetDeleted(info, not self.Deletes[info.key]) end
	end
end

--- Buffered edits -> SQL ----------------------------------------------------

function PANEL:ColumnType(name)
	if name == DB.RowIdAlias then return "INTEGER" end
	local col = self.Table and DB.FindColumn(self.Table, name)
	return col and col.type
end

function PANEL:KeysFor(info)
	local keys = {}
	for _, key in ipairs(self.KeyColumns or {}) do
		keys[#keys + 1] = {column = key.column, value = info.row[key.field], type = key.type}
	end

	return keys
end

function PANEL:SetsFrom(pending)
	local sets = {}
	for _, name in ipairs(self.DisplayColumns or {}) do
		local cell = pending[name]
		if cell then sets[#sets + 1] = {column = name, value = cell.value, type = self:ColumnType(name)} end
	end

	return sets
end

-- Updates first, then deletes, then inserts: that way a delete can free a unique key
-- that an insert in the same batch reuses.
function PANEL:BuildStatements()
	local tbl = self.Table
	if not tbl or not self.Editable then return {} end
	local stmts = {}
	local keyed = #(self.KeyColumns or {}) > 0

	for _, info in ipairs(self.RowOrder) do
		local pending = keyed and info.kind == "row" and not self.Deletes[info.key] and self.Edits[info.key]
		if pending and next(pending) then
			stmts[#stmts + 1] = DB.BuildUpdate(tbl.name, self:KeysFor(info), self:SetsFrom(pending))
		end
	end

	for _, info in ipairs(self.RowOrder) do
		if keyed and info.kind == "row" and self.Deletes[info.key] then
			stmts[#stmts + 1] = DB.BuildDelete(tbl.name, self:KeysFor(info))
		end
	end

	for _, info in ipairs(self.RowOrder) do
		if info.kind == "insert" then
			stmts[#stmts + 1] = DB.BuildInsert(tbl.name, self:SetsFrom(info.values))
		end
	end

	return stmts
end

function PANEL:Preview()
	local stmts = self:BuildStatements()
	if #stmts == 0 then return end
	if self.OnLog then self.OnLog(self, table.concat(stmts, ";\n") .. ";") end
end

function PANEL:Revert()
	if not self:IsDirty() then return end
	self.Edits = {}
	self.Deletes = {}
	for i = #self.RowOrder, 1, -1 do
		local info = self.RowOrder[i]
		if info.kind == "insert" then self:DiscardInsert(info) end
	end

	for _, info in ipairs(self.RowOrder) do self:RefreshLine(info) end
	self:UpdateBar()
end

function PANEL:Apply()
	local stmts = self:BuildStatements()
	if #stmts == 0 then return end
	self.ApplyButton:SetEnabled(false)
	local target = (self.Context or {}).target or "self"
	DB.SendBatch(target, stmts, function(res)
		if not IsValid(self) then return end
		self.ApplyButton:SetEnabled(true)
		if self.OnApplied then self.OnApplied(self, res, stmts) end
	end)
end

function PANEL:UpdateBar()
	local count = self:PendingCount()
	local show = self.Editable or count > 0 or self.HasResult
	self.Bar:SetVisible(show)
	if not show then return end

	self.AddButton:SetVisible(self.Editable)
	self.DeleteButton:SetVisible(self.Editable)
	self.ApplyButton:SetVisible(count > 0)
	self.RevertButton:SetVisible(count > 0)
	self.PreviewButton:SetVisible(count > 0)

	if count > 0 then
		self.Status:SetText(Format("%d pending change%s on %s", count, count == 1 and "" or "s", self.Table.name))
		self.Status:SetTextColor(DIRTY_TEXT)
	elseif self.Editable then
		self.Status:SetText("Editing " .. self.Table.name .. " · double-click a cell")
		self.Status:SetTextColor(CLEAN_TEXT)
	else
		self.Status:SetText(self.ReadOnlyReason or "Read-only")
		self.Status:SetTextColor(CLEAN_TEXT)
	end
end

vgui.Register("NoirDBGrid", PANEL, "DPanel")

return Editor
