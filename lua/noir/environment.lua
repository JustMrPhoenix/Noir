local Environment = Noir.Environment or {}
Noir.Environment = Environment
-- The run context, messaging and per-run variable plumbing. The easylua-derived
-- entity search lives in search.lua.

function Environment.MakeVars()
	-- Runs on the SENDER and is networked to the target, so it may only hold plain
	-- networkable values. The magic search tables are closures and metatables, which
	-- can't survive that -- UpdateUpvals rebuilds them target-side.
	if SERVER then return {} end
	local ply = LocalPlayer()
	if not IsValid(ply) then return {} end
	local vars = {}
	vars.me = ply
	local trace = util.QuickTrace(ply:EyePos(), ply:GetAimVector() * 100000, {ply, ply:GetVehicle()})
	if trace.Entity:IsWorld() then trace.Entity = NULL end
	vars.trace = trace
	vars.this = trace.Entity
	vars.there = trace.HitPos
	vars.here = trace.StartPos
	vars.normal = trace.HitNormal
	vars.length = trace.StartPos:Distance(trace.HitPos)
	vars.wep = ply:GetActiveWeapon()
	vars.veh = ply:GetVehicle()
	vars.we = {}
	for _, v in pairs(ents.FindInSphere(ply:GetPos(), 512)) do
		if v:IsPlayer() then table.insert(vars.we, v) end
	end

	vars.dir = ply:GetAimVector()
	return vars
end

-- Send a run message back to the runner on the run's channel. Routing and the
-- local-delivery shortcut for self runs are handled inside Network.SendOnChannel.
function Environment.SendMessage(target, channelId, message, messageData)
	Noir.Debug("Env.SendMessage", target, channelId, message, messageData)
	local messageBody = Noir.Format.FormatMessage(message, messageData, messageData.opts)
	Noir.Debug("Env.SendMessageBODY", messageBody)
	local dst = (isentity(target) and target:EntIndex() == 0) and "server" or target
	Noir.Network.SendOnChannel(channelId, message, messageBody, dst)
end

-- The single decode point for every run-output consumer. Returns (done, returns, ok),
-- where ok is false when the payload wasn't valid JSON.
function Environment.DecodeRunResult(data)
	local tbl = util.JSONToTable(data)
	if not tbl then return nil, nil, false end
	return tbl[1], tbl[2], true
end

-- Wrapper over Network.OnChannel preserving the (sender, id, message, body) callback
-- shape that run.lua and repl.lua expect.
function Environment.RegisterHandler(callback, channelId, message)
	Noir.Network.OnChannel(channelId, message, function(sender, _, msg, data)
		callback(sender, channelId, msg, data.string)
	end)
end

-- Call from session/panel teardown, never on a run's `done` -- hooks and timers set
-- up by the run may still be replying.
function Environment.CloseRun(channelId)
	if not channelId then return end
	Noir.Network.CloseChannel(channelId)
end

local function runTargetName(target)
	if isentity(target) and IsValid(target) and target:IsPlayer() then return target:Nick() end
	return tostring(target)
end

