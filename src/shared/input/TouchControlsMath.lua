--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/input/multitouch_device.cpp:L105-L180, L251-L417, L523-L601,
-- src/input/input_manager.cpp:L957, L1231-L1266, src/states_screens/race_gui_multitouch.cpp:L240-L271
-- and src/karts/controller/player_controller.cpp:L152-L209 (STK 1.5).
-- Pure touch hit-testing, per-finger button state and tilt filtering (no Roblox APIs).

local SettingsSchema = require("../settings/SettingsSchema")

export type TouchControlsMode = SettingsSchema.TouchControlsMode

export type ButtonKind =
	"steering"
	| "upDown"
	| "escape"
	| "rescue"
	| "horn"
	| "nitro"
	| "drift"
	| "fire"
	| "lookBack"
	| "ballCam"
	| "up"
	| "down"
	| "left"
	| "right"

export type Rect = { x: number, y: number, width: number, height: number }

export type Button = {
	kind: ButtonKind,
	rect: Rect?,
	pressed: boolean,
	fingerId: number, -- MultitouchButton::event_id (multitouch_device.hpp:L62)
	axisX: number,
	axisY: number,
}

export type State = {
	buttons: { Button }, -- creation order decides hit-test priority
	trails: { [number]: { ButtonKind } }, -- m_affected_linked_buttons (multitouch_device.hpp:L103)
	latchedUpDownY: number,
	newestSteer: ButtonKind?,
	newestPedal: ButtonKind?,
}

export type Edges = { pressed: { [string]: boolean }, released: { [string]: boolean } }

export type Readout = {
	wheelActive: boolean,
	wheelAxisX: number,
	wheelAxisY: number,
	upDownAxisY: number,
	accel: boolean,
	brake: boolean,
	steerLeft: boolean,
	steerRight: boolean,
	drift: boolean,
	nitro: boolean,
	fire: boolean,
	lookBack: boolean,
	rescue: boolean,
	escape: boolean,
}

export type GroupVisibility = {
	steeringWheel: boolean,
	upDownSlider: boolean,
	arrowButtons: boolean,
}

export type FireButtonVisualState = {
	visible: boolean,
	active: boolean,
	showBackground: boolean,
	backgroundTransparency: number,
	showItemIcon: boolean,
	showHornGlyph: boolean,
	showCount: boolean,
}

local TouchControlsMath = {}

TouchControlsMath.MAX_FINGERS = 10 -- NUMBER_OF_MULTI_TOUCHES (multitouch_device.hpp:L30)

-- Only these four can be reached by sliding a finger onto them (multitouch_device.cpp:L264-L270)
local LINKED: { [string]: boolean } = {
	fire = true,
	nitro = true,
	drift = true,
	lookBack = true,
}

-- Creation order from race_gui_multitouch.cpp:L240-L271
-- ballCam is OpenKart's soccer toggle; it has no hit rect outside soccer.
local COMMON: { ButtonKind } = { "escape", "rescue", "horn", "nitro", "drift", "fire", "lookBack", "ballCam" }

function TouchControlsMath.isLinked(kind: ButtonKind): boolean
	return LINKED[kind] == true
end

function TouchControlsMath.usesTilt(mode: TouchControlsMode): boolean
	return mode == "accelerometer" or mode == "gyroscope"
end

function TouchControlsMath.buttonsForMode(mode: TouchControlsMode): { ButtonKind }
	local kinds: { ButtonKind } = {}
	if TouchControlsMath.usesTilt(mode) then
		table.insert(kinds, "upDown")
	elseif mode == "buttons" then
		-- Not an STK layout (docs/divergences.md); uses STK's BUTTON_LEFT/RIGHT/UP/DOWN behaviour.
		table.insert(kinds, "left")
		table.insert(kinds, "right")
		table.insert(kinds, "up")
		table.insert(kinds, "down")
	else
		table.insert(kinds, "steering")
	end
	for _, kind in COMMON do
		table.insert(kinds, kind)
	end
	return kinds
end

function TouchControlsMath.groupVisibility(mode: TouchControlsMode): GroupVisibility
	return {
		steeringWheel = mode == "steering_wheel",
		upDownSlider = TouchControlsMath.usesTilt(mode),
		arrowButtons = mode == "buttons",
	}
end

function TouchControlsMath.computeFireButtonState(
	heldPowerup: number,
	heldPowerupCount: number,
	raceFinished: boolean
): FireButtonVisualState
	local holding = heldPowerup > 0 and heldPowerupCount > 0 and not raceFinished
	return {
		visible = true,
		active = true,
		showBackground = true,
		backgroundTransparency = if holding then 0.0 else 0.35,
		showItemIcon = holding,
		showHornGlyph = not holding,
		showCount = holding and heldPowerupCount > 1,
	}
end

