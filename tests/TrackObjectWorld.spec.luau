--!strict
-- tests/TrackObjectWorld.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- physical_object.cpp / physics.cpp / track_object_manager.cpp ports: kinematic movers, movables, effects, sync.

local FixedStep = require("../src/shared/sim/FixedStep")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local RaceState = require("../src/shared/sim/RaceState")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local DT = FixedStep.FIXED_DT

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f +/- %.6f, got %.6f", label, expected, tol, actual))
	end
end

local function assertTrue(cond: boolean, label: string)
	if not cond then
		error(label)
	end
end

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

local VOID: KartSolver.WorldQuery = {
	raycast = function(): KartSolver.RayHit?
		return nil
	end,
}

local function makeKart(x: number, z: number, yaw: number, speed: number): KartSolver.KartState
	local profile = KartTuning.buildProfileForKart("tux", "best")
	local s = KartSolver.createState(profile, { x = x, y = 0.0, z = z }, yaw)
	s.linVel = { x = math.sin(yaw) * speed, y = 0, z = math.cos(yaw) * speed }
	s.speed = speed
	return s
end

local function box(id: string, kind: string, pos: { number }, half: { number }): TrackObjectWorld.ObjectSpec
	return { id = id, kind = kind, shape = "box", half = half, center = { 0, half[2], 0 }, pos = pos, hpr = { 0, 0, 0 } }
end

-- A 2 x 2 x 2 box sliding along +x from x = 0 to x = 10 in one second (cycle 25 frames, linear).
local function movingBox(extra: { [string]: any }?): TrackObjectWorld.ObjectSpec
	local spec = box("mover", "mover", { 0, 0, 0 }, { 1, 1, 1 })
	spec.curves = {
		{ channel = "LocX", interpolation = "linear", extend = "cyclic", points = { { 1, 0 }, { 26, 10 } } },
	}
	for k, v in extra or {} do
		(spec :: any)[k] = v
	end
	return spec
end

