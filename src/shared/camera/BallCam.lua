--!strict
-- src/shared/camera/BallCam.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Soccer ball camera, ported from src/graphics/camera/camera_normal.cpp:L371-L386 (STK 1.5): the
-- camera sits on the far side of the kart from the ball, at the CM_REVERSE height. Divergences (all in
-- docs/divergences.md): a toggle instead of STK's look-back substitution, horizontal yaw that is held
-- when the ball is on top of the kart, aim pitched at the ball, a blend with the follow camera and a
-- wall clamp. Positions in and out of this module's math are STK metres; Output is Roblox studs.
-- Pure Luau (zero Roblox API).

local CameraNormal = require("./CameraNormal")
local Math3D = require("../sim/Math3D")
local Units = require("../Units")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

export type RayHit = {
	distance: number,
	normal: Vec3,
}

export type Config = {
	aboveKart: number,
	followDistance: number,
	upAngleDeg: number,
	holdYawDistance: number,
	fullYawDistance: number,
	yawTau: number,
	maxYawRateDeg: number,
	minPitchDeg: number,
	maxPitchDeg: number,
	blendSec: number,
	wallClearance: number,
	minDistance: number,
	releaseTau: number,
}

export type State = {
	yaw: number?, -- horizontal view direction towards the ball, atan2(x, z)
	blend: number, -- 0 = follow camera, 1 = ball camera
	reach: number, -- fraction of the wanted distance the wall clamp allows
}

export type Input = {
	kartPos: Vec3, -- drawn kart position, STK metres
	kartRot: Quat,
	ballPos: Vec3?, -- drawn ball position, STK metres
	enabled: boolean, -- ball camera wanted
	lookBack: boolean,
	raycast: ((origin: Vec3, dir: Vec3, length: number) -> RayHit?)?,
}

local BallCam = {}

local LOOK_LENGTH = 10.0

function BallCam.createState(): State
	return { yaw = nil, blend = 0, reach = 1 }
end

function BallCam.reset(state: State): ()
	state.yaw = nil
	state.blend = 0
	state.reach = 1
end

local function angleDelta(from: number, to: number): number
	return (to - from + math.pi) % (2 * math.pi) - math.pi
end

local function smoothstep(t: number): number
	local c = math.clamp(t, 0, 1)
	return c * c * (3 - 2 * c)
end

local function direction(yaw: number, pitch: number): Vec3
	return { x = math.sin(yaw) * math.cos(pitch), y = math.sin(pitch), z = math.cos(yaw) * math.cos(pitch) }
end

-- Turns the horizontal view yaw towards the ball. Near the kart the bearing is meaningless (and
-- undefined directly overhead), so the yaw is held, then followed gradually.
function BallCam.stepYaw(state: State, kartPos: Vec3, kartRot: Quat, ballPos: Vec3, dt: number, cfg: Config): number
	local dx, dz = ballPos.x - kartPos.x, ballPos.z - kartPos.z
	local flat = math.sqrt(dx * dx + dz * dz)
	local yaw = state.yaw
	if yaw == nil then
		local forward = Math3D.quatRotateVec(kartRot, { x = 0, y = 0, z = 1 })
		yaw = if flat >= cfg.holdYawDistance then math.atan2(dx, dz) else math.atan2(forward.x, forward.z)
	end
	local current = yaw :: number
	local weight = smoothstep((flat - cfg.holdYawDistance) / (cfg.fullYawDistance - cfg.holdYawDistance))
	if weight > 0 then
		local turn = angleDelta(current, math.atan2(dx, dz)) * CameraNormal.smoothingAlpha(dt, cfg.yawTau) * weight
		local limit = math.rad(cfg.maxYawRateDeg) * math.max(0, dt)
		current += math.clamp(turn, -limit, limit)
	end
	state.yaw = current
	return current
end

-- camera_normal.cpp:L382, with the reverse camera's up angle (L224-L229)
local function ballPose(kartPos: Vec3, ballPos: Vec3, yaw: number, cfg: Config): (Vec3, number)
	local distance = cfg.followDistance
	local height = cfg.aboveKart + distance * math.tan(math.rad(cfg.upAngleDeg)) + cfg.aboveKart
	local position = {
		x = kartPos.x - math.sin(yaw) * distance,
		y = kartPos.y + height,
		z = kartPos.z - math.cos(yaw) * distance,
	}
	local dx, dz = ballPos.x - position.x, ballPos.z - position.z
	local pitch = math.atan2(ballPos.y - position.y, math.max(1e-3, math.sqrt(dx * dx + dz * dz)))
	return position, math.clamp(pitch, math.rad(cfg.minPitchDeg), math.rad(cfg.maxPitchDeg))