function TouchControlsMath.new(kinds: { ButtonKind }): State
	local buttons: { Button } = {}
	for _, name in kinds do
		-- The analyzer widens singleton unions read out of arrays
		local kind: any = name
		table.insert(buttons, { kind = kind, rect = nil, pressed = false, fingerId = 0, axisX = 0.0, axisY = 0.0 })
	end
	return { buttons = buttons, trails = {}, latchedUpDownY = 0.0, newestSteer = nil, newestPedal = nil }
end

function TouchControlsMath.setRect(state: State, kind: ButtonKind, rect: Rect?)
	for _, button in state.buttons do
		if button.kind == kind then
			button.rect = rect
		end
	end
end

-- multitouch_device.cpp:L157-L180
function TouchControlsMath.reset(state: State)
	for _, button in state.buttons do
		button.pressed = false
		button.fingerId = 0
		button.axisX = 0.0
		button.axisY = 0.0
	end
	table.clear(state.trails)
	state.latchedUpDownY = 0.0
	state.newestSteer = nil
	state.newestPedal = nil
end

-- Edges are inclusive (multitouch_device.cpp:L255-L263)
local function isInside(button: Button, x: number, y: number): boolean
	local r = button.rect
	if r == nil or r.width <= 0 or r.height <= 0 then
		return false
	end
	return x >= r.x and x <= r.x + r.width and y >= r.y and y <= r.y + r.height
end

-- Each finger keeps a trail of the linked buttons it has crossed; every button in any trail is
-- held (multitouch_device.cpp:L272-L328).
local function updateLinked(state: State, fingerId: number, x: number, y: number, touched: boolean)
	if not touched then
		state.trails[fingerId] = nil
	else
		for _, button in state.buttons do
			if LINKED[button.kind] and isInside(button, x, y) then
				local trail = state.trails[fingerId]
				if trail == nil then
					trail = {}
					state.trails[fingerId] = trail
				end
				local count = #trail
				if count > 0 and trail[count] == button.kind then
					continue
				end
				if count >= 2 and trail[1] == button.kind then
					-- Back on the first button: release everything else
					for i = count, 2, -1 do
						trail[i] = nil
					end
				elseif count >= 2 and trail[count - 1] == button.kind then
					-- Stepped back one button: release the newest
					trail[count] = nil
				else
					table.insert(trail, button.kind)
				end
				break
			end
		end
	end

	for _, button in state.buttons do
		if LINKED[button.kind] then
			local held = false
			for _, trail in state.trails do
				if table.find(trail, button.kind) ~= nil then
					held = true
					break
				end
			end
			button.pressed = held
		end
	end
end

-- Non-linked buttons capture the finger that presses them (multitouch_device.cpp:L330-L416).
local function updateCaptured(state: State, fingerId: number, x: number, y: number, touched: boolean)
	local owned: Button? = nil
	for _, button in state.buttons do
		if not LINKED[button.kind] and button.pressed and button.fingerId == fingerId then
			owned = button
			break
		end
	end

	for _, button in state.buttons do
		if LINKED[button.kind] or (owned ~= nil and button ~= owned) then
			continue
		end
		local wasPressed = button.pressed
		if owned ~= nil or isInside(button, x, y) then
			button.pressed = touched
			button.fingerId = fingerId
			local r = button.rect
			if r ~= nil and r.width > 0 and r.height > 0 then
				-- Unclamped on purpose: a captured finger may leave the wheel (L358-L397)
				if button.kind == "steering" then
					button.axisX = if touched then (x - r.x) / (r.width / 2) - 1 else 0.0
				end
				if button.kind == "steering" or button.kind == "upDown" then
					button.axisY = if touched then (y - r.y) / (r.height / 2) - 1 else 0.0
				end
			end
		end
		-- A released slider sends nothing, so the kart keeps the last throttle (L405-L409)
		if button.kind == "upDown" and button.pressed then
			state.latchedUpDownY = button.axisY
		end
		-- The newest press wins between opposite digital buttons (player_controller.cpp:L152-L209)
		if button.pressed and not wasPressed then
			if button.kind == "left" or button.kind == "right" then
				state.newestSteer = button.kind
			elseif button.kind == "up" or button.kind == "down" then
				state.newestPedal = button.kind
			end
		end
	end
end

-- Port of MultitouchDevice::updateDeviceState. Touch-down and touch-move both pass touched=true;
-- lift passes touched=false (input_manager.cpp:L1085-L1107).
function TouchControlsMath.update(state: State, fingerId: number, x: number, y: number, touched: boolean): Edges
	local before: { [ButtonKind]: boolean } = {}
	for _, button in state.buttons do
		before[button.kind] = button.pressed
	end

	updateLinked(state, fingerId, x, y, touched)
	updateCaptured(state, fingerId, x, y, touched)

	local edges: Edges = { pressed = {}, released = {} }
	for _, button in state.buttons do
		if button.pressed and not before[button.kind] then
			edges.pressed[button.kind] = true
		elseif before[button.kind] and not button.pressed then
			edges.released[button.kind] = true
		end
	end
	return edges
end

