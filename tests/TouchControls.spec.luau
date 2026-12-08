--!strict
-- tests/TouchControls.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local InputMapper = require("../src/client/InputMapper")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local TouchControlsMath = require("../src/shared/input/TouchControlsMath")

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function assertNear(actual: number, expected: number, msg: string)
	if math.abs(actual - expected) > 1e-6 then
		error(string.format("%s: expected %f, got %f", msg, expected, actual), 2)
	end
end

type Kind = TouchControlsMath.ButtonKind

-- Non-overlapping boxes with gaps, laid out as on screen: wheel / arrows left, actions right
local RECTS: { [string]: TouchControlsMath.Rect } = {
	steering = { x = 0, y = 600, width = 200, height = 200 },
	upDown = { x = 0, y = 600, width = 100, height = 200 },
	left = { x = 0, y = 700, width = 90, height = 90 },
	right = { x = 110, y = 700, width = 90, height = 90 },
	up = { x = 700, y = 700, width = 80, height = 80 },
	down = { x = 700, y = 580, width = 80, height = 80 },
	escape = { x = 300, y = 0, width = 60, height = 60 },
	rescue = { x = 400, y = 0, width = 60, height = 60 },
	fire = { x = 850, y = 580, width = 80, height = 80 },
	nitro = { x = 1000, y = 580, width = 80, height = 80 },
	lookBack = { x = 850, y = 700, width = 80, height = 80 },
	drift = { x = 1000, y = 700, width = 80, height = 80 },
}

local function newModel(mode: TouchControlsMath.TouchControlsMode): TouchControlsMath.State
	local state = TouchControlsMath.new(TouchControlsMath.buttonsForMode(mode))
	for _, button in state.buttons do
		TouchControlsMath.setRect(state, button.kind, RECTS[button.kind])
	end
	return state
end

local function touch(state: TouchControlsMath.State, finger: number, kind: Kind, down: boolean?)
	local r = RECTS[kind]
	return TouchControlsMath.update(state, finger, r.x + r.width / 2, r.y + r.height / 2, down ~= false)
end

-- Comma-separated pressed buttons in a stable order
local function held(state: TouchControlsMath.State): string
	local names = {}
	for _, button in state.buttons do
		if button.pressed then
			table.insert(names, button.kind)
		end
	end
	table.sort(names)
	return table.concat(names, ",")
end

local tests = {}

table.insert(tests, {
	name = "holding drift and sliding onto nitro and fire holds them all; backing up releases newest first",
	fn = function()
		local s = newModel("steering_wheel")
		touch(s, 0, "drift")
		assertEqual(held(s), "drift", "touch down")
		touch(s, 0, "nitro")
		assertEqual(held(s), "drift,nitro", "slide onto nitro keeps drift")
		touch(s, 0, "fire")
		assertEqual(held(s), "drift,fire,nitro", "slide onto fire")
		touch(s, 0, "fire")
		assertEqual(held(s), "drift,fire,nitro", "moving inside the newest button changes nothing")
		touch(s, 0, "nitro")
		assertEqual(held(s), "drift,nitro", "back one step releases fire")
		touch(s, 0, "drift")
		assertEqual(held(s), "drift", "back to the origin")
		touch(s, 0, "drift", false)
		assertEqual(held(s), "", "lift clears")
		local readout = TouchControlsMath.readout(s)
		assertEqual(readout.drift or readout.nitro or readout.fire, false, "readout cleared")
	end,
})

table.insert(tests, {
	name = "returning to the first button releases the rest of the trail",
	fn = function()
		local s = newModel("steering_wheel")
		touch(s, 0, "drift")
		touch(s, 0, "nitro")
		touch(s, 0, "fire")
		touch(s, 0, "drift")
		assertEqual(held(s), "drift", "jump back to origin")
	end,
})

