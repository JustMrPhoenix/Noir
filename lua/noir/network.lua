local Network = Noir.Network or {}
Noir.Network = Network
local tag = "noir_networking"
local UIntSize = 3
-- Under GMod's ~65533 net-message cap with headroom for the metadata that travels
-- alongside a chunk, so a single-chunk payload plus metadata fits in one message --
-- which is what the "quick" frame relies on.
local MAX_CHUNK_SIZE = 61440
-- Idle seconds before the reaper drops an in-flight reassembly/routing entry. Parts
-- are staggered 0.2s apart, so only an abandoned transfer ever reaches this.
local TRANSFER_TTL = 30
Network.Tag = tag
Network.UIntSize = UIntSize
-- net.Receivers has only 2048 slots, so everything rides one string and a UInt(3)
-- sub-type selects quick (0) / chunked header (1) / chunked part (2) / close (3).
if SERVER then util.AddNetworkString(tag) end

-- Channels are the only networking abstraction: a long-lived, server-mediated,
-- bidirectional session. The chunked transfer machinery below is a private transport
-- for channel frames -- there is no public "transfer" concept.
--
--   Channels[id]  = persistent session {id,type,opener,target,handlers,onClose,nextSeq}
--   Assembly[key] = ephemeral reassembly of a chunked message, freed on completion
--   Routing[key]  = ephemeral server-side relay routing for an in-flight message
--   ChannelHandlers[type] = {open=fn, close=fn, oneshot=bool}
Network.Channels = Network.Channels or {}
Network.Assembly = Network.Assembly or {}
Network.Routing = Network.Routing or {}
Network.ChannelHandlers = Network.ChannelHandlers or {}

----------------------------------------------------------------------
-- helpers
----------------------------------------------------------------------
-- An endpoint is "self", "server", "clients", "shared" or a Player. The server is
-- Entity(0) as an entity but "server" as a destination string; make the two compare
-- equal.
local function normDest(x)
	if x == Entity(0) then return "server" end
	return x
end

local function sameEndpoint(a, b)
	return normDest(a) == normDest(b)
end

-- Players a destination expands to for net.Send (nil = server-local only).
local function resolveRemote(dst)
	dst = normDest(dst)
	if dst == "server" then return nil end
	if dst == "shared" or dst == "clients" then return player.GetHumans() end
	if isentity(dst) and IsValid(dst) and dst:IsPlayer() then return {dst} end
	return nil
end

-- Does this destination include the local machine (server) as a recipient?
local function isLocalDest(dst)
	dst = normDest(dst)
	return dst == "server" or dst == "shared"
end

-- Would a frame to `dst` have to leave this machine?
local function isRemoteDest(dst)
	if dst == "self" then return false end
	if CLIENT and dst == LocalPlayer() then return false end
	if SERVER and normDest(dst) == "server" then return false end
	return true
end

-- Shared wording so the reason reads the same in the console, a status label and a
-- synthesised error result.
Network.NoRemoteError = "this server does not run Noir"

-- The net string is registered server-side, so a client only has it on a server that
-- runs Noir; without it net.Start raises "Tried to start an unregistered net message".
function Network.IsAvailable()
	return util.NetworkStringToID(tag) ~= 0
end

-- Anything that would open a channel to a server which may not run Noir calls this
-- first, so the feature can report itself unavailable instead of erroring in net.Start.
function Network.CanReach(dst, what)
	if not isRemoteDest(dst) then return true end
	if Network.IsAvailable() then return true end
	Noir.Error(what and (what .. ": ") or "", Network.NoRemoteError, "\n")
	return false
end

local function senderKey(sender)
	return sender ~= Entity(0) and sender:SteamID() or "SERVER"
end

-- Tolerates an already-disconnected sender, since it's mostly used from the reaper.
local function senderName(sender)
	if not sender or sender == Entity(0) then return "SERVER" end
	if not IsValid(sender) then return "disconnected player" end
	return Format("%s (%s)", sender:Nick(), sender:SteamID())
end

