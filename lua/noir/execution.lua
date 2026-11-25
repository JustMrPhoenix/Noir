Noir.JSRuntime = [[window.__noir = window.__noir || {};
window.__noir.fmt = function(a){ try { return (a !== null && typeof a === "object") ? JSON.stringify(a) : String(a); } catch(e){ return String(a); } };
window.__noir.eval = function(id, code, captureLog){
	var orig;
	if (captureLog) {
		orig = { log: console.log, warn: console.warn, debug: console.debug, error: console.error };
		var send = function(kind){ return function(){ noirjs.OnResult(id, kind, Array.prototype.map.call(arguments, window.__noir.fmt).join(" ")); }; };
		console.log = send("log"); console.warn = send("warn"); console.debug = send("debug"); console.error = send("error");
	}
	try {
		noirjs.OnResult(id, "return", window.__noir.fmt((0, eval)(code)));
	} catch(err) {
		noirjs.OnResult(id, "ERROR", (err && err.stack) ? String(err.stack) : String(err));
	} finally {
		if (orig) { console.log = orig.log; console.warn = orig.warn; console.debug = orig.debug; console.error = orig.error; }
	}
};
window.__noir.run = function(code){
	var ours = { log: console.log, warn: console.warn, debug: console.debug, error: console.error };
	var orig = window.__noirOrigConsole || ours;
	try {
		console.log = orig.log; console.warn = orig.warn; console.debug = orig.debug; console.error = orig.error;
		(0, eval)(code);
	} catch(err) {
		orig.error((err && err.stack) ? String(err.stack) : String(err));
	} finally {
		console.log = ours.log; console.warn = ours.warn; console.debug = ours.debug; console.error = ours.error;
	}
};]]

-- RunJavascript this directly rather than via PANEL:RunJS: user JS routinely contains
-- %, and here the code is a Format argument rather than part of the template.
function Noir.BuildJSEval(identifier, code, captureLog)
	return Format([[window.__noir.eval("%s", "%s", %s);]],
		identifier:JavascriptSafe(), code:JavascriptSafe(), captureLog and "true" or "false")
end

function Noir.BuildJSEditorRun(code)
	return Format([[window.__noir.run("%s");]], code:JavascriptSafe())
end

function Noir.RunCode(code, identifier, environment, quiet)
	identifier = identifier or "Noir.RunCode"
	local compileResults = CompileString(code, identifier, false)
	if not isfunction(compileResults) then
		if not quiet then Noir.Error("[", identifier, "] Error compiling code: " .. compileResults, "\n") end
		return false, compileResults
	end

	if environment then debug.setfenv(compileResults, environment) end
	local call_results = {pcall(compileResults)}
	Noir.Debug("RunCode", identifier, call_results)
	if not table.remove(call_results, 1) then
		local msg = call_results[1]
		if not quiet then Noir.Error("[", identifier, "] Error pcalling code: " .. tostring(msg), "\n") end
		return false, msg
	end
	return true, call_results
end

function Noir.EvalCode(code, identifier, runner)
	identifier = identifier or "Noir.EvalCode"
	-- Prefer expression form so `Entity(5)` returns a value; fall back to a block.
	if isfunction(CompileString("return " .. code, identifier, false)) then
		code = "return " .. code
	end

	runner = runner or (SERVER and Entity(0) or LocalPlayer())
	local vars = Noir.Environment.MakeVars()
	Noir.Search.PopulateVars(vars, runner)
	return Noir.RunCode(code, identifier, Noir.Environment.MakeEnvTable(vars, true), true)
end

local function logRun(verb, sender, channelId, data)
	Noir.Msg(verb .. " code(", Color(0, 120, 205), channelId, Color(255, 255, 255), "): ", -- ):
		Color(230, 220, 115), data.identifier,
		Color(255, 255, 255), " [",
		Color(0, 150, 0), sender == Entity(0) and "(SERVER)" or sender:Nick() .. "(" .. sender:SteamID() .. ")",
		Color(255, 255, 255), " => ",
		Color(0, 150, 0), isentity(data.target) and data.target:Nick() .. "(" .. data.target:SteamID() .. ")" or data.target:upper(),
		Color(255, 255, 255), "]\n")
end

-- Keyed by run channel id so a channel close can cancel the walk mid-search.
local FindJobs = {}