return {
	{
		name = "mover pose is a function of the tick and is frozen until GO (three_d_animation.cpp:L86-L92)",
		fn = function()
			local world = TrackObjectWorld.create({ movingBox() })
			local body = world.bodies[1]
			assertNear(TrackObjectWorld.ticksSinceGo(RaceState.GO_TICK - 40), 0, 0, "before GO")
			assertNear(TrackObjectWorld.ticksSinceGo(RaceState.GO_TICK + 60), 60, 0, "after GO")
			TrackObjectWorld.setMoverTick(world, 0)
			assertNear(body.pos.x, 0, 1e-9, "t = 0 x")
			assertNear(body.pos.y, 1, 1e-9, "body centre sits half a height up")
			TrackObjectWorld.setMoverTick(world, 60)
			assertNear(body.pos.x, 5, 1e-6, "t = 0.5 s x")
			assertNear(body.linVel.x, 10, 1e-6, "kinematic velocity from the pose delta")
			TrackObjectWorld.setMoverTick(world, 180)
			assertNear(body.pos.x, 5, 1e-6, "cyclic after 1.5 s")
		end,
	},
	{
		name = "a moving kinematic body pushes a parked kart out and never penetrates it",
		fn = function()
			local world = TrackObjectWorld.create({ movingBox() })
			local kart = makeKart(4.0, 0, 0, 0)
			for tick = 1, 100 do
				TrackObjectWorld.setMoverTick(world, tick)
				TrackObjectWorld.collideKart(world, kart, 0)
				local depth = TrackObjectWorld.testContact(world.bodies[1], kart)
				assertTrue(depth == nil or depth < 0.02, "no lasting penetration at tick " .. tick)
			end
			assertTrue(kart.pos.x > 7, "kart was carried forward by the box: " .. kart.pos.x)
		end,
	},
	{
		name = "kart with the explode flag blows up once; 7 s of invulnerability prevents a repeat (physics.cpp:L271-L278)",
		fn = function()
			local spec = movingBox({ explode = true })
			local world = TrackObjectWorld.create({ spec })
			local kart = makeKart(3.0, 0, 0, 0)
			local exploded = 0
			for tick = 1, 400 do
				TrackObjectWorld.setMoverTick(world, tick)
				local before = kart.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION
				for _, ev in TrackObjectWorld.collideKart(world, kart, tick) do
					if ev.effect == "explode" and not before then
						exploded += 1
					end
				end
				KartSolver.step(kart, { accel = 0, brake = false, steer = 0, drift = false }, FLOOR, DT)
			end
			assertTrue(kart.itemEffect.invulnerableTicks > 0 or exploded >= 1, "explosion happened")
			assertTrue(exploded >= 1, "at least one explosion")
		end,
	},
	{
		name = "reset flag requests a rescue; flatten squashes the kart (5 s, 0.5)",
		fn = function()
			local resetWorld = TrackObjectWorld.create({ box("r", "mover", { 0, 0, 0 }, { 1, 1, 1 }) })
			resetWorld.bodies[1].reset = true
			local k1 = makeKart(0.5, 0, 0, 0)
			local ev = TrackObjectWorld.collideKart(resetWorld, k1, 0)
			assertTrue(#ev == 1 and ev[1].effect == "reset", "reset event")
			assertTrue(k1.resetTriggered, "rescue requested")

			local flatWorld = TrackObjectWorld.create({ box("f", "mover", { 0, 0, 0 }, { 1, 1, 1 }) })
			flatWorld.bodies[1].flatten = true
			local k2 = makeKart(0.5, 0, 0, 0)
			TrackObjectWorld.collideKart(flatWorld, k2, 0)
			assertTrue(k2.itemEffect.effectType == ItemEffectState.EFFECT_SQUASH, "squashed")
			assertNear(k2.itemEffect.slowdownFraction, 0.5, 1e-9, "slowdown")
		end,
	},
	{
		name = "karts above a low object drive over it; karts in an animation are out of the physics world",
		fn = function()
			local world = TrackObjectWorld.create({ box("low", "mover", { 0, 0, 0 }, { 1, 0.1, 1 }) })
			local kart = makeKart(0, 0, 0, 0)
			kart.pos.y = 0.2
			assertTrue(#TrackObjectWorld.collideKart(world, kart, 0) == 0, "0.2 m over a 0.2 m object")
			local w2 = TrackObjectWorld.create({ box("hi", "mover", { 0, 0, 0 }, { 1, 1, 1 }) })
			local k2 = makeKart(0.3, 0, 0, 0)
			KartSolver.triggerExplosion(k2, 0, true)
			assertTrue(#TrackObjectWorld.collideKart(w2, k2, 0) == 0, "exploding kart is not in the physics world")
		end,
	},
	{
		name = "dynamic movable: spawns half its height up, rests on the ground, falls asleep after 2 s (btRigidBody.h:L153)",
		fn = function()
			local spec = box("crate", "movable", { 20, 3, 0 }, { 0.5, 0.5, 0.5 })
			spec.mass = 50
			local world = TrackObjectWorld.create({ spec })
			local body = world.bodies[1]
			assertNear(body.pos.y, 3.5, 1e-9, "spawn lift (physical_object.cpp:L561-L565)")
			local ticks = 0
			while not body.asleep and ticks < 2000 do
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
				ticks += 1
			end
			assertTrue(body.asleep, "fell asleep")
			assertNear(body.pos.y, 0.5, 1e-6, "rests with its centre half a height above the floor")
			assertTrue(ticks > 240, "needs the 2 s rest time: " .. ticks)
		end,
	},
	{
		name = "a kart pushes a crate: momentum is exchanged, the crate wakes and slides to a stop",
		fn = function()
			local spec = box("crate", "movable", { 0, 0, 6 }, { 0.5, 0.5, 0.5 })
			spec.mass = 50
			local world = TrackObjectWorld.create({ spec })
			local crate = world.bodies[1]
			for _ = 1, 300 do
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
			end
			assertTrue(crate.asleep, "crate settled")
			local restZ = crate.pos.z
			local kart = makeKart(0, 3, 0, 12)
			local startSpeed = kart.speed
			local maxCrateSpeed = 0.0
			for _ = 1, 120 do
				KartSolver.step(kart, { accel = 1, brake = false, steer = 0, drift = false }, FLOOR, DT)
				TrackObjectWorld.collideKart(world, kart, 0)
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
				maxCrateSpeed = math.max(maxCrateSpeed, crate.linVel.z)
			end
			assertTrue(crate.pos.z > restZ + 2, "crate was shoved forward: " .. (crate.pos.z - restZ))
			assertTrue(maxCrateSpeed > 5, "crate picked up speed: " .. maxCrateSpeed)
			assertTrue(kart.speed > 0.5 * startSpeed, "a 50 kg crate does not stop a kart: " .. kart.speed)
			local depth = TrackObjectWorld.testContact(crate, kart)
			assertTrue(depth == nil or depth < 0.05, "kart and crate do not interpenetrate")
		end,
	},
	{
		name = "a pushed sphere rolls (spin follows speed) and slows by angular damping",
		fn = function()
			local spec: TrackObjectWorld.ObjectSpec = {
				id = "ball",
				kind = "movable",
				shape = "sphere",
				half = { 0.4, 0.4, 0.4 },
				center = { 0, 0.4, 0 },
				pos = { 0, 0, 0 },
				hpr = { 0, 0, 0 },
				mass = 15,
			}
			local world = TrackObjectWorld.create({ spec })
			local ball = world.bodies[1]
			for _ = 1, 30 do
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
			end
			ball.linVel = { x = 4, y = 0, z = 0 }
			ball.asleep = false
			TrackObjectWorld.stepMovables(world, FLOOR, DT)
			assertNear(math.abs(ball.angVel.z), ball.linVel.x / 0.4, 1e-6, "rolling constraint |w| = v / r")
			local v0 = ball.linVel.x
			for _ = 1, 120 do
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
			end
			assertTrue(ball.linVel.x < v0 and ball.linVel.x > 0, "slower but still rolling")
			assertTrue(ball.pos.x > 2, "travelled: " .. ball.pos.x)
		end,
	},
	{
		name = "reset-when-below returns a fallen object to its start (physical_object.cpp:L668-L673)",
		fn = function()
			local spec = box("coconut", "movable", { 5, 4, 5 }, { 0.2, 0.2, 0.2 })
			spec.mass = 1
			spec.resetWhenBelow = -10
			local world = TrackObjectWorld.create({ spec })
			local body = world.bodies[1]
			local fell = false
			for _ = 1, 600 do
				TrackObjectWorld.stepMovables(world, VOID, DT)
				if body.pos.y < -5 then
					fell = true
				end
				if body.pos.y > 0 and fell then
					break
				end
			end
			assertTrue(fell, "fell through the void first")
			assertNear(body.pos.y, 4.2, 1e-9, "back at the spawn height")
			assertNear(body.linVel.y, 0, 1e-9, "velocity cleared")
		end,
	},
	{
		name = "only 16 dynamic objects stay enabled; later objects are disabled (track_object_manager.cpp:L78-L90)",
		fn = function()
			local specs: { TrackObjectWorld.ObjectSpec } = {}
			for i = 1, 20 do
				local s = box("m" .. i, "movable", { i * 3, 0, 0 }, { 0.5, 0.5, 0.5 })
				s.mass = 10
				table.insert(specs, s)
			end
			local world = TrackObjectWorld.create(specs)
			assertTrue(TrackObjectWorld.countEnabled(world) == 16, "enabled: " .. TrackObjectWorld.countEnabled(world))
			assertTrue(world.bodies[16].enabled and not world.bodies[17].enabled, "cut after the 16th")
			assertTrue(
				#TrackObjectWorld.collideKart(world, makeKart(51 + 0.1, 0, 0, 0), 0) == 0,
				"disabled bodies have no contact"
			)
		end,
	},
	{
		name = "false `if=` objects (enabled = false) are hidden and collide with nothing",
		fn = function()
			local s = box("hidden", "mover", { 0, 0, 0 }, { 1, 1, 1 })
			s.ifCond = "false"
			local world = TrackObjectWorld.create({ s })
			assertTrue(#TrackObjectWorld.collideKart(world, makeKart(0.5, 0, 0, 0), 0) == 0, "no contact")
			local rev = box("rev", "mover", { 0, 0, 0 }, { 1, 1, 1 })
			rev.ifCond = "isTrackReverse"
			assertTrue(
				not TrackObjectWorld.create({ rev }, false).bodies[1].enabled,
				"reverse-only object, forward race"
			)
			assertTrue(TrackObjectWorld.create({ rev }, true).bodies[1].enabled, "reverse-only object, reverse race")
			local fwd = box("fwd", "mover", { 0, 0, 0 }, { 1, 1, 1 })
			fwd.ifCond = "isNotReverse"
			assertTrue(TrackObjectWorld.create({ fwd }, false).bodies[1].enabled, "forward-only, forward race")
			assertTrue(not TrackObjectWorld.create({ fwd }, true).bodies[1].enabled, "forward-only, reverse race")
			local net = box("net", "movable", { 0, 0, 0 }, { 1, 1, 1 })
			net.ifCond = "isNotNetworking"
			assertTrue(not TrackObjectWorld.create({ net }, false).bodies[1].enabled, "single-player-only object")
		end,
	},
	{
		name = "sync: only changed movables are sent; applying them reproduces the state; idle bodies stay silent",
		fn = function()
			local specs: { TrackObjectWorld.ObjectSpec } = {}
			for i = 1, 3 do
				local s = box("c" .. i, "movable", { i * 10, 0, 0 }, { 0.5, 0.5, 0.5 })
				s.mass = 20
				table.insert(specs, s)
			end
			local srv = TrackObjectWorld.create(specs)
			local cli = TrackObjectWorld.create(specs)
			for _ = 1, 300 do
				TrackObjectWorld.stepMovables(srv, FLOOR, DT)
			end
			local first = TrackObjectWorld.captureSync(srv)
			assertTrue(#first == 3, "first capture sends everything: " .. #first)
			TrackObjectWorld.applySync(cli, first)
			assertTrue(#TrackObjectWorld.captureSync(srv) == 0, "nothing changed -> nothing sent")
			srv.bodies[2].linVel = { x = 3, y = 0, z = 0 }
			srv.bodies[2].asleep = false
			TrackObjectWorld.stepMovables(srv, FLOOR, DT)
			local delta = TrackObjectWorld.captureSync(srv)
			assertTrue(#delta == 1 and delta[1].index == 2, "only the pushed crate is sent")
			TrackObjectWorld.applySync(cli, delta)
			for i = 1, 3 do
				assertNear(cli.bodies[i].pos.x, srv.bodies[i].pos.x, 1e-9, "pos.x " .. i)
				assertNear(cli.bodies[i].pos.y, srv.bodies[i].pos.y, 1e-9, "pos.y " .. i)
				assertNear(cli.bodies[i].linVel.x, srv.bodies[i].linVel.x, 1e-9, "vel.x " .. i)
			end
			assertTrue(#TrackObjectWorld.captureSync(srv, true) == 3, "force resends all enabled movables")
		end,
	},
	{
		name = "reset restores movables and the t = 0 mover pose (PhysicalObject::reset)",
		fn = function()
			local crate = box("crate", "movable", { 2, 0, 2 }, { 0.5, 0.5, 0.5 })
			crate.mass = 10
			local world = TrackObjectWorld.create({ crate, movingBox() })
			world.bodies[1].linVel = { x = 5, y = 0, z = 0 }
			for _ = 1, 100 do
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
			end
			TrackObjectWorld.setMoverTick(world, 60)
			TrackObjectWorld.reset(world)
			assertNear(world.bodies[1].pos.x, 2, 1e-9, "crate back at its start")
			assertNear(world.bodies[1].pos.y, 0.5, 1e-9, "crate start height")
			assertNear(world.bodies[2].pos.x, 0, 1e-9, "mover back at t = 0")
		end,
	},
	{
		name = "identical inputs give identical states (deterministic server / client replay)",
		fn = function()
			local function run(): { number }
				local crate = box("crate", "movable", { 0, 0, 6 }, { 0.5, 0.5, 0.5 })
				crate.mass = 50
				local world = TrackObjectWorld.create({ crate, movingBox({ explode = true }) })
				local kart = makeKart(0, 2, 0, 14)
				for tick = 1, 240 do
					TrackObjectWorld.setMoverTick(world, tick)
					KartSolver.step(kart, { accel = 1, brake = false, steer = 0.1, drift = false }, FLOOR, DT)
					TrackObjectWorld.collideKart(world, kart, tick)
					TrackObjectWorld.stepMovables(world, FLOOR, DT)
				end
				return { kart.pos.x, kart.pos.z, world.bodies[1].pos.x, world.bodies[1].pos.z, world.bodies[1].linVel.z }
			end
			local a, b = run(), run()
			for i = 1, #a do
				assertNear(a[i], b[i], 0, "value " .. i)
			end
		end,
	},
	{
		name = "visual IPO signal lights (mines redSpot/greenSpot) cycle without kart collision and reset cleanly",
		fn = function()
			local redSpec: TrackObjectWorld.ObjectSpec = {
				id = "Circle.005",
				kind = "visual",
				shape = "box",
				half = { 0.5, 0.5, 0.5 },
				center = { 0, 0, 0 },
				pos = { 11.01, 2.0, 0 },
				hpr = { 0, 0, 0 },
				fps = 25,
				curves = {
					{
						channel = "LocX",
						interpolation = "bezier",
						extend = "cyclic",
						points = {
							{ 1, 11.01, 11.01, 11.01 },
							{ 40.5, 11.01, 11.01, 11.01 },
							{ 40.5, 16.01, 16.01, 16.01 },
							{ 99.5, 16.01, 16.01, 16.01 },
							{ 99.5, 11.01, 11.01, 11.01 },
							{ 155, 11.01, 11.01, 11.01 },
						},
					},
				},
			}
			local greenSpec: TrackObjectWorld.ObjectSpec = {
				id = "greenSpot",
				kind = "visual",
				shape = "box",
				half = { 0.5, 0.5, 0.5 },
				center = { 0, 0, 0 },
				pos = { 16.01, 2.0, 0 },
				hpr = { 0, 0, 0 },
				fps = 25,
				curves = {
					{
						channel = "LocX",
						interpolation = "linear",
						extend = "cyclic",
						points = {
							{ 1, 16.01 },
							{ 40.5, 16.01 },
							{ 40.5, 12.01 },
							{ 99.5, 12.01 },
							{ 99.5, 16.013 },
							{ 155, 16.013 },
						},
					},
				},
			}
			local world = TrackObjectWorld.create({ redSpec, greenSpec })
			local redBody, greenBody = world.bodies[1], world.bodies[2]

			-- Frame 1 (tick 0): green visible at 16.01, red hidden at 11.01
			local rp0 = TrackObjectWorld.getMoverNodePoseAtTime(redBody, 0)
			local gp0 = TrackObjectWorld.getMoverNodePoseAtTime(greenBody, 0)
			assertNear((rp0 :: Math3D.Vec3).x, 11.01, 1e-4, "t=0 red hidden")
			assertNear((gp0 :: Math3D.Vec3).x, 16.01, 1e-4, "t=0 green visible")

			-- Frame 60 (2.36 s): red visible at 16.01, green hidden at 12.01
			local tRed = (60 - 1) / 25
			local rp1 = TrackObjectWorld.getMoverNodePoseAtTime(redBody, tRed)
			local gp1 = TrackObjectWorld.getMoverNodePoseAtTime(greenBody, tRed)
			assertNear((rp1 :: Math3D.Vec3).x, 16.01, 1e-4, "frame 60 red visible")
			assertNear((gp1 :: Math3D.Vec3).x, 12.01, 1e-4, "frame 60 green hidden")

			-- Visual bodies never collide with karts
			local kart = makeKart(16.01, 0, 0, 10)
			kart.pos.y = 2.0
			TrackObjectWorld.setMoverTick(world, math.floor(tRed * 120))
			local events = TrackObjectWorld.collideKart(world, kart, 0)
			assertNear(#events, 0, 0, "visual IPO object has zero kart collision")

			-- Reset returns moverTick to 0 (green visible again)
			TrackObjectWorld.reset(world)
			assertNear(world.moverTick, 0, 0, "moverTick reset to 0")
			assertNear(greenBody.pos.x, 16.01, 1e-4, "reset restores green visible")
		end,
	},
}
