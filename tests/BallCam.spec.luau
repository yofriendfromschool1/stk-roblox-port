--!strict
-- tests/BallCam.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ball camera math: tracking, the overhead singularity, pitch clamp, toggle blend, walls, look-back.

local BallCam = require("../src/shared/camera/BallCam")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")

type TestCase = { name: string, fn: () -> () }
type Vec3 = Math3D.Vec3

local CFG = KartTuning.camera.ballCam
local DT = 1 / 60
local KART: Vec3 = { x = 0, y = 0, z = 0 }
local IDENTITY = Math3D.quatIdentity()
-- Follow camera behind a kart facing +Z (STK), given in Roblox studs (z mirrored)
local CAR = {
	position = { x = 0, y = 1.4, z = 3.8 },
	target = { x = 0, y = 0.75, z = 0 },
	up = { x = 0, y = 1, z = 0 },
}

local function check(value: any, message: string)
	if not value then
		error(message, 2)
	end
end

local function input(ball: Vec3?, enabled: boolean): BallCam.Input
	return { kartPos = KART, kartRot = IDENTITY, ballPos = ball, enabled = enabled, lookBack = false }
end

-- horizontal view bearing in the STK frame
local function viewYaw(out: any): number
	return math.atan2(out.target.x - out.position.x, -(out.target.z - out.position.z))
end

local function viewPitch(out: any): number
	local d = Math3D.sub(out.target, out.position)
	return math.atan2(d.y, math.sqrt(d.x * d.x + d.z * d.z))
end

local function finite(out: any): boolean
	for _, v in { out.position, out.target, out.up } do
		for _, n in { v.x, v.y, v.z } do
			if n ~= n or math.abs(n) > 1e6 then
				return false
			end
		end
	end
	return true
end

local function angleDelta(a: number, b: number): number
	return (b - a + math.pi) % (2 * math.pi) - math.pi
end

