--!strict
-- tests/VRSupport.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- VR port of stk-vr-1.5 (docs/divergences.md "VR support"): the settings, the steering wheel and comfort logic (with
-- the reference's own self-tests, vr_wheel.cpp:L493-L591 and vr_comfort.cpp:L195-L365), the controller layout,
-- haptics, head turn, pose packets and the arm solver on every built-in kart skeleton. Pure modules only.

local InputMapper = require("../src/client/InputMapper")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local VRArmSolve = require("../src/shared/vr/VRArmSolve")
local VRComfort = require("../src/shared/vr/VRComfort")
local VRHaptics = require("../src/shared/vr/VRHaptics")
local VRHeadTurn = require("../src/shared/vr/VRHeadTurn")
local VRInput = require("../src/shared/vr/VRInput")
local VRKartCockpit = require("../src/shared/vr/VRKartCockpit")
local VRPose = require("../src/shared/vr/VRPose")
local VRRules = require("../src/shared/vr/VRRules")
local VRSettingsModel = require("../src/shared/vr/VRSettingsModel")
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

local function raw(buttons: { [string]: boolean }?): VRInput.Raw
	return { stickX = 0, stickY = 0, triggerR2 = 0, triggerL2 = 0, buttons = buttons or {} }
end

local function ctx(overrides: { [string]: any }?): VRInput.Context
	local c: any = { steeringMode = 0, recenterButton = 0, wheelSteer = 0, headTurnedBack = false }
	for k, v in overrides or {} do
		c[k] = v
	end
	return c
end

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

-- The reference's WheelDriver (vr_wheel.cpp:L412-L474): hands as angles on the rim, the kart moving under them.
local function wheelDriver(radius: number, sensitivity: number)
	local eye = vector.create(0, 0.55, 0)
	local mount = VRWheel.mount(vector.create(0, 0.29, -0.18), eye, radius, 1)
	local d = {
		wheel = VRWheel.new(),
		mount = mount,
		angle = { 180, 0 }, -- counter clockwise
		radial = { radius, radius },
		grip = { 0, 0 },
		tracked = { true, true },
	}
	function d.frame()
		local hands = {}
		for h = 1, 2 do
			local a = math.rad(d.angle[h])
			local p = mount.center + mount.right * (math.cos(a) * d.radial[h]) + mount.up * (math.sin(a) * d.radial[h])
			hands[h] = VRWheel.projectHand(mount, p, d.tracked[h], d.grip[h])
		end
		VRWheel.solve(d.wheel, mount, hands, 1 / 90, { lock = 115, sensitivity = sensitivity, deadzone = 3 })
	end
	function d.hold(frames: number)
		for _ = 1, frames do
			d.frame()
		end
	end
	-- turns the hands in `mask` clockwise by `deg`
	function d.turn(mask: number, deg: number, frames: number?)
		local n = frames or 90
		for _ = 1, n do
			for h = 1, 2 do
				if bit32.band(mask, h) ~= 0 then
					d.angle[h] -= deg / n
				end
			end
			d.frame()
		end
	end
	function d.take(mask: number)
		for h = 1, 2 do
			if bit32.band(mask, h) ~= 0 then
				d.grip[h] = 0.9
			end
		end
		d.frame()
	end
	function d.centred(what: string)
		near(d.wheel.angleDeg, 0, 0.01, what .. ": angle")
		near(d.wheel.steer, 0, 0.001, what .. ": steer")
	end
	return d
end

local DT = 1 / 90

local function chassis(yaw: number, pitchDeg: number, rollDeg: number)
	local p, r = math.rad(pitchDeg), math.rad(rollDeg)
	local f = vector.create(math.sin(yaw) * math.cos(p), math.sin(p), -math.cos(yaw) * math.cos(p))
	local s = vector.normalize(vector.cross(f, vector.create(0, 1, 0)))
	local o = vector.cross(s, f)
	return { f = f, u = o * math.cos(r) + s * math.sin(r), r = s * math.cos(r) - o * math.sin(r) }
end

local function comfortOptions(lock: number, pitch: number, damping: number, fade: boolean, spin: boolean)
	return {
		vr_horizon_lock = lock,
		vr_pitch_stabilization = pitch,
		vr_vertical_damping = damping,
		vr_crash_fade = fade,
		vr_spin_limit = spin,
	}
end

local function view(
	state: VRComfort.State,
	k: { r: vector, u: vector, f: vector },
	at: vector,
	velocity: vector,
	animation: boolean,
	opts: VRComfort.Options
): VRComfort.View
	return VRComfort.update(state, DT, {
		velocity = velocity,
		animation = animation,
		right = k.r,
		up = k.u,
		forward = k.f,
		origin = at,
		anchor = at,
	}, opts)
end

local function wrap(a: number): number
	return (a + math.pi) % (2 * math.pi) - math.pi
end

return {
	{
		name = "VR settings: reference names, defaults and ranges; comfort is off by default",
		fn = function()
			local d = VRSettingsModel.defaults()
			assert(d.vr_steering_mode == 0 and d.vr_wheel_lock == 125 and d.vr_wheel_deadzone == 3, "wheel")
			assert(d.vr_wheel_sensitivity == 1 and d.vr_haptics == 1 and d.vr_lookback_yaw == 115, "driving")
			assert(d.vr_world_scale == 1 and d.vr_seat_height == 0 and d.vr_wind_volume == 0.6, "seat and audio")
			assert(d.vr_mirrors == 2 and d.vr_hud_mode == 0 and d.vr_hud_opacity == 0.35, "mirror and HUD")
			for _, key in
				{
					"vr_vignette",
					"vr_horizon_lock",
					"vr_pitch_stabilization",
					"vr_vertical_damping",
					"vr_bumps",
				}
			do
				assert((d :: any)[key] == 0, key .. " off")
			end
			for _, key in { "vr_crash_fade", "vr_spin_limit", "vr_reduce_effects", "vr_reference_marks" } do
				assert((d :: any)[key] == false, key .. " off")
			end
			local columns = { 0, 0, 0 }
			for _, row in VRSettingsModel.ROWS do
				columns[row.column] += 1
				assert((d :: any)[row.key] ~= nil, "row without a setting " .. row.key)
				-- stepping far either way stays on the screen's range
				local v: any = (d :: any)[row.key]
				for _ = 1, 100 do
					v = VRSettingsModel.stepped(row, v, 1)
				end
				assert(type(VRSettingsModel.label(row, v)) == "string", row.key)
				local saved = table.clone(d) :: any
				saved[row.key] = v
				assert((VRSettingsModel.sanitize(saved) :: any)[row.key] == v, "top of " .. row.key .. " survives")
			end
			assert(columns[1] >= 10 and columns[2] == 9 and columns[3] >= 10, "three columns")
			near(VRSettingsModel.headScale(d), 0.3, 1e-9, "HeadScale at world scale 1")
		end,
	},
	{
		name = "VR settings: old OpenKart saves migrate; the single mirror's Off means no mirrors",
		fn = function()
			local old = SettingsSchema.sanitize({
				vr = { steeringMode = "stick", haptics = false, cameraMotion = true, headScale = 0.24 },
				graphics = { rearViewMirror = "off" },
			})
			assert(old.vr.vr_steering_mode == 1 and old.vr.vr_haptics == 0, "steering and haptics")
			near(old.vr.vr_world_scale, 1.25, 1e-9, "HeadScale 0.24 = world scale 1.25")
			assert(old.vr.vr_mirrors == 0, "mirror off carried over")
			-- once saved in the new form, the stale graphics key no longer wins
			local saved: any = { vr = old.vr, graphics = { rearViewMirror = "off" } }
			saved.vr.vr_mirrors = 1
			assert(SettingsSchema.sanitize(saved).vr.vr_mirrors == 1, "new setting is authoritative")
			assert(SettingsSchema.sanitize({ vr = { vr_wheel_lock = 9999 } }).vr.vr_wheel_lock == 270, "clamped")
			assert(SettingsSchema.sanitize({ vr = "junk" }).vr.vr_wheel_lock == 125, "junk")
		end,
	},
	{
		name = "VR wheel (reference self-test): lock, unwrapping and return to centre with one or two hands",
		fn = function()
			for _, radius in { 0.09, 0.15 } do
				for mask = 1, 3 do
					for _, dir in { 1, -1 } do
						local d = wheelDriver(radius, 1)
						d.take(mask)
						d.turn(mask, 220 * dir)
						d.hold(200)
						near(d.wheel.angleDeg, 115 * dir, 0.01, "at the lock")
						d.turn(mask, -220 * dir)
						d.hold(100)
						d.centred("back from past the lock")
						d.turn(mask, -220 * dir)
						d.turn(mask, 440 * dir)
						d.turn(mask, -220 * dir)
						d.hold(100)
						d.centred("lock to lock and home")
					end
				end
			end
			local saw = wheelDriver(0.09, 1.5)
			saw.take(3)
			for _ = 1, 100 do
				saw.turn(3, 173, 37)
				saw.turn(3, -173, 53)
			end
			saw.hold(60)
			saw.centred("9000 frames of sawing")
		end,
	},
	{
		name = "VR wheel (reference self-test): grip glitches, letting go past the lock, joining, spring back, hub",
		fn = function()
			for mask = 1, 3 do
				local d = wheelDriver(0.09, 1)
				local h = if mask == 1 then 1 else 2
				d.take(mask)
				d.turn(mask, 170)
				d.grip[h] = 0
				d.frame()
				d.grip[h] = 0.9
				d.turn(mask, -100)
				d.tracked[h] = false
				d.hold(3)
				d.tracked[h] = true
				d.turn(mask, -70)
				d.hold(100)
				d.centred("grip and tracking glitches, hands " .. mask)
			end
			for letGo = 1, 2 do
				local d = wheelDriver(0.09, 1)
				local keep = 3 - letGo
				d.take(3)
				d.turn(3, 220)
				d.grip[letGo] = 0
				d.hold(30)
				d.turn(keep, -220)
				d.angle[letGo] = if letGo == 1 then 180 else 0
				d.hold(30)
				d.centred("one hand let go past the lock")
				d.take(3)
				d.hold(30)
				d.centred("the other hand joins again")
				d.turn(3, 60)
				d.turn(3, -60)
				d.hold(30)
				d.centred("both turn and return")
			end
			local join = wheelDriver(0.15, 1)
			join.take(2)
			join.turn(2, 200)
			join.take(1)
			join.hold(30)
			join.turn(3, -200)
			join.angle[1] = 180
			join.grip[1] = 0
			join.hold(30)
			join.centred("second hand joins past the lock")
			local off = wheelDriver(0.09, 1)
			off.take(3)
			off.turn(3, 90)
			off.grip = { 0, 0 }
			off.hold(200)
			off.centred("let go: springs back")
			off.radial[2] = 0.02
			off.take(2)
			assert(not off.wheel.held[2], "no grab 2 cm from the hub")
		end,
	},
	{
		name = "VR wheel horn: a hand entering the hub honks once; a holding hand does not",
		fn = function()
			local mount = VRWheel.mount(vector.create(0, 0, -0.4), vector.zero, 0.15, 1)
			local state = VRWheel.new()
			local horn = VRWheel.newHorn()
			local far = mount.center + mount.right * 0.4
			local function step(left: vector): boolean
				return (VRWheel.stepHorn(horn, state, mount, { left, far }, { true, true }, 0.02))
			end
			assert(not step(mount.center), "no honk on first sight")
			assert(not step(far), "outside")
			for _ = 1, 30 do
				step(far)
			end
			assert(step(mount.center), "tap honks")
			assert(not step(mount.center), "once")
			state.held[1] = true
			for _ = 1, 30 do
				step(far)
			end
			assert(not step(mount.center), "a holding hand does not honk")
		end,
	},
	{
		name = "VR comfort (reference self-test): off is the chassis; horizon lock and pitch at half and full",
		fn = function()
			local off = comfortOptions(0, 0, 0, false, false)
			local state = VRComfort.new()
			local k = chassis(1.2, 17, 23)
			local v = view(state, k, vector.zero, vector.zero, false, off)
			for i = 1, 30 do
				local at = vector.create(0, math.sin(i * 0.7) * 0.1, 0)
				v = view(state, k, at, vector.zero, i > 10, off)
			end
			local diff = vector.magnitude(v.up - k.u)
				+ vector.magnitude(v.right - k.r)
				+ vector.magnitude(v.forward - k.f)
				+ vector.magnitude(v.offset)
			near(diff, 0, 1e-5, "everything off")
			near(VRComfort.blink(state, false), 0, 0, "no blink")
			for level = 1, 2 do
				local c = chassis(0.6, 16, 30)
				local out = view(
					VRComfort.new(),
					c,
					vector.zero,
					vector.zero,
					false,
					comfortOptions(level, level, 0, false, false)
				)
				local side = vector.normalize(vector.cross(out.forward, vector.create(0, 1, 0)))
				local over = vector.cross(side, out.forward)
				local want = if level == 1 then 0.5 else 0
				near(math.deg(math.atan2(vector.dot(out.up, side), vector.dot(out.up, over))), 30 * want, 0.05, "roll")
				near(math.deg(math.asin(out.forward.y)), 16 * want, 0.05, "pitch")
				near(vector.dot(out.up, out.right), 0, 0.001, "orthogonal")
				near(vector.dot(out.up, out.forward), 0, 0.001, "orthogonal")
				near(vector.magnitude(out.right), 1, 0.001, "unit")
			end
			local loop = chassis(0, 0, 175)
			local out =
				view(VRComfort.new(), loop, vector.zero, vector.zero, false, comfortOptions(2, 2, 0, false, false))
			near(vector.magnitude(out.up - loop.u), 0, 0.001, "upside down in a loop: left alone")
		end,
	},
	{
		name = "VR comfort (reference self-test): damping, spinout limiter and the blink",
		fn = function()
			local damp = comfortOptions(0, 0, 3, false, false)
			local flat = chassis(0, 0, 0)
			local state = VRComfort.new()
			local v
			for i = 0, 269 do
				v = view(state, flat, vector.create(0, i * DT * 3, 0), vector.create(0, 3, -10), false, damp)
			end
			near((v :: VRComfort.View).offset.y, 0, 0.002, "a steady climb has no lag")
			local bumps, raw_, smooth = VRComfort.new(), 0, 0
			for i = 0, 269 do
				local y = 0.05 * math.sin(i * DT * 2 * math.pi * 6)
				local out = view(bumps, flat, vector.create(0, y, 0), vector.zero, false, damp)
				if i > 90 then
					raw_ = math.max(raw_, math.abs(y))
					smooth = math.max(smooth, math.abs(y + out.offset.y))
				end
			end
			assert(smooth / raw_ <= 0.5, "a 6 Hz bump is at least halved: " .. smooth / raw_)

			local spin = comfortOptions(0, 0, 0, false, true)
			local s, previous, fastest = VRComfort.new(), 0, 0
			for i = 0, 179 do
				local out = view(s, chassis(wrap(i * DT * 4 * math.pi), 0, 0), vector.zero, vector.zero, false, spin)
				local seen = math.atan2(out.forward.x, -out.forward.z)
				if i > 2 then
					fastest = math.max(fastest, math.abs(wrap(seen - previous)) / DT)
				end
				previous = seen
			end
			assert(math.deg(fastest) <= 61, "view yaws at most 60 deg/s: " .. math.deg(fastest))
			assert(s.spinDarkness >= 0.9, "extra vignette")
			local rest = chassis(0.4, 0, 0)
			local out
			for _ = 1, 180 do
				out = view(s, rest, vector.zero, vector.zero, false, spin)
			end
			near(vector.magnitude((out :: VRComfort.View).forward - rest.f), 0, 0.001, "back on the chassis")
			near(s.spinDarkness, 0, 0.001, "vignette gone")
			local corner = VRComfort.new()
			for i = 0, 179 do
				local k = chassis(wrap(i * DT * 2), 0, 0)
				local o = view(corner, k, vector.zero, vector.zero, false, spin)
				near(vector.magnitude(o.forward - k.f), 0, 1e-5, "hard cornering is not a spin")
			end

			local fade = comfortOptions(0, 0, 0, true, false)
			for _, what in { "teleport", "rescue" } do
				local c = VRComfort.new()
				for _ = 1, 100 do
					view(c, flat, vector.zero, vector.zero, false, fade)
				end
				near(VRComfort.blink(c, true), 0, 0, "none while standing")
				local at = vector.create(if what == "teleport" then 40 else 0, 0, 0)
				local peak = 0
				for _ = 1, 60 do
					view(c, flat, at, vector.zero, what == "rescue", fade)
					peak = math.max(peak, VRComfort.blink(c, true))
				end
				assert(peak >= 0.85 and peak <= 0.95, what .. " blinks: " .. peak)
				near(VRComfort.blink(c, true), 0, 0, "over after 0.6 s")
			end
		end,
	},
	{
		name = "VR vignette and cabin jolt: nothing when off",
		fn = function()
			assert(VRComfort.vignette(0, 1, 0).alpha == 0, "off")
			assert(VRComfort.vignette(3, 1, 0).alpha > 0.9, "high at full rush")
			assert(VRComfort.vignette(3, 1, 0).inner < VRComfort.vignette(1, 1, 0).inner, "high closes further")
			local jolt = VRComfort.newJolt()
			for i = 1, 60 do
				VRComfort.stepJolt(
					jolt,
					{ forwardSpeed = 20, verticalSpeed = 0, grounded = i > 30, offRoad = 1 },
					1 / 60
				)
			end
			assert(jolt.roughness > 0.5, "off road rumbles")
			assert(VRComfort.joltOffset(jolt, 0, false, 1) == 0, "Cabin jolt off")
			assert(VRComfort.joltOffset(jolt, 3, true, 1) == 0, "No boost blur also stops it")
		end,
	},
	{
		name = "VR head turn: the Rear fire angle arms backward shots with hysteresis",
		fn = function()
			for _, deg in { 0, 90, 114.9 } do
				local state = VRHeadTurn.new()
				assert(not VRHeadTurn.step(state, KART_FORWARD, gaze(deg), 115), deg .. " stays forward")
			end
			for _, deg in { 115, 135, 180, -130 } do
				local state = VRHeadTurn.new()
				assert(VRHeadTurn.step(state, KART_FORWARD, gaze(deg), 115), deg .. " looks back")
				local out = VRInput.map(raw(), ctx({ headTurnedBack = state.lookingBack }))
				assert(out.lookBackItems and not out.lookBackButton, "items only, the view never flips")
			end
			local state = VRHeadTurn.new()
			assert(VRHeadTurn.step(state, KART_FORWARD, gaze(150), 150), "a higher setting")
			assert(VRHeadTurn.step(state, KART_FORWARD, gaze(145), 150), "holds inside the hysteresis")
			assert(not VRHeadTurn.step(state, KART_FORWARD, gaze(130), 150), "releases")
			assert(not VRHeadTurn.step(state, KART_FORWARD, nil, 150), "untracked head")
		end,
	},
	{
		name = "VR input: reference controller layout, both steering modes and the recentre choice",
		fn = function()
			local layout = {
				{ "ButtonA", "fire" },
				{ "ButtonB", "nitro" },
				{ "ButtonX", "driftHeld" },
				{ "ButtonY", "rescue" },
				{ "ButtonL3", "recenterHeld" },
				{ "ButtonR3", "lookBackButton" },
			}
			for _, pair in layout do
				local out: any = VRInput.map(raw({ [pair[1]] = true }), ctx())
				assert(out[pair[2]] == true, pair[1] .. " -> " .. pair[2])
			end
			local right = VRInput.map(raw({ ButtonR3 = true }), ctx({ recenterButton = 1 }))
			assert(right.recenterHeld and not right.lookBackButton, "right stick recentres, left looks back")
			local menu = VRInput.map(raw({ ButtonL3 = true, ButtonR3 = true }), ctx({ recenterButton = 2 }))
			assert(not menu.recenterHeld, "menu only")
			local grips = { ButtonL1 = true, ButtonR1 = true }
			assert(not VRInput.map(raw(grips), ctx()).driftHeld, "grips hold the wheel")
			assert(VRInput.map(raw(grips), ctx({ steeringMode = 1 })).driftHeld, "grips drift in joystick mode")
			local pedals = raw()
			pedals.triggerR2 = 1
			assert(VRInput.map(pedals, ctx()).accel > 0.9, "gas")
			pedals.triggerR2, pedals.triggerL2 = 0, 1
			assert(VRInput.map(pedals, ctx()).brake, "brake")
			local stick = raw()
			stick.stickX = 1
			near(VRInput.map(stick, ctx({ wheelSteer = -0.5 })).steer, -0.5, 1e-6, "wheel mode: the wheel only")
			assert(VRInput.map(stick, ctx()).steer == 0, "wheel mode: the stick takes no part")
			near(VRInput.map(stick, ctx({ steeringMode = 1 })).steer, 1, 1e-6, "joystick mode: the stick")
			stick.stickX = 0.1
			assert(VRInput.map(stick, ctx({ steeringMode = 1 })).steer == 0, "radial dead zone")
			assert(VRInput.isFireButton("ButtonA") and VRInput.isRescueButton("ButtonY"), "mapper edges")
			-- the live mapper keeps the items / camera split
			local function mapped(look: boolean, camera: boolean): InputMapper.MappedInput
				return {
					kartInput = { accel = 0, brake = false, steer = 0, drift = false, lookBack = look },
					reset = false,
					grantNitro = false,
					lookBack = camera,
				}
			end
			local empty = mapped(false, false)
			local combined = InputMapper.combine(empty, empty, empty, mapped(true, false))
			assert(combined.kartInput.lookBack == true and combined.lookBack == false, "head turn: items only")
		end,
	},
	{
		name = "VR haptics: grab, wheel detents, horn, impacts and drift; 0% is silent",
		fn = function()
			local function input(overrides: { [string]: any }): VRHaptics.Input
				local i: any = {
					wheelMode = true,
					held = { false, false },
					wheelAngle = 0,
					wheelLock = 125,
					roughness = 0,
					drifting = false,
					driftReady = false,
					speedMps = 20,
					boosting = false,
					impact = 0,
					horn = { false, false },
				}
				for k, v in overrides do
					i[k] = v
				end
				return i
			end
			local s = VRHaptics.new()
			local l, r = VRHaptics.step(s, input({}), 0.05, 1)
			assert(l == 0 and r == 0, "quiet")
			l, r = VRHaptics.step(s, input({ held = { true, false } }), 0.05, 1)
			assert(l > 0 and r == 0, "grab ticks that hand")
			s = VRHaptics.new()
			l, r = VRHaptics.step(s, input({ horn = { false, true } }), 0.05, 1)
			assert(r > 0 and l == 0, "horn")
			s = VRHaptics.new()
			l, r = VRHaptics.step(s, input({ impact = 1 }), 0.05, 1)
			assert(l > 0.9 and r > 0.9, "a crash shakes both")
			s = VRHaptics.new()
			l, r = VRHaptics.step(s, input({ impact = 1 }), 0.05, 0)
			assert(l == 0 and r == 0, "0%")
			s = VRHaptics.new()
			l, r = VRHaptics.step(s, input({ wheelMode = false, drifting = true }), 0.05, 1)
			assert(l > 0 and r > 0, "drift rumble")
		end,
	},
	{
		name = "VR pose: a packet round-trips with grip and trigger, clamped to a seated driver; blending",
		fn = function()
			local pose = VRPose.new()
			pose.headTracked = true
			pose.head = { 10, -20, 5 }
			pose.left.tracked, pose.left.onWheel = true, true
			pose.left.pos = { -0.2, -0.3, -0.4 }
			pose.left.rot = { 1, 2, 3 }
			pose.left.grip, pose.left.trigger = 1, 0.5
			pose.right.pos = { 99, -99, 99 }
			pose.right.tracked = true
			pose.wheelDeg = 999
			local packet = VRPose.encode(VRPose.sanitize(pose))
			assert(buffer.len(packet) == VRPose.BYTES and VRPose.BYTES == 37, "37 bytes")
			local out = VRPose.decode(packet) :: VRPose.Pose
			near(out.left.pos[2], -0.3, 0.001, "position")
			near(out.left.grip, 1, 0.01, "grip")
			near(out.left.trigger, 0.5, 0.01, "trigger")
			assert(out.right.pos[1] <= 1.6 and out.right.pos[2] >= -1.2, "hand box")
			near(out.wheelDeg, 270, 0.01, "widest lock")
			assert(VRPose.decode(buffer.create(36)) == nil and VRPose.decode("x") == nil, "junk refused")
			local half = VRPose.blend(VRPose.new(), out, 0.5)
			near(half.wheelDeg, 135, 0.01, "half way")
			near(half.left.pos[2], -0.3, 0.001, "an untracked hand does not glide in from nowhere")
		end,
	},
	{
		name = "VR rig: every built-in kart has a driver whose own arm chains are posed",
		fn = function()
			for _, name in SKELETON_NAMES do
				local rows = skeleton(name).joints
				local rig = VRRules.analyze(rows)
				assert(VRRules.classify(rig, true) == "driver", name .. " has a driver")
				assert(rig.arms[1] ~= nil and rig.arms[2] ~= nil, name .. " has two arms")
				assert(not VRRules.showLocalHands(rig, true), name .. " needs no gloves")
				if name ~= "puffy" then
					assert(rig.head ~= nil, name .. " has a head")
				end
				assert(VRKartCockpit[name] ~= nil, name .. " cockpit measured")
			end
			-- karts without any of it get gloves, only for their own driver
			assert(VRRules.showLocalHands(nil, true) and not VRRules.showLocalHands(nil, false), "local only")
			assert(VRRules.classify(nil, false) == "characterless", "no driver")
		end,
	},
	{
		name = "VR arms: on every kart the wrist follows the controller, fingers move with it, nothing else does",
		fn = function()
			for _, name in SKELETON_NAMES do
				local rows = skeleton(name).joints
				local rig = VRRules.analyze(rows)
				local skel = VRArmSolve.skeleton(rows)
				local rest = VRArmSolve.worlds(skel)
				for side = 1, 2 do
					local arm = rig.arms[side] :: any
					if arm.elbow == nil or arm.wrist == nil then
						continue
					end
					local S, E, H = rest[arm.shoulder].p, rest[arm.elbow].p, rest[arm.wrist].p
					local reach = vector.magnitude(E - S) + vector.magnitude(H - E)
					local outward = if side == 1 then -1 else 1
					local goal = S + vector.normalize(vector.create(outward * 0.1, -0.3, -0.9)) * (reach * 0.85)
					local targets: any = {}
					targets[side] = {
						pos = goal + vector.create(0, 0, -VRArmSolve.WRIST_BACK),
						fwd = vector.create(0, 0, -1),
						up = vector.create(0, 1, 0),
						pole = vector.create(outward * 0.7, -0.7, 0),
						curl = { 0.5, 0.5, 0.5, 0.5, 0.5 },
					}
					local moved = VRArmSolve.solve(skel, rig, nil, { targets = targets })
					local out: { number } = {}
					for j = 1, #rows do
						local d = moved[j] or { 0, 0, 0, 1, 0, 0, 0 }
						for i = 1, 7 do
							out[(j - 1) * 7 + i] = d[i]
						end
					end
					local posed = VRArmSolve.worlds(skel, out)
					local miss = vector.magnitude(posed[arm.wrist].p - goal)
					assert(miss < 0.002, string.format("%s arm %d misses by %.4f", name, side, miss))
					for _, j in arm.hand do
						local before = vector.magnitude(rest[j].p - rest[arm.wrist].p)
						local after = vector.magnitude(posed[j].p - posed[arm.wrist].p)
						assert(after < before + 0.02, name .. ": a finger stayed behind " .. tostring(rows[j][1]))
					end
					local other = rig.arms[3 - side] :: any
					for _, j in other.hand do
						assert(vector.magnitude(posed[j].p - rest[j].p) < 1e-3, name .. ": the other arm moved")
					end
				end
			end
		end,
	},
	{
		name = "VR rig edge cases: beastie eyebrows/sidehair, xue ears hide with head; kiki picks Hand.R not prop Hand.R.001",
		fn = function()
			local function hasBoneName(rows: { { any } }, list: { number }, target: string): boolean
				for _, idx in list do
					if rows[idx] and rows[idx][1] == target then
						return true
					end
				end
				return false
			end
			local bRows = skeleton("beastie").joints
			local bRig = VRRules.analyze(bRows)
			for _, partName in { "DEF-EYEBROW01.L", "DEF-EYEBROW01.R", "DEF-HAIRSIDE01.L", "DEF-HAIRSIDE01.R" } do
				assert(hasBoneName(bRows, bRig.headParts, partName), "beastie missing headPart " .. partName)
			end
			local xRows = skeleton("xue").joints
			local xRig = VRRules.analyze(xRows)
			assert(hasBoneName(xRows, xRig.headParts, "ear.L"), "xue missing ear.L in headParts")
			assert(hasBoneName(xRows, xRig.headParts, "ear.R"), "xue missing ear.R in headParts")
			local kRows = skeleton("kiki").joints
			local kRig = VRRules.analyze(kRows)
			local rightArm = kRig.arms[2] :: any
			assert(rightArm ~= nil and rightArm.wrist ~= nil, "kiki right arm wrist")
			assert(
				kRows[rightArm.wrist][1] == "Hand.R",
				"kiki right wrist must be Hand.R, got " .. tostring(kRows[rightArm.wrist][1])
			)
			assert(not hasBoneName(kRows, rightArm.hand, "Hand.R.001"), "kiki win/lose prop Hand.R.001 excluded")
		end,
	},
	{
		name = "VR settings & input parity: vr_seat_forward range, analog gripL1/R1, and Menu-button-only recenter",
		fn = function()
			local defs = VRSettingsModel.defaults()
			near(defs.vr_seat_forward, 0, 1e-6, "vr_seat_forward default")
			local clamped = VRSettingsModel.sanitize({ vr_seat_forward = 0.99 })
			near(clamped.vr_seat_forward, 0.20, 1e-6, "vr_seat_forward max")
			local clampedMin = VRSettingsModel.sanitize({ vr_seat_forward = -0.99 })
			near(clampedMin.vr_seat_forward, -0.20, 1e-6, "vr_seat_forward min")
			-- Analog grip passes through VRInput when ButtonL1/R1 triggers are partially squeezed
			local joyCtx: VRInput.Context = {
				steeringMode = 1, -- joystick mode: grip triggers drift
				recenterButton = 0,
				wheelSteer = 0,
				headRearFire = false,
			}
			local outLow = VRInput.map({
				stickX = 0,
				stickY = 0,
				triggerL2 = 0,
				triggerR2 = 0,
				gripL1 = 0.2,
				gripR1 = 0.2,
				buttons = {},
			}, joyCtx)
			assert(not outLow.driftHeld, "grip below 0.5 does not drift")
			local outHigh = VRInput.map({
				stickX = 0,
				stickY = 0,
				triggerL2 = 0,
				triggerR2 = 0,
				gripL1 = 0.85,
				gripR1 = 0.0,
				buttons = {},
			}, joyCtx)
			assert(outHigh.driftHeld, "analog grip >= 0.5 activates drift in joystick mode")
			-- Menu-button-only recenter (mode 2)
			local menuCtx: VRInput.Context = {
				steeringMode = 0,
				recenterButton = 2,
				wheelSteer = 0,
				headRearFire = false,
			}
			local r0 = VRInput.map({
				stickX = 0,
				stickY = 0,
				triggerL2 = 0,
				triggerR2 = 0,
				buttons = { ButtonL3 = true, ButtonR3 = true },
			}, menuCtx)
			assert(not r0.recenterHeld, "stick clicks ignored in Menu-button-only mode")
			local r1 = VRInput.map({
				stickX = 0,
				stickY = 0,
				triggerL2 = 0,
				triggerR2 = 0,
				buttons = { ButtonStart = true },
			}, menuCtx)
			assert(r1.recenterHeld, "ButtonStart drives recenterHeld in Menu-button-only mode")
		end,
	},
}
