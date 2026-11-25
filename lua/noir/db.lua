local DB = Noir.DB or {}
Noir.DB = DB

-- Database backend, shared so the DB browser can query GMod's built-in SQLite on the
-- local realm, the server, or a specific player's client. A remote query is a bounded
-- "dbQuery" channel request: the target runs the SQL and ships back a serialisable
-- result on the same channel, with the superadmin check coming free from the open.

-- The alias the editable-grid rewrite hides a row's rowid behind, so an UPDATE or
-- DELETE can be keyed without the user having selected rowid themselves.
DB.RowIdAlias = "_noir_rowid"

function DB.Ident(name)
	return "\"" .. string.gsub(tostring(name), "\"", "\"\"") .. "\""
end

local NUMERIC_AFFINITIES = {"INT", "REAL", "FLOA", "DOUB", "NUM", "DEC"}

function DB.IsNumericType(colType)
	colType = string.upper(colType or "")
	for _, frag in ipairs(NUMERIC_AFFINITIES) do
		if string.find(colType, frag, 1, true) then return true end
	end

	return false
end

-- sql.Query hands every value back as a string, so a column's declared type is the only
-- signal for whether a cell should be written as a bare number or a quoted string.
function DB.Literal(value, colType)
	if value == nil then return "NULL" end
	if isnumber(value) then return tostring(value) end
	local str = tostring(value)
	if DB.IsNumericType(colType) and tonumber(str) then return tostring(tonumber(str)) end
	return sql.SQLStr(str)
end

