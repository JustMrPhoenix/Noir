local DB = Noir.DB or {}
Noir.DB = DB

-- Database backend, shared so the DB browser can query GMod's built-in SQLite on the
-- local realm, the server, or a specific player's client. A remote query is a bounded
-- "dbQuery" channel request: the target runs the SQL and ships back a serialisable
-- result on the same channel, with the superadmin check coming free from the open.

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

-- Returns { tables = { {name, columns = { {name, type, pk}, ... } }, ... } }.
function DB.GetSchema()
	local tableRows = sql.Query("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") or {}
	local tables = {}
	for _, row in ipairs(tableRows) do
		local name = row.name
		local info = sql.Query("PRAGMA table_info(" .. sql.SQLStr(name) .. ")") or {}
		local columns = {}
		for _, col in ipairs(info) do
			columns[#columns + 1] = {
				name = col.name,
				type = col.type ~= "" and col.type or nil,
				pk = tonumber(col.pk) or 0
			}
		end

		tables[#tables + 1] = {name = name, columns = columns}
	end

	return {tables = tables}
end

-- No SERVER guard: a query can legitimately target a specific client, and access is
-- gated by the superadmin check on the channel open.
Noir.Network.ChannelHandlers["dbQuery"] = {
	open = function(sender, channelId, data)
		local req = util.JSONToTable(data.string) or {}
		local result = req.mode == "schema" and DB.GetSchema() or DB.RunQuery(req.sql)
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
			onResult({ok = false, error = Noir.Network.NoRemoteError, rows = {}, columns = {}, rowCount = 0})
			return
		end

		local payload = util.TableToJSON({mode = "query", sql = query})
		return Noir.Network.Request("dbQuery", target, payload, function(reply)
			onResult(util.JSONToTable(reply) or {ok = false, error = "no reply from target", rows = {}, columns = {}, rowCount = 0})
		end)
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
		end)
	end

	function DB.GetCachedSchema(target)
		return DB.SchemaCache[TargetKey(target)]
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
	local function columnItem(col, tableName)
		-- The Monaco frontend calls label.toLowerCase(), so a labelless item crashes the
		-- suggest widget.
		if not isstring(col.name) or col.name == "" then return nil end
		local detail = col.type or "column"
		if tableName then detail = detail .. " · " .. tableName end
		if (tonumber(col.pk) or 0) > 0 then detail = detail .. " · PK" end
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
						local item = columnItem(col, nil)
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
					local item = columnItem(col, tbl.name)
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
