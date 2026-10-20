local GCompute_ = Noir.GCompute or {}
Noir.GCompute = GCompute_

-- GCompute fallback: used when a Noir client is on a server that runs GCompute but
-- not Noir (preferred over luadev_compat -- see Noir.RemoteFallback in execution.lua).
-- Drives GCompute.Execution.ExecutionService, which does framing and auth itself.
--
-- Non-obvious behaviours this has to work around:
--  * GCompute never delivers a Terminated StateChanged to the initiating client for
--    an immediate remote run, so completion is inferred from a quiet period after the
--    last write, with a bounded fallback for runs that write nothing at all.
--  * It only detours print/Msg while the top-level chunk runs, so output from timers
--    and hooks never comes back -- nothing to keep the channel open for afterwards.
--  * Output is synthesised locally, so it's dispatched with a sender derived from the
--    target (senderFor), otherwise the console would label a server run as CLIENT.
--  * SWEP/SENT auto-mode (opts.entType) isn't wrapped -- Noir's StartWeapon/StartEntity
--    run target-side and don't exist on a non-Noir server, so the raw body just runs.

-- Strictly real GCompute: it bridges internally to luadev, but luadev_compat owns that
-- step. IsAvailable also means the server answered the remote-service handshake.
function GCompute_.IsAvailable()
	return CLIENT
		and istable(GCompute)
		and istable(GCompute.Execution)
		and GCompute.Execution.GComputeRemoteExecutionService
		and GCompute.Execution.GComputeRemoteExecutionService:IsAvailable()
end

local function hostIdFor(target)
	if target == "server" then return "Server" end
	if target == "clients" then return "Clients" end
	if target == "shared" then return "Shared" end
	if isentity(target) and IsValid(target) and target:IsPlayer() then
		return GLib.GetPlayerId(target)
	end
	return nil
end

-- Who the run's synthesised output is attributed to. Aggregate targets have no single
-- origin, so "clients" is tagged CLIENT and "shared" SERVER; GCompute injects its own
-- per-host headers into the stream, which disambiguates within the block.
local function senderFor(target)
	if isentity(target) and IsValid(target) and target:IsPlayer() then return target end
	if target == "clients" then return LocalPlayer() end
	return Entity(0) -- "server" and "shared"
end

-- GCompute prefixes the target realm's errors with the chunk's sourceId, which defaults
-- to "[<userid>]<nick>" -- who ran the code, but not what. Keep that attribution for
-- their console and append Noir's name for the run. The Noir name goes LAST on purpose:
-- the editor and REPL place their Monaco marker by finding "<name>:<line>:", which only
-- matches while the name is immediately followed by the line number.
local function sourceIdFor(identifier)
	local ownerId = GLib.GetLocalId()
	return "[" .. ownerId .. "]" .. GCompute.PlayerMonitor:GetUserName(ownerId) .. "/" .. identifier
end

-- An unterminated "[[" puts the console's Lua tokenizer into long-string state and
-- miscolors everything up to the next "]]" -- in practice the next command's output.
-- GLib stack traces are full of "[[C]: -1]" frames, so break the pair up.
local function splitLongBrackets(text)
	return (string.gsub(text, "%[%[", "[ ["))
end

-- Like Environment.SendMessage's local path, but lets us pick the sender and skips the
-- network. No-op if the channel is already gone.
local function deliver(channelId, sender, message, messageData)
	local body = Noir.Format.FormatMessage(message, messageData, messageData.opts)
	Noir.Network.DispatchChannel(channelId, sender, message, {string = body})
end