-- Assembly and Routing entries are normally freed on completion, channel close or
-- PlayerDisconnected; this is the backstop for an interrupted chunked transfer on a
-- long-lived channel, which would otherwise hold its partial buffer forever.
timer.Create("Noir.Network.Reap", 10, 0, function()
	local now = CurTime()
	for key, asm in pairs(Network.Assembly) do
		if now - (asm.lastActivity or now) > TRANSFER_TTL then
			Network.Assembly[key] = nil
			Noir.Debug("Reaped stuck reassembly ", key, " from ", senderName(asm.sender),
				" (", asm.got, "/", asm.parts, " parts)")
		end
	end

	for key, r in pairs(Network.Routing) do
		if now - (r.lastActivity or now) > TRANSFER_TTL then
			Network.Routing[key] = nil
			-- A rejected entry that then stalled means a client sent a header it wasn't
			-- allowed to and abandoned the parts -- worth surfacing.
			Noir.Debug("Reaped stuck routing ", key, " from ", senderName(r.sender),
				r.drop and " [rejected]" or "", " (", r.got, "/", r.parts, " parts)")
		end
	end
end)

local function assemblyKey(sender, channelId, seq)
	return senderKey(sender) .. "/" .. channelId .. "/" .. seq
end

local function chunkString(s)
	if #s <= MAX_CHUNK_SIZE then return {s} end
	local parts, left = {}, s
	while #left > MAX_CHUNK_SIZE do
		table.insert(parts, string.sub(left, 1, MAX_CHUNK_SIZE))
		left = string.sub(left, MAX_CHUNK_SIZE + 1)
	end

	table.insert(parts, left)
	return parts
end

----------------------------------------------------------------------
-- auth
----------------------------------------------------------------------
-- Gate for OPENING a channel, and thus for running code. Server-only: clients trust
-- relayed frames, and local "self" runs never touch the network.
function Network.CheckAccess(sender, target, data)
	local allowed = hook.Run("NoirSendCode", sender, target, data)
	if allowed ~= nil then return allowed == true end
	return sender:IsSuperAdmin()
end

-- Messages on an EXISTING channel are authorized by membership rather than superadmin,
-- so that the opener's follow-ups and a target's replies both get through.
function Network.IsChannelAllowed(sender, channelId)
	local ch = Network.Channels[channelId]
	if not ch then return false end
	if sameEndpoint(sender, ch.opener) then return true end
	local t = ch.target
	if t == "server" or t == "clients" or t == "shared" then return true end
	return isentity(t) and IsValid(t) and t:IsPlayer() and t == sender
end

-- The opener may only address its target(s) and a target may only address the opener,
-- so a client can't redirect traffic to an arbitrary player.
local function validDest(ch, sender, dst)
	if sameEndpoint(sender, ch.opener) then return sameEndpoint(dst, ch.target) end
	return sameEndpoint(dst, ch.opener)
end

----------------------------------------------------------------------
-- channel records & dispatch
----------------------------------------------------------------------
function Network.GenerateChannelId()
	local id = Format("%x", math.random(0x1000000000000, 0xfffffffffffff))
	while Network.Channels[id] do
		id = Format("%x", math.random(0x1000000000000, 0xfffffffffffff))
	end

	return id
end

-- Merges fields rather than overwriting, so an early OnChannel and a later
-- OpenChannel share one record.
function Network.EnsureRecord(channelId, fields)
	local ch = Network.Channels[channelId]
	if not ch then
		ch = {id = channelId, handlers = {list = {}, byMsg = {}}, onClose = {}, nextSeq = 0}
		Network.Channels[channelId] = ch
	end

	ch.type = ch.type or fields.type
	if ch.target == nil then ch.target = fields.target end
	if ch.opener == nil then ch.opener = fields.opener end
	return ch
end

-- Creates the local opener record only; register handlers with OnChannel, then
-- OpenSend to actually send.
function Network.OpenChannel(chType, target)
	local id = Network.GenerateChannelId()
	Network.EnsureRecord(id, {
		type = chType,
		target = target,
		opener = SERVER and Entity(0) or LocalPlayer(),
	})

	return id
end

-- Register an instance handler. Omit `message` for "any message on this channel".
function Network.OnChannel(channelId, message, callback)
	if callback == nil then
		callback = message
		message = nil
	end

	local ch = Network.Channels[channelId] or Network.EnsureRecord(channelId, {})
	if message then
		ch.handlers.byMsg[message] = ch.handlers.byMsg[message] or {}
		table.insert(ch.handlers.byMsg[message], callback)
	else
		table.insert(ch.handlers.list, callback)
	end
end

