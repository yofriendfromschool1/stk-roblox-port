--!strict
-- tests/AirborneDriftNitro.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Airborne drift sound, drift release and nitro against STK 1.5:
--   * kart.cpp:L2636-L2646: the skid sound plays in SKID_ACCUMULATE_* unless Skidding::isJumping() (the start-of-drift
--     hop, skidding.hpp:L150); wheels on the ground are never checked;
--   * skidding.cpp:L536-L571: releasing a charged drift calls MaxSpeed::instantSpeedIncrease with no ground check;
--   * kart.cpp:L2244-L2302: nitro drains the reserve while min_nitro_ticks > 0, but only raises the max speed when
--     isOnGround() (L2268); race_gui.cpp:L882 lights the gauge on control || isOnMinNitroTime.

local BoostBars = require("../src/shared/hud/BoostBars")
local FixedStep = require("../src/shared/sim/FixedStep")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local Nitro = require("../src/shared/kart/Nitro")
local SfxCatalog = require("../src/shared/audio/SfxCatalog")
local SfxEvents = require("../src/shared/audio/SfxEvents")
local KartAudioProfile = require("../src/shared/audio/KartAudioProfile")

local function assertEqual(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end

local function assertNear(actual: number, expected: number, eps: number, label: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.4f +/- %.4f, got %.4f", label, expected, eps, actual), 2)
	end
end

local DT = FixedStep.FIXED_DT

local flat: KartSolver.WorldQuery = {
	raycast = function(origin: any, dir: any, length: number): any
		if math.abs(dir.y) < 1e-9 then
			return nil
		end
		local t = -origin.y / dir.y
		if t >= 0 and t <= length then
			return {
				distance = t,
				point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
				normal = { x = 0, y = 1, z = 0 },
			}
		end
		return nil
	end,
}
local air: KartSolver.WorldQuery = {
	raycast = function(): any
		return nil
	end,
}

local function snap(overrides: { [string]: any }): SfxEvents.KartAudioSnapshot
	local s: any = {
		speedMps = 20.0,
		maxSpeedMps = 23.0,
		isOnGround = true,
		skidState = "SKID_NONE",
		nitroActive = false,
		nitroEnergy = 0.0,
		nitroMax = 20.0,
		heldPowerup = 0,
		heldPowerupCount = 0,
		attachmentType = 0,
		itemEffectType = ItemEffectState.EFFECT_NONE,
		plungerFaceTicks = 0,
		bounceBackTicks = 0,
	}
	for k, v in overrides do
		s[k] = v
	end
	return s
end

local function driftInput(): KartSolver.KartInput
	return { accel = 1, brake = false, steer = 0.5, drift = true, skidControl = "RIGHT", instantSteer = true }
end

local function releaseInput(): KartSolver.KartInput
	return { accel = 1, brake = false, steer = 0.0, drift = false, skidControl = "NONE", instantSteer = true }
end

-- Charges a drift on the ground for `groundTicks`, then flies on for `airTicks`; returns the kart still airborne.
local function chargeThenFly(groundTicks: number, airTicks: number): KartSolver.KartState
	local profile = KartTuning.buildProfile("medium", "best")
	local state = KartSolver.createState(profile, { x = 0, y = 0.291, z = 0 }, 0)
	state.linVel = { x = 0, y = 0, z = 22.0 }
	state.speed = 22.0
	for _ = 1, groundTicks do
		KartSolver.step(state, driftInput(), flat, DT)
	end
	state.linVel.y = 8.0
	for _ = 1, airTicks do
		KartSolver.step(state, driftInput(), air, DT)
	end
	return state
end

local tests = {}

local function skidLoopStaysThroughAir(kartKey: string, expectedId: string, label: string)
	local skidId = KartAudioProfile.forKart(kartKey).skidSfxId
	assertEqual(skidId, expectedId, label .. " skid sfx id")
	local entry = SfxCatalog.get(skidId)
	assert(entry ~= nil and entry.assetId ~= "", label .. " skid asset registered")

	local tr = SfxEvents.createTracker()
	local function step(overrides: { [string]: any })
		overrides.skidSfxId = skidId
		return SfxEvents.step(tr, snap(overrides), 1 / 60, true)
	end

	step({})
	local started = step({ skidState = "SKID_ACCUMULATE_RIGHT", skidJumping = true })
	assertEqual(started.skidActive, false, label .. " held back during the start-of-drift hop (isJumping)")
	local running = step({ skidState = "SKID_ACCUMULATE_RIGHT", skidJumping = false })
	assertEqual(running.skidActive, true, label .. " plays once the hop is over")
	assertEqual(running.loopTransitions[1].id, skidId, label .. " loop id")
	assertEqual(running.loopTransitions[1].action, "start", label .. " loop starts")

	local inAir = step({ skidState = "SKID_ACCUMULATE_RIGHT", isOnGround = false })
	assertEqual(inAir.skidActive, true, label .. " keeps playing when the wheels leave the ground")
	assertEqual(#inAir.loopTransitions, 0, label .. " no restart or stop in the air")
	local stillAir = step({ skidState = "SKID_ACCUMULATE_RIGHT", isOnGround = false })
	assertEqual(stillAir.skidActive, true, label .. " still playing late in the air")
	local landed = step({ skidState = "SKID_ACCUMULATE_RIGHT", isOnGround = true })
	assertEqual(#landed.loopTransitions, 0, label .. " landing does not retrigger it")

	local released = step({ skidState = "SKID_SHOW_GFX_RIGHT", isOnGround = false })
	assertEqual(released.skidActive, false, label .. " stops cleanly when the drift ends in the air")
	assertEqual(released.loopTransitions[1].id, skidId, label .. " stop id")
	assertEqual(released.loopTransitions[1].action, "stop", label .. " loop stops")
end

table.insert(tests, {
	name = "airborne drift keeps the standard kart's shared skid.ogg loop playing",
	fn = function()
		skidLoopStaysThroughAir("tux", "skid", "tux")
	end,
})

table.insert(tests, {
	name = "airborne drift keeps Pepper's own wind skid loop (asset 97834465795278) playing",
	fn = function()
		skidLoopStaysThroughAir("sara_the_racer", "skid_sara_the_racer", "pepper")
		local entry = SfxCatalog.get("skid_sara_the_racer")
		assert(entry ~= nil, "Pepper's loop is catalogued")
		assertEqual(entry.assetId, "rbxassetid://97834465795278", "Pepper's wind asset")
		assertEqual(entry.loop, true, "Pepper's wind loops")
	end,
})

table.insert(tests, {
	name = "solver: the skid hop flag (remainingJumpTime) is set at drift start and clears while still drifting",
	fn = function()
		local profile = KartTuning.buildProfile("medium", "best")
		local state = KartSolver.createState(profile, { x = 0, y = 0.291, z = 0 }, 0)
		state.linVel = { x = 0, y = 0, z = 22.0 }
		state.speed = 22.0
		KartSolver.step(state, driftInput(), flat, DT)
		assertEqual(state.skid.state, "SKID_ACCUMULATE_RIGHT", "drift started")
		assert(state.skid.remainingJumpTime > 0, "hop running right after the start (STK isJumping)")
		for _ = 1, 60 do
			KartSolver.step(state, driftInput(), flat, DT)
		end
		assertEqual(state.skid.remainingJumpTime, 0.0, "hop over")
		assertEqual(state.skid.state, "SKID_ACCUMULATE_RIGHT", "still drifting")
	end,
})

table.insert(tests, {
	name = "releasing a Tier 1 drift in mid-air grants the SKIDDING boost (skidding.cpp:L536-L571)",
	fn = function()
		local state = chargeThenFly(150, 20) -- 2.5 s charged, then 0.33 s in the air
		local tel = KartSolver.getTelemetry(state)
		assertEqual(tel.isAirborne, true, "kart is airborne")
		assertEqual(tel.skidTier, 1, "tier 1 charge held through airtime")
		local before = math.sqrt(state.linVel.x ^ 2 + state.linVel.z ^ 2)
		KartSolver.step(state, releaseInput(), air, DT)
		assertEqual(state.skid.state, "SKID_SHOW_GFX_RIGHT", "release ends the drift")
		assertEqual(state.isOnGround, false, "still airborne at release")
		assertNear(state.maxSpeedState.currentMaxSpeed, 25.0 + KartTuning.skid.bonusSpeed[1], 1e-4, "tier 1 cap")
		local after = math.sqrt(state.linVel.x ^ 2 + state.linVel.z ^ 2)
		assert(
			after >= before + KartTuning.skid.bonusSpeed[1] * KartTuning.skid.bonusInstantFraction - 0.05,
			"instant gain"
		)
		local ticks = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "SKIDDING")
		assertEqual(
			ticks,
			FixedStep.timeToTicks(KartTuning.skid.bonusTime[1]) - 1,
			"SKIDDING boost duration (armed this tick)"
		)
		assertEqual(MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "RED_SKIDDING"), -1, "no red boost")
	end,
})

table.insert(tests, {
	name = "releasing a Tier 2 drift in mid-air grants the RED_SKIDDING boost and the bar drains on the fixed 4 s scale",
	fn = function()
		local state = chargeThenFly(370, 20) -- > 3 s charged
		assertEqual(KartSolver.getTelemetry(state).skidTier, 2, "tier 2 charge")
		KartSolver.step(state, releaseInput(), air, DT)
		assertEqual(state.isOnGround, false, "still airborne at release")
		assertNear(state.maxSpeedState.currentMaxSpeed, 25.0 + KartTuning.skid.bonusSpeed[2], 1e-4, "tier 2 cap")
		local red = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "RED_SKIDDING")
		assertEqual(
			red,
			FixedStep.timeToTicks(KartTuning.skid.bonusTime[2]) - 1,
			"RED_SKIDDING boost duration (armed this tick)"
		)

		-- BoostBars reads the same MaxSpeed ticks the solver just armed, so the airborne boost is on the bar.
		local bars = BoostBars.new()
		BoostBars.step(bars, DT, {
			skidState = state.skid.state,
			skidTimeSec = 0,
			skidTier = 0,
			skidBoostTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "SKIDDING"),
			redSkidBoostTicksLeft = red,
			nitroActive = false,
			nitroBoostTicksLeft = 0,
			nitroRefSec = 1,
			zipperTicksLeft = -1,
		})
		assertEqual(bars.skid.phase, "boost", "bar shows the boost phase")
		assertEqual(bars.skid.tier, 2, "red tier")
		assertNear(bars.skid.fraction, 1.0, 0.01, "bar starts (nearly) full")
		-- ...and drains with the boost over the fixed 4 s reference.
		for _ = 1, 60 do
			KartSolver.step(state, { accel = 1, brake = false, steer = 0, drift = false, instantSteer = true }, air, DT)
		end
		BoostBars.step(bars, DT, {
			skidState = state.skid.state,
			skidTimeSec = 0,
			skidTier = 0,
			skidBoostTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "SKIDDING"),
			redSkidBoostTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "RED_SKIDDING"),
			nitroActive = false,
			nitroBoostTicksLeft = 0,
			nitroRefSec = 1,
			zipperTicksLeft = -1,
		})
		assertNear(bars.skid.fraction, 1.0 - 60 / BoostBars.SKID_BOOST_TICKS[2], 0.02, "drained one second of four")
	end,
})

