--!strict
-- tests/LightSphereBeachBall.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- gran_paradiso_island beach balls (sphere, mass 5.0, radius 0.8685; scene.xml:L22-L28) are light movables: a 22 m/s
-- kart gives them the mass-ratio impulse uncapped and keeps its speed (TrackObjectTuning.object.LIGHT_BODY_MAX_MASS_KG).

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

local BALL_Z = 30.0

local function makeBall(mass: number): (TrackObjectWorld.World, any)
	local spec: TrackObjectWorld.ObjectSpec = {
		id = "Cube.028",
		kind = "movable",
		shape = "sphere",
		half = { 0.8685, 0.8685, 0.8685 },
		center = { 0, 0.8685, 0 },
		pos = { 0, 0, BALL_Z },
		hpr = { 0, 0, 0 },
		mass = mass,
	}
	local world = TrackObjectWorld.create({ spec })
	local body = world.bodies[1]
	for _ = 1, 300 do
		TrackObjectWorld.stepMovables(world, FLOOR, DT)
	end
	return world, body
end

local function makeKart(): KartSolver.KartState
	local profile = KartTuning.buildProfileForKart("tux", "best")
	local kart = KartSolver.createState(profile, { x = 0, y = 0.0, z = 0 }, 0)
	kart.linVel = { x = 0, y = 0, z = 22 }
	kart.speed = 22
	return kart
end

local INPUT = { accel = 1, brake = false, steer = 0, drift = false }

return {
	{
		name = "a 5 kg beach ball is knocked away at kart speed and a 22 m/s kart keeps its speed (no pass-through)",
		fn = function()
			local world, body = makeBall(5.0)
			local kart = makeKart()
			local control = makeKart() -- identical kart on the same floor with no ball
			local contactTick: number? = nil
			local peakBall = 0.0
			local minAhead = math.huge
			for tick = 1, 120 * 3 do
				KartSolver.step(kart, INPUT, FLOOR, DT)
				KartSolver.step(control, INPUT, FLOOR, DT)
				TrackObjectWorld.collideKart(world, kart, 0)
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
				local ballSpeed = math.sqrt(body.linVel.x ^ 2 + body.linVel.z ^ 2)
				peakBall = math.max(peakBall, ballSpeed)
				if contactTick == nil and body.pos.z > BALL_Z + 0.8685 + 0.01 then
					contactTick = tick
				end
				if contactTick ~= nil then
					minAhead = math.min(minAhead, body.pos.z - kart.pos.z)
				end
			end
			assert(contactTick ~= nil, "the kart reached the ball and woke it")
			assert(
				peakBall > TrackObjectTuning.object.MAX_IMPACT_SPEED_MPS + 5.0,
				"light ball is not held to the heavy-body cap: " .. peakBall
			)
			assert(peakBall < 25.0, "ball never outruns the kart by much: " .. peakBall)
			assert(
				kart.speed > control.speed - 1.5,
				string.format("kart keeps its speed (%.2f vs %.2f without the ball)", kart.speed, control.speed)
			)
			assert(minAhead > 0.3, "the kart never passes the ball centre: " .. minAhead)
		end,
	},
	{
		name = "heavy bodies stay capped: a 30 kg box is still held to MAX_IMPACT_SPEED_MPS",
		fn = function()
			local spec: TrackObjectWorld.ObjectSpec = {
				id = "crate",
				kind = "movable",
				shape = "box",
				half = { 0.6, 0.9, 0.1 },
				center = { 0, 0.9, 0 },
				pos = { 0, 0, BALL_Z },
				hpr = { 0, 0, 0 },
				mass = 30,
			}
			local world = TrackObjectWorld.create({ spec })
			local body = world.bodies[1]
			for _ = 1, 300 do
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
			end
			local kart = makeKart()
			local peak = 0.0
			for _ = 1, 120 * 3 do
				KartSolver.step(kart, INPUT, FLOOR, DT)
				TrackObjectWorld.collideKart(world, kart, 0)
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
				peak = math.max(peak, math.sqrt(body.linVel.x ^ 2 + body.linVel.z ^ 2))
			end
			assert(peak <= TrackObjectTuning.object.MAX_IMPACT_SPEED_MPS + 0.01, "heavy launch capped: " .. peak)
			assert(peak > 1.0, "the crate was hit")
		end,
	},
	{
		name = "a hit beach ball resets cleanly and replays identically (Restart Race)",
		fn = function()
			local function run(): (number, number)
				local world, body = makeBall(5.0)
				local kart = makeKart()
				for _ = 1, 120 * 2 do
					KartSolver.step(kart, INPUT, FLOOR, DT)
					TrackObjectWorld.collideKart(world, kart, 0)
					TrackObjectWorld.stepMovables(world, FLOOR, DT)
				end
				local movedZ = body.pos.z
				TrackObjectWorld.reset(world)
				assert(body.pos.z == body.initPos.z and body.pos.y == body.initPos.y, "back at the start pose")
				assert(body.linVel.x == 0 and body.linVel.z == 0 and not body.asleep, "reset clears velocity")
				return movedZ, body.pos.z
			end
			local moved1 = run()
			local moved2 = run()
			assert(moved1 > BALL_Z + 3.0, "the ball was knocked away before the reset: " .. moved1)
			assert(moved1 == moved2, "identical runs give identical results (deterministic)")
		end,
	},
}
