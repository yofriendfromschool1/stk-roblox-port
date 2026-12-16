--!strict
-- src/shared/vr/VRHeadTurn.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (STK has no VR; docs/divergences.md "VR support"). Physical look-back: when the driver turns their real
-- head behind them, items fire / drop backwards exactly as if the Look Back button were held (kart.cpp look-back
-- semantics: powerup.cpp:L318-L386 drops bubblegum, flyable.cpp:L63-L98 aims backwards).

local VRTuning = require("./VRTuning")

local VRHeadTurn = {}

export type Vec3 = { x: number, y: number, z: number }

export type State = {
	lookingBack: boolean,
	yawDeg: number, -- last measured angle (0 = straight ahead, 180 = straight behind)
}

function VRHeadTurn.new(): State
	return { lookingBack = false, yawDeg = 0 }
end

-- Unsigned horizontal angle in degrees (0..180) between the kart's forward vector and the HMD's look vector, both
-- projected onto the ground plane. nil when either vector is (nearly) vertical, so the heading is meaningless.
function VRHeadTurn.horizontalAngleDeg(kartForward: Vec3, hmdLook: Vec3): number?
	local fl = math.sqrt(kartForward.x * kartForward.x + kartForward.z * kartForward.z)
	local hl = math.sqrt(hmdLook.x * hmdLook.x + hmdLook.z * hmdLook.z)
	local hFull = math.sqrt(hmdLook.x * hmdLook.x + hmdLook.y * hmdLook.y + hmdLook.z * hmdLook.z)
	if fl < 1e-6 or hFull < 1e-6 or hl / hFull < VRTuning.LOOK_BACK_MIN_HORIZONTAL then
		return nil
	end
	local dot = (kartForward.x * hmdLook.x + kartForward.z * hmdLook.z) / (fl * hl)
	return math.deg(math.acos(math.clamp(dot, -1, 1)))
end

-- Stateless threshold used by the spec: >= 105 degrees is "looking back".
function VRHeadTurn.isBeyondThreshold(yawDeg: number): boolean
	return yawDeg >= VRTuning.LOOK_BACK_ENTER_DEG
end

-- Advance the flag with hysteresis. A heading that cannot be measured keeps the previous flag.
function VRHeadTurn.step(state: State, kartForward: Vec3, hmdLook: Vec3?): boolean
	if hmdLook == nil then
		state.lookingBack = false
		state.yawDeg = 0
		return false
	end
	local yaw = VRHeadTurn.horizontalAngleDeg(kartForward, hmdLook)
	if yaw == nil then
		return state.lookingBack
	end
	state.yawDeg = yaw
	if state.lookingBack then
		if yaw < VRTuning.LOOK_BACK_EXIT_DEG then
			state.lookingBack = false
		end
	elseif VRHeadTurn.isBeyondThreshold(yaw) then
		state.lookingBack = true
	end
	return state.lookingBack
end

-- Item look-back = the button or the physical head turn. The camera look-back (view flip) is the button alone.
function VRHeadTurn.itemLookBack(buttonHeld: boolean, headTurnedBack: boolean): boolean
	return buttonHeld or headTurnedBack
end

return VRHeadTurn
