--!strict
-- tests/support/AIWorld.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Flat ground with optional half-space walls, a square test circuit, and a closed AI -> solver loop.

local AIController = require("../../src/shared/ai/AIController")
local KartSolver = require("../../src/shared/sim/KartSolver")
local KartTuning = require("../../src/shared/KartTuning")
local Math3D = require("../../src/shared/sim/Math3D")

type Vec3 = Math3D.Vec3

export type Wall = { point: Vec3, normal: Vec3 }

export type Racer = {
	kart: KartSolver.KartState,
	ai: AIController.AIState,
	pts: { AIController.DrivelinePoint },
	world: KartSolver.WorldQuery,
	tick: number,
}

local AIWorld = {}

AIWorld.DT = 1.0 / 120.0
AIWorld.SPACING = 6.0
AIWorld.SIDE_NODES = 12

-- Counter-clockwise square (seen from +Y): +X along z = 0, then +Z, -X, -Z. Node 1 is the origin corner.
function AIWorld.squareTrack(): { AIController.DrivelinePoint }
	local side = AIWorld.SIDE_NODES * AIWorld.SPACING
	local pts: { AIController.DrivelinePoint } = {}
	local corners = { { 0, 0, 1, 0 }, { side, 0, 0, 1 }, { side, side, -1, 0 }, { 0, side, 0, -1 } }
	for _, c in corners do
		for i = 0, AIWorld.SIDE_NODES - 1 do
			local d = i * AIWorld.SPACING
			table.insert(pts, { x = c[1] + c[3] * d, y = 0.0, z = c[2] + c[4] * d })
		end
	end
	return pts
end

local function effectiveRadius(rot: Math3D.Quat, half: Vec3, n: Vec3): number
	local r, u, f = Math3D.quatBasis(rot)
	return half.x * math.abs(Math3D.dot(r, n))
		+ half.y * math.abs(Math3D.dot(u, n))
		+ half.z * math.abs(Math3D.dot(f, n))
end

function AIWorld.world(walls: { Wall }?): KartSolver.WorldQuery
	local planes = walls or {}
	local query: KartSolver.WorldQuery = {
		raycast = function(origin: Vec3, dir: Vec3, length: number): any
			if dir.y < -1e-9 and origin.y >= 0.0 then
				local t = -origin.y / dir.y
				if t <= length then
					return {
						distance = t,
						point = { x = origin.x + dir.x * t, y = 0.0, z = origin.z + dir.z * t },
						normal = { x = 0, y = 1, z = 0 },
						materialName = "road.jpg",
					}
				end
			end
			return nil
		end,
	}
	if #planes > 0 then
		query.sweepChassis = function(center: Vec3, rot: Math3D.Quat, half: Vec3, delta: Vec3): any
			local best: any = nil
			for _, wall in planes do
				local radius = effectiveRadius(rot, half, wall.normal)
				local d0 = Math3D.dot(Math3D.sub(center, wall.point), wall.normal) - radius
				local dd = Math3D.dot(delta, wall.normal)
				if dd < -1e-9 then
					local frac = if d0 <= 0 then 0.0 else d0 / -dd
					if frac <= 1.0 and (best == nil or frac < best.fraction) then
						local at = Math3D.add(center, Math3D.scale(delta, frac))
						best = {
							fraction = frac,
							point = Math3D.sub(at, Math3D.scale(wall.normal, radius)),
							normal = wall.normal,
							materialName = "stone.jpg",
						}
					end
				end
			end
			return best
		end
		query.checkChassisOverlap = function(center: Vec3, rot: Math3D.Quat, half: Vec3): boolean
			for _, wall in planes do
				local radius = effectiveRadius(rot, half, wall.normal)
				if Math3D.dot(Math3D.sub(center, wall.point), wall.normal) - radius < -1e-5 then
					return true
				end
			end
			return false
		end
	end
	return query
end

-- Teleport with a chosen heading and world velocity (what a bump, spin or rescue does to the sim).
function AIWorld.place(kart: KartSolver.KartState, x: number, z: number, yaw: number, vx: number, vz: number)
	kart.pos = { x = x, y = 0.3, z = z }
	kart.prevPos = { x = x, y = 0.3, z = z }
	kart.lastSafePos = { x = x, y = 0.3, z = z }
	kart.rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw)
	kart.lastSafeRot = kart.rot
	kart.linVel = { x = vx, y = 0.0, z = vz }
	kart.angVel = { x = 0, y = 0, z = 0 }
	kart.speed = vx * math.sin(yaw) + vz * math.cos(yaw)
end

function AIWorld.racer(
	pts: { AIController.DrivelinePoint },
	x: number,
	z: number,
	yaw: number,
	speed: number,
	walls: { Wall }?
): Racer
	local prof = KartTuning.buildProfileForKart("tux", "best")
	local kart = KartSolver.createState(prof, { x = x, y = 0.3, z = z }, yaw, 4242)
	AIWorld.place(kart, x, z, yaw, math.sin(yaw) * speed, math.cos(yaw) * speed)
	local ai = AIController.createState(pts, kart.pos, 4242, nil, "best")
	ai.lateralOffsetM = 0.0
	return { kart = kart, ai = ai, pts = pts, world = AIWorld.world(walls), tick = 0 }
end

function AIWorld.step(r: Racer): KartSolver.KartInput
	r.tick += 1
	local input = AIController.computeInput(r.ai, r.kart, r.pts, AIWorld.DT, nil, {
		difficulty = "best",
		applySpeedCap = false,
	})
	KartSolver.step(r.kart, input, r.world, AIWorld.DT)
	return input
end

-- Angle (rad) between the kart's nose and the driveline direction at the AI's current node.
function AIWorld.headingError(r: Racer): number
	local p0 = r.pts[r.ai.trackNodeIdx]
	local p1 = r.pts[(r.ai.trackNodeIdx % #r.pts) + 1]
	local _, _, fwd = Math3D.quatBasis(r.kart.rot)
	local len = math.sqrt((p1.x - p0.x) ^ 2 + (p1.z - p0.z) ^ 2)
	local cos = (fwd.x * (p1.x - p0.x) + fwd.z * (p1.z - p0.z)) / len
	return math.acos(math.clamp(cos, -1.0, 1.0))
end

-- True when the kart is moving faster than 2 m/s more than 100 degrees away from the driveline direction.
function AIWorld.isWrongWay(r: Racer): boolean
	local p0 = r.pts[r.ai.trackNodeIdx]
	local p1 = r.pts[(r.ai.trackNodeIdx % #r.pts) + 1]
	local v = r.kart.linVel
	local speed = math.sqrt(v.x * v.x + v.z * v.z)
	if speed <= 2.0 then
		return false
	end
	local len = math.sqrt((p1.x - p0.x) ^ 2 + (p1.z - p0.z) ^ 2)
	local cos = (v.x * (p1.x - p0.x) + v.z * (p1.z - p0.z)) / (len * speed)
	return cos < math.cos(math.rad(100))
end

return table.freeze(AIWorld)
