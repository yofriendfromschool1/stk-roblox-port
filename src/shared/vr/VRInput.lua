--!strict
-- src/shared/vr/VRInput.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). VR controller layout, as a pure mapping from the buttons Roblox
-- reports for a VR controller pair (UserInputType.Gamepad1) to a kart input:
--   Thumbstick1 X  steer (Both / Thumbstick modes)       ButtonR2  gas        ButtonL2  brake / reverse
--   ButtonR1 / ButtonL1  grip: grabs the wheel when the hand is on it, otherwise hop / drift (R1 only)
--   ButtonA / ButtonX  fire item          ButtonB / ButtonY  nitro
--   ButtonL3 (left stick click)  rescue   ButtonR3 (right stick click)  look back
--   ButtonR3 also drifts when both hands hold the wheel (R1 is then a wheel grip).
-- The task text put fire / nitro and Look Back on the same X / Y buttons; Look Back moved to the right stick click.

local VRRules = require("./VRRules")
local VRTuning = require("./VRTuning")

local VRInput = {}

export type Raw = {
	stickX: number, -- Thumbstick1 X, -1..1
	triggerR2: number, -- 0..1
	triggerL2: number,
	buttons: { [string]: boolean }, -- "ButtonA" ... "ButtonR3"
}

export type Context = {
	mode: VRRules.SteeringMode,
	wheelSteer: number,
	wheelHeld: boolean,
	rightGripOnWheel: boolean, -- R1 was pressed inside the wheel zone and is a grab, not a drift
	leftGripOnWheel: boolean,
	headTurnedBack: boolean,
}

export type Output = {
	accel: number,
	brake: boolean,
	steer: number,
	drift: boolean,
	nitro: boolean,
	fire: boolean,
	lookBackButton: boolean, -- flips the VR view
	lookBackItems: boolean, -- items fire / drop backwards (button or physical head turn)
	rescue: boolean,
}

local function applyDeadzone(value: number): number
	local dz = VRTuning.STICK_DEADZONE
	local mag = math.abs(value)
	if mag < dz then
		return 0
	end
	local rescaled = math.clamp((mag - dz) / (1 - dz), 0, 1)
	return if value < 0 then -rescaled else rescaled
end

function VRInput.stickSteer(stickX: number): number
	return applyDeadzone(stickX)
end

-- True for the buttons whose press edge is an item fire.
function VRInput.isFireButton(name: string): boolean
	return name == "ButtonA" or name == "ButtonX"
end

function VRInput.isRescueButton(name: string): boolean
	return name == "ButtonL3"
end

function VRInput.map(raw: Raw, ctx: Context): Output
	local b = raw.buttons
	local accel = if raw.triggerR2 > 0.05 then math.clamp(raw.triggerR2, 0, 1) else 0
	local brake = raw.triggerL2 >= VRTuning.TRIGGER_THRESHOLD
	-- Hop / drift: a right grip squeezed away from the wheel, or the right stick click.
	local gripDrift = b.ButtonR1 == true and not ctx.rightGripOnWheel
	local drift = gripDrift or b.ButtonR3 == true and ctx.wheelHeld
	local buttonLookBack = b.ButtonR3 == true and not ctx.wheelHeld
	local steer = VRRules.combineSteer(ctx.mode, ctx.wheelSteer, ctx.wheelHeld, applyDeadzone(raw.stickX))
	return {
		accel = accel,
		brake = brake,
		steer = math.clamp(steer, -1, 1),
		drift = drift,
		nitro = b.ButtonB == true or b.ButtonY == true,
		fire = b.ButtonA == true or b.ButtonX == true,
		lookBackButton = buttonLookBack,
		lookBackItems = buttonLookBack or ctx.headTurnedBack,
		rescue = b.ButtonL3 == true,
	}
end

return VRInput