table.insert(tests, {
	name = "drift slides to look-back, stays latched over gaps, and a slide-in from empty space presses",
	fn = function()
		local s = newModel("steering_wheel")
		touch(s, 0, "drift")
		touch(s, 0, "lookBack")
		assertEqual(held(s), "drift,lookBack", "look back added")
		TouchControlsMath.update(s, 0, 500, 300, true)
		assertEqual(held(s), "drift,lookBack", "empty space keeps the latch")
		TouchControlsMath.update(s, 0, 500, 300, false)
		assertEqual(held(s), "", "lift in empty space clears")

		TouchControlsMath.update(s, 1, 500, 300, true)
		assertEqual(held(s), "", "touch down in empty space")
		local edges = touch(s, 1, "nitro")
		assertEqual(held(s), "nitro", "slide in presses")
		assertEqual(edges.pressed.nitro, true, "press edge")
		edges = touch(s, 1, "nitro", false)
		assertEqual(edges.released.nitro, true, "release edge")
	end,
})

table.insert(tests, {
	name = "button edges are inclusive",
	fn = function()
		local s = newModel("steering_wheel")
		local r = RECTS.drift
		TouchControlsMath.update(s, 0, r.x, r.y, true)
		assertEqual(held(s), "drift", "top-left corner")
		TouchControlsMath.update(s, 0, r.x, r.y, false)
		TouchControlsMath.update(s, 0, r.x + r.width, r.y + r.height, true)
		assertEqual(held(s), "drift", "bottom-right corner")
	end,
})

table.insert(tests, {
	name = "two fingers on one button hold it until both lift",
	fn = function()
		local s = newModel("steering_wheel")
		touch(s, 0, "drift")
		touch(s, 1, "drift")
		touch(s, 0, "drift", false)
		assertEqual(held(s), "drift", "second finger still holds")
		touch(s, 1, "drift", false)
		assertEqual(held(s), "", "released")
	end,
})

table.insert(tests, {
	name = "steering wheel finger and action finger do not interfere",
	fn = function()
		local s = newModel("steering_wheel")
		-- three quarters right, upper quarter: axisX 0.5, axisY -0.5
		TouchControlsMath.update(s, 0, 150, 650, true)
		local before = TouchControlsMath.readout(s)
		assertNear(before.wheelAxisX, 0.5, "axisX")
		assertNear(before.wheelAxisY, -0.5, "axisY")

		touch(s, 1, "drift")
		touch(s, 1, "nitro")
		local during = TouchControlsMath.readout(s)
		assertNear(during.wheelAxisX, 0.5, "axisX unchanged by action finger")
		assertNear(during.wheelAxisY, -0.5, "axisY unchanged by action finger")
		assertEqual(held(s), "drift,nitro,steering", "all held")

		touch(s, 1, "nitro", false)
		assertEqual(held(s), "steering", "action lift leaves the wheel")

		touch(s, 1, "drift")
		TouchControlsMath.update(s, 0, 150, 650, false)
		local after = TouchControlsMath.readout(s)
		assertEqual(after.wheelActive, false, "wheel released")
		assertNear(after.wheelAxisX, 0, "wheel centred")
		assertEqual(held(s), "drift", "wheel lift leaves drift")
	end,
})

table.insert(tests, {
	name = "a captured wheel finger keeps steering outside the wheel and still reaches linked buttons",
	fn = function()
		local s = newModel("steering_wheel")
		TouchControlsMath.update(s, 0, 100, 700, true)
		TouchControlsMath.update(s, 0, 400, 700, true)
		assertNear(TouchControlsMath.readout(s).wheelAxisX, 3.0, "unclamped axis")
		assertNear(InputMapper.touchSteerFromAxis(3.0), 1.0, "steering factor caps at 1")
		-- The two button layers are independent (multitouch_device.cpp:L272-L416)
		touch(s, 0, "nitro")
		assertEqual(held(s), "nitro,steering", "wheel plus nitro")
	end,
})

