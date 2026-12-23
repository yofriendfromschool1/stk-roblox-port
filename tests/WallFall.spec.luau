--!strict
-- tests/WallFall.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- A kart falling beside a wall keeps falling. The analytic world below reproduces the Roblox behaviour behind the bug:
-- the overlap query reports contact closer in than Blockcast does, so a grazing move overlaps geometry that no sweep
-- or probe can name.

local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")

export type TestCase = {
	name: string,
	fn: () -> (),
}

type Vec3 = Math3D.Vec3

local DT = 1 / 120
-- Blockcast ignores a surface it starts this close to; the overlap query only counts real intersection.
local SWEEP_TOLERANCE = 0.002

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function corners(center: Vec3, rot: Math3D.Quat, half: Vec3): { Vec3 }
	local right, up, fwd = Math3D.quatBasis(rot)
	local out: { Vec3 } = {}
	for _, sx in { -1, 1 } do
		for _, sy in { -1, 1 } do
			for _, sz in { -1, 1 } do
				local p = Math3D.add(center, Math3D.scale(right, sx * half.x))
				p = Math3D.add(p, Math3D.scale(up, sy * half.y))
				table.insert(out, Math3D.add(p, Math3D.scale(fwd, sz * half.z)))
			end
		end
	end
	return out
end

-- A wall as the signed distance of a point from it (positive = open air) and the normal facing the air.
type Wall = {
	distance: (p: Vec3) -> number,
	normal: (p: Vec3) -> Vec3,
	rayHit: (origin: Vec3, dir: Vec3) -> number?,
}

-- Both walls close in by WALL_SLOPE per metre of fall (about 1 degree), as curved and leaning track walls do, so that
-- falling alone carries a kart that touches the wall into it.
local WALL_SLOPE = 0.02
local DROP_HEIGHT = 15.0

local function planeWall(slope: number): Wall -- the face x = slope * (DROP_HEIGHT - y), open air at +x
	return {
		distance = function(p: Vec3): number
			return p.x - slope * (DROP_HEIGHT - p.y)
		end,
		normal = function(_p: Vec3): Vec3
			return Math3D.normalize({ x = 1, y = slope, z = 0 }, { x = 1, y = 0, z = 0 })
		end,
		rayHit = function(origin: Vec3, dir: Vec3): number?
			local rate = dir.x + slope * dir.y
			local ahead = origin.x - slope * (DROP_HEIGHT - origin.y)
			return if rate < -1e-9 and ahead >= 0 then ahead / -rate else nil
		end,
	}
end
local flatWall = planeWall(WALL_SLOPE)

local PIPE_RADIUS = 8.5
local function pipeRadius(y: number): number
	return PIPE_RADIUS - WALL_SLOPE * (DROP_HEIGHT - y)
end
local pipeWall: Wall = { -- the inside of a slightly tapering vertical pipe around the y axis
	distance = function(p: Vec3): number
		return pipeRadius(p.y) - math.sqrt(p.x * p.x + p.z * p.z)
	end,
	normal = function(p: Vec3): Vec3
		local r = math.sqrt(p.x * p.x + p.z * p.z)
		return Math3D.normalize({ x = -p.x / r, y = WALL_SLOPE, z = -p.z / r }, { x = 1, y = 0, z = 0 })
	end,
	rayHit = function(origin: Vec3, dir: Vec3): number?
		local radius = pipeRadius(origin.y)
		local a = dir.x * dir.x + dir.z * dir.z
		if a < 1e-12 then
			return nil
		end
		local b = 2 * (origin.x * dir.x + origin.z * dir.z)
		local c = origin.x * origin.x + origin.z * origin.z - radius * radius
		local disc = b * b - 4 * a * c
		return if disc >= 0 then (-b + math.sqrt(disc)) / (2 * a) else nil
	end,
}