table.insert(tests, {
	name = "a drift released below tier 1 in mid-air grants no boost",
	fn = function()
		local state = chargeThenFly(20, 20) -- 0.33 s + 0.33 s
		KartSolver.step(state, releaseInput(), air, DT)
		assertEqual(MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "SKIDDING"), -1, "no tier 1 boost")
		assertEqual(MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "RED_SKIDDING"), -1, "no tier 2 boost")
	end,
})

table.insert(tests, {
	name = "nitro pressed in mid-air activates the burn and drains the reserve, with no new speed (kart.cpp:L2268)",
	fn = function()
		local profile = KartTuning.buildProfile("medium", "best")
		local state = KartSolver.createState(profile, { x = 0, y = 0.291, z = 0 }, 0)
		state.linVel = { x = 0, y = 8.0, z = 20.0 }
		state.speed = 20.0
		KartSolver.addNitro(state, 10.0)
		local held: KartSolver.KartInput = { accel = 1, brake = false, steer = 0, drift = false, nitro = true }
		KartSolver.step(state, held, air, DT)
		assertEqual(state.isOnGround, false, "airborne")
		local tel = KartSolver.getTelemetry(state)
		assertEqual(tel.nitroBurning, true, "burn committed in the air")
		assertEqual(tel.nitroActive, false, "no speed increase in the air, as STK")
		assertEqual(MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "NITRO"), -1, "no NITRO max speed increase")
		assertNear(state.nitro.energy, 10.0 - profile.nitro.consumptionPerTick, 1e-9, "one tick drained")
		for _ = 1, 30 do
			KartSolver.step(state, held, air, DT)
		end
		assertNear(state.nitro.energy, 10.0 - 31 * profile.nitro.consumptionPerTick, 1e-9, "keeps draining in the air")
		assertEqual(KartSolver.getTelemetry(state).nitroBurning, true, "still burning")
	end,
})

