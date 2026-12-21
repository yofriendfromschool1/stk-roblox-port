--!strict
-- src/shared/track/ArenaNavRegrid.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roblox-port data normalisation (docs/divergences.md, "Add-on navmesh regridding"): replaces an add-on arena's
-- sliver navmesh by a regular grid that covers the same area. Not an upstream function: STK 1.5's own arenas keep
-- every navmesh quad near-square (median aspect 1.2-1.7, max 5.1 outside the one Ancient Colosseum outlier), but
-- add-on authors ship arbitrary navmeshes.
--
-- Why: ArenaAI::updateAimingPosition (ArenaAI.lua, arena_ai.cpp:L173-L244) steers at the CENTRE of the next quad on the
-- path, and ArenaGraph's shortest paths weigh edges by centre-to-centre distance (arena_graph.cpp:L220-L265).
-- vivid-vacuum's navmesh is 104 strips up to 88 m long and 0.9 m wide (median aspect 8.8, max 98): every AI kart drove
-- to a strip centre (x = +-44) instead of the puck, hopped sideways between rows whose centres lay behind it (endless
-- U-turns), and a live 8-kart match left the puck untouched for 50 s. Cutting the strips into shorter pieces is not
-- enough (they stay 0.9 m wide), so the covered area is rebuilt as a grid of ~GRID_CELL_M cells instead.
--
-- A cell is kept when its centre or any of the 4 points a quarter cell off the centre lies inside the original
-- navmesh (so the grid covers at least what the strips did); corner heights come from the original quads (nearest edge when a corner lies outside). Neighbours share an
-- edge, like upstream's <adjacencies>. Only meshes where SLIVER_FRACTION of the quads are slivers are touched.

local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3

export type SimNavmesh = {
	heightMin: number,
	heightMax: number,
	vertices: { Vec3 },
	quads: { { number } },
	adjacents: { { number } },
}

local ArenaNavRegrid = {}

