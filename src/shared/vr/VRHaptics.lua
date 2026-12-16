--!strict
-- src/shared/vr/VRHaptics.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Turns driving events into controller vibration. Pure: it produces
-- the amplitude wanted on each logical channel; the client maps channels to HapticService motors (VibrationMotor.
-- LeftHand / RightHand where the device has them, otherwise Small / Large).

local VRTuning = require("./VRTuning")

local VRHaptics = {}

export type Pulse = { amplitude: number, duration: number }

export type Channel = "left" | "right"

export type Active = {
	channel: Channel,
	amplitude: number,
	remaining: number,
	total: number,
}

export type State = {
	active: { Active },
	lastSkidTier: number,
	lastNitro: boolean,
	lastZipper: boolean,
	lastItemHit: boolean,
	lastDriftEngaged: boolean,
}

export type Frame = {
	skidTier: number,
	nitroActive: boolean,
	zipperTriggered: boolean,
	driftEngaged: boolean?, -- the drift button just locked a drift in (VRDrift)
	itemHit: boolean, -- an explosion / squash / plunger is on the kart
	hornLeft: boolean?, -- that hand tapped the horn pad this frame
	hornRight: boolean?,
	roughness: number, -- stud / s of suspension travel
	landingSpeed: number, -- > 0 on the frame of a landing
	wheelDetents: number, -- detent clicks crossed this frame (signed)
	leftOnWheel: boolean,
	rightOnWheel: boolean,
}

function VRHaptics.new(): State
	return {
		active = {},
		lastSkidTier = 0,
		lastNitro = false,
		lastZipper = false,
		lastItemHit = false,
		lastDriftEngaged = false,
	}
end

function VRHaptics.reset(state: State)
	table.clear(state.active)
	state.lastSkidTier = 0
	state.lastNitro = false
	state.lastZipper = false
	state.lastItemHit = false
	state.lastDriftEngaged = false
end

local function push(state: State, channel: Channel, pulse: Pulse, scale: number?)
	table.insert(state.active, {
		channel = channel,
		amplitude = math.clamp(pulse.amplitude * (scale or 1), 0, 1),
		remaining = pulse.duration,
		total = pulse.duration,
	})
end

local function pushBoth(state: State, pulse: Pulse)
	push(state, "left", pulse)
	push(state, "right", pulse)
end

-- Advance one frame. Returns the amplitude (0..1) for the left and right controller. `enabled == false` clears every
-- pulse and returns zeros (Options > VR > Haptics).
function VRHaptics.step(state: State, frame: Frame, dt: number, enabled: boolean): (number, number)
	if not enabled then
		VRHaptics.reset(state)
		return 0, 0
	end

	-- Edge events.
	if frame.skidTier > state.lastSkidTier and frame.skidTier >= 1 then
		local tier = VRTuning.HAPTIC_DRIFT_TIER[math.min(frame.skidTier, #VRTuning.HAPTIC_DRIFT_TIER)]
		pushBoth(state, tier)
	end
	state.lastSkidTier = frame.skidTier
	if frame.nitroActive and not state.lastNitro then
		pushBoth(state, VRTuning.HAPTIC_NITRO_START)
	end
	state.lastNitro = frame.nitroActive
	if frame.zipperTriggered and not state.lastZipper then
		pushBoth(state, VRTuning.HAPTIC_ZIPPER)
	end
	state.lastZipper = frame.zipperTriggered
	if frame.itemHit and not state.lastItemHit then
		pushBoth(state, VRTuning.HAPTIC_ITEM_HIT)
	end
	state.lastItemHit = frame.itemHit
	local engaged = frame.driftEngaged == true
	if engaged and not state.lastDriftEngaged then
		push(state, "right", VRTuning.HAPTIC_DRIFT_LOCK) -- the drift button is on the right controller
	end
	state.lastDriftEngaged = engaged
	if frame.hornLeft then
		push(state, "left", VRTuning.HAPTIC_HORN)
	end
	if frame.hornRight then
		push(state, "right", VRTuning.HAPTIC_HORN)
	end
	if frame.landingSpeed > 0.5 then
		local scale = math.clamp(frame.landingSpeed / 8, 0.3, 1)
		pushBoth(
			state,
			{ amplitude = VRTuning.HAPTIC_LANDING.amplitude * scale, duration = VRTuning.HAPTIC_LANDING.duration }
		)
	end
	if frame.wheelDetents ~= 0 then
		-- Only the hands on the wheel feel its clicks.
		if frame.leftOnWheel then
			push(state, "left", VRTuning.HAPTIC_WHEEL_DETENT)
		end
		if frame.rightOnWheel then
			push(state, "right", VRTuning.HAPTIC_WHEEL_DETENT)
		end
	end

	-- Continuous layers.
	local rough = math.min(frame.roughness * VRTuning.HAPTIC_ROUGH_GAIN, VRTuning.HAPTIC_ROUGH_MAX)
	local hold = if frame.nitroActive then VRTuning.HAPTIC_NITRO_HOLD else 0
	local left, right = math.max(rough, hold), math.max(rough, hold)

	-- Decay the pulses (linear fade-out) and fold the strongest per channel.
	local i = 1
	while i <= #state.active do
		local p = state.active[i]
		p.remaining -= dt
		if p.remaining <= 0 then
			table.remove(state.active, i)
		else
			local level = p.amplitude * (p.remaining / p.total)
			if p.channel == "left" then
				left = math.max(left, level)
			else
				right = math.max(right, level)
			end
			i += 1
		end
	end
	return math.clamp(left, 0, 1), math.clamp(right, 0, 1)
end

return VRHaptics
