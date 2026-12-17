--!strict
-- tests/KartHorn.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart kart horn button and VR wheel-hub pad (docs/divergences.md "Kart horn button").

local InputMapper = require("../src/client/InputMapper")
local ItemTuning = require("../src/shared/ItemTuning")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local SfxEvents = require("../src/shared/audio/SfxEvents")
local TouchControlsMath = require("../src/shared/input/TouchControlsMath")
local VRHaptics = require("../src/shared/vr/VRHaptics")
local VRWheel = require("../src/shared/vr/VRWheel")

local function check(condition: boolean, msg: string)
	if not condition then
		error(msg)
	end
end

local DT = 1 / 90
-- A wheel 0.42 ahead of the driver's eye; points are given in its plane, `depth` toward the driver.
local MOUNT = VRWheel.mount(vector.create(0, 0, -0.42), vector.create(0, 0.3, 0), VRWheel.RADIUS, 1)
local RIM = VRWheel.RADIUS
local HUB = VRWheel.hornRadius(MOUNT)

local function at(x: number, y: number, depth: number?): vector
	return MOUNT.center + MOUNT.right * x + MOUNT.up * y + MOUNT.normal * (depth or 0)
end

local function honk(tracker: SfxEvents.HornTracker, honkPressed: boolean, dt: number): boolean
	return SfxEvents.stepHorn(tracker, {
		fireDown = false,
		honkPressed = honkPressed,
		heldPowerup = ItemTuning.POWERUP_BOWLING,
		heldPowerupCount = 3,
		racePhase = "RACE_PHASE",
	}, dt)
end

local tests = {}

table.insert(tests, {
	name = "horn action honks while a powerup is held and never raises the fire input",
	fn = function()
		local defaults = SettingsSchema.defaults().input
		check(defaults.keyboard.horn == "H", "keyboard default")
		check(defaults.gamepad.horn == "DPadDown", "gamepad default")
		for _, map in { defaults.keyboard :: any, defaults.gamepad :: any } do
			local used: { [string]: string } = {}
			for action, name in map :: { [string]: string } do
				check(used[name] == nil, name .. " bound twice (" .. action .. ")")
				used[name] = action
			end
		end

		-- The horn keys are not part of the kart input, so nothing can fire or spend the held item.
		local key = InputMapper.fromKeyboard({ H = true }, false, false, defaults.keyboard)
		check(key.kartInput.fire ~= true, "H does not fire")
		local pad = InputMapper.fromGamepad(
			{ thumbstick1X = 0, triggerR2 = 0, triggerL2 = 0 },
			{ DPadDown = true },
			false,
			defaults.gamepad
		)
		check(pad.kartInput.fire ~= true and not pad.reset, "DPadDown does not fire or rescue")

		local tracker = SfxEvents.createHornTracker()
		local input: any = {
			fireDown = true,
			heldPowerup = ItemTuning.POWERUP_BOWLING,
			heldPowerupCount = 3,
			racePhase = "RACE_PHASE",
		}
		check(not SfxEvents.stepHorn(tracker, input, DT), "Fire with an item uses the item, no horn")
		check(honk(tracker, true, 1), "Horn honks with the item still held")

		SfxEvents.resetHornTracker(tracker)
		check(
			SfxEvents.stepHorn(tracker, { fireDown = false, honkPressed = true, inputSuppressed = true }, DT),
			"item suppression does not mute the Horn action"
		)
		SfxEvents.resetHornTracker(tracker)
		check(
			not SfxEvents.stepHorn(tracker, { fireDown = false, honkPressed = true, raceFinished = true }, DT),
			"finished karts stay quiet"
		)
	end,
})

table.insert(tests, {
	name = "saved horn bindings survive sanitize, old saves get the default, touch keeps a horn button",
	fn = function()
		local old = SettingsSchema.sanitize({ input = { keyboard = { fire = "Q" }, gamepad = {} } })
		check(old.input.keyboard.horn == "H", "filled in")
		local rebound =
			SettingsSchema.sanitize({ input = { keyboard = { horn = "E" }, gamepad = { horn = "ButtonR3" } } })
		check(rebound.input.keyboard.horn == "E" and rebound.input.gamepad.horn == "ButtonR3", "kept")
		for _, mode in SettingsSchema.TOUCH_CONTROLS_ORDER do
			check(table.find(TouchControlsMath.buttonsForMode(mode), "horn") ~= nil, mode)
		end
		local state = TouchControlsMath.new(TouchControlsMath.buttonsForMode("steering_wheel"))
		TouchControlsMath.setRect(state, "horn", { x = 0, y = 0, width = 10, height = 10 })
		local edges = TouchControlsMath.update(state, 1, 5, 5, true)
		check(edges.pressed.horn == true and edges.pressed.fire == nil, "horn press edge, no fire")
	end,
})

