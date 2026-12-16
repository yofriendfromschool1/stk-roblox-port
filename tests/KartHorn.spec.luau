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
local VRHornPad = require("../src/shared/vr/VRHornPad")
local VRTuning = require("../src/shared/vr/VRTuning")
local VRWheel = require("../src/shared/vr/VRWheel")

local function check(condition: boolean, msg: string)
	if not condition then
		error(msg)
	end
end

local DT = 1 / 90
-- The tilted wheel of the game, at the origin.
local FRAME = VRWheel.makeFrame({ x = 0, y = 0, z = 0 })
local RIM = VRTuning.CHARACTERLESS_WHEEL_RADIUS

-- A point at `x` / `y` in the wheel plane and `depth` toward the driver.
local function at(x: number, y: number, depth: number?): VRWheel.Vec3
	local tilt = math.rad(VRTuning.WHEEL_TILT_DEG)
	local d = depth or 0
	return { x = x, y = y * math.cos(tilt) + d * math.sin(tilt), z = -y * math.sin(tilt) + d * math.cos(tilt) }
end

local function padHand(pos: VRWheel.Vec3, grabbing: boolean?): VRHornPad.Hand
	return { pos = pos, tracked = true, grabbing = grabbing == true }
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
		check(VRTuning.HORN_PAD_RADIUS + VRTuning.HORN_PAD_EXIT_MARGIN < RIM, "pad sits inside the rim")
		check(VRTuning.HORN_PAD_RADIUS < VRTuning.WHEEL_GRAB_RADIUS, "pad sits inside the grab zone")

		for _, rim in { at(RIM, 0), at(-RIM, 0), at(0, RIM), at(0, -RIM) } do
			check(not VRWheel.inHub(FRAME, rim), "the rim is not the hub")
		end
		check(VRWheel.inHub(FRAME, at(0, 0)), "centre")
		check(VRWheel.inHub(FRAME, at(0.05, -0.05, 0.1)), "pressed from the driver's side")
		check(not VRWheel.inHub(FRAME, at(0, 0, 0.3)), "hand in front of the chest")
		check(not VRWheel.inHub(FRAME, at(0, 0, -0.3)), "hand beyond the dash")

		local wheel, pad = VRWheel.new(), VRHornPad.new()
		VRWheel.step(wheel, FRAME, { left = { pos = at(-RIM, 0), gripHeld = true } }, true, DT)
		check(wheel.grabs.left ~= nil, "rim grab")
		local left, right = VRHornPad.step(pad, FRAME, { left = padHand(at(-RIM, 0), true) }, 1)
		check(not left and not right, "gripping the rim is silent")

		-- The other hand presses the centre, even with its fist closed: the hub is not a grab.
		VRWheel.step(wheel, FRAME, {
			left = { pos = at(-RIM, 0), gripHeld = true },
			right = { pos = at(0, 0, 0.05), gripHeld = true },
		}, true, DT)
		check(wheel.grabs.right == nil, "the hub cannot be grabbed")
		left, right = VRHornPad.step(pad, FRAME, {
			left = padHand(at(-RIM, 0), true),
			right = padHand(at(0, 0, 0.05), false),
		}, 1.1)
		check(right and not left, "right hand tapped")
		check(honk(SfxEvents.createHornTracker(), left or right, DT), "honks with the item held")

		-- A rim grab dragged across the hub stays steering, and letting go there is not a tap.
		local dragged = VRHornPad.new()
		VRHornPad.step(dragged, FRAME, { left = padHand(at(-RIM, 0), true) }, 2)
		check(not VRHornPad.step(dragged, FRAME, { left = padHand(at(0, 0), true) }, 2.1), "still gripping")
		check(not VRHornPad.step(dragged, FRAME, { left = padHand(at(0, 0), false) }, 2.2), "released on the hub")
	end,
})

table.insert(tests, {
	name = "VR: a hand resting on the hub honks once; it must leave and wait out the cooldown to honk again",
	fn = function()
		local pad = VRHornPad.new()
		local taps = 0
		local function step(pos: VRWheel.Vec3, now: number, tracked: boolean?)
			local _, right = VRHornPad.step(pad, FRAME, {
				right = { pos = pos, tracked = tracked ~= false, grabbing = false },
			}, now)
			if right then
				taps += 1
			end
		end
		for i = 0, 200 do
			step(at(0, 0), i * DT)
		end
		check(taps == 1, "held in the hub: one honk, got " .. taps)
		-- Jitter on the pad's edge and a tracking dropout are not new taps.
		step(at(VRTuning.HORN_PAD_RADIUS + 0.01, 0), 3.0)
		step(at(0, 0), 3.1)
		step(at(0, 0), 3.2, false)
		step(at(0, 0), 3.3)
		check(taps == 1, "no retrigger from jitter or dropout, got " .. taps)
		-- Out and back in: a new tap; again too soon: swallowed by the cooldown, and not replayed later.
		step(at(RIM, 0), 4.0)
		step(at(0, 0), 4.1)
		step(at(RIM, 0), 4.2)
		step(at(0, 0), 4.3)
		step(at(0, 0), 4.9)
		check(taps == 2, "cooldown, got " .. taps)
		step(at(RIM, 0), 5.0)
		step(at(0, 0), 5.1)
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
		local frame: VRHaptics.Frame = {
			skidTier = 0,
			nitroActive = false,
			zipperTriggered = false,
			itemHit = false,
			roughness = 0,
			landingSpeed = 0,
			wheelDetents = 0,
			leftOnWheel = false,
			rightOnWheel = false,
			hornRight = true,
		}
		local left, right = VRHaptics.step(VRHaptics.new(), frame, DT, true)
		check(left == 0 and right > 0, "right only")
		left, right = VRHaptics.step(VRHaptics.new(), frame, DT, false)
		check(left == 0 and right == 0, "haptics off")
	end,
})

return tests
