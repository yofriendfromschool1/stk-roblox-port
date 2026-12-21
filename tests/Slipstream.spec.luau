--!strict
-- tests/Slipstream.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local FixedStep = require("../src/shared/sim/FixedStep")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local Slipstream = require("../src/shared/sim/Slipstream")
local SlipstreamVfxMath = require("../src/shared/kart/SlipstreamVfxMath")

local DT = FixedStep.FIXED_DT
local FLAT_FLOOR: KartSolver.WorldQuery = {
	raycast = function(origin: KartSolver.Vec3, dir: KartSolver.Vec3, length: number): KartSolver.RayHit?
		if dir.y < -0.5 and origin.y >= 0 and origin.y + dir.y * length <= 0 then
			local t = -origin.y / dir.y
			return {
				distance = t,
				point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
				normal = { x = 0, y = 1, z = 0 },
				materialName = "road.jpg",
			}
		end
		return nil
	end,
}

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f +/- %.6f, got %.6f", label, expected, tol, actual))
	end
end

local function makeMovingKart(pos: KartSolver.Vec3, speed: number, yawRad: number?): KartSolver.KartState
	local profile = KartTuning.buildProfile("medium", "best")
	local s = KartSolver.createState(profile, pos, yawRad or 0)
	local _, _, fwd = Math3D.quatBasis(s.rot)
	s.linVel = Math3D.scale(fwd, speed)
	s.prevPos = Math3D.sub(pos, Math3D.scale(fwd, speed * DT))
	s.speed = speed
	s.isOnGround = true
	s.numWheelsOnGround = 4
	return s
end

local function advanceSyntheticState(s: KartSolver.KartState, dt: number)
	s.prevPos = { x = s.pos.x, y = s.pos.y, z = s.pos.z }
	local _, _, fwd = Math3D.quatBasis(s.rot)
	s.linVel = Math3D.scale(fwd, s.speed)
	s.pos = Math3D.add(s.pos, Math3D.scale(s.linVel, dt))
end

local function makeFlatInput(accel: number, steer: number?): KartSolver.KartInput
	return {
		accel = accel,
		brake = false,
		steer = steer or 0,
		drift = false,
		nitro = false,
		fire = false,
		lookBack = false,
	}
end

