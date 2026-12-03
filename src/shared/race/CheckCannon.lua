--!strict
-- src/shared/race/CheckCannon.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/check_cannon.cpp:L36-L175, src/tracks/check_line.cpp:L43-L134, L200-L234,
-- lib/irrlicht/include/triangle3d.h:L89-L98, L157-L200, L245-L265 (STK 1.5)
-- A cannon is a check structure: a start line that launches any kart (or rubber ball) crossing it
-- along an IPO curve to a target line. It is not a lap or check line (check_cannon.hpp:L76) and never
-- deactivates itself, so it fires every lap.

local Ipo = require("../track/Ipo")
local Math3D = require("../sim/Math3D")
local TrackObjectTuning = require("../track/TrackObjectTuning")

type Vec3 = Math3D.Vec3

export type Triangle = { a: Vec3, b: Vec3, c: Vec3 }

export type CannonData = {
	id: number,
	p1: { number },
	p2: { number },
	target1: { number },
	target2: { number },
	-- Road-quad normals at the centre of each line (check_line.cpp:L77-L81); (0, 1, 0) if none.
	normal: { number }?,
	targetNormal: { number }?,
	curve: Ipo.CurveSpec,
}

export type Cannon = {
	id: number,
	-- Trigger line (after reverse swap), kart-side "left/right" are fixed up in CannonAnimation.create.
	startLeft: Vec3,
	startRight: Vec3,
	endLeft: Vec3,
	endRight: Vec3,
	ipo: Ipo.Ipo,
	planes: { Triangle }, -- [1],[2] normal height band; [3],[4] ignore-height band
}

local CheckCannon = {}

local function toVec3(a: { number }?): Vec3
	local v = a or { 0, 0, 0 }
	return { x = v[1] or 0, y = v[2] or 0, z = v[3] or 0 }
end

local function buildPlanes(left: Vec3, right: Vec3, normal: Vec3): { Triangle }
	local under = TrackObjectTuning.cannon.PLANE_UNDER_M
	local over = TrackObjectTuning.cannon.PLANE_OVER_M
	local overIgnoreHeight = TrackObjectTuning.cannon.PLANE_OVER_IGNORE_HEIGHT_M
	local function off(p: Vec3, d: number): Vec3
		return Math3D.add(p, Math3D.scale(normal, d))
	end
	return {
		{ a = off(left, -under), b = off(right, -under), c = off(left, over) },
		{ a = off(left, over), b = off(right, -under), c = off(right, over) },
		{ a = off(left, -under), b = off(right, -under), c = off(left, overIgnoreHeight) },
		{ a = off(left, overIgnoreHeight), b = off(right, -under), c = off(right, overIgnoreHeight) },
	}
end

--- Builds a runtime cannon. In reverse mode the start line is the target line and the curve is read
--- backwards with swapped handles (check_line.cpp:L55-L59, check_cannon.cpp:L42-L57).
function CheckCannon.build(data: CannonData, reverse: boolean): Cannon?
	local ipo = Ipo.new(data.curve, TrackObjectTuning.ipo.DEFAULT_FPS, reverse)
	if ipo == nil or #ipo.times < 2 then
		return nil
	end
	local startL, startR = data.p1, data.p2
	local endL, endR = data.target1, data.target2
	local normal = data.normal
	if reverse then
		startL, startR, endL, endR = endL, endR, startL, startR
		normal = data.targetNormal or data.normal
	end
	local n = Math3D.normalize(toVec3(normal), { x = 0, y = 1, z = 0 })
	local left, right = toVec3(startL), toVec3(startR)
	return {
		id = data.id,
		startLeft = left,
		startRight = right,
		endLeft = toVec3(endL),
		endRight = toVec3(endR),
		ipo = ipo,
		planes = buildPlanes(left, right, n),
	}
end

function CheckCannon.buildAll(list: { CannonData }?, reverse: boolean): { Cannon }
	local out: { Cannon } = {}
	local items: { CannonData } = list or {}
	for _, data in items do
		local cannon = CheckCannon.build(data, reverse)
		if cannon ~= nil then
			table.insert(out, cannon)
		end
	end
	return out
