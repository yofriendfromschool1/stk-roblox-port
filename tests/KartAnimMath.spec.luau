--!strict
-- tests/KartAnimMath.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local KartAnimData = require("../src/shared/kart/KartAnimData")
local KartAnimMath = require("../src/shared/kart/KartAnimMath")

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local tux = KartAnimData.karts["tux"]

local function input(overrides: { [string]: any }?): KartAnimMath.StepInput
	local base: KartAnimMath.StepInput = {
		steer = 0,
		speedMps = 20,
		skidTier = 0,
		onGround = true,
		takeoffVyMps = nil,
		landingVyMps = nil,
		gravity = 9.80665,
		finished = false,
		finishedAsWinner = false,
		nitro = false,
		hit = false,
	}
	for k, v in overrides or {} do
		(base :: any)[k] = v
	end
	return base
end

local function run(state: KartAnimMath.State, inp: KartAnimMath.StepInput, seconds: number, dt: number?)
	local step = dt or (1 / 60)
	local n = math.floor(seconds / step + 0.5)
	for _ = 1, n do
		KartAnimMath.step(state, tux, inp, step)
	end
end

local function yawOf(pose: KartAnimMath.Rigid): number
	-- rotation about +Y of a (near) pure yaw quaternion
	return 2 * math.atan2(pose[2], pose[4])
end

