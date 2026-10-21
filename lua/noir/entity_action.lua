local EntityAction = Noir.EntityAction or {}
Noir.EntityAction = EntityAction

-- Acting on an entity that lives on another realm, without shipping Lua text to do it.
-- An action is registered once and runs the same code wherever the entity is: the
-- client applies it to its own copy directly, and the authoritative one goes out as a
-- bounded `entityAction` request. The superadmin gate comes free with the channel open
-- (see network.lua's CheckAccess), so nothing here re-checks it.
--
-- An action def is {label, mutates, run = function(ent, params, actor) -> ok, message,
-- data}. `data` is any extra the caller wants back (JSON-serialisable -- it rides the
-- reply), and `mutates` says the entity list a caller is showing is now stale.
EntityAction.Actions = EntityAction.Actions or {}

function EntityAction.Register(id, def)
	EntityAction.Actions[id] = def
end

-- util.TableToJSON can't serialise a Vector, so one crosses the wire tagged and is
-- rebuilt target-side. Tagged rather than bare {x, y, z} so a plain three-number list
-- stays a plain three-number list.
local function encodeParams(params)
	local out = {}
	for key, value in pairs(params or {}) do
		if isvector(value) then
			out[key] = {__vector = {value.x, value.y, value.z}}
		else
			out[key] = value
		end
	end

	return out
end

local function decodeParams(params)
	local out = {}
	for key, value in pairs(params or {}) do
		if istable(value) and istable(value.__vector) then
			local v = value.__vector
			out[key] = Vector(tonumber(v[1]) or 0, tonumber(v[2]) or 0, tonumber(v[3]) or 0)
		else
			out[key] = value
		end
	end

	return out
end

-- Runs `id` against `ent` on this realm. Returns ok, message, data.
function EntityAction.Apply(id, ent, params, actor)
	local def = EntityAction.Actions[id]
	if not def then return false, Format("unknown action '%s'", tostring(id)) end
	if not IsValid(ent) then return false, "entity is gone" end
	if ent:IsWorld() then return false, "that is the world" end
	return def.run(ent, params or {}, actor)
end

-- A target that has no Noir (or that refuses the open) never answers at all, and a
-- channel request has no timeout of its own, so one lives here rather than in every
-- caller's UI.
EntityAction.Timeout = 5

-- Client -> target request. `opts`: action, index, params, target ("server" by default,
-- or a Player), onDone(result) with result {ok, message, class}. Returns the request id,
-- or nil when the target is unreachable (which CanReach has already reported).
function EntityAction.Send(opts)
	local target = opts.target or "server"
	local label = Format("Entity action (%s)", Noir.TargetLabel(target))
	if not Noir.Network.CanReach(target, label) then return end
	local payload = util.TableToJSON({
		action = opts.action,
		index = opts.index,
		params = encodeParams(opts.params)
	})

	local requestId = Noir.Network.Request("entityAction", target, payload, function(reply)
		if opts.onDone then opts.onDone(util.JSONToTable(reply) or {ok = false, message = "malformed reply"}) end
	end)

	if not requestId then return end
	timer.Simple(EntityAction.Timeout, function()
		if not Noir.Network.IsRequestPending(requestId) then return end
		Noir.Network.CancelRequest(requestId)
		if opts.onDone then
			opts.onDone({ok = false, message = "no answer (needs superadmin, or the target has no Noir)"})
		end
	end)

	return requestId
end

-- Responder. Runs on whichever realm the request was addressed to, so an action can
-- just as well be aimed at one client's copy of an entity as at the server's.
Noir.Network.ChannelHandlers["entityAction"] = {
	open = function(sender, channelId, data)
		local req = util.JSONToTable(data.string) or {}
		local ent = Entity(tonumber(req.index) or 0)
		local ok, message, extra = EntityAction.Apply(req.action, ent, decodeParams(req.params), sender)
		Noir.Network.SendOnChannel(channelId, "result", util.TableToJSON({
			ok = ok,
			message = message,
			data = extra,
			class = IsValid(ent) and ent:GetClass() or nil
		}))
	end
}

EntityAction.Register("move", {
	label = "Move",
	mutates = true,
	run = function(ent, params)
		local pos = params.pos
		if not isvector(pos) then return false, "no position given" end
		-- `pos` is a surface point and an origin usually sits in the middle of a model,
		-- so the entity's own bounds say how far to lift it to rest on that surface.
		-- (create() lifts clear and DropToFloors instead, but that is server-only and
		-- this has to work on a client copy too.)
		ent:SetPos(pos + Vector(0, 0, -ent:OBBMins().z))
		local phys = ent:GetPhysicsObject()
		if IsValid(phys) then phys:Wake() end
		return true, "moved"
	end
})

EntityAction.Register("remove", {
	label = "Remove",
	mutates = true,
	run = function(ent)
		-- A player's entity isn't the player's to delete; removing it breaks them until
		-- they respawn.
		if ent:IsPlayer() then return false, "refusing to remove a player" end
		ent:Remove()
		return true, "removed"
	end
})

-- Parks the entity in a global on whichever realm it ran, so a REPL run against that
-- realm has a name for it -- the point being a server entity you can then poke at in a
-- server run, or a clientside-only one whose EntIndex of -1 names nothing.
EntityAction.Register("saveGlobal", {
	label = "Save as global",
	run = function(ent)
		local name = Noir.Utils.SaveAsGlobal(ent, "_NOIR_ENT")
		return true, Format("saved as %s", name), {name = name}
	end
})

return EntityAction
