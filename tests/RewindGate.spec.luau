--!strict
-- tests/RewindGate.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Which snapshots make the client rewind and replay (docs/decisions.md section 36), and which projectiles can reach
-- the local kart. Also the replay-cost bound a Soccer match with projectiles in the air must keep.

local FlyableReach = require("../src/shared/net/FlyableReach")
local BallSnapshotGate = require("../src/shared/net/BallSnapshotGate")
local RewindGate = require("../src/shared/net/RewindGate")
local WindowStats = require("../src/shared/net/WindowStats")

type TestCase = { name: string, fn: () -> () }

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function facts(overrides: { [string]: any }?): RewindGate.Facts
	local f: any = {
		divergence = nil,
		epochChanged = false,
		ballMismatch = false,
		flyableMandatory = false,
		flyableAny = false,
		kartNearby = false,
		secondsSinceRewind = 0.1,
	}
	for k, v in overrides or {} do
		f[k] = v
	end
	return f :: RewindGate.Facts
end

local LOCAL_ID = 7

local function flyable(kind: string, pos: { number }, vel: { number }, ownerId: number): any
	return {
		id = 1,
		kind = kind,
		ownerId = ownerId,
		pos = pos,
		vel = vel,
		bandState = 0,
		bandTargetKartId = -1,
	}
end

