--!strict
-- src/shared/race/modes/CheckGoal.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/check_goal.cpp:L33-L127 (STK 1.5 rev 18627)
-- A soccer goal is a finite line on the XZ plane: it triggers when the ball's previous -> current
-- segment crosses it. Height is ignored (check_goal.cpp:L102-L108 uses toIrrVector2d() = (x, z)).

local Math3D = require("../../sim/Math3D")

type Vec3 = Math3D.Vec3

local CheckGoal = {}

-- core::line2df::intersectWith for two finite segments (irrlicht line2d.h): proper or touching crossing.
function CheckGoal.segmentsIntersect(
	ax: number,
	az: number,
	bx: number,
	bz: number,
	cx: number,
	cz: number,
	dx: number,
	dz: number
): boolean
	local rx, rz = bx - ax, bz - az
	local sx, sz = dx - cx, dz - cz
	local denom = rx * sz - rz * sx
	local qx, qz = cx - ax, cz - az
	if math.abs(denom) < 1e-12 then
		-- parallel: only the collinear overlap counts
		if math.abs(qx * rz - qz * rx) > 1e-9 then
			return false
		end
		local rr = rx * rx + rz * rz
		if rr < 1e-18 then
			return qx == 0 and qz == 0
		end
		local t0 = (qx * rx + qz * rz) / rr
		local t1 = t0 + (sx * rx + sz * rz) / rr
		return math.max(0, math.min(t0, t1)) <= math.min(1, math.max(t0, t1))
	end
	local t = (qx * sz - qz * sx) / denom
	local u = (qx * rz - qz * rx) / denom
	return t >= 0 and t <= 1 and u >= 0 and u <= 1
end

-- True when the ball moved across the goal line `p1 -> p2` between two ticks.
function CheckGoal.crossed(prev: Vec3, cur: Vec3, p1: Vec3, p2: Vec3): boolean
	return CheckGoal.segmentsIntersect(p1.x, p1.z, p2.x, p2.z, prev.x, prev.z, cur.x, cur.z)
end

return table.freeze(CheckGoal)
