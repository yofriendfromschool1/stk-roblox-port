--!strict
-- tests/RescueGroundSnap.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Rescue target is projected onto the real surface (Track::findGround, src/tracks/track.cpp:L2958-L2979), including
-- floors above the driveline quad inside a covered structure (hacienda hut: terrain -0.99, quad -0.99, floor -0.41,
-- roof 7.34 measured in Studio).

local CheckManager = require("../src/shared/race/CheckManager")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg)
	end
end

local function assertNear(actual: number, expected: number, tol: number, msg: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.4f, got %.4f", msg, expected, actual))
	end
end

-- Stack of infinite horizontal planes; a downward ray returns the highest plane at or below its origin.
local function makePlaneStackWorld(planeYs: { number }): KartSolver.WorldQuery
	return {
		raycast = function(origin, dir, length)
			if dir.y >= 0 then
				return nil
			end
			local bestY: number? = nil
			for _, y in planeYs do
				if y <= origin.y + 1e-9 and (bestY == nil or y > bestY) then
					bestY = y
				end
			end
			if bestY == nil then
				return nil
			end
			local dist = (origin.y - bestY) / -dir.y
			if dist > length then
				return nil
			end
			return {
				distance = dist,
				point = { x = origin.x, y = bestY, z = origin.z },
				normal = { x = 0, y = 1, z = 0 },
				highTireAdhesion = false,
				surfaceGrip = 1.0,
				materialName = "sand",
			}
		end,
	}
end

local TERRAIN_Y = -0.99
local QUAD_Y = -0.99
local FLOOR_Y = -0.41
local ROOF_Y = 7.34

local function runRescue(world: KartSolver.WorldQuery, target: { x: number, y: number, z: number }): (number, number)
	local profile = KartTuning.buildProfile("medium", "best")
	local state = KartSolver.createState(profile, { x = 91.9, y = FLOOR_Y + 0.3, z = 100.0 }, 0)
	state.race.phase = "RACE_PHASE"
	assertTrue(KartSolver.triggerRescue(state, target, 0), "rescue starts")
	local input = { accel = 0, brake = false, steer = 0, drift = false }
	local minY = math.huge
	local lastY = 0
	for _ = 1, 400 do
		KartSolver.step(state, input, world, 1 / 120)
		minY = math.min(minY, state.pos.y)
		lastY = state.pos.y
	end
	return minY, lastY
end

return {
	{
		name = "hut rescue target snaps onto the floor above the quad, not under it or onto the roof",
		fn = function()
			local world = makePlaneStackWorld({ TERRAIN_Y, FLOOR_Y, ROOF_Y })
			local profile = KartTuning.buildProfile("medium", "best")
			local quadTarget = { x = 91.9, y = QUAD_Y + 0.5 * profile.collisionHeight, z = 100.0 }
			assertTrue(quadTarget.y < FLOOR_Y, "unsnapped quad target is below the hut floor (the bug)")

			local snapped = CheckManager.findRescueGround(quadTarget, world)
			assertTrue(snapped ~= nil, "floor found")
			assertNear(
				(snapped :: any).y,
				FLOOR_Y + KartTuning.suspension.rest,
				1e-6,
				"origin = floor + suspension rest"
			)

			local verified, _, ok =
				CheckManager.verifyRescuePlacement(quadTarget, 0, {}, world, profile.collisionHeight)
			assertTrue(ok, "verifyRescuePlacement ok")
			assertNear(verified.y, FLOOR_Y + KartTuning.suspension.rest, 1e-6, "verified pose uses the snapped Y")
		end,
	},
	{
		name = "low roof just above the floor still resolves to the floor (probe stays under the roof)",
		fn = function()
			local lowRoofY = FLOOR_Y + 0.95
			local world = makePlaneStackWorld({ TERRAIN_Y, FLOOR_Y, lowRoofY })
			local quadTarget = { x = 91.9, y = QUAD_Y + 0.3375, z = 100.0 }
			local snapped = CheckManager.findRescueGround(quadTarget, world)
			assertTrue(snapped ~= nil, "floor found")
			assertNear(
				(snapped :: any).y,
				FLOOR_Y + KartTuning.suspension.rest,
				1e-6,
				"snapped to the floor, not the roof"
			)
		end,
	},
	{
		name = "ground more than 5 m below the target is rejected (track.cpp:L2937)",
		fn = function()
			local world = makePlaneStackWorld({ -20.0 })
			assertTrue(CheckManager.findRescueGround({ x = 0, y = 0, z = 0 }, world) == nil, "too far below")
			local nearWorld = makePlaneStackWorld({ -4.5 })
			assertTrue(CheckManager.findRescueGround({ x = 0, y = 0, z = 0 }, nearWorld) ~= nil, "4.5 m below is ok")
		end,
	},
	{
		name = "flat ground keeps the rescue near the old quad pose (no regression on open tracks)",
		fn = function()
			local world = makePlaneStackWorld({ 0.0 })
			local profile = KartTuning.buildProfile("medium", "best")
			local quadTarget = { x = 0, y = 0.5 * profile.collisionHeight, z = 0 }
			local snapped = CheckManager.findRescueGround(quadTarget, world)
			assertTrue(snapped ~= nil, "ground found")
			assertTrue(math.abs((snapped :: any).y - quadTarget.y) < 0.1, "within 10 cm of the old pose")
		end,
	},
	{
		name = "rescued kart never dips below the hut floor during or after the rescue (control: raw quad target does)",
		fn = function()
			local world = makePlaneStackWorld({ TERRAIN_Y, FLOOR_Y, ROOF_Y })
			local profile = KartTuning.buildProfile("medium", "best")
			local rawTarget = { x = 91.9, y = QUAD_Y + 0.5 * profile.collisionHeight, z = 100.0 }

			local rawMin = runRescue(world, rawTarget)
			assertTrue(rawMin < FLOOR_Y - 0.05, "control: unsnapped target sinks below the floor")

			local snapped = CheckManager.verifyRescuePlacement(rawTarget, 0, {}, world, profile.collisionHeight)
			local minY, lastY = runRescue(world, snapped)
			assertTrue(minY >= FLOOR_Y - 0.001, string.format("kart stays above the floor (min y %.3f)", minY))
			assertTrue(lastY >= FLOOR_Y, "settled above the floor")
		end,
	},
}
