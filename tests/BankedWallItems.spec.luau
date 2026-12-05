--!strict
-- tests/BankedWallItems.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Bubblegum orientation (item_manager.cpp:L281-L335), rubber ball surface frame (rubber_ball.cpp:L413-L527) and
-- cake gravity (cake.cpp:L82-L87) on a 65 degree banked wall.

local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")

type Vec3 = Math3D.Vec3

export type TestCase = {
	name: string,
	fn: () -> (),
}

local BANK_RAD = math.rad(65.0)
-- Wall plane through the origin, rising toward +X, running along +Z.
local WALL_NORMAL: Vec3 = { x = math.sin(BANK_RAD), y = math.cos(BANK_RAD), z = 0.0 }
local DOWNSLOPE: Vec3 = Math3D.normalize(
	Math3D.sub({ x = 0, y = -1, z = 0 }, Math3D.scale(WALL_NORMAL, -WALL_NORMAL.y)),
	{ x = 0, y = -1, z = 0 }
)

local function wallPoint(zAlong: number, height: number): Vec3
	return Math3D.add({ x = 0, y = 0, z = zAlong }, Math3D.scale(WALL_NORMAL, height))
end

local function makeWallWorld(): KartSolver.WorldQuery
	return {
		raycast = function(origin: Vec3, dir: Vec3, length: number): KartSolver.RayHit?
			local denom = Math3D.dot(dir, WALL_NORMAL)
			if denom >= -1e-9 then
				return nil -- one-sided: only faces looking at the ray
			end
			local t = -Math3D.dot(origin, WALL_NORMAL) / denom
			if t < 0 or t > length then
				return nil
			end
			return {
				distance = t,
				point = Math3D.add(origin, Math3D.scale(dir, t)),
				normal = WALL_NORMAL,
				materialName = "road.jpg",
			}
		end,
	}
end

local function kartRotOnWall(): Math3D.Quat
	local fwd: Vec3 = { x = 0, y = 0, z = 1 }
	return Math3D.quatFromBasis(Math3D.cross(WALL_NORMAL, fwd), WALL_NORMAL, fwd)
end

local function makeKart(id: number, rank: number, zAlong: number, finished: boolean): Flyable.KartProxy
	local profile = KartTuning.buildProfile("medium", "best")
	local state = KartSolver.createState(profile, wallPoint(zAlong, 0.3), 0.0)
	state.rot = kartRotOnWall()
	state.race.raceFinished = finished
	return KartSolver.makeFlyableProxy(id, state, rank, "best")
end

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg)
	end
end