table.insert(tests, {
	name = "nitro started on the ground keeps its boost and keeps burning through airtime; landing resumes speed gain",
	fn = function()
		local profile = KartTuning.buildProfile("medium", "best")
		local state = KartSolver.createState(profile, { x = 0, y = 0.291, z = 0 }, 0)
		state.linVel = { x = 0, y = 0, z = 20.0 }
		state.speed = 20.0
		KartSolver.addNitro(state, 10.0)
		local held: KartSolver.KartInput = { accel = 1, brake = false, steer = 0, drift = false, nitro = true }
		for _ = 1, 10 do
			KartSolver.step(state, held, flat, DT)
		end
		assertEqual(KartSolver.getTelemetry(state).nitroActive, true, "boosting on the ground")
		state.linVel.y = 8.0
		KartSolver.step(state, held, air, DT)
		local tel = KartSolver.getTelemetry(state)
		assertEqual(tel.isAirborne, true, "airborne")
		assertEqual(tel.nitroBurning, true, "burn goes on in the air")
		assertEqual(tel.nitroActive, false, "no fresh speed increase in the air")
		assert(MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "NITRO") > 0, "earlier boost still running")
		assertEqual(state.maxSpeedState.effectiveCapSpeed, KartTuning.physics.MAX_SPEED_AIRBORNE, "no cap in the air")
	end,
})

