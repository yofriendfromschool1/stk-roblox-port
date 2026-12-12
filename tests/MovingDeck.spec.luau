--!strict
-- tests/MovingDeck.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

-- A 16 x 2 x 16 m block sliding along +X at 4 m/s (25 fps curve, linear), nothing else in the world.
local function slidingBlock(): TrackObjectWorld.World
	return TrackObjectWorld.create({
		{
			id = "Block",
			kind = "mover",
			shape = "box",
			half = { 8, 1, 8 },
			center = { 0, 0, 0 },
			pos = { 0, 0, 0 },
			hpr = { 0, 0, 0 },
			scale = { 1, 1, 1 },
			fps = 25,
			curves = {
				{
					channel = "LocX",
					interpolation = "linear",
					extend = "const",
					points = { { 1, 0, 1, 0 }, { 251, 40, 251, 40 } },
				},
			},
		} :: any,
	}, false, "NORMAL_RACE")
end

local nothing: KartSolver.WorldQuery = {
	raycast = function()
		return nil
	end,
}

return {
	{
		name = "a parked kart rides a sliding deck without being pushed",
		fn = function()
			local world = slidingBlock()
			local body = world.byId.Block
			local query = TrackObjectWorld.wrapQuery(nothing, function()
				return world
			end)
			local kart = KartSolver.createState(KartTuning.buildProfile("medium", "best"), { x = 0, y = 1.3, z = 0 }, 0)
			for tick = 1, 600 do
				TrackObjectWorld.setSimMoverTick(world, tick)
				KartSolver.step(kart, { accel = 0, brake = false, steer = 0, drift = false }, query, FixedStep.FIXED_DT)
				assert(#TrackObjectWorld.collideKart(world, kart, tick) == 0, "no side contact while riding")
			end
			assert(body.pos.x > 15, "the block moved " .. body.pos.x)
			assert(math.abs(kart.pos.x - body.pos.x) < 0.05, "carried, offset " .. (kart.pos.x - body.pos.x))
			assert(math.abs(kart.pos.y - 1.29) < 0.05, "resting on top at " .. kart.pos.y)
		end,
	},
	{
		name = "deck rays hit only the top face",
		fn = function()
			local world = slidingBlock()
			local down = { x = 0, y = -1, z = 0 }
			local hit = assert(TrackObjectWorld.raycastDecks(world, { x = 0, y = 3, z = 0 }, down, 5), "top")
			assert(math.abs(hit.point.y - 1) < 1e-6 and hit.normal.y > 0.99, "top face")
			assert(TrackObjectWorld.raycastDecks(world, { x = 0, y = 0, z = 0 }, down, 5) == nil, "from inside")
			assert(TrackObjectWorld.raycastDecks(world, { x = 9, y = 3, z = 0 }, down, 5) == nil, "beside")
			assert(TrackObjectWorld.raycastDecks(world, { x = 0, y = 3, z = 0 }, down, 1) == nil, "too short")
		end,
	},
}
