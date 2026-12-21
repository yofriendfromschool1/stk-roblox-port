--!strict
-- tests/MovablePuckWalls.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- icy-racing-maze (add-on): five `cylinderY` pucks, mass 1000, friction -0.5, restitution 0.6 (scene.xml:L9-L18). Bullet
-- collides every movable with the track mesh, `physics-only` invisible_wall.spm included (track.cpp:L882-L903), so a
-- shoved puck stops at the wall. OpenKart's movable step used to have no horizontal collision at all, and the negative
-- friction was a ground *drag* of -7.4 m/s^2 (an acceleration), so a nudged puck sped up and left the rink.

local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local Math3D = require("../src/shared/sim/Math3D")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local DT = FixedStep.FIXED_DT
local WALL_X = 46.0 -- invisible_wall.spm: a zero-thickness shell at x = +-46
local RADIUS = 0.89375 -- puck.spm bounds (extend.x / 2)

-- Floor at y = 0 plus a zero-thickness, two-sided wall at x = WALL_X.
local RINK: KartSolver.WorldQuery = {
	raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): KartSolver.RayHit?
		local best: KartSolver.RayHit? = nil
		if dir.y < -0.5 and origin.y >= 0 and origin.y + dir.y * length <= 0 then
			local t = -origin.y / dir.y
			best = {
				distance = t,
				point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
				normal = { x = 0, y = 1, z = 0 },
				materialName = "stk_generic_ice_a.png",
			}
		end
		if math.abs(dir.x) > 1e-6 then
			local t = (WALL_X - origin.x) / dir.x
			if t >= 0 and t <= length and (best == nil or t < best.distance) then
				best = {
					distance = t,
					point = { x = WALL_X, y = origin.y + dir.y * t, z = origin.z + dir.z * t },
					normal = { x = if dir.x > 0 then -1 else 1, y = 0, z = 0 },
					materialName = "untextured",
				}
			end
		end
		return best
	end,
}

local function makePuck(): (TrackObjectWorld.World, any)
	local spec: TrackObjectWorld.ObjectSpec = {
		id = "Puck",
		kind = "movable",
		shape = "cylinder",
		half = { RADIUS, 0.35911, RADIUS },
		center = { 0.00413, -0.98192, -0.03564 },
		pos = { -0.48, 0, 0.58 },
		hpr = { 0, 0, 0 },
		mass = 1000.0,
		friction = -0.5,
		restitution = 0.6,
		linearDamping = 0.0,
		angularDamping = 0.9,
		resetWhenBelow = -15.0,
	}
	local world = TrackObjectWorld.create({ spec })
	local body = world.bodies[1]
	for _ = 1, 120 do
		TrackObjectWorld.stepMovables(world, RINK, DT)
	end
	return world, body
end

local function shove(body: any, x: number, vx: number)
	body.pos = { x = x, y = body.pos.y, z = 0 }
	body.linVel = { x = vx, y = 0, z = 0 }
	body.asleep = false
	body.restTicks = 0
end

return {
	{
		name = "a puck hit at the 9 m/s impact cap stops at the invisible wall and comes back (no pass-through)",
		fn = function()
			local world, body = makePuck()
			shove(body, 40.0, 9.0)
			local maxX = body.pos.x
			local bounced = false
			for _ = 1, 360 do
				TrackObjectWorld.stepMovables(world, RINK, DT)
				maxX = math.max(maxX, body.pos.x)
				bounced = bounced or body.linVel.x < 0
			end
			assert(maxX <= WALL_X - RADIUS + 0.02, "puck centre crossed the wall plane: " .. maxX)
			assert(bounced, "restitution 0.6 x 0.8 should return the puck")
		end,
	},
	{
		name = "a fast puck cannot tunnel through a zero-thickness wall in one 120 Hz step (swept ray)",
		fn = function()
			local world, body = makePuck()
			shove(body, WALL_X - RADIUS - 0.01, 40.0) -- 0.33 m per tick, past the wall in one step
			local maxX = body.pos.x
			for _ = 1, 30 do
				TrackObjectWorld.stepMovables(world, RINK, DT)
				maxX = math.max(maxX, body.pos.x)
			end
			assert(maxX <= WALL_X - RADIUS + 0.02, "tunnelled to x = " .. maxX)
		end,
	},
	{
		name = "negative friction (-0.5) does not accelerate a sliding puck without bound (0.25 g, only below 25 m/s)",
		fn = function()
			local world, body = makePuck()
			shove(body, -30.0, 1.0)
			local peak = 0.0
			for _ = 1, 720 do -- 6 s in open ice (the wall is 76 m away)
				TrackObjectWorld.stepMovables(world, RINK, DT)
				peak = math.max(peak, math.abs(body.linVel.x))
				if body.pos.x > WALL_X - 3 then
					break
				end
			end
			assert(peak < 26.0, "puck ran away to " .. peak .. " m/s")
		end,
	},
	{
		name = "a puck at rest next to the wall stays put and sleeps (no jitter from the wall fan)",
		fn = function()
			local world, body = makePuck()
			shove(body, WALL_X - RADIUS - 0.001, 0.0)
			for _ = 1, 600 do
				TrackObjectWorld.stepMovables(world, RINK, DT)
			end
			assert(
				body.pos.x <= WALL_X - RADIUS + 0.02 and math.abs(body.linVel.x) < 0.05,
				"puck moved: " .. body.pos.x
			)
		end,
	},
}
