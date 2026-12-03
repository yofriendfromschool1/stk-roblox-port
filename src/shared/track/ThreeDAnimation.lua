--!strict
-- src/shared/track/ThreeDAnimation.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/animations/three_d_animation.cpp:L44-L135, src/animations/animation_base.cpp:L28-L152 (STK 1.5)
-- Pose of an IPO-animated track object as a pure function of the world tick (no accumulated dt):
-- upstream evaluates `AnimationBase::getAt(ticks2Time(World::getTicksSinceStart()))` every physics
-- step (three_d_animation.cpp:L86-L92). All values are in the STK frame (metres, Y up).

local Ipo = require("./Ipo")
local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

export type Pose = {
	pos: Vec3,
	rot: Quat,
	scale: Vec3,
}

export type Animation = {
	ipos: { Ipo.Ipo },
	basePos: Vec3,
	baseHprDeg: Vec3,
	baseScale: Vec3,
	duration: number,
}

local ThreeDAnimation = {}

ThreeDAnimation.PHYSICS_HZ = 120 -- data/stk_config.xml:L147; ticks2Time = ticks / 120 (stk_config.hpp:L314-L317)

local function mat3Mul(a: { { number } }, b: { { number } }): { { number } }
	local out: { { number } } = {}
	for i = 1, 3 do
		out[i] = {}
		for j = 1, 3 do
			out[i][j] = a[i][1] * b[1][j] + a[i][2] * b[2][j] + a[i][3] * b[3][j]
		end
	end
	return out
end

local function axisMatrices(xDeg: number, yDeg: number, zDeg: number): ({ { number } }, { { number } }, { { number } })
	local cx, sx = math.cos(math.rad(xDeg)), math.sin(math.rad(xDeg))
	local cy, sy = math.cos(math.rad(yDeg)), math.sin(math.rad(yDeg))
	local cz, sz = math.cos(math.rad(zDeg)), math.sin(math.rad(zDeg))
	-- Same per-axis matrices as tools/stk2rbx/coords.py `stk_hpr_to_rbx_matrix` (Irrlicht setRotationDegrees).
	local rx = { { 1, 0, 0 }, { 0, cx, -sx }, { 0, sx, cx } }
	local ry = { { cy, 0, sy }, { 0, 1, 0 }, { -sy, 0, cy } }
	local rz = { { cz, -sz, 0 }, { sz, cz, 0 }, { 0, 0, 1 } }
	return rx, ry, rz
end

local function matToQuat(m: { { number } }): Quat
	return Math3D.quatFromBasis(
		{ x = m[1][1], y = m[2][1], z = m[3][1] },
		{ x = m[1][2], y = m[2][2], z = m[3][2] },
		{ x = m[1][3], y = m[2][3], z = m[3][3] }
	)
end

--- Rotation of a static object's `hpr` attribute: R = Rz * Ry * Rx (matrix4.h:L828-L855; coords.py).
function ThreeDAnimation.quatFromHprDegrees(xDeg: number, yDeg: number, zDeg: number): Quat
	local rx, ry, rz = axisMatrices(xDeg, yDeg, zDeg)
	return matToQuat(mat3Mul(rz, mat3Mul(ry, rx)))
end

--- Rotation of an animated object: per-axis matrices combined as `my * mz * mx`
--- (three_d_animation.cpp:L102-L114; Blender XYZ Euler in Irrlicht order).
function ThreeDAnimation.quatFromAnimatedDegrees(xDeg: number, yDeg: number, zDeg: number): Quat
	local rx, ry, rz = axisMatrices(xDeg, yDeg, zDeg)
	return matToQuat(mat3Mul(ry, mat3Mul(rz, rx)))
end

function ThreeDAnimation.ticksToTime(ticks: number): number
	return ticks / ThreeDAnimation.PHYSICS_HZ
end

--- Builds an animation from emitted curve specs. Returns nil when no curve has a known channel
--- (upstream throws "Empty IPO, discard." and the object stays static, animation_base.cpp:L45-L48).
function ThreeDAnimation.new(
	curves: { Ipo.CurveSpec },
	fps: number?,
	basePos: Vec3,
	baseHprDeg: Vec3,
	baseScale: Vec3
): Animation?
	local ipos: { Ipo.Ipo } = {}
	local duration = -1.0
	for _, spec in curves do
		local ipo = Ipo.new(spec, fps, false)
		if ipo ~= nil then
			table.insert(ipos, ipo)
			duration = math.max(duration, ipo.endTime)
		end
	end
	if #ipos == 0 then
		return nil
	end
	return {
		ipos = ipos,
		basePos = basePos,
		baseHprDeg = baseHprDeg,
		baseScale = baseScale,
		duration = duration,
	}
end

--- Pose at `timeSec` of race time. Channels without a curve keep the object's initial value
--- (three_d_animation.cpp:L56-L58, L92; animation_base.cpp:L134-L145).
function ThreeDAnimation.poseAtTime(anim: Animation, timeSec: number): Pose
	local x, y, z = anim.basePos.x, anim.basePos.y, anim.basePos.z
	local hx, hy, hz = anim.baseHprDeg.x, anim.baseHprDeg.y, anim.baseHprDeg.z
	local sx, sy, sz = anim.baseScale.x, anim.baseScale.y, anim.baseScale.z
	for _, ipo in anim.ipos do
		local ch = ipo.channel
		if ch == "LocX" then
			x = Ipo.get(ipo, timeSec)
		elseif ch == "LocY" then
			y = Ipo.get(ipo, timeSec)
		elseif ch == "LocZ" then
			z = Ipo.get(ipo, timeSec)
		elseif ch == "LocXYZ" then
			x, y, z = Ipo.get(ipo, timeSec, 1), Ipo.get(ipo, timeSec, 2), Ipo.get(ipo, timeSec, 3)
		elseif ch == "RotX" then
			hx = Ipo.get(ipo, timeSec)
		elseif ch == "RotY" then
			hy = Ipo.get(ipo, timeSec)
		elseif ch == "RotZ" then
			hz = Ipo.get(ipo, timeSec)
		elseif ch == "ScaleX" then
			sx = Ipo.get(ipo, timeSec)
		elseif ch == "ScaleY" then
			sy = Ipo.get(ipo, timeSec)
		elseif ch == "ScaleZ" then
			sz = Ipo.get(ipo, timeSec)
		end
	end
	return {
		pos = { x = x, y = y, z = z },
		rot = ThreeDAnimation.quatFromAnimatedDegrees(hx, hy, hz),
		scale = { x = sx, y = sy, z = sz },
	}
end

--- Pose at a race tick counted from GO (`World::getTicksSinceStart`, world_status.cpp:L472-L491; it is 0
--- through the intro/ready/set phases, so objects wait at their t = 0 pose until GO).
function ThreeDAnimation.poseAtTick(anim: Animation, ticksSinceStart: number): Pose
	return ThreeDAnimation.poseAtTime(anim, ThreeDAnimation.ticksToTime(math.max(0, ticksSinceStart)))
end

return ThreeDAnimation