local tests: { TestCase } = {
	{
		name = "divergence, epoch, ball and near projectiles always rewind, every snapshot",
		fn = function()
			local budget = RewindGate.newBudget()
			for _, f in
				{
					facts({ divergence = "pose" }),
					facts({ epochChanged = true }),
					facts({ ballMismatch = true }),
					facts({ flyableMandatory = true, flyableAny = true }),
				}
			do
				for _ = 1, 5 do
					local rewind, deferred = RewindGate.decide(RewindGate.reason(f), budget)
					check(rewind and not deferred, "must rewind")
				end
			end
		end,
	},
	{
		name = "reason priority: divergence first, then mapping, ball, near projectile, far projectile, nearby kart, resync",
		fn = function()
			check(RewindGate.reason(facts({ divergence = "state: x", epochChanged = true })) == "state: x")
			check(RewindGate.reason(facts({ epochChanged = true, ballMismatch = true })) == "input mapping")
			check(RewindGate.reason(facts({ ballMismatch = true, flyableMandatory = true })) == "ball")
			check(RewindGate.reason(facts({ flyableMandatory = true, flyableAny = true })) == "projectile near")
			check(RewindGate.reason(facts({ flyableAny = true, kartNearby = true })) == "projectile far")
			check(RewindGate.reason(facts({ kartNearby = true, secondsSinceRewind = 5 })) == "kart nearby")
			check(RewindGate.reason(facts({ secondsSinceRewind = 1.0 })) == "resync")
			check(RewindGate.reason(facts({ secondsSinceRewind = 0.99 })) == nil)
		end,
	},
	{
		name = "far projectiles rewind at most once per 8 snapshots, nearby karts once per 4, and the budget resets on any rewind",
		fn = function()
			local budget = RewindGate.newBudget()
			local rewinds, deferrals = 0, 0
			for _ = 1, 120 do
				local rewind, deferred = RewindGate.decide(RewindGate.reason(facts({ flyableAny = true })), budget)
				if rewind then
					rewinds += 1
				end
				if deferred then
					deferrals += 1
				end
			end
			check(rewinds == 15, "far projectile rewinds " .. rewinds)
			check(deferrals == 105, "deferrals " .. deferrals)

			budget = RewindGate.newBudget()
			rewinds = 0
			for _ = 1, 120 do
				if RewindGate.decide(RewindGate.reason(facts({ kartNearby = true })), budget) then
					rewinds += 1
				end
			end
			check(rewinds == 30, "nearby kart rewinds " .. rewinds)

			-- a divergence rewind syncs everything, so the next precaution waits a full interval
			budget = RewindGate.newBudget()
			RewindGate.decide("pose", budget)
			local rewind = RewindGate.decide("projectile far", budget)
			check(not rewind, "a precaution right after a rewind is deferred")
		end,
	},
	{
		name = "Oasis-like mix at 30 Hz snapshots and a 27-tick window: at most 7.5 rewinds a second, under half the 16.4 measured before the gate",
		fn = function()
			-- projectiles in the air on 75% of snapshots, an AI kart within 5 m on 20% of them, none able to reach us
			local budget = RewindGate.newBudget()
			local seed = 99
			local function rand(): number
				seed = (seed * 1103515245 + 12345) % 2147483648
				return seed / 2147483648
			end
			local seconds = 60
			local rewinds = 0
			for snapshot = 1, seconds * 30 do
				local f = facts({
					flyableAny = rand() < 0.75,
					kartNearby = rand() < 0.2,
					secondsSinceRewind = (snapshot % 30) / 30,
				})
				if RewindGate.decide(RewindGate.reason(f), budget) then
					rewinds += 1
				end
			end
			local perSecond = rewinds / seconds
			check(perSecond <= 7.5, "rewinds/s " .. perSecond) -- hard ceiling of the gate
			check(perSecond * 27 <= 7.5 * 27, "replayed ticks/s " .. perSecond * 27)
			-- Studio baseline before the gate: 16.4 rewinds/s on Oasis, 9.6 on Las Dunas, each a full replay
			check(perSecond < 16.4 * 0.5, "not at least halved: " .. perSecond)
		end,
	},
	{
		name = "FlyableReach: own projectiles and bands pulling us always count",
		fn = function()
			check(
				FlyableReach.mayInteract(
					flyable("cake", { 900, 0, 900 }, { 0, 0, 0 }, LOCAL_ID),
					LOCAL_ID,
					{ 0, 0, 0 },
					{ 0, 0, 0 },
					0.3
				)
			)
			local band = flyable("plunger", { 900, 0, 900 }, { 0, 0, 0 }, 3)
			band.bandState = 2
			band.bandTargetKartId = LOCAL_ID
			check(FlyableReach.mayInteract(band, LOCAL_ID, { 0, 0, 0 }, { 0, 0, 0 }, 0.3))
		end,
	},
	{
		name = "FlyableReach: a cake flying at us is in reach, one flying away or past us is not",
		fn = function()
			local kartPos, kartVel = { 0, 0, 0 }, { 0, 0, 20 }
			-- 40 m ahead, coming back at 50 m/s relative closing: 0.3 s window closes 21 m of 40 + margin 9.9
			-- 20 m ahead, 50 m/s closing: 15 m of it inside the 0.3 s horizon, 5 m left, under the margin
			local atUs = flyable("cake", { 0, 0, 20 }, { 0, 0, -30 }, 3)
			check(FlyableReach.mayInteract(atUs, LOCAL_ID, kartPos, kartVel, 0.3), "closing head-on within the horizon")
			local away = flyable("cake", { 0, 0, 60 }, { 0, 0, 40 }, 3)
			check(not FlyableReach.mayInteract(away, LOCAL_ID, kartPos, kartVel, 0.3), "ahead and faster: opening")
			local pastUs = flyable("cake", { 80, 0, 0 }, { 0, 0, 50 }, 3)
			check(not FlyableReach.mayInteract(pastUs, LOCAL_ID, kartPos, kartVel, 0.3), "passes 80 m to the side")
			local farAway = flyable("bowling", { 0, 0, 400 }, { 0, 0, -35 }, 3)
			check(not FlyableReach.mayInteract(farAway, LOCAL_ID, kartPos, { 0, 0, 0 }, 0.3), "400 m away needs 11 s")
			local close = flyable("bowling", { 5, 0, 5 }, { 0, 0, 0 }, 3)
			check(FlyableReach.mayInteract(close, LOCAL_ID, kartPos, { 0, 0, 0 }, 0.3), "parked next to us")
		end,
	},
	{
		name = "FlyableReach: a basketball is bounded by its top speed in any direction",
		fn = function()
			local ball = flyable("rubber_ball", { 0, 0, 20 }, { 0, 0, 40 }, 3) -- moving away, but it steers
			check(FlyableReach.mayInteract(ball, LOCAL_ID, { 0, 0, 0 }, { 0, 0, 0 }, 0.3), "20 m, can turn")
			local far = flyable("rubber_ball", { 0, 0, 200 }, { 0, 0, 0 }, 3)
			check(
				not FlyableReach.mayInteract(far, LOCAL_ID, { 0, 0, 0 }, { 0, 0, 0 }, 0.3),
				"200 m is out of 0.3 s reach"
			)
		end,
	},
	{
		name = "FlyableReach margin is the explosion radius plus kart extent plus the biggest projectile",
		fn = function()
			check(FlyableReach.MARGIN_M > 9.0 and FlyableReach.MARGIN_M < 11.0, "margin " .. FlyableReach.MARGIN_M)
			check(FlyableReach.BASKETBALL_MAX_SPEED >= 55, "basketball bound " .. FlyableReach.BASKETBALL_MAX_SPEED)
		end,
	},
	{
		name = "WindowStats: median, max and count over a window, emptied by roll",
		fn = function()
			local w = WindowStats.new()
			local p50, max, n = WindowStats.roll(w)
			check(p50 == 0 and max == 0 and n == 0, "empty window is zero")
			for _, v in { 5, 1, 9, 3 } do
				WindowStats.push(w, v)
			end
			p50, max, n = WindowStats.roll(w)
			check(p50 == 4 and max == 9 and n == 4, string.format("p50 %g max %g n %d", p50, max, n))
			p50, max, n = WindowStats.roll(w)
			check(n == 0, "rolled window is empty")
			for i = 1, WindowStats.MAX_SAMPLES + 50 do
				WindowStats.push(w, i)
			end
			_, _, n = WindowStats.roll(w)
			check(n == WindowStats.MAX_SAMPLES, "bounded at " .. n)
		end,
	},
	{
		name = "sphere ball mismatch: a ball the kart cannot reach rewinds once per 4 snapshots, a reachable ball every snapshot",
		fn = function()
			local budget = RewindGate.newBudget()
			local rewinds = 0
			for _ = 1, 120 do
				local rewind =
					RewindGate.decide(RewindGate.reason(facts({ ballMismatch = true, ballNear = false })), budget)
				if rewind then
					rewinds += 1
				end
			end
			check(rewinds == 30, "far ball rewinds " .. rewinds)
			budget = RewindGate.newBudget()
			for _ = 1, 20 do
				local rewind, deferred =
					RewindGate.decide(RewindGate.reason(facts({ ballMismatch = true, ballNear = true })), budget)
				check(rewind and not deferred, "reachable ball must rewind every snapshot")
			end
			check(RewindGate.reason(facts({ ballMismatch = true })) == "ball", "unknown reach counts as near")
			check(
				RewindGate.reason(facts({ ballMismatch = true, ballNear = false, flyableMandatory = true }))
					== "projectile near",
				"a mandatory projectile still wins"
			)
			check(RewindGate.reason(facts({ divergence = "pose", ballMismatch = true, ballNear = false })) == "pose")
		end,
	},
	{
		name = "ballWithinReach: bumper margin plus both speeds over the replay window",
		fn = function()
			local kart, still = { 0, 0, 0 }, { 0, 0, 0 }
			local ball = { 15, 0, 0, 0, 0, 0 }
			check(not RewindGate.ballWithinReach(kart, still, ball, 0.3), "15 m, nothing moving")
			check(RewindGate.ballWithinReach(kart, { 40, 0, 0 }, ball, 0.3), "kart at 40 m/s covers 12 m + 4 m margin")
			check(RewindGate.ballWithinReach(kart, still, { 15, 0, 0, -60, 0, 0 }, 0.3), "ball rolling in at 60 m/s")
			check(RewindGate.ballWithinReach(kart, still, { 3, 50, 0, 0, 0, 0 }, 0.3), "height is ignored")
			check(RewindGate.ballWithinReach(kart, still, nil, 0.3), "no ball in the snapshot counts as near")
		end,
	},
	{
		name = "BallSnapshotGate: a dribbled ball forces one snapshot at contact start, not one per 120 Hz tick",
		fn = function()
			local gate = BallSnapshotGate.new()
			local forced = 0
			for tick = 100, 219 do -- one second of continuous contact
				if BallSnapshotGate.shouldForce(gate, true, tick) then
					forced += 1
				end
			end
			check(forced == 1, "continuous contact forced " .. forced)
			check(not BallSnapshotGate.shouldForce(gate, false, 220))
			check(BallSnapshotGate.shouldForce(gate, true, 221), "a fresh contact forces again")
			check(BallSnapshotGate.shouldForce(gate, true, 221), "same tick, second check (projectile hit) agrees")
			check(not BallSnapshotGate.shouldForce(gate, true, 222), "next tick of the same contact")
			check(BallSnapshotGate.shouldForce(gate, true, 230), "bounced off and hit again")
			BallSnapshotGate.reset(gate)
			check(BallSnapshotGate.shouldForce(gate, true, 231), "reset forgets the contact")
		end,
	},
}

return tests