table.insert(tests, {
	name = "a finger sliding from drift onto the wheel holds both until it lifts",
	fn = function()
		local s = newModel("steering_wheel")
		touch(s, 0, "drift")
		TouchControlsMath.update(s, 0, 100, 700, true)
		-- STK lets any finger that moves over a non-linked button take it
		assertEqual(held(s), "drift,steering", "slide onto wheel")
		TouchControlsMath.update(s, 0, 100, 700, false)
		assertEqual(held(s), "", "one lift releases both")
	end,
})

table.insert(tests, {
	name = "reset clears pressed buttons, trails, axes and the slider latch",
	fn = function()
		local s = newModel("accelerometer")
		TouchControlsMath.update(s, 0, 50, 620, true)
		touch(s, 1, "drift")
		TouchControlsMath.reset(s)
		assertEqual(held(s), "", "nothing held")
		assertNear(TouchControlsMath.readout(s).upDownAxisY, 0, "latch cleared")
		touch(s, 2, "nitro")
		assertEqual(held(s), "nitro", "old trail is gone")
	end,
})

table.insert(tests, {
	name = "up-down slider latches its throttle after release",
	fn = function()
		local s = newModel("gyroscope")
		TouchControlsMath.update(s, 0, 50, 600, true)
		assertNear(TouchControlsMath.readout(s).upDownAxisY, -1, "top is full throttle")
		TouchControlsMath.update(s, 0, 50, 600, false)
		assertNear(TouchControlsMath.readout(s).upDownAxisY, -1, "latched")
		TouchControlsMath.update(s, 0, 50, 700, true)
		assertNear(TouchControlsMath.readout(s).upDownAxisY, 0, "centre stops")
	end,
})

table.insert(tests, {
	name = "pause reports one press edge while held",
	fn = function()
		local s = newModel("steering_wheel")
		assertEqual(touch(s, 0, "escape").pressed.escape, true, "first edge")
		assertEqual(touch(s, 0, "escape").pressed.escape, nil, "no repeat on move")
		assertEqual(touch(s, 0, "escape", false).pressed.escape, nil, "no edge on release")
	end,
})

table.insert(tests, {
	name = "opposite digital buttons follow the newest press",
	fn = function()
		local s = newModel("buttons")
		touch(s, 0, "left")
		touch(s, 1, "right")
		local r = TouchControlsMath.readout(s)
		assertEqual(r.steerRight, true, "right is newest")
		assertEqual(r.steerLeft, false, "left overridden")
		touch(s, 1, "right", false)
		assertEqual(TouchControlsMath.readout(s).steerLeft, true, "falls back to left")

		touch(s, 2, "up")
		touch(s, 3, "down")
		r = TouchControlsMath.readout(s)
		assertEqual(r.brake, true, "brake newest")
		assertEqual(r.accel, false, "accel overridden")
		touch(s, 3, "down", false)
		assertEqual(TouchControlsMath.readout(s).accel, true, "accel restored")
	end,
})