local function wallQuery(wall: Wall, material: string): KartSolver.WorldQuery
	local function clearance(center: Vec3, rot: Math3D.Quat, half: Vec3): (number, Vec3)
		local best, at = math.huge, center
		for _, p in corners(center, rot, half) do
			local d = wall.distance(p)
			if d < best then
				best, at = d, p
			end
		end
		return best, at
	end
	return {
		raycast = function(origin: Vec3, dir: Vec3, length: number): any
			local best: any = nil
			local bestT = length
			local t = wall.rayHit(origin, dir)
			if t ~= nil and t >= 0 and t <= bestT then
				local point = Math3D.add(origin, Math3D.scale(dir, t))
				bestT = t
				best = { distance = t, point = point, normal = wall.normal(point), materialName = material }
			end
			if dir.y < -1e-9 and origin.y >= 0 and origin.y / -dir.y <= bestT then
				local ft = origin.y / -dir.y
				best = {
					distance = ft,
					point = Math3D.add(origin, Math3D.scale(dir, ft)),
					normal = { x = 0, y = 1, z = 0 },
					materialName = "road.jpg",
				}
			end
			return best
		end,
		sweepChassis = function(center: Vec3, rot: Math3D.Quat, half: Vec3, delta: Vec3): any
			local start = clearance(center, rot, half)
			if start < SWEEP_TOLERANCE or clearance(Math3D.add(center, delta), rot, half) >= SWEEP_TOLERANCE then
				return nil
			end
			local lo, hi = 0.0, 1.0
			for _ = 1, 24 do
				local mid = (lo + hi) * 0.5
				if clearance(Math3D.add(center, Math3D.scale(delta, mid)), rot, half) >= SWEEP_TOLERANCE then
					lo = mid
				else
					hi = mid
				end
			end
			local _, at = clearance(Math3D.add(center, Math3D.scale(delta, lo)), rot, half)
			return { fraction = lo, point = at, normal = wall.normal(at), materialName = material }
		end,
		checkChassisOverlap = function(center: Vec3, rot: Math3D.Quat, half: Vec3): boolean
			return (clearance(center, rot, half)) < 0.0
		end,
	}
end

local function newKart(pos: Vec3, yaw: number): KartSolver.KartState
	local k = KartSolver.createState(KartTuning.buildProfileForKart("tux", "best"), pos, yaw)
	k.race.phase = "RACE_PHASE"
	k.race.countdownHold = false
	return k
end