-- Aspect = longer / shorter mean side of a quad. Official arenas: median 1.2-1.7, max 5.1 (Colosseum: 19.6 on 18 of
-- 1052 quads, 1.7 %).
ArenaNavRegrid.SLIVER_ASPECT = 8.0
-- Share of slivers that triggers the regrid: vivid-vacuum 52 %, Colosseum 1.7 %, everything else 0 %.
ArenaNavRegrid.SLIVER_FRACTION = 0.2
-- Target cell edge (icy_soccer_field's navmesh edges are 5.7 m median; the grid adapts it so cells tile the bounds).
ArenaNavRegrid.GRID_CELL_M = 4.0

local function dist2d(a: Vec3, b: Vec3): number
	return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function quadPoints(nav: SimNavmesh, q: { number }): { Vec3 }
	return { nav.vertices[q[1]], nav.vertices[q[2]], nav.vertices[q[3]], nav.vertices[q[4]] }
end

-- Longer / shorter mean side of a quad in XZ.
local function aspectOf(p: { Vec3 }): number
	local a = (dist2d(p[1], p[2]) + dist2d(p[4], p[3])) * 0.5
	local b = (dist2d(p[2], p[3]) + dist2d(p[1], p[4])) * 0.5
	return math.max(a, b) / math.max(math.min(a, b), 1e-3)
end

function ArenaNavRegrid.isSliverMesh(nav: SimNavmesh): boolean
	local count = #nav.quads
	if count == 0 then
		return false
	end
	local slivers = 0
	for _, q in nav.quads do
		if aspectOf(quadPoints(nav, q)) >= ArenaNavRegrid.SLIVER_ASPECT then
			slivers += 1
		end
	end
	return slivers / count >= ArenaNavRegrid.SLIVER_FRACTION
end

-- Winding-agnostic point-in-convex-quad test (XZ).
local function inQuad(p: { Vec3 }, x: number, z: number): boolean
	local sign = 0
	for i = 1, 4 do
		local a, b = p[i], p[i % 4 + 1]
		local c = (b.x - a.x) * (z - a.z) - (b.z - a.z) * (x - a.x)
		if c > 1e-9 then
			if sign < 0 then
				return false
			end
			sign = 1
		elseif c < -1e-9 then
			if sign > 0 then
				return false
			end
			sign = -1
		end
	end
	return true
end

-- Height of the quad's surface under (x, z), by the triangle (p1, p2, p3) or (p1, p3, p4) that holds the point.
local function quadHeight(p: { Vec3 }, x: number, z: number): number
	local function bary(a: Vec3, b: Vec3, c: Vec3): (number, number, number)
		local d = (b.z - c.z) * (a.x - c.x) + (c.x - b.x) * (a.z - c.z)
		if math.abs(d) < 1e-12 then
			return -1, -1, -1
		end
		local l1 = ((b.z - c.z) * (x - c.x) + (c.x - b.x) * (z - c.z)) / d
		local l2 = ((c.z - a.z) * (x - c.x) + (a.x - c.x) * (z - c.z)) / d
		return l1, l2, 1 - l1 - l2
	end
	local best, bestMin = 0.0, -math.huge
	for _, tri in { { p[1], p[2], p[3] }, { p[1], p[3], p[4] } } do
		local l1, l2, l3 = bary(tri[1], tri[2], tri[3])
		local m = math.min(l1, l2, l3)
		if m > bestMin then
			bestMin = m
			best = l1 * tri[1].y + l2 * tri[2].y + l3 * tri[3].y
		end
	end
	return best
end

-- Distance from (x, z) to the quad's outline, and the height of the outline's nearest point.
local function outlineNearest(p: { Vec3 }, x: number, z: number): (number, number)
	local bestD, bestY = math.huge, 0.0
	for i = 1, 4 do
		local a, b = p[i], p[i % 4 + 1]
		local dx, dz = b.x - a.x, b.z - a.z
		local len2 = dx * dx + dz * dz
		local t = if len2 > 1e-12 then math.clamp(((x - a.x) * dx + (z - a.z) * dz) / len2, 0, 1) else 0
		local d = math.sqrt((a.x + dx * t - x) ^ 2 + (a.z + dz * t - z) ^ 2)
		if d < bestD then
			bestD, bestY = d, a.y + (b.y - a.y) * t
		end
	end
	return bestD, bestY
end

-- `nav` itself unless it is a sliver mesh, in which case a regular grid over the same area.
function ArenaNavRegrid.normalize(nav: SimNavmesh): SimNavmesh
	if not ArenaNavRegrid.isSliverMesh(nav) then
		return nav
	end
	local polys: { { Vec3 } } = {}
	local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
	for _, q in nav.quads do
		local p = quadPoints(nav, q)
		table.insert(polys, p)
		for _, v in p do
			minX, maxX = math.min(minX, v.x), math.max(maxX, v.x)
			minZ, maxZ = math.min(minZ, v.z), math.max(maxZ, v.z)
		end
	end
	local cols = math.max(1, math.round((maxX - minX) / ArenaNavRegrid.GRID_CELL_M))
	local rows = math.max(1, math.round((maxZ - minZ) / ArenaNavRegrid.GRID_CELL_M))
	local cw, ch = (maxX - minX) / cols, (maxZ - minZ) / rows

	-- bucket the original quads by the grid cells their bounding box touches (a strip spans a whole row of cells)
	local buckets: { [number]: { number } } = {}
	local function key(c: number, r: number): number
		return r * (cols + 2) + c
	end
	for i, p in polys do
		local x0, x1, z0, z1 = math.huge, -math.huge, math.huge, -math.huge
		for _, v in p do
			x0, x1, z0, z1 = math.min(x0, v.x), math.max(x1, v.x), math.min(z0, v.z), math.max(z1, v.z)
		end
		for r = math.max(0, math.floor((z0 - minZ) / ch)), math.min(rows - 1, math.floor((z1 - minZ) / ch)) do
			for c = math.max(0, math.floor((x0 - minX) / cw)), math.min(cols - 1, math.floor((x1 - minX) / cw)) do
				local list = buckets[key(c, r)]
				if list == nil then
					list = {}
					buckets[key(c, r)] = list
				end
				table.insert(list, i)
			end
		end
	end

	local function containing(c: number, r: number, x: number, z: number): number?
		local list: { number } = buckets[key(c, r)] or {}
		for _, i in list do
			if inQuad(polys[i], x, z) then
				return i
			end
		end
		return nil
	end

	-- keep a cell when its centre or any of the 4 quarter points is inside the original navmesh: a slightly generous
	-- edge never puts the ball "off the navmesh" where it was on it before (SoccerWorld resets a ball that stays off)
	local kept: { [number]: boolean } = {}
	for r = 0, rows - 1 do
		for c = 0, cols - 1 do
			local cx, cz = minX + (c + 0.5) * cw, minZ + (r + 0.5) * ch
			local inside = containing(c, r, cx, cz) ~= nil
			if not inside then
				for _, off in { { -0.25, -0.25 }, { 0.25, -0.25 }, { 0.25, 0.25 }, { -0.25, 0.25 } } do
					if containing(c, r, cx + off[1] * cw, cz + off[2] * ch) ~= nil then
						inside = true
						break
					end
				end
			end
			kept[key(c, r)] = inside
		end
	end

	-- corner height: the original surface under it, else the nearest outline point of a quad near the cell
	local function heightAt(c: number, r: number, x: number, z: number): number
		local hit = containing(c, r, x, z)
		if hit ~= nil then
			return quadHeight(polys[hit], x, z)
		end
		local bestD, bestY = math.huge, 0.0
		local list: { number } = buckets[key(c, r)] or {}
		for _, i in list do
			local d, y = outlineNearest(polys[i], x, z)
			if d < bestD then
				bestD, bestY = d, y
			end
		end
		return bestY
	end

	local vertices: { Vec3 } = {}
	local vertexIndex: { [number]: number } = {}
	local function vertexAt(c: number, r: number, ownerC: number, ownerR: number): number
		-- corner (c, r) of the vertex lattice; the owning cell supplies the height lookup
		local k = r * (cols + 2) + c
		local hit = vertexIndex[k]
		if hit == nil then
			local x, z = minX + c * cw, minZ + r * ch
			table.insert(vertices, { x = x, y = heightAt(ownerC, ownerR, x, z), z = z })
			hit = #vertices
			vertexIndex[k] = hit
		end
		return hit
	end

	local quads: { { number } } = {}
	local cellOf: { [number]: number } = {}
	for r = 0, rows - 1 do
		for c = 0, cols - 1 do
			if kept[key(c, r)] then
				-- STK corner order (quad.cpp:L131-L145): (x0, z0), (x1, z0), (x1, z1), (x0, z1)
				table.insert(quads, {
					vertexAt(c, r, c, r),
					vertexAt(c + 1, r, c, r),
					vertexAt(c + 1, r + 1, c, r),
					vertexAt(c, r + 1, c, r),
				})
				cellOf[key(c, r)] = #quads
			end
		end
	end
	local adjacents: { { number } } = {}
	for r = 0, rows - 1 do
		for c = 0, cols - 1 do
			local q = cellOf[key(c, r)]
			if q ~= nil then
				local list: { number } = {}
				for _, d in { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } } do
					local n = cellOf[key(c + d[1], r + d[2])]
					if n ~= nil and c + d[1] >= 0 and c + d[1] < cols then
						table.insert(list, n)
					end
				end
				table.sort(list)
				adjacents[q] = list
			end
		end
	end
	return {
		heightMin = nav.heightMin,
		heightMax = nav.heightMax,
		vertices = vertices,
		quads = quads,
		adjacents = adjacents,
	}
end

return ArenaNavRegrid
