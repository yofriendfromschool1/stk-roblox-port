--!strict
-- src/shared/kart/Nitro.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart.cpp:L135-L136, L1141-L1185, L2244-L2302, L2786-L2789,
-- src/karts/controller/player_controller.cpp:L183-L214 (STK 1.5)
-- Pure-Luau STK nitro reserve, 64-tick minimum burn commitment, and MaxSpeed NITRO integration.

local FixedStep = require("../sim/FixedStep")
local KartTuning = require("../KartTuning")
local MaxSpeed = require("./MaxSpeed")

export type NitroState = {
	energy: number,
	maxEnergy: number,
	minNitroTicks: number,
	energyToMinRatio: number,
	active: boolean,
}

local Nitro = {}

function Nitro.new(maxEnergy: number?): NitroState
	return {
		energy = 0.0,
		maxEnergy = maxEnergy or KartTuning.nitro.max,
		minNitroTicks = 0,
		energyToMinRatio = 1.0,
		active = false,
	}
end

function Nitro.reset(state: NitroState)
	state.energy = 0.0
	state.minNitroTicks = 0
	state.energyToMinRatio = 1.0
	state.active = false
end

-- Add nitro reserve from a small/big bottle or debug grant (kart.cpp:L1141-L1185)
function Nitro.collect(state: NitroState, amount: number): number
	if amount <= 0 then
		return state.energy
	end
	state.energy = math.min(state.maxEnergy, state.energy + amount)
	return state.energy
end

-- STK only lets the nitro control reach Kart::updateNitro while the kart is accelerating:
-- PA_NITRO sets nitro = pressed && accel, PA_ACCEL release and PA_BRAKE press clear it
-- (player_controller.cpp:L183-L214). Throttle wins over brake in the solver, so only accel matters here.
function Nitro.isControlEngaged(nitroHeld: boolean, accel: number, _brake: boolean): boolean
	return nitroHeld and accel > 0
end

-- True while the minimum burn is committed and there is still energy: the reserve drains whether or not the kart
-- is on the ground. STK drains it mid-air too but only raises the max speed with all wheels down
-- (kart.cpp:L2268 `increase_speed = m_min_nitro_ticks > 0 && isOnGround()`); OpenKart drops that ground test (see
-- Nitro.update and docs/divergences.md). The gauge highlight follows the control / Kart::isOnMinNitroTime condition
-- (race_gui.cpp:L882), never the ground.
function Nitro.isBurning(state: NitroState): boolean
	return state.minNitroTicks > 0 and state.energy > 0
end

-- Per-tick nitro consumption and MaxSpeed::MS_INCREASE_NITRO activation (kart.cpp:L2244-L2302)
-- `nitroControl` is the already-gated control (see isControlEngaged). Once the minimum burn has started it
-- runs to completion regardless of the control. OpenKart DIVERGENCE (docs/divergences.md "Airborne nitro"): the
-- MS_INCREASE_NITRO speed increase is applied in the air too, where STK gates it with `isOnGround()` (kart.cpp:L2268);
-- KartSolver turns it into real forward thrust while no wheel touches the ground. `isOnGround` is kept in the signature
-- for callers and tests but no longer gates anything.
function Nitro.update(
	state: NitroState,
	nitroCfg: KartTuning.NitroProfile,
	maxSpeedState: MaxSpeed.MaxSpeedState,
	ticks: number,
	nitroControl: boolean,
	_isOnGround: boolean
): boolean
	if state.energy <= 0 then
		state.energy = 0.0
		state.minNitroTicks = 0
		state.active = false
		return false
	end

	local canActivate = nitroControl
	if canActivate and state.minNitroTicks <= 0 and state.energy > 0 then
		state.minNitroTicks = nitroCfg.minConsumptionTicks
		local minConsumption = state.minNitroTicks * nitroCfg.consumptionPerTick
		state.energyToMinRatio = if minConsumption > 0 then math.min(1.0, state.energy / minConsumption) else 1.0
	end

	if state.minNitroTicks > 0 then
		state.minNitroTicks -= ticks
		-- Keep active while the gated control stays held after the initial min burn completes (kart.cpp:L2259-L2264)
		if canActivate and state.minNitroTicks <= 0 then
			state.minNitroTicks = 1
		end
	end

	-- kart.cpp:L2268 is `m_min_nitro_ticks > 0 && isOnGround()`; the ground test is intentionally dropped.
	local increaseSpeed = state.minNitroTicks > 0
	if not increaseSpeed and state.minNitroTicks <= 0 then
		state.active = false
		return false
	end

	state.energy -= nitroCfg.consumptionPerTick * ticks
	if state.energy < 0 then
		state.energy = 0.0
		state.minNitroTicks = 0
		state.active = false
		return false
	end

	if increaseSpeed then
		state.active = true
		MaxSpeed.increaseMaxSpeed(
			maxSpeedState,
			"NITRO",
			nitroCfg.maxSpeedIncrease,
			nitroCfg.engineForce,
			FixedStep.timeToTicks(nitroCfg.duration * state.energyToMinRatio),
			FixedStep.timeToTicks(nitroCfg.fadeOutTime)
		)
		return true
	end

	state.active = false
	return false
end

return table.freeze(Nitro)
