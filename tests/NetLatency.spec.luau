--!strict
-- tests/NetLatency.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client tick lead, input redundancy and the server jitter buffer over a 150 ms RTT, 25 ms jitter,
-- 5% loss link.

local ClientLeadClock = require("../src/shared/net/ClientLeadClock")
local FixedStep = require("../src/shared/sim/FixedStep")
local InputRedundancy = require("../src/shared/net/InputRedundancy")
local NetCodec = require("../src/shared/net/NetCodec")
local NetSim = require("./support/NetSim")
local ServerInputBuffer = require("../src/shared/net/ServerInputBuffer")

type TestCase = { name: string, fn: () -> () }

local function expect(value: any, message: string?): any
	if not value then
		error(message or "expectation failed", 2)
	end
	return value
end

local ONE_WAY = 0.075
local JITTER = 0.0125 -- +/-12.5 ms per direction, a 25 ms spread
local FRAME = 1 / 60

local function inputFor(seq: number): NetCodec.Input
	return NetCodec.quantizeInput({
		accel = 1,
		brake = false,
		steer = math.sin(seq / 37),
		drift = (seq % 300) < 40,
		nitro = (seq % 500) < 25,
		fire = (seq % 240) < 6,
		lookBack = false,
	})
end

type Result = {
	missedAfterWarmup: number,
	mismatched: number,
	consumed: number,
	lateAfterWarmup: number,
	leadTicks: number,
	rttMs: number,
	epochs: number,
	dropped: number,
}

local function run(seconds: number, warmup: number, loss: number, jitter: number, seed: number): Result
	local up = NetSim.link(ONE_WAY, jitter, loss, seed)
	local down = NetSim.link(ONE_WAY, jitter, loss, seed + 991)

	local clientStepper = FixedStep.new()
	local lead = ClientLeadClock.new()
	local history: { NetCodec.Frame } = {}
	local clientSeq = 0
	local ack = 0

	local server = ServerInputBuffer.new()
	local serverTick = 0
	local missedAtWarmup, lateAtWarmup, mismatched, consumed = 0, 0, 0, 0
	local leadSum, leadCount = 0, 0
	local warmed = false

	local frames = math.floor(seconds / FRAME)
	for i = 1, frames do
		local now = i * FRAME
		-- server heartbeat runs half a frame out of phase with the client
		local serverNow = now + FRAME / 2

		for _, msg in down:receive(now) do
			ack = math.max(ack, msg.ack)
			ClientLeadClock.observeDepth(lead, msg.minDepth, msg.epoch)
			if msg.echoMs ~= nil then
				ClientLeadClock.observeEcho(lead, now * 1000, msg.echoMs, msg.holdMs)
			end
		end
		local stepped = clientStepper:advance(FRAME * lead.rate, function()
			clientSeq += 1
			table.insert(history, { seq = clientSeq, input = inputFor(clientSeq) })
			if #history > 240 then
				table.remove(history, 1)
			end
		end)
		if stepped > 0 then
			up:send(now, NetCodec.encodeInputs(now * 1000, InputRedundancy.select(history, ack)))
		end

		for _, raw in up:receive(serverNow) do
			local packet = NetCodec.decodeInputs(raw)
			expect(packet ~= nil, "input packet failed to decode")
			ServerInputBuffer.receive(server, packet :: NetCodec.InputPacket, serverTick, serverNow)
		end
		if not warmed and now >= warmup then
			warmed = true
			missedAtWarmup = server.missed
			lateAtWarmup = server.late
		end
		for _ = 1, 2 do
			serverTick += 1
			local input, held = ServerInputBuffer.consume(server, serverTick)
			if warmed and not held then
				consumed += 1
				local expected = inputFor(ServerInputBuffer.ackSeq(server, serverTick))
				if
					input.steer ~= expected.steer
					or input.drift ~= expected.drift
					or input.nitro ~= expected.nitro
					or input.fire ~= expected.fire
				then
					mismatched += 1
				end
				leadSum += clientSeq - ServerInputBuffer.ackSeq(server, serverTick)
				leadCount += 1
			end
		end
		if i % 2 == 0 then
			local echo = server.echoClientTimeMs
			down:send(serverNow, {
				ack = ServerInputBuffer.ackSeq(server, serverTick),
				minDepth = ServerInputBuffer.minDepth(server),
				epoch = server.epoch,
				echoMs = echo,
				holdMs = math.floor((serverNow - server.echoReceivedAt) * 1000),
			})
		end
	end

	return {
		missedAfterWarmup = server.missed - missedAtWarmup,
		mismatched = mismatched,
		consumed = consumed,
		lateAfterWarmup = server.late - lateAtWarmup,
		leadTicks = leadSum / math.max(1, leadCount),
		rttMs = lead.rttMs or -1,
		epochs = server.epoch,
		dropped = up.dropped,
	}
end

local tests: { TestCase } = {
	{
		name = "150 ms RTT + jitter + 5% loss: no server tick misses its input",
		fn = function()
			for seed = 1, 5 do
				local r = run(60, 3, 0.05, JITTER, seed * 7919)
				expect(r.dropped > 100, "the link must actually drop packets")
				expect(r.missedAfterWarmup == 0, "seed " .. seed .. " missed " .. r.missedAfterWarmup)
				expect(r.mismatched == 0, "server must simulate exactly the predicted inputs")
				expect(r.consumed > 6000, "consumed " .. r.consumed)
				expect(r.epochs == 1, "mapping must be anchored once, got " .. r.epochs)
			end
		end,
	},
	{
		name = "client lead settles at one-way latency plus a small jitter margin",
		fn = function()
			local r = run(40, 20, 0.05, JITTER, 4242)
			-- 75 ms one way = 9 ticks; jitter margin, target depth and batching add under 150 ms more
			expect(r.leadTicks >= 9, "lead " .. r.leadTicks)
			expect(r.leadTicks <= 27, "lead " .. r.leadTicks)
			expect(r.rttMs > 135 and r.rttMs < 200, "rtt " .. r.rttMs)
		end,
	},
	{
		name = "a stall holds the last input, then coasts, then recovers",
		fn = function()
			local server = ServerInputBuffer.new()
			local frames: { NetCodec.Frame } = {}
			for seq = 100, 120 do
				table.insert(frames, { seq = seq, input = inputFor(7) })
			end
			local packet = NetCodec.decodeInputs(NetCodec.encodeInputs(0, frames)) :: NetCodec.InputPacket
			ServerInputBuffer.receive(server, packet, 1000, 0)
			local tick = 1000
			local held = false
			local input: NetCodec.Input = inputFor(7)
			while not held do
				tick += 1
				input, held = ServerInputBuffer.consume(server, tick)
			end
			expect(input.accel == 1, "last input is held, velocity is not reset")
			for _ = 1, ServerInputBuffer.HOLD_LIMIT_TICKS do
				tick += 1
				input = ServerInputBuffer.consume(server, tick)
			end
			expect(input.accel == 0 and not input.brake, "coasts after the hold limit")
		end,
	},
	{
		name = "redundant copies deliver a reset request exactly once",
		fn = function()
			local server = ServerInputBuffer.new()
			local frames: { NetCodec.Frame } = {
				{ seq = 10, input = inputFor(10), reset = true },
				{ seq = 11, input = inputFor(11) },
			}
			local packet = NetCodec.decodeInputs(NetCodec.encodeInputs(0, frames)) :: NetCodec.InputPacket
			local first = ServerInputBuffer.receive(server, packet, 5, 0)
			local second = ServerInputBuffer.receive(server, packet, 5, 0)
			expect(first and not second, "reset must fire once")
		end,
	},
}

return tests