-- Shared by the local "self" path and the channel receive handler.
local function runAndReply(runner, channelId, code, identifier, vars, data)
	local context = Noir.Environment.CreateContext(runner, channelId, vars)

	-- SWEP/SENT auto-mode: wrapping the body in Start/End means the user writes only
	-- the SWEP/ENT body. Registration happens in whichever realm executes the code.
	local entType = data.entType
	if entType == "SWEP" then
		Noir.StartWeapon(data.entClass, context.Upvalues)
	elseif entType == "SENT" then
		Noir.StartEntity(data.entClass, context.Upvalues)
	end

	local done, returns = Noir.RunCode(code, identifier, context.EnvTable)

	if entType == "SWEP" or entType == "SENT" then
		-- A body that called endswep/endsent itself already cleared the build; finishing
		-- again would double-register.
		local building = entType == "SWEP" and context.Upvalues.SWEP or context.Upvalues.ENT
		if done and istable(building) then
			local finish = entType == "SWEP" and Noir.EndWeapon or Noir.EndEntity
			local ok, err = pcall(finish, context.Upvalues, {spawn = data.spawn, reinit = true})
			if not ok then done, returns = false, err end
		else
			-- Broken run or stray half-built build -- drop it so it can't leak.
			Noir.ClearEntityBuild(context.Upvalues)
		end
	end

	context.RunResults = {done, returns}

	-- Walked asynchronously so a large tree like _G doesn't freeze this realm; the
	-- result arrives on the same channel once complete.
	if done and data.find then
		local job = Noir.Format.DeepFindAsync(returns[1], data, function(text)
			FindJobs[channelId] = nil
			Noir.Environment.SendMessage(runner, channelId, "run", {true, {text}, opts = {preformatted = true}})
		end)

		-- A job means the walk really is running in the background (a non-table root
		-- replies instantly). The status goes out as plain output rather than the run's
		-- answer, so the real result can still land as the answer.
		if job then
			FindJobs[channelId] = job
			Noir.Environment.SendMessage(runner, channelId, "searching", {
				Format("-- searching for %q ...", data.find),
				opts = {preformatted = true}
			})
		end

		return
	end

	if not done and not isstring(returns) then returns = Noir.Format.FormatLong(returns, 0, data) end
	Noir.Environment.SendMessage(runner, channelId, "run", {
		done,
		returns,
		opts = data
	})

	if not done then
		ErrorNoHalt(Format("[%s] %s", identifier, returns))
		print()
	end
end

-- k/v/f select keys, values or function bodies; i is case-insensitive. Ordered most
-- specific first so a prefix like --find can't shadow --findre.
local FIND_SPECS = {
	{flag = "findfre", keys = false, values = false, funcs = true, insensitive = true, pattern = true},
	{flag = "findre", keys = true, values = true, funcs = false, insensitive = true, pattern = true},
	{flag = "findki", keys = true, values = false, funcs = false, insensitive = true},
	{flag = "findvi", keys = false, values = true, funcs = false, insensitive = true},
	{flag = "findfi", keys = false, values = false, funcs = true, insensitive = true},
	{flag = "findk", keys = true, values = false, funcs = false, insensitive = false},
	{flag = "findv", keys = false, values = true, funcs = false, insensitive = false},
	{flag = "findf", keys = false, values = false, funcs = true, insensitive = false},
	{flag = "findi", keys = true, values = true, funcs = false, insensitive = true},
	-- The bare --find is pattern-based; the literal variants above are for substrings.
	{flag = "find", keys = true, values = true, funcs = false, insensitive = true, pattern = true},
}

-- Parse the REPL output-format and deep-find directives out of the code string onto
-- the run `data`. A find's term is the next whitespace-delimited token, matched
-- against the case-preserved code.
-- Flags are matched against the source with string literals blanked out: a run whose
-- code merely contains the text "--keys" inside a string used to silently change its
-- own output mode. Line comments are kept, so `return x --full` still works; a long
-- bracket takes the block-comment form with it, which is no loss. An escaped quote
-- inside a literal can leave a fragment behind, but a fragment is never valid flag text.
local function stripStringLiterals(code)
	code = string.gsub(code, "%[(=*)%[.-%]%1%]", " ")
	code = string.gsub(code, "\"[^\"\n]*\"", " ")
	code = string.gsub(code, "'[^'\n]*'", " ")
	return code
end

local function parseOutputFlags(rawCode, data)
	local code = stripStringLiterals(rawCode)
	local lowerCode = string.lower(code)
	if string.find(lowerCode, "%-%-full") then data.full = true end
	if string.find(lowerCode, "%-%-shallow") then data.shallow = true end
	if string.find(lowerCode, "%-%-keys") then data.keys = true end
	if string.find(lowerCode, "%-%-values") then data.values = true end
	local depthMatch = string.match(lowerCode, "%-%-depth%s+(%d+)")
	if depthMatch then data.depth = tonumber(depthMatch) end

	for _, spec in ipairs(FIND_SPECS) do
		local term = string.match(code, "%-%-" .. spec.flag .. "%s+(%S+)")
		if term then
			data.find = term
			data.findKeys = spec.keys
			data.findValues = spec.values
			data.findFuncs = spec.funcs
			data.findInsensitive = spec.insensitive
			data.findPattern = spec.pattern
			break
		end
	end
