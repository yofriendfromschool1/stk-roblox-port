--!strict
-- src/shared/vr/VRInput.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_input.cpp:L592-L683 (VRInput::inject: recentre, steering, throttle,
-- buttons, look back) and L566-L579 (radial stick dead zone). Pure mapping from the buttons Roblox reports for a VR
-- controller pair (UserInputType.Gamepad1) to a kart input.
--   right trigger  gas                 left trigger  brake / reverse
--   A (right)      fire                B (right)     nitro
--   X (left)       drift (joystick steering: the grips too)      Y (left)  rescue
--   stick clicks   hold one to recentre (Recenter setting); the other turns the view round (look back)
--   menu / Start   pause (or recentre, with "Menu button only")
--   head turned past "Rear fire angle": items fire backwards, the view stays with the real head

local VRInput = {}

VRInput.STICK_DEADZONE = 0.15
VRInput.RECENTER_HOLD_SECONDS = 0.8
VRInput.THROTTLE_DEADZONE = 0.03
VRInput.BRAKE_THRESHOLD = 0.35

export type Raw = {
	stickX: number, -- left thumbstick, -1..1
	stickY: number?,
	triggerR2: number, -- 0..1
	triggerL2: number,
	gripL1: number?, -- analog 0..1 when reported by Quest Touch controllers
	gripR1: number?,
	buttons: { [string]: boolean }, -- "ButtonA" ... "ButtonR3", "ButtonStart"
}

export type Context = {
	steeringMode: number, -- 0 virtual wheel, 1 joystick
	recenterButton: number, -- 0 left stick, 1 right stick, 2 menu
	wheelSteer: number,
	headTurnedBack: boolean,
}

export type Output = {
	accel: number,
	brake: boolean,
	steer: number,
	driftHeld: boolean,
	nitro: boolean,
	fire: boolean,
	lookBackButton: boolean, -- flips the VR view
	lookBackItems: boolean, -- items fire / drop backwards (button or physical head turn)
	rescue: boolean,
	recenterHeld: boolean, -- acted on after RECENTER_HOLD_SECONDS
}

-- Radial dead zone: a worn stick resting off centre must not steer.
function VRInput.stickSteer(x: number, y: number): number
	local len = math.sqrt(x * x + y * y)
	if len < VRInput.STICK_DEADZONE then
		return 0
	end
	local out = math.min(1, (len - VRInput.STICK_DEADZONE) / (1 - VRInput.STICK_DEADZONE))
	return math.clamp(x / len * out, -1, 1)
end

function VRInput.isFireButton(name: string): boolean
	return name == "ButtonA"
end

function VRInput.isRescueButton(name: string): boolean
	return name == "ButtonY"
end

function VRInput.map(raw: Raw, ctx: Context): Output
	local b = raw.buttons
	local wheelMode = ctx.steeringMode == 0
	local throttle = math.clamp(raw.triggerR2, 0, 1) - math.clamp(raw.triggerL2, 0, 1)
	if math.abs(throttle) < VRInput.THROTTLE_DEADZONE then
		throttle = 0
	end
	local recenterHeld, lookStick
	if ctx.recenterButton == 1 then
		recenterHeld, lookStick = b.ButtonR3 == true, b.ButtonL3 == true
	elseif ctx.recenterButton == 2 then
		recenterHeld, lookStick = b.ButtonStart == true, b.ButtonR3 == true
	else
		recenterHeld, lookStick = b.ButtonL3 == true, b.ButtonR3 == true
	end
	local grips = b.ButtonL1 == true or b.ButtonR1 == true or (raw.gripL1 or 0) >= 0.5 or (raw.gripR1 or 0) >= 0.5
	local steer = if wheelMode then ctx.wheelSteer else VRInput.stickSteer(raw.stickX, raw.stickY or 0)
	return {
		accel = math.max(throttle, 0),
		brake = throttle <= -VRInput.BRAKE_THRESHOLD,
		steer = math.clamp(steer, -1, 1),
		driftHeld = b.ButtonX == true or (not wheelMode and grips),
		nitro = b.ButtonB == true,
		fire = b.ButtonA == true,
		lookBackButton = lookStick,
		lookBackItems = lookStick or ctx.headTurnedBack,
		rescue = b.ButtonY == true,
		recenterHeld = recenterHeld,
	}
end

return VRInput