function TouchControlsMath.readout(state: State): Readout
	local byKind: { [string]: Button } = {}
	for _, button in state.buttons do
		byKind[button.kind] = button
	end
	local function held(kind: string): boolean
		local button = byKind[kind]
		return button ~= nil and button.pressed
	end
	local function newestWins(kind: ButtonKind, opposite: ButtonKind, newest: ButtonKind?): boolean
		return held(kind) and not (held(opposite) and newest == opposite)
	end

	local wheel = byKind.steering
	local wheelActive = wheel ~= nil and wheel.pressed
	return {
		wheelActive = wheelActive,
		wheelAxisX = if wheelActive then wheel.axisX else 0.0,
		wheelAxisY = if wheelActive then wheel.axisY else 0.0,
		upDownAxisY = state.latchedUpDownY,
		accel = newestWins("up", "down", state.newestPedal),
		brake = newestWins("down", "up", state.newestPedal),
		steerLeft = newestWins("left", "right", state.newestSteer),
		steerRight = newestWins("right", "left", state.newestSteer),
		drift = held("drift"),
		nitro = held("nitro"),
		fire = held("fire"),
		lookBack = held("lookBack"),
		rescue = held("rescue"),
		escape = held("escape"),
	}
end

-- Tilt steering -------------------------------------------------------------

TouchControlsMath.STANDARD_GRAVITY = 9.80665
TouchControlsMath.TILT_FACTOR = 4.0 -- user_config.hpp:L578-L581
TouchControlsMath.MIN_TILT_FACTOR = 0.1 -- input_manager.cpp:L1236
TouchControlsMath.ORIENTATION_MULTIPLIER = 10.0 -- input_manager.cpp:L957
TouchControlsMath.ACCEL_SAMPLE_SEC = 1 / 30 -- multitouch_device.cpp:L189
local ACCEL_DISCARD_THRESHOLD = 4.0 -- multitouch_device.cpp:L525
local ACCEL_MULTIPLIER = 0.05 -- multitouch_device.cpp:L526
local ACCEL_CHANGE_THRESHOLD = 0.01 -- multitouch_device.cpp:L528
local GYRO_SPEED_THRESHOLD = 0.005 -- multitouch_device.cpp:L570
local GYRO_MAX_STEP_SEC = 0.5 -- multitouch_device.cpp:L576-L579
local GYRO_FALLBACK_STEP_SEC = 0.1
local MAX_ORIENTATION = math.pi / 2

-- Roblox device axes are +X screen-left, +Y out of the screen, +Z screen-up
-- (UserInputService:GetDeviceGravity). STK wants +X toward the screen bottom and +Y toward the
-- screen right, in m/s^2. Normalised because Roblox documents the magnitude as both 1 and 9.81.
function TouchControlsMath.gravityToStkAccel(gx: number, gy: number, gz: number): (number, number)
	local magnitude = math.sqrt(gx * gx + gy * gy + gz * gz)
	if magnitude < 1e-6 then
		return 0.0, 0.0
	end
	local scale = TouchControlsMath.STANDARD_GRAVITY / magnitude
	return -gz * scale, -gx * scale
end

-- input_manager.cpp:L1235-L1251
function TouchControlsMath.axisXFromAccelerometer(stkAccelY: number): number
	return stkAccelY / math.max(TouchControlsMath.TILT_FACTOR, TouchControlsMath.MIN_TILT_FACTOR)
end

-- input_manager.cpp:L1245, L1264
function TouchControlsMath.axisXFromOrientation(orientation: number): number
	return orientation
		* TouchControlsMath.ORIENTATION_MULTIPLIER
		/ math.max(TouchControlsMath.TILT_FACTOR, TouchControlsMath.MIN_TILT_FACTOR)
end

-- multitouch_device.cpp:L523-L560
function TouchControlsMath.orientationFromAccelerometer(orientation: number, x: number, y: number): number
	if math.abs(x) + math.abs(y) < ACCEL_DISCARD_THRESHOLD then
		return orientation
	end
	local angle = math.clamp(math.atan2(y, x), -MAX_ORIENTATION, MAX_ORIENTATION)
	local delta = math.clamp((angle - orientation) * ACCEL_MULTIPLIER, -ACCEL_CHANGE_THRESHOLD, ACCEL_CHANGE_THRESHOLD)
	return orientation + delta
end

-- multitouch_device.cpp:L568-L601. z is the turn rate about the out-of-screen axis in rad/s,
-- counter-clockwise positive.
function TouchControlsMath.orientationFromGyroscope(orientation: number, z: number, dtSec: number): number
	local step = if dtSec > GYRO_MAX_STEP_SEC then GYRO_FALLBACK_STEP_SEC else dtSec
	local angularSpeed = -z
	if math.abs(angularSpeed) < GYRO_SPEED_THRESHOLD then
		angularSpeed = 0.0
	end
	return math.clamp(orientation + angularSpeed * step, -MAX_ORIENTATION, MAX_ORIENTATION)
end

return TouchControlsMath