table.insert(tests, {
	name = "default layout is the steering wheel and exactly one layout group is visible per mode",
	fn = function()
		assertEqual(SettingsSchema.defaults().input.touch.controls, "steering_wheel", "default")
		assertEqual(#SettingsSchema.TOUCH_CONTROLS_ORDER, 4, "four modes")
		local expected = {
			steering_wheel = "steeringWheel",
			accelerometer = "upDownSlider",
			gyroscope = "upDownSlider",
			buttons = "arrowButtons",
		}
		for _, mode in SettingsSchema.TOUCH_CONTROLS_ORDER do
			local visible: { [string]: boolean } = TouchControlsMath.groupVisibility(mode) :: any
			local on = {}
			for group, isOn in visible do
				if isOn then
					table.insert(on, group)
				end
			end
			assertEqual(table.concat(on, ","), expected[mode], mode)

			local kinds = TouchControlsMath.buttonsForMode(mode)
			local families = 0
			for _, family in { "steering", "upDown", "left" } do
				if table.find(kinds, family :: any) then
					families += 1
				end
			end
			assertEqual(families, 1, mode .. " has one steering family")
			assertEqual(table.find(kinds, "up" :: Kind) ~= nil, mode == "buttons", mode .. " pedal buttons")
		end
	end,
})

table.insert(tests, {
	name = "settings keep valid touch modes, drop invalid ones and skip modes without sensors",
	fn = function()
		for _, mode in SettingsSchema.TOUCH_CONTROLS_ORDER do
			local s = SettingsSchema.sanitize({ input = { touch = { controls = mode } } })
			assertEqual(s.input.touch.controls, mode, "kept")
		end
		assertEqual(
			SettingsSchema.sanitize({ input = { touch = { controls = "joystick" } } }).input.touch.controls,
			"steering_wheel",
			"invalid"
		)
		-- Saves made before this setting existed
		assertEqual(SettingsSchema.sanitize({ input = {} }).input.touch.controls, "steering_wheel", "missing")

		local resolve = SettingsSchema.resolveTouchControls
		assertEqual(resolve("accelerometer", false, true), "steering_wheel", "no accelerometer")
		assertEqual(resolve("gyroscope", true, false), "steering_wheel", "no gyroscope")
		assertEqual(resolve("gyroscope", false, true), "steering_wheel", "gyroscope needs both")
		assertEqual(resolve("accelerometer", true, false), "accelerometer", "accelerometer only")
		assertEqual(resolve("buttons", false, false), "buttons", "buttons need no sensor")

		local nextMode = SettingsSchema.nextTouchControls
		assertEqual(nextMode("steering_wheel", true, true), "accelerometer", "cycle")
		assertEqual(nextMode("steering_wheel", false, false), "buttons", "skip tilt modes")
		assertEqual(nextMode("buttons", false, false), "steering_wheel", "wrap")
	end,
})

table.insert(tests, {
	name = "tilt filters match the STK constants",
	fn = function()
		local math_ = TouchControlsMath
		-- Upright landscape: gravity toward screen bottom, no steering
		local x, y = math_.gravityToStkAccel(0, 0, -1)
		assertNear(x, 9.80665, "vertical")
		assertNear(y, 0, "no lateral")
		-- Right side down (gravity toward screen right = -X) steers right in any unit
		local _, yRight = math_.gravityToStkAccel(-9.81, 0, 0)
		assertNear(yRight, 9.80665, "lateral right")
		assertNear(math_.axisXFromAccelerometer(2.0), 0.5, "accel / 4")
		assertNear(math_.axisXFromOrientation(0.2), 0.5, "orientation * 10 / 4")

		assertNear(math_.orientationFromAccelerometer(0.3, 1.0, 1.0), 0.3, "flat device ignored")
		assertNear(math_.orientationFromAccelerometer(0.0, 5.0, 5.0), 0.01, "change is capped")
		assertNear(math_.orientationFromAccelerometer(0.0, 9.8, 0.98), math.atan2(0.98, 9.8) * 0.05, "slow blend")

		assertNear(math_.orientationFromGyroscope(0.0, -1.0, 0.1), 0.1, "clockwise is positive")
		assertNear(math_.orientationFromGyroscope(0.2, 0.004, 0.1), 0.2, "slow drift ignored")
		assertNear(math_.orientationFromGyroscope(0.0, -1.0, 2.0), 0.1, "long gap uses 0.1 s")
		assertNear(math_.orientationFromGyroscope(1.5, -10.0, 0.1), math.pi / 2, "clamped")
	end,
})

table.insert(tests, {
	name = "layout readouts map to kart input",
	fn = function()
		local base = {
			wheelAxisX = 0.0,
			wheelAxisY = 0.0,
			wheelActive = false,
			accel = false,
			brake = false,
			drift = false,
			nitro = false,
			fire = false,
			lookBack = false,
		}
		local function mapped(extra: { [string]: any }): InputMapper.KartInput
			local state: any = table.clone(base)
			for k, v in extra do
				state[k] = v
			end
			return InputMapper.fromTouch(state, false).kartInput
		end
		assertNear(mapped({ steerLeft = true }).steer, -1, "left button")
		assertNear(mapped({ steerRight = true }).steer, 1, "right button")
		assertNear(mapped({ tiltAxisX = 0.5 }).steer, (0.5 - 0.1) / 0.9 / 0.8, "tilt uses STK factor")
		assertNear(mapped({ tiltAxisX = -0.05 }).steer, 0, "tilt deadzone")
		assertNear(mapped({ upDownAxisY = -1 }).accel, 1, "slider top")
		-- factor = (0.2 - 0.1) / 0.9 / 0.35 = 0.32: under the half-value brake threshold
		assertEqual(mapped({ upDownAxisY = 0.2 }).brake, false, "light pull does not brake")
		assertEqual(mapped({ upDownAxisY = 0.3 }).brake, true, "firm pull brakes")
		assertEqual(mapped({ upDownAxisY = 1 }).accel, 0, "braking has no throttle")
	end,
})

table.insert(tests, {
	name = "mobile fire button stays visible and active with horn glyph when item == nil, and shows item icon when held",
	fn = function()
		local empty = TouchControlsMath.computeFireButtonState(0, 0, false)
		assertEqual(empty.visible, true, "visible when item == nil")
		assertEqual(empty.active, true, "active when item == nil")
		assertEqual(empty.showBackground, true, "background visible when empty")
		assertEqual(empty.showHornGlyph, true, "horn glyph shown when empty")
		assertEqual(empty.showItemIcon, false, "item icon hidden when empty")
		assertEqual(empty.showCount, false, "count hidden when empty")

		local single = TouchControlsMath.computeFireButtonState(1, 1, false)
		assertEqual(single.visible, true, "visible when holding 1 item")
		assertEqual(single.active, true, "active when holding 1 item")
		assertEqual(single.showItemIcon, true, "item icon shown")
		assertEqual(single.showHornGlyph, false, "horn glyph hidden when holding item")
		assertEqual(single.showCount, false, "count hidden for single item")

		local stacked = TouchControlsMath.computeFireButtonState(2, 3, false)
		assertEqual(stacked.visible, true, "visible when holding stacked items")
		assertEqual(stacked.active, true, "active when holding stacked items")
		assertEqual(stacked.showItemIcon, true, "item icon shown for stack")
		assertEqual(stacked.showCount, true, "count shown for stack > 1")
	end,
})

table.insert(tests, {
	name = "ball cam button presses once per tap and is inert without a rect (outside soccer)",
	fn = function()
		for _, mode: any in { "steering_wheel", "accelerometer", "gyroscope", "buttons" } do
			assertEqual(table.find(TouchControlsMath.buttonsForMode(mode), "ballCam") ~= nil, true, mode)
		end
		local state = TouchControlsMath.new(TouchControlsMath.buttonsForMode("steering_wheel"))
		assertEqual(TouchControlsMath.update(state, 1, 5, 5, true).pressed.ballCam, nil, "no rect, no press")
		TouchControlsMath.update(state, 1, 5, 5, false)
		TouchControlsMath.setRect(state, "ballCam", { x = 0, y = 0, width = 10, height = 10 })
		assertEqual(TouchControlsMath.update(state, 1, 5, 5, true).pressed.ballCam, true, "press edge")
		assertEqual(TouchControlsMath.update(state, 1, 6, 6, true).pressed.ballCam, nil, "no repeat while held")
		assertEqual(TouchControlsMath.update(state, 1, 6, 6, false).released.ballCam, true, "released")
	end,
})

return tests