return {
	{
		name = "steerFrame follows kart_model.cpp:L1380-L1405 (right positive, straight at zero)",
		fn = function()
			local f = { left = 0, straight = 20, right = 40 }
			assertNear(KartAnimMath.steerFrame(f, 0, false) :: number, 20, 1e-9, "straight")
			assertNear(KartAnimMath.steerFrame(f, 1, false) :: number, 40, 1e-9, "full right")
			assertNear(KartAnimMath.steerFrame(f, -1, false) :: number, 0, 1e-9, "full left")
			assertNear(KartAnimMath.steerFrame(f, 0.5, false) :: number, 30, 1e-9, "half right")
			assertNear(KartAnimMath.steerFrame(f, -0.25, false) :: number, 15, 1e-9, "quarter left")
		end,
	},
	{
		name = "steerFrame uses backpedal frames only when all three are defined",
		fn = function()
			local partial = { left = 0, straight = 20, right = 40, ["backpedal"] = 100 }
			assertNear(
				KartAnimMath.steerFrame(partial, 1, true) :: number,
				40,
				1e-9,
				"incomplete backpedal set ignored"
			)
			local full = {
				left = 0,
				straight = 20,
				right = 40,
				["backpedal-left"] = 80,
				["backpedal"] = 100,
				["backpedal-right"] = 120,
			}
			assertNear(KartAnimMath.steerFrame(full, 0, true) :: number, 100, 1e-9, "back straight")
			assertNear(KartAnimMath.steerFrame(full, 1, true) :: number, 120, 1e-9, "back right")
			assertNear(KartAnimMath.steerFrame(full, -1, true) :: number, 80, 1e-9, "back left")
			assertNear(KartAnimMath.steerFrame(full, 1, false) :: number, 40, 1e-9, "forward ignores backpedal")
			assert(KartAnimMath.steerFrame({ straight = 20 }, 0.5, false) == nil, "no steer frames -> nil")
		end,
	},
	{
		name = "sample lerps between rows, clamps at both ends and keeps quaternions unit length",
		fn = function()
			local samples = {
				0,
				0,
				0,
				0,
				1,
				0,
				0,
				0,
				10,
				0,
				0.3826834,
				0,
				0.9238795,
				1,
				2,
				3,
			}
			local out = { 0, 0, 0, 1, 0, 0, 0 }
			KartAnimMath.sample(samples, -5, out)
			assertNear(out[4], 1, 1e-9, "clamped low")
			KartAnimMath.sample(samples, 99, out)
			assertNear(out[5], 1, 1e-9, "clamped high tx")
			KartAnimMath.sample(samples, 5, out)
			assertNear(out[5], 0.5, 1e-9, "tx midpoint")
			assertNear(out[7], 1.5, 1e-9, "tz midpoint")
			local len = math.sqrt(out[1] ^ 2 + out[2] ^ 2 + out[3] ^ 2 + out[4] ^ 2)
			assertNear(len, 1, 1e-9, "unit quaternion")
			assert(out[2] > 0 and out[2] < 0.3826834, "yaw lies between the two rows")
		end,
	},
	{
		name = "generated tux data: left/right poses mirror and straight is the identity",
		fn = function()
			local g = tux.groups.driver
			local left, straight, right = { 0, 0, 0, 1, 0, 0, 0 }, { 0, 0, 0, 1, 0, 0, 0 }, { 0, 0, 0, 1, 0, 0, 0 }
			KartAnimMath.sample(g.samples, tux.frames["left"], left)
			KartAnimMath.sample(g.samples, tux.frames["straight"], straight)
			KartAnimMath.sample(g.samples, tux.frames["right"], right)
			assertNear(straight[4], 1, 1e-3, "straight pose has no rotation")
			assertNear(straight[5], 0, 1e-3, "straight pose has no offset")
			assert(yawOf(left) > 0.02, "left steer yaws the driver left (+Y)")
			assert(yawOf(right) < -0.02, "right steer yaws the driver right (-Y)")
			assertNear(yawOf(left), -yawOf(right), 0.01, "mirror symmetry of the two steering poses")
			assertNear(left[5], -right[5], 0.01, "mirrored lateral shift")
		end,
	},
	{
		name = "step blends steer continuously: yaw tracks smoothed steer, sign follows input",
		fn = function()
			local state = KartAnimMath.newState(tux)
			run(state, input({ steer = 1 }), 0.5)
			local right = yawOf(state.poses.driver)
			assert(right < -0.02, "full right steer yaws right")
			run(state, input({ steer = 0 }), 0.5)
			assert(math.abs(yawOf(state.poses.driver)) < 0.01, "returning to straight removes the yaw")
			run(state, input({ steer = -1 }), 0.5)
			assert(yawOf(state.poses.driver) > 0.02, "full left steer yaws left")
			-- smoothing: one 1/60 s step toward full right does not jump to the final pose
			local s2 = KartAnimMath.newState(tux)
			KartAnimMath.step(s2, tux, input({ steer = 1 }), 1 / 60)
			assert(math.abs(yawOf(s2.poses.driver)) < math.abs(right) * 0.6, "first step only partly there")
		end,
	},
	{
		name = "finishWins: top half or first place wins (kart.cpp:L1086-L1090)",
		fn = function()
			assert(KartAnimMath.finishWins(1, 1), "solo first wins")
			assert(KartAnimMath.finishWins(4, 8), "4th of 8 wins")
			assert(not KartAnimMath.finishWins(5, 8), "5th of 8 loses")
			assert(KartAnimMath.finishWins(6, 12), "6th of 12 wins")
			assert(not KartAnimMath.finishWins(7, 12), "7th of 12 loses")
			assert(KartAnimMath.finishWins(1, 20), "first of 20 wins")
		end,
	},
	{
		name = "clipFor / clipFrame follow setAnimation + OnAnimationEnd (play once, then loop)",
		fn = function()
			local win = KartAnimMath.clipFor(tux.frames, "win") :: KartAnimMath.Clip
			assert(win.first == 60 and win.last == 320 and win.loopA == 233 and win.loopB == 320, "tux win clip")
			assertNear(KartAnimMath.clipFrame(win, 0, 25), 60, 1e-9, "starts at start-winning")
			assertNear(KartAnimMath.clipFrame(win, 2, 25), 110, 1e-9, "25 fps")
			local after = KartAnimMath.clipFrame(win, (320 - 60) / 25 + 0.2, 25)
			assert(after >= 233 and after <= 320, "after the first pass it loops inside the loop range")
			assertNear(
				KartAnimMath.clipFrame(win, (320 - 60) / 25 + (320 - 233) / 25, 25),
				233,
				1e-6,
				"wraps to loop start"
			)
			local lose = KartAnimMath.clipFor(tux.frames, "lose") :: KartAnimMath.Clip
			assert(lose.first == 340 and lose.last == 550 and lose.loopA == 412, "tux lose clip")
			local jump = KartAnimMath.clipFor(tux.frames, "jump") :: KartAnimMath.Clip
			assert(
				jump.first == 570 and jump.last == 604 and jump.loopB == nil,
				"jump ends at the loop frame without end-jump"
			)
			assertNear(KartAnimMath.clipFrame(jump, 100, 25), 604, 1e-9, "jump holds its last frame")
			assert(KartAnimMath.clipFor({ left = 0, straight = 20, right = 40 }, "win") == nil, "no win frames -> nil")
			local alias =
				KartAnimMath.clipFor({ ["start-explosion"] = 5, ["end-explosion"] = 50 }, "lose") :: KartAnimMath.Clip
			assert(alias.first == 5 and alias.last == 50, "start/end-explosion alias the losing frames")
		end,
	},
	{
		name = "finish latches win or lose once and keeps it",
		fn = function()
			local winState = KartAnimMath.newState(tux)
			run(winState, input({ finished = true, finishedAsWinner = true }), 0.1)
			assert(winState.mode == "win", "winner enters win")
			run(winState, input({ finished = true, finishedAsWinner = false, onGround = false, takeoffVyMps = 9 }), 0.5)
			assert(winState.mode == "win", "a later flag change or jump cannot leave win")

			local loseState = KartAnimMath.newState(tux)
			run(loseState, input({ finished = true, finishedAsWinner = false }), 0.1)
			assert(loseState.mode == "lose", "back-marker enters lose")
			-- tux's lose clip moves the driver: the pose must differ from the straight pose after a second
			run(loseState, input({ finished = true, finishedAsWinner = false }), 1.0)
			local p = loseState.poses.driver
			assert(
				math.abs(p[5]) + math.abs(p[6]) + math.abs(p[7]) + math.abs(p[1]) + math.abs(p[2]) + math.abs(p[3])
					> 1e-3,
				"lose clip pose differs from straight"
			)
		end,
	},
	{
		name = "procedural win hop / lose slump replaces a poor rigid fit",
		fn = function()
			local poor: KartAnimMath.KartAnim = {
				fps = tux.fps,
				frames = tux.frames,
				groups = {
					driver = {
						parts = tux.groups.driver.parts,
						ok = { steer = true, win = false, lose = false, jump = false },
						pivot = tux.groups.driver.pivot,
						samples = tux.groups.driver.samples,
					},
				},
			}
			local s = KartAnimMath.newState(poor)
			for _ = 1, 40 do
				KartAnimMath.step(s, poor, input({ finished = true, finishedAsWinner = true }), 1 / 60)
			end
			local hop = s.poses.driver[6]
			local l = KartAnimMath.newState(poor)
			for _ = 1, 90 do
				KartAnimMath.step(l, poor, input({ finished = true, finishedAsWinner = false }), 1 / 60)
			end
			local lp = l.poses.driver
			local pivot = poor.groups.driver.pivot
			local _, py = KartAnimMath.qrotate(lp[1], lp[2], lp[3], lp[4], pivot[1], pivot[2], pivot[3])
			assert(lp[6] + py < pivot[2] - 0.02, "slump drops the driver's pivot")
			assert(lp[1] < -0.05, "slump pitches the driver forward")
			assert(hop > -1e-6, "hop never goes below the seat")
		end,
	},
	{
		name = "jump only starts for a long enough air time and blends back to steering on landing",
		fn = function()
			assert(KartAnimMath.jumpTriggered(3.0, 9.80665), "vy 3 m/s -> 0.61 s > 0.5 s")
			assert(not KartAnimMath.jumpTriggered(2.0, 9.80665), "vy 2 m/s -> 0.41 s is a bump, not a jump")

			local bump = KartAnimMath.newState(tux)
			run(bump, input(), 0.1)
			KartAnimMath.step(bump, tux, input({ onGround = false, takeoffVyMps = 2.0 }), 1 / 60)
			assert(bump.mode == "drive", "short hop stays in the steering animation")

			local s = KartAnimMath.newState(tux)
			run(s, input(), 0.1)
			KartAnimMath.step(s, tux, input({ onGround = false, takeoffVyMps = 4.0 }), 1 / 60)
			assert(s.mode == "jump", "long air time starts the jump clip")
			run(s, input({ onGround = false }), 0.5)
			assert(s.mode == "jump", "stays in jump while airborne")
			KartAnimMath.step(s, tux, input({ onGround = true, landingVyMps = 4.0 }), 1 / 60)
			assert(s.mode == "drive", "landing returns to the default animation")
			assert(s.blendFrom ~= nil and s.blendLeft > 0, "0.2 s transition blend is armed")
			run(s, input(), 0.3)
			assert(s.blendFrom == nil and s.blendLeft == 0, "transition finished")
		end,
	},
	{
		name = "overlays: boost leans back, look-back is ignored, hit kicks then decays, driver only",
		fn = function()
			local boost = KartAnimMath.newState(tux)
			run(boost, input({ nitro = true }), 0.6)
			assert(boost.poses.driver[1] > 0.03, "boost pitches the driver back (+X rotation)")
			assertNear(boost.poses.steer == nil and 0 or 1, 0, 0, "tux has no separate steer group")
			run(boost, input({ nitro = false }), 2.0)
			assert(math.abs(boost.poses.driver[1]) < 0.01, "boost lean releases")

			-- Look-back is a camera view only, like STK: no input of it may reach the pose.
			local look = KartAnimMath.newState(tux)
			local plain = KartAnimMath.newState(tux)
			run(look, input({ lookBack = true }), 0.5)
			run(plain, input(), 0.5)
			for name, pose in plain.poses do
				for i = 1, 7 do
					assertNear(look.poses[name][i], pose[i], 1e-9, "look back leaves " .. name .. " alone")
				end
			end

			local hit = KartAnimMath.newState(tux)
			run(hit, input(), 0.2)
			KartAnimMath.step(hit, tux, input({ hit = true }), 1 / 60)
			assertNear(
				hit.overlay.hitKick,
				math.exp(-(1 / 60) / KartAnimMath.HIT_DECAY_TAU),
				1e-6,
				"kick starts on the rising edge"
			)
			run(hit, input({ hit = true }), 0.5)
			local held = hit.overlay.hitKick
			run(hit, input({ hit = true }), 0.5)
			assert(hit.overlay.hitKick < held, "kick decays while the hit is held")
			assert(hit.overlay.hitHold > 0.9, "sustained recoil stays while hit")
			run(hit, input({ hit = false }), 1.5)
			assert(hit.overlay.hitHold < 0.01 and hit.overlay.hitKick == 0, "hit overlay fully releases")
		end,
	},
	{
		name = "landing bounce dips below the seat then settles to zero",
		fn = function()
			local s = KartAnimMath.newState(tux)
			run(s, input({ onGround = false }), 0.2)
			KartAnimMath.step(s, tux, input({ onGround = true, landingVyMps = 8 }), 1 / 60)
			local lowest = 0
			for _ = 1, 30 do
				KartAnimMath.step(s, tux, input(), 1 / 60)
				lowest = math.min(lowest, s.overlay.landY)
			end
			assert(lowest < -0.01 and lowest > -0.08, "bounce is a small dip, got " .. tostring(lowest))
			run(s, input(), 1.5)
			assert(s.overlay.landY == 0 and s.overlay.landV == 0, "bounce settles")
		end,
	},
	{
		name = "updatePeriod throttles far karts only",
		fn = function()
			assert(KartAnimMath.updatePeriod(10, 90, 180) == 1, "near every frame")
			assert(KartAnimMath.updatePeriod(120, 90, 180) == 2, "mid every 2nd frame")
			assert(KartAnimMath.updatePeriod(400, 90, 180) == 4, "far every 4th frame")
		end,
	},
	{
		name = "KartAnimData is well formed for every kart",
		fn = function()
			local count = 0
			for kartId, anim in KartAnimData.karts do
				count += 1
				assert(anim.fps > 0, kartId .. " fps")
				assert(
					anim.frames["left"] and anim.frames["straight"] and anim.frames["right"],
					kartId .. " steer frames"
				)
				for gname, g in anim.groups do
					assert(#g.parts > 0, kartId .. "/" .. gname .. " has parts")
					assert(#g.pivot == 3, kartId .. "/" .. gname .. " pivot")
					assert(#g.samples % 8 == 0 and #g.samples > 0, kartId .. "/" .. gname .. " sample stride")
					assert(g.ok["steer"] ~= nil, kartId .. "/" .. gname .. " steer flag")
					local prev = -1e9
					for i = 1, #g.samples, 8 do
						assert(g.samples[i] > prev, kartId .. "/" .. gname .. " frames strictly ascending")
						prev = g.samples[i]
						local len = math.sqrt(
							g.samples[i + 1] ^ 2 + g.samples[i + 2] ^ 2 + g.samples[i + 3] ^ 2 + g.samples[i + 4] ^ 2
						)
						assertNear(len, 1, 2e-3, kartId .. " unit quaternion")
					end
				end
			end
			assert(count >= 14, "most built-in karts have an animated driver, got " .. count)
		end,
	},
	{
		name = "12 animating karts stay far below a frame budget (perf guard)",
		fn = function()
			local states = {}
			for i = 1, 12 do
				states[i] = KartAnimMath.newState(tux)
			end
			local started = os.clock()
			for frame = 1, 600 do
				for i, s in states do
					KartAnimMath.step(
						s,
						tux,
						input({
							steer = math.sin(frame / 20 + i),
							nitro = frame % 200 < 50,
							skidTier = frame % 120 < 60 and 2 or 0,
						}),
						1 / 60
					)
				end
			end
			local perKartStepUs = (os.clock() - started) / (600 * 12) * 1e6
			print(string.format("  KartAnimMath.step: %.1f us per kart-step (12 karts x 600 frames)", perKartStepUs))
			-- 12 karts at 60 fps must cost well under 1 ms/frame: even a slow CI box stays under 50 us per step.
			assert(perKartStepUs < 50, "step too slow: " .. perKartStepUs .. " us")
		end,
	},
}
