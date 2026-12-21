--!strict
-- tests/HitParity.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Regression tests for STK 1.5 hit parity:
--   1) 4-corner explosion portrait split & rescue slide coexistence + protocol replication
--   2) 7 orbiting yellow invulnerability stars with Fourier square-wave shrink curve
--   3) Bowling ball self-hit in Soccer mode after the 2.0 s initial grace window

local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local InvulnStarsMath = require("../src/shared/kart/InvulnStarsMath")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local RaceHudMath = require("../src/shared/hud/RaceHudMath")
local RemoteRoster = require("../src/shared/net/RemoteRoster")
local SnapshotThrottle = require("../src/shared/net/SnapshotThrottle")
local TeamColorState = require("../src/shared/kart/TeamColorState")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function assertNear(actual: number, expected: number, eps: number, label: string)
	if actual ~= actual or math.abs(actual - expected) > eps then
		error(string.format("%s: expected %s (+/-%g), got %s", label, tostring(expected), eps, tostring(actual)), 2)
	end
end

local function assertEqual(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function makeRemoteRecord(id: string, expTicks: number, invTicks: number): GreyboxProtocol.RemoteKartState
	return {
		id = id,
		kartId = "tux",
		pos = { 0, 0, 0 },
		rot = { 1, 0, 0, 0 },
		linVel = { 0, 0, 0 },
		speed = 0,
		steer = 0,
		attachmentType = 0,
		plungerFaceTicks = 0,
		isSquashed = false,
		isExploding = expTicks > 0,
		explosionTicks = expTicks,
		invulnerableTicks = invTicks,
		rank = 2,
		heldPowerup = 0,
		heldPowerupCount = 0,
	}
end

local tests: { TestCase } = {
	{
		name = "standings portrait 4-corner split matches STK 1.5 timing, corner offsets, seamless tiling, and rescue coexistence",
		fn = function()
			assertEqual(RaceHudMath.EXPLOSION_SPLIT_PX, 50, "STK EXPLOSION_SPLIT_PX == 50")
			assertEqual(RaceHudMath.computeExplosionSplitOffset(0), 0, "offset 0 at t=0")
			assertEqual(RaceHudMath.computeExplosionSplitOffset(-0.5), 0, "offset 0 for negative t")
			assertEqual(RaceHudMath.computeExplosionQuadrants(48, nil), nil, "nil remaining -> nil")
			assertEqual(RaceHudMath.computeExplosionQuadrants(48, 0), nil, "0 remaining -> nil")
			assertEqual(RaceHudMath.computeExplosionQuadrants(48, -1), nil, "negative remaining -> nil")

			-- Peak offset of 50 px at t = 1.0 s (race_gui_base.cpp:L1158)
			assertNear(RaceHudMath.computeExplosionSplitOffset(1.0), 50.0, 1e-9, "peak 50 px at t=1.0 s")
			assertNear(
				RaceHudMath.computeExplosionSplitOffset(1.5),
				50.0 * math.sin(0.75 * math.pi),
				1e-9,
				"start of 1.5 s direct hit"
			)

			-- Even and odd slot widths tile [0, w) x [0, w) seamlessly and move outward toward the 4 corners
			for _, slotW in { 40, 41, 67 } do
				local halfW = math.floor(slotW * 0.5)
				local remW = slotW - halfW
				local qPeak = RaceHudMath.computeExplosionQuadrants(slotW, 1.0)
				check(qPeak ~= nil and #qPeak == 4, "returns 4 quadrants")
				local qs = qPeak :: { RaceHudMath.ExplosionQuadrant }
				assertEqual(qs[1].width + qs[2].width, slotW, "top widths sum to slotW")
				assertEqual(qs[3].width + qs[4].width, slotW, "bottom widths sum to slotW")
				assertEqual(qs[1].height + qs[3].height, slotW, "left heights sum to slotW")
				assertEqual(qs[2].height + qs[4].height, slotW, "right heights sum to slotW")

				-- Corner directions: TL (-,-), TR (+,-), BL (-,+), BR (+,+)
				assertNear(qs[1].x, -50.0, 1e-9, "Q1 x")
				assertNear(qs[1].y, -50.0, 1e-9, "Q1 y")
				assertNear(qs[2].x, halfW + 50.0, 1e-9, "Q2 x")
				assertNear(qs[2].y, -50.0, 1e-9, "Q2 y")
				assertNear(qs[3].x, -50.0, 1e-9, "Q3 x")
				assertNear(qs[3].y, halfW + 50.0, 1e-9, "Q3 y")
				assertNear(qs[4].x, halfW + 50.0, 1e-9, "Q4 x")
				assertNear(qs[4].y, halfW + 50.0, 1e-9, "Q4 y")

				-- Inner crop offsets align to the 4 distinct corners of the full portrait
				assertEqual(qs[1].imageOffsetX, 0, "Q1 imageOffsetX")
				assertEqual(qs[1].imageOffsetY, 0, "Q1 imageOffsetY")
				assertEqual(qs[2].imageOffsetX, -halfW, "Q2 imageOffsetX")
				assertEqual(qs[2].imageOffsetY, 0, "Q2 imageOffsetY")
				assertEqual(qs[3].imageOffsetX, 0, "Q3 imageOffsetX")
				assertEqual(qs[3].imageOffsetY, -halfW, "Q3 imageOffsetY")
				assertEqual(qs[4].imageOffsetX, -halfW, "Q4 imageOffsetX")
				assertEqual(qs[4].imageOffsetY, -halfW, "Q4 imageOffsetY")
				assertEqual(qs[4].width, remW, "Q4 width")
				assertEqual(qs[4].height, remW, "Q4 height")

				-- Reassembly near t = 0 approaches (0, 0), (halfW, 0), (0, halfW), (halfW, halfW)
				local qEnd = RaceHudMath.computeExplosionQuadrants(slotW, 1 / 120) :: { RaceHudMath.ExplosionQuadrant }
				check(math.abs(qEnd[1].x) < 1.0 and math.abs(qEnd[1].y) < 1.0, "Q1 returns close to origin")
				check(math.abs(qEnd[4].x - halfW) < 1.0 and math.abs(qEnd[4].y - halfW) < 1.0, "Q4 returns cleanly")
			end

			-- Repeated transitions (hit -> rescue -> hit -> normal) never break rescue slide or leak state
			local hitQuads = RaceHudMath.computeExplosionQuadrants(50, 0.8)
			check(hitQuads ~= nil, "hit 1 active")
			local rescueRect = RaceHudMath.computePlayerPortraitRect(50, 1.0, 1.0)
			assertNear(rescueRect.x, -100.0, 1e-9, "rescue slide intact at peak -100 px")
			assertEqual(rescueRect.y, 0, "rescue slide purely horizontal")
			local hitQuads2 = RaceHudMath.computeExplosionQuadrants(50, 0.5)
			check(hitQuads2 ~= nil and hitQuads2[1].x < 0, "hit 2 active after rescue")
			assertEqual(RaceHudMath.computeExplosionQuadrants(50, 0), nil, "cleanly cleared after hit 2")
			assertEqual(RaceHudMath.computePlayerPortraitRect(50, 1.0, 0).x, 0, "rescue cleanly back at x=0")
		end,
	},
	{
		name = "remote hit timers round-trip via GreyboxProtocol, stay full in SnapshotThrottle, and clear on lean merge",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local ks = KartSolver.createState(prof, { x = 0, y = 0.5, z = 0 }, 0)
			local netState = KartSolver.captureNetState(ks)

			local hitRk = makeRemoteRecord("ai_1", 150, 820)
			local idleRk = makeRemoteRecord("ai_2", 0, 0)
			local packed = GreyboxProtocol.packSnapshot(100, 1, 1, netState, "", { hitRk, idleRk }, 10.0)
			local unpacked = GreyboxProtocol.unpackSnapshot(packed, nil)
			check(unpacked ~= nil and unpacked.remoteKarts ~= nil, "snapshot unpacked")
			local out = (unpacked :: GreyboxProtocol.TelemetryPacket).remoteKarts :: { GreyboxProtocol.RemoteKartState }
			assertEqual(out[1].explosionTicks, 150, "explosionTicks round-trip")
			assertEqual(out[1].invulnerableTicks, 820, "invulnerableTicks round-trip")
			assertEqual(out[2].explosionTicks, 0, "idle explosionTicks == 0")
			assertEqual(out[2].invulnerableTicks, 0, "idle invulnerableTicks == 0")

			-- SnapshotThrottle keeps animating remote record full when sent at its tier slot
			local throttle = SnapshotThrottle.new()
			local eyes = { { x = 0, y = 0, z = 0 } }
			local farInvuln = makeRemoteRecord("ai_3", 0, 500)
			farInvuln.pos = { 400, 0, 0 }
			local first = SnapshotThrottle.select(throttle, { farInvuln }, eyes, true, 1.0, 1)
			assertEqual(#first, 1, "first sent")
			assertEqual(first[1].lean, nil, "first is full")
			local sentFull = false
			for step = 1, SnapshotThrottle.FAR_DIVISOR do
				farInvuln.invulnerableTicks = 500 - step * 4
				local res = SnapshotThrottle.select(throttle, { farInvuln }, eyes, true, 1.0 + step * 0.033, 1)
				if #res == 1 then
					assertEqual(res[1].lean, nil, "animating invuln stays full record")
					sentFull = true
				end
			end
			check(sentFull, "animating invuln sent on its tier slot")

			-- RemoteRoster clears explosionTicks and invulnerableTicks when merging a lean record
			local roster = RemoteRoster.new()
			RemoteRoster.apply(roster, { makeRemoteRecord("ai_1", 120, 700) }, 1.0)
			local lean = makeRemoteRecord("ai_1", 0, 0)
			lean.lean = true
			local merged = RemoteRoster.apply(roster, { lean }, 1.1)
			assertEqual(#merged, 1, "merged lean record")
			assertEqual(merged[1].explosionTicks, 0, "lean merge clears explosionTicks")
			assertEqual(merged[1].invulnerableTicks, 0, "lean merge clears invulnerableTicks")
		end,
	},
	{
		name = "invulnerability stars match STK 1.5 constants, 7-star orbit/wobble, Fourier shrink curve, and reset",
		fn = function()
			assertEqual(InvulnStarsMath.FREQUENCY, 2, "FREQUENCY == 2")
			assertEqual(InvulnStarsMath.STAR_AMOUNT, 7, "STAR_AMOUNT == 7")
			assertNear(InvulnStarsMath.RADIUS, 0.7, 1e-9, "RADIUS == 0.7")
			assertNear(InvulnStarsMath.STAR_SIZE, 0.4, 1e-9, "STAR_SIZE == 0.4")
			assertNear(InvulnStarsMath.ROTATION_PERIOD_SEC, 4.0, 1e-9, "ROTATION_PERIOD_SEC == 4.0")
			assertNear(InvulnStarsMath.WOBBLE_AMPLITUDE_RATIO, 0.25, 1e-9, "WOBBLE_AMPLITUDE_RATIO == 0.25")
			assertNear(InvulnStarsMath.WOBBLE_FREQ_RAD_PER_SEC, 4.0, 1e-9, "WOBBLE_FREQ_RAD_PER_SEC == 4.0")
			assertNear(InvulnStarsMath.MIN_FACTOR, 0.001, 1e-9, "MIN_FACTOR == 0.001")

			local centerY = 1.1
			local period = 7.0
			-- Mid-window frame: 7 evenly spaced stars near full size (~0.4 m) and radius (~0.7 m)
			local mid = InvulnStarsMath.evaluate(3.5, period, centerY)
			check(mid.visible, "visible at mid invulnerability")
			assertEqual(#mid.stars, 7, "7 orbiting stars")
			check(mid.factor > 0.85 and mid.factor < 1.15, "Fourier factor near 1.0 mid-window")
			assertNear(mid.radius, 0.7 * mid.factor, 1e-9, "radius scaled by factor")
			assertNear(mid.size, 0.4 * mid.factor, 1e-9, "size scaled by factor")
			for i = 1, 7 do
				local s = mid.stars[i]
				local nextS = mid.stars[(i % 7) + 1]
				local dAngle = (nextS.angleNorm - s.angleNorm) % 1.0
				assertNear(dAngle, 1.0 / 7.0, 1e-9, "stars evenly spaced by 1/7 revolution")
				local radialXZ = math.sqrt(s.x * s.x + s.z * s.z)
				assertNear(radialXZ, mid.radius, 1e-9, "star lies on orbit circle")
			end

			-- Rotation progression: 1 second advances orbit by exactly 1/4 revolution (ROTATION_PERIOD_SEC = 4.0)
			local later = InvulnStarsMath.evaluate(2.5, period, centerY)
			local angleDelta = (mid.stars[1].angleNorm - later.stars[1].angleNorm) % 1.0
			assertNear(angleDelta, 0.25, 1e-9, "1 s == 0.25 rev")

			-- Final moments shrink smoothly toward 0 and hide at <= MIN_FACTOR
			local f030 = InvulnStarsMath.computeFactor(0.30, period)
			local f010 = InvulnStarsMath.computeFactor(0.10, period)
			local f002 = InvulnStarsMath.computeFactor(0.02, period)
			check(f030 > f010 and f010 > f002, "monotone shrink in final 0.3 s")
			check(f002 < 0.05, "nearly vanished at rem = 0.02 s")
			local gone = InvulnStarsMath.evaluate(0.0, period, centerY)
			assertEqual(gone.visible, false, "hidden when remainingSec == 0")
			assertEqual(#gone.stars, 0, "no stars emitted when hidden")

			-- State lifecycle: activate -> tick down -> reset -> re-trigger cleanly
			local st = InvulnStarsMath.createState()
			local active, rem, p = InvulnStarsMath.stepState(st, 840, 1 / 60)
			check(active and math.abs(rem - 7.0) < 1e-6 and math.abs(p - 7.0) < 1e-6, "activated with 7.0 s period")
			local active2, rem2 = InvulnStarsMath.stepState(st, 838, 1 / 60)
			check(active2 and rem2 < rem, "advances smoothly by dt")
			local activeOff = InvulnStarsMath.stepState(st, 0, 1 / 60)
			assertEqual(activeOff, false, "disabled immediately when invulnerableTicks == 0")
			assertEqual(st.enabled, false, "state disabled cleanly")
			local activeAgain, remAgain = InvulnStarsMath.stepState(st, 840, 0)
			check(activeAgain and math.abs(remAgain - 7.0) < 1e-6, "re-enables cleanly on subsequent hit")
			InvulnStarsMath.resetState(st)
			assertEqual(st.enabled, false, "resetState disables cleanly")
		end,
	},
	{
		name = "soccer bowling ball ignores thrower during 2.0 s grace window, then self-hits while teammate stays immune",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local owner = KartSolver.createState(prof, { x = 0, y = 0.3, z = 0 }, 0)
			owner.team = TeamColorState.TEAM_RED
			local mate = KartSolver.createState(prof, { x = 0, y = 0.3, z = 0 }, 0)
			mate.team = TeamColorState.TEAM_RED
			local enemy = KartSolver.createState(prof, { x = 0, y = 0.3, z = 0 }, 0)
			enemy.team = TeamColorState.TEAM_BLUE

			local graceTicks = FixedStep.timeToTicks(ItemTuning.flyable.OWNER_IMMUNITY_SEC)
			assertEqual(graceTicks, 240, "STK owner immunity window is 240 ticks (2.0 s)")

			-- 1) Grace period: overlapping own bowling ball at ticks 60 and 239 must NOT hit owner
			local ownerProxy = KartSolver.makeFlyableProxy(1, owner, 1, "best")
			local fwGrace = Flyable.createWorld()
			local ballGrace = Flyable.spawnBowling(fwGrace, ownerProxy, false)
			ballGrace.pos = { x = owner.pos.x, y = owner.pos.y + 0.3, z = owner.pos.z }
			ballGrace.vel = { x = 0, y = 0, z = -10 }
			ballGrace.ticksSinceThrown = 59
			Flyable.step(fwGrace, { ownerProxy }, nil, FixedStep.FIXED_DT, nil, 100)
			assertEqual(#fwGrace.entries, 1, "ball survives tick 60 grace check")
			assertEqual(owner.itemEffect.effectType, ItemEffectState.EFFECT_NONE, "no self-hit at tick 60")

			ballGrace.pos = { x = owner.pos.x, y = owner.pos.y + 0.3, z = owner.pos.z }
			ballGrace.vel = { x = 0, y = 0, z = -10 }
			ballGrace.ticksSinceThrown = graceTicks - 2 -- becomes 239 inside Flyable.step
			Flyable.step(fwGrace, { ownerProxy }, nil, FixedStep.FIXED_DT, nil, 240)
			assertEqual(#fwGrace.entries, 1, "ball survives tick 239 grace check")
			assertEqual(owner.itemEffect.effectType, ItemEffectState.EFFECT_NONE, "no self-hit at tick 239")

			-- 2) Past grace window (tick 240+): overlapping own bowling ball in Soccer MUST self-hit!
			ballGrace.pos = { x = owner.pos.x, y = owner.pos.y + 0.3, z = owner.pos.z }
			ballGrace.vel = { x = 0, y = 0, z = -10 }
			ballGrace.ticksSinceThrown = graceTicks -- becomes 241 inside Flyable.step
			Flyable.step(fwGrace, { ownerProxy }, nil, FixedStep.FIXED_DT, nil, 300)
			assertEqual(#fwGrace.entries, 0, "bowling ball consumed on post-grace self-hit")
			assertEqual(owner.itemEffect.effectType, ItemEffectState.EFFECT_EXPLOSION, "owner enters EFFECT_EXPLOSION")
			assertEqual(
				owner.itemEffect.ticksRemaining,
				FixedStep.timeToTicks(ItemTuning.bomb.EXPLOSION_DURATION_SEC),
				"owner explosion duration is 1.5 s (180 ticks)"
			)
			assertEqual(
				owner.itemEffect.invulnerableTicks,
				FixedStep.timeToTicks(ItemTuning.bomb.INVULNERABILITY_SEC),
				"owner receives 7.0 s (840 ticks) invulnerability"
			)

			-- 3) Teammate (same team, id ~= ownerId) stays immune even past 2.0 s
			local ownerFresh = KartSolver.createState(prof, { x = 20, y = 0.3, z = 0 }, 0)
			ownerFresh.team = TeamColorState.TEAM_RED
			local ownerFreshProxy = KartSolver.makeFlyableProxy(1, ownerFresh, 1, "best")
			local mateProxy = KartSolver.makeFlyableProxy(2, mate, 2, "best")
			local fwMate = Flyable.createWorld()
			local ballMate = Flyable.spawnBowling(fwMate, ownerFreshProxy, false)
			ballMate.pos = { x = mate.pos.x, y = mate.pos.y + 0.3, z = mate.pos.z }
			ballMate.vel = { x = 0, y = 0, z = -10 }
			ballMate.ticksSinceThrown = graceTicks + 20
			Flyable.step(fwMate, { ownerFreshProxy, mateProxy }, nil, FixedStep.FIXED_DT, nil, 400)
			assertEqual(#fwMate.entries, 1, "ball passes through teammate after grace window")
			assertEqual(mate.itemEffect.effectType, ItemEffectState.EFFECT_NONE, "teammate remains immune")

			-- 4) Enemy (opposite team) is still hit normally
			local enemyProxy = KartSolver.makeFlyableProxy(3, enemy, 3, "best")
			ballMate.pos = { x = enemy.pos.x, y = enemy.pos.y + 0.3, z = enemy.pos.z }
			ballMate.vel = { x = 0, y = 0, z = -10 }
			Flyable.step(fwMate, { ownerFreshProxy, mateProxy, enemyProxy }, nil, FixedStep.FIXED_DT, nil, 410)
			assertEqual(#fwMate.entries, 0, "ball consumed hitting enemy")
			assertEqual(enemy.itemEffect.effectType, ItemEffectState.EFFECT_EXPLOSION, "enemy enters EFFECT_EXPLOSION")
		end,
	},
}

return tests
