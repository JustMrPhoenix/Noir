local WHITE = Color(255, 255, 255)
NDL.injections = NDL.injections or {}
NDL.originalFuncs = NDL.originalFuncs or {}
NDL.traces = NDL.traces or {}
-- Tracers keep every call's args, returns and traceback, which on a hot function would
-- grow forever and pin whatever it captured. Oldest records are dropped past this.
NDL.MaxTraceRecords = NDL.MaxTraceRecords or 1000

local function pushTrace(originalFunc, TraceData)
	local records = NDL.traces[originalFunc]
	records[#records + 1] = TraceData
	if #records > NDL.MaxTraceRecords then table.remove(records, 1) end
end

-- FilterFuncs should return true, the table of arguments to pass to the original function
function NDL.MakeArgsFilter(originalFunc, filterFunc)
	return function(...)
		local succ, res = NDL.PCall(filterFunc, ...)
		if succ then
			local toFilter = table.remove(res, 1)
			if toFilter == true then
				return originalFunc(unpack(res))
			else
				return originalFunc(...)
			end
		else
			NDL.Error("Error executing args filter func: ", Color(200, 0, 0), res, "\n")
			return originalFunc(...)
		end
	end
end

-- A call tracer collecting metrics, calling additionalCallback with the data afterwards.
-- A trailing number limits how many calls are traced; past the limit the original is
-- called directly, untraced.
function NDL.MakeCallTracer(originalFunc, name, additionalCallback, limit)
	if isnumber(additionalCallback) then
		limit = additionalCallback
		additionalCallback = nil
	end

	name = name or tostring(originalFunc)
	NDL.traces[originalFunc] = NDL.traces[originalFunc] or {}
	local count = 0
	return function(...)
		if limit and count >= limit then return originalFunc(...) end
		count = count + 1
		NDL.Msg("Traced function called ", Color(0, 150, 0), name, "\n")
		NDL.Msg("ArgList: ")
		local args = {...}
		for k, v in pairs(args) do
			MsgC("\t", Color(0, 200, 0), k, WHITE, ": ", Color(0, 150, 0), Noir.Format.FormatShort(v))
		end

		MsgC(WHITE, "\t(Total:", Color(0, 200, 0), #args, WHITE, ")\n")
		local trace = NDL.PrintTrace(4)
		local startCall = SysTime()
		local returns = {originalFunc(...)}
		local finishCall = SysTime()
		NDL.Msg("Took ", Color(0, 200, 0), math.Round((SysTime() - startCall) * 1000, 4), WHITE, "ms to run\n")
		NDL.Msg("Returns: ")
		for k, v in pairs(returns) do
			MsgC("\t", Color(0, 200, 0), k, WHITE, ": ", Color(0, 150, 0), Noir.Format.FormatShort(v))
		end

		MsgC(WHITE, "\t(Total:", Color(0, 200, 0), #returns, WHITE, ")\n")
		local TraceData = {
			args = args,
			returns = returns,
			startCall = startCall,
			finishCall = finishCall,
			trace = trace
		}

		pushTrace(originalFunc, TraceData)
		if additionalCallback and isfunction(additionalCallback) then additionalCallback(TraceData) end
		return unpack(returns)
	end
end

-- A trailing number limits how many errors are traced; past the limit the original is
-- called directly.
function NDL.MakeErrorTracer(originalFunc, name, additionalCallback, limit)
	if isnumber(additionalCallback) then
		limit = additionalCallback
		additionalCallback = nil
	end

	name = name or tostring(originalFunc)
	NDL.traces[originalFunc] = NDL.traces[originalFunc] or {}
	local count = 0
	return function(...)
		if limit and count >= limit then return originalFunc(...) end
		local startCall = SysTime()
		local results = {pcall(originalFunc, ...)}
		local finishCall = SysTime()
		local success = table.remove(results, 1)
		if success then return unpack(results) end
		count = count + 1
		NDL.Msg("Traced function had an error ", Color(0, 150, 0), name, "\n")
		NDL.Msg("ArgList: ")
		local args = {...}
		for k, v in pairs(args) do
			MsgC("\t", Color(0, 200, 0), k, WHITE, ": ", Color(0, 150, 0), Noir.Format.FormatShort(v))
		end

		MsgC(WHITE, "\t(Total:", Color(0, 200, 0), #args, WHITE, ")\n")
		local trace = NDL.PrintTrace(4)
		NDL.Msg("Took ", Color(0, 200, 0), math.Round((SysTime() - startCall) * 1000, 4), WHITE, "ms to run\n")
		NDL.Msg("Error: ", Color(200, 0, 0), results[1])
		local TraceData = {
			args = args,
			returns = results,
			startCall = startCall,
			finishCall = finishCall,
			trace = trace
		}

		pushTrace(originalFunc, TraceData)
		if additionalCallback and isfunction(additionalCallback) then additionalCallback(TraceData) end
		error(results[1])
	end
end

-- Injects stack: injecting over an existing inject pushes onto a per-(table, func) stack
-- so overlapping injects unwind one layer at a time. NDL.originalFuncs[toInject]
-- remembers whatever was in place, so restoring returns exactly the layer below.
function NDL.Inject(targetTbl, funcName, toInject)
	local original = rawget(targetTbl, funcName)
	if not original then return NDL.Error("Attempt to inject non-existent function") end
	NDL.injections[targetTbl] = NDL.injections[targetTbl] or {}
	local stack = NDL.injections[targetTbl][funcName] or {}
	NDL.injections[targetTbl][funcName] = stack
	stack[#stack + 1] = toInject
	NDL.originalFuncs[toInject] = original
	rawset(targetTbl, funcName, toInject)
end

-- Pops the top inject layer. Trace history is retained by design, so captured calls
-- survive teardown for later inspection -- NDL.WipeTraces frees it.
function NDL.RestoreInject(targetTbl, funcName)
	local tblInjects = NDL.injections[targetTbl]
	if not tblInjects then return end
	local stack = tblInjects[funcName]
	if not stack or #stack == 0 then return end
	local top = table.remove(stack)
	rawset(targetTbl, funcName, NDL.originalFuncs[top])
	NDL.originalFuncs[top] = nil
	if #stack == 0 then tblInjects[funcName] = nil end
end

-- Trace history is retained here too.
function NDL.RestoreAllInjects()
	for targetTbl, funcs in pairs(NDL.injections) do
		for funcName, stack in pairs(funcs) do
			if stack[1] then rawset(targetTbl, funcName, NDL.originalFuncs[stack[1]]) end
			for _, injected in ipairs(stack) do
				NDL.originalFuncs[injected] = nil
			end
		end
	end

	NDL.injections = {}
end

-- Frees whatever the traces pinned. The explicit counterpart to traces surviving an
-- inject restore.
function NDL.WipeTraces()
	NDL.traces = {}
end

-- C++-detour style: the detour receives the original as its first argument and returns
-- whatever the caller should get. Pass through with `return original(...)`, replace by
-- returning your own values, suppress by returning nothing. An error propagates to the
-- caller, so a broken detour fails the call rather than silently falling through.
function NDL.Detour(targetTbl, funcName, detourFunc)
	local original = rawget(targetTbl, funcName)
	NDL.Inject(targetTbl, funcName, function(...)
		return detourFunc(original, ...)
	end)
end

function NDL.FilterArgs(targetTbl, funcName, filterFunc)
	local original = rawget(targetTbl, funcName)
	NDL.Inject(targetTbl, funcName, NDL.MakeArgsFilter(original, filterFunc))
end

function NDL.TraceCalls(targetTbl, funcName, name)
	local original = rawget(targetTbl, funcName)
	NDL.Inject(targetTbl, funcName, NDL.MakeCallTracer(original, name or funcName))
end

function NDL.TraceOneCall(targetTbl, funcName, name)
	local original = rawget(targetTbl, funcName)
	NDL.Inject(targetTbl, funcName, NDL.MakeCallTracer(original, name or funcName, function()
		NDL.RestoreInject(targetTbl, funcName)
	end))
end

-- Escape hatch for when injection state is beyond repair. Superadmin-gated on the
-- server since it mutates shared state there; client-side it's local only.
concommand.Add("ndl_restoreall", function(ply)
	if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end
	NDL.RestoreAllInjects()
end)
concommand.Add("ndl_wipetraces", function(ply)
	if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end
	NDL.WipeTraces()
end)
