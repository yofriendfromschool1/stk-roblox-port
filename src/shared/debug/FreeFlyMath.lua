--!strict
-- src/shared/debug/FreeFlyMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/utils/debug.cpp:L1674-L1789 (I / K fly the kart; W A S D move and R / F rotate the first-person
-- camera), src/graphics/camera/camera_fps.cpp:L40-L59 (max velocity 15 m/s, smooth acceleration),
-- src/karts/moveable.cpp:L130-L134 (flyUp: gravity flips to +8 m/s^2) and src/karts/kart.cpp:L2961-L2967 (flying
-- damps linear velocity by 0.99 every step) (STK 1.5).
-- Pure Luau, zero Roblox API: the key mapping, the free-fly camera integration and the kart flight step shared by the
-- client's prediction and the server's simulation.

local Units = require("../Units")

local FreeFlyMath = {}

export type Vec3 = { x: number, y: number, z: number }

-- OpenKart's mapping (the task spec); STK's upstream keys differ (E / Q vertical, R / F rotate: debug.cpp:L1732-L1779).
FreeFlyMath.KEYS = {
	forward = "W",
	back = "S",
	left = "A",
	right = "D",
	turnLeft = "Q",
	turnRight = "E",
	up = "I",
	down = "K",
	fast = "LeftShift",
} :: { [string]: string }

-- camera_fps.cpp:L59 (m_max_velocity = 15 m/s).
FreeFlyMath.CAMERA_SPEED_MPS = 15.0
FreeFlyMath.FAST_MULTIPLIER = 3.0
-- user_config.hpp:L1244 (fpscam_max_angular_velocity default 1.0 rad/s), doubled for yaw so a half turn takes ~3 s.
FreeFlyMath.TURN_RATE_RAD = 2.0
-- Smooth acceleration of the camera velocity toward its target (camera_fps.cpp m_smooth); 1 / seconds.
FreeFlyMath.ACCEL_RATE = 10.0
FreeFlyMath.PITCH_LIMIT_RAD = math.rad(89)

-- Terminal climb speed of STK's flight: gravity +8 m/s^2 with 0.99 damping per 120 Hz step
-- (moveable.cpp:L132, kart.cpp:L2963): 0.99 * 8 / 120 / (1 - 0.99) = 6.6 m/s.
FreeFlyMath.KART_FLY_SPEED_MPS = 6.6

export type Axes = {
	move: Vec3, -- x right, y up, z forward, each in -1..1
	turn: number, -- -1 (turn left) .. 1 (turn right)
}

local function held(keysDown: { [string]: boolean }, name: string): number
	return if keysDown[name] == true then 1 else 0
end

--- Free-fly camera axes from the held keys (names are Enum.KeyCode names).
function FreeFlyMath.axesFromKeys(keysDown: { [string]: boolean }): Axes
	local keys = FreeFlyMath.KEYS
	return {
		move = {
			x = held(keysDown, keys.right) - held(keysDown, keys.left),
			y = held(keysDown, keys.up) - held(keysDown, keys.down),
			z = held(keysDown, keys.forward) - held(keysDown, keys.back),
		},
		turn = held(keysDown, keys.turnRight) - held(keysDown, keys.turnLeft),
	}
end

--- The kart's vertical flight request: I up, K down, and nothing while the free-fly camera owns those keys.
function FreeFlyMath.kartFlyAxis(keysDown: { [string]: boolean }, freeFlyEngaged: boolean): number
	if freeFlyEngaged then
		return 0
	end
	return held(keysDown, FreeFlyMath.KEYS.up) - held(keysDown, FreeFlyMath.KEYS.down)
end

export type CameraState = {
	pos: Vec3, -- studs
	yaw: number, -- radians; 0 looks along -Z (Roblox forward), positive turns right
	pitch: number, -- radians; positive looks up
	vel: Vec3, -- current velocity in camera-local axes, studs per second
	turnVel: number, -- current yaw rate, radians per second
}

function FreeFlyMath.newCamera(pos: Vec3, yaw: number, pitch: number): CameraState
	return {
		pos = { x = pos.x, y = pos.y, z = pos.z },
		yaw = yaw,
		pitch = pitch,
		vel = { x = 0, y = 0, z = 0 },
		turnVel = 0,
	}
end

local function approach(current: number, target: number, rate: number, dt: number): number
	local blend = 1 - math.exp(-rate * dt)
	return current + (target - current) * blend
end

--- Look direction (unit, Roblox world space) of a camera state.
function FreeFlyMath.lookVector(cam: CameraState): Vec3
	local cp = math.cos(cam.pitch)
	return { x = math.sin(cam.yaw) * cp, y = math.sin(cam.pitch), z = -math.cos(cam.yaw) * cp }
end

--- Advances the camera one frame. Q / E turn smoothly, `pitchDelta` (radians, from the mouse) adds pitch, and W A S D
--- plus I / K move relative to the view; vertical movement is world-up so I / K always rise and sink.
function FreeFlyMath.stepCamera(cam: CameraState, axes: Axes, dt: number, fast: boolean?, pitchDelta: number?)
	local speed = Units.metersToStuds(FreeFlyMath.CAMERA_SPEED_MPS)
		* (if fast == true then FreeFlyMath.FAST_MULTIPLIER else 1)
	cam.turnVel = approach(cam.turnVel, axes.turn * FreeFlyMath.TURN_RATE_RAD, FreeFlyMath.ACCEL_RATE, dt)
	cam.yaw += cam.turnVel * dt
	if pitchDelta ~= nil then
		cam.pitch = math.clamp(cam.pitch + pitchDelta, -FreeFlyMath.PITCH_LIMIT_RAD, FreeFlyMath.PITCH_LIMIT_RAD)
	end
	cam.vel.x = approach(cam.vel.x, axes.move.x * speed, FreeFlyMath.ACCEL_RATE, dt)
	cam.vel.y = approach(cam.vel.y, axes.move.y * speed, FreeFlyMath.ACCEL_RATE, dt)
	cam.vel.z = approach(cam.vel.z, axes.move.z * speed, FreeFlyMath.ACCEL_RATE, dt)
	-- Forward / right follow the view on the ground plane, so looking up does not lift the camera on W.
	local sy, cy = math.sin(cam.yaw), math.cos(cam.yaw)
	local fwdX, fwdZ = sy, -cy
	local rightX, rightZ = cy, sy
	cam.pos.x += (fwdX * cam.vel.z + rightX * cam.vel.x) * dt
	cam.pos.z += (fwdZ * cam.vel.z + rightZ * cam.vel.x) * dt
	cam.pos.y += cam.vel.y * dt
end

--- Vertical kart flight, applied after the kart's physics step on both the client (prediction) and the server so the
--- two stay identical. `axis` is +1 up, -1 down; the climb speed is STK's terminal flight speed. Meters, STK space.
function FreeFlyMath.applyKartFlight(state: { pos: Vec3, linVel: Vec3 }, axis: number, dt: number)
	if axis == 0 then
		return
	end
	local vy = axis * FreeFlyMath.KART_FLY_SPEED_MPS
	state.linVel.y = vy
	state.pos.y += vy * dt
end

return FreeFlyMath
