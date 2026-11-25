local EntitySearch = Noir.EntitySearch or {}
Noir.EntitySearch = EntitySearch

-- Entity search backend, shared so the Entity Selector can query both the local
-- entity list and the authoritative server one. A remote search is a bounded one-shot
-- "entitySearch" channel request, with the superadmin check coming free from the open.

EntitySearch.DEFAULTS = {
	maxResults = 4000 -- cap so a busy server can't flood a reply
}

-- Glob-ish: `*` is a wildcard, matched case-insensitively as a substring. An empty
-- pattern matches everything.
local function matchesPattern(text, pattern)
	if not pattern or pattern == "" then return true end
	local luaPattern = string.gsub(pattern, "%*", ".*")
	return string.match(string.lower(text or ""), string.lower(luaPattern)) ~= nil
end

-- Positions ride along as plain numbers, since util.TableToJSON can't serialise a
-- Vector, so the client computes distances relative to its own player and the two
-- realms' distance columns stay consistent.
-- `keepHandle` attaches the live entity, which only a same-realm caller may ask for --
-- a descriptor that is about to be networked has to stay JSON-serialisable. It is what
-- makes a clientside-only entity (EntIndex -1, so Entity(index) can't find it again)
-- usable to the UI.
function EntitySearch.Describe(ent, keepHandle)
	local pos = ent:GetPos()
	return {
		index = ent:EntIndex(),
		class = ent:GetClass(),
		model = ent:GetModel() or "",
		x = pos.x,
		y = pos.y,
		z = pos.z,
		entity = keepHandle and ent or nil
	}
end

-- Runs `code` in this realm with a full Noir run environment and expects it to
-- evaluate to an entity or a collection of them. Returns (descriptors, nil) or
-- (nil, errorMessage). Same trust level as the REPL; the remote path is superadmin-
-- gated by the channel open.
function EntitySearch.RunSnippet(code, maxResults, runner, keepHandles)
	if not code or string.Trim(code) == "" then return nil, "empty Lua snippet" end
	maxResults = maxResults or EntitySearch.DEFAULTS.maxResults

	local ok, returns = Noir.EvalCode(code, "NoirEntitySearch", runner)
	if not ok then return nil, tostring(returns) end

	-- Each return value may be an entity or a collection like props() holding them.
	local descriptors = {}
	for _, value in ipairs(returns) do
		if isentity(value) and IsValid(value) then
			descriptors[#descriptors + 1] = EntitySearch.Describe(value, keepHandles)
		elseif istable(value) then
			for _, ent in pairs(value) do
				if isentity(ent) and IsValid(ent) then descriptors[#descriptors + 1] = EntitySearch.Describe(ent, keepHandles) end
				if #descriptors >= maxResults then break end
			end
		end

		if #descriptors >= maxResults then break end
	end

	if #descriptors == 0 then
		local first = returns[1]
		if isentity(first) then return nil, "snippet returned a NULL entity" end
		return nil, "snippet did not evaluate to an entity (got " .. type(first) .. ")"
	end

	return descriptors
end

-- Gather entities in this realm matching `opts`, skipping `ignore` and the world:
--   mode = "filter"  classFilter / modelFilter glob patterns
--   mode = "nearby"  radius / origin sphere query
--   mode = "lua"     code / runner snippet, the only mode that can set `err`
-- `opts.handles` keeps the live entity on each descriptor; only a caller that consumes
-- the result in this realm may set it (see Describe).
function EntitySearch.Gather(opts, ignore)
	opts = opts or {}
	if opts.mode == "lua" then
		return EntitySearch.RunSnippet(opts.code, opts.maxResults, opts.runner, opts.handles)
	end

	local maxResults = opts.maxResults or EntitySearch.DEFAULTS.maxResults
	local nearby = opts.mode == "nearby"
	local list = nearby and ents.FindInSphere(opts.origin or vector_origin, opts.radius or 1000) or ents.GetAll()
	local results = {}
	for _, ent in ipairs(list) do
		if not IsValid(ent) then continue end
		if ent == ignore or ent:IsWorld() then continue end
		if not nearby then
			if not matchesPattern(ent:GetClass(), opts.classFilter) then continue end
			if not matchesPattern(ent:GetModel() or "", opts.modelFilter) then continue end
		end

		results[#results + 1] = EntitySearch.Describe(ent, opts.handles)
		if #results >= maxResults then break end
	end

	return results
end

-- For "nearby" the origin is the requesting player's server-side position, and the
-- sender is skipped so players don't see themselves.
Noir.Network.ChannelHandlers["entitySearch"] = {
	open = function(sender, channelId, data)
		if not SERVER then return end
		local req = util.JSONToTable(data.string) or {}
		local ply = IsValid(sender) and sender or nil
		local origin = req.mode == "nearby" and ply and ply:GetPos() or nil
		local results, err = EntitySearch.Gather({
			mode = req.mode,
			classFilter = req.classFilter,
			modelFilter = req.modelFilter,
			radius = req.radius,
			code = req.code,
			maxResults = req.maxResults,
			origin = origin,
			runner = ply
		}, ply)

		Noir.Network.SendOnChannel(channelId, "result", util.TableToJSON({
			results = results or {},
			error = err,
			realm = "server"
		}))
	end
}

-- Calls ctx.OnRemoteResults{results, error, realm} when the server replies. Returns
-- the request id, for EntitySearch.SendCancel / Network.IsRequestPending.
function EntitySearch.SendRemote(opts, ctx)
	-- No fallback runtime for a server-side entity search, so report and bail rather
	-- than open a channel that can't be sent.
	if not Noir.Network.CanReach("server", "Entity Search (server)") then return end
	local payload = util.TableToJSON({
		mode = opts.mode,
		classFilter = opts.classFilter,
		modelFilter = opts.modelFilter,
		radius = opts.radius,
		code = opts.code,
		maxResults = opts.maxResults
	})

	return Noir.Network.Request("entitySearch", "server", payload, function(reply)
		if ctx.OnRemoteResults then ctx.OnRemoteResults(util.JSONToTable(reply) or {}) end
	end, {onFail = function(reason)
		if ctx.OnRemoteResults then ctx.OnRemoteResults({results = {}, error = reason, realm = "server"}) end
	end})
end

-- The close relays to the server, so its gather stops too.
function EntitySearch.SendCancel(requestId)
	Noir.Network.CancelRequest(requestId)
end
