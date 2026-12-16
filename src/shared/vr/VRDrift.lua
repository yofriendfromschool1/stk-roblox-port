--!strict
-- src/shared/vr/VRDrift.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). VR drift entry. The kart only starts a skid when the drift input
-- arrives while the kart is steering (Skidding.lua picks the skid side from the steering at that moment), and a
-- thumbstick or a wheel grabbed by hand rarely reaches full lock exactly when a button is pressed. So the drift button
-- is buffered: pressing it slightly BEFORE steering into the corner still drifts, as long as the steering reaches
-- VRTuning.DRIFT_STEER_THRESHOLD within VRTuning.DRIFT_BUFFER_SECONDS. Once engaged the drift stays down for as long
-- as the button is held. Pure: the caller passes the clock.

local VRTuning = require("./VRTuning")

local VRDrift = {}

export type State = {
	held: boolean,
	armed: boolean, -- a press is waiting for enough steering
	engaged: boolean,
	pressedAt: number,
}

function VRDrift.new(): State
	return { held = false, armed = false, engaged = false, pressedAt = 0 }
end

function VRDrift.reset(state: State)
	state.held = false
	state.armed = false
	state.engaged = false
	state.pressedAt = 0
end

-- Advance one sample. Returns (drift input for the kart, true on the sample the drift engaged).
function VRDrift.step(state: State, buttonHeld: boolean, steer: number, now: number): (boolean, boolean)
	if not buttonHeld then
		VRDrift.reset(state)
		return false, false
	end
	if not state.held then
		state.held = true
		state.armed = true
		state.engaged = false
		state.pressedAt = now
	end
	if state.engaged then
		return true, false
	end
	if state.armed and now - state.pressedAt > VRTuning.DRIFT_BUFFER_SECONDS then
		state.armed = false -- the press expired: release and press again
	end
	if state.armed and math.abs(steer) >= VRTuning.DRIFT_STEER_THRESHOLD then
		state.engaged = true
		return true, true
	end
	return false, false
end

return VRDrift
