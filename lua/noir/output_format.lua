local Format = Noir.Format or {}
Noir.Format = Format
local fmt = _G.Format
require("jit_decompiler2")
local stringEscape = {
	["\\"] = "\\\\",
	["\0"] = "\\x00",
	["\b"] = "\\b",
	["\t"] = "\\t",
	["\n"] = "\\n",
	["\v"] = "\\v",
	["\f"] = "\\f",
	["\r"] = "\\r",
	["\""] = "\\\"",
}

-- ["\'"] = "\\\'"
local blacklistedTypes = {
	["proto"] = true
}

-- Console functions Noir detours from a run. Declared here so the sender-side segment
-- encoder and the console renderer share one set -- including PrintMessage, which is
-- server-only in the detour list but still reaches a client console from a server run.
-- Gating on the message NAME rather than an `args` field keeps run return values that
-- happen to hold an `args` key from being mis-encoded.
Format.MessageFuncSet = {
	print = true,
	Msg = true,
	MsgC = true,
	MsgN = true,
	MsgAll = true,
	ErrorNoHalt = true,
	ErrorNoHaltWithStack = true,
	PrintMessage = true,
	-- Rendered verbatim, without the console's realm prefix. Used by the GCompute
	-- fallback for output that is Lua code rather than raw console text.
	code = true,
}

-- How each function joins its args, mirroring the real GMod calls. Only MsgC colorises,
-- where a Color arg paints the strings after it exactly like the engine does. Anything
-- unlisted falls back to no separator.
local MSG_SHAPE = {
	print = {sep = "\t"},
	MsgN = {sep = ""},
	Msg = {sep = ""},
	MsgC = {sep = "", color = true},
	MsgAll = {sep = ""},
	ErrorNoHalt = {sep = ""},
	ErrorNoHaltWithStack = {sep = ""},
	PrintMessage = {sep = " "},
	code = {sep = "", color = true},
}

-- Up to 3 decimals, trailing zeros stripped, so whole numbers stay clean without
-- losing fractional values.
local function fmtNum(n)
	if n == math.floor(n) then return fmt("%i", n) end
	local s = fmt("%.3f", n)
	s = s:gsub("0+$", ""):gsub("%.$", "")
	return s
end

-- GMod's SortedPairs does a raw `a < b`, which throws the moment a table is keyed by
-- entities or mixes key types -- both common in run results. Order by type name first,
-- then `<` for comparable primitives, else by string form.
local function safeLess(a, b)
	local ta, tb = type(a), type(b)
	if ta ~= tb then return ta < tb end
	if ta == "number" or ta == "string" then return a < b end
	return tostring(a) < tostring(b)
end