local tests: { TestCase } = {
	{
		name = "tracks a moving ball smoothly from the far side of the kart",
		fn = function()
			local state = BallCam.createState()
			local previous: number? = nil
			local out: any = nil
			for frame = 1, 240 do
				local t = frame * DT
				local ball = { x = math.sin(t) * 20, y = 0.5, z = math.cos(t) * 20 }
				out = BallCam.step(state, CAR, input(ball, true), DT, CFG)
				local yaw = viewYaw(out)
				check(finite(out), "finite")
				if previous ~= nil and frame > 30 then
					check(math.abs(angleDelta(previous, yaw)) < math.rad(3), "yaw step at frame " .. frame)
					local want = math.atan2(ball.x, ball.z)
					check(math.abs(angleDelta(yaw, want)) < math.rad(8), "aimed at the ball")
					-- behind the kart as seen from the ball
					local camX, camZ = out.position.x, -out.position.z
					check(camX * ball.x + camZ * ball.z < 0, "camera on the far side of the kart")
				end
				previous = yaw
			end
			check(out.position.y > 1, "above the kart")
		end,
	},
	{
		name = "ball overhead or on the kart holds the yaw without NaN or spin",
		fn = function()
			local state = BallCam.createState()
			for _ = 1, 60 do
				BallCam.step(state, CAR, input({ x = 0, y = 0.5, z = 15 }, true), DT, CFG)
			end
			local held = viewYaw(BallCam.step(state, CAR, input({ x = 0, y = 0.5, z = 15 }, true), DT, CFG))
			for frame = 1, 120 do
				-- jitters through the exact centre, under 1 stud away
				local ball = { x = math.sin(frame) * 0.9, y = 4, z = math.cos(frame * 1.7) * 0.4 }
				if frame % 30 == 0 then
					ball = { x = 0, y = 6, z = 0 }
				end
				local out: any = BallCam.step(state, CAR, input(ball, true), DT, CFG)
				check(finite(out), "finite at frame " .. frame)
				check(math.abs(angleDelta(held, viewYaw(out))) < 1e-6, "yaw held")
				check(viewPitch(out) <= math.rad(CFG.maxPitchDeg) + 1e-6, "pitch clamp")
				check(out.up.y > 0.99, "never rolls over")
			end
		end,
	},
	{
		name = "a ball passing behind turns no faster than the rate limit",
		fn = function()
			local state = BallCam.createState()
			local previous = viewYaw(BallCam.step(state, CAR, input({ x = 0, y = 0.5, z = 12 }, true), DT, CFG))
			for _ = 1, 20 do
				BallCam.step(state, CAR, input({ x = 0, y = 0.5, z = 12 }, true), DT, CFG)
			end
			for _ = 1, 90 do
				local yaw = viewYaw(BallCam.step(state, CAR, input({ x = 0.1, y = 0.5, z = -12 }, true), DT, CFG))
				check(math.abs(angleDelta(previous, yaw)) <= math.rad(CFG.maxYawRateDeg) * DT + 1e-6, "rate")
				previous = yaw
			end
			check(math.abs(angleDelta(previous, math.pi)) < math.rad(3), "ends up looking back at the ball")
		end,
	},
	{
		name = "pitch stays clamped for high and buried balls and the camera stays above the kart",
		fn = function()
			for _, y in { -30, -2, 40, 200 } do
				local state = BallCam.createState()
				local out: any = CAR
				for _ = 1, 30 do
					out = BallCam.step(state, CAR, input({ x = 3, y = y, z = 4 }, true), DT, CFG)
				end
				local pitch = viewPitch(out)
				check(
					pitch >= math.rad(CFG.minPitchDeg) - 1e-6 and pitch <= math.rad(CFG.maxPitchDeg) + 1e-6,
					"pitch " .. math.deg(pitch)
				)
				check(out.position.y > KART.y + 1, "never underground")
			end
		end,
	},
	{
		name = "toggling blends over 0.15 s without cutting through the kart",
		fn = function()
			local state = BallCam.createState()
			local ball = { x = 0.2, y = 0.5, z = -14 } -- directly behind: the two views face opposite ways
			local lastBlend = 0
			local frames = 0
			while state.blend < 1 do
				local out: any = BallCam.step(state, CAR, input(ball, true), 1 / 120, CFG)
				check(state.blend >= lastBlend, "monotonic")
				lastBlend = state.blend
				local flat = math.sqrt(out.position.x ^ 2 + out.position.z ^ 2)
				check(flat > 3, "kept its distance, got " .. flat)
				frames += 1
				check(frames < 60, "never finished")
			end
			check(frames >= 17 and frames <= 19, "0.15 s at 120 FPS, got " .. frames)
			for _ = 1, 30 do
				BallCam.step(state, CAR, input(ball, false), 1 / 120, CFG)
			end
			local off = BallCam.step(state, CAR, input(ball, false), 1 / 120, CFG)
			check(off == CAR, "fully off returns the follow camera untouched")
		end,
	},
	{
		name = "walls pull the camera in and it never passes the surface",
		fn = function()
			local state = BallCam.createState()
			local args = input({ x = 0, y = 0.5, z = 10 }, true)
			args.raycast = function(origin: Vec3, dir: Vec3, length: number)
				-- a wall 1.5 m behind the kart, plane z = -1.5
				if dir.z >= 0 then
					return nil
				end
				local distance = (-1.5 - origin.z) / dir.z
				if distance > length then
					return nil
				end
				return { distance = distance, normal = { x = 0, y = 0, z = 1 } }
			end
			for _ = 1, 40 do
				local out: any = BallCam.step(state, CAR, args, DT, CFG)
				check(finite(out), "finite")
				if state.blend >= 1 then
					check(-out.position.z > -1.5, "inside the wall: z = " .. -out.position.z)
				end
			end
		end,
	},
	{
		name = "look-back shows the follow camera's reverse view; no ball means no ball camera",
		fn = function()
			local state = BallCam.createState()
			local args = input({ x = 5, y = 0.5, z = 9 }, true)
			for _ = 1, 30 do
				BallCam.step(state, CAR, args, DT, CFG)
			end
			args.lookBack = true
			check(BallCam.step(state, CAR, args, DT, CFG) == CAR, "look-back wins")
			args.lookBack = false
			check(BallCam.step(state, CAR, args, DT, CFG) ~= CAR, "returns to the ball at once")
			check(BallCam.step(state, CAR, input(nil, true), DT, CFG) == CAR, "no ball")
		end,
	},
}

return tests