-- Normalises sql.Query's three return shapes (rows / false on error / nil on success
-- with no result set) into one serialisable table. sql.Query hands back each row as a
-- plain dict and does NOT preserve column order, so `columns` is derived from the keys
-- and ordered deterministically rather than matching the SELECT.
function DB.RunQuery(query)
	if not isstring(query) or string.Trim(query) == "" then
		return {ok = false, error = "empty query", rows = {}, columns = {}, rowCount = 0}
	end

	local res = sql.Query(query)
	if res == false then
		return {ok = false, error = sql.LastError() or "unknown SQL error", rows = {}, columns = {}, rowCount = 0}
	end

	if res == nil then
		return {ok = true, rows = {}, columns = {}, rowCount = 0, message = "OK (no rows)"}
	end

	-- Union of the keys across every row, rowid/id hoisted to the front.
	local columns, seen = {}, {}
	for _, row in ipairs(res) do
		for k in pairs(row) do
			if not seen[k] then
				seen[k] = true
				columns[#columns + 1] = k
			end
		end
	end

	table.sort(columns)
	local function hoist(name)
		for i, c in ipairs(columns) do
			if string.lower(c) == name then
				table.remove(columns, i)
				table.insert(columns, 1, c)
				return
			end
		end
	end

	hoist("rowid")
	hoist("id")

	return {
		ok = true,
		rows = res,
		columns = columns,
		rowCount = #res,
		message = Format("%d row%s", #res, #res == 1 and "" or "s")
	}
end

-- Runs `statements` inside one transaction, rolling back the whole set on the first
-- failure so a buffered grid edit either lands completely or not at all.
function DB.RunBatch(statements)
	if not istable(statements) or #statements == 0 then
		return {ok = false, error = "no statements", applied = 0}
	end

	sql.Begin()
	for i, stmt in ipairs(statements) do
		-- sql.LastError() is sticky, so the return value is the only reliable signal.
		if sql.Query(stmt) == false then
			local err = sql.LastError() or "unknown SQL error"
			sql.Query("ROLLBACK")
			return {ok = false, error = err, failedIndex = i, failedStatement = stmt, applied = 0}
		end
	end

	sql.Commit()
	return {ok = true, applied = #statements, message = Format("applied %d statement%s", #statements, #statements == 1 and "" or "s")}
end

-- Returns { tables = { {name, rowid, columns = {...}, fks = {...}, refs = {...}}, ... } }.
-- `fks` are this table's outgoing foreign keys, `refs` the incoming ones.
function DB.GetSchema()
	local tableRows = sql.Query("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") or {}
	local tables, byName = {}, {}
	for _, row in ipairs(tableRows) do
		local name = row.name
		local info = sql.Query("PRAGMA table_info(" .. sql.SQLStr(name) .. ")") or {}
		local columns = {}
		for _, col in ipairs(info) do
			columns[#columns + 1] = {
				name = col.name,
				type = col.type ~= "" and col.type or nil,
				pk = tonumber(col.pk) or 0,
				notnull = (tonumber(col.notnull) or 0) > 0 or nil,
				-- "no default" comes back as the string "NULL", not as nil.
				default = (col.dflt_value ~= "NULL" and col.dflt_value ~= "") and col.dflt_value or nil
			}
		end

		local fks = {}
		for _, fk in ipairs(sql.Query("PRAGMA foreign_key_list(" .. sql.SQLStr(name) .. ")") or {}) do
			fks[#fks + 1] = {
				from = fk.from,
				table = fk.table,
				to = fk.to,
				onUpdate = fk.on_update ~= "NO ACTION" and fk.on_update or nil,
				onDelete = fk.on_delete ~= "NO ACTION" and fk.on_delete or nil
			}
		end

		-- A WITHOUT ROWID table errors on a rowid select; `false` distinguishes that
		-- from nil, which is a successful query with no rows.
		local hasRowid = sql.Query("SELECT rowid FROM " .. DB.Ident(name) .. " LIMIT 1") ~= false

		local tbl = {name = name, columns = columns, fks = fks, refs = {}, rowid = hasRowid or nil}
		tables[#tables + 1] = tbl
		byName[string.lower(name)] = tbl
	end

	-- Reverse edges, so the UI can show what points at a table without rescanning every
	-- other table's foreign keys.
	for _, tbl in ipairs(tables) do
		for _, fk in ipairs(tbl.fks) do
			local target = byName[string.lower(fk.table or "")]
			if target then
				target.refs[#target.refs + 1] = {table = tbl.name, from = fk.from, to = fk.to}
			end
		end
	end

	return {tables = tables}
end

-- Resolves a table by name, case-insensitively, in a schema returned by GetSchema.
function DB.FindTable(schema, name)
	if not istable(schema) or not isstring(name) then return nil end
	local want = string.lower(name)
	for _, tbl in ipairs(schema.tables or {}) do
		if string.lower(tbl.name or "") == want then return tbl end
	end
end

function DB.FindColumn(tbl, name)
	if not istable(tbl) or not isstring(name) then return nil end
	local want = string.lower(name)
	for _, col in ipairs(tbl.columns or {}) do
		if string.lower(col.name or "") == want then return col end
	end
end

-- The foreign key whose `from` column is `name`, if any.
function DB.FindForeignKey(tbl, name)
	if not istable(tbl) or not isstring(name) then return nil end
	local want = string.lower(name)
	for _, fk in ipairs(tbl.fks or {}) do
		if string.lower(fk.from or "") == want then return fk end
	end
end

-- A foreign key may omit `to`, meaning it references the target table's primary key.
function DB.ResolveFKTarget(schema, fk)
	if fk.to then return fk.to end
	local target = DB.FindTable(schema, fk.table)
	for _, col in ipairs((target or {}).columns or {}) do
		if (tonumber(col.pk) or 0) > 0 then return col.name end
	end

	return "rowid"
end

-- Anything that makes a result set not map back onto single rows of one table.
local UNEDITABLE = {"%f[%w]join%f[%W]", "%f[%w]union%f[%W]", "%f[%w]group%s+by%f[%W]", "%f[%w]distinct%f[%W]"}

-- The lowercased table name when `query` is a plain single-table SELECT, else nil. Used
-- to decide whether a result set can be edited in place.
function DB.AnalyzeSelect(query)
	if not isstring(query) then return nil end
	local lower = string.lower(string.Trim(query))
	lower = string.gsub(lower, ";%s*$", "")
	if string.find(lower, ";") then return nil end

	local list, tbl = string.match(lower, "^select%s+(.-)%s+from%s+[\"`%[]?([%w_]+)[\"`%]]?%s*(.*)$")
	if not tbl then return nil end

	for _, pat in ipairs(UNEDITABLE) do
		if string.find(lower, pat) then return nil end
	end

	-- Expressions and multi-table FROM clauses break the row -> table mapping.
	list = string.Trim(list)
	if list ~= "*" and string.find(list, "[%(%)%*]") then return nil end
	local rest = string.match(lower, "^select%s+.-%s+from%s+[\"`%[]?[%w_]+[\"`%]]?%s*(.*)$") or ""
	if string.sub(rest, 1, 1) == "," then return nil end

	return tbl
end

-- Rewrites a SELECT so each row carries its rowid under DB.RowIdAlias.
function DB.AddRowIdToSelect(query)
	local _, selEnd = string.find(string.lower(query), "^%s*select%s+")
	if not selEnd then return query end
	return string.sub(query, 1, selEnd) .. "rowid AS " .. DB.RowIdAlias .. ", " .. string.sub(query, selEnd + 1)
end

-- `keys` is a list of {column, value, type}; `sets` a list of the same for the new
-- values. Callers already hold the schema, so no lookup happens here.
local function whereClause(keys)
	local parts = {}
	for _, k in ipairs(keys) do
		parts[#parts + 1] = DB.Ident(k.column) .. (k.value == nil and " IS NULL" or (" = " .. DB.Literal(k.value, k.type)))
	end

	return table.concat(parts, " AND ")
end

function DB.BuildUpdate(tableName, keys, sets)
	local assigns = {}
	for _, s in ipairs(sets) do
		assigns[#assigns + 1] = DB.Ident(s.column) .. " = " .. DB.Literal(s.value, s.type)
	end

	return Format("UPDATE %s SET %s WHERE %s", DB.Ident(tableName), table.concat(assigns, ", "), whereClause(keys))
end

function DB.BuildDelete(tableName, keys)
	return Format("DELETE FROM %s WHERE %s", DB.Ident(tableName), whereClause(keys))
end

function DB.BuildInsert(tableName, sets)
	if #sets == 0 then
		return Format("INSERT INTO %s DEFAULT VALUES", DB.Ident(tableName))
	end

	local cols, vals = {}, {}
	for _, s in ipairs(sets) do
		cols[#cols + 1] = DB.Ident(s.column)
		vals[#vals + 1] = DB.Literal(s.value, s.type)
	end

	return Format("INSERT INTO %s (%s) VALUES (%s)", DB.Ident(tableName), table.concat(cols, ", "), table.concat(vals, ", "))
end

-- No SERVER guard: a query can legitimately target a specific client, and access is
-- gated by the superadmin check on the channel open.
Noir.Network.ChannelHandlers["dbQuery"] = {
	open = function(sender, channelId, data)
		local req = util.JSONToTable(data.string) or {}
		local result
		if req.mode == "schema" then
			result = DB.GetSchema()
		elseif req.mode == "batch" then
			result = DB.RunBatch(req.statements)
		else
			result = DB.RunQuery(req.sql)
		end

		Noir.Network.SendOnChannel(channelId, "result", util.TableToJSON(result))
	end
}

if CLIENT then
	-- Cached per target so SQL autocomplete can answer Monaco synchronously -- it has a
	-- short deadline and a remote schema fetch is a network round-trip.
	DB.SchemaCache = DB.SchemaCache or {}
	DB.SchemaPending = DB.SchemaPending or {}

	local function TargetKey(target)
		if isstring(target) then return target end
		if IsValid(target) and target.EntIndex then return "ply:" .. target:EntIndex() end
		return "self"
	end

	DB.TargetKey = TargetKey

	local function noRemote()
		return {ok = false, error = Noir.Network.NoRemoteError, rows = {}, columns = {}, rowCount = 0}
	end

	-- "self" runs locally and synchronously; anything else is a one-shot channel
	-- request, whose id is returned so it can be cancelled.
	function DB.SendQuery(target, query, onResult)
		if target == "self" then
			onResult(DB.RunQuery(query))
			return
		end

		-- Unlike a code run there's no fallback runtime, so answer with a normal error
		-- result and let the SQL REPL render it like any other failure.
		if not Noir.Network.IsAvailable() then
			onResult(noRemote())
			return
		end

		local payload = util.TableToJSON({mode = "query", sql = query})
		return Noir.Network.Request("dbQuery", target, payload, function(reply)
			onResult(util.JSONToTable(reply) or {ok = false, error = "malformed reply from target", rows = {}, columns = {}, rowCount = 0})
		end, {onFail = function(reason)
			onResult({ok = false, error = reason, rows = {}, columns = {}, rowCount = 0})
		end})
	end

	function DB.SendBatch(target, statements, onResult)
		if target == "self" then
			onResult(DB.RunBatch(statements))
			return
		end

		if not Noir.Network.IsAvailable() then
			onResult(noRemote())
			return
		end

		local payload = util.TableToJSON({mode = "batch", statements = statements})
		return Noir.Network.Request("dbQuery", target, payload, function(reply)
			onResult(util.JSONToTable(reply) or {ok = false, error = "malformed reply from target", applied = 0})
		end, {onFail = function(reason) onResult({ok = false, error = reason, applied = 0}) end})
	end

	-- `onResult` is optional -- a prefetch just warms the cache.
	function DB.SendSchema(target, onResult)
		local key = TargetKey(target)
		local function deliver(schema)
			DB.SchemaCache[key] = schema
			if onResult then onResult(schema) end
		end

		if target == "self" then
			deliver(DB.GetSchema())
			return
		end

		-- Cache an empty schema so the autocomplete prefetch, which fires on every
		-- keystroke, stops retrying. Silent on purpose: the visible complaint belongs to
		-- SendQuery and the DB browser.
		if not Noir.Network.IsAvailable() then
			deliver({tables = {}})
			return
		end

		local payload = util.TableToJSON({mode = "schema"})
		return Noir.Network.Request("dbQuery", target, payload, function(reply)
			deliver(util.JSONToTable(reply) or {tables = {}})
		end, {onFail = function() deliver({tables = {}}) end})
	end

	function DB.GetCachedSchema(target)
		return DB.SchemaCache[TargetKey(target)]
	end

	-- Drops a cached schema so the next fetch sees post-DDL structure.
	function DB.InvalidateSchema(target)
		DB.SchemaCache[TargetKey(target)] = nil
	end

	-- A no-op if the schema is cached or a fetch is in flight, so it's safe to call on
	-- every keystroke.
	function DB.PrefetchSchema(target)
		local key = TargetKey(target)
		if DB.SchemaCache[key] or DB.SchemaPending[key] then return end
		DB.SchemaPending[key] = true
		DB.SendSchema(target, function() DB.SchemaPending[key] = nil end)
	end

	-- See completionProvider.ts DynamicAutocompleteItem for the shape.
	local function columnItem(col, tableName, fk)
		-- The Monaco frontend calls label.toLowerCase(), so a labelless item crashes the
		-- suggest widget.
		if not isstring(col.name) or col.name == "" then return nil end
		local detail = col.type or "column"
		if tableName then detail = detail .. " · " .. tableName end
		if (tonumber(col.pk) or 0) > 0 then detail = detail .. " · PK" end
		if fk then detail = detail .. " · → " .. fk.table .. "." .. (fk.to or "rowid") end
		return {label = col.name, kind = "Field", detail = detail}
	end

	-- After `table.` this offers that table's columns; otherwise every table name plus
	-- each distinct column name. Returns {} and kicks off a prefetch when the schema
	-- isn't cached yet.
	function DB.BuildCompletions(target, context)
		local schema = DB.GetCachedSchema(target)
		if not schema then
			DB.PrefetchSchema(target)
			schema = DB.GetCachedSchema(target) -- populated synchronously for "self"
			if not schema then return {} end
		end

		local tables = schema.tables or {}
		local items = {}
		local ident = isstring(context.fullIdentifier) and context.fullIdentifier or ""
		if context.lastChar == "." and ident ~= "" then
			local want = string.lower(ident)
			for _, tbl in ipairs(tables) do
				if isstring(tbl.name) and string.lower(tbl.name) == want then
					for _, col in ipairs(tbl.columns or {}) do
						local item = columnItem(col, nil, DB.FindForeignKey(tbl, col.name))
						if item then items[#items + 1] = item end
					end

					break
				end
			end

			return items
		end

		local seenCols = {}
		for _, tbl in ipairs(tables) do
			-- Skipped for the same reason as a nameless column, above.
			if isstring(tbl.name) and tbl.name ~= "" then
				local colCount = #(tbl.columns or {})
				items[#items + 1] = {
					label = tbl.name,
					kind = "Class",
					detail = Format("table · %d column%s", colCount, colCount == 1 and "" or "s")
				}
				for _, col in ipairs(tbl.columns or {}) do
					local item = columnItem(col, tbl.name, DB.FindForeignKey(tbl, col.name))
					if item and not seenCols[col.name] then
						seenCols[col.name] = true
						items[#items + 1] = item
					end
				end
			end
		end

		return items
	end
end

return DB
