--!strict
-- tests/VRSupport.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart VR support (docs/divergences.md "VR support"): physical look-back, steering wheel grab, camera bump toggle,
-- upper-body pose packets and the characterless-kart hand rules. Pure modules only: the Roblox glue needs a headset.

local InputMapper = require("../src/client/InputMapper")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local VRCameraMotion = require("../src/shared/vr/VRCameraMotion")
local VRHaptics = require("../src/shared/vr/VRHaptics")
local VRHeadTurn = require("../src/shared/vr/VRHeadTurn")
local VRIK = require("../src/shared/vr/VRIK")
local VRInput = require("../src/shared/vr/VRInput")
local VRPose = require("../src/shared/vr/VRPose")
local VRRules = require("../src/shared/vr/VRRules")
local VRTuning = require("../src/shared/vr/VRTuning")
local VRWheel = require("../src/shared/vr/VRWheel")

local KART_FORWARD = { x = 0, y = 0, z = -1 }

local function near(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

-- Gaze `deg` degrees to the right of the kart's forward vector, with some downward pitch.
local function gaze(deg: number): VRHeadTurn.Vec3
	local r = math.rad(deg)
	return { x = math.sin(r) * 0.95, y = -0.3, z = -math.cos(r) * 0.95 }
end

local function noButtons(): VRInput.Raw
	return { stickX = 0, triggerR2 = 0, triggerL2 = 0, buttons = {} }
end

local function ctx(overrides: { [string]: any }?): VRInput.Context
	local c: any = {
		mode = "both",
		wheelSteer = 0,
		wheelHeld = false,
		headTurnedBack = false,
	}
	for k, v in overrides or {} do
		c[k] = v
	end
	return c
end

-- Skeleton tables of every built-in kart.
local SKELETON_NAMES = {
	"adiumy",
	"amanda",
	"beastie",
	"emule",
	"gavroche",
	"gnu",
	"hexley",
	"kiki",
	"konqi",
	"nolok",
	"pidgin",
	"puffy",
	"sara_the_racer",
	"sara_the_wizard",
	"suzanne",
	"tux",
	"wilber",
	"xue",
}

local function skeleton(name: string): any
	return (require :: any)("../src/shared/kart/skeleton/" .. name)
end

local function handAt(x: number, y: number, z: number, grip: boolean): VRWheel.Hand
	return { pos = { x = x, y = y, z = z }, gripHeld = grip }
end

return {
	-- 1. Physical head turn ---------------------------------------------------------------------------------------
	{
		name = "VR head turn: under 105 degrees fires forward, 105 and beyond fires backward without Look Back",
		fn = function()
			near(VRTuning.LOOK_BACK_ENTER_DEG, 105, 0, "threshold")
			for _, deg in { 0, 45, 90, 104, 104.9 } do
				local angle = VRHeadTurn.horizontalAngleDeg(KART_FORWARD, gaze(deg)) :: number
				near(angle, deg, 0.01, "measured angle " .. deg)
				local state = VRHeadTurn.new()
				assert(VRHeadTurn.step(state, KART_FORWARD, gaze(deg)) == false, deg .. " deg stays forward")
				local out = VRInput.map(noButtons(), ctx({ headTurnedBack = state.lookingBack }))
				assert(not out.lookBackItems and not out.lookBackButton, "forward item fire at " .. deg)
			end
			for _, deg in { 105, 106, 135, 180, -120, -180 } do
				local state = VRHeadTurn.new()
				local yaw = VRHeadTurn.horizontalAngleDeg(KART_FORWARD, gaze(deg)) :: number
				assert(yaw >= 105 - 0.01, "unsigned angle " .. deg)
				assert(VRHeadTurn.step(state, KART_FORWARD, gaze(deg)) == true, deg .. " deg looks back")
				local out = VRInput.map(noButtons(), ctx({ headTurnedBack = state.lookingBack }))
				assert(out.lookBackItems, "items fire backward at " .. deg)
				assert(not out.lookBackButton, "the Look Back button was never pressed")
			end
		end,
	},
	{
		name = "VR head turn: a kart that has turned measures against its own forward; hysteresis; vertical gaze",
		fn = function()
			local forward = { x = 1, y = 0, z = 0 } -- kart heading +X
			local behind = { x = -0.9, y = -0.2, z = 0.1 }
			assert(VRHeadTurn.horizontalAngleDeg(forward, behind) :: number > 160, "behind a +X kart")
			local state = VRHeadTurn.new()
			assert(VRHeadTurn.step(state, KART_FORWARD, gaze(110)) == true, "enters at 110")
			assert(VRHeadTurn.step(state, KART_FORWARD, gaze(100)) == true, "holds between 95 and 105")
			assert(VRHeadTurn.step(state, KART_FORWARD, gaze(94)) == false, "releases below 95")
			-- Looking straight down has no heading: the flag keeps its last value.
			assert(VRHeadTurn.horizontalAngleDeg(KART_FORWARD, { x = 0.01, y = -1, z = 0.01 }) == nil, "no heading")
			assert(VRHeadTurn.step(state, KART_FORWARD, { x = 0.01, y = -1, z = 0.01 }) == false, "keeps last flag")
			assert(VRHeadTurn.step(state, KART_FORWARD, nil) == false, "untracked head clears the flag")
		end,
	},
	{
		name = "VR look back: the head turn reaches items but never the camera flip; the button flips both",
		fn = function()
			local headOnly = VRInput.map(noButtons(), ctx({ headTurnedBack = true }))
			assert(headOnly.lookBackItems and not headOnly.lookBackButton, "head turn = items only")
			local raw = noButtons()
			raw.buttons.ButtonY = true
			local button = VRInput.map(raw, ctx())
			assert(button.lookBackItems and button.lookBackButton, "Y = items and camera")
			-- Through the live mapper's combine: kartInput.lookBack carries the items, lookBack the camera.
			local function mapped(kart: any, camera: boolean): InputMapper.MappedInput
				return { kartInput = kart, reset = false, grantNitro = false, lookBack = camera }
			end
			local empty = mapped({ accel = 0, brake = false, steer = 0, drift = false, lookBack = false }, false)
			local combined = InputMapper.combine(
				empty,
				empty,
				empty,
				mapped({ accel = 0, brake = false, steer = 0, drift = false, lookBack = true }, false)
			)
			assert(combined.kartInput.lookBack == true, "items fire backward")
			assert(combined.lookBack == false, "view not flipped")
			local plain = InputMapper.combine(
				empty,
				empty,
				mapped({ accel = 0, brake = false, steer = 0, drift = false, lookBack = true }, true)
			)
			assert(plain.kartInput.lookBack == true and plain.lookBack == true, "other sources unchanged")
		end,
	},
	-- 2. Controls ---------------------------------------------------------------------------------------------------
	{
		name = "VR wheel: hand angle about the wheel axis maps to steer, with dead zone, lock and spring return",
		fn = function()
			local frame = VRWheel.makeFrame({ x = 0, y = 0, z = 0 }, 0) -- upright wheel for easy angles
			near(VRWheel.handAngleDeg(frame, { x = 0, y = 0.2, z = 0 }) :: number, 0, 1e-6, "top")
			near(VRWheel.handAngleDeg(frame, { x = 0.2, y = 0, z = 0 }) :: number, 90, 1e-6, "right")
			near(VRWheel.handAngleDeg(frame, { x = -0.2, y = 0, z = 0 }) :: number, -90, 1e-6, "left")
			assert(VRWheel.handAngleDeg(frame, { x = 0, y = 0, z = 0.3 }) == nil, "on the axis has no angle")
			near(VRWheel.angleToSteer(0), 0, 0, "centre")
			near(VRWheel.angleToSteer(VRTuning.WHEEL_DEADZONE_DEG), 0, 0, "inside the dead zone")
			near(VRWheel.angleToSteer(VRTuning.WHEEL_LOCK_DEG), 1, 1e-9, "full lock")
			near(VRWheel.angleToSteer(-VRTuning.WHEEL_LOCK_DEG), -1, 1e-9, "full lock left")
			near(VRWheel.angleToSteer(500), 1, 1e-9, "clamped")
			local half = (VRTuning.WHEEL_DEADZONE_DEG + VRTuning.WHEEL_LOCK_DEG) / 2
			near(VRWheel.angleToSteer(half), 0.5, 1e-9, "linear between")

			local wheel = VRWheel.new()
			local rad = 0.25
			local function onRim(deg: number, grip: boolean): VRWheel.Hand
				return handAt(rad * math.sin(math.rad(deg)), rad * math.cos(math.rad(deg)), 0, grip)
			end
			-- Squeeze at the top, then turn the hand 45 degrees clockwise: steer right.
			VRWheel.step(wheel, frame, { right = onRim(0, true) }, true, 1 / 90)
			assert(wheel.grabbing, "grabbed inside the zone")
			local steer = VRWheel.step(wheel, frame, { right = onRim(45, true) }, true, 1 / 90)
			near(wheel.angleDeg, 45, 1e-6, "wheel follows the hand")
			near(steer, VRWheel.angleToSteer(45), 1e-9, "steer from wheel angle")
			assert(steer > 0.4 and steer < 0.5, "right steer")
			-- Two hands: the wheel takes the mean of their rotations.
			VRWheel.step(wheel, frame, { left = onRim(-90, true), right = onRim(45, true) }, true, 1 / 90)
			local both = VRWheel.step(wheel, frame, { left = onRim(-70, true), right = onRim(65, true) }, true, 1 / 90)
			near(wheel.angleDeg, 45 + 20, 1e-6, "mean of both hands (+20 each from the right grab's 45)")
			assert(both > 0, "still steering right")
			-- Release: the wheel springs back to centre and the steer follows.
			VRWheel.step(wheel, frame, { right = onRim(65, false) }, true, 1 / 90)
			assert(not wheel.grabbing, "released")
			for _ = 1, 60 do
				VRWheel.step(wheel, frame, {}, true, 1 / 90)
			end
			near(wheel.angleDeg, 0, 1e-9, "centred again")
		end,
	},
	{
		name = "VR wheel: grab needs the grip inside the zone, wraps through 180, and detents click every 15 degrees",
		fn = function()
			local frame = VRWheel.makeFrame({ x = 0, y = 0, z = 0 }, 0)
			local wheel = VRWheel.new()
			-- Grip squeezed far from the wheel never grabs (it is a hop / drift press instead).
			VRWheel.step(wheel, frame, { right = handAt(2, 2, 2, true) }, true, 0.01)
			assert(not wheel.grabbing, "outside the zone")
			-- Wheel-grab disabled (Thumbstick mode): never grabs.
			VRWheel.step(wheel, frame, { right = handAt(0, 0.2, 0, true) }, false, 0.01)
			assert(not wheel.grabbing, "grab off")
			-- Hand crossing the bottom of the wheel keeps a continuous angle (no 360 degree jump).
			VRWheel.step(wheel, frame, { right = handAt(0.2, 0.01, 0, true) }, true, 0.01) -- ~87 degrees
			VRWheel.step(wheel, frame, { right = handAt(0.2, -0.01, 0, true) }, true, 0.01) -- ~93 degrees
			assert(wheel.angleDeg >= 0 and wheel.angleDeg <= VRTuning.WHEEL_LOCK_DEG, "stays in range")
			near(VRWheel.wrapDeg(190), -170, 1e-9, "wrap")
			near(VRWheel.wrapDeg(-190), 170, 1e-9, "wrap negative")
			local w2 = VRWheel.new()
			VRWheel.step(w2, frame, { right = handAt(0, 0.2, 0, true) }, true, 0.01)
			local _, _, crossed = VRWheel.step(
				w2,
				frame,
				{ right = handAt(0.2 * math.sin(math.rad(31)), 0.2 * math.cos(math.rad(31)), 0, true) },
				true,
				0.01
			)
			assert(crossed == 2, "two 15 degree detents between 0 and 31 degrees, got " .. crossed)
		end,
	},
	{
		name = "VR input: steering mode combines wheel and thumbstick; the layout maps the controller buttons",
		fn = function()
			near(VRRules.combineSteer("both", 0.7, true, -0.2), 0.7, 0, "both: wheel wins while held")
			near(VRRules.combineSteer("both", 0.7, false, -0.2), -0.2, 0, "both: stick otherwise")
			near(VRRules.combineSteer("wheel", 0.7, false, -0.2), 0, 0, "wheel only ignores the stick")
			near(VRRules.combineSteer("wheel", 0.7, true, -0.2), 0.7, 0, "wheel only")
			near(VRRules.combineSteer("stick", 0.7, true, -0.2), -0.2, 0, "stick only ignores the wheel")
			assert(
				VRRules.allowsWheel("both") and VRRules.allowsWheel("wheel") and not VRRules.allowsWheel("stick"),
				"wheel allowed in Both / Wheel Grab only"
			)
			assert(
				VRRules.allowsStick("both") and VRRules.allowsStick("stick") and not VRRules.allowsStick("wheel"),
				"stick allowed in Both / Thumbstick only"
			)

			local raw = noButtons()
			raw.stickX = 1
			raw.triggerR2 = 0.8
			raw.triggerL2 = 0.9
			raw.buttons = { ButtonB = true, ButtonX = true, ButtonA = true }
			local out = VRInput.map(raw, ctx())
			near(out.steer, 1, 1e-9, "thumbstick steer")
			near(out.accel, 0.8, 1e-9, "R2 gas")
			assert(out.brake, "L2 brake")
			assert(out.nitro and out.fire, "B nitro, X fire")
			assert(out.driftHeld, "A = drift / hop")
			assert(not out.lookBackButton and not out.rescue, "Y looks back, L3 rescues: neither pressed")
			-- Grabbing the wheel never drifts and never cancels a drift: R1 / L1 are not read as drift at all.
			raw.buttons = { ButtonR1 = true, ButtonL1 = true }
			local grab = VRInput.map(raw, ctx({ wheelHeld = true, wheelSteer = 0.3 }))
			assert(not grab.driftHeld, "a wheel grip is not a drift")
			near(grab.steer, 0.3, 1e-9, "wheel steers")
			raw.buttons = { ButtonA = true, ButtonR1 = true }
			assert(VRInput.map(raw, ctx({ wheelHeld = true, wheelSteer = 0.3 })).driftHeld, "A drifts while grabbing")
			raw.buttons = { ButtonR3 = true }
			local r3 = VRInput.map(raw, ctx())
			assert(not r3.driftHeld and not r3.lookBackButton and not r3.rescue, "R3 only recenters")
			raw.buttons = { ButtonY = true }
			assert(VRInput.map(raw, ctx()).lookBackButton, "Y = look back")
			raw.buttons = { ButtonL3 = true }
			assert(VRInput.map(raw, ctx()).rescue, "L3 = rescue")
			assert(VRInput.isFireButton("ButtonX") and not VRInput.isFireButton("ButtonA"), "X fires, A drifts")
			assert(not VRInput.isFireButton("ButtonB"), "B is nitro")
			assert(VRInput.isRescueButton("ButtonL3") and not VRInput.isRescueButton("ButtonR3"), "L3 rescues")
			assert(VRInput.isRecenterButton("ButtonR3") and not VRInput.isRecenterButton("ButtonL3"), "R3 recenters")
			near(VRInput.stickSteer(0.1), 0, 0, "dead zone")
		end,
	},
	{
		name = "VR settings: steering mode, haptics and camera motion default on and survive a sanitize round trip",
		fn = function()
			local def = SettingsSchema.defaults().vr
			assert(def.steeringMode == "both" and def.haptics == true and def.cameraMotion == true, "defaults")
			local saved = SettingsSchema.defaults()
			saved.vr.steeringMode = "wheel"
			saved.vr.haptics = false
			saved.vr.cameraMotion = false
			local back = SettingsSchema.sanitize(saved).vr
			assert(back.steeringMode == "wheel" and back.haptics == false and back.cameraMotion == false, "round trip")
			local junk =
				SettingsSchema.sanitize({ vr = { steeringMode = "teleport", haptics = "yes", cameraMotion = 3 } }).vr
			assert(junk.steeringMode == "both" and junk.haptics == true and junk.cameraMotion == true, "junk ignored")
			local old = SettingsSchema.sanitize({ ui = { fov = 80 } }).vr
			assert(old.steeringMode == "both" and old.cameraMotion == true, "old saves get the defaults")
			assert(SettingsSchema.getVrSteeringLabel("wheel") == "Wheel Grab", "label")
			assert(
				SettingsSchema.getVrSteeringLabel("stick") == "Thumbstick"
					and SettingsSchema.getVrSteeringLabel("both") == "Both",
				"labels"
			)
		end,
	},
	-- 3. Camera motion toggle ----------------------------------------------------------------------------------------
	{
		name = "VR camera motion: Off keeps the cockpit still, On bumps, lands and tilts",
		fn = function()
			local function drive(enabled: boolean): (number, number, number, number)
				local state = VRCameraMotion.new()
				local maxY, maxPitch, maxRoll = 0, 0, 0
				local airborne = true
				for i = 1, 240 do
					local t = i / 120
					local landing = i == 60
					if landing then
						airborne = false
					end
					local out = VRCameraMotion.step(state, {
						speedMps = 20 + (if i > 100 then 6 else 0), -- acceleration
						maxSpeedMps = 30,
						steer = 1, -- cornering
						onGround = not airborne,
						vyMps = if airborne then -12 else 0,
						suspension = { 0.2 + 0.05 * math.sin(t * 90), 0.2, 0.2 - 0.05 * math.sin(t * 90), 0.2 }, -- rough road
						skidTier = 0,
					}, 1 / 120, enabled)
					maxY = math.max(maxY, math.abs(out.y))
					maxPitch = math.max(maxPitch, math.abs(out.pitchDeg))
					maxRoll = math.max(maxRoll, math.abs(out.rollDeg))
				end
				return maxY, maxPitch, maxRoll, state.offset
			end
			local offY, offPitch, offRoll, offState = drive(false)
			near(offY, 0, 0, "Off: no suspension offset")
			near(offPitch, 0, 0, "Off: no pitch")
			near(offRoll, 0, 0, "Off: no roll")
			near(offState, 0, 0, "Off: spring stays at rest")
			local onY, onPitch, onRoll = drive(true)
			assert(onY > 0.002, "On: bumps move the camera, got " .. onY)
			assert(onY <= VRTuning.BUMP_MAX_OFFSET + 1e-9, "bounded vertical travel")
			assert(onPitch > 0.05 and onPitch <= VRTuning.BUMP_MAX_PITCH_DEG + 1e-9, "On: pitch, got " .. onPitch)
			assert(onRoll > 0.2 and onRoll <= VRTuning.BUMP_MAX_ROLL_DEG + 1e-9, "On: roll, got " .. onRoll)
		end,
	},
	{
		name = "VR camera motion: the landing and roughness readings the haptics use do not depend on the toggle",
		fn = function()
			for _, enabled in { true, false } do
				local state = VRCameraMotion.new()
				VRCameraMotion.step(state, {
					speedMps = 10,
					maxSpeedMps = 30,
					steer = 0,
					onGround = false,
					vyMps = -9,
					suspension = { 0.2, 0.2, 0.2, 0.2 },
					skidTier = 0,
				}, 1 / 60, enabled)
				local landed = VRCameraMotion.step(state, {
					speedMps = 10,
					maxSpeedMps = 30,
					steer = 0,
					onGround = true,
					vyMps = 0,
					suspension = { 0.1, 0.1, 0.1, 0.1 },
					skidTier = 0,
				}, 1 / 60, enabled)
				near(landed.landingSpeed, 9, 1e-9, "landing speed, enabled=" .. tostring(enabled))
				assert(landed.roughness > 0, "suspension travel reads as roughness")
			end
		end,
	},
	{
		name = "VR haptics: detents, landings, drift tiers, boosts and item hits vibrate; the toggle silences them",
		fn = function()
			local function frame(overrides: { [string]: any }?): VRHaptics.Frame
				local f: any = {
					skidTier = 0,
					nitroActive = false,
					zipperTriggered = false,
					itemHit = false,
					roughness = 0,
					landingSpeed = 0,
					wheelDetents = 0,
					leftOnWheel = false,
					rightOnWheel = false,
				}
				for k, v in overrides or {} do
					f[k] = v
				end
				return f
			end
			local state = VRHaptics.new()
			local l, r = VRHaptics.step(state, frame(), 1 / 60, true)
			assert(l == 0 and r == 0, "idle is silent")
			l, r = VRHaptics.step(state, frame({ wheelDetents = 1, rightOnWheel = true }), 1 / 60, true)
			assert(r > 0 and l == 0, "only the hand on the wheel feels the click")
			for _, trigger in
				{
					{ skidTier = 1 },
					{ skidTier = 2 },
					{ zipperTriggered = true },
					{ nitroActive = true },
					{ itemHit = true },
					{ landingSpeed = 8 },
					{ roughness = 400 },
				}
			do
				local s = VRHaptics.new()
				local a, b = VRHaptics.step(s, frame(trigger), 1 / 60, true)
				assert(a > 0 and b > 0, "vibrates for " .. next(trigger :: any))
				local c, d = VRHaptics.step(s, frame(trigger), 1 / 60, false)
				assert(c == 0 and d == 0, "haptics off silences " .. next(trigger :: any))
			end
			-- Pulses fade out.
			local fade = VRHaptics.new()
			VRHaptics.step(fade, frame({ itemHit = true }), 1 / 60, true)
			local la, ra = 1, 1
			for _ = 1, 60 do
				la, ra = VRHaptics.step(fade, frame({ itemHit = true }), 1 / 60, true)
			end
			assert(la == 0 and ra == 0, "the pulse ended while the hit state is still held")
		end,
	},
	-- 4. Pose replication ----------------------------------------------------------------------------------------------
	{
		name = "VR pose: a packet round-trips in 33 bytes and every field is clamped to what a seated driver can do",
		fn = function()
			local pose = VRPose.new()
			pose.headTracked = true
			pose.head = { 40, -20, 5 }
			pose.left = {
				tracked = true,
				onWheel = true,
				pos = { -0.3, -0.1, -0.5 },
				rot = { 10, 20, 30 },
			}
			pose.right = {
				tracked = true,
				onWheel = false,
				pos = { 0.3, 0.0, -0.4 },
				rot = { -10, 0, 90 },
			}
			pose.wheelDeg = -30
			local packet = VRPose.encode(pose)
			assert(buffer.len(packet) == VRPose.BYTES and VRPose.BYTES == 33, "33 bytes")
			local back = VRPose.decode(packet) :: VRPose.Pose
			assert(back ~= nil and back.headTracked, "decoded")
			for axis = 1, 3 do
				near(back.head[axis], pose.head[axis], 0.01, "head " .. axis)
				near(back.left.pos[axis], pose.left.pos[axis], 0.001, "left pos " .. axis)
				near(back.right.pos[axis], pose.right.pos[axis], 0.001, "right pos " .. axis)
				near(back.left.rot[axis], pose.left.rot[axis], 0.01, "left rot " .. axis)
				near(back.right.rot[axis], pose.right.rot[axis], 0.01, "right rot " .. axis)
			end
			assert(back.left.onWheel and not back.right.onWheel and back.left.tracked and back.right.tracked, "flags")
			near(back.wheelDeg, -30, 0.01, "wheel angle")

			-- Wrong size / type is rejected.
			assert(VRPose.decode(buffer.create(32)) == nil and VRPose.decode(buffer.create(34)) == nil, "size")
			assert(VRPose.decode("hello") == nil and VRPose.decode(nil) == nil and VRPose.decode({}) == nil, "type")

			-- A hostile pose is clamped, never propagated.
			local wild = VRPose.new()
			wild.headTracked = true
			wild.head = { 900, -500, 400 }
			wild.left.tracked = true
			wild.left.pos = { 50, -80, math.huge }
			wild.left.rot = { 0 / 0, 1e9, -1e9 }
			wild.right.pos = { -50, 80, -50 }
			wild.wheelDeg = 4000
			local clean = VRPose.decode(VRPose.encode(wild)) :: VRPose.Pose
			near(clean.head[1], VRTuning.HEAD_YAW_LIMIT_DEG, 0.01, "yaw clamp")
			near(clean.head[2], -VRTuning.HEAD_PITCH_LIMIT_DEG, 0.01, "pitch clamp")
			near(clean.head[3], VRTuning.HEAD_ROLL_LIMIT_DEG, 0.01, "roll clamp")
			for axis = 1, 3 do
				for _, hand in { clean.left, clean.right } do
					assert(hand.pos[axis] >= VRTuning.HAND_BOX_MIN[axis] - 1e-9, "hand inside the cockpit box (min)")
					assert(hand.pos[axis] <= VRTuning.HAND_BOX_MAX[axis] + 1e-9, "hand inside the cockpit box (max)")
					assert(hand.rot[axis] == hand.rot[axis] and math.abs(hand.rot[axis]) <= 180.01, "rotation finite")
				end
			end
			near(clean.wheelDeg, VRTuning.WHEEL_LOCK_DEG, 0.01, "wheel clamp")
		end,
	},
	{
		name = "VR pose: no pelvis, root or leg field exists, and the torso stays within its seated limits",
		fn = function()
			local pose = VRPose.new()
			for key in pose :: any do
				local k = string.lower(tostring(key))
				assert(
					not (
							string.find(k, "pelvis")
							or string.find(k, "hip")
							or string.find(k, "root")
							or string.find(k, "leg")
						),
					"field " .. k
				)
			end
			local extreme = VRPose.new()
			extreme.head = { 500, 500, 500 }
			local torso = VRPose.torsoFor(VRPose.sanitize(extreme))
			assert(math.abs(torso.twistDeg) <= VRTuning.TORSO_TWIST_LIMIT_DEG + 1e-9, "twist limit")
			assert(math.abs(torso.leanDeg) <= VRTuning.TORSO_LEAN_LIMIT_DEG + 1e-9, "lean limit")
			assert(math.abs(torso.sideDeg) <= VRTuning.TORSO_LEAN_LIMIT_DEG + 1e-9, "side limit")
			local level = VRPose.torsoFor(VRPose.new())
			assert(level.twistDeg == 0 and level.leanDeg == 0 and level.sideDeg == 0, "level head, level torso")
			local nodding = VRPose.new()
			nodding.head = { 30, 20, 0 }
			local t = VRPose.torsoFor(nodding)
			near(t.twistDeg, 30 * VRTuning.TORSO_FOLLOW, 1e-9, "torso follows part of the turn")
			-- Server rate limit and change detection.
			assert(
				VRPose.acceptsPacket(nil, 5) and not VRPose.acceptsPacket(5, 5.001) and VRPose.acceptsPacket(5, 5.05),
				"rate limit"
			)
			assert(not VRPose.differs(VRPose.new(), VRPose.new()), "identical poses are not resent")
			local moved = VRPose.new()
			moved.right.pos = { 0.1, 0, 0 }
			assert(VRPose.differs(VRPose.new(), moved), "a moved hand is sent")
		end,
	},
	{
		name = "VR rig: only upper-body joints are ever driven, on every kart skeleton",
		fn = function()
			local classes: { [string]: string } = {}
			for _, name in SKELETON_NAMES do
				local data = skeleton(name)
				local rows = data.joints
				local hasDriver = data.driver ~= nil
				local rig = VRRules.analyze(rows, hasDriver)
				classes[name] = rig.class
				local driven: { number } = {}
				if rig.head ~= nil then
					table.insert(driven, rig.head)
				end
				if rig.torso ~= nil then
					table.insert(driven, rig.torso)
				end
				if rig.neck ~= nil then
					assert(not VRRules.isLockedJoint(tostring(rows[rig.neck][1])), name .. " neck")
				end
				for _, chain in rig.chains do
					for _, joint in { chain.upper, chain.lower, chain.hand } do
						table.insert(driven, joint)
					end
				end
				for _, joint in rig.shoulders do
					table.insert(driven, joint)
				end
				for _, joint in rig.headFollowers do
					table.insert(driven, joint)
				end
				for _, joint in driven do
					local jointName = tostring(rows[joint][1])
					assert(
						not VRRules.isLockedJoint(jointName),
						name .. ": " .. jointName .. " is pelvis / leg / kart and must stay put"
					)
				end
				if rig.class == "ik" then
					assert(#rig.chains >= 2 and rig.head ~= nil, name .. " ik needs a head and two arms")
				end
			end
			assert(
				classes.konqi == "ik" and classes.tux == "ik" and classes.beastie == "ik",
				"characters with arms are posed"
			)
			assert(classes.adiumy ~= "ik", "a kart with no arm chain cannot be IK-posed (" .. classes.adiumy .. ")")
			for _, locked in
				{
					"DEF-HIPS",
					"DEF-THIGH.L",
					"DEF-SHIN.R",
					"DEF-FOOT.L",
					"DEF-TAIL01",
					"KART",
					"STEERING-WHEEL",
					"Steering Wheel",
					"hip.R",
				}
			do
				assert(VRRules.isLockedJoint(locked), locked .. " is locked")
			end
			for _, free in
				{
					"DEF-HEAD",
					"DEF-SPINE",
					"DEF-ARM.L",
					"DEF-FOREARM01.R",
					"DEF-HAND.L",
					"DEF-INDEX01.L",
					"Upper_Arm.R",
				}
			do
				assert(not VRRules.isLockedJoint(free), free .. " may be driven")
			end
		end,
	},
	{
		name = "VR arms: the character's own shoulder-elbow-hand chain is driven, never a finger, and left is smaller X",
		fn = function()
			local ikKarts = 0
			for _, name in SKELETON_NAMES do
				local data = skeleton(name)
				local rig = VRRules.analyze(data.joints, data.driver ~= nil)
				assert((rig :: any).fingers == nil, name .. ": no finger table exists")
				if rig.class == "ik" then
					ikKarts += 1
					assert(#rig.chains >= 2, name .. ": two arm chains")
					for _, chain in rig.chains do
						-- upper arm, forearm and hand are three different real bones of the skeleton
						assert(chain.upper ~= chain.lower and chain.lower ~= chain.hand, name .. ": three bones")
						for _, joint in { chain.upper, chain.lower, chain.hand } do
							local lower = string.lower(tostring(data.joints[joint][1]))
							for _, finger in { "thumb", "index", "finger", "pinky", "ring", "little" } do
								assert(
									string.find(lower, finger, 1, true) == nil,
									name .. ": " .. lower .. " is a finger"
								)
							end
						end
					end
				end
			end
			assert(ikKarts >= 8, "the character kart set stays IK-posed: " .. ikKarts)
			assert(VRRules.leftIsFirst(-0.4, 0.4) and not VRRules.leftIsFirst(0.4, -0.4), "side by geometry")
		end,
	},
	-- 5. Characterless karts -------------------------------------------------------------------------------------------
	{
		name = "VR characterless karts: hands are client-side only, never replicated or shown to other players",
		fn = function()
			for _, class in { "characterless", "rigidDriver", "headOnly" } do
				assert(VRRules.showLocalHands(class :: any, true), class .. ": local VR player sees gloves")
				assert(not VRRules.showLocalHands(class :: any, false), class .. ": nobody else does")
				assert(not VRRules.showRemoteHands(class :: any), class .. ": remote hands never drawn")
			end
			assert(not VRRules.showLocalHands("ik", true), "a posed character shows its own hands, not extra gloves")
			assert(
				not VRRules.replicatesPose("characterless") and not VRRules.replicatesPose("rigidDriver"),
				"no pose to send"
			)
			assert(VRRules.replicatesPose("ik") and VRRules.replicatesPose("headOnly"), "poseable characters replicate")
			assert(
				VRRules.hideLocalHead("ik", true)
					and VRRules.hideLocalHead("headOnly", true)
					and VRRules.hideLocalHead("rigidDriver", true),
				"head hidden locally"
			)
			assert(not VRRules.hideLocalHead("characterless", true), "nothing to hide")
			assert(not VRRules.hideLocalHead("ik", false), "other players keep seeing the head")
			assert(VRRules.classifyWithoutSkeleton(false) == "characterless", "no skeleton, no driver group")
			assert(VRRules.classifyWithoutSkeleton(true) == "rigidDriver", "rigid driver group")
			for _, name in { "puffy", "adiumy" } do
				local data = skeleton(name)
				local rig = VRRules.analyze(data.joints, data.driver ~= nil)
				assert(rig.class ~= "ik", name .. " cannot be IK-posed")
			end
			local puffy = skeleton("puffy")
			assert(VRRules.analyze(puffy.joints, false).class == "characterless", "puffy has no head or arms")
			assert(VRRules.analyze({}, false).class == "characterless", "empty rig")
		end,
	},
	-- 6. IK ---------------------------------------------------------------------------------------------------------------
	{
		name = "VR IK: the elbow keeps both bone lengths, the wrist reaches the target or stops at full extension",
		fn = function()
			local shoulder = { x = 0, y = 0, z = 0 }
			local pole = { x = 0, y = -1, z = 0 }
			local sol = VRIK.solveTwoBone(shoulder, { x = 0.2, y = 0, z = -0.35 }, 0.3, 0.3, pole)
			assert(sol.reached, "in reach")
			near(VRIK.length(VRIK.sub(sol.elbow, shoulder)), 0.3, 1e-9, "upper length")
			near(VRIK.length(VRIK.sub(sol.hand, sol.elbow)), 0.3, 1e-9, "lower length")
			near(VRIK.length(VRIK.sub(sol.hand, { x = 0.2, y = 0, z = -0.35 })), 0, 1e-9, "wrist on target")
			assert(sol.elbow.y < 0, "elbow bends toward the pole (down)")
			local far = VRIK.solveTwoBone(shoulder, { x = 0, y = 0, z = -5 }, 0.3, 0.3, pole)
			assert(not far.reached, "out of reach")
			assert(VRIK.length(far.hand) <= 0.6 + 1e-9, "stops at full extension")
			near(far.hand.z / -VRIK.length(far.hand), 1, 1e-6, "still points at the target")
			local degenerate = VRIK.solveTwoBone(
				shoulder,
				{ x = 0, y = 0, z = -0.4 },
				0.3,
				0.3,
				{ x = 0, y = 0, z = -1 }
			)
			assert(
				degenerate.elbow.x == degenerate.elbow.x and VRIK.length(degenerate.elbow) > 0,
				"pole along the reach line is handled"
			)
		end,
	},
}