return {
	{
		name = "bubblegum dropped on a 65 degree wall lies flush: up dot normal > 0.99, offset -0.05 along kart up",
		fn = function()
			local world = ItemWorld.createEmpty("race")
			local kartPos = wallPoint(10.0, 0.4)
			local gum = ItemWorld.dropBubblegum(world, kartPos, 7, makeWallWorld(), false, WALL_NORMAL)
			assertTrue(gum.normal ~= nil, "gum on a banked wall must carry a surface normal")
			local up = gum.normal :: Vec3
			assertTrue(Math3D.dot(up, WALL_NORMAL) > 0.99, "gum up must match wall normal")
			local h = Math3D.dot(Math3D.sub(gum.pos, { x = 0, y = 0, z = 0 }), WALL_NORMAL)
			assertTrue(math.abs(h - -0.05) < 1e-4, string.format("gum must sit flush (dist %.4f)", h))
			-- Upstream foot point is straight below the kart along its up axis, not along world Y.
			assertTrue(math.abs(gum.pos.z - 10.0) < 1e-4, "gum stays at the kart's z along the wall")

			-- Flat ground keeps the compact nil normal.
			local flat: KartSolver.WorldQuery = {
				raycast = function(o: Vec3, d: Vec3, len: number): KartSolver.RayHit?
					if d.y >= -1e-9 then
						return nil
					end
					local t = -o.y / d.y
					if t < 0 or t > len then
						return nil
					end
					return {
						distance = t,
						point = Math3D.add(o, Math3D.scale(d, t)),
						normal = { x = 0, y = 1, z = 0 },
						materialName = "road.jpg",
					}
				end,
			}
			local flatGum = ItemWorld.dropBubblegum(world, { x = 0, y = 0.3, z = 0 }, 7, flat, false, nil)
			assertTrue(flatGum.normal == nil, "flat ground gum has no tilt")

			-- Snapshot round trip keeps the normal.
			local snap = ItemWorld.captureSnapshot(world)
			local other = ItemWorld.createEmpty("race")
			ItemWorld.applySnapshot(other, snap)
			local copied: ItemWorld.ItemEntry? = nil
			for _, e in other.items do
				if e.id == gum.id then
					copied = e
				end
			end
			assertTrue(copied ~= nil and copied.normal ~= nil, "snapshot keeps gum normal")
			assertTrue(
				Math3D.dot((copied :: ItemWorld.ItemEntry).normal :: Vec3, WALL_NORMAL) > 0.999,
				"snapshot normal"
			)
		end,
	},
	{
		name = "rubber ball on a 65 degree wall hugs the surface, advances along the driveline and ignores a finished leader",
		fn = function()
			local wallWorld = makeWallWorld()
			local flyWorld = Flyable.createWorld()
			local finishedLeader = makeKart(3, 1, -40.0, true) -- already finished, behind the ball
			local target = makeKart(2, 2, 250.0, false)
			local owner = makeKart(1, 3, 0.0, false)
			local karts = { finishedLeader, target, owner }

			local driveline = {}
			for i = -6, 40 do
				table.insert(driveline, { x = 0.0, y = 0.0, z = i * 10.0 })
			end
			-- Centers must lie on the wall plane (y = -x * n.x / n.y is 0 at x = 0).
			local ball = Flyable.spawnRubberBall(flyWorld, owner, karts, driveline)
			local startZ = ball.pos.z
			local lastZ = startZ
			local maxHeight = 0.0
			local maxDrift = 0.0
			for tick = 1, 180 do
				Flyable.step(flyWorld, karts, wallWorld, FixedStep.FIXED_DT, driveline, tick)
				local active = flyWorld.entries[1]
				assertTrue(active ~= nil, string.format("ball vanished at tick %d", tick))
				local e = active :: Flyable.FlyableEntry
				local rel = e.pos
				local h = Math3D.dot(rel, WALL_NORMAL)
				maxHeight = math.max(maxHeight, h)
				assertTrue(h > 0.0, string.format("tick %d: ball sank into wall (h=%.3f)", tick, h))
				-- Gravity along the down-slope would pull the foot point down the wall.
				local foot = Math3D.sub(rel, Math3D.scale(WALL_NORMAL, h))
				maxDrift = math.max(maxDrift, math.abs(Math3D.dot(foot, DOWNSLOPE)))
				assertTrue(
					e.pos.z >= lastZ - 0.05,
					string.format("tick %d: ball reversed (z %.2f < %.2f)", tick, e.pos.z, lastZ)
				)
				lastZ = e.pos.z
				assertTrue(e.targetKartId == 2, "finished leader must not be the target")
			end
			assertTrue(
				lastZ - startZ > 30.0,
				string.format("ball must advance along the driveline (dz=%.2f)", lastZ - startZ)
			)
			assertTrue(maxDrift < 1.0, string.format("ball slid down the wall (%.2f m)", maxDrift))
			assertTrue(maxHeight < 6.0, string.format("ball left the wall (%.2f m)", maxHeight))
			assertTrue(maxHeight > 0.3, "ball should bounce along the normal")
		end,
	},
	{
		name = "cake fired on a 65 degree wall falls along the kart's down axis, not world -Y",
		fn = function()
			local flyWorld = Flyable.createWorld()
			local owner = makeKart(1, 1, 0.0, false)
			local cake = Flyable.spawnCake(flyWorld, owner, { owner }, false)
			assertTrue(cake.gravUp ~= nil, "cake needs a gravity frame on a banked wall")
			assertTrue(Math3D.dot(cake.gravUp :: Vec3, WALL_NORMAL) > 0.99, "cake gravity frame matches kart up")
		end,
	},
}