function Network.OnChannelClose(channelId, callback)
	local ch = Network.Channels[channelId] or Network.EnsureRecord(channelId, {})
	table.insert(ch.onClose, callback)
end

function Network.DispatchChannel(channelId, sender, message, data)
	local ch = Network.Channels[channelId]
	if not ch then return end
	for _, cb in ipairs(ch.handlers.list) do cb(sender, channelId, message, data) end
	local byName = ch.handlers.byMsg[message]
	if byName then
		for _, cb in ipairs(byName) do cb(sender, channelId, message, data) end
	end
end

-- Drops buffers for messages that were half-received when the channel closed.
local function purgeChannelBuffers(channelId)
	local needle = "/" .. channelId .. "/"
	for key in pairs(Network.Assembly) do
		if string.find(key, needle, 1, true) then Network.Assembly[key] = nil end
	end

	for key in pairs(Network.Routing) do
		if string.find(key, needle, 1, true) then Network.Routing[key] = nil end
	end
end

local function dropChannel(channelId)
	local ch = Network.Channels[channelId]
	if not ch then return end
	Network.Channels[channelId] = nil
	purgeChannelBuffers(channelId)
	local h = ch.type and Network.ChannelHandlers[ch.type]
	if h and h.close then h.close(channelId, ch) end
	for _, cb in ipairs(ch.onClose or {}) do cb(channelId, ch) end
end

-- Deliver a fully-reassembled message to the local endpoint.
local function endpointDeliver(sender, channelId, op, message, data)
	if op == "open" then
		Network.EnsureRecord(channelId, {type = data.type, target = data.target, opener = sender})
		local h = Network.ChannelHandlers[data.type]
		if h and h.open then h.open(sender, channelId, data) end
		if h and h.oneshot then dropChannel(channelId) end
	else
		Network.DispatchChannel(channelId, sender, message, data)
	end
end

