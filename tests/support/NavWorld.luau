--!strict
-- tests/support/NavWorld.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- A physics world built from an arena's navmesh: the quads are the floor, and every quad edge with no floor beyond
-- it is a wall. Coarser than the real collision (no scenery, no drops), but it has the walls, ramps and levels an
-- arena AI has to steer through.

local KartSolver = require("../../src/shared/sim/KartSolver")
local Math3D = require("../../src/shared/sim/Math3D")

type Vec3 = Math3D.Vec3

type Triangle = { a: Vec3, b: Vec3, c: Vec3 }
export type Wall = {
	a: Vec3,
	b: Vec3,
	nx: number,
	nz: number,
	minY: number,
	maxY: number,
	twoSided: boolean?,
	span: ((s: number) -> (number, number))?, -- the face's own bottom and top at `s` along a->b (a sloped face)
}

export type Mesh = { vertices: { Vec3 }, quads: { { number } } }

local CELL = 8.0
local EDGE_PROBE_M = 0.35
local SAME_FLOOR_M = 1.2
local WALL_HEIGHT_M = 1.5

local NavWorld = {}

local function key(ix: number, iz: number): number
	return ix * 100003 + iz
end

function NavWorld.addWall(walls: { [number]: { Wall } }, wall: Wall)
	local a, b = wall.a, wall.b
	for ix = math.floor((math.min(a.x, b.x) - 2) / CELL), math.floor((math.max(a.x, b.x) + 2) / CELL) do
		for iz = math.floor((math.min(a.z, b.z) - 2) / CELL), math.floor((math.max(a.z, b.z) + 2) / CELL) do
			local k = ix * 100003 + iz
			if walls[k] == nil then
				walls[k] = {}
			end
			table.insert(walls[k], wall)
		end
	end
end

local function bucket<T>(grid: { [number]: { T } }, item: T, minX: number, maxX: number, minZ: number, maxZ: number)
	for ix = math.floor(minX / CELL), math.floor(maxX / CELL) do
		for iz = math.floor(minZ / CELL), math.floor(maxZ / CELL) do
			local k = key(ix, iz)
			local list = grid[k]
			if list == nil then
				list = {}
				grid[k] = list
			end
			table.insert(list :: { T }, item)
		end
	end
end

-- Height of triangle `t` under / over (x, z), or nil outside its footprint.
local function heightAt(t: Triangle, x: number, z: number): number?
	local a, b, c = t.a, t.b, t.c
	local det = (b.z - c.z) * (a.x - c.x) + (c.x - b.x) * (a.z - c.z)
	if math.abs(det) < 1e-9 then
		return nil
	end
	local u = ((b.z - c.z) * (x - c.x) + (c.x - b.x) * (z - c.z)) / det
	local v = ((c.z - a.z) * (x - c.x) + (a.x - c.x) * (z - c.z)) / det
	local w = 1 - u - v
	if u < -1e-6 or v < -1e-6 or w < -1e-6 then
		return nil
	end
	return u * a.y + v * b.y + w * c.y
end

function NavWorld.new(mesh: Mesh): KartSolver.WorldQuery
	local floors: { [number]: { Triangle } } = {}
	local walls: { [number]: { Wall } } = {}
	for _, q in mesh.quads do
		local p1, p2 = mesh.vertices[q[1]], mesh.vertices[q[2]]
		local p3, p4 = mesh.vertices[q[3]], mesh.vertices[q[4]]
		for _, t in { { a = p1, b = p2, c = p3 }, { a = p1, b = p3, c = p4 } } do
			bucket(
				floors,
				t,
				math.min(t.a.x, t.b.x, t.c.x),
				math.max(t.a.x, t.b.x, t.c.x),
				math.min(t.a.z, t.b.z, t.c.z),
				math.max(t.a.z, t.b.z, t.c.z)
			)
		end
	end
	local function floorNear(x: number, z: number, y: number): boolean
		local list = floors[key(math.floor(x / CELL), math.floor(z / CELL))]
		if list == nil then
			return false
		end
		for _, t in list do
			local h = heightAt(t, x, z)
			if h ~= nil and math.abs(h - y) <= SAME_FLOOR_M then
				return true
			end
		end
		return false
	end
	for _, q in mesh.quads do
		local cx, cz = 0.0, 0.0
		for i = 1, 4 do
			cx += mesh.vertices[q[i]].x * 0.25
			cz += mesh.vertices[q[i]].z * 0.25
		end
		for i = 1, 4 do
			local a, b = mesh.vertices[q[i]], mesh.vertices[q[(i % 4) + 1]]
			local ex, ez = b.x - a.x, b.z - a.z
			local len = math.sqrt(ex * ex + ez * ez)
			if len < 0.05 then
				continue
			end
			local nx, nz = -ez / len, ex / len
			local mx, mz = (a.x + b.x) * 0.5, (a.z + b.z) * 0.5
			if (cx - mx) * nx + (cz - mz) * nz < 0 then
				nx, nz = -nx, -nz -- the normal points back into the quad
			end
			local y = (a.y + b.y) * 0.5
			if not floorNear(mx - nx * EDGE_PROBE_M, mz - nz * EDGE_PROBE_M, y) then
				local wall: Wall = {
					a = a,
					b = b,
					nx = nx,
					nz = nz,
					minY = math.min(a.y, b.y) - 0.3,
					maxY = math.max(a.y, b.y) + WALL_HEIGHT_M,
				}
				bucket(
					walls,
					wall,
					math.min(a.x, b.x) - 2,
					math.max(a.x, b.x) + 2,
					math.min(a.z, b.z) - 2,
					math.max(a.z, b.z) + 2
				)
			end
		end
	end

	local function raycast(origin: Vec3, dir: Vec3, length: number): any
		local best: number? = nil
		local bestNormal: Vec3? = nil
		local endX, endZ = origin.x + dir.x * length, origin.z + dir.z * length
		if math.abs(dir.x) < 0.05 and math.abs(dir.z) < 0.05 then
			endX, endZ = origin.x, origin.z
		end
		for ix = math.floor(math.min(origin.x, endX) / CELL), math.floor(math.max(origin.x, endX) / CELL) do
			for iz = math.floor(math.min(origin.z, endZ) / CELL), math.floor(math.max(origin.z, endZ) / CELL) do
				local list = floors[key(ix, iz)]
				if list == nil then
					continue
				end
				for _, t in list do
					local e1, e2 = Math3D.sub(t.b, t.a), Math3D.sub(t.c, t.a)
					local n = {
						x = e1.y * e2.z - e1.z * e2.y,
						y = e1.z * e2.x - e1.x * e2.z,
						z = e1.x * e2.y - e1.y * e2.x,
					}
					local nl = math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
					if nl < 1e-9 then
						continue
					end
					if n.y < 0 then
						nl = -nl
					end
					n = { x = n.x / nl, y = n.y / nl, z = n.z / nl }
					local denom = Math3D.dot(dir, n)
					if denom > -1e-6 then
						continue -- floors are solid from above only
					end
					local d = Math3D.dot(Math3D.sub(t.a, origin), n) / denom
					if d >= 0 and d <= length and (best == nil or d < best) then
						local x, z = origin.x + dir.x * d, origin.z + dir.z * d
						if heightAt(t, x, z) ~= nil then
							best, bestNormal = d, n
						end
					end
				end
			end
		end
		if best == nil then
			return nil
		end
		return {
			distance = best,
			point = Math3D.add(origin, Math3D.scale(dir, best)),
			normal = bestNormal,
			materialName = "road.jpg",
		}
	end

	return NavWorld.walled(raycast, walls)
