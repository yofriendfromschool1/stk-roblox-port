--!strict
-- src/shared/vr/VRIK.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Analytic two-bone arm solver and small vector helpers, pure so Lune
-- can test it. The Roblox side (src/client/vr/VRRigApply.lua) turns the joint positions into Bone.Transform values.

local VRIK = {}

export type Vec3 = { x: number, y: number, z: number }

function VRIK.sub(a: Vec3, b: Vec3): Vec3
	return { x = a.x - b.x, y = a.y - b.y, z = a.z - b.z }
end

function VRIK.add(a: Vec3, b: Vec3): Vec3
	return { x = a.x + b.x, y = a.y + b.y, z = a.z + b.z }
end

function VRIK.scale(a: Vec3, s: number): Vec3
	return { x = a.x * s, y = a.y * s, z = a.z * s }
end

function VRIK.dot(a: Vec3, b: Vec3): number
	return a.x * b.x + a.y * b.y + a.z * b.z
end

function VRIK.length(a: Vec3): number
	return math.sqrt(VRIK.dot(a, a))
end

function VRIK.normalize(a: Vec3): Vec3
	local len = VRIK.length(a)
	if len < 1e-9 then
		return { x = 0, y = 0, z = 0 }
	end
	return { x = a.x / len, y = a.y / len, z = a.z / len }
end

function VRIK.cross(a: Vec3, b: Vec3): Vec3
	return {
		x = a.y * b.z - a.z * b.y,
		y = a.z * b.x - a.x * b.z,
		z = a.x * b.y - a.y * b.x,
	}
end

export type Solution = {
	elbow: Vec3,
	hand: Vec3, -- the reached point (the target, or the nearest reachable point on the line to it)
	reached: boolean,
}

-- Place the elbow of a shoulder -> elbow -> wrist chain so the wrist reaches `target`. `pole` is the direction the
-- elbow should bend toward (for a seated driver: down and outward). The wrist stops at full extension when the
-- target is out of reach, and the arm never folds to less than the minimum reach.
function VRIK.solveTwoBone(shoulder: Vec3, target: Vec3, upperLen: number, lowerLen: number, pole: Vec3): Solution
	local toTarget = VRIK.sub(target, shoulder)
	local dist = VRIK.length(toTarget)
	local dir = if dist > 1e-9 then VRIK.scale(toTarget, 1 / dist) else { x = 0, y = 0, z = -1 }
	local minReach = math.abs(upperLen - lowerLen) + 1e-4
	local maxReach = upperLen + lowerLen - 1e-4
	local reached = dist >= minReach and dist <= maxReach
	local d = math.clamp(dist, minReach, maxReach)

	-- Law of cosines: distance along the shoulder->target line to the elbow's foot, and its height off the line.
	local along = (upperLen * upperLen - lowerLen * lowerLen + d * d) / (2 * d)
	local height = math.sqrt(math.max(upperLen * upperLen - along * along, 0))

	-- Pole component perpendicular to the reach line.
	local poleAlong = VRIK.dot(pole, dir)
	local perp = VRIK.sub(pole, VRIK.scale(dir, poleAlong))
	if VRIK.length(perp) < 1e-6 then
		-- Pole parallel to the reach line: bend sideways instead.
		perp = VRIK.cross(dir, { x = 0, y = 1, z = 0 })
		if VRIK.length(perp) < 1e-6 then
			perp = { x = 1, y = 0, z = 0 }
		end
	end
	perp = VRIK.normalize(perp)

	local elbow = VRIK.add(VRIK.add(shoulder, VRIK.scale(dir, along)), VRIK.scale(perp, height))
	local hand = VRIK.add(shoulder, VRIK.scale(dir, d))
	return { elbow = elbow, hand = hand, reached = reached }
end

return VRIK