end

-- Keeps the camera on the kart's side of arena walls and ceilings. Pulls in at once, eases out.
local function clampToWalls(state: State, anchor: Vec3, position: Vec3, input: Input, dt: number, cfg: Config): Vec3
	local delta = Math3D.sub(position, anchor)
	local length = Math3D.len(delta)
	local raycast = input.raycast
	if raycast == nil or length < 1e-6 then
		return position
	end
	local fraction = 1.0
	local hit = raycast(anchor, Math3D.scale(delta, 1 / length), length + cfg.wallClearance)
	if hit ~= nil then
		local allowed = math.max(cfg.minDistance, hit.distance - cfg.wallClearance)
		-- never beyond the surface itself, even when it is closer than minDistance
		fraction = math.clamp(math.min(allowed, hit.distance * 0.9) / length, 0, 1)
	end
	if fraction < state.reach then
		state.reach = fraction
	else
		state.reach += (fraction - state.reach) * CameraNormal.smoothingAlpha(dt, cfg.releaseTau)
	end
	return Math3D.add(anchor, Math3D.scale(delta, state.reach))
end

local function fromRoblox(p: Vec3): Vec3
	return { x = Units.studsToMeters(p.x), y = Units.studsToMeters(p.y), z = -Units.studsToMeters(p.z) }
end

-- Blends the follow camera's output with the ball camera. car is returned untouched while the ball
-- camera is fully off or look-back is held (STK's reverse view).
function BallCam.step(
	state: State,
	car: CameraNormal.Output,
	input: Input,
	dt: number,
	cfg: Config
): CameraNormal.Output
	local ballPos = input.ballPos
	local wanted = if input.enabled and ballPos ~= nil then 1 else 0
	local step = math.max(0, dt) / cfg.blendSec
	state.blend += math.clamp(wanted - state.blend, -step, step)
	if ballPos == nil or state.blend <= 0 then
		state.blend = if ballPos == nil then 0 else state.blend
		state.yaw = nil
		state.reach = 1
		return car
	end

	local yaw = BallCam.stepYaw(state, input.kartPos, input.kartRot, ballPos, dt, cfg)
	if input.lookBack then
		return car
	end
	local position, pitch = ballPose(input.kartPos, ballPos, yaw, cfg)
	local up: Vec3 = { x = 0, y = 1, z = 0 }

	local weight = smoothstep(state.blend)
	if weight < 1 then
		-- Blend around the kart (angle, radius, height) so the camera swings instead of cutting
		-- through the kart when the two views face opposite ways.
		local carPos, carTarget = fromRoblox(car.position), fromRoblox(car.target)
		local cx, cz = carPos.x - input.kartPos.x, carPos.z - input.kartPos.z
		local bx, bz = position.x - input.kartPos.x, position.z - input.kartPos.z
		local carAngle, ballAngle = math.atan2(cx, cz), math.atan2(bx, bz)
		local angle = carAngle + angleDelta(carAngle, ballAngle) * weight
		local carRadius, ballRadius = math.sqrt(cx * cx + cz * cz), math.sqrt(bx * bx + bz * bz)
		local radius = carRadius + (ballRadius - carRadius) * weight
		local height = carPos.y + (position.y - carPos.y) * weight

		local view = Math3D.sub(carTarget, carPos)
		local carYaw = math.atan2(view.x, view.z)
		local carPitch = math.atan2(view.y, math.sqrt(view.x * view.x + view.z * view.z))
		yaw = carYaw + angleDelta(carYaw, yaw) * weight
		pitch = carPitch + (pitch - carPitch) * weight

		position = {
			x = input.kartPos.x + math.sin(angle) * radius,
			y = height,
			z = input.kartPos.z + math.cos(angle) * radius,
		}
		local carUp = { x = car.up.x, y = car.up.y, z = -car.up.z }
		up = Math3D.normalize(Math3D.vecLerp(carUp, up, weight), up)
	end

	local anchor = { x = input.kartPos.x, y = input.kartPos.y + cfg.aboveKart, z = input.kartPos.z }
	position = clampToWalls(state, anchor, position, input, dt, cfg)
	local target = Math3D.add(position, Math3D.scale(direction(yaw, pitch), LOOK_LENGTH))
	return {
		position = CameraNormal.pointToRoblox(position),
		target = CameraNormal.pointToRoblox(target),
		up = { x = up.x, y = up.y, z = -up.z },
	}
end

return table.freeze(BallCam)