-- Signature mirrors Noir.SendCode so the fallback branch there is a drop-in.
function GCompute_.SendCode(code, target, identifier, channelId, opts)
	channelId = channelId or Noir.Network.OpenChannel("runCode", target)
	local ch = Noir.Network.EnsureRecord(channelId, {
		type = "runCode",
		target = target,
		opener = LocalPlayer(),
	})

	-- Same friendly channel label a native run gets (noir_unsubscribe listing).
	ch.label = identifier

	local runSender = senderFor(target)

	-- "run" is terminal -- it closes the channel in console/eval contexts, so guard
	-- against the several paths that can settle a run.
	local finished = false
	local function finish(done, payload)
		if finished then return end
		finished = true
		deliver(channelId, runSender, "run", {
			done,
			payload,
			opts = done and {preformatted = true} or {}
		})
	end

	local hostId = hostIdFor(target)
	if not hostId then
		Noir.Error("GCompute fallback: unsupported target ", tostring(target), "\n")
		finish(false, "-- GCompute fallback: unsupported target: " .. tostring(target))
		return channelId
	end

	local ES = GCompute.Execution.ExecutionService
	local ECO = GCompute.Execution.ExecutionContextOptions
	local EIO = GCompute.Execution.ExecutionInstanceOptions
	local State = GCompute.Execution.ExecutionInstanceState

	local function rcName(rc) return GCompute.ReturnCode[rc] or tostring(rc) end

	ES:CreateExecutionContext(GLib.GetLocalId(), hostId, "GLua",
		ECO.EasyContext + ECO.Repl,
		function(context, rc)
			if not context then
				finish(false, "-- GCompute context error: " .. rcName(rc))
				return
			end

			context:CreateExecutionInstance(code, sourceIdFor(identifier),
				EIO.CaptureOutput + EIO.ExecuteImmediately,
				function(instance, rc2)
					if not instance then
						finish(false, "-- GCompute instance error: " .. rcName(rc2))
						context:Dispose()
						return
					end

					local flushTimer = "NoirGComputeFlush_" .. channelId
					local waitTimer = "NoirGComputeWait_" .. channelId

					-- GCompute's Text event carries (text, color), accumulated here as an
					-- arg list alternating Color / string.
					local codeMode
					local codeSegs = {}
					local lineSegs, lineHasText = {}, false
					local errText = {}
					local complete
					local function flushLine()
						if lineHasText then
							deliver(channelId, runSender, "MsgC", {args = lineSegs, n = #lineSegs})
						end
						lineSegs, lineHasText = {}, false
					end

					local function onOutput(text, color, isErr)
						text = text or ""
						if isErr then
							-- Held back rather than streamed: the editor and REPL look for
							-- "<name>:<line>:" in the run's failure payload, not in output.
							if text ~= "" then errText[#errText + 1] = text end
							timer.Remove(waitTimer)
							timer.Create(flushTimer, 0.25, 1, complete)
							return
						end
						-- A run's shape is decided by its first chunk and never revisited. A
						-- leading "--" means GCompute is printing a Lua block (its "-- 0x..."
						-- header, a decompiled function, a table dump), so buffer the whole
						-- thing as text and drop GCompute's coloring, letting Noir's own
						-- tokenizer highlight it. Anything else is console output, streamed
						-- live because it can span several execution slices.
						if codeMode == nil then codeMode = string.sub(text, 1, 2) == "--" end
						if codeMode then
							if text ~= "" then codeSegs[#codeSegs + 1] = text end
						else
							local col = istable(color) and Color(color.r or 255, color.g or 255, color.b or 255) or nil
							local parts = string.Explode("\n", text)
							for i, part in ipairs(parts) do
								if part ~= "" then
									if col then lineSegs[#lineSegs + 1] = col end
									lineSegs[#lineSegs + 1] = part
									lineHasText = true
								end
								if i < #parts then flushLine() end
							end
						end
						-- Re-arm: the run settles a quiet period after its last write.
						timer.Remove(waitTimer)
						timer.Create(flushTimer, 0.25, 1, complete)
					end

					complete = function()
						if finished then return end
						timer.Remove(flushTimer)
						timer.Remove(waitTimer)
						if codeMode then
							if #codeSegs > 0 then
								deliver(channelId, runSender, "code", {args = codeSegs, n = #codeSegs})
							end
						else
							flushLine()
						end
						if #errText > 0 then
							finish(false, splitLongBrackets(table.concat(errText)))
						else
							finish(true, {""})
						end
						context:Dispose()
					end

					-- Attaching after ExecuteImmediately is safe: pipes buffer until the
					-- first listener attaches, then flush.
					instance:GetStdOut():AddEventListener("Text", function(_, text, color) onOutput(text, color, false) end)
					instance:GetStdErr():AddEventListener("Text", function(_, text, color) onOutput(text, color, true) end)
					instance:GetCompilerStdErr():AddEventListener("Text", function(_, text, color) onOutput(text, color, true) end)

					-- Never fires for an immediate remote run, but local hosts and immediate
					-- compile rejects do settle here instead of waiting out the timer.
					instance:AddEventListener("StateChanged", function(_, state)
						if state == State.Terminated then complete() end
					end)

					-- Backstop for a run that produces no output at all, where neither the
					-- flush timer nor StateChanged would ever fire.
					timer.Create(waitTimer, 1.5, 1, complete)
				end)
		end)

	return channelId
end