return {
	{
		name = "region detection: inner 2x, main 1x, outer/outside/vertical gates",
		fn = function()
			-- At target speed = 20 (= baseSpeed), length = 8 m, width = 4 m.
			-- Main quad rear edge: z = -0.7185 - 8 = -8.7185.
			-- Inner quad: innerFactor = 0.5 * sqrt(1) = 0.5 -> length = 4 m, rear z = -0.7185 - 4 = -4.7185.
			-- Outer quad: rear z = -0.7185 - 8 * 1.1 = -9.5185.
			local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local inInner = makeMovingKart({ x = 0, y = 0.3, z = -3.0 }, 20.0)
			local inMain = makeMovingKart({ x = 0, y = 0.3, z = -6.5 }, 20.0)
			local tooFarBack = makeMovingKart({ x = 0, y = 0.3, z = -11.0 }, 20.0)
			local tooFarSide = makeMovingKart({ x = 3.0, y = 0.3, z = -6.5 }, 20.0)
			local ahead = makeMovingKart({ x = 0, y = 0.3, z = 3.0 }, 20.0)
			local tooHigh = makeMovingKart({ x = 0, y = 5.5, z = -3.0 }, 20.0)
			local tooLow = makeMovingKart({ x = 0, y = -2.5, z = -3.0 }, 20.0) -- beyond -1 m and the slope allowance

			-- Test each follower in isolation against target so followers do not draft each other
			for idx, follower in { inInner, inMain, tooFarBack, tooFarSide, ahead, tooHigh, tooLow } do
				KartSolver.stepSlipstream({
					{ id = 1, state = target },
					{ id = idx + 1, state = follower },
				}, DT, 1)
			end

			assert(inInner.slipstream.mode == "COLLECT" and inInner.slipstream.inInnerQuad, "expected inner quad")
			assertNear(inInner.slipstream.slipstreamTime, 2 * DT, 1e-9, "inner 2x rate")

			assert(inMain.slipstream.mode == "COLLECT" and not inMain.slipstream.inInnerQuad, "expected main quad")
			assertNear(inMain.slipstream.slipstreamTime, DT, 1e-9, "main 1x rate")

			assert(tooFarBack.slipstream.mode == "NONE", "outside rear edge must not collect")
			assert(tooFarSide.slipstream.mode == "NONE", "outside lateral edge must not collect")
			assert(ahead.slipstream.mode == "NONE", "ahead of target must not collect")
			assert(tooHigh.slipstream.mode == "NONE", "above +5m quad limit must not collect")
			assert(tooLow.slipstream.mode == "NONE", "below -1m quad limit must not collect")
		end,
	},
	{
		name = "misalignment: reversing/low forward speed and velocity-bent wake",
		fn = function()
			-- Follower inside wake but reversing/low forward speed (< 6.0 m/s) -> NONE
			local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local reversing = makeMovingKart({ x = 0, y = 0.3, z = -5.0 }, -10.0)
			KartSolver.stepSlipstream({
				{ id = 1, state = target },
				{ id = 2, state = reversing },
			}, DT, 1)
			assert(reversing.slipstream.mode == "NONE", "reversing follower must not collect")

			-- Target heading +Z but sliding diagonally (+X, +Z) so wake bends toward -X behind target.
			local slidingTarget = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local stepDist = 20.0 * DT
			local invSqrt2 = 1.0 / math.sqrt(2.0)
			slidingTarget.prevPos = {
				x = -stepDist * invSqrt2,
				y = 0.3,
				z = -stepDist * invSqrt2,
			}
			-- Follower straight behind target (+Z=0, -6.5) falls outside bent wake;
			-- follower in the bent wake (-X, -Z) collects.
			local straightBehind = makeMovingKart({ x = 0, y = 0.3, z = -6.5 }, 20.0)
			local inBentWake = makeMovingKart({ x = -4.5, y = 0.3, z = -5.5 }, 20.0)

			KartSolver.stepSlipstream({
				{ id = 1, state = slidingTarget },
				{ id = 2, state = straightBehind },
				{ id = 3, state = inBentWake },
			}, DT, 1)

			assert(straightBehind.slipstream.mode == "NONE", "straight-back point must miss velocity-bent wake")
			assert(inBentWake.slipstream.mode == "COLLECT", "point inside velocity-bent wake must collect")
		end,
	},
	{
		name = "speed and controller gates (min speed, quad min speed, disableSlipstream, ghost/animation)",
		fn = function()
			local fastTarget = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local slowCollector = makeMovingKart({ x = 0, y = 0.3, z = -5.0 }, 5.9)
			local easyAI = makeMovingKart({ x = 0, y = 0.3, z = -5.0 }, 20.0)
			KartSolver.stepSlipstream({
				{ id = 1, state = fastTarget },
				{ id = 2, state = slowCollector },
				{ id = 3, state = easyAI, disableSlipstream = true },
			}, DT, 1)
			assert(slowCollector.slipstream.mode == "NONE", "collector < 6.0 m/s must not collect")
			assert(easyAI.slipstream.mode == "NONE", "disableSlipstream must block collection")

			local slowTarget = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 7.9)
			local fastFollower = makeMovingKart({ x = 0, y = 0.3, z = -5.0 }, 20.0)
			local ghostTarget = makeMovingKart({ x = 10, y = 0.3, z = 0 }, 20.0)
			local followerBehindGhost = makeMovingKart({ x = 10, y = 0.3, z = -5.0 }, 20.0)
			local elimTarget = makeMovingKart({ x = 20, y = 0.3, z = 0 }, 20.0)
			local followerBehindElim = makeMovingKart({ x = 20, y = 0.3, z = -5.0 }, 20.0)

			KartSolver.stepSlipstream({
				{ id = 10, state = slowTarget },
				{ id = 11, state = fastFollower },
				{ id = 12, state = ghostTarget, isGhost = true },
				{ id = 13, state = followerBehindGhost },
				{ id = 14, state = elimTarget, isEliminated = true },
				{ id = 15, state = followerBehindElim },
			}, DT, 1)

			assert(fastFollower.slipstream.mode == "NONE", "target < 8.0 m/s must be skipped")
			assert(followerBehindGhost.slipstream.mode == "NONE", "ghost target must be skipped")
			assert(followerBehindElim.slipstream.mode == "NONE", "eliminated target must be skipped")
		end,
	},
	{
		name = "boost timing, magnitude (+3 m/s, +300 N), linear fade-out, outer decay, and stacking",
		fn = function()
			-- Medium profile: durationFactor = 0.8, fadeOutTime = 2.0 s (240 ticks).
			local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local follower = makeMovingKart({ x = 0, y = 0.3, z = -6.0 }, 20.0)
			local participants: { KartSolver.SlipstreamParticipant } = {
				{ id = 1, state = target },
				{ id = 2, state = follower },
			}

			-- Collect for 2.0 s (< 2.5 s minCollectTime) -> exiting must NOT trigger boost.
			for tick = 1, 240 do
				advanceSyntheticState(target, DT)
				advanceSyntheticState(follower, DT)
				KartSolver.stepSlipstream(participants, DT, tick)
			end
			assert(not Slipstream.isReady(follower.slipstream, follower.profile.slipstream), "2.0s < 2.5s not ready")
			follower.pos.x = 10.0 -- pull out
			KartSolver.stepSlipstream(participants, DT, 241)
			assert(not follower.slipstream.bonusActive, "must not boost before minCollectTime")

			-- Reset and collect for 3.0 s (360 ticks) in main quad (> 2.5 s).
			follower = makeMovingKart({ x = 0, y = 0.3, z = -6.0 }, 20.0)
			target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			participants = {
				{ id = 1, state = target },
				{ id = 2, state = follower },
			}
			for tick = 1, 360 do
				advanceSyntheticState(target, DT)
				advanceSyntheticState(follower, DT)
				KartSolver.stepSlipstream(participants, DT, tick)
			end
			assertNear(follower.slipstream.slipstreamTime, 3.0, 1e-6, "3.0s collected")
			assert(Slipstream.isReady(follower.slipstream, follower.profile.slipstream), "ready > 2.5s")
			assert(not follower.slipstream.bonusActive, "boost must NOT activate while still inside wake")

			-- Exit wake on tick 361: bonusTime = 3.0 * 0.8 = 2.4 s = 288 ticks.
			local preExitSpeed = follower.speed
			advanceSyntheticState(target, DT)
			follower.prevPos = { x = follower.pos.x, y = follower.pos.y, z = follower.pos.z }
			follower.pos = { x = follower.pos.x + 8.0, y = follower.pos.y, z = follower.pos.z + 20.0 * DT }
			-- OpenKart exit grace: the first exitGraceTicks misses must not fire the boost or drop the target.
			local graceTicks = KartTuning.slipstream.exitGraceTicks
			local triggered = 0
			local lastTick = 361
			for i = 0, graceTicks - 1 do
				lastTick = 361 + i
				if i > 0 then
					advanceSyntheticState(target, DT)
					advanceSyntheticState(follower, DT)
				end
				triggered = KartSolver.stepSlipstream(participants, DT, lastTick)
				assert(triggered == 0 and not follower.slipstream.bonusActive, "no boost inside the exit grace")
				assert(follower.slipstream.currentTargetId == 1, "target kept inside the exit grace")
			end
			advanceSyntheticState(target, DT)
			advanceSyntheticState(follower, DT)
			lastTick += 1
			triggered = KartSolver.stepSlipstream(participants, DT, lastTick)
			assert(triggered == 1, "expected 1 boost trigger on wake exit")
			assert(follower.slipstream.bonusActive, "bonusActive on exit")
			assertNear(follower.speed, preExitSpeed + 3.0, 1e-6, "instant +3.0 m/s speed kick")

			local ssInc = follower.maxSpeedState.increases["SLIPSTREAM"]
			assert(ssInc.active, "SLIPSTREAM MaxSpeed entry active")
			assertNear(ssInc.maxAddSpeed, 3.0, 1e-6, "maxAddSpeed")
			assertNear(ssInc.engineForce, 300.0, 1e-6, "addPower")
			local expectedDurTicks = FixedStep.timeToTicks(follower.slipstream.bonusTime)
			assert(ssInc.durationTicks == expectedDurTicks, "durationTicks matches bonusTime")
			-- 3.0 s collected, minus the upstream 3 x dt outside decay for each grace tick, times durationFactor 0.8.
			local expectedBonusSec = (3.0 - graceTicks * 3 * DT) * 0.8
			assertNear(follower.slipstream.bonusTime, expectedBonusSec, 2 * DT, "bonusTime = decayed credit * 0.8")
			assert(math.abs(ssInc.durationTicks - expectedBonusSec * 120) <= 2, "durationTicks ~ bonusTime")
			assert(ssInc.fadeOutTicks == 240, "fadeOutTicks == 240")
			assertNear(follower.maxSpeedState.additionalEngineForce, 300.0, 1e-6, "additionalEngineForce during hold")
			assertNear(follower.maxSpeedState.currentMaxSpeed, follower.profile.maxSpeed + 3.0, 1e-6, "maxSpeed +3")

			-- Step (expectedDurTicks - 1) ticks -> still 1 tick left in hold; then 1 tick -> durationTicks == 0 (fade starts).
			MaxSpeed.update(follower.maxSpeedState, expectedDurTicks - 1, true)
			assert(ssInc.durationTicks == 1, "expected 1 hold tick remaining")
			assertNear(follower.maxSpeedState.additionalEngineForce, 300.0, 1e-6, "engineForce still active at dur=1")
			MaxSpeed.update(follower.maxSpeedState, 1, true)
			assert(ssInc.durationTicks == 0, "expected dur=0 at fade start")
			assertNear(follower.maxSpeedState.additionalEngineForce, 0.0, 1e-6, "engineForce drops to 0 on fade")
			assertNear(ssInc.currentSpeedup, 3.0, 1e-6, "speedup starts at 3.0 at fade start")

			-- Halfway through 240-tick fade-out: 120 ticks -> ~1.5 m/s.
			MaxSpeed.update(follower.maxSpeedState, 120, true)
			assertNear(ssInc.currentSpeedup, 1.5, 1e-6, "linear fade midpoint")

			-- Exact expiry: 120 ticks hits -240 (still active=true, ratio=1 -> 0); +1 tick (< -240) deactivates.
			MaxSpeed.update(follower.maxSpeedState, 121, true)
			assert(not ssInc.active, "SLIPSTREAM entry expired after fadeOutTicks")
			assertNear(ssInc.currentSpeedup, 0.0, 1e-6, "speedup 0 after expiry")
			assertNear(
				follower.maxSpeedState.currentMaxSpeed,
				follower.profile.maxSpeed,
				1e-6,
				"base maxSpeed restored"
			)
		end,
	},
	{
		name = "outer quad decays at 1x vs 3x outside, and maxCollectTime clamps at 8.0s",
		fn = function()
			-- At speed=20: main rear z = -8.7185, outer rear z = -9.5185.
			local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local follower = makeMovingKart({ x = 0, y = 0.3, z = -6.0 }, 20.0)
			local participants: { KartSolver.SlipstreamParticipant } = {
				{ id = 1, state = target },
				{ id = 2, state = follower },
			}

			-- Collect 10s in inner quad -> clamped to 8.0 s.
			follower.pos.z = -3.0
			for tick = 1, 1200 do
				advanceSyntheticState(target, DT)
				advanceSyntheticState(follower, DT)
				KartSolver.stepSlipstream(participants, DT, tick)
			end
			assertNear(follower.slipstream.slipstreamTime, 8.0, 1e-6, "clamped at maxCollectTime=8.0s")

			-- Move to outer quad (z = target.pos.z - 9.1): decays at 1*dt.
			-- Note: since slipstreamTime > 2.5 and currentTargetId changed to nil, reset bonus first or test decay < 2.5s.
			follower.slipstream.chargeTicks = 240
			follower.slipstream.slipstreamTime = 2.0
			follower.slipstream.mode = "COLLECT"
			follower.slipstream.currentTargetId = 1
			follower.pos.z = target.pos.z - 9.1
			follower.prevPos = { x = follower.pos.x, y = follower.pos.y, z = follower.pos.z - 20.0 * DT }
			KartSolver.stepSlipstream(participants, DT, 1201)
			assert(follower.slipstream.inOuterQuad, "expected outer quad")
			assertNear(follower.slipstream.slipstreamTime, 2.0 - DT, 1e-6, "outer quad decays at 1*dt")

			-- Move completely outside (z = target.pos.z - 20): decays at 3*dt.
			follower.pos.z = target.pos.z - 20.0
			follower.prevPos = { x = follower.pos.x, y = follower.pos.y, z = follower.pos.z - 20.0 * DT }
			KartSolver.stepSlipstream(participants, DT, 1202)
			assertNear(follower.slipstream.slipstreamTime, 2.0 - 4 * DT, 1e-6, "outside decays at 3*dt")
		end,
	},
	{
		name = "bit-identical capture/restore/replay across NetState and GreyboxProtocol snapshot",
		fn = function()
			local prof = KartTuning.buildProfile("medium", "best")
			local lead = KartSolver.createState(prof, { x = 0, y = 0.30, z = 0 }, 0)
			local chase = KartSolver.createState(prof, { x = 0, y = 0.30, z = -5.0 }, 0)

			-- Accelerate both karts together so chase collects inside lead's wake.
			for tick = 1, 420 do
				KartSolver.step(lead, makeFlatInput(1.0, 0), FLAT_FLOOR, DT)
				KartSolver.step(chase, makeFlatInput(1.0, 0), FLAT_FLOOR, DT)
				KartSolver.stepSlipstream({
					{ id = -1, state = lead },
					{ id = 100, state = chase },
				}, DT, tick)
			end
			assert(chase.slipstream.mode == "COLLECT", "expected active collection before capture")

			-- Capture chase via NetState + GreyboxProtocol buffer round-trip.
			local leadSnap = KartSolver.captureNetState(lead, nil, nil)
			local chaseSnap = KartSolver.captureNetState(chase, nil, nil)
			local buf, _ = GreyboxProtocol.packSnapshot(420, 420, 0, chaseSnap, "", nil, 3.5)
			local pkt = GreyboxProtocol.unpackSnapshot(buf, nil)
			assert(pkt ~= nil, "unpackSnapshot failed")

			local leadClone = KartSolver.createState(prof)
			local chaseClone = KartSolver.createState(prof)
			KartSolver.applyNetState(leadClone, leadSnap, nil, nil)
			KartSolver.applyNetState(chaseClone, (pkt :: GreyboxProtocol.TelemetryPacket).netState, nil, nil)

			-- Replay 360 ticks including steering out of wake -> boost trigger -> partial fade.
			for tick = 421, 780 do
				local steer = if tick >= 460 and tick <= 500 then 0.5 else 0.0
				KartSolver.step(lead, makeFlatInput(1.0, 0), FLAT_FLOOR, DT)
				KartSolver.step(chase, makeFlatInput(1.0, steer), FLAT_FLOOR, DT)
				KartSolver.stepSlipstream({
					{ id = -1, state = lead },
					{ id = 100, state = chase },
				}, DT, tick)

				KartSolver.step(leadClone, makeFlatInput(1.0, 0), FLAT_FLOOR, DT)
				KartSolver.step(chaseClone, makeFlatInput(1.0, steer), FLAT_FLOOR, DT)
				KartSolver.stepSlipstream({
					{ id = -1, state = leadClone },
					{ id = 100, state = chaseClone },
				}, DT, tick)
			end

			assert(chase.pos.x == chaseClone.pos.x, "pos.x mismatch")
			assert(chase.pos.y == chaseClone.pos.y, "pos.y mismatch")
			assert(chase.pos.z == chaseClone.pos.z, "pos.z mismatch")
			assert(chase.linVel.x == chaseClone.linVel.x, "linVel.x mismatch")
			assert(chase.linVel.z == chaseClone.linVel.z, "linVel.z mismatch")
			assert(chase.speed == chaseClone.speed, "speed mismatch")
			assert(chase.slipstream.chargeTicks == chaseClone.slipstream.chargeTicks, "chargeTicks mismatch")
			assert(chase.slipstream.inZone == chaseClone.slipstream.inZone, "inZone mismatch")
			assert(chase.slipstream.slipstreamTime == chaseClone.slipstream.slipstreamTime, "slipstreamTime mismatch")
			assert(chase.slipstream.bonusTime == chaseClone.slipstream.bonusTime, "bonusTime mismatch")
			assert(
				chase.maxSpeedState.increases["SLIPSTREAM"].currentSpeedup
					== chaseClone.maxSpeedState.increases["SLIPSTREAM"].currentSpeedup,
				"SLIPSTREAM speedup mismatch"
			)
		end,
	},
	{
		name = "pair-order independence across all 3-kart input permutations (including id -1)",
		fn = function()
			local perms = {
				{ 1, 2, 3 },
				{ 1, 3, 2 },
				{ 2, 1, 3 },
				{ 2, 3, 1 },
				{ 3, 1, 2 },
				{ 3, 2, 1 },
			}
			local refResults: { { speed: number, time: number, targetId: number? } } = {}

			for pIdx, perm in perms do
				local k1 = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
				local k2 = makeMovingKart({ x = 0, y = 0.3, z = -3.0 }, 20.0)
				local k3 = makeMovingKart({ x = 0, y = 0.3, z = -6.5 }, 20.0)
				local baseList: { KartSolver.SlipstreamParticipant } = {
					{ id = -1, state = k1 },
					{ id = 10, state = k2 },
					{ id = 20, state = k3 },
				}
				local ordered: { KartSolver.SlipstreamParticipant } = {
					baseList[perm[1]],
					baseList[perm[2]],
					baseList[perm[3]],
				}

				for tick = 1, 120 do
					advanceSyntheticState(k1, DT)
					advanceSyntheticState(k2, DT)
					advanceSyntheticState(k3, DT)
					KartSolver.stepSlipstream(ordered, DT, tick)
				end

				local snap = {
					{ speed = k1.speed, time = k1.slipstream.slipstreamTime, targetId = k1.slipstream.currentTargetId },
					{ speed = k2.speed, time = k2.slipstream.slipstreamTime, targetId = k2.slipstream.currentTargetId },
					{ speed = k3.speed, time = k3.slipstream.slipstreamTime, targetId = k3.slipstream.currentTargetId },
				}
				if pIdx == 1 then
					refResults = snap
				else
					for k = 1, 3 do
						assert(snap[k].speed == refResults[k].speed, "perm speed mismatch")
						assert(snap[k].time == refResults[k].time, "perm time mismatch")
						assert(snap[k].targetId == refResults[k].targetId, "perm targetId mismatch")
					end
				end
			end
		end,
	},
	{
		name = "SlipstreamVfxMath stages: NONE -> CHARGING -> READY -> BONUS (speed > 2) -> NONE",
		fn = function()
			local function eval(inZone: boolean, time: number, bonus: number, speed: number, hasTarget: boolean?)
				return SlipstreamVfxMath.evaluate({
					inZone = inZone,
					slipstreamTime = time,
					bonusTime = bonus,
					speed = speed,
					minCollectTime = 2.5,
					maxCollectTime = 8.0,
					targetPosition = if hasTarget == false then nil else { x = 0, y = 0, z = -8 },
				})
			end
			local idle = eval(false, 0, 0, 20)
			assert(idle.stage == "NONE" and not idle.stream.visible and not idle.bonus.visible, "idle")

			local early = eval(true, 0.5, 0, 20)
			assert(early.stage == "CHARGING" and early.stream.visible, "charging")
			assert(early.stream.texture == "slipstream_rot.png", "charging uses slipstream.png")
			assertNear(early.stream.alpha, 0.5, 1e-9, "alpha follows time")

			local one = eval(true, 1.0, 0, 20)
			assertNear(one.stream.alpha, 1.0, 1e-9, "alpha at 1 s")
			assertNear(one.stream.uvSpeed, 0.5, 1e-9, "uv speed t/2")

			local justBefore = eval(true, 2.49, 0, 20)
			assert(justBefore.stage == "CHARGING", "still charging below min-collect")
			local ready = eval(true, 2.5, 0, 20)
			assert(ready.stage == "READY" and ready.stream.texture == "slipstream2_rot.png", "ready texture")
			assertNear(ready.stream.alpha, 1.0, 1e-9, "alpha clamps at 1")
			assertNear(eval(true, 8, 0, 20).stream.uvSpeed, 4.0, 1e-9, "uv speed at max collect")
			assertNear(eval(true, 10, 0, 20).stream.uvSpeed, 4.0, 1e-9, "uv speed caps at max collect")

			local boost = eval(false, 0, 3.0, 20)
			assert(boost.stage == "BONUS" and boost.bonus.visible and not boost.stream.visible, "bonus only")
			assert(boost.bonus.texture == "slipstream_bonus_rot.png", "bonus texture")
			assertNear(boost.bonus.alpha, 1.0, 1e-9, "bonus alpha clamps")
			assertNear(boost.bonus.uvSpeed, 3.0, 1e-9, "bonus uv speed 1 + t / 1.5")
			assertNear(eval(false, 0, 0.25, 20).bonus.alpha, 0.25, 1e-9, "bonus fades with its time")
			assert(not eval(false, 0, 3.0, 2.0).bonus.visible, "bonus needs speed > 2")

			-- A new wake can charge while the previous bonus is still running
			local both = eval(true, 1.0, 2.0, 20)
			assert(both.stream.visible and both.bonus.visible, "funnel and bonus are independent")

			assert(not eval(true, 1.0, 0, 20, false).stream.visible, "no target, no funnel")
			assert(not eval(false, 1.0, 0, 20).stream.visible, "leaving the zone hides the funnel at once")
			local cleared = SlipstreamVfxMath.evaluate(nil)
			assert(cleared.stage == "NONE" and not cleared.stream.visible and not cleared.bonus.visible, "reset")
		end,
	},
	{
		name = "SlipstreamVfxMath funnel geometry: 14 strips from 0.25|d| to 1.25|d| with a bottom gap",
		fn = function()
			local me = { x = 0, y = 0, z = 0 }
			local target = { x = 0, y = 0, z = -16 }
			local strips = SlipstreamVfxMath.funnelStrips(me, target)
			assert(#strips == 14, "14 of 15 segments are drawn")
			local inset = math.cos(math.pi / 15)
			for _, s in strips do
				assertNear(s.p0.z, -4, 1e-9, "wide end at 0.25 |d|")
				assertNear(s.p1.z, -20, 1e-9, "narrow end at 1.25 |d|")
				local r0 = math.sqrt(s.p0.x ^ 2 + (s.p0.y - 0.2) ^ 2)
				local r1 = math.sqrt(s.p1.x ^ 2 + (s.p1.y - 0.2) ^ 2)
				assertNear(r0, 1.5 * inset, 1e-9, "first ring radius")
				assertNear(r1, 0.5 * inset, 1e-9, "last ring radius")
				assertNear((r0 + r1) / 2, 1.0 * inset, 1e-9, "linear taper passes through the middle ring")
				assertNear(s.width0, 2 * 1.5 * math.sin(math.pi / 15), 1e-9, "wide chord")
				assertNear(s.width1, 2 * 0.5 * math.sin(math.pi / 15), 1e-9, "narrow chord")
				local axis = Math3D.sub(s.p1, s.p0)
				assertNear(Math3D.dot(axis, s.tangent), 0, 1e-9, "width axis is perpendicular to the strip")
				assertNear(Math3D.len(s.tangent), 1, 1e-9, "unit tangent")
				assert((s.p0.y - 0.2) / r0 > -0.999, "no strip is centred on the open bottom segment")
			end
			-- theta = 0 is the bottom; the first strip centre is at 12 degrees, the last at 324 degrees
			assertNear(strips[1].p0.x, 1.5 * inset * math.sin(math.rad(12)), 1e-9, "first strip angle")
			assertNear(strips[14].p0.x, 1.5 * inset * math.sin(math.rad(324)), 1e-9, "last strip angle")

			local bonus = SlipstreamVfxMath.bonusFunnelStrips(me, { x = 3, y = 0, z = 0 })
			assert(#bonus == 14, "bonus strips")
			for _, s in bonus do
				assertNear(s.p0.x, 0.4, 1e-9, "bonus starts 0.4 ahead along travel")
				assertNear(s.p1.x, 1.2, 1e-9, "bonus ends 1.2 ahead, unscaled")
				assertNear(math.sqrt(s.p0.z ^ 2 + (s.p0.y - 0.2) ^ 2), 0.9 * inset, 1e-9, "bonus wide radius")
				assertNear(math.sqrt(s.p1.z ^ 2 + (s.p1.y - 0.2) ^ 2), 0.3 * inset, 1e-9, "bonus narrow radius")
			end
		end,
	},
	{
		name = "SlipstreamVfxMath scroll integration is frame-rate independent",
		fn = function()
			local function run(fps: number): number
				local offset = 0.0
				for _ = 1, fps * 3 do
					offset = SlipstreamVfxMath.advanceScroll(offset, 1.7, 1 / fps)
				end
				return offset
			end
			assertNear(run(60), run(540), 1e-9, "same offset at 60 and 540 FPS")
			assertNear(run(60), (1.7 * 3) % 1, 1e-9, "offset = speed * time mod 1")
		end,
	},
	{
		name = "SlipstreamVfxMath remote inference: zone from rising time, target = nearest kart ahead in reach",
		fn = function()
			assert(SlipstreamVfxMath.inferInZone(0, 0.1, false), "rising")
			assert(SlipstreamVfxMath.inferInZone(0.1, 0.1, true), "unchanged between snapshots keeps state")
			assert(not SlipstreamVfxMath.inferInZone(0.1, 0.1, false), "unchanged keeps outside")
			assert(not SlipstreamVfxMath.inferInZone(1.0, 0.9, true), "decaying means outside")
			assert(not SlipstreamVfxMath.inferInZone(3.0, 0, true), "zero means outside")

			local function kart(id: number, x: number, z: number, speed: number)
				return { id = id, position = { x = x, y = 0, z = z }, speed = speed }
			end
			local forward = { x = 0, y = 0, z = -1 }
			local me = { x = 0, y = 0, z = 0 }
			local karts = { kart(1, 0, 0, 20), kart(2, 0, -9, 20), kart(3, 0.5, -5, 20), kart(4, 0, 6, 20) }
			assert(SlipstreamVfxMath.pickVisualTarget(me, forward, 1, karts) == 3, "nearest kart ahead")
			assert(SlipstreamVfxMath.pickVisualTarget(me, forward, 1, { kart(4, 0, 6, 20) }) == nil, "behind")
			assert(SlipstreamVfxMath.pickVisualTarget(me, forward, 1, { kart(5, 6, -3, 20) }) == nil, "beside")
			assert(SlipstreamVfxMath.pickVisualTarget(me, forward, 1, { kart(6, 0, -30, 20) }) == nil, "too far")
			assert(SlipstreamVfxMath.pickVisualTarget(me, forward, 1, { kart(7, 0, -9, 2) }) == nil, "slow wake")
		end,
	},
	{
		name = "RemoteKartState slipstreamTime/BonusTime round-trip via GreyboxProtocol + 2/20-kart bench",
		fn = function()
			local prof = KartTuning.buildProfile("medium", "best")
			local s = KartSolver.createState(prof, { x = 0, y = 0.3, z = 0 }, 0)
			local ns = KartSolver.captureNetState(s, nil, nil)
			local remotes: { GreyboxProtocol.RemoteKartState } = {
				{
					id = "Dummy_1",
					pos = { 1, 0.3, 2 },
					rot = { 1, 0, 0, 0 },
					linVel = { 0, 0, 16 },
					speed = 16,
					steer = 0,
					attachmentType = 0,
					plungerFaceTicks = 0,
					timedImpulseTicks = 0,
					isSquashed = false,
					rank = 1,
					lap = 0,
					trackNodeIdx = 1,
					slipstreamTime = 3.2,
					slipstreamBonusTime = 1.6,
				},
			}
			local buf, _ = GreyboxProtocol.packSnapshot(10, 10, 0, ns, "", remotes, 1.0)
			local pkt = GreyboxProtocol.unpackSnapshot(buf, nil)
			assert(pkt ~= nil and pkt.remoteKarts ~= nil and #pkt.remoteKarts == 1, "expected remoteKart")
			local rk = (pkt.remoteKarts :: { GreyboxProtocol.RemoteKartState })[1]
			assertNear(rk.slipstreamTime or 0, 3.2, 0.04, "remote slipstreamTime quantized round-trip")
			assertNear(rk.slipstreamBonusTime or 0, 1.6, 0.04, "remote slipstreamBonusTime quantized round-trip")

			local function benchKarts(count: number, iters: number): number
				local parts: { KartSolver.SlipstreamParticipant } = {}
				for i = 1, count do
					local ks = makeMovingKart({ x = 0, y = 0.3, z = -i * 3.5 }, 20.0)
					table.insert(parts, { id = i, state = ks })
				end
				local t0 = os.clock()
				for tick = 1, iters do
					for _, p in parts do
						advanceSyntheticState(p.state, DT)
						SlipstreamVfxMath.evaluate({
							inZone = p.state.slipstream.inZone,
							slipstreamTime = p.state.slipstream.slipstreamTime,
							bonusTime = p.state.slipstream.bonusTime,
							speed = p.state.speed,
							minCollectTime = p.state.profile.slipstream.minCollectTime,
							maxCollectTime = p.state.profile.slipstream.maxCollectTime,
							targetPosition = p.state.pos,
						})
					end
					KartSolver.stepSlipstream(parts, DT, tick)
				end
				return (os.clock() - t0) * 1e6 / iters
			end
			local us2 = benchKarts(2, 500)
			local us20 = benchKarts(20, 200)
			print(string.format("[Slipstream Bench] 2-kart=%.1f us/tick | 20-kart=%.1f us/tick", us2, us20))
			assert(us20 < 2000, "20-kart slipstream+VFX math must stay well under 2ms/tick")
		end,
	},
	{
		name = "STK 1.5 constants: per-class wake length, min-collect/max-collect, add-power, fade-out, durationFactor",
		fn = function()
			-- data/kart_characteristics.xml:L341-L343 base, L376/L389/L401 class multipliers.
			local classes = { "light", "medium", "heavy" }
			local lengthMult = { light = 0.9, medium = 1.0, heavy = 1.1 }
			local durationMult = { light = 1.0, medium = 0.8, heavy = 0.6 }
			for _, cls in classes do
				local sp = KartTuning.buildProfile(cls :: any, "best").slipstream
				assertNear(sp.length, 8.0 * lengthMult[cls], 1e-9, cls .. " wake length")
				assertNear(sp.width, 4.0, 1e-9, cls .. " wake width")
				assertNear(sp.baseSpeed, 20.0, 1e-9, cls .. " base speed")
				assertNear(sp.innerFactor, 0.5, 1e-9, cls .. " inner factor")
				assertNear(sp.minCollectTime, 2.5, 1e-9, cls .. " min collect")
				assertNear(sp.maxCollectTime, 8.0, 1e-9, cls .. " max collect")
				assertNear(sp.addPower, 300.0, 1e-9, cls .. " add power")
				assertNear(sp.minSpeed, 8.0, 1e-9, cls .. " min speed")
				assertNear(sp.maxSpeedIncrease, 3.0, 1e-9, cls .. " max speed increase")
				assertNear(sp.durationFactor, durationMult[cls], 1e-9, cls .. " duration factor")
				assertNear(sp.fadeOutTime, 2.0, 1e-9, cls .. " fade-out")
			end
		end,
	},
	{
		name = "native max range: a steady chase collects at the native wake edge and not beyond (heavy target, 25 m/s)",
		fn = function()
			-- Heavy target: length 8 * 1.1 = 8.8 m at base speed; at 25 m/s the quad is 11 m long behind the
			-- kart rear (slip_stream.cpp:L760-L777), so a follower centred within 11 + kl/2 collects.
			local function chase(gap: number): (boolean, number)
				local prof = KartTuning.buildProfile("heavy", "best")
				local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 25.0)
				target.profile = prof
				local follower = makeMovingKart({ x = 0, y = 0.3, z = -gap }, 25.0)
				local parts: { KartSolver.SlipstreamParticipant } = {
					{ id = 1, state = target },
					{ id = 2, state = follower },
				}
				for tick = 1, 60 do
					advanceSyntheticState(target, DT)
					advanceSyntheticState(follower, DT)
					KartSolver.stepSlipstream(parts, DT, tick)
				end
				return follower.slipstream.inZone, follower.slipstream.slipstreamTime
			end
			local halfKart = 0.5 * KartTuning.buildProfile("heavy", "best").length
			local reach = 8.8 * 25.0 / 20.0 + halfKart
			local inside, t = chase(reach - 0.3)
			assert(inside and t > 0.4, string.format("must collect %.2f m behind the target centre", reach - 0.3))
			local outside = chase(reach + 0.6)
			assert(not outside, "must not collect past the quad rear edge")
		end,
	},
	{
		name = "exit grace: a brief miss keeps target and credit, a sustained exit still fires the boost",
		fn = function()
			local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local follower = makeMovingKart({ x = 0, y = 0.3, z = -6.0 }, 20.0)
			local parts: { KartSolver.SlipstreamParticipant } = {
				{ id = 1, state = target },
				{ id = 2, state = follower },
			}
			local tick = 0
			local function step()
				tick += 1
				advanceSyntheticState(target, DT)
				advanceSyntheticState(follower, DT)
				return KartSolver.stepSlipstream(parts, DT, tick)
			end
			for _ = 1, 360 do
				step() -- 3.0 s collected, ready
			end
			assert(Slipstream.isReady(follower.slipstream, follower.profile.slipstream), "ready")

			-- Three ticks of lateral jitter out of the wake, then back in: no boost, target kept.
			follower.pos.x = 9.0
			for _ = 1, 3 do
				assert(step() == 0, "no boost during a brief miss")
				assert(follower.slipstream.currentTargetId == 1, "target kept")
			end
			follower.pos.x = 0.0
			assert(step() == 0 and follower.slipstream.inZone, "back in the wake")
			assertNear(
				follower.slipstream.slipstreamTime,
				3.0 - 3 * 3 * DT + DT,
				1e-6,
				"only the upstream decay was lost"
			)
			assert(follower.slipstream.graceTicks == 0, "grace counter resets on re-entry")

			-- Sustained exit: after exitGraceTicks misses the boost fires on the next tick.
			follower.pos.x = 9.0
			local fired = 0
			for i = 1, KartTuning.slipstream.exitGraceTicks + 1 do
				fired = step()
				if i <= KartTuning.slipstream.exitGraceTicks then
					assert(fired == 0, "still inside grace on miss " .. i)
				end
			end
			assert(fired == 1 and follower.slipstream.bonusActive, "boost fires once the grace is spent")
		end,
	},
	{
		name = "slope allowance: crest/dip below the target plane still drafts on the ground, not airborne",
		fn = function()
			local function collects(y: number, grounded: boolean): boolean
				local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
				local follower = makeMovingKart({ x = 0, y = y, z = -6.0 }, 20.0)
				follower.isOnGround = grounded
				KartSolver.stepSlipstream({
					{ id = 1, state = target },
					{ id = 2, state = follower },
				}, DT, 1)
				return follower.slipstream.mode == "COLLECT"
			end
			-- At 6 m behind: allowance = min(2, 0.25 * 6) = 1.5 -> limit -2.5 m on the ground.
			assert(collects(-1.4, true), "-1.4 m below the plane on the ground drafts")
			assert(not collects(-1.4, false), "airborne follower keeps the upstream -1 m bound")
			assert(not collects(-2.9, true), "allowance is capped")
			assert(collects(0.3, true), "flat case unchanged")
		end,
	},
	{
		name = "stale credit survives the low-speed gate exactly like upstream (mode cleared only)",
		fn = function()
			local target = makeMovingKart({ x = 0, y = 0.3, z = 0 }, 20.0)
			local follower = makeMovingKart({ x = 0, y = 0.3, z = -6.0 }, 20.0)
			local parts: { KartSolver.SlipstreamParticipant } = {
				{ id = 1, state = target },
				{ id = 2, state = follower },
			}
			for tick = 1, 100 do
				advanceSyntheticState(target, DT)
				advanceSyntheticState(follower, DT)
				KartSolver.stepSlipstream(parts, DT, tick)
			end
			local before = follower.slipstream.slipstreamTime
			follower.speed = 3.0 -- below minSpeed - 2
			KartSolver.stepSlipstream(parts, DT, 101)
			assert(follower.slipstream.mode == "NONE", "mode cleared")
			assertNear(
				follower.slipstream.slipstreamTime,
				before,
				1e-12,
				"collected time kept (slip_stream.cpp:L896-L912)"
			)
		end,
	},
	{
		name = "visual target ignores slow wakes (target min-speed gate, slip_stream.cpp:L957)",
		fn = function()
			local function kart(id: number, z: number, speed: number)
				return { id = id, position = { x = 0, y = 0, z = z }, speed = speed }
			end
			local forward = { x = 0, y = 0, z = -1 }
			local me = { x = 0, y = 0, z = 0 }
			assert(SlipstreamVfxMath.pickVisualTarget(me, forward, 1, { kart(2, -2.5, 7.0) }) == nil, "7 m/s < 8 m/s")
			assert(SlipstreamVfxMath.pickVisualTarget(me, forward, 1, { kart(2, -2.5, 8.5) }) == 2, "8.5 m/s drafts")
		end,
	},
}
