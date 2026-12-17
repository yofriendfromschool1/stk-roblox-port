--!strict
-- src/shared/vr/VRHaptics.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_wheel.cpp:L217-L225 (grab / release / detent), L252-L254 (horn) and
-- L267-L330 (terrain, drift, boost and lock rumble; impacts), src/vr/vr_input.cpp:L260-L280 (intensity setting).
-- Pure: returns the level of the two controller motors; Roblox has no pulse API, so pulses are timed here.

local VRHaptics = {}

VRHaptics.LAYER_SECONDS = 0.04
VRHaptics.GRAB = { amplitude = 0.45, duration = 0.05 }
VRHaptics.RELEASE = { amplitude = 0.2, duration = 0.035 }
VRHaptics.DETENT = { amplitude = 0.12, duration = 0.015 }
VRHaptics.HORN = { amplitude = 0.9, duration = 0.08 }
VRHaptics.IMPACT_SECONDS = 0.12
VRHaptics.ROUGH_GAIN = 0.45
VRHaptics.DRIFT = 0.18
VRHaptics.DRIFT_READY = 0.15
VRHaptics.BOOST_START = 0.55
VRHaptics.BOOST_HOLD = 0.14
VRHaptics.LOCK = 0.28

export type Input = {
	wheelMode: boolean,
	held: { boolean }, -- [1] left, [2] right hand on the wheel
	wheelAngle: number,
	wheelLock: number,
	roughness: number, -- 0..1
	drifting: boolean, -- a skid is being built up
	driftReady: boolean, -- and has earned a boost
	speedMps: number,
	boosting: boolean,
	impact: number, -- 0..1, consumed
	horn: { boolean }, -- hands that tapped the horn pad this frame
}

type Pulse = { amplitude: number, left: number }

export type State = {
	clock: number,
	layer: { number },
	pulses: { { Pulse } },
	wasHeld: { boolean },
	wasBoosting: boolean,
	lastTickAngle: number,
}

function VRHaptics.new(): State
	return {
		clock = 0,
		layer = { 0, 0 },
		pulses = { {}, {} },
		wasHeld = { false, false },
		wasBoosting = false,
		lastTickAngle = 0,
	}
end

function VRHaptics.reset(state: State)
	local fresh = VRHaptics.new() :: any
	for key, value in fresh do
		(state :: any)[key] = value
	end
end

local function pulse(state: State, hand: number, amplitude: number, duration: number)
	table.insert(state.pulses[hand], { amplitude = amplitude, left = duration })
end

-- Returns the left and right motor levels for this frame.
function VRHaptics.step(state: State, input: Input, dt: number, intensity: number): (number, number)
	for h = 1, 2 do
		if input.held[h] ~= state.wasHeld[h] then
			local p = if input.held[h] then VRHaptics.GRAB else VRHaptics.RELEASE
			pulse(state, h, p.amplitude, p.duration)
			state.wasHeld[h] = input.held[h]
		end
		if input.horn[h] then
			pulse(state, h, VRHaptics.HORN.amplitude, VRHaptics.HORN.duration)
		end
		if input.impact > 0.05 then
			pulse(state, h, 0.35 + 0.65 * input.impact, VRHaptics.IMPACT_SECONDS)
		end
	end
	if (input.held[1] or input.held[2]) and math.abs(input.wheelAngle - state.lastTickAngle) >= 30 then
		state.lastTickAngle = input.wheelAngle
		for h = 1, 2 do
			if input.held[h] then
				pulse(state, h, VRHaptics.DETENT.amplitude, VRHaptics.DETENT.duration)
			end
		end
	end

	-- continuous layer, refreshed ~25 times per second; hands holding the wheel feel the wheel
	state.clock += dt
	if state.clock >= VRHaptics.LAYER_SECONDS then
		state.clock = 0
		local amp = VRHaptics.ROUGH_GAIN * input.roughness
		if input.drifting and input.speedMps > 4 then
			amp = math.max(amp, VRHaptics.DRIFT + (if input.driftReady then VRHaptics.DRIFT_READY else 0))
		end
		if input.boosting then
			amp = math.max(amp, if state.wasBoosting then VRHaptics.BOOST_HOLD else VRHaptics.BOOST_START)
		end
		state.wasBoosting = input.boosting
		if input.wheelMode and math.abs(input.wheelAngle) >= input.wheelLock - 2 then
			amp = math.max(amp, VRHaptics.LOCK)
		end
		for h = 1, 2 do
			state.layer[h] = if not input.wheelMode or input.held[h] then amp else 0
		end
	end

	local out = { 0, 0 }
	for h = 1, 2 do
		local level = state.layer[h]
		local list = state.pulses[h]
		for i = #list, 1, -1 do
			level = math.max(level, list[i].amplitude)
			list[i].left -= dt
			if list[i].left <= 0 then
				table.remove(list, i)
			end
		end
		out[h] = math.clamp(level * intensity, 0, 1)
	end
	return out[1], out[2]
end

return VRHaptics