end

-- In the order "auto" prefers them: GCompute streams real output back, luadev is
-- fire-and-forget.
local FALLBACKS = {
	{name = "gcompute", get = function() return Noir.GCompute end},
	{name = "luadev", get = function() return Noir.LuaDev end},
}

-- Naming a runtime pins it, so a server running both can be tested against either.
Noir.FallbackConvar = CLIENT and CreateConVar("noir_fallback", "auto", FCVAR_ARCHIVE,
	"Runtime to fall back to when the server does not run Noir: auto, gcompute, luadev, none")

-- Returns the compat sender module (whose .SendCode is Noir.SendCode-shaped), or nil
-- plus a reason distinguishing "none available" from "the pinned one isn't here".
function Noir.RemoteFallback()
	local mode = Noir.FallbackConvar and string.lower(string.Trim(Noir.FallbackConvar:GetString())) or "auto"
	if mode == "none" then return nil, "fallbacks are disabled (noir_fallback none)" end

	for _, entry in ipairs(FALLBACKS) do
		if mode == "auto" or mode == entry.name then
			local module = entry.get()
			if module and module.IsAvailable() then return module end
			-- Pinned to this one, so don't silently use the other.
			if mode == entry.name then
				return nil, Format("%s is pinned by noir_fallback, but is not usable here", entry.name)
			end
		end
	end

	if mode ~= "auto" then return nil, Format("unknown noir_fallback value %q", mode) end
	return nil, "this server does not run Noir, GCompute, or luadev"
end

-- Human-readable target name for status and log text.
function Noir.TargetLabel(target)
	if target == "self" then return "self" end
	if target == "server" then return "server" end
	if target == "clients" then return "all clients" end
	if target == "shared" then return "shared (client + server)" end
	if isentity(target) and IsValid(target) and target:IsPlayer() then return target:Nick() end
	return tostring(target)
end

-- Appended to run-status text so a fallback run is visibly a fallback, e.g.
-- " [via GCompute]". Empty when the server runs Noir itself.
function Noir.RemoteFallbackSuffix(target)
	if target == "self" then return "" end
	if Noir.Network.IsAvailable() then return "" end
	local fallback = Noir.RemoteFallback()
	if fallback == Noir.GCompute then return " [via GCompute]" end
	if fallback == Noir.LuaDev then return " [via luadev]" end
	return ""
end

-- The chunk name a run compiles under -- an editor tab, an autorun file, "Noir.replN".
-- Errors then read "<name>:<line>: ...", which Utils.ParseLuaError pulls the line back
-- out of for the editor's Monaco marker. Normalised here so the remote fallbacks name
-- their runs the same way.
function Noir.RunName(identifier)
	if not isstring(identifier) or identifier == "" then return "Noir.Run" end
	return identifier
end

function Noir.SendCode(code, target, identifier, channelId, opts)
	identifier = Noir.RunName(identifier)

	if target ~= "self" and not Noir.Network.IsAvailable() then
		-- Noir isn't on the server; fall back to a runtime both ends can speak.
		local fallback, reason = Noir.RemoteFallback()
		if fallback then
			return fallback.SendCode(code, target, identifier, channelId, opts)
		end
		Noir.ErrorT("Cannot run remotely: ", reason)
	end

	-- Callers normally OpenChannel first to register handlers; this covers the direct
	-- and self callers that don't.
	channelId = channelId or Noir.Network.OpenChannel("runCode", target)
	local ch = Noir.Network.EnsureRecord(channelId, {
		type = "runCode",
		target = target,
		opener = SERVER and Entity(0) or LocalPlayer(),
	})

	-- Friendly label for `noir_unsubscribe` listing/auto-suggestion.
	ch.label = identifier

	local data = {
		target = target,
		identifier = identifier,
		vars = Noir.Environment.MakeVars()
	}

	local outputSettings = Noir.Format.GetOutputSettings()
	data.sortMode = outputSettings.sortMode
	-- Applied target-side in Format.ResolveFuncSource.
	data.funcSourceLocalFile = outputSettings.funcSourceLocalFile
	data.funcSourceDecompile = outputSettings.funcSourceDecompile

	-- Rides to the target realm, where runAndReply wraps the body in Start/End.
	if istable(opts) and (opts.entType == "SWEP" or opts.entType == "SENT") then
		data.entType = opts.entType
		data.entClass = opts.entClass
		data.spawn = opts.spawn and true or false
	end

	parseOutputFlags(code, data)

	-- The walk runs on the target realm, so the client's perf settings ride along.
	if data.find then
		local searchSettings = Noir.Format.GetSearchSettings()
		data.findBudgetMs = searchSettings.frameBudgetMs
		data.findMaxResults = searchSettings.maxResults
		data.findMaxDepth = searchSettings.maxDepth
	end

	-- The walk may run on the server, so the HUD has no local job to poll.
	if data.find and CLIENT and Noir.SearchHUD then
		Noir.SearchHUD.TrackFind(channelId, identifier)
	end

	if target == "self" then
		local me = SERVER and Entity(0) or LocalPlayer()
		runAndReply(me, channelId, code, identifier, Noir.Environment.MakeVars(), data)
		return channelId
	end

	-- The channel carries the run's output back on the same id for as long as the run
	-- keeps replying, which for hooks and timers can be long after it "finished".
	Noir.Debug("SendCode", data, code)
	Noir.Network.OpenSend(channelId, code, data)
	return channelId
