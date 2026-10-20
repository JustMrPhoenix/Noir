local LuaDev = Noir.LuaDev or {}
Noir.LuaDev = LuaDev

-- luadev fallback: used when a Noir client is on a server that runs luadev but not
-- Noir. Calls luadev's own client API rather than reimplementing its wire protocol,
-- so compression, framing and server-side auth are its problem.
--
-- luadev has no return channel at all -- no output, no return values -- so a run is
-- answered with a single synthetic reply, otherwise the editor/REPL would hang waiting
-- for replies that never arrive.

LuaDev.Tag = "luadev1"

-- Needs both halves: the server registered luadev's net string (calling luadev.Run*
-- without it errors inside net.Start) and this client has the library loaded.
function LuaDev.IsAvailable()
	return CLIENT
		and util.NetworkStringToID(LuaDev.Tag) ~= 0
		and istable(luadev)
		and isfunction(luadev.RunOnServer)
end

-- Who the synthetic reply is attributed to -- it's delivered locally, so without this
-- the console would prefix a server run with CLIENT. "clients" has no single origin.
local function senderFor(target)
	if isentity(target) and IsValid(target) and target:IsPlayer() then return target end
	if target == "clients" then return LocalPlayer() end
	return Entity(0) -- "server" and "shared"
end

-- The two halves of a "run" answer have different shapes (Format.FormatMessage): a
-- failure's payload is the error string, a success's is the list of return values. So
-- the note rides as a single-value list, preformatted so it isn't re-quoted as a Lua
-- string literal.
local function synthReply(channelId, target, done, note)
	local opts = done and {preformatted = true} or {}
	local body = Noir.Format.FormatMessage("run", {done, done and {note} or note}, opts)
	Noir.Network.DispatchChannel(channelId, senderFor(target), "run", {string = body})
end

-- Signature mirrors Noir.SendCode so the fallback branch there is a drop-in.
-- `identifier` is passed as luadev's `who`, which the target compiles the chunk under
-- (the luadev server wraps it further, so the remote names it `Nick<mytab.lua>`).
function LuaDev.SendCode(code, target, identifier, channelId, opts)
	channelId = channelId or Noir.Network.OpenChannel("runCode", target)
	local ch = Noir.Network.EnsureRecord(channelId, {
		type = "runCode",
		target = target,
		opener = LocalPlayer(),
	})

	-- Same friendly channel label a native run gets (noir_unsubscribe listing).
	ch.label = identifier

	-- SWEP/SENT parity: luadev auto-registers from extra.swep / extra.sent.
	local extra
	if istable(opts) and opts.entType and opts.entClass then
		if opts.entType == "SWEP" then
			extra = {swep = opts.entClass}
		elseif opts.entType == "SENT" then
			extra = {sent = opts.entClass}
		end
	end

	local ok, err
	if target == "server" then
		ok, err = luadev.RunOnServer(code, identifier, extra)
	elseif target == "clients" then
		ok, err = luadev.RunOnClients(code, identifier, extra)
	elseif target == "shared" then
		ok, err = luadev.RunOnShared(code, identifier, extra)
	elseif isentity(target) and IsValid(target) and target:IsPlayer() then
		ok, err = luadev.RunOnClient(code, target, identifier, extra)
	else
		ok, err = nil, "unsupported luadev target: " .. tostring(target)
	end

	-- luadev returns true, or (nil, err) -- e.g. code too big for its net cap.
	if ok == nil then
		Noir.Error("luadev fallback failed: ", tostring(err), "\n")
		synthReply(channelId, target, false, "-- luadev fallback failed: " .. tostring(err))
		return channelId
	end

	synthReply(channelId, target, true, Format(
		"-- sent as %q via luadev fallback; this server has no Noir, so run output and return values are not sent back",
		identifier))
	return channelId
end
