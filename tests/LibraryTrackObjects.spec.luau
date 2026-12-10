--!strict
-- tests/LibraryTrackObjects.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Library movables and library moving obstacles on the tracks that instance them (docs/track-audit.md):
--   * cocoa_temple: 200 library movables = 11 `stklib_aztekVase_a` (live) + 27 x 7 `stklib_fitchBarrel_a` debris
--     parts that are `if="false"` (library/stklib_fitchBarrel_a/node.xml:L4-L17) and never enabled upstream.
--   * candela_city: 2 `gfx_fireworkTubeBlueSparks_a` "Circle" flames, kinematic IPO boxes under a library parent
--     (library/gfx_fireworkTubeBlueSparks_a/node.xml:L12-L42, scene.xml:L576-L579).
-- Fixtures mirror the converter's output shape (`trackObjects`); mesh sizes are synthetic, counts and curves are
-- the real ones. See track_object_manager.cpp:L71-L102, track_object.cpp:L141-L148, L268-L305, L592-L626.

local FixedStep = require("../src/shared/sim/FixedStep")
local Ipo = require("../src/shared/track/Ipo")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local ThreeDAnimation = require("../src/shared/track/ThreeDAnimation")
local TrackObjectTuning = require("../src/shared/track/TrackObjectTuning")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local DT = FixedStep.FIXED_DT

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.9f +/- %.9f, got %.9f", label, expected, tol, actual))
	end
end

local function assertTrue(cond: boolean, label: string)
	if not cond then
		error(label)
	end
end

local function assertEq(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)))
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

local function deepFreeze(value: any): any
	if type(value) == "table" and not table.isfrozen(value) then
		for _, child in value do
			deepFreeze(child)
		end
		table.freeze(value)
	end
	return value
end

-- Counts values a world should never hold: threads and userdata (RBXScriptConnection is userdata), and
-- functions (a stepper / handler closure would be reachable from the world table).
local function scanForLeaks(root: any): { [string]: number }
	local counts: { [string]: number } = { ["function"] = 0, userdata = 0, thread = 0 }
	local seen: { [any]: boolean } = {}
	local function visit(value: any)
		local t = type(value)
		if t == "table" then
			if seen[value] then
				return
			end
			seen[value] = true
			for k, v in value do
				visit(k)
				visit(v)
			end
		elseif counts[t] ~= nil then
			counts[t] += 1
		end
	end
	visit(root)
	return counts
end

-- ---------------------------------------------------------------------------------------------
-- cocoa_temple-shaped movables
-- ---------------------------------------------------------------------------------------------

local function vaseSpec(id: string, x: number, z: number): TrackObjectWorld.ObjectSpec
	-- stklib_aztekVase_a: movable, mass 100 (node.xml:L9-L10). `cylinderY` is emitted as a box.
	return {
		id = id,
		kind = "movable",
		shape = "box",
		half = { 0.35, 0.5, 0.35 },
		center = { 0, 0.5, 0 },
		pos = { x, 0, z },
		hpr = { 0, 0, 0 },
		scale = { 1, 1, 1 },
		mass = 100,
	}
end

local function barrelPartSpec(id: string, x: number, z: number): TrackObjectWorld.ObjectSpec
	-- stklib_fitchBarrel_a debris part: movable, mass 25, `if="false"` (node.xml:L4-L17).
	return {
		id = id,
		kind = "movable",
		shape = "box",
		half = { 0.25, 0.25, 0.25 },
		center = { 0, 0.25, 0 },
		pos = { x, 0, z },
		hpr = { 0, 0, 0 },
		scale = { 1, 1, 1 },
		mass = 25,
		ifCond = "false",
	}
end

