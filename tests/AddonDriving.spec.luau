--!strict
-- tests/AddonDriving.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Regressions from add-on playtests: banked roads (what-a-great-game), steep ramps (gogi-kavaro), pipe walls
-- (pipe-arena).

local AIController = require("../src/shared/ai/AIController")
local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")

local IDLE: KartSolver.KartInput = { accel = 0, brake = false, steer = 0, drift = false }

local function withMaterials(entries: { [string]: SurfaceMaterials.MaterialOverrides }, fn: () -> ())
	SurfaceMaterials.register("addon_driving_spec", entries)
	SurfaceMaterials.setActive("addon_driving_spec")
	local ok, err = pcall(fn)
	SurfaceMaterials.setActive("sandtrack")
	assert(ok, tostring(err))
end

-- An infinite plane through the origin.
local function plane(normal: Math3D.Vec3, material: string): KartSolver.WorldQuery
	return {
		raycast = function(origin, dir, length)
			local denom = Math3D.dot(normal, dir)
			if denom >= -1e-9 then
				return nil
			end
			local t = -Math3D.dot(normal, origin) / denom
			if t < 0 or t > length then
				return nil
			end
			return {
				distance = t,
				point = Math3D.add(origin, Math3D.scale(dir, t)),
				normal = normal,
				materialName = material,
			}
		end,
	}
end

-- Out along x at height 0, back 8 m to the side and 3 m lower.
local function twoLevelLoop(heightMin: number?): { AIController.DrivelinePoint }
	local points: { AIController.DrivelinePoint } = {}
	for i = 0, 10 do
		table.insert(points, { x = i * 10, y = 0, z = 0, heightMin = heightMin })
	end
	for i = 10, 0, -1 do
		table.insert(points, { x = i * 10, y = -3, z = 8, heightMin = heightMin })
	end
	return points
end

local function nodeFor(heightMin: number?): number
	local points = twoLevelLoop(heightMin)
	local kart = KartSolver.createState(KartTuning.buildProfile("medium", "best"), { x = 30, y = 0.3, z = 0 }, 0)
	local ai = AIController.createState(points, kart.pos, 1, {}, "best")
	kart.pos = { x = 50, y = -2, z = 2 } -- on the upper road's banked side, 2 m under its centre
	AIController.computeInput(ai, kart, points, FixedStep.FIXED_DT)
	return ai.trackNodeIdx
end

-- A kart set down across a slope of `degrees`; returns how far it has moved downhill after 3 s.
local function slideAcross(degrees: number, material: string): number
	local rad = math.rad(degrees)
	local normal = { x = -math.sin(rad), y = math.cos(rad), z = 0 }
	local kart = KartSolver.createState(KartTuning.buildProfile("medium", "best"), Math3D.scale(normal, 0.3), 0)
	kart.rot = KartSolver.rescueTargetRotation(0, normal)
	local world = plane(normal, material)
	for _ = 1, 360 do
		KartSolver.step(kart, IDLE, world, FixedStep.FIXED_DT)
	end
	return -kart.pos.x
end

-- A kart driving on a wall, with one chassis hit on that same wall.
local function wallContactCrashes(material: string): boolean
	local normal = { x = -1, y = 0, z = 0 }
	local kart = KartSolver.createState(KartTuning.buildProfile("medium", "best"), { x = -0.3, y = 0, z = 0 }, 0)
	kart.rot = Math3D.quatFromAxisAngle({ x = 0, y = 0, z = 1 }, math.rad(90))
	local world = plane(normal, material)
	local hits = 0
	world.sweepChassis = function()
		hits += 1
		return if hits == 1
			then { fraction = 0.5, point = { x = 0, y = 0, z = 0 }, normal = normal, materialName = material }
			else nil
	end
	kart.linVel = { x = 3, y = 0, z = 5 }
	KartSolver.step(kart, IDLE, world, FixedStep.FIXED_DT)
	assert(hits > 0, "the chassis was swept")
	return kart.wallCrashed
end

-- Flat floor, a 25 degree wedge from z = 0 up to y = 4, and a deck beyond it (gogi-kavaro's centre ramp).
local function wedgeToDeck(): KartSolver.WorldQuery
	local rise = math.tan(math.rad(25))
	local top = 4 / rise
	local slope = Math3D.normalize({ x = 0, y = 1, z = -rise }, { x = 0, y = 1, z = 0 })
	local function surface(z: number): (number, Math3D.Vec3)
		if z < 0 then
			return 0, { x = 0, y = 1, z = 0 }
		elseif z < top then
			return z * rise, slope
		end
		return 4, { x = 0, y = 1, z = 0 }
	end
	return {
		raycast = function(origin, dir, length)
			-- Marched: fine enough for wheel rays of under a metre.
			for i = 0, 100 do
				local t = length * i / 100
				local p = Math3D.add(origin, Math3D.scale(dir, t))
				local y, normal = surface(p.z)
				if p.y <= y then
					return { distance = t, point = p, normal = normal, materialName = "ramp.png" }
				end
			end
			return nil
		end,
	}
end

return {
	{
		name = "a kart drives from the floor up a wedge ramp and onto its deck",
		fn = function()
			withMaterials({ ["ramp.png"] = {} }, function()
				local kart =
					KartSolver.createState(KartTuning.buildProfile("medium", "best"), { x = 0, y = 0.3, z = -8 }, 0)
				local world = wedgeToDeck()
				for _ = 1, 480 do
					KartSolver.step(
						kart,
						{ accel = 1, brake = false, steer = 0, drift = false },
						world,
						FixedStep.FIXED_DT
					)
				end
				assert(
					kart.pos.z > 15 and kart.pos.y > 4,
					string.format("on the deck: z %.1f y %.1f", kart.pos.z, kart.pos.y)
				)
				assert(kart.speed > 8, "still driving at " .. kart.speed)
			end)
		end,
	},
	{
		name = "the AI keeps a banked road's node inside the track's height-testing window",
		fn = function()
			local upper, lower = nodeFor(-5), nodeFor(nil)
			assert(upper == 6, "stays on the upper road, node " .. upper)
			assert(lower > 11, "control: the default window drops to the lower road, node " .. lower)
		end,
	},
	{
		name = "slopeGripMinDot holds a kart on a slope steeper than upstream allows",
		fn = function()
			withMaterials({ ["ramp.png"] = { slopeGripMinDot = 0.64 }, ["stock.png"] = {} }, function()
				local held, slid = slideAcross(40, "ramp.png"), slideAcross(40, "stock.png")
				assert(math.abs(held) < 0.5, "held, moved " .. held)
				assert(slid > 3, "control: stock grip slides, moved " .. slid)
			end)
		end,
	},
	{
		name = "a has-gravity wall the kart is driving on is not a wall crash",
		fn = function()
			withMaterials({ ["pipe.png"] = { hasGravity = true }, ["brick.png"] = {} }, function()
				assert(not wallContactCrashes("pipe.png"), "pipe surface is floor")
				assert(wallContactCrashes("brick.png"), "control: a vertical plain wall still crashes")
			end)
		end,
	},
}
