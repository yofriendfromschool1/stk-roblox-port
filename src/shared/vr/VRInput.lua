--!strict
-- src/shared/vr/VRInput.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). VR controller layout, as a pure mapping from the buttons Roblox
-- reports for a VR controller pair (UserInputType.Gamepad1) to a kart input. Every action has exactly one button, so
-- grabbing the wheel never fights drifting:
--   ButtonR2  gas                        ButtonL2  brake / reverse
--   Thumbstick1 X  steer, or grip (ButtonL1 / ButtonR1) a hand that is on the wheel (wheel grab never drifts)
--   ButtonA (right)  drift / hop, hold   ButtonB (right)  nitro
--   ButtonX (left)   fire item           ButtonY (left)   look back
--   ButtonL3 (left stick click)  rescue  ButtonR3 (right stick click)  recenter the VR view
-- Drift entry buffering (press before steering) lives in VRDrift; the controller turns the held button into a drift.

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
	headTurnedBack: boolean,
}

export type Output = {
	accel: number,
	brake: boolean,
	steer: number,
	driftHeld: boolean, -- the dedicated drift button; VRDrift decides when it becomes a drift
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
	return name == "ButtonX"
end

function VRInput.isRecenterButton(name: string): boolean
	return name == "ButtonR3"
end

function VRInput.isRescueButton(name: string): boolean
	return name == "ButtonL3"
end

function VRInput.map(raw: Raw, ctx: Context): Output
	local b = raw.buttons
	local accel = if raw.triggerR2 > 0.05 then math.clamp(raw.triggerR2, 0, 1) else 0
	local brake = raw.triggerL2 >= VRTuning.TRIGGER_THRESHOLD
	local buttonLookBack = b.ButtonY == true
	local steer = VRRules.combineSteer(ctx.mode, ctx.wheelSteer, ctx.wheelHeld, applyDeadzone(raw.stickX))
	return {
		accel = accel,
		brake = brake,
		steer = math.clamp(steer, -1, 1),
		driftHeld = b.ButtonA == true,
		nitro = b.ButtonB == true,
		fire = b.ButtonX == true,
		lookBackButton = buttonLookBack,
		lookBackItems = buttonLookBack or ctx.headTurnedBack,
		rescue = b.ButtonL3 == true,
	}
end

return VRInput