-- The script-output streams we're subscribed to, as {id, label, target}. Excludes
-- non-run channels such as fileSearch.
-- `owner` defaults to this realm itself.
function Environment.GetRunChannels(owner)
	local me = owner or (SERVER and Entity(0) or LocalPlayer())
	local out = {}
	for id, ch in pairs(Noir.Network.Channels) do
		if ch.type == "runCode" and ch.opener == me then
			out[#out + 1] = {id = id, label = ch.label, target = ch.target}
		end
	end

	return out
end

-- Scoped to one channelId, so other runs still streaming to the console are untouched.
function Environment.UnsubscribeRun(channelId, owner)
	local ch = Noir.Network.Channels[channelId]
	if not ch or ch.type ~= "runCode" then return false end
	if ch.opener ~= (owner or (SERVER and Entity(0) or LocalPlayer())) then return false end
	Environment.CloseRun(channelId)
	return true
end

function Environment.UnsubscribeAllRuns(owner)
	local n = 0
	for _, run in ipairs(Environment.GetRunChannels(owner)) do
		Environment.CloseRun(run.id)
		n = n + 1
	end

	return n
end

Environment.MessageFuncs = {"print", "Msg", "MsgC", "MsgN", "MsgAll", "ErrorNoHalt"}
if SERVER then table.insert(Environment.MessageFuncs, "PrintMessage") end
local function traceback()
	-- First 2 and last 5 are environment and execution stuff
	local lvls, level = {}, 3
	while true do
		local info = debug.getinfo(level, "Sln")
		if not info then break end
		-- A suffix match, not a literal path: the addon folder is "noir" in prod but
		-- "noir-dev" on the dev symlink, so a full-path compare would never trim.
		if info.short_src and string.EndsWith(info.short_src, "/lua/noir/execution.lua") then
			table.remove(lvls)
			break
		end

		info.lvl = level
		table.insert(lvls, info)
		level = level + 1
	end
	return lvls
end

Environment.Contexts = {}
-- Only the newest context per runner is ever read, to recover `last` -- hence one
-- slot rather than an ever-growing history.
Environment.LastContext = Environment.LastContext or {}

-- Update upvalues on receiving end
function Environment.UpdateUpvals(context)
	local vars = context.Upvalues
	if IsValid(vars.this) then
		vars.phys = vars.this:GetPhysicsObject()
		vars.model = vars.this:GetModel()
	end

	local lastContext = Environment.LastContext[context.Runner]
	if lastContext then
		local lastRun = lastContext.RunResults
		if lastRun and lastRun[1] == true then
			local lastReturn = lastRun[2]
			if #lastReturn == 1 then
				vars.last = lastReturn[1]
			else
				vars.last = lastReturn
			end
		end
	end

	-- Built target-side: these hold closures and metatables MakeVars can't network.
	Noir.Search.PopulateVars(vars, context.Runner)
	vars.__ENV = vars
	vars.__CONTEXT = context
end

-- Update upvalues on server for stuff that is not avalible clientside
function Environment.UpdateVarsSV(data)
	local vars = data.vars
	if not istable(vars) then return end
	-- Computed here because it's server-only, so `these` stays accurate on a client
	-- target too.
	if IsValid(vars.this) then vars.__constrained = constraint.GetAllConstrainedEntities(vars.this) end
end

-- Sandbox env for debug.setfenv. __index resolves rawget -> upvalues -> _G ->
-- Noir.Search.FindEntity, so a bare `bob` finds player bob. Writes go to _G unless
-- `isolate`, which keeps them on the table itself.
local ENV_NILS = {CLIENT = true, SERVER = true}
function Environment.MakeEnvTable(upvalues, isolate)
	upvalues = upvalues or {}
	return setmetatable({}, {
		__index = function(self, key)
			local var = rawget(self, key)
			if var ~= nil then return var end
			local upval = upvalues[key]
			if upval ~= nil then return upval end
			local gvar = _G[key]
			if gvar ~= nil then return gvar end
			if not ENV_NILS[key] then
				var = Noir.Search.FindEntity(key, upvalues)
				if isentity(var) and var:IsValid() then return var end
				if var ~= nil and not isentity(var) then return var end
			end

			return nil
		end,
		__newindex = function(self, key, value)
			if isolate then
				rawset(self, key, value)
				return
			end

			_G[key] = value
		end
	})
end

function Environment.CreateContext(runner, channelId, vars)
	vars = vars or {}
	local ContextTable = {}
	ContextTable.ID = channelId
	ContextTable.Runner = runner
	-- A server-initiated run's runner is Entity(0), which has no SteamID.
	ContextTable.RunnerSteamID = runner:IsPlayer() and runner:SteamID() or "SERVER"
	ContextTable.IsolateGlobal = vars.__ISOLATE_GLOBALS or false
	ContextTable.Upvalues = vars or {}
	ContextTable.EnvTable = Environment.MakeEnvTable(ContextTable.Upvalues, ContextTable.IsolateGlobal)
	Environment.Contexts[runner] = Environment.Contexts[runner] or {}
	Environment.Contexts[runner][channelId] = ContextTable
	-- UpdateUpvals reads LastContext[runner] to bind `last`, so it has to run before
	-- the slot is overwritten below.
	Environment.UpdateUpvals(ContextTable)
	Environment.LastContext[runner] = ContextTable
	if vars.__NO_CAPTURE then return ContextTable end
	for _, v in pairs(Environment.MessageFuncs) do
		local original = _G[v]
		ContextTable.Upvalues[v] = function(...)
			-- pcall'd because the capture is best-effort: a formatting error must not abort
			-- the user's script, nor skip the real call below and swallow the output.
			if Noir.Network.Channels[channelId] then
				local ok, err = pcall(Environment.SendMessage, runner, channelId, v, {
					trace = traceback(),
					args = {...},
					n = select("#", ...),
				})
				if not ok then Noir.Debug("Message capture failed for ", v, ": ", err) end
			end

			original(...)
		end
	end
	return ContextTable
end

concommand.Add("noir_clearenvs", function(ply)
	if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end
	local cleared = 0
	for k, v in pairs(Environment.Contexts) do
		if not IsValid(k) then
			cleared = cleared + table.Count(v)
			Environment.Contexts[k] = nil
			Environment.LastContext[k] = nil
		end
	end

	Noir.Msg("Cleared ", Color(0, 150, 0), tostring(cleared), Color(255, 255, 255), " envs.\n")
end, nil, "Clears unused Noir environments")

concommand.Add("noir_clearenvs_all", function(ply)
	if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end
	local cleared = 0
	for _, v in pairs(Environment.Contexts) do
		cleared = cleared + table.Count(v)
	end

	Environment.Contexts = {}
	Environment.LastContext = {}

	Noir.Msg("Cleared ", Color(0, 150, 0), tostring(cleared), Color(255, 255, 255), " envs.\n")
end, nil, "Clears all Noir environments")

if SERVER then
	-- The network layer's own sweep clears Contexts[opener][channelId], but never the
	-- per-runner outer table or the `last` slot -- both keyed by the now-invalid entity.
	hook.Add("PlayerDisconnected", "Noir.Environment.Cleanup", function(ply)
		if not IsValid(ply) then return end
		Environment.Contexts[ply] = nil
		Environment.LastContext[ply] = nil
	end)
end

-- Unsubscribe from a run's script-output channel so it stops spamming the console.
-- `all` closes every run channel we opened.
concommand.Add("noir_unsubscribe", function(ply, cmd, args)
	if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end
	-- Only one of the two same-named concommands is reachable, so the server copy has
	-- to act on the caller's channels rather than its own.
	local owner = SERVER and IsValid(ply) and ply or nil
	local id = args[1]
	if not id or id == "" then
		local runs = Environment.GetRunChannels(owner)
		Noir.Msg("Usage: noir_unsubscribe <channelId|all>\n")
		if #runs == 0 then
			Noir.Msg("No active run channels.\n")
			return
		end

		Noir.Msg("Active run channels:\n")
		for _, run in ipairs(runs) do
			Noir.Msg("  ", Color(0, 120, 205), run.id, Color(255, 255, 255),
				Format("  %s -> %s\n", run.label or "?", runTargetName(run.target)))
		end

		return
	end

	if string.lower(id) == "all" then
		local n = Environment.UnsubscribeAllRuns(owner)
		Noir.Msg("Unsubscribed from ", Color(0, 150, 0), tostring(n), Color(255, 255, 255), " run channel(s).\n")
	elseif Environment.UnsubscribeRun(id, owner) then
		Noir.Msg("Unsubscribed from run channel ", Color(0, 120, 205), id, Color(255, 255, 255), ".\n")
	else
		Noir.Msg("No such run channel: ", Color(150, 0, 0), tostring(id), Color(255, 255, 255), "\n")
	end
end, function(cmd, argStr)
	-- The label/target after the id are display only; the handler reads args[1].
	local partial = string.Trim(argStr or ""):lower()
	local out = {}
	if partial == "" or string.find("all", partial, 1, true) then out[#out + 1] = cmd .. " all" end
	for _, run in ipairs(Environment.GetRunChannels()) do
		if partial == "" or string.find(run.id:lower(), partial, 1, true) then
			out[#out + 1] = Format("%s %s  (%s -> %s)", cmd, run.id, run.label or "?", runTargetName(run.target))
		end
	end

	return out
end, "Unsubscribe from a run's script-output channel (channelId or 'all')")
