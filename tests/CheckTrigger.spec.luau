--!strict
-- tests/CheckTrigger.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Deterministic unit tests for CheckTrigger (point/sphere/cylinder), library-parented TrackObjectWorld movers,
-- and AIController lateral hazard avoidance.

local AIController = require("../src/shared/ai/AIController")
local CheckTrigger = require("../src/shared/race/CheckTrigger")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.5f +- %.5f, got %.5f", msg, expected, eps, actual), 2)
	end
end

return {
	{
		name = "point trigger enforces 3D distance, 240-tick cooldown, and reenable-timeout (check_trigger.cpp:L40-L55)",
		fn = function()
			local world = CheckTrigger.create({
				{
					id = "banana_1",
					triggerType = "point",
					pos = { 10, 0, 20 },
					distance = 5.0,
					action = "throwBanana",
					reenableTimeoutSec = 5.0, -- 600 ticks at 120 Hz
					libraryId = "monkey_1",
					libraryName = "stklib_monkeyCheering_a",
					triggeredObject = "stklib_monkeyCheering_a_main",
				},
			})
			local far = { x = 0, y = 0, z = 0 }
			local near = { x = 12, y = 0, z = 20 } -- dist = 2 < 5
			assertEqual(#CheckTrigger.stepKart(world, "k1", far, far, 0), 0, "far does not fire")
			local ev1 = CheckTrigger.stepKart(world, "k1", far, near, 10)
			assertEqual(#ev1, 1, "fires on approach")
			assertEqual(ev1[1].action, "throwBanana", "action preserved")
			assertEqual(ev1[1].triggeredObject, "stklib_monkeyCheering_a_main", "target preserved")
			-- Within 240-tick cooldown: must not fire
			assertEqual(#CheckTrigger.stepKart(world, "k1", near, near, 100), 0, "blocked by 240-tick cooldown")
			-- Past 240-tick cooldown (10 + 240 = 250) but within 600-tick reenable-timeout (10 + 600 = 610)
			assertEqual(#CheckTrigger.stepKart(world, "k1", near, near, 300), 0, "blocked by reenable-timeout")
			-- Past both cooldown and reenable-timeout (610)
			local ev2 = CheckTrigger.stepKart(world, "k1", near, near, 610)
			assertEqual(#ev2, 1, "fires again after reenable-timeout")
			CheckTrigger.reset(world)
			local ev3 = CheckTrigger.stepKart(world, "k1", far, near, 0)
			assertEqual(#ev3, 1, "reset restores immediate firing at tick 0")
		end,
	},
	{
		name = "sphere and cylinder triggers fire on enter/leave transitions (check_sphere.cpp, check_cylinder.cpp)",
		fn = function()
			local world = CheckTrigger.create({
				{
					id = "sph",
					triggerType = "sphere",
					pos = { 0, 0, 0 },
					radius = 4.0,
					action = "onSphere",
					reenableTimeoutSec = 0,
				},
				{
					id = "cyl",
					triggerType = "cylinder",
					pos = { 50, 0, 0 },
					radius = 3.0,
					height = 10.0,
					action = "onCyl",
					reenableTimeoutSec = 0,
				},
			})
			-- Sphere enter -> stay inside -> leave
			assertEqual(
				#CheckTrigger.stepKart(world, "k1", { x = 10, y = 0, z = 0 }, { x = 2, y = 0, z = 0 }, 1),
				1,
				"sphere enter"
			)
			assertEqual(
				#CheckTrigger.stepKart(world, "k1", { x = 2, y = 0, z = 0 }, { x = 1, y = 0, z = 0 }, 2),
				0,
				"sphere stay inside"
			)
			assertEqual(
				#CheckTrigger.stepKart(world, "k1", { x = 1, y = 0, z = 0 }, { x = 5, y = 0, z = 0 }, 3),
				1,
				"sphere leave"
			)
			-- Cylinder checks XZ only (y = 20 still triggers entering XZ radius 3)
			local cylEv = CheckTrigger.stepKart(world, "k1", { x = 60, y = 20, z = 0 }, { x = 51, y = 20, z = 0 }, 4)
			assertEqual(#cylEv, 1, "cylinder enter ignores Y")
			assertEqual(cylEv[1].triggerId, "cyl", "cylinder id")
		end,
	},
	{
		name = "CheckTrigger captureNetState / applyNetState round-trip preserves cooldowns and inside flags",
		fn = function()
			local w1 = CheckTrigger.create({
				{
					id = "t1",
					triggerType = "point",
					pos = { 0, 0, 0 },
					distance = 5.0,
					action = "a1",
					reenableTimeoutSec = 3.0,
				},
				{
					id = "t2",
					triggerType = "sphere",
					pos = { 20, 0, 0 },
					radius = 5.0,
					action = "a2",
					reenableTimeoutSec = 0,
				},
			})
			assertEqual(
				#CheckTrigger.stepKart(w1, "k1", { x = 10, y = 0, z = 0 }, { x = 1, y = 0, z = 0 }, 50),
				1,
				"t1 fired"
			)
			assertEqual(
				#CheckTrigger.stepKart(w1, "k1", { x = 30, y = 0, z = 0 }, { x = 21, y = 0, z = 0 }, 51),
				1,
				"t2 entered"
			)
			local snap = CheckTrigger.captureNetState(w1)

			local w2 = CheckTrigger.create({
				{
					id = "t1",
					triggerType = "point",
					pos = { 0, 0, 0 },
					distance = 5.0,
					action = "a1",
					reenableTimeoutSec = 3.0,
				},
				{
					id = "t2",
					triggerType = "sphere",
					pos = { 20, 0, 0 },
					radius = 5.0,
					action = "a2",
					reenableTimeoutSec = 0,
				},
			})
			CheckTrigger.applyNetState(w2, snap)
			assertTrue(w2.byId["t2"].isInside["k1"] == true, "t2 inside flag restored")
			assertEqual(
				#CheckTrigger.stepKart(w2, "k1", { x = 1, y = 0, z = 0 }, { x = 1, y = 0, z = 0 }, 200),
				0,
				"t1 still gated"
			)
			assertEqual(
				#CheckTrigger.stepKart(w2, "k1", { x = 1, y = 0, z = 0 }, { x = 1, y = 0, z = 0 }, 410),
				1,
				"t1 re-enabled at 50 + 360"
			)
		end,
	},
	{
		name = "library-parented mover composes parent transform and reports active hazards for AI",
		fn = function()
			local spec: TrackObjectWorld.ObjectSpec = {
				id = "Lib_001_flame",
				kind = "mover",
				shape = "box",
				half = { 1, 1, 1 },
				center = { 0, 0, 0 },
				pos = { 0, 2, 0 },
				hpr = { 0, 0, 0 },
				scale = { 1, 1, 1 },
				parentPos = { 100, 10, -50 },
				parentHpr = { 0, 0, 0 },
				parentScale = { 2, 2, 2 },
				explode = true,
				fps = 25,
				curves = {
					{
						channel = "LocY",
						interpolation = "linear",
						extend = "const",
						points = { { 1, 2, 2, 2 }, { 26, 5, 5, 5 } },
					},
				},
			}
			local world = TrackObjectWorld.create({ spec }, false)
			-- At t = 0 (frame 1), local Y = 2 -> parentPos.y + 2 * parentScale.y = 10 + 4 = 14
			assertNear(world.bodies[1].pos.x, 100, 1e-4, "parent X")
			assertNear(world.bodies[1].pos.y, 14, 1e-4, "parent Y at t=0")
			assertNear(world.bodies[1].pos.z, -50, 1e-4, "parent Z")
			-- At t = 1s (tick 120, frame 26), local Y = 5 -> 10 + 5 * 2 = 20
			TrackObjectWorld.setMoverTick(world, 120)
			assertNear(world.bodies[1].pos.y, 20, 1e-3, "parent Y at t=1s")
			local nodePos = TrackObjectWorld.getMoverNodePoseAtTime(world.bodies[1], 1.0)
			assertTrue(nodePos ~= nil, "nodePos present")
			assertNear((nodePos :: any).y, 20, 1e-3, "getMoverNodePoseAtTime matches body pose")
			local hazards = TrackObjectWorld.getActiveHazardPositions(world)
			assertEqual(#hazards, 1, "one active hazard")
			assertEqual(hazards[1].kind, "explode", "hazard kind")
		end,
	},
	{
		name = "AIController steers laterally away from an approaching explode mover",
		fn = function()
			local points = {}
			for i = 0, 10 do
				table.insert(points, { x = 0, y = 0, z = i * 10 })
			end
			local profile = KartTuning.buildProfileForKart("tux", "best")
			local kState = KartSolver.createState(profile, { x = 0, y = 0.35, z = 0 }, 0)
			kState.speed = 15.0
			local aiClear = AIController.createState(points, kState.pos)
			local aiHazard = AIController.createState(points, kState.pos)
			aiClear.lateralOffsetM = 0.0
			aiHazard.lateralOffsetM = 0.0
			local inClear = AIController.computeInput(aiClear, kState, points, 0.1, nil, {
				difficulty = "best",
				applySpeedCap = false,
				hazards = {},
			})
			local inHazard = AIController.computeInput(aiHazard, kState, points, 0.1, nil, {
				difficulty = "best",
				applySpeedCap = false,
				hazards = {
					{ pos = { x = 0.2, y = 0.35, z = 8.0 }, radius = 1.5, kind = "explode" },
				},
			})
			assertTrue(math.abs(inHazard.steer - inClear.steer) > 1e-3, "AI steer reacts to hazard ahead")
		end,
	},
}
