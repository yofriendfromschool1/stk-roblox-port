--!strict
-- tests/SpellLab.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Spell Lab (add-on `spell-lab`): the four star discs over the jump gap, and the warp pads. The fixtures are the
-- converter's real output for the add-on (tools/stk2rbx/addon_sync.py, track_scene.py): the discs are IPO movers with a
-- cyclic LocY curve only (scene.xml:L7-L38, fps 25), the "Warper" is a movable whose `on-kart-collision` script
-- (scripting.as `warpKart`) teleports the kart to the centre of `SpotWarp`.

local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local RaceState = require("../src/shared/sim/RaceState")
local TrackObjectTuning = require("../src/shared/track/TrackObjectTuning")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local function assertTrue(cond: boolean, label: string)
	if not cond then
		error(label, 2)
	end
end

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f +/- %g, got %.6f", label, expected, tol, actual), 2)
	end
end

local function disc(id: string, x: number, y: number, z: number): TrackObjectWorld.ObjectSpec
	local points = {
		{ 1.0, y, y, y },
		{ 5.0, y - 1.0, y - 1.0, y - 1.0 },
		{ 9.0, y + 0.5, y + 0.5, y + 0.5 },
		{ 12.0, y, y, y },
	}
	return {
		id = id,
		kind = "mover",
		shape = "cylinder",
		half = { 11.0, 1.0, 11.0 },
		center = { 0, 0, 0 },
		pos = { x, y, z },
		hpr = { 0, 0, 0 },
		scale = { 11, 11, 11 },
		curves = { { channel = "LocY", interpolation = "bezier", extend = "cyclic", points = points } },
		fps = 25.0,
		runBeforeGo = true,
	}
end

local function discSpecs(): { TrackObjectWorld.ObjectSpec }
	return {
		disc("Cylinder", 74.16, 135.0, -37.88),
		disc("Cylinder.001", 84.67, 130.0, -60.45),
		disc("Cylinder.002", 95.63, 125.0, -83.12),
		disc("Cylinder.003", 107.27, 120.0, -105.68),
	}
end

local function warperSpec(): TrackObjectWorld.ObjectSpec
	return {
		id = "Cylinder.006",
		kind = "movable",
		shape = "cylinder",
		half = { 2.0, 8.0, 2.0 },
		center = { 0, 8.0, 0 },
		pos = { 130.96, 112.65, -161.14 },
		hpr = { 0, 0, 0 },
		scale = { 1, 1, 1 },
		mass = 100.0,
		friction = -0.3,
		restitution = 0.6,
		angularDamping = 0.9,
		resetWhenBelow = 15.0,
		teleportTo = { 120.99, 114.5, -123.12 },
	}
end

local function kartAt(x: number, y: number, z: number): KartSolver.KartState
	local profile = KartTuning.buildProfileForKart("tux", "best")
	local kart = KartSolver.createState(profile, { x = x, y = y, z = z }, 0)
	return kart
end

