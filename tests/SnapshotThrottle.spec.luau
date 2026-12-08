--!strict
-- tests/SnapshotThrottle.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Distance-tiered remote kart updates: send rates, immediate promotion, motion-only records and smooth
-- interpolation of karts sent at 7.5 Hz.

local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local NetSim = require("./support/NetSim")
local RemoteInterp = require("../src/shared/net/RemoteInterp")
local RemoteRoster = require("../src/shared/net/RemoteRoster")
local SnapshotThrottle = require("../src/shared/net/SnapshotThrottle")

type TestCase = { name: string, fn: () -> () }
type Kart = GreyboxProtocol.RemoteKartState

local PERIOD = 1 / GreyboxProtocol.SNAPSHOT_RATE_HZ
local EYES = { { x = 0, y = 0, z = 0 } }

local function expect(value: any, message: string?): any
	if not value then
		error(message or "expectation failed", 2)
	end
	return value
end

local function kart(id: string, x: number): Kart
	return {
		id = id,
		kartId = "tux",
		pos = { x, 0, 0 },
		rot = { 1, 0, 0, 0 },
		linVel = { 0, 0, 0 },
		speed = 0,
		steer = 0,
		attachmentType = 0,
		plungerFaceTicks = 0,
		isSquashed = false,
		rank = 2,
		lap = 1,
		nextCheckpoint = 3,
		trackNodeIdx = 40,
		lapStartTick = 900,
		heldPowerup = 0,
		heldPowerupCount = 0,
		heldAccel = 1,
	}
end

local function find(list: { Kart }, id: string): Kart?
	for _, rk in list do
		if rk.id == id then
			return rk
		end
	end
	return nil
end

-- Runs periodic snapshots from `first` to `last` (indices), returning how many carried each kart.
local function run(
	state: SnapshotThrottle.State,
	karts: { Kart },
	first: number,
	last: number,
	each: ((number, { Kart }) -> ())?
): { [string]: number }
	local counts: { [string]: number } = {}
	for i = first, last do
		local out = SnapshotThrottle.select(state, karts, EYES, true, i * PERIOD, 0)
		for _, rk in out do
			counts[rk.id] = (counts[rk.id] or 0) + 1
		end
		if each ~= nil then
			each(i, out)
		end
	end
	return counts
end

local tests: { TestCase } = {}

table.insert(tests, {
	name = "tiers send at 30 / 15 / 7.5 Hz over ten seconds",
	fn = function()
		local karts = { kart("ai_1", 60), kart("ai_2", 250), kart("ai_3", 500) }
		local counts = run(SnapshotThrottle.new(), karts, 1, 300)
		expect(counts.ai_1 == 300, "close " .. counts.ai_1)
		expect(math.abs(counts.ai_2 - 150) <= 1, "mid " .. counts.ai_2)
		expect(math.abs(counts.ai_3 - 75) <= 1, "far " .. counts.ai_3)
		expect(SnapshotThrottle.divisorFor(149.9) == 1 and SnapshotThrottle.divisorFor(150) == 2, "close edge")
		expect(SnapshotThrottle.divisorFor(350) == 2 and SnapshotThrottle.divisorFor(350.1) == 4, "far edge")
	end,
})