end

-- A world from any floor raycast plus wall segments (also used for a track's real collision, ChunkWorld).
function NavWorld.walled(raycast: (Vec3, Vec3, number) -> any, walls: { [number]: { Wall } }): KartSolver.WorldQuery
	local function radiusAlong(rot: Math3D.Quat, half: Vec3, nx: number, nz: number): number
		local r, u, f = Math3D.quatBasis(rot)
		return half.x * math.abs(r.x * nx + r.z * nz)
			+ half.y * math.abs(u.x * nx + u.z * nz)
			+ half.z * math.abs(f.x * nx + f.z * nz)
	end

	-- Signed gap of the chassis to a wall (negative: through it), or nil when the wall is not beside `center`.
	local function gapTo(w: Wall, center: Vec3, rot: Math3D.Quat, half: Vec3): number?
		if center.y < w.minY or center.y > w.maxY then
			return nil
		end
		local ex, ez = w.b.x - w.a.x, w.b.z - w.a.z
		local s = ((center.x - w.a.x) * ex + (center.z - w.a.z) * ez) / (ex * ex + ez * ez)
		if s < -0.05 or s > 1.05 then
			return nil
		end
		local span = w.span
		if span ~= nil then
			local low, high = span(math.clamp(s, 0, 1))
			if center.y < low + 0.1 or center.y > high + 0.1 then
				return nil
			end
		end
		local d = (center.x - w.a.x) * w.nx + (center.z - w.a.z) * w.nz
		if w.twoSided then
			d = math.abs(d)
		elseif d < -1.0 then
			return nil -- another room's wall seen from behind
		end
		return d - radiusAlong(rot, half, w.nx, w.nz)
	end

	local function near(x: number, z: number): { Wall }?
		return walls[key(math.floor(x / CELL), math.floor(z / CELL))]
	end

	return {
		raycast = raycast,
		sweepChassis = function(center: Vec3, rot: Math3D.Quat, half: Vec3, delta: Vec3): any
			local best: any = nil
			local list = near(center.x, center.z)
			if list == nil then
				return nil
			end
			for _, w in list do
				local nx, nz = w.nx, w.nz
				if w.twoSided and (center.x - w.a.x) * nx + (center.z - w.a.z) * nz < 0 then
					nx, nz = -nx, -nz
				end
				local dd = delta.x * nx + delta.z * nz
				if dd >= -1e-9 then
					continue
				end
				local gap = gapTo(w, center, rot, half)
				if gap == nil then
					continue
				end
				local frac = if gap <= 0 then 0.0 else gap / -dd
				if frac <= 1.0 and (best == nil or frac < best.fraction) then
					local at = Math3D.add(center, Math3D.scale(delta, frac))
					local radius = radiusAlong(rot, half, nx, nz)
					best = {
						fraction = frac,
						point = { x = at.x - nx * radius, y = at.y, z = at.z - nz * radius },
						normal = { x = nx, y = 0, z = nz },
						materialName = "stone.jpg",
					}
				end
			end
			return best
		end,
		checkChassisOverlap = function(center: Vec3, rot: Math3D.Quat, half: Vec3): boolean
			local list = near(center.x, center.z)
			if list == nil then
				return false
			end
			for _, w in list do
				local gap = gapTo(w, center, rot, half)
				if gap ~= nil and gap < -1e-5 then
					return true
				end
			end
			return false
		end,
	}
end

return table.freeze(NavWorld)