table.insert(tests, {
	name = "Nitro.isBurning follows the committed burn, not the ground; BoostBars fills while burning in the air",
	fn = function()
		local profile = KartTuning.buildProfile("medium", "best")
		local n = Nitro.new(profile.nitro.max)
		local ms = MaxSpeed.new(profile.maxSpeed)
		Nitro.collect(n, 5.0)
		assertEqual(Nitro.isBurning(n), false, "idle")
		assertEqual(Nitro.update(n, profile.nitro, ms, 1, true, false), false, "air: no speed increase")
		assertEqual(Nitro.isBurning(n), true, "air: reserve burning")
		for _ = 1, profile.nitro.minConsumptionTicks do
			Nitro.update(n, profile.nitro, ms, 1, false, false)
		end
		assertEqual(Nitro.isBurning(n), false, "burn over")

		local bars = BoostBars.new()
		local burning: BoostBars.StepInput = {
			skidState = "SKID_NONE",
			skidTimeSec = 0,
			skidTier = 0,
			skidBoostTicksLeft = -1,
			redSkidBoostTicksLeft = -1,
			nitroActive = true, -- the client feeds tel.nitroActive or tel.nitroBurning
			nitroBoostTicksLeft = 0,
			nitroRefSec = profile.nitro.duration + profile.nitro.fadeOutTime,
			zipperTicksLeft = -1,
		}
		for _ = 1, profile.nitro.minConsumptionTicks do
			BoostBars.step(bars, DT, burning)
		end
		assertNear(bars.nitro.fraction, 1.0, 1e-6, "bar full after the committed airborne burn")
	end,
})

return tests