table.insert(tests, {
	name = "event snapshots carry only contact-range and changed karts",
	fn = function()
		local state = SnapshotThrottle.new()
		local karts = { kart("ai_1", 4), kart("ai_2", 60), kart("ai_3", 500) }
		run(state, karts, 1, 8)
		local out = SnapshotThrottle.select(state, karts, EYES, false, 8.5 * PERIOD, 0)
		expect(#out == 1 and out[1].id == "ai_1", "contact kart only, got " .. #out)
	end,
})

table.insert(tests, {
	name = "the nearest viewpoint decides the tier (split screen)",
	fn = function()
		local state = SnapshotThrottle.new()
		local eyes = { { x = 0, y = 0, z = 0 }, { x = 480, y = 0, z = 0 } }
		local karts = { kart("ai_1", 500) }
		local n = 0
		for i = 1, 30 do
			n += #SnapshotThrottle.select(state, karts, eyes, true, i * PERIOD, 0)
		end
		expect(n == 30, "full rate next to the second view, got " .. n)
	end,
})

table.insert(tests, {
	name = "entering close range promotes on that very snapshot",
	fn = function()
		local state = SnapshotThrottle.new()
		local rk = kart("ai_1", 500)
		rk.linVel = { -20, 0, 0 }
		rk.speed = 20
		run(state, { rk }, 1, 5) -- last sent on snapshot 5, so 6..8 would normally skip it
		rk.pos = { 149, 0, 0 }
		-- A drive-in, not a teleport: give the tracker the elapsed time that explains the move.
		local out = SnapshotThrottle.select(state, { rk }, EYES, false, 30, 0)
		expect(find(out, "ai_1") ~= nil, "sent immediately")
		local counts = run(state, { rk }, 901, 930)
		expect(counts.ai_1 == 30, "then full rate, got " .. tostring(counts.ai_1))
	end,
})

table.insert(tests, {
	name = "rescue, zipper, teleport and hit send at once and at full rate for half a second",
	fn = function()
		local events: { [string]: (Kart) -> () } = {
			rescue = function(rk)
				rk.rescueTicks = 200
			end,
			zipper = function(rk)
				rk.speed = 9 -- an instant speed grant
			end,
			teleport = function(rk)
				rk.pos = { 530, 0, 40 }
			end,
			hit = function(rk)
				rk.isExploding = true
			end,
			crash = function(rk)
				rk.speed = -6
			end,
		}
		for label, apply in events do
			local state = SnapshotThrottle.new()
			local rk = kart("ai_1", 500)
			run(state, { rk }, 1, 9)
			apply(rk)
			local out = SnapshotThrottle.select(state, { rk }, EYES, false, 9.5 * PERIOD, 0)
			expect(#out == 1 and not out[1].lean, label .. ": sent in full at once")
			local counts = run(state, { rk }, 10, 23)
			expect(counts.ai_1 == 14, label .. ": full rate, got " .. tostring(counts.ai_1))
		end
	end,
})

table.insert(tests, {
	name = "status changes go out at once, twice, even for a far kart",
	fn = function()
		local state = SnapshotThrottle.new()
		local rk = kart("ai_1", 500)
		run(state, { rk }, 1, 9)
		rk.heldPowerup = 3
		rk.heldPowerupCount = 1
		local first = SnapshotThrottle.select(state, { rk }, EYES, false, 9.5 * PERIOD, 0)
		local second = SnapshotThrottle.select(state, { rk }, EYES, true, 10 * PERIOD, 0)
		expect(#first == 1 and not first[1].lean, "immediately")
		expect(#second == 1 and not second[1].lean, "repeated against loss")
	end,
})

table.insert(tests, {
	name = "bump shoves between distant karts do not raise their rate",
	fn = function()
		local state = SnapshotThrottle.new()
		local rk = kart("ai_1", 500)
		local n = 0
		for i = 1, 300 do
			rk.timedImpulseTicks = (i * 7) % 24
			n += #SnapshotThrottle.select(state, { rk }, EYES, true, i * PERIOD, 0)
		end
		expect(n <= 80, "7.5 Hz over ten seconds, got " .. n)
	end,
})

table.insert(tests, {
	name = "a far kart that keeps changing rank and drift state stays at its tier rate",
	fn = function()
		local state = SnapshotThrottle.new()
		local rk = kart("ai_1", 500)
		local n = 0
		for i = 1, 300 do
			rk.rank = 2 + i % 3
			rk.skidState = if i % 2 == 0 then "SKID_ACCUMULATE_LEFT" else "SKID_NONE"
			n += #SnapshotThrottle.select(state, { rk }, EYES, true, i * PERIOD, 0)
		end
		expect(n >= 60 and n <= 100, "6-10 Hz over ten seconds, got " .. n)
	end,
})

table.insert(tests, {
	name = "unchanged karts send motion-only records with a full one every 0.2 s",
	fn = function()
		local state = SnapshotThrottle.new()
		local rk = kart("ai_1", 60)
		local lastFull, worstGap, lean = 0, 0, 0
		run(state, { rk }, 1, 150, function(i, out)
			if out[1].lean then
				lean += 1
			else
				worstGap = math.max(worstGap, (i - lastFull) * PERIOD)
				lastFull = i
			end
		end)
		expect(lean > 100, "mostly motion-only, got " .. lean)
		expect(worstGap <= SnapshotThrottle.REFRESH_SEC + PERIOD + 1e-6, "refresh gap " .. worstGap)
		expect(rk.lean == nil, "the caller's record is not modified")
		local after = SnapshotThrottle.select(state, { rk }, EYES, true, 151 * PERIOD, 1)
		expect(not after[1].lean, "a race reset resends in full")
	end,
})

table.insert(tests, {
	name = "motion-only records are 27 bytes and merge onto the last full one",
	fn = function()
		local rk = kart("ai_1", 60)
		rk.heldPowerup = 4
		rk.heldPowerupCount = 2
		rk.bestLapTicks = 4000
		local lean = table.clone(rk)
		lean.lean = true
		lean.pos = { 61, 1, 2 }
		lean.rank = 5

		local KartSolver = require("../src/shared/sim/KartSolver")
		local KartTuning = require("../src/shared/KartTuning")
		local ns = KartSolver.captureNetState(
			KartSolver.createState(KartTuning.buildProfileForKart("tux", "best"), { x = 0, y = 0, z = 0 }, 0)
		)
		local function pack(karts: { Kart }): buffer
			return (GreyboxProtocol.packSnapshot(10, 9, 0, ns, "", karts, 1.0))
		end
		local base = buffer.len(pack({ rk }))
		expect(buffer.len(pack({ rk, lean })) - base == 27, "lean size")

		local function decode(karts: { Kart }): { Kart }
			local packet = expect(GreyboxProtocol.unpackSnapshot(pack(karts), nil), "decodes")
			return expect(packet.remoteKarts, "remote section")
		end
		local roster = RemoteRoster.new()
		expect(#RemoteRoster.apply(roster, decode({ lean }), 1.0) == 0, "unknown kart waits for a full record")
		RemoteRoster.apply(roster, decode({ rk }), 1.1)
		local fresh = RemoteRoster.apply(roster, decode({ lean }), 1.2)
		local merged = fresh[1]
		expect(merged.rank == 5 and math.abs(merged.pos[1] - 61) < 0.001, "motion updated")
		expect(merged.heldPowerup == 4 and merged.heldPowerupCount == 2, "status kept")
		expect(merged.bestLapTicks == 4000 and merged.trackNodeIdx == 40, "race fields kept")
		expect(#RemoteRoster.apply(roster, decode({ rk }), 1.05) == 0, "older snapshot ignored")
		RemoteRoster.apply(roster, {}, 1.9)
		expect(#RemoteRoster.list(roster) == 1, "silent for less than a second: still there")
		RemoteRoster.apply(roster, {}, 2.3)
		expect(#RemoteRoster.list(roster) == 0, "gone after a second")
	end,
})

-- A kart on a straight at `speed`, sent every `divisorAt(t)` periods over a lossy link, drawn at 60 fps the
-- way the client draws it. Returns the largest and smallest per-frame motion relative to nominal, and the
-- fraction of frames moving at under half speed.
local function drive(divisorAt: (number) -> number, jitter: number, loss: number): (number, number, number)
	local speed = 25.0
	local latency, interpDelay = 0.075, 0.09
	local link = NetSim.link(latency, jitter, loss, 77)
	local buf = RemoteInterp.createBuffer()
	local frameDt = 1 / 60
	local sinceSend, sent = 0, 0
	local previous: number? = nil
	local largest, smallest, slow, frames = 0.0, math.huge, 0, 0
	local now = 0.0
	while now < 12.0 do
		while sent * PERIOD <= now do
			local t = sent * PERIOD
			sent += 1
			sinceSend += 1
			if sinceSend >= divisorAt(t) then
				sinceSend = 0
				link:send(t, t)
			end
		end
		for _, t in link:receive(now) do
			RemoteInterp.push(buf, {
				serverTime = t,
				pos = { x = speed * t, y = 0, z = 0 },
				rot = { w = 1, x = 0, y = 0, z = 0 },
				vel = { x = speed, y = 0, z = 0 },
				speed = speed,
				steer = 0,
			})
		end
		local lag = RemoteInterp.stepLag(buf, frameDt)
		local pose = RemoteInterp.sample(buf, now - latency - interpDelay - lag)
		if pose ~= nil and now > 1.0 then
			if previous ~= nil then
				local ratio = (pose.pos.x - previous) / (speed * frameDt)
				largest = math.max(largest, ratio)
				smallest = math.min(smallest, ratio)
				slow += if ratio < 0.5 then 1 else 0
				frames += 1
			end
			previous = pose.pos.x
		end
		now += frameDt
	end
	return largest, smallest, slow / math.max(1, frames)
end

table.insert(tests, {
	name = "a kart sent at 7.5 Hz is drawn at a steady speed",
	fn = function()
		local largest, smallest = drive(function()
			return SnapshotThrottle.FAR_DIVISOR
		end, 0, 0)
		expect(smallest > 0.9 and largest < 1.1, string.format("%.2f..%.2f of nominal", smallest, largest))
		local lossyLargest, lossySmallest, slow = drive(function()
			return SnapshotThrottle.FAR_DIVISOR
		end, 0.012, 0.05)
		expect(lossySmallest >= -1e-6, "never backwards: " .. lossySmallest)
		expect(lossyLargest < 3.0, "no jump after a lost packet: " .. lossyLargest)
		expect(slow < 0.05, "stalled frames " .. slow)
	end,
})

table.insert(tests, {
	name = "switching between close and far rates never snaps",
	fn = function()
		local largest, smallest = drive(function(t)
			return if t > 3 and t < 8 then SnapshotThrottle.FAR_DIVISOR else SnapshotThrottle.CLOSE_DIVISOR
		end, 0, 0)
		-- The render clock runs at 0.75x..1.25x while the delay changes.
		expect(smallest > 0.7 and largest < 1.3, string.format("%.2f..%.2f of nominal", smallest, largest))
	end,
})

return tests
