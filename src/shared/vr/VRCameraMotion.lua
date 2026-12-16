--!strict
-- src/shared/vr/VRCameraMotion.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Cockpit motion for the VR camera: suspension bumps, landing thuds,
-- road / off-road rumble and a gentle pitch / roll response. Options > VR > "Camera Motion" turns every offset off
-- (clean 1:1 head tracking for players who get motion sick): the output is then exactly zero.

local VRTuning = require("./VRTuning")

local VRCameraMotion = {}

export type State = {
	offset: number, -- studs, vertical spring position
	velocity: number, -- studs / s
	pitchDeg: number,
	rollDeg: number,
	lastSusp: { number }?,
	lastSpeed: number,
	wasOnGround: boolean,
	lastVy: number,
	phase: number,
}

export type Input = {
	speedMps: number,
	maxSpeedMps: number,
	steer: number, -- -1..1
	onGround: boolean,
	vyMps: number, -- vertical speed of the kart body (stud / s)
	suspension: { number }?, -- per-wheel suspension length, to read road roughness
	skidTier: number,
}

export type Output = {
	y: number, -- studs, kart-local
	pitchDeg: number,
	rollDeg: number,
	roughness: number, -- stud / s of suspension travel, for the haptics
	landingSpeed: number, -- > 0 on the frame the kart lands: stud / s of downward speed
}

local ZERO: Output = table.freeze({ y = 0, pitchDeg = 0, rollDeg = 0, roughness = 0, landingSpeed = 0 })

function VRCameraMotion.new(): State
	return {
		offset = 0,
		velocity = 0,
		pitchDeg = 0,
		rollDeg = 0,
		lastSusp = nil,
		lastSpeed = 0,
		wasOnGround = true,
		lastVy = 0,
		phase = 0,
	}
end

function VRCameraMotion.reset(state: State)
	state.offset = 0
	state.velocity = 0
	state.pitchDeg = 0
	state.rollDeg = 0
	state.lastSusp = nil
	state.lastSpeed = 0
	state.wasOnGround = true
	state.lastVy = 0
end

local function roughnessOf(state: State, susp: { number }?, dt: number): number
	if susp == nil or dt <= 1e-4 then
		state.lastSusp = nil
		return 0
	end
	local last = state.lastSusp
	local total = 0
	if last ~= nil then
		for i, len in susp do
			local prev = last[i]
			if prev ~= nil then
				total += math.abs(len - prev) / dt
			end
		end
	end
	state.lastSusp = table.clone(susp)
	return total
end

-- Advance one render frame. `enabled == false` returns a zero offset every frame (and still tracks the landing /
-- roughness measurements, which the haptics use independently of the camera setting).
function VRCameraMotion.step(state: State, input: Input, dt: number, enabled: boolean): Output
	dt = math.clamp(dt, 0, 0.1)
	local roughness = roughnessOf(state, input.suspension, dt)
	local landing = 0
	if input.onGround and not state.wasOnGround then
		landing = math.max(-state.lastVy, 0)
	end
	state.wasOnGround = input.onGround
	state.lastVy = input.vyMps
	local accel = if dt > 1e-4 then (input.speedMps - state.lastSpeed) / dt else 0
	state.lastSpeed = input.speedMps

	if not enabled then
		state.offset, state.velocity, state.pitchDeg, state.rollDeg = 0, 0, 0, 0
		return { y = 0, pitchDeg = 0, rollDeg = 0, roughness = roughness, landingSpeed = landing }
	end

	-- Landing thud: an impulse into the vertical spring.
	if landing > 0 then
		state.velocity -= math.min(landing * VRTuning.LANDING_KICK * 30, VRTuning.BUMP_MAX_OFFSET * 30)
	end
	-- Road / off-road rumble: a deterministic buzz scaled by suspension travel and speed.
	state.phase += dt * (38 + math.min(math.abs(input.speedMps), 40) * 1.2)
	local rumble = math.min(roughness * VRTuning.ROUGHNESS_GAIN, VRTuning.BUMP_MAX_OFFSET * 0.6)
	local buzz = (math.sin(state.phase) + 0.6 * math.sin(state.phase * 2.31 + 1.7)) * 0.5
	local target = rumble * buzz

	-- Damped spring toward the rumble target.
	local k, c = VRTuning.BUMP_STIFFNESS, VRTuning.BUMP_DAMPING
	local acc = k * (target - state.offset) - c * state.velocity
	state.velocity += acc * dt
	state.offset += state.velocity * dt
	state.offset = math.clamp(state.offset, -VRTuning.BUMP_MAX_OFFSET, VRTuning.BUMP_MAX_OFFSET)

	-- Pitch from acceleration, roll from cornering; both ease toward their targets.
	local speedFrac = if input.maxSpeedMps > 0 then math.clamp(input.speedMps / input.maxSpeedMps, 0, 1.2) else 0
	local pitchTarget =
		math.clamp(-accel * VRTuning.LEAN_PITCH_GAIN, -VRTuning.BUMP_MAX_PITCH_DEG, VRTuning.BUMP_MAX_PITCH_DEG)
	local rollTarget = math.clamp(
		-input.steer * speedFrac * VRTuning.LEAN_ROLL_GAIN * 60,
		-VRTuning.BUMP_MAX_ROLL_DEG,
		VRTuning.BUMP_MAX_ROLL_DEG
	)
	local ease = 1 - math.exp(-6 * dt)
	state.pitchDeg += (pitchTarget - state.pitchDeg) * ease
	state.rollDeg += (rollTarget - state.rollDeg) * ease

	return {
		y = state.offset,
		pitchDeg = state.pitchDeg,
		rollDeg = state.rollDeg,
		roughness = roughness,
		landingSpeed = landing,
	}
end

VRCameraMotion.ZERO = ZERO

return VRCameraMotion