local tests = {
	{
		name = "the star discs animate from the first race tick, not from GO",
		fn = function()
			local world = TrackObjectWorld.create(discSpecs())
			assertTrue(world.runBeforeGo, "world runs movers from load")
			local body = world.byId["Cylinder"]
			local startY = body.pos.y
			TrackObjectWorld.setSimMoverTick(world, TrackObjectWorld.moverTicks(world, 0))
			TrackObjectWorld.setMoverTick(world, TrackObjectWorld.moverTicks(world, 0))
			local y0 = body.pos.y
			TrackObjectWorld.setMoverTick(world, TrackObjectWorld.moverTicks(world, 12))
			local y12 = body.pos.y
			assertTrue(math.abs(y12 - y0) > 0.3, "moved before GO (tick 12 < GO " .. tostring(RaceState.GO_TICK) .. ")")
			assertTrue(12 < RaceState.GO_TICK, "tick 12 is still in the countdown")
			assertTrue(math.abs(startY - 135.0) < 2.0, "starts at its placed height")
		end,
	},
	{
		name = "a world without the flag keeps upstream's frozen countdown",
		fn = function()
			local specs = discSpecs()
			for _, spec in specs do
				spec.runBeforeGo = nil
			end
			local world = TrackObjectWorld.create(specs)
			assertTrue(not world.runBeforeGo, "no flag")
			assertTrue(TrackObjectWorld.moverTicks(world, RaceState.GO_TICK - 1) == 0, "frozen until GO")
			assertTrue(TrackObjectWorld.moverTicks(world, RaceState.GO_TICK + 5) == 5, "ticks since GO afterwards")
		end,
	},
	{
		name = "the discs only bob in height: x and z never leave the placed spot, so they cannot reach a wall",
		fn = function()
			local world = TrackObjectWorld.create(discSpecs())
			local home = {}
			for _, body in world.bodies do
				home[body.id] = { x = body.pos.x, z = body.pos.z, y = body.pos.y }
			end
			local peak = 0.0
			for tick = 0, 120 * 20 do
				TrackObjectWorld.setMoverTick(world, TrackObjectWorld.moverTicks(world, tick))
				for _, body in world.bodies do
					local h = home[body.id]
					assertNear(body.pos.x, h.x, 1e-6, body.id .. " x")
					assertNear(body.pos.z, h.z, 1e-6, body.id .. " z")
					peak = math.max(peak, math.abs(body.pos.y - h.y))
				end
			end
			-- The curve spans -1.0 .. +0.5 m around the placed height; the disc radius (11 m) is unchanged.
			assertTrue(peak > 0.4 and peak < 1.6, "vertical travel stays within the curve: " .. tostring(peak))
		end,
	},
	{
		name = "an edited disc curve that swings sideways is clamped to half the disc radius",
		fn = function()
			local spec = disc("Cylinder", 74.16, 135.0, -37.88)
			local swing = {
				{ 1.0, 0.0, 0.0, 0.0 },
				{ 5.0, 30.0, 30.0, 30.0 },
				{ 9.0, -30.0, -30.0, -30.0 },
				{ 12.0, 0.0, 0.0, 0.0 },
			}
			local curves = spec.curves :: { any }
			table.insert(curves, { channel = "LocX", interpolation = "bezier", extend = "cyclic", points = swing })
			local world = TrackObjectWorld.create({ spec })
			local body = world.byId["Cylinder"]
			local limit = 11.0 * TrackObjectTuning.moverClamp.LATERAL_RADIUS_FRACTION
			local widest = 0.0
			for tick = 0, 25 * 12 do
				TrackObjectWorld.setMoverTick(world, TrackObjectWorld.moverTicks(world, tick))
				local d = math.sqrt((body.pos.x - body.initPos.x) ^ 2 + (body.pos.z - body.initPos.z) ^ 2)
				widest = math.max(widest, d)
				assertTrue(d <= limit + 1e-6, "inside the clamp at tick " .. tostring(tick))
			end
			assertTrue(widest > limit * 0.5, "the clamp is actually reached by this curve: " .. tostring(widest))
		end,
	},
	{
		name = "good, bad and warp pads each send the kart to their own spot",
		fn = function()
			local spots = {
				{ id = "Cylinder.004", pos = { 231.26, 100.98, -405.56 }, to = { -141.76, 96.65, -398.61 } },
				{ id = "Cylinder.005", pos = { 263.67, 102.88, -420.19 }, to = { -33.62, 96.27, -426.48 } },
				{ id = "Cylinder.006", pos = { 130.96, 112.65, -161.14 }, to = { 120.99, 114.5, -123.12 } },
			}
			local specs = {}
			for _, spot in spots do
				local spec = warperSpec()
				spec.id = spot.id
				spec.pos = { spot.pos[1], spot.pos[2], spot.pos[3] }
				spec.teleportTo = { spot.to[1], spot.to[2], spot.to[3] }
				table.insert(specs, spec)
			end
			local world = TrackObjectWorld.create(specs)
			for _, spot in spots do
				local kart = kartAt(spot.pos[1] + 3.0, spot.pos[2] + 1.0, spot.pos[3])
				local events = TrackObjectWorld.collideKart(world, kart, 0)
				assertTrue(#events >= 1 and events[1].effect == "teleport", spot.id .. " warps")
				assertNear(kart.pos.x, spot.to[1], 1e-6, spot.id .. " x")
				assertNear(kart.pos.z, spot.to[3], 1e-6, spot.id .. " z")
			end
		end,
	},
	{
		name = "the warp pad is a teleporter whose trigger is far larger than its mesh",
		fn = function()
			local world = TrackObjectWorld.create({ warperSpec() })
			local body = world.byId["Cylinder.006"]
			assertTrue(#world.teleporters == 1, "registered as a teleporter")
			local _, radius, lowY, highY = TrackObjectWorld.teleportTrigger(body)
			assertNear(radius, 2.0 + TrackObjectTuning.teleport.PAD_RADIUS_M, 1e-9, "radius")
			assertTrue(radius >= 3 * body.half.x, "at least 3x the mesh radius")
			assertNear(lowY, 112.65 - TrackObjectTuning.teleport.REACH_BELOW_M, 1e-6, "lowest reach")
			assertNear(highY, 112.65 + 16 + TrackObjectTuning.teleport.REACH_ABOVE_M, 1e-6, "highest reach")
		end,
	},
	{
		name = "driving into the pad warps the kart to SpotWarp, keeping its heading and speed",
		fn = function()
			local world = TrackObjectWorld.create({ warperSpec() })
			local kart = kartAt(130.96 + 5.5, 113.0, -161.14) -- 5.5 m out: the old mesh contact never reached this
			kart.linVel = { x = -10, y = 0, z = 0 }
			kart.speed = 10
			local events = TrackObjectWorld.collideKart(world, kart, 0)
			assertTrue(#events == 1 and events[1].effect == "teleport", "teleport event")
			assertNear(kart.pos.x, 120.99, 1e-9, "x")
			assertNear(kart.pos.y, 114.5, 1e-9, "y")
			assertNear(kart.pos.z, -123.12, 1e-9, "z")
			assertNear(kart.linVel.x, -10, 1e-9, "speed is kept")
		end,
	},
	{
		name = "an airborne kart off a ramp above the pad is caught too",
		fn = function()
			local world = TrackObjectWorld.create({ warperSpec() })
			local topOfReach = 112.65 + 16 + TrackObjectTuning.teleport.REACH_ABOVE_M
			local kart = kartAt(130.96 + 2, topOfReach - 0.5, -161.14 + 3)
			kart.isOnGround = false
			local events = TrackObjectWorld.collideKart(world, kart, 0)
			assertTrue(#events == 1 and events[1].effect == "teleport", "airborne kart warps")
			local high = kartAt(130.96, topOfReach + 2.0, -161.14)
			assertTrue(#TrackObjectWorld.collideKart(world, high, 0) == 0, "a road far above is not caught")
		end,
	},
	{
		name = "a kart in a neighbouring lane or on the far side of the basin does not warp",
		fn = function()
			local world = TrackObjectWorld.create({ warperSpec() })
			local radius = 2.0 + TrackObjectTuning.teleport.PAD_RADIUS_M
			for _, offset in { { radius + 1.0, 0 }, { 0, -(radius + 1.0) }, { 20, 20 }, { -30, 0 } } do
				local kart = kartAt(130.96 + offset[1], 113.0, -161.14 + offset[2])
				local before = kart.pos.x
				assertTrue(
					#TrackObjectWorld.collideKart(world, kart, 0) == 0,
					"no warp at offset " .. tostring(offset[1])
				)
				assertNear(kart.pos.x, before, 1e-9, "position untouched")
			end
			local under = kartAt(130.96, 112.65 - TrackObjectTuning.teleport.REACH_BELOW_M - 1.0, -161.14)
			assertTrue(#TrackObjectWorld.collideKart(world, under, 0) == 0, "a road under the pad is not caught")
		end,
	},
	{
		name = "the trigger stays where the pad was placed even if the movable is knocked away",
		fn = function()
			local world = TrackObjectWorld.create({ warperSpec() })
			local body = world.byId["Cylinder.006"]
			body.pos = { x = body.pos.x + 30, y = body.pos.y, z = body.pos.z }
			local kart = kartAt(130.96 + 1, 113.0, -161.14)
			assertTrue(#TrackObjectWorld.collideKart(world, kart, 0) == 1, "still warps at the placed spot")
			local far = kartAt(body.pos.x, 113.0, body.pos.z)
			for _, event in TrackObjectWorld.collideKart(world, far, 0) do
				assertTrue(event.effect ~= "teleport", "a kart at the pushed body is only bumped, not warped")
			end
		end,
	},
	{
		name = "a warp never touches lap or checkpoint progress, so it cannot count a lap or rewind one",
		fn = function()
			local world = TrackObjectWorld.create({ warperSpec() })
			local kart = kartAt(130.96 + 2.0, 113.0, -161.14)
			kart.race.lap = 1
			kart.race.nextCheckpoint = 3
			local events = TrackObjectWorld.collideKart(world, kart, 0)
			assertTrue(#events >= 1 and events[1].effect == "teleport", "the kart is warped")
			assertTrue(kart.race.lap == 1, "lap unchanged")
			assertTrue(kart.race.nextCheckpoint == 3, "next checkpoint unchanged")
		end,
	},
	{
		name = "karts held on the grid during the countdown are not warped",
		fn = function()
			local world = TrackObjectWorld.create({ warperSpec() })
			local kart = kartAt(130.96, 113.0, -161.14)
			kart.race.phase = "SET_PHASE"
			assertTrue(#TrackObjectWorld.collideKart(world, kart, 0) == 0, "no event during the countdown")
			assertNear(kart.pos.x, 130.96, 1e-9, "still on the grid")
		end,
	},
}

return tests
