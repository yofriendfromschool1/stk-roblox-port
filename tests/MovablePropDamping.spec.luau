--!strict
-- tests/MovablePropDamping.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Race-speed kart hits on volcano_island road_close signs (box, mass 30, scene.xml:L41-L48) and minigolf golf balls
-- (sphere, mass 15, scene.xml:L120-L134) must give a capped, damped motion (TrackObjectTuning.object).

local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local TrackObjectTuning = require("../src/shared/track/TrackObjectTuning")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local DT = FixedStep.FIXED_DT

local FLOOR: KartSolver.WorldQuery = {
	raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): KartSolver.RayHit?
		if dir.y < -0.5 and origin.y >= 0 and origin.y + dir.y * length <= 0 then
			local t = -origin.y / dir.y
			return {
				distance = t,
				point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
				normal = { x = 0, y = 1, z = 0 },
				materialName = "road.jpg",
			}
		end
		return nil
	end,
}

local function hit(shape: string, half: { number }, mass: number): (number, number, number)
	local spec: TrackObjectWorld.ObjectSpec = {
		id = "prop",
		kind = "movable",
		shape = shape,
		half = half,
		center = { 0, half[2], 0 },
		pos = { 0, 0, 30 },
		hpr = { 0, 0, 0 },
		mass = mass,
	}
	local world = TrackObjectWorld.create({ spec })
	local body = world.bodies[1]
	for _ = 1, 300 do
		TrackObjectWorld.stepMovables(world, FLOOR, DT)
	end
	local profile = KartTuning.buildProfileForKart("tux", "best")
	local kart = KartSolver.createState(profile, { x = 0, y = 0.0, z = 0 }, 0)
	kart.linVel = { x = 0, y = 0, z = 25 }
	kart.speed = 25
	local restZ = body.pos.z
	local contactTick: number? = nil
	local peak = 0.0
	local disp2s = 0.0
	local nearRest = false
	for tick = 1, 120 * 14 do
		if contactTick == nil then
			KartSolver.step(kart, { accel = 1, brake = false, steer = 0, drift = false }, FLOOR, DT)
			TrackObjectWorld.collideKart(world, kart, 0)
		end
		TrackObjectWorld.stepMovables(world, FLOOR, DT)
		peak = math.max(peak, math.sqrt(body.linVel.x ^ 2 + body.linVel.z ^ 2))
		if contactTick == nil and body.pos.z > restZ + 0.01 then
			contactTick = tick
			-- the kart is no longer simulated, so only the prop's own deceleration is measured
		end
		if contactTick ~= nil and tick == contactTick + 240 then
			disp2s = body.pos.z - restZ
		end
		if contactTick ~= nil and tick == contactTick + 120 * 8 then
			nearRest = math.sqrt(body.linVel.x ^ 2 + body.linVel.z ^ 2) < 0.1
		end
	end
	assert(contactTick ~= nil, "the kart reached the prop")
	return peak, disp2s, if nearRest then 1 else 0
end

return {
	{
		name = "volcano_island sign (box, 30 kg) hit at race speed: capped launch, short slide, stops",
		fn = function()
			local peak, disp, rest = hit("box", { 0.6, 0.9, 0.1 }, 30)
			assert(peak <= TrackObjectTuning.object.MAX_IMPACT_SPEED_MPS + 0.01, "launch speed capped: " .. peak)
			assert(disp < 8.0, "slid less than 8 m in 2 s: " .. disp)
			assert(rest == 1, "sign is at rest 8 s after the hit")
		end,
	},
	{
		name = "minigolf ball (sphere, 15 kg) hit at race speed: capped launch, damped roll, stops",
		fn = function()
			local peak, disp, rest = hit("sphere", { 0.4, 0.4, 0.4 }, 15)
			assert(peak <= TrackObjectTuning.object.MAX_IMPACT_SPEED_MPS + 0.01, "launch speed capped: " .. peak)
			assert(disp < 12.0, "rolled less than 12 m in 2 s: " .. disp)
			assert(rest == 1, "ball is at rest 8 s after the hit")
		end,
	},
}