end

-- A run channel has no deadline of its own -- hooks and timers can keep replying long
-- after `done` -- so a far-end close carrying a reason is the only way a refusal or a
-- vanished target ever reaches the run's output surface.
function Noir.OnRunRefused(channelId, callback)
	Noir.Network.OnChannelClose(channelId, function(id, _, reason)
		if reason then callback(reason, id) end
	end)
end

-- Run `code` on `target` ("self"/"server"/"shared"/"clients"/a Player) and stream each
-- reply to onResult{sender, done, returns, channelId}. Returns the run channel id, or
-- nil on failure; close it with Network.CloseChannel once you're done listening, since
-- the run may keep replying indefinitely. For a synchronous local eval that returns
-- real Lua values rather than formatted strings, use Noir.EvalCode.
function Noir.Run(code, target, onResult, identifier, opts)
	identifier = identifier or "Noir.Run"
	local id = Noir.Network.OpenChannel("runCode", target)
	if not id then return end
	if onResult then
		Noir.Environment.RegisterHandler(function(sender, channelId, _, data)
			local done, returns, ok = Noir.Environment.DecodeRunResult(data)
			-- A run frame is always JSON, so a decode failure means a corrupt or hostile
			-- frame -- surface it rather than delivering nil silently.
			if not ok then done, returns = false, "-- malformed run result" end
			onResult({
				sender = sender,
				done = done,
				returns = returns,
				channelId = channelId
			})
		end, id, "run")
	end

	if onResult then
		Noir.OnRunRefused(id, function(reason, channelId)
			onResult({done = false, returns = reason, channelId = channelId})
		end)
	end

	-- SendCode throws (and logs why) when a remote target is unreachable; tear the
	-- channel down rather than hand back a dead one.
	local ok, err = pcall(Noir.SendCode, code, target, identifier, id, opts)
	if not ok then
		Noir.Debug("Noir.Run send failed", err)
		Noir.Network.CloseChannel(id)
		return
	end

	return id
end

function Noir.RunOnSelf(code, onResult, identifier) return Noir.Run(code, "self", onResult, identifier) end
function Noir.RunOnServer(code, onResult, identifier) return Noir.Run(code, "server", onResult, identifier) end
function Noir.RunShared(code, onResult, identifier) return Noir.Run(code, "shared", onResult, identifier) end
function Noir.RunOnClients(code, onResult, identifier) return Noir.Run(code, "clients", onResult, identifier) end
function Noir.RunOnClient(code, ply, onResult, identifier) return Noir.Run(code, ply, onResult, identifier) end

Noir.Network.ChannelHandlers["runCode"] = {
	-- Injects server-only vars before the open is forwarded.
	serverOpen = function(sender, channelId, data)
		Noir.Environment.UpdateVarsSV(data)
		if data.target == "server" then return end
		logRun("Sending", sender, channelId, data)
	end,
	-- `sender` is the run's initiator, so replying to it sends output back to whoever
	-- started the run.
	open = function(sender, channelId, data)
		logRun("Running", sender, channelId, data)
		runAndReply(sender, channelId, data.string, data.identifier, data.vars, data)
	end,
	close = function(channelId, ch)
		if FindJobs[channelId] then
			Noir.TableSearch.CancelJob(FindJobs[channelId])
			FindJobs[channelId] = nil
		end

		local contexts = Noir.Environment.Contexts[ch.opener]
		if contexts then contexts[channelId] = nil end
	end
}