-- 27 barrels x 7 parts + 11 vases = 200 library movables, interleaved the way a scene.xml lists them.
local function cocoaFixture(): ({ TrackObjectWorld.ObjectSpec }, { string })
	local specs: { TrackObjectWorld.ObjectSpec } = {}
	local vaseIds: { string } = {}
	for k = 1, 27 do
		for part = 1, 7 do
			table.insert(specs, barrelPartSpec(string.format("Lib_%03d_part%d", k, part), k * 3, -60 + part * 0.2))
		end
		if k % 2 == 0 and #vaseIds < 11 then
			local id = string.format("Lib_%03d_vase", 100 + k)
			table.insert(vaseIds, id)
			table.insert(specs, vaseSpec(id, #vaseIds * 6, 40))
		end
	end
	return specs, vaseIds
end

local function allDynamicAsleep(world: TrackObjectWorld.World): boolean
	for _, body in world.dynamic do
		if not body.asleep then
			return false
		end
	end
	return true
end

local function settle(world: TrackObjectWorld.World): number
	for tick = 1, 3000 do
		TrackObjectWorld.stepMovables(world, FLOOR, DT)
		if allDynamicAsleep(world) then
			return tick
		end
	end
	error("movables never fell asleep")
end

local function poseKey(body: TrackObjectWorld.Body): string
	return string.format(
		"%.17g,%.17g,%.17g|%.17g,%.17g,%.17g,%.17g",
		body.pos.x,
		body.pos.y,
		body.pos.z,
		body.rot.w,
		body.rot.x,
		body.rot.y,
		body.rot.z
	)
end

-- A kart at race speed drives into one vase; stops being simulated at contact (as in MovablePropDamping).
local function hitVase(world: TrackObjectWorld.World, vaseId: string): (string, number, number, boolean)
	local target = world.byId[vaseId]
	local rest = { x = target.pos.x, y = target.pos.y, z = target.pos.z }
	local profile = KartTuning.buildProfileForKart("tux", "best")
	local kart = KartSolver.createState(profile, { x = target.pos.x, y = 0, z = target.pos.z - 6 }, 0)
	kart.linVel = { x = 0, y = 0, z = 20 }
	kart.speed = 20
	local trace: { string } = {}
	local peak = 0.0
	local touched = false
	local monotonic = true
	local lastSpeed = math.huge
	for _ = 1, 120 * 16 do
		if not touched then
			KartSolver.step(kart, { accel = 1, brake = false, steer = 0, drift = false }, FLOOR, DT)
			TrackObjectWorld.collideKart(world, kart, 0)
		end
		TrackObjectWorld.stepMovables(world, FLOOR, DT)
		local speed = math.sqrt(target.linVel.x ^ 2 + target.linVel.z ^ 2)
		if not touched and target.pos.z > rest.z + 0.01 then
			touched = true
			peak = speed
		elseif touched then
			if speed > lastSpeed + 1e-9 then
				monotonic = false
			end
			peak = math.max(peak, speed)
		end
		lastSpeed = speed
		table.insert(trace, poseKey(target))
	end
	assertTrue(touched, "the kart reached the vase")
	local travelled = math.sqrt((target.pos.x - rest.x) ^ 2 + (target.pos.z - rest.z) ^ 2)
	return table.concat(trace, ";"), peak, travelled, monotonic
end

-- ---------------------------------------------------------------------------------------------
-- candela_city-shaped library moving obstacle (gfx_fireworkTubeBlueSparks_a "Circle", node.xml:L12-L42)
-- ---------------------------------------------------------------------------------------------

local function curve(channel: string, a: number, b: number, c: number): Ipo.CurveSpec
	-- Keys at frames 1, 13, 17 with the handle values equal to the key values, cyclic Bezier (ipo.cpp:L95-L133).
	return {
		channel = channel,
		interpolation = "bezier",
		extend = "cyclic",
		points = { { 1, a, a, a }, { 13, b, b, b }, { 17, c, c, c } },
	}
end

local function circleCurves(withLocX: boolean): { Ipo.CurveSpec }
	local curves: { Ipo.CurveSpec } = {}
	if withLocX then
		table.insert(curves, curve("LocX", 0, 0, 0))
	end
	table.insert(curves, curve("LocZ", 0, 0, -0.385))
	table.insert(curves, curve("LocY", 1.601, 5.440, 4.527))
	table.insert(curves, curve("ScaleX", 1, 1, 0.368))
	table.insert(curves, curve("ScaleZ", 1, 1, 0.368))
	table.insert(curves, curve("ScaleY", 1, 1, 0.368))
	return curves
end

local function flameSpec(
	id: string,
	parentPos: { number },
	parentHpr: { number },
	parentScale: { number },
	baseX: number,
	withLocX: boolean
): TrackObjectWorld.ObjectSpec
	return {
		id = id,
		kind = "mover",
		shape = "box",
		half = { 0.6, 1.2, 0.6 },
		center = { 0, 0, 0 },
		pos = { baseX, 1.6, 0 },
		hpr = { 0, 0, 0 },
		scale = { 1, 1, 1 },
		fps = 25,
		curves = circleCurves(withLocX),
		parentPos = parentPos,
		parentHpr = parentHpr,
		parentScale = parentScale,
	}
end

-- The two real placements (scene.xml:L576-L579) plus one with a rotated, scaled parent to prove the composition.
local function candelaSpecs(): { TrackObjectWorld.ObjectSpec }
	return {
		flameSpec("Lib_023_Circle", { -259, -11, 1 }, { 0, 0, 0 }, { 1, 1, 1 }, 0, true),
		flameSpec("Lib_024_Circle", { -259, -11, -1 }, { 0, 0, 0 }, { 1, 1, 1 }, 0, true),
		flameSpec("Lib_900_Circle", { 10, 2, -5 }, { 0, 30, 0 }, { 2, 2, 2 }, 3, false),
	}
end

local function sampleMovers(world: TrackObjectWorld.World): string
	local parts: { string } = {}
	for tick = 0, 360 do
		TrackObjectWorld.setMoverTick(world, tick)
		-- A second stepper advancing the same tick (stacked steppers) must change nothing.
		TrackObjectWorld.setMoverTick(world, tick)
		for _, body in world.bodies do
			table.insert(
				parts,
				string.format(
					"%s|%.17g,%.17g,%.17g|%.17g,%.17g,%.17g|%.17g,%.17g,%.17g,%.17g",
					body.id,
					body.pos.x,
					body.pos.y,
					body.pos.z,
					body.linVel.x,
					body.linVel.y,
					body.linVel.z,
					body.rot.w,
					body.rot.x,
					body.rot.y,
					body.rot.z
				)
			)
		end
	end
	return table.concat(parts, "\n")
end

local function makeKartAt(x: number, y: number, z: number, yaw: number?): KartSolver.KartState
	local profile = KartTuning.buildProfileForKart("tux", "best")
	return KartSolver.createState(profile, { x = x, y = y, z = z }, yaw or 0)
end

-- Deterministic generator for the broadphase sweep (no dependence on the host's Random).
local function lcg(seed: number): () -> number
	local state = seed
	return function()
		state = (state * 1664525 + 1013904223) % 4294967296
		return state / 4294967296
	end
end

return {
	{
		name = "200 library movables (cocoa_temple): only the 11 live vases are in the per-tick lists",
		fn = function()
			local specs, vaseIds = cocoaFixture()
			assertEq(#specs, 200, "fixture size")
			assertEq(#vaseIds, 11, "live vases")
			local world = TrackObjectWorld.create(specs)
			assertEq(#world.bodies, 200, "bodies")
			assertEq(TrackObjectWorld.countEnabled(world), 11, "enabled")
			assertEq(#world.dynamic, 11, "dynamic list")
			assertEq(#world.collidable, 11, "collidable list")
			assertEq(#world.animated, 0, "animated list")
			for _, body in world.dynamic do
				assertTrue(body.enabled and string.find(body.id, "_vase", 1, true) ~= nil, "only vases: " .. body.id)
			end
			for _, body in world.bodies do
				if not body.enabled then
					assertTrue(string.find(body.id, "_part", 1, true) ~= nil, "disabled are barrel parts: " .. body.id)
				end
			end
			-- Disabled parts have no contact even with a kart parked on top of them.
			local kart = makeKartAt(3, 0, -59.5)
			assertEq(#TrackObjectWorld.collideKart(world, kart, 0), 0, "disabled barrel debris has no contact")
		end,
	},
	{
		name = "unhit library movables stay asleep (bit-identical) and disabled debris never moves",
		fn = function()
			local specs, vaseIds = cocoaFixture()
			local world = TrackObjectWorld.create(specs)
			local before: { [string]: string } = {}
			for _, body in world.bodies do
				if not body.enabled then
					before[body.id] = poseKey(body)
				end
			end
			local ticks = settle(world)
			-- Spawned resting on the floor, so the 2 s rest timer (btRigidBody.cpp:L25) starts on the first tick.
			assertTrue(ticks >= TrackObjectTuning.object.SLEEP_TICKS, "needs the 2 s rest time: " .. ticks)
			local asleep: { [string]: string } = {}
			for _, id in vaseIds do
				asleep[id] = poseKey(world.byId[id])
			end
			for _ = 1, 1000 do
				TrackObjectWorld.stepMovables(world, FLOOR, DT)
			end
			for _, id in vaseIds do
				assertTrue(world.byId[id].asleep, id .. " still asleep")
				assertEq(poseKey(world.byId[id]), asleep[id], id .. " pose unchanged while asleep")
			end
			for id, key in before do
				assertEq(poseKey(world.byId[id]), key, id .. " (if=false) never moved")
			end
			assertEq(#TrackObjectWorld.captureSync(world, false), 11, "first sync sends exactly the 11 settled vases")
			assertEq(#TrackObjectWorld.captureSync(world, false), 0, "asleep bodies are silent afterwards")
		end,
	},
	{
		name = "a kart wakes only the vase it hits; motion is capped, damped and the vase re-sleeps",
		fn = function()
			local specs, vaseIds = cocoaFixture()
			local world = TrackObjectWorld.create(specs)
			settle(world)
			local rest: { [string]: string } = {}
			for _, id in vaseIds do
				rest[id] = poseKey(world.byId[id])
			end
			local target = vaseIds[3]
			local _, peak, travelled, monotonic = hitVase(world, target)
			assertTrue(peak > 1, "vase was knocked: " .. peak)
			assertTrue(
				peak <= TrackObjectTuning.object.MAX_IMPACT_SPEED_MPS + 1e-6,
				"launch speed capped (OpenKart divergence): " .. peak
			)
			assertTrue(monotonic, "horizontal speed only decays after the hit")
			assertTrue(travelled > 0.05 and travelled < 15, "short slide: " .. travelled)
			assertTrue(world.byId[target].asleep, "re-slept after settling")
			for _, id in vaseIds do
				if id ~= target then
					assertEq(poseKey(world.byId[id]), rest[id], id .. " untouched")
					assertTrue(world.byId[id].asleep, id .. " still asleep")
				end
			end
		end,
	},
	{
		name = "cap: 200 enabled movables leave exactly 16 live; later ones are disabled and out of every list",
		fn = function()
			local specs: { TrackObjectWorld.ObjectSpec } = {}
			for i = 1, 200 do
				table.insert(specs, vaseSpec("m" .. i, i * 2, 0))
			end
			local world = TrackObjectWorld.create(specs)
			assertEq(TrackObjectWorld.countEnabled(world), 16, "enabled (track_object_manager.cpp:L78-L90)")
			assertEq(#world.dynamic, 16, "dynamic list")
			assertEq(#world.collidable, 16, "collidable list")
			assertTrue(world.bodies[16].enabled and not world.bodies[17].enabled, "cut after the 16th in load order")
			local inList: { [string]: boolean } = {}
			for _, body in world.dynamic do
				inList[body.id] = true
			end
			for _, body in world.bodies do
				assertEq(inList[body.id] == true, body.enabled, body.id .. " list membership follows enabled")
			end
		end,
	},
	{
		name = "Load 1 -> Restart Race -> Load 2: 200 movables replay identically from frozen, unmutated descriptors",
		fn = function()
			local specs = deepFreeze((cocoaFixture())) :: { TrackObjectWorld.ObjectSpec }
			local _, vaseIds = cocoaFixture()
			local target = vaseIds[5]

			local load1 = TrackObjectWorld.create(specs) -- would error on any write to a frozen descriptor
			settle(load1)
			local trace1, peak1, travelled1 = hitVase(load1, target)

			-- Restart Race: the server rebuilds the world (teardownMatchWorld), the client rebuilds its own.
			local restart = TrackObjectWorld.create(specs)
			settle(restart)
			local trace2, peak2, travelled2 = hitVase(restart, target)

			-- In-place reset of the first world (PhysicalObject::reset) replays the same history.
			TrackObjectWorld.reset(load1)
			settle(load1)
			local trace3 = hitVase(load1, target)

			local load2 = TrackObjectWorld.create(specs)
			settle(load2)
			local trace4, peak4 = hitVase(load2, target)

			assertEq(trace2, trace1, "Restart replays Load 1")
			assertEq(trace3, trace1, "in-place reset replays Load 1")
			assertEq(trace4, trace1, "Load 2 replays Load 1")
			assertEq(peak2, peak1, "peak speed")
			assertEq(peak4, peak1, "peak speed (Load 2)")
			assertEq(travelled2, travelled1, "distance")
			assertTrue(table.isfrozen(specs) and table.isfrozen(specs[1]), "descriptors stay frozen")

			local worlds: { [string]: TrackObjectWorld.World } = { load1 = load1, restart = restart, load2 = load2 }
			for name, world in worlds do
				local leaks = scanForLeaks(world)
				assertEq(leaks.userdata + leaks.thread, 0, name .. " holds no connection / thread")
				assertEq(leaks["function"], 0, name .. " holds no closure (stepper / handler)")
			end
		end,
	},
	{
		name = "library mover: pose is parent o IPO(t) under the library transform; hitbox stays constant (track_object.cpp:L592-L626)",
		fn = function()
			local world = TrackObjectWorld.create(candelaSpecs())
			assertEq(#world.animated, 3, "three animated movers")
			local keyTime = 12 / 25 -- frame 13 of 25 fps, frame numbering starts at 1

			-- Real candela placement: identity parent -> node = parentPos + (0, LocY(t), 0).
			local pos, _, scale = TrackObjectWorld.getMoverNodePoseAtTime(world.bodies[1], keyTime)
			assertNear((pos :: Math3D.Vec3).x, -259, 1e-6, "A x")
			assertNear((pos :: Math3D.Vec3).y, 5.440 - 11, 1e-6, "A y at key frame 13")
			assertNear((pos :: Math3D.Vec3).z, 1, 1e-6, "A z")
			assertNear((scale :: Math3D.Vec3).x, 1, 1e-6, "A scale at key frame 13")
			local pos2 = TrackObjectWorld.getMoverNodePoseAtTime(world.bodies[2], keyTime)
			assertNear((pos2 :: Math3D.Vec3).z, -1, 1e-6, "second flame is mirrored in z")

			-- Rotated + scaled parent: local (3, y, 0) scaled by 2 and turned 30 degrees about Y (matrix4.h:L828-L855):
			-- x' = x cos + z sin, z' = -x sin + z cos.
			local c30, s30 = math.cos(math.rad(30)), math.sin(math.rad(30))
			local posB, _, scaleB = TrackObjectWorld.getMoverNodePoseAtTime(world.bodies[3], keyTime)
			assertNear((posB :: Math3D.Vec3).x, 10 + 6 * c30, 1e-6, "B x")
			assertNear((posB :: Math3D.Vec3).y, 2 + 5.440 * 2, 1e-6, "B y")
			assertNear((posB :: Math3D.Vec3).z, -5 - 6 * s30, 1e-6, "B z")
			assertNear((scaleB :: Math3D.Vec3).x, 2, 1e-6, "B scale = parent scale * IPO scale")

			-- The IPO is cyclic: one period later the pose repeats.
			local period = 16 / 25
			local pa = TrackObjectWorld.getMoverNodePoseAtTime(world.bodies[1], 0.2)
			local pb = TrackObjectWorld.getMoverNodePoseAtTime(world.bodies[1], 0.2 + period)
			assertNear((pa :: Math3D.Vec3).y, (pb :: Math3D.Vec3).y, 1e-9, "cyclic repeat")

			-- Visual scale animates, the physics hitbox does not (upstream moves only xyz / hpr of the body).
			local half0 = { world.bodies[1].half.x, world.bodies[1].half.y, world.bodies[1].half.z }
			local radius0 = world.bodies[1].boundRadius
			local _, _, midScale = TrackObjectWorld.getMoverNodePoseAtTime(world.bodies[1], 0.6)
			assertTrue((midScale :: Math3D.Vec3).x < 0.99, "visual scale shrinks late in the cycle")
			for tick = 0, 200, 5 do
				TrackObjectWorld.setMoverTick(world, tick)
			end
			assertEq(world.bodies[1].half.x, half0[1], "hitbox half x constant")
			assertEq(world.bodies[1].half.y, half0[2], "hitbox half y constant")
			assertEq(world.bodies[1].half.z, half0[3], "hitbox half z constant")
			assertEq(world.bodies[1].boundRadius, radius0, "bound radius constant")

			-- The body follows the node: tick 58 (0.483 s) against an independently built animation.
			local anim = ThreeDAnimation.new(
				circleCurves(false),
				25,
				{ x = 3, y = 1.6, z = 0 },
				{ x = 0, y = 0, z = 0 },
				{ x = 1, y = 1, z = 1 }
			)
			local pose = ThreeDAnimation.poseAtTime(anim :: ThreeDAnimation.Animation, 58 / 120)
			TrackObjectWorld.setMoverTick(world, 58)
			local px = pose.pos.x * 2
			local py = pose.pos.y * 2
			local pz = pose.pos.z * 2
			assertNear(world.bodies[3].pos.x, 10 + px * c30 + pz * s30, 1e-9, "body x tracks the transformed path")
			assertNear(world.bodies[3].pos.y, 2 + py, 1e-9, "body y tracks the transformed path")
			assertNear(world.bodies[3].pos.z, -5 - px * s30 + pz * c30, 1e-9, "body z tracks the transformed path")
		end,
	},
	{
		name = "library mover hitbox pushes a kart at its transformed position and releases it as it moves away",
		fn = function()
			local world = TrackObjectWorld.create(candelaSpecs())
			-- Flame A hovers at y = 1.601 - 11 = -9.399 at tick 0 and rises to 5.44 - 11 by frame 13.
			local kart = makeKartAt(-259, -10.2, 1)
			TrackObjectWorld.setMoverTick(world, 0)
			local depth = TrackObjectWorld.testContact(world.bodies[1], kart)
			assertTrue(depth ~= nil and depth > 0, "contact with the flame box at tick 0")
			assertEq(TrackObjectWorld.testContact(world.bodies[2], kart), nil, "the mirrored flame is 2 m away in z")
			TrackObjectWorld.setMoverTick(world, 58)
			assertEq(TrackObjectWorld.testContact(world.bodies[1], kart), nil, "flame has risen over the kart")
			assertEq(#TrackObjectWorld.collideKart(world, kart, 0), 0, "collideKart agrees")
		end,
	},
	{
		name = "Load 1 -> Restart Race -> Load 2: library movers follow identical paths and hitboxes, no stacked time",
		fn = function()
			local specs = deepFreeze(candelaSpecs()) :: { TrackObjectWorld.ObjectSpec }
			local load1 = TrackObjectWorld.create(specs)
			local sample1 = sampleMovers(load1)

			local restart = TrackObjectWorld.create(specs)
			assertEq(restart.moverTick, 0, "fresh world clock starts at 0")
			local sample2 = sampleMovers(restart)

			TrackObjectWorld.reset(load1)
			assertEq(load1.moverTick, 0, "reset rewinds the clock")
			local sample3 = sampleMovers(load1)

			local load2 = TrackObjectWorld.create(specs)
			local sample4 = sampleMovers(load2)
			assertEq(sample2, sample1, "Restart")
			assertEq(sample3, sample1, "in-place reset")
			assertEq(sample4, sample1, "Load 2")

			-- Jumping straight to tick 300 equals having stepped there: the pose is a function of the tick only.
			local jumped = TrackObjectWorld.create(specs)
			TrackObjectWorld.setMoverTick(jumped, 300)
			TrackObjectWorld.setMoverTick(load2, 300)
			for i, body in jumped.bodies do
				local other = load2.bodies[i]
				assertEq(poseKey(body), poseKey(other), body.id .. " jump == incremental")
				assertEq(body.linVel.y, other.linVel.y, body.id .. " velocity jump == incremental")
			end

			-- Server and client worlds (same specs) agree on every contact along a kart path.
			local kart = makeKartAt(-259, -10.2, 1)
			for tick = 0, 300 do
				TrackObjectWorld.setMoverTick(load1, tick)
				TrackObjectWorld.setMoverTick(restart, tick)
				TrackObjectWorld.setMoverTick(load2, tick)
				for i = 1, 3 do
					local d1 = TrackObjectWorld.testContact(load1.bodies[i], kart)
					assertEq(TrackObjectWorld.testContact(restart.bodies[i], kart), d1, "restart contact " .. i)
					assertEq(TrackObjectWorld.testContact(load2.bodies[i], kart), d1, "load 2 contact " .. i)
				end
			end

			local worlds: { [string]: TrackObjectWorld.World } = { load1 = load1, restart = restart, load2 = load2 }
			for name, world in worlds do
				local leaks = scanForLeaks(world)
				assertEq(leaks.userdata + leaks.thread, 0, name .. " holds no connection / thread")
			end
		end,
	},
	{
		name = "bounding-circle pre-reject never changes a contact result (randomised sweep vs testContact)",
		fn = function()
			local rand = lcg(20240611)
			local contacts, misses = 0, 0
			for trial = 1, 3000 do
				local kx, kz = (rand() - 0.5) * 40, (rand() - 0.5) * 40
				local yaw = rand() * math.pi * 2
				local ky = -0.3 + rand() * 1.2
				local isSphere = rand() < 0.3
				local hx, hy, hz = 0.2 + rand() * 2.5, 0.2 + rand() * 2.5, 0.2 + rand() * 2.5
				-- 70% close enough to touch, 30% far.
				local spread = if rand() < 0.7 then 3.5 else 30
				local bx, bz = kx + (rand() - 0.5) * spread, kz + (rand() - 0.5) * spread
				local by = -1 + rand() * 2
				local spec: TrackObjectWorld.ObjectSpec = {
					id = "b",
					kind = "mover",
					shape = if isSphere then "sphere" else "box",
					half = if isSphere then { hx, hx, hx } else { hx, hy, hz },
					center = { 0, 0, 0 },
					pos = { bx, by, bz },
					hpr = { rand() * 360, rand() * 360, rand() * 360 },
					scale = { 1, 1, 1 },
				}
				local world = TrackObjectWorld.create({ spec })
				local body = world.bodies[1]
				local expected = TrackObjectWorld.testContact(body, makeKartAt(kx, ky, kz, yaw))
				local events = TrackObjectWorld.collideKart(world, makeKartAt(kx, ky, kz, yaw), 0)
				if expected ~= nil then
					contacts += 1
					assertTrue(#events == 1, "trial " .. trial .. ": contact lost by the pre-reject")
					assertNear(events[1].depth, expected, 1e-12, "trial " .. trial .. " depth")
				else
					misses += 1
					assertTrue(#events == 0, "trial " .. trial .. ": phantom contact")
				end
			end
			assertTrue(contacts > 150, "sweep exercises real contacts: " .. contacts)
			assertTrue(misses > 150, "sweep exercises misses: " .. misses)
		end,
	},
	{
		name = "setSimMoverTick poses exactly the movers kart contact can touch; visual-only movers are left out, the rest match setMoverTick",
		fn = function()
			local mover = flameSpec("Lib_mover", { -259, -11, 1 }, { 0, 0, 0 }, { 1, 1, 1 }, 0, true)
			local visual = flameSpec("Lib_visual", { 10, 2, -5 }, { 0, 30, 0 }, { 2, 2, 2 }, 3, false)
			visual.kind = "visual"
			local full = TrackObjectWorld.create({ mover, visual })
			local sim = TrackObjectWorld.create({ mover, visual })
			assertEq(#sim.animated, 2, "both are animated")
			assertEq(#sim.animatedSim, 1, "only the mover is in the per-tick list")
			local restVisual = {
				x = sim.byId["Lib_visual"].pos.x,
				y = sim.byId["Lib_visual"].pos.y,
				z = sim.byId["Lib_visual"].pos.z,
			}
			for tick = 0, 120 do
				TrackObjectWorld.setMoverTick(full, tick)
				TrackObjectWorld.setSimMoverTick(sim, tick)
				local a, b = full.byId["Lib_mover"], sim.byId["Lib_mover"]
				assertNear(a.pos.x, b.pos.x, 0, "mover x " .. tick)
				assertNear(a.pos.y, b.pos.y, 0, "mover y " .. tick)
				assertNear(a.pos.z, b.pos.z, 0, "mover z " .. tick)
				assertNear(a.linVel.y, b.linVel.y, 0, "mover vel " .. tick)
				assertNear(a.rot.w, b.rot.w, 0, "mover rot " .. tick)
			end
			local v = sim.byId["Lib_visual"]
			assertNear(v.pos.y, restVisual.y, 0, "visual body is not re-posed per tick")
			assertEq(#TrackObjectWorld.getActiveHazardPositions(sim), 0, "no hazards from visual movers")
			-- the presenter's pose comes from the clock, not from the body, so it still animates
			local pos0 = TrackObjectWorld.getMoverNodePoseAtTime(v, 0)
			local pos1 = TrackObjectWorld.getMoverNodePoseAtTime(v, 0.4)
			assertTrue(
				pos0 ~= nil and pos1 ~= nil and (pos0 :: any).y ~= (pos1 :: any).y,
				"visual pose still follows the clock"
			)
		end,
	},
}
