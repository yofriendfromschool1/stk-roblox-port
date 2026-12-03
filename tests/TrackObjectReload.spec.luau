--!strict
-- tests/TrackObjectReload.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Load 1 -> Restart Race -> Load 2 determinism for animated track objects (three_d_animation.cpp:L86-L92: the
-- animation time is a pure function of World::getTicksSinceStart, so a rebuilt world must replay the same poses).

local RaceState = require("../src/shared/sim/RaceState")
local TrackObjectRestPose = require("../src/shared/track/TrackObjectRestPose")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

local function assertTrue(cond: boolean, label: string)
	if not cond then
		error(label)
	end
end

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f +/- %.6f, got %.6f", label, expected, tol, actual))
	end
end

local function deepCopy(v: any): any
	if type(v) ~= "table" then
		return v
	end
	local out = {}
	for k, x in v do
		out[k] = deepCopy(x)
	end
	return out
end

local function deepEqual(a: any, b: any): boolean
	if type(a) ~= type(b) then
		return false
	end
	if type(a) ~= "table" then
		return a == b
	end
	for k, v in a do
		if not deepEqual(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

type Sample = { x: number, y: number, z: number, speed: number }

-- The four animated hazards named in the bug report: track id -> object id.
local HAZARDS = {
	{ track = "fortmagma", object = "Icosphere" },
	{ track = "minigolf", object = "cannon_ball" },
	{ track = "mines", object = "cart.001" },
	{ track = "black_forest", object = "stklib_steamLocomotive" },
}

local SAMPLE_TICKS = { 0, 1, 37, 120, 333, 900, 2400, 5000 }

local function load(trackId: string): TrackObjectWorld.World
	local cfg = TrackRegistry.getOriented(trackId, false)
	return TrackObjectWorld.create(cfg.trackObjects, cfg.reversed)
end

-- Poses of `objectId` at fixed race ticks, driven exactly like the server (ticksSinceGo of a fresh race clock).
local function sample(world: TrackObjectWorld.World, objectId: string): { Sample }
	local body = world.byId[objectId]
	assertTrue(body ~= nil, "missing track object " .. objectId)
	local out: { Sample } = {}
	for _, raceTick in SAMPLE_TICKS do
		TrackObjectWorld.setMoverTick(world, TrackObjectWorld.ticksSinceGo(raceTick + RaceState.GO_TICK))
		local v = body.linVel
		table.insert(out, {
			x = body.pos.x,
			y = body.pos.y,
			z = body.pos.z,
			speed = math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z),
		})
	end
	return out
end

local tests = {}

for _, hazard in HAZARDS do
	table.insert(tests, {
		name = hazard.track .. " " .. hazard.object .. ": Load 1 / Restart / Load 2 replay identical poses and speeds",
		fn = function()
			local before = deepCopy(TrackRegistry.getOriented(hazard.track, false).trackObjects)

			local load1 = sample(load(hazard.track), hazard.object)
			-- Restart Race: the server rebuilds the world on the same track.
			local restart = sample(load(hazard.track), hazard.object)
			-- Load 2: another track in between, then this one again.
			TrackObjectWorld.setMoverTick(load("sandtrack"), 777) -- another track in between
			local load2 = sample(load(hazard.track), hazard.object)

			local minY, maxY = math.huge, -math.huge
			for i, a in load1 do
				for label, b in { restart = restart[i], load2 = load2[i] } do
					assertNear(b.x, a.x, 1e-9, label .. " x@" .. SAMPLE_TICKS[i])
					assertNear(b.y, a.y, 1e-9, label .. " y@" .. SAMPLE_TICKS[i])
					assertNear(b.z, a.z, 1e-9, label .. " z@" .. SAMPLE_TICKS[i])
					assertNear(b.speed, a.speed, 1e-9, label .. " speed@" .. SAMPLE_TICKS[i])
				end
				assertTrue(a.speed == a.speed and a.speed < 200, "speed is finite and sane @" .. SAMPLE_TICKS[i])
				minY = math.min(minY, a.y)
				maxY = math.max(maxY, a.y)
			end
			-- Never shot under the map (minigolf's own curve dips ~20 m, the deepest authored keyframe).
			assertTrue(minY > -100, "object stays above the void: " .. minY)
			assertTrue(maxY < 400, "object stays below the sky: " .. maxY)

			-- Track descriptors are read-only inputs.
			local after = TrackRegistry.getOriented(hazard.track, false).trackObjects
			assertTrue(deepEqual(before, after), "trackObjects mutated by loading")
		end,
	})
end

table.insert(tests, {
	name = "restart rebuilds a world whose mover clock starts at tick 0 (no stacked animation time)",
	fn = function()
		local world = load("black_forest")
		local body = world.byId["stklib_steamLocomotive"]
		TrackObjectWorld.setMoverTick(world, 5000)
		local late = body.pos.x
		local fresh = load("black_forest")
		assertTrue(fresh.moverTick == 0, "fresh world clock is 0, got " .. tostring(fresh.moverTick))
		TrackObjectWorld.setMoverTick(fresh, 5000)
		assertNear(fresh.byId["stklib_steamLocomotive"].pos.x, late, 1e-9, "same tick -> same pose")
	end,
})

table.insert(tests, {
	name = "rest pose cache: re-collecting an animated part keeps its authored pose",
	fn = function()
		local cache = TrackObjectRestPose.create()
		local part = { cframe = 10, size = 4 }
		local first = TrackObjectRestPose.remember(cache, part, function()
			return { relative = part.cframe, baseSize = part.size }
		end)
		-- The presenter animates the part and shrinks it, then a restart re-collects the reused model.
		part.cframe = 999
		part.size = 0.05
		local second = TrackObjectRestPose.remember(cache, part, function()
			return { relative = part.cframe, baseSize = part.size }
		end)
		assertTrue(
			second.relative == 10 and second.baseSize == 4,
			"rest pose must not be re-read from an animated part"
		)
		assertTrue(first == second, "same stored table")
		-- A freshly cloned part (track change) captures its own rest pose.
		local clone = { cframe = 7, size = 2 }
		local third = TrackObjectRestPose.remember(cache, clone, function()
			return { relative = clone.cframe, baseSize = clone.size }
		end)
		assertTrue(third.relative == 7 and third.baseSize == 2, "new part instance captured fresh")
	end,
})

table.insert(tests, {
	name = "sync: a late packet from another track (same index, different id) is ignored",
	fn = function()
		local function crate(id: string): TrackObjectWorld.ObjectSpec
			return {
				id = id,
				kind = "movable",
				shape = "box",
				half = { 0.5, 0.5, 0.5 },
				center = { 0, 0.5, 0 },
				pos = { 0, 20, 0 },
				hpr = { 0, 0, 0 },
				mass = 20,
			}
		end
		local server = TrackObjectWorld.create({ crate("old_track_ball") })
		local client = TrackObjectWorld.create({ crate("new_track_crate") })
		server.bodies[1].asleep = true
		local startY = client.bodies[1].pos.y
		local packet = TrackObjectWorld.captureSync(server, true)
		assertTrue(#packet == 1 and packet[1].id == "old_track_ball", "capture carries the object id")
		TrackObjectWorld.applySync(client, packet)
		assertTrue(client.bodies[1].asleep == false, "stale packet must not put the new body to sleep")
		assertNear(client.bodies[1].pos.y, startY, 1e-9, "stale packet must not move the new body")

		local matching = TrackObjectWorld.create({ crate("old_track_ball") })
		TrackObjectWorld.applySync(matching, packet)
		assertTrue(matching.bodies[1].asleep == true, "matching id is applied")
	end,
})

return tests