local function safeSortedPairs(tbl)
	local keys = {}
	for k in pairs(tbl) do keys[#keys + 1] = k end
	table.sort(keys, safeLess)
	local i = 0
	return function()
		i = i + 1
		local k = keys[i]
		if k == nil then return nil end
		return k, tbl[k]
	end
end

local function safeSortedPairsByValue(tbl)
	local kv = {}
	for k, v in pairs(tbl) do kv[#kv + 1] = {k = k, v = v} end
	table.sort(kv, function(a, b) return safeLess(a.v, b.v) end)
	local i = 0
	return function()
		i = i + 1
		local e = kv[i]
		if e == nil then return nil end
		return e.k, e.v
	end
end

function Format.GetIterator(opts)
	local mode = istable(opts) and opts.sortMode
	if mode == "SortedPairs" then
		return safeSortedPairs
	elseif mode == "SortedPairsByValue" then
		return safeSortedPairsByValue
	end
	return pairs
end

local function formatSource(shortSrc, lineStart, lineEnd)
	return fmt("@%s:%d-%d", shortSrc, lineStart, lineEnd)
end

-- debug.getlocal enumerates in declaration order, so the leading entries are the
-- function's parameters.
local function getLocalNames(func)
	local names = {}
	local i = 1
	while true do
		local name = debug.getlocal(func, i)
		if name == nil then break end
		names[i] = name
		i = i + 1
	end
	return names
end

function Format.DecompileFunc(func, level, doFull)
	level = level or 0
	local levelIndent = string.rep("    ", level)
	local debugInfo = debug.getinfo(func)
	local src, decErr = jit.decompiler2.decompile(func, {indent = levelIndent, indentUnit = "    ", formatValue = Format.FormatShort})
	if not src then
		src = fmt("%sfunction() --[[ cannot decompile: %s ]] end", levelIndent, tostring(decErr))
	elseif doFull then
		local listing = jit.decompiler2.disassemble(func, {indent = levelIndent .. "    ", formatValue = Format.FormatShort})
		if listing then
			src = fmt("%s\n%s--[[ bytecode:\n%s\n%s]]", src, levelIndent, listing, levelIndent)
		end
	end

	return src, formatSource(debugInfo.short_src, debugInfo.linedefined, debugInfo.lastlinedefined)
end

-- The always-available final fallback, used when decompilation is disabled.
function Format.DisassembleFunc(func, level)
	level = level or 0
	local levelIndent = string.rep("    ", level)
	local listing = jit.decompiler2.disassemble(func, {indent = levelIndent .. "    ", formatValue = Format.FormatShort})
	if not listing then
		return fmt("%sfunction() --[[ cannot disassemble ]] end", levelIndent)
	end
	return fmt("%sfunction() --[[ bytecode:\n%s\n%s]] end", levelIndent, listing, levelIndent)
end

-- Resolve a function's displayed body, highest-priority enabled method first:
--   1. read from local file  (opts.funcSourceLocalFile, default off)
--   2. decompile bytecode    (opts.funcSourceDecompile, default on)
--   3. disassemble bytecode  (always available)
-- Retrieving source from the server is not implemented yet. Returns (body, sourceRef).
function Format.ResolveFuncSource(func, level, opts)
	opts = opts or {}
	level = level or 0
	local levelIndent = string.rep("    ", level)
	local debugInfo = debug.getinfo(func)
	local sourceRef = formatSource(debugInfo.short_src, debugInfo.linedefined, debugInfo.lastlinedefined)

	if opts.funcSourceLocalFile then
		local fullpath = debugInfo.short_src
		if file.Exists(fullpath, "GAME") then
			local lines = string.Split(file.Read(fullpath, "GAME"), "\n")
			-- Only trust the file when it spans the whole definition.
			if debugInfo.lastlinedefined <= #lines then
				local info = sourceRef
				if debugInfo.source ~= "@" .. debugInfo.short_src then
					info = fmt("%s\n%s-- %s", debugInfo.source, levelIndent, sourceRef)
				end

				local indent = "^" .. string.match(lines[debugInfo.linedefined], "^%s*")
				local result = string.gsub(lines[debugInfo.linedefined], indent, "")
				for i = debugInfo.linedefined + 1, debugInfo.lastlinedefined do
					result = result .. "\n" .. levelIndent .. string.gsub(lines[i], indent, "")
				end
				return string.Trim(result), info
			end
		end
	end

	if opts.funcSourceDecompile == false then
		return Format.DisassembleFunc(func, level), sourceRef
	end

	return Format.DecompileFunc(func, level, opts.full)
end

-- `maxLen` caps how much of a string is escaped. Escaping is a per-character gsub, so
-- an uncapped multi-MB value (an embedded HTML blob, say) can hang the caller; callers
-- that walk arbitrary values pass a small cap.
function Format.FormatShort(val, maxLen)
	local valType = type(val)
	if blacklistedTypes[valType] then return tostring(val) end
	if val == nil then
		return "nil"
	elseif valType == "thread" then
		return tostring(val), coroutine.status(val)
	elseif istable(val) then
		if IsColor(val) then
			return fmt("Color(%i,%i,%i,%i)", val.r, val.g, val.b, val.a)
		else
			return fmt("{ tbl:%p#%i }", val, table.Count(val))
		end
	else
		if isstring(val) then
			local s, extra = val, ""
			if maxLen and #s > maxLen then
				s, extra = string.sub(s, 1, maxLen), fmt("..(+%d chars)", #s - maxLen)
			end

			return fmt("\"%s\"%s", s:gsub(".", stringEscape), extra)
		elseif isvector(val) then
			return fmt("Vector(%s,%s,%s)", fmtNum(val.x), fmtNum(val.y), fmtNum(val.z))
		elseif isangle(val) then
			return fmt("Angle(%s,%s,%s)", fmtNum(val.pitch), fmtNum(val.yaw), fmtNum(val.roll))
		elseif isentity(val) then
			if val == game.GetWorld() then
				return fmt("game.GetWorld()")
			elseif not IsValid(val) then
				return fmt("NULL"), "INVALID"
			elseif val:IsPlayer() then
				return fmt("player.GetByID(%i)", val:EntIndex()), fmt("%s : %s", val:SteamID(), val:Nick())
			else
				return fmt("Entity(%i)", val:EntIndex()), fmt("%s : %s", val:GetClass(), val:GetModel() or "NO_MODEL")
			end
		elseif isfunction(val) then
			local debugInfo = debug.getinfo(val)
			if debugInfo.what == "C" then
				return fmt("cfunc:%p", val)
			else
				local args_str
				if debugInfo.isvararg then
					args_str = "..."
				else
					args_str = table.concat(getLocalNames(val), ",")
				end
				return fmt("func:%p(%s)", val, args_str),
					formatSource(debugInfo.short_src, debugInfo.linedefined, debugInfo.lastlinedefined)
			end
		else
			return tostring(val)
		end
	end
end

-- Builds the per-node matcher for a deep find, returning `record, funcReason`. record
-- produces 0..2 lines per key/value pair -- both fire when a matching key holds a
-- function whose body also matches. funcReason searches a function's bytecode string
-- constants, upvalue names/values and parameter names, without decompiling.
--
-- Case-insensitive pattern mode lowercases term and subject rather than the pattern
-- itself, so uppercase classes like %u/%A keep their meaning. Callers validate the
-- pattern up front.
function Format.MakeFindMatcher(opts)
	local insensitive = opts.findInsensitive
	local searchKeys = opts.findKeys
	local searchValues = opts.findValues
	local searchFuncs = opts.findFuncs
	local plain = not opts.findPattern
	local scanLimit = Format.FIND_SCAN_LIMIT
	local term = insensitive and string.lower(opts.find) or opts.find
	-- Only strings and numbers, never a tostring of an arbitrary object: a value in _G
	-- can be a multi-MB string, or userdata whose __tostring is slow or non-terminating,
	-- and either would hang the whole walk.
	local function matches(x)
		local s
		if isstring(x) then
			s = x
		elseif isnumber(x) then
			s = tostring(x)
		else
			return false
		end

		if #s > scanLimit then s = string.sub(s, 1, scanLimit) end
		if insensitive then s = string.lower(s) end
		return string.find(s, term, 1, plain) ~= nil
	end

	local function funcReason(fn)
		if debug.getinfo(fn, "S").what == "C" then return end
		local ok, data = pcall(jit.decompiler2.metadata, fn)
		if not ok or not data then return end
		local hits = {}
		for _, v in ipairs(data.stringConsts) do
			if matches(v) then hits[#hits + 1] = fmt("const \"%s\"", v) end
		end
		for _, name in pairs(data.upvalueNames) do
			if matches(name) then hits[#hits + 1] = "upval " .. name end
		end
		for idx, v in pairs(data.upvalueValues) do
			if not istable(v) and matches(v) then
				hits[#hits + 1] = fmt("upval %s = %s", data.upvalueNames[idx] or idx, Format.FormatShort(v))
			end
		end
		for _, name in pairs(data.paramNames) do
			if matches(name) then hits[#hits + 1] = "param " .. name end
		end

		return #hits > 0 and table.concat(hits, ", ") or nil
	end

	-- Deliberately builds no access-path string: returning a descriptor lets the walk
	-- defer the expensive keyStr until there's something to report.
	local function test(k, v)
		local key = searchKeys and matches(k) or false
		local val = searchValues and not istable(v) and not isfunction(v) and matches(v) or false
		local reason
		if searchFuncs and isfunction(v) then reason = funcReason(v) end
		if key or val or reason then return {key = key, val = val, reason = reason} end
	end

	-- The preview cap keeps escaping a matched multi-MB string from hanging here.
	local preview = Format.FIND_PREVIEW_LEN
	local function render(keyStr, v, desc)
		local lines
		if desc.key or desc.val then
			local valStr, cmt = Format.FormatShort(v, preview)
			local tag = desc.key and desc.val and "key+value" or desc.key and "key" or "value"
			lines = {fmt("%s = %s, -- [%s]%s", keyStr, valStr, tag, cmt and (" " .. cmt) or "")}
		end

		if desc.reason then
			local valStr, cmt = Format.FormatShort(v, preview)
			local line = fmt("%s = %s, -- [func: %s]%s", keyStr, valStr, desc.reason, cmt and (" " .. cmt) or "")
			if lines then lines[#lines + 1] = line else lines = {line} end
		end

		return lines
	end

	return test, render, funcReason
end

function Format.FindHeader(opts, count, truncated, max)
	local scopes = {}
	if opts.findKeys then scopes[#scopes + 1] = "keys" end
	if opts.findValues then scopes[#scopes + 1] = "values" end
	if opts.findFuncs then scopes[#scopes + 1] = "functions" end
	local flags = {}
	if opts.findPattern then flags[#flags + 1] = "pattern" end
	if opts.findInsensitive then flags[#flags + 1] = "case-insensitive" end
	local suffix = #flags > 0 and (" (" .. table.concat(flags, ", ") .. ")") or ""
	local header = fmt(
		"-- %d match%s for \"%s\" in %s%s",
		count, count == 1 and "" or "es", opts.find, table.concat(scopes, "+"), suffix
	)
	if truncated then header = header .. fmt(", showing first %d", max) end
	return header
end

-- `elapsed` seconds, when given, is appended to the header so async walks report timing.
local function findText(opts, results, truncated, max, elapsed)
	local header = Format.FindHeader(opts, #results, truncated, max)
	if elapsed then header = header .. fmt(" (took %.2fs)", elapsed) end
	if #results == 0 then return header end
	return header .. "\n" .. table.concat(results, "\n")
end

-- Matched but not recursed into: self-referential and duplicate-heavy globals plus
-- metatable __index chains, mirroring Facepunch's lua_find. Skipping descent cuts walk
-- time and noise. FIND_MAX_DEPTH keeps a deep chain from overflowing the Lua stack.
Format.FIND_SKIP_KEYS = {_G = true, _R = true, _M = true, _E = true, _LOADED = true, __index = true}
Format.FIND_MAX_DEPTH = 100
-- _G holds multi-MB strings (embedded HTML, caches). SCAN_LIMIT caps how much of a
-- candidate is matched against; PREVIEW_LEN caps how much of a match is escaped+shown.
Format.FIND_SCAN_LIMIT = 8192
Format.FIND_PREVIEW_LEN = 160
local function findSkip(k) return Format.FIND_SKIP_KEYS[k] == true end

-- A dotted path for safe string keys, else a bracketed FormatShort. Only called on a
-- match or a recurse, never per non-matching leaf, so its cost stays off the hot path.
function Format.FindKeyStr(path, k)
	if isstring(k) and Noir.Utils.IsSafeKey(k) then
		return path == "" and k or (path .. "." .. k)
	end

	-- A key can itself be a huge string, whose escaping would otherwise hang here.
	return path .. fmt("[%s]", Format.FormatShort(k, Format.FIND_PREVIEW_LEN))
end

-- Checked up front so a malformed pattern fails with one clear message instead of
-- erroring on every candidate mid-walk.
local function findPatternError(opts)
	if not opts.findPattern then return end
	local term = opts.findInsensitive and string.lower(opts.find) or opts.find
	if pcall(string.find, "", term) then return end
	return fmt("-- invalid Lua pattern: \"%s\"", opts.find)
end

-- Walks a table root off Noir.TableSearch's time-budgeted driver so it never freezes
-- the realm, then calls onDone(finalString). A non-table root is cheap enough to handle
-- synchronously. Returns the job, or nil for that synchronous path.
function Format.DeepFindAsync(root, opts, onDone)
	local patternErr = findPatternError(opts)
	if patternErr then
		onDone(patternErr)
		return
	end

	local max = opts.findMaxResults or 500
	if not istable(root) or IsColor(root) then
		local results = {}
		if opts.findFuncs and isfunction(root) then
			local _, _, funcReason = Format.MakeFindMatcher(opts)
			local reason = funcReason(root)
			if reason then results[1] = fmt("%s -- [func: %s]", Format.FormatShort(root), reason) end
		end

		onDone(findText(opts, results, false, max))
		return
	end

	local test, render = Format.MakeFindMatcher(opts)
	return Noir.TableSearch.Start({
		root = root,
		test = test,
		render = render,
		skipDescend = findSkip,
		frameBudget = opts.findBudgetMs and (opts.findBudgetMs / 1000) or nil,
		maxResults = max,
		maxDepth = opts.findMaxDepth,
		onDone = function(job) onDone(findText(opts, job.results, job.truncated, max, job.elapsed)) end
	})
end

function Format.FormatLong(val, level, opts, doneTbls)
	opts = opts or {}
	local doFull = opts.full
	local valType = type(val)
	if blacklistedTypes[valType] then return tostring(val) end
	level = level or 0
	doneTbls = doneTbls or {}
	-- An already-assembled string (an async find result, say) goes out verbatim rather
	-- than being re-quoted or re-searched.
	if opts.preformatted and level == 0 and isstring(val) then return val end
	local levelIndent = string.rep("    ", level)
	local maxDepth = opts.depth
	if maxDepth and level >= maxDepth then return Format.FormatShort(val) end
	if isstring(val) then
		if string.find(val, "\n") then
			val = string.Replace(val, "\\", "\\\\")
			val = string.Replace(val, "]", "\\]")
			return fmt("[[%s]]", val)
		else
			return Format.FormatShort(val)
		end
	elseif valType == "thread" then
		return tostring(val), coroutine.status(val)
	elseif isbool(val) or isnumber(val) then
		return Format.FormatShort(val)
	elseif isentity(val) then
		if IsValid(val) then
			if val:IsPlayer() then
				return fmt(
					"-- %s : %s\n%s-- %s\n%s-- %s\n%s-- http://steamcommunity.com/profiles/%s \n%s%s",
					Format.FormatShort(val), val:Nick(), levelIndent, val:SteamID(), levelIndent,
					val:GetModel(), levelIndent, val:SteamID64(), levelIndent,
					Format.FormatLong(val:GetTable(), level, opts, doneTbls)
				)
			else
				return fmt(
					"-- %s\n%s-- %s\n%s-- %s\n%s%s",
					Format.FormatShort(val), levelIndent, val:GetClass(), levelIndent, val:GetModel(), levelIndent,
					Format.FormatLong(val:GetTable(), level, opts, doneTbls)
				)
			end
		else
			return Format.FormatShort(val)
		end
	elseif isfunction(val) then
		local debugInfo = debug.getinfo(val)
		if debugInfo.what == "C" then
			return fmt("cfunc:%p", val)
		else
			return Format.ResolveFuncSource(val, level, opts)
		end
	elseif val and not istable(val) and isfunction(val.GetTable) then
		return fmt("-- %s\n%s", Format.FormatShort(val), Format.FormatLong(val:GetTable(), level, opts, doneTbls))
	elseif not istable(val) or IsColor(val) then
		return Format.FormatShort(val)
	end

	local total = table.Count(val)
	if total == 0 then return "{ }" end
	if opts.keys and level == 0 then
		local keys = {}
		for k, _ in Format.GetIterator(opts)(val) do
			local str = Format.FormatShort(k)
			table.insert(keys, str)
		end
		return "{\n  " .. table.concat(keys, ",\n  ") .. "\n}"
	end

	if opts.values and level == 0 then
		local values = {}
		for _, v in Format.GetIterator(opts)(val) do
			local str = Format.FormatShort(v)
			table.insert(values, str)
		end
		return "{\n  " .. table.concat(values, ",\n  ") .. "\n}"
	end

	local sequential = table.IsSequential(val)
	local result = "{"
	local done = 0
	local shouldExpand = doFull or opts.shallow or opts.depth
	-- Shared by the sequential and keyed branches, which differ only in how the key
	-- and line are rendered.
	local function formatEntry(v)
		local str, cmt
		local expandNested = (shouldExpand and not opts.shallow) or (opts.shallow and level == 0)
		if (expandNested or (level == 0 and istable(v) and table.Count(v) < 6)) and not doneTbls[v] then
			doneTbls[v] = true
			-- Nested calls don't inherit shallow, so they short-format instead.
			local nestedOpts = opts.shallow and {} or opts
			str, cmt = Format.FormatLong(v, level + 1, nestedOpts, doneTbls)
		else
			str, cmt = Format.FormatShort(v)
		end

		if cmt and string.find(cmt, "\n") then
			cmt = fmt(" --[[ %s ]]", cmt)
		elseif cmt then
			cmt = fmt(" -- %s", cmt)
		end

		return str, cmt or ""
	end

	for k, v in Format.GetIterator(opts)(val) do
		if done >= 100 and not doFull and not opts.depth and not opts.shallow then
			result = fmt("%s\n%s-- %s more...", result, string.rep(" ", (level + 1) * 4), total - done)
			break
		end

		done = done + 1

		local indent = string.rep(" ", (level + 1) * 4)
		local str, cmt = formatEntry(v)
		if sequential then
			result = fmt("%s\n%s%s,%s", result, indent, str, cmt)
		else
			if not isstring(k) then
				k = fmt("[%s]", Format.FormatShort(k))
			elseif not Noir.Utils.IsSafeKey(k) then
				k = fmt("[\"%s\"]", string.Replace(k, "\"", "\\\""))
			end

			result = fmt("%s\n%s%s = %s,%s", result, indent, k, str, cmt)
		end
	end

	result = result .. "\n" .. string.rep(" ", level * 4) .. "}"
	return result
end

-- Encode a captured console call as a JSON segment list -- {c = {r,g,b}} for a color,
-- else {t = string}. Preserves what the real function does: Color args paint the
-- following text, plain strings pass through unquoted, everything else still goes
-- through FormatLong so print(someTable) keeps showing the table. `n` is select("#")
-- so trailing and embedded nils survive.
function Format.FormatMsgSegments(message, args, n, opts)
	local shape = MSG_SHAPE[message] or {sep = ""}
	n = n or table.maxn(args)
	local segments = {}
	for i = 1, n do
		local v = args[i]
		if shape.color and IsColor(v) then
			segments[#segments + 1] = {c = {v.r, v.g, v.b}}
		else
			local text = isstring(v) and v or (Format.FormatLong(v, 0, opts))
			if shape.sep ~= "" and i < n then text = text .. shape.sep end
			segments[#segments + 1] = {t = text}
		end
	end

	-- The console already puts each captured call on its own line, so a trailing "\n"
	-- would leave a blank line after it.
	for i = #segments, 1, -1 do
		if segments[i].t then
			segments[i].t = segments[i].t:gsub("\n+$", "")
			break
		end
	end

	return util.TableToJSON(segments)
end

-- Returns nil if `body` isn't a segment-list payload, so callers can fall back to
-- plain-string rendering.
function Format.DecodeMsgSegments(body)
	local decoded = util.JSONToTable(body)
	if not istable(decoded) then return nil end
	return decoded
end

function Format.FormatMessage(message, messageData, displayFull)
	if message == "run" then
		if messageData[1] ~= true then
			return util.TableToJSON({false, messageData[2]})
		else
			return util.TableToJSON({true, Format.FormatMessage("return", messageData[2], displayFull)})
		end
	end

	-- Captured console functions ship a color-aware segment list rather than the indexed
	-- dump used for run return values.
	if Format.MessageFuncSet[message] then
		return Format.FormatMsgSegments(message, messageData.args, messageData.n, displayFull)
	end

	Noir.Debug("FormatMessage", messageData)
	local text = ""
	if #messageData == 1 then
		local formated, cmt = Format.FormatLong(messageData[1], 0, displayFull)
		if cmt then
			text = fmt("-- %s\n%s", cmt, formated)
		else
			text = formated
		end
	else
		local lines = {}
		for k, v in Format.GetIterator(displayFull)(messageData) do
			local formated, cmt = Format.FormatLong(v, 0, displayFull)
			if string.find(formated, "\n") then formated = "\n" .. formated .. "-- " .. (cmt or "") end
			table.insert(lines, fmt("-- %s : %s", k, formated))
		end

		text = table.concat(lines, "\n")
	end
	return text == "" and "nil" or text
end

-- Dumb Lua/GLua tokenizer: returns a flat sequence of alternating Color and string
-- values, the shape MsgC takes as varargs and the REPL's AppendColored takes as a list.
-- Palette is Monaco's built-in vs-dark and the categories are the tokens gmod-monaco's
-- GLua tokenizer emits, so console output matches the editor.
Format.SyntaxColors = {
	keyword = Color(86, 156, 214),
	identifier = Color(212, 212, 212),
	string = Color(206, 145, 120),
	number = Color(181, 206, 168),
	numberHex = Color(91, 180, 152),
	comment = Color(96, 139, 78),
	delimiter = Color(220, 220, 220),
}

local KEYWORDS = {}
for word in ("and break do else elseif end false for function goto if in local nil not "
	.. "or repeat return then true until while continue"):gmatch("%S+") do
	KEYWORDS[word] = true
end

-- Number of `=` signs in a long bracket opening at `i` ("[[", "[==[", ...), else nil.
local function longOpen(code, i)
	local eq = string.match(code, "^%[(=*)%[", i)
	return eq and #eq
end

-- Last character of a long bracket, or of a quoted string, starting at `i`. Unterminated
-- ones stop at the end of the string (or the line) rather than erroring.
local function longClose(code, i, level)
	local _, e = string.find(code, "]" .. string.rep("=", level) .. "]", i, true)
	return e or #code
end

local function quotedClose(code, i)
	local quote = string.sub(code, i, i)
	local j = i + 1
	while j <= #code do
		local ch = string.sub(code, j, j)
		if ch == "\\" then
			j = j + 2
		elseif ch == quote then
			return j
		elseif ch == "\n" then
			return j - 1
		else
			j = j + 1
		end
	end

	return #code
end

local function matchNumber(code, i)
	local hex = string.match(code, "^0[xX][%x_]*%x", i)
	if hex then return hex, true end
	return string.match(code, "^%d+%.?%d*[eE][-+]?%d+", i)
		or string.match(code, "^%.%d+[eE][-+]?%d+", i)
		or string.match(code, "^%d+%.?%d*", i)
		or string.match(code, "^%.%d+", i), false
end

-- `colors` optionally overrides Format.SyntaxColors (missing keys fall back to it).
function Format.Highlight(code, colors)
	if not isstring(code) then code = tostring(code) end
	local palette = Format.SyntaxColors
	if colors then
		palette = setmetatable({}, {__index = Format.SyntaxColors})
		for k, v in pairs(colors) do palette[k] = v end
	end

	local out, n = {}, 0
	local last = palette.identifier
	local function push(color, text)
		if text == "" then return end
		if n > 0 and out[n - 1] == color then
			out[n] = out[n] .. text
		else
			out[n + 1], out[n + 2] = color, text
			n = n + 2
		end

		last = color
	end

	local i, len = 1, #code
	while i <= len do
		local c = string.sub(code, i, i)
		local ws = string.match(code, "^%s+", i)
		local level = (c == "[" or c == "-") and longOpen(code, c == "-" and i + 2 or i) or nil
		if ws then
			-- Previous colour, so whitespace never breaks a merged run.
			push(last, ws)
			i = i + #ws
		elseif c == "-" and string.sub(code, i + 1, i + 1) == "-" then
			local stop = level and longClose(code, i + 2, level) or (string.find(code, "\n", i, true) or len + 1) - 1
			push(palette.comment, string.sub(code, i, stop))
			i = stop + 1
		elseif c == "/" and string.sub(code, i + 1, i + 1) == "/" then
			local stop = (string.find(code, "\n", i, true) or len + 1) - 1
			push(palette.comment, string.sub(code, i, stop))
			i = stop + 1
		elseif c == "/" and string.sub(code, i + 1, i + 1) == "*" then
			local _, stop = string.find(code, "*/", i + 2, true)
			push(palette.comment, string.sub(code, i, stop or len))
			i = (stop or len) + 1
		elseif c == "[" and level then
			local stop = longClose(code, i, level)
			push(palette.string, string.sub(code, i, stop))
			i = stop + 1
		elseif c == "\"" or c == "'" then
			local stop = quotedClose(code, i)
			push(palette.string, string.sub(code, i, stop))
			i = stop + 1
		elseif string.match(c, "[%a_]") then
			local name = string.match(code, "^[%w_]+", i)
			push(KEYWORDS[name] and palette.keyword or palette.identifier, name)
			i = i + #name
		elseif string.match(c, "%d") or (c == "." and string.match(string.sub(code, i + 1, i + 1), "%d")) then
			local num, isHex = matchNumber(code, i)
			push(isHex and palette.numberHex or palette.number, num)
			i = i + #num
		else
			push(palette.delimiter, c)
			i = i + 1
		end
	end

	return out
end

-- Chunked because a long snippet can outgrow a single vararg unpack; an even chunk keeps
-- a colour leading.
function Format.PrintCode(code, colors)
	local segs = Format.Highlight(code, colors)
	for i = 1, #segs, 64 do
		MsgC(unpack(segs, i, math.min(i + 63, #segs)))
	end
end

function Format.RegisterDashboard()
	if not Noir.Dashboard then return end
	if Format.DashboardRegistered then Noir.Dashboard.Unregister("Output") end
	Noir.Dashboard.Register("Output", {
		{
			key = "tableSort",
			type = "dropdown",
			label = "Table sort order",
			description = "How table contents are ordered when formatting output.",
			category = "Formatting",
			default = "pairs",
			options = {
				{label = "Unsorted (pairs)", value = "pairs"},
				{label = "Sorted by key (SortedPairs)", value = "SortedPairs"},
				{label = "Sorted by value (SortedPairsByValue)", value = "SortedPairsByValue"}
			}
		},
		-- Tried in priority order, falling through when disabled or unavailable.
		-- See Format.ResolveFuncSource.
		{
			key = "funcSourceLocalFile",
			type = "bool",
			label = "Read from local file",
			description = "Highest priority. Show a function's original source read straight from disk (GAME path) when the file is available. Falls back to decompiling, then disassembling.",
			category = "Function source",
			default = false
		},
		{
			key = "funcSourceDecompile",
			type = "bool",
			label = "Decompile bytecode",
			description = "Reconstruct readable pseudo-Lua from a function's bytecode. When off, the raw bytecode disassembly is shown instead. Disassembly is always the final fallback.",
			category = "Function source",
			default = true
		}
	}, {
		icon = "icon16/text_align_left.png",
		description = "Output formatting settings"
	})
	Format.DashboardRegistered = true

	-- Carried in the run data and applied on whichever realm runs the walk.
	if Format.SearchDashboardRegistered then Noir.Dashboard.Unregister("Search") end
	Noir.Dashboard.Register("Search", {
		{
			key = "frameBudgetMs",
			type = "slider",
			label = "Frame budget (ms)",
			description = "How long a --find table walk may work per frame. Higher = faster searches, lower = smoother framerate.",
			default = 16,
			min = 1,
			max = 33,
			decimals = 0,
			category = "Performance"
		},
		{
			key = "maxResults",
			type = "number",
			label = "Max results",
			description = "Cap on the number of matches a --find search collects before stopping.",
			default = 500,
			min = 1,
			category = "Performance"
		},
		{
			key = "maxDepth",
			type = "number",
			label = "Max depth",
			description = "How deep a --find search recurses into nested tables before stopping (guards against pathological trees).",
			default = 100,
			min = 1,
			category = "Performance"
		}
	}, {
		icon = "icon16/magnifier.png",
		description = "Deep-find (--find) search settings"
	})
	Format.SearchDashboardRegistered = true
end

-- Getters so callers read config through this module, which owns the Dashboard
-- categories, instead of re-typing the category/key literals. Empty off the client,
-- letting callers fall back to defaults.
function Format.GetOutputSettings()
	if not (CLIENT and Noir.Dashboard) then return {} end
	return {
		sortMode = Noir.Dashboard.Get("Output", "tableSort"),
		funcSourceLocalFile = Noir.Dashboard.Get("Output", "funcSourceLocalFile"),
		funcSourceDecompile = Noir.Dashboard.Get("Output", "funcSourceDecompile"),
	}
end

function Format.GetSearchSettings()
	if not (CLIENT and Noir.Dashboard) then return {} end
	return {
		frameBudgetMs = Noir.Dashboard.Get("Search", "frameBudgetMs"),
		maxResults = Noir.Dashboard.Get("Search", "maxResults"),
		maxDepth = Noir.Dashboard.Get("Search", "maxDepth"),
	}
end