local function coast(): KartSolver.KartInput
	return { accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
end

-- How far the box reaches from the kart's centre towards a horizontal direction.
local function reach(yaw: number, dirX: number, dirZ: number): number
	local prof = KartTuning.buildProfileForKart("tux", "best")
	local rightX, rightZ = math.cos(yaw), -math.sin(yaw)
	local fwdX, fwdZ = math.sin(yaw), math.cos(yaw)
	return math.abs(rightX * dirX + rightZ * dirZ) * prof.width / 2
		+ math.abs(fwdX * dirX + fwdZ * dirZ) * prof.length / 2
end

-- Falls 15 m beside `wall` and asserts it got down, never held in the air and never counted the wall as ground.
local function expectDescent(label: string, wall: Wall, material: string, pos: Vec3, yaw: number, vx: number)
	local q = wallQuery(wall, material)
	local k = newKart(pos, yaw)
	k.linVel = { x = vx, y = 0, z = 0 }
	local lastY = pos.y
	for tick = 1, 360 do
		KartSolver.step(k, coast(), q, DT)
		if k.pos.y > 2.0 then
			check(k.numWheelsOnGround == 0, string.format("%s: grounded on the wall at tick %d", label, tick))
		end
		if tick % 30 == 0 and k.pos.y > 1.0 then
			check(
				k.pos.y < lastY - 0.2,
				string.format("%s: stopped falling at y=%.2f, vy=%.2f (tick %d)", label, k.pos.y, k.linVel.y, tick)
			)
			lastY = k.pos.y
		end
		if k.pos.y < 1.0 then
			return
		end
	end
	error(string.format("%s: still at y=%.2f after 3 s", label, k.pos.y))
end

local function withPipeMaterial(fn: () -> ())
	local previous = SurfaceMaterials.getActiveTrackId()
	SurfaceMaterials.register("wallfall_spec", { ["pipe.png"] = { hasGravity = true } })
	SurfaceMaterials.setActive("wallfall_spec")
	local ok, err = pcall(fn)
	SurfaceMaterials.setActive(previous)
	if not ok then
		error(err, 0)
	end
end

local tests: { TestCase } = {
	{
		name = "falling straight down beside a vertical wall keeps falling",
		fn = function()
			for deg = 0, 330, 30 do
				local yaw = math.rad(deg)
				local x = reach(yaw, 1, 0) + 0.001
				expectDescent("yaw " .. deg, flatWall, "road.jpg", { x = x, y = 15, z = 0 }, yaw, -0.5)
			end
		end,
	},
	{
		name = "a box corner grazing a wall in mid-air does not freeze the kart",
		fn = function()
			-- Corner first: no wheel ray reaches the wall and no shrunk-core probe reaches the corner.
			for _, deg in { 45, 135, 225, 315 } do
				local yaw = math.rad(deg)
				local x = reach(yaw, 1, 0) + 0.001
				expectDescent("yaw " .. deg, flatWall, "road.jpg", { x = x, y = 15, z = 0 }, yaw, -0.5)
			end
		end,
	},
	{
		name = "driving into a vertical wall in mid-air deflects and keeps falling",
		fn = function()
			for _, deg in { 0, 45, 90, 225, 270, 315 } do
				local yaw = math.rad(deg)
				local x = reach(yaw, 1, 0) + 0.4
				expectDescent("yaw " .. deg, flatWall, "road.jpg", { x = x, y = 15, z = 0 }, yaw, -6)
			end
		end,
	},
	{
		name = "dropping down a has-gravity pipe, straight and angled into its curve, keeps falling",
		fn = function()
			withPipeMaterial(function()
				for deg = 0, 315, 45 do
					local yaw = math.rad(deg)
					local x = PIPE_RADIUS - reach(yaw, 1, 0) - 0.08
					expectDescent("still " .. deg, pipeWall, "pipe.png", { x = x, y = 15, z = 0 }, yaw, 0.5)
					expectDescent("angled " .. deg, pipeWall, "pipe.png", { x = x - 0.5, y = 15, z = 0 }, yaw, 6)
				end
			end)
		end,
	},
	{
		name = "a kart tipped onto a plain wall has no grip and slides down it without freezing",
		fn = function()
			for _, deg in { 50, 70, 90 } do
				local q = wallQuery(flatWall, "road.jpg")
				local k = newKart({ x = 0.75, y = 15, z = 0 }, 0)
				local half = math.rad(deg) / 2
				k.rot = { w = math.cos(half), x = 0, y = 0, z = -math.sin(half) }
				k.linVel = { x = -2, y = 0, z = 0 }
				local landed = false
				for tick = 1, 300 do
					KartSolver.step(k, coast(), q, DT)
					if tick % 30 == 0 and k.pos.y > 1.0 then
						check(k.linVel.y < -1.0, string.format("roll %d: vy %.2f at tick %d", deg, k.linVel.y, tick))
					end
					landed = landed or k.pos.y < 1.0
				end
				check(landed, string.format("roll %d: still at y=%.2f after 2.5 s", deg, k.pos.y))
			end
		end,
	},
	{
		name = "a wheel is held by the surface under the kart's underside, at any speed, never by a wall beside it",
		fn = function()
			withPipeMaterial(function()
				local wallNormal = { x = 1, y = 0, z = 0 }
				local function rolledOnto(deg: number): Math3D.Quat -- kart up tipped from world up towards +x
					local half = math.rad(deg) / 2
					return { w = math.cos(half), x = 0, y = 0, z = -math.sin(half) }
				end
				for _, material in { "road.jpg", "pipe.png" } do
					for _, deg in { 40, 60, 90 } do
						check(
							KartSolver.isWheelSupport(rolledOnto(deg), wallNormal, material),
							string.format("%s: tipped %d deg onto the wall", material, deg)
						)
					end
					for _, deg in { 0, 20, -60, -90 } do
						check(
							not KartSolver.isWheelSupport(rolledOnto(deg), wallNormal, material),
							string.format("%s: tipped %d deg beside the wall", material, deg)
						)
					end
				end

				local upright = Math3D.quatIdentity()
				check(KartSolver.isWheelSupport(upright, { x = 0, y = 1, z = 0 }, "road.jpg"), "floor")
				local flipped = { x = 0, y = 0, z = 1, w = 0 }
				local ceiling = { x = 0, y = -1, z = 0 }
				check(KartSolver.isWheelSupport(flipped, ceiling, "pipe.png"), "upside-down road")
				check(not KartSolver.isWheelSupport(upright, ceiling, "road.jpg"), "ceiling over an upright kart")
			end)
		end,
	},
	{
		name = "a kart tipped onto a has-gravity wall grips it: parked, after a hop, and driving along it",
		fn = function()
			withPipeMaterial(function()
				for _, deg in { 45, 60, 75, 90 } do
					for _, off in { 0.4, 1.2 } do -- wheels on the wall, and hopped clear of it
						for _, accel in { 0, 1 } do
							local label = string.format("roll %d, %.1f m off, accel %d", deg, off, accel)
							local q = wallQuery(planeWall(0), "pipe.png")
							local k = newKart({ x = off + 0.6 * math.cos(math.rad(deg)), y = 15, z = 0 }, 0)
							local half = math.rad(deg) / 2
							k.rot = { w = math.cos(half), x = 0, y = 0, z = -math.sin(half) }
							local input = coast()
							input.accel = accel
							for _ = 1, 360 do
								KartSolver.step(k, input, q, DT)
							end
							local _, up = Math3D.quatBasis(k.rot)
							check(k.numWheelsOnGround == 4, label .. ": wheels down " .. k.numWheelsOnGround)
							check(up.x > 0.98, string.format("%s: up.x %.2f", label, up.x))
							check(math.abs(k.pos.y - 15) < 0.75, string.format("%s: slid to y=%.2f", label, k.pos.y))
							check(accel == 0 or k.pos.z > 5, string.format("%s: drove %.1f m", label, k.pos.z))
						end
					end
				end
			end)
		end,
	},
	{
		name = "a kart hopping under an upside-down has-gravity road falls back up to it",
		fn = function()
			withPipeMaterial(function()
				local function ceilingHit(origin: Vec3, dir: Vec3, length: number): any
					local t = if dir.y > 1e-9 then (10 - origin.y) / dir.y else -1
					if t < 0 or t > length then
						return nil
					end
					return {
						distance = t,
						point = Math3D.add(origin, Math3D.scale(dir, t)),
						normal = { x = 0, y = -1, z = 0 },
						materialName = "pipe.png",
					}
				end
				local k = newKart({ x = 0, y = 9.0, z = 0 }, 0)
				k.rot = { w = 0, x = 0, y = 0, z = 1 }
				for _ = 1, 240 do
					KartSolver.step(k, coast(), { raycast = ceilingHit }, DT)
				end
				check(k.numWheelsOnGround == 4 and k.pos.y > 9, string.format("fell to y=%.2f", k.pos.y))
			end)
		end,
	},
	{
		name = "a kart caught by the rim of its box on a trim ledge slides off and keeps falling",
		fn = function()
			-- A 1.5 cm ledge at y = 5 along the wall: the chassis lands on it, no wheel ray and nothing under the middle.
			local base = wallQuery(planeWall(0), "road.jpg")
			local sweep = assert(base.sweepChassis, "the wall query sweeps")
			local q: KartSolver.WorldQuery = {
				raycast = base.raycast,
				checkChassisOverlap = base.checkChassisOverlap,
				sweepChassis = function(center: Vec3, rot: Math3D.Quat, half: Vec3, delta: Vec3): any
					local bottom = center.y - half.y
					if
						center.x - half.x < 0.015
						and bottom >= 5.0 - 1e-6
						and bottom + delta.y < 5.0
						and delta.y < 0
					then
						return {
							fraction = math.max(0, (bottom - 5.0) / -delta.y),
							point = { x = center.x - half.x, y = 5.0, z = center.z },
							normal = { x = 0, y = 1, z = 0 },
							materialName = "road.jpg",
						}
					end
					return sweep(center, rot, half, delta)
				end,
			}
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local k = newKart({ x = prof.width / 2 + 0.005, y = 9, z = 0 }, 0)
			for _ = 1, 360 do
				KartSolver.step(k, coast(), q, DT)
			end
			check(k.pos.y < 1.0, string.format("hung on the ledge at y=%.2f", k.pos.y))
		end,
	},
}

return tests