----------------------------------------------------------------------
-- reassembly (endpoint side: clients always, server when it's a recipient)
----------------------------------------------------------------------
local function startAssembly(sender, channelId, op, message, seq, parts, crc, len, extra)
	Network.Assembly[assemblyKey(sender, channelId, seq)] = {
		sender = sender,
		channelId = channelId,
		op = op,
		message = message,
		parts = parts,
		crc = crc,
		len = len,
		extra = extra,
		buf = "",
		got = 0,
		lastActivity = CurTime(),
	}
end

local function assemblyPart(sender, channelId, seq, chunk)
	local key = assemblyKey(sender, channelId, seq)
	local asm = Network.Assembly[key]
	if not asm then return end
	asm.buf = asm.buf .. chunk
	asm.got = asm.got + 1
	asm.lastActivity = CurTime()
	if asm.got < asm.parts then return end
	Network.Assembly[key] = nil
	if util.CRC(asm.buf) ~= asm.crc then
		Noir.ErrorT("Channel CRC mismatch! ", channelId)
	end

	if #asm.buf ~= asm.len then
		Noir.ErrorT("Channel length mismatch! ", channelId)
	end

	local data = asm.extra or {}
	data.string = asm.buf
	endpointDeliver(sender, channelId, asm.op, asm.message, data)
end

----------------------------------------------------------------------
-- sending
----------------------------------------------------------------------
-- Sub-type 0: a whole single-chunk message in one net message, no seq/parts/crc/len
-- and no reassembly. The common case.
local function emitQuick(fromEnt, dest, channelId, op, message, extra, payload)
	if SERVER and (not dest or #dest == 0) then return end
	net.Start(tag)
	if SERVER then net.WriteEntity(fromEnt or Entity(0)) end
	net.WriteUInt(0, UIntSize)
	net.WriteString(channelId)
	net.WriteString(op or "msg")
	net.WriteString(message or "")
	net.WriteTable(extra or {})
	net.WriteUInt(#payload, 17)
	net.WriteData(payload, #payload)
	if SERVER then net.Send(dest) else net.SendToServer() end
end

local function emitHeader(fromEnt, dest, channelId, op, message, seq, parts, crc, len, extra)
	if SERVER and (not dest or #dest == 0) then return end
	net.Start(tag)
	if SERVER then net.WriteEntity(fromEnt or Entity(0)) end
	net.WriteUInt(1, UIntSize)
	net.WriteString(channelId)
	net.WriteString(op or "msg")
	net.WriteString(message or "")
	net.WriteUInt(seq, 32)
	net.WriteUInt(parts, 32)
	net.WriteString(crc or "")
	net.WriteUInt(len or 0, 32)
	net.WriteTable(extra or {})
	if SERVER then net.Send(dest) else net.SendToServer() end
end

local function emitPart(fromEnt, dest, channelId, seq, chunk)
	if SERVER and (not dest or #dest == 0) then return end
	net.Start(tag)
	if SERVER then net.WriteEntity(fromEnt or Entity(0)) end
	net.WriteUInt(2, UIntSize)
	net.WriteString(channelId)
	net.WriteUInt(seq, 32)
	net.WriteUInt(#chunk, 17)
	net.WriteData(chunk, #chunk)
	if SERVER then net.Send(dest) else net.SendToServer() end
end

-- Originate a message on a channel from this node. `dst` is the final destination,
-- carried in extra.dst so the server can route it.
local function originate(ch, op, message, payload, extra, dst)
	payload = payload or ""
	extra = extra or {}
	extra.dst = dst
	if (CLIENT and dst == LocalPlayer()) or (SERVER and normDest(dst) == "server") then
		extra.string = payload
		endpointDeliver(SERVER and Entity(0) or LocalPlayer(), ch.id, op, message, extra)
		return true
	end

	-- Backstop for callers that skipped Network.CanReach -- refusing here beats
	-- erroring inside net.Start in the middle of unrelated code.
	if not Network.IsAvailable() then
		Noir.Error("Cannot send on the ", tostring(ch.type or "?"), " channel: ", Network.NoRemoteError, "\n")
		return false
	end

	local cid = ch.id
	local fromEnt = SERVER and Entity(0) or nil
	local dest = SERVER and resolveRemote(dst) or nil
	if #payload <= MAX_CHUNK_SIZE then
		emitQuick(fromEnt, dest, cid, op, message, extra, payload)
		return true
	end

	local seq = ch.nextSeq or 0
	ch.nextSeq = seq + 1
	local parts = chunkString(payload)
	local crc = util.CRC(payload)
	local len = #payload
	emitHeader(fromEnt, dest, cid, op, message, seq, #parts, crc, len, extra)
	for i, chunk in ipairs(parts) do
		local idx = i
		timer.Simple((idx - 1) * 0.2, function()
			emitPart(fromEnt, dest, cid, seq, chunk)
		end)
	end

	return true
end

-- Send the opening message of a channel. Returns false when it couldn't leave this
-- machine, which callers use to report the feature unavailable instead of waiting.
function Network.OpenSend(channelId, payload, data)
	local ch = Network.Channels[channelId]
	if not ch then
		Noir.ErrorT("OpenSend: unknown channel ", channelId)
	end

	data = data or {}
	data.type = ch.type
	data.target = ch.target
	return originate(ch, "open", "", payload, data, ch.target)
end

-- Send a message on an open channel. Either side, any number of times, no timeout.
-- `target` overrides the destination; by default the opener addresses its target(s)
-- and a responder addresses the opener.
function Network.SendOnChannel(channelId, message, payload, target)
	local ch = Network.Channels[channelId]
	if not ch then
		Noir.ErrorT("SendOnChannel: unknown channel ", channelId)
	end

	local dst = target
	if dst == nil then
		if sameEndpoint(SERVER and Entity(0) or LocalPlayer(), ch.opener) then
			dst = ch.target
		else
			dst = ch.opener
		end
	end

	return originate(ch, "msg", message, payload, nil, dst)
end

-- Fire-and-forget. The responder drops its record right after its open handler.
function Network.Fire(chType, payload, target)
	if not Network.CanReach(target, chType) then return end
	local id = Network.OpenChannel(chType, target)
	Network.OpenSend(id, payload)
	Network.Channels[id] = nil
	return id
end

-- Drops our record (firing onClose) and tells the other end to drop theirs.
function Network.CloseChannel(channelId, target)
	local ch = Network.Channels[channelId]
	target = target or (ch and ch.target)
	-- Only network the close if the channel was networked in the first place; either
	-- way the local record goes, so unsubscribing still works.
	if target ~= "self" and Network.IsAvailable() then
		if CLIENT then
			net.Start(tag)
			net.WriteUInt(3, UIntSize)
			net.WriteString(channelId)
			net.SendToServer()
		else
			local remote = resolveRemote(target)
			if remote and #remote > 0 then
				net.Start(tag)
				net.WriteEntity(Entity(0))
				net.WriteUInt(3, UIntSize)
				net.WriteString(channelId)
				net.Send(remote)
			end
		end
	end

	dropChannel(channelId)
end

----------------------------------------------------------------------
-- request / reply
----------------------------------------------------------------------
-- A bounded one-shot over a fresh channel: send `payload` as the opening message, wait
-- for a single reply on `message` (default "result"), then close. The responder side is
-- an ordinary ChannelHandlers[type].open that replies via SendOnChannel. Use this
-- instead of hand-rolling OpenChannel + OnChannel + a per-module pending map.
Network.PendingRequests = Network.PendingRequests or {}

function Network.Request(chType, target, payload, onReply, message)
	message = message or "result"
	-- Bail before registering a reply handler that could never fire.
	if not Network.CanReach(target, chType) then return end
	local id = Network.OpenChannel(chType, target)
	if not id then return end
	Network.PendingRequests[id] = true
	Network.OnChannel(id, message, function(sender, channelId, _, data)
		if not Network.PendingRequests[channelId] then return end
		Network.PendingRequests[channelId] = nil
		if onReply then onReply(data.string, data, sender) end
		Network.CloseChannel(channelId)
	end)

	Network.OpenSend(id, payload or "")
	return id
end

function Network.IsRequestPending(id)
	return id ~= nil and Network.PendingRequests[id] == true
end

-- The close relays to the responder, so a running server-side job aborts too.
function Network.CancelRequest(id)
	if not id then return end
	Network.PendingRequests[id] = nil
	Network.CloseChannel(id)
end

----------------------------------------------------------------------
-- server routing (relay + local delivery)
----------------------------------------------------------------------
-- Same auth/relay/local logic as serverHandleHeader, minus the Routing/Assembly
-- bookkeeping a multi-part message needs.
local function serverHandleQuick(sender, channelId, op, message, extra, payload)
	local dst = extra.dst
	local ch = Network.Channels[channelId]
	if op == "open" then
		if not Network.CheckAccess(sender, extra.target, {channelOp = "open"}) then return end
		ch = Network.EnsureRecord(channelId, {type = extra.type, target = extra.target, opener = sender})
		local h = Network.ChannelHandlers[extra.type]
		if h and h.serverOpen then h.serverOpen(sender, channelId, extra) end
	elseif not ch or not Network.IsChannelAllowed(sender, channelId) then
		return
	end

	if not validDest(ch, sender, dst) then return end
	local remote = resolveRemote(dst)
	if remote then emitQuick(sender, remote, channelId, op, message, extra, payload) end
	if isLocalDest(dst) then
		extra.string = payload
		endpointDeliver(sender, channelId, op, message, extra)
	end

	-- A relayed one-shot open needs no persistent record -- no follow-up frames.
	if op == "open" and not isLocalDest(dst) then
		local h = Network.ChannelHandlers[extra.type]
		if h and h.oneshot then Network.Channels[channelId] = nil end
	end
end

local function serverHandleHeader(sender, channelId, op, message, seq, parts, crc, len, extra)
	local key = assemblyKey(sender, channelId, seq)
	local dst = extra.dst
	local ch = Network.Channels[channelId]
	if op == "open" then
		if not Network.CheckAccess(sender, extra.target, {channelOp = "open"}) then
			Network.Routing[key] = {drop = true, parts = parts, got = 0, lastActivity = CurTime(), sender = sender}
			return
		end

		ch = Network.EnsureRecord(channelId, {type = extra.type, target = extra.target, opener = sender})
		-- Lets a channel type augment `extra` before it's forwarded (e.g. runCode
		-- injects server-only vars). Must run before emitHeader so the relayed copy
		-- and the server's own endpoint copy both see the mutation.
		local h = Network.ChannelHandlers[extra.type]
		if h and h.serverOpen then h.serverOpen(sender, channelId, extra) end
	elseif not ch or not Network.IsChannelAllowed(sender, channelId) then
		Network.Routing[key] = {drop = true, parts = parts, got = 0}
		return
	end

	if not validDest(ch, sender, dst) then
		Network.Routing[key] = {drop = true, parts = parts, got = 0}
		return
	end

	local remote = resolveRemote(dst)
	local toLocal = isLocalDest(dst)
	Network.Routing[key] = {remote = remote, isLocal = toLocal, parts = parts, got = 0, lastActivity = CurTime(), sender = sender}
	if remote then emitHeader(sender, remote, channelId, op, message, seq, parts, crc, len, extra) end
	if toLocal then startAssembly(sender, channelId, op, message, seq, parts, crc, len, extra) end
	-- Nothing to authorize on a one-shot we only relay; its parts still find their
	-- way via Routing.
	if op == "open" and not toLocal then
		local h = Network.ChannelHandlers[extra.type]
		if h and h.oneshot then Network.Channels[channelId] = nil end
	end
end

local function serverHandlePart(sender, channelId, seq, chunk)
	local key = assemblyKey(sender, channelId, seq)
	local r = Network.Routing[key]
	if not r then return end
	r.got = r.got + 1
	r.lastActivity = CurTime()
	if not r.drop then
		if r.remote then emitPart(sender, r.remote, channelId, seq, chunk) end
		if r.isLocal then assemblyPart(sender, channelId, seq, chunk) end
	end

	if r.got >= r.parts then Network.Routing[key] = nil end
end

----------------------------------------------------------------------
-- receive dispatch
----------------------------------------------------------------------
Network.Receivers = {
	[0] = function(sender)
		local channelId = net.ReadString()
		local op = net.ReadString()
		local message = net.ReadString()
		local extra = net.ReadTable()
		local payload = net.ReadData(net.ReadUInt(17))
		if SERVER then
			serverHandleQuick(sender, channelId, op, message, extra, payload)
		else
			extra.string = payload
			endpointDeliver(sender, channelId, op, message, extra)
		end
	end,
	[1] = function(sender)
		local channelId = net.ReadString()
		local op = net.ReadString()
		local message = net.ReadString()
		local seq = net.ReadUInt(32)
		local parts = net.ReadUInt(32)
		local crc = net.ReadString()
		local len = net.ReadUInt(32)
		local extra = net.ReadTable()
		if SERVER then
			serverHandleHeader(sender, channelId, op, message, seq, parts, crc, len, extra)
		else
			startAssembly(sender, channelId, op, message, seq, parts, crc, len, extra)
		end
	end,
	[2] = function(sender)
		local channelId = net.ReadString()
		local seq = net.ReadUInt(32)
		-- Length-prefixed so chunks containing \x00 survive.
		local chunk = net.ReadData(net.ReadUInt(17))
		if SERVER then
			serverHandlePart(sender, channelId, seq, chunk)
		else
			assemblyPart(sender, channelId, seq, chunk)
		end
	end,
	[3] = function(sender)
		local channelId = net.ReadString()
		local ch = Network.Channels[channelId]
		if SERVER and ch then
			local dst = sameEndpoint(sender, ch.opener) and ch.target or ch.opener
			local remote = resolveRemote(dst)
			if remote and #remote > 0 then
				net.Start(tag)
				net.WriteEntity(sender)
				net.WriteUInt(3, UIntSize)
				net.WriteString(channelId)
				net.Send(remote)
			end
		end

		dropChannel(channelId)
	end,
}

net.Receive(tag, function(len, ply)
	local sender = SERVER and ply or net.ReadEntity()
	-- 3 untrusted bits, but only 0-3 are defined; drop anything else rather than
	-- indexing nil and erroring here.
	local receiver = Network.Receivers[net.ReadUInt(UIntSize)]
	if receiver then receiver(sender) end
end)

if SERVER then
	-- Channels otherwise live until explicitly torn down, so a leaver's channels and
	-- their run contexts (freed via onClose) would linger.
	hook.Add("PlayerDisconnected", "Noir.Network.Cleanup", function(ply)
		if not IsValid(ply) then return end
		for id, ch in pairs(Network.Channels) do
			if sameEndpoint(ch.opener, ply) or ch.target == ply then dropChannel(id) end
		end

		local sid = ply:SteamID()
		for key in pairs(Network.Assembly) do
			if string.sub(key, 1, #sid) == sid then Network.Assembly[key] = nil end
		end

		for key in pairs(Network.Routing) do
			if string.sub(key, 1, #sid) == sid then Network.Routing[key] = nil end
		end
	end)
end