end

-- triangle3d.h:L245-L265 isOnSameSide
local function isOnSameSide(p1: Vec3, p2: Vec3, a: Vec3, b: Vec3): boolean
	local bMinusA = Math3D.sub(b, a)
	local cp1 = Math3D.cross(bMinusA, Math3D.sub(p1, a))
	local cp2 = Math3D.cross(bMinusA, Math3D.sub(p2, a))
	local res = Math3D.dot(cp1, cp2)
	if res < 0 then
		-- "Catches some floating point troubles" (triangle3d.h:L254-L262)
		local u = Math3D.normalize(bMinusA, { x = 0, y = 0, z = 0 })
		local v = Math3D.normalize(Math3D.sub(p1, a), { x = 0, y = 0, z = 0 })
		local c = Math3D.cross(u, v)
		local eps = 1.19209290e-07
		if math.abs(c.x) < eps and math.abs(c.y) < eps and math.abs(c.z) < eps then
			res = 0
		end
	end
	return res >= 0
end

local function isPointInside(tri: Triangle, p: Vec3): boolean
	return isOnSameSide(p, tri.a, tri.b, tri.c)
		and isOnSameSide(p, tri.b, tri.a, tri.c)
		and isOnSameSide(p, tri.c, tri.a, tri.b)
end

-- triangle3d.h:L157-L200 + line3d.h isBetweenPoints: segment (start, finish) hits the triangle.
-- No back-face test: either crossing direction triggers.
local function segmentHitsTriangle(tri: Triangle, start: Vec3, finish: Vec3): boolean
	local lineVect = Math3D.sub(finish, start)
	local normal =
		Math3D.normalize(Math3D.cross(Math3D.sub(tri.b, tri.a), Math3D.sub(tri.c, tri.a)), { x = 0, y = 0, z = 0 })
	local t2 = Math3D.dot(normal, lineVect)
	if math.abs(t2) < 1e-12 then
		return false
	end
	local d = Math3D.dot(tri.a, normal)
	local t = -(Math3D.dot(normal, start) - d) / t2
	local hit = Math3D.add(start, Math3D.scale(lineVect, t))
	if not isPointInside(tri, hit) then
		return false
	end
	local f = Math3D.lenSq(lineVect)
	return Math3D.lenSq(Math3D.sub(hit, start)) <= f and Math3D.lenSq(Math3D.sub(hit, finish)) <= f
end

--- CheckLine::isTriggered (check_line.cpp:L200-L234): does the segment oldPos -> newPos cross the
--- start line's plane, between 1 m below and 4 m above it (10 m with `ignoreHeight`, used by rubber balls).
function CheckCannon.isTriggered(cannon: Cannon, oldPos: Vec3, newPos: Vec3, ignoreHeight: boolean?): boolean
	local base = if ignoreHeight == true then 3 else 1
	return segmentHitsTriangle(cannon.planes[base], oldPos, newPos)
		or segmentHitsTriangle(cannon.planes[base + 1], oldPos, newPos)
end

--- check_cannon.cpp:L144-L146: the tested segment is front - velocity * dt -> front, where front is the
--- point (0, 0, length / 2) in kart space (kart.cpp:L1423-L1424), not the stored previous position.
function CheckCannon.kartTriggerSegment(
	pos: Vec3,
	rot: Math3D.Quat,
	velocity: Vec3,
	kartLength: number,
	dt: number
): (Vec3, Vec3)
	local _, _, fwd = Math3D.quatBasis(rot)
	local front = Math3D.add(pos, Math3D.scale(fwd, kartLength * 0.5))
	return Math3D.sub(front, Math3D.scale(velocity, dt)), front
end

--- Returns the first cannon crossed by the kart this tick, or nil (check_cannon.cpp:L129-L156).
function CheckCannon.findTriggered(cannons: { Cannon }, oldPos: Vec3, newPos: Vec3, ignoreHeight: boolean?): Cannon?
	for _, cannon in cannons do
		if CheckCannon.isTriggered(cannon, oldPos, newPos, ignoreHeight) then
			return cannon
		end
	end
	return nil
end

return CheckCannon