table.insert(tests, {
	name = "VR: a hand on the hub taps the horn while a powerup is held, a hand gripping the rim does not",
	fn = function()
		check(HUB < RIM - VRWheel.GRAB_RADIUS + 0.06, "the pad sits inside the rim")
		local wheel, horn = VRWheel.new(), VRWheel.newHorn()
		local function step(left: vector, right: vector, grips: { number }): (boolean, boolean)
			VRWheel.solve(wheel, MOUNT, {
				VRWheel.projectHand(MOUNT, left, true, grips[1]),
				VRWheel.projectHand(MOUNT, right, true, grips[2]),
			}, DT, { lock = 125, sensitivity = 1, deadzone = 3 })
			return VRWheel.stepHorn(horn, wheel, MOUNT, { left, right }, { true, true }, DT)
		end
		step(at(-RIM, 0), at(RIM, 0), { 1, 0 })
		check(wheel.held[1] and not wheel.held[2], "rim grab")
		-- The other hand presses the centre.
		local left, right = step(at(-RIM, 0), at(0, 0, 0.04), { 1, 0 })
		check(right and not left, "right hand tapped")
		check(honk(SfxEvents.createHornTracker(), left or right, DT), "honks with the item held")
		-- A rim grab dragged across the hub stays steering.
		for _ = 1, 40 do
			step(at(-RIM, 0), at(RIM, 0), { 1, 0 })
		end
		local dragged = step(at(0, 0), at(RIM, 0), { 1, 0 })
		check(not dragged, "still gripping")
		-- pressed from too far away, or beyond the dash
		local far = VRWheel.newHorn()
		VRWheel.stepHorn(far, VRWheel.new(), MOUNT, { at(0, 0, 0.3), at(0, 0, -0.3) }, { true, true }, DT)
		local l, r = VRWheel.stepHorn(far, VRWheel.new(), MOUNT, { at(0, 0, 0.3), at(0, 0, -0.3) }, { true, true }, DT)
		check(not l and not r, "in front of the chest or beyond the dash")
	end,
})

table.insert(tests, {
	name = "VR: a hand resting on the hub honks once; it must leave and wait out the cooldown to honk again",
	fn = function()
		local wheel, horn = VRWheel.new(), VRWheel.newHorn()
		local taps = 0
		local function step(pos: vector, seconds: number, tracked: boolean?)
			for _ = 1, math.max(1, math.floor(seconds / DT)) do
				local _, right = VRWheel.stepHorn(
					horn,
					wheel,
					MOUNT,
					{ at(-RIM, 0), pos },
					{ true, tracked ~= false },
					DT
				)
				if right then
					taps += 1
				end
			end
		end
		step(at(RIM, 0), 0.5)
		step(at(0, 0), 2)
		check(taps == 1, "held in the hub: one honk, got " .. taps)
		-- Jitter on the pad's edge and a tracking dropout are not new taps.
		step(at(HUB * 1.1, 0), 0.1)
		step(at(0, 0), 0.5)
		step(at(0, 0), 0.1, false)
		step(at(0, 0), 0.5)
		check(taps == 1, "no retrigger from jitter or dropout, got " .. taps)
		-- Out and back in: a new tap; again too soon: swallowed by the cooldown, and not replayed later.
		step(at(RIM, 0), 0.1)
		step(at(0, 0), 0.05)
		step(at(RIM, 0), 0.05)
		step(at(0, 0), 0.6)
		check(taps == 2, "cooldown, got " .. taps)
		step(at(RIM, 0), 0.1)
		step(at(0, 0), 0.1)
		check(taps == 3, "after the cooldown, got " .. taps)
	end,
})

table.insert(tests, {
	name = "horn spam is limited on the client and on the server",
	fn = function()
		local tracker = SfxEvents.createHornTracker()
		local client = 0
		local server, lastSec = 0, -10.0
		-- A press on every frame for two seconds, as a modified client would send it.
		for i = 0, 179 do
			if honk(tracker, true, DT) then
				client += 1
			end
			local now = i * DT
			if SfxEvents.serverAllowsHorn(lastSec, now) then
				lastSec = now
				server += 1
			end
		end
		check(client <= 4, "client cooldown, got " .. client)
		check(server <= 5, "server rate limit, got " .. server)
		check(SfxEvents.HORN_SERVER_MIN_INTERVAL_SEC < SfxEvents.HORN_COOLDOWN_SEC, "jitter headroom")
	end,
})

table.insert(tests, {
	name = "VR: the horn tap buzzes only the hand that tapped",
	fn = function()
		local frame: VRHaptics.Input = {
			wheelMode = true,
			held = { false, false },
			wheelAngle = 0,
			wheelLock = 125,
			roughness = 0,
			drifting = false,
			driftReady = false,
			speedMps = 0,
			boosting = false,
			impact = 0,
			horn = { false, true },
		}
		local left, right = VRHaptics.step(VRHaptics.new(), frame, DT, 1)
		check(left == 0 and right > 0, "right only")
		left, right = VRHaptics.step(VRHaptics.new(), frame, DT, 0)
		check(left == 0 and right == 0, "haptics off")
	end,
})

return tests
