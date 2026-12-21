--!strict
-- src/shared/track/ArenaNavGen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roaming graph for battle / CTF arenas that ship no navmesh.xml. Upstream cannot put AI karts on such an arena
-- (src/tracks/track.cpp:L654-L660); here the floor around the start and item positions is flood-filled into a grid of
-- quads in the same raw format as tools/stk2rbx/arena_emit_data.py, so ArenaGraph, the arena AI and the minimap
-- read it like a shipped navmesh (docs/divergences.md). Pure module: no Roblox API.

local Math3D = require("../sim/Math3D")
local SurfaceMaterials = require("./SurfaceMaterials")
local Units = require("../Units")

type Vec3 = Math3D.Vec3

export type Chunk = { material: string, center: { number }, verts: { number }, tris: { number } }

export type RawNavmesh = {
	heightMin: number,
	heightMax: number,
	vertices: { { number } },
	quads: { { number } },
	adjacents: { { number } },
}

local ArenaNavGen = {}

-- Grid tuning (metres). These shape the generated graph only; no physics reads them.
ArenaNavGen.CELL = 3.0
ArenaNavGen.MAX_NODES = 1500 -- path trees are built per source on demand (ArenaGraph), so size costs load time
ArenaNavGen.PLAY_MARGIN = 24.0 -- the flood stays this far around the box of all starts and items
ArenaNavGen.SOCCER_CLEARANCE = 0.6 -- add-on soccer pitches (AddonService); 1.8 m left 21 % of AI time off the graph on vivid-vacuum's 4-7 m wide bands
local MIN_NODES = 4
local CELL_GROWTH = 1.15
local SAMPLE = 0.5 -- spacing of the floor / wall samples walked between two cells
local MAX_STEP = 0.45 -- largest floor height change between samples (about 40 degrees)
local BODY_HEIGHT = 0.45 -- height above the floor at which walls block a link
local CLEARANCE = 0.6 -- a cell centre needs floor and no wall this far out on each side
local HEADROOM = 1.2 -- nothing this far over the floor: a kart wedges under the low end of a ramp's underside
local MIN_WALL_HEIGHT = 0.15 -- shallower steep triangles are collision-slab rims, too low to reach a kart body
local SAME_LEVEL = 1.0 -- two visits of one grid cell closer in height than this are one node
local FLOOR_NORMAL_Y = 0.7
local WALL_NORMAL_Y = 0.5
local HASH = 4.0
-- Height window of the generated quads: the graph.cpp:L44 floor, and a ceiling under graph.cpp:L45's 5 m so that an
-- item on a deck or ramp overhead is not taken for one a kart can drive to from here.
local HEIGHT_MIN = -1.0
local HEIGHT_MAX = 2.0

-- x0 .. z1: the triangle's bounding box, tested before any vector maths (add-on collision runs to 100k triangles).
type Tri = { a: Vec3, b: Vec3, c: Vec3, x0: number, x1: number, y0: number, y1: number, z0: number, z1: number }
type Grid = { [number]: { Tri } }

type Node = { i: number, j: number, y: number, links: { [number]: boolean } }

local function hashKey(x: number, z: number): number
	return (x + 4096) * 8192 + (z + 4096)
end

local function makeTri(a: Vec3, b: Vec3, c: Vec3): Tri
	return {
		a = a,
		b = b,
		c = c,
		x0 = math.min(a.x, b.x, c.x),
		x1 = math.max(a.x, b.x, c.x),
		y0 = math.min(a.y, b.y, c.y),
		y1 = math.max(a.y, b.y, c.y),
		z0 = math.min(a.z, b.z, c.z),
		z1 = math.max(a.z, b.z, c.z),
	}
end

local function addToGrid(grid: Grid, tri: Tri)
	for x = math.floor(tri.x0 / HASH), math.floor(tri.x1 / HASH) do
		for z = math.floor(tri.z0 / HASH), math.floor(tri.z1 / HASH) do
			local k = hashKey(x, z)
			local list = grid[k]
			if list == nil then
				grid[k] = { tri }
			else
				table.insert(list, tri)
			end
		end
	end
end

local function cellTris(grid: Grid, x: number, z: number): { Tri }?
	return grid[hashKey(math.floor(x / HASH), math.floor(z / HASH))]
end

-- Height of the triangle under (x, z), or nil when the point is outside its plan view.
local function heightAt(tri: Tri, x: number, z: number): number?
	if x < tri.x0 - 1e-3 or x > tri.x1 + 1e-3 or z < tri.z0 - 1e-3 or z > tri.z1 + 1e-3 then
		return nil
	end
	local a, b, c = tri.a, tri.b, tri.c
	local d = (b.z - c.z) * (a.x - c.x) + (c.x - b.x) * (a.z - c.z)
	if math.abs(d) < 1e-9 then
		return nil
	end
	local u = ((b.z - c.z) * (x - c.x) + (c.x - b.x) * (z - c.z)) / d
	local v = ((c.z - a.z) * (x - c.x) + (a.x - c.x) * (z - c.z)) / d
	local w = 1 - u - v
	if u < -1e-6 or v < -1e-6 or w < -1e-6 then
		return nil
	end
	return u * a.y + v * b.y + w * c.y
end

-- Highest floor at (x, z) within [y - MAX_STEP, y + MAX_STEP].
local function floorNear(floors: Grid, x: number, y: number, z: number): number?
	local list = cellTris(floors, x, z)
	if list == nil then
		return nil
	end
	local best: number? = nil
	for _, tri in list do
		local h = heightAt(tri, x, z)
		if h ~= nil and math.abs(h - y) <= MAX_STEP and (best == nil or h > best) then
			best = h
		end
	end
	return best
end

-- Segment / triangle intersection (Moller-Trumbore, two-sided).
local function crosses(tri: Tri, p: Vec3, q: Vec3): boolean
	local dir = Math3D.sub(q, p)
	local e1 = Math3D.sub(tri.b, tri.a)
	local e2 = Math3D.sub(tri.c, tri.a)
	local h = Math3D.cross(dir, e2)
	local det = Math3D.dot(e1, h)
	if math.abs(det) < 1e-9 then
		return false
	end
	local s = Math3D.sub(p, tri.a)
	local u = Math3D.dot(s, h) / det
	if u < 0 or u > 1 then
		return false
	end
	local qv = Math3D.cross(s, e1)
	local v = Math3D.dot(dir, qv) / det
	if v < 0 or u + v > 1 then
		return false
	end
	local t = Math3D.dot(e2, qv) / det
	return t >= 0 and t <= 1
end

local function walled(walls: Grid, p: Vec3, q: Vec3): boolean
	local x0, x1 = math.min(p.x, q.x), math.max(p.x, q.x)
	local y0, y1 = math.min(p.y, q.y), math.max(p.y, q.y)
	local z0, z1 = math.min(p.z, q.z), math.max(p.z, q.z)
	local first = cellTris(walls, p.x, p.z)
	local second = cellTris(walls, q.x, q.z)
	for _, list in { first, if second ~= first then second else nil } do
		for _, tri in list :: { Tri } do
			if
				tri.y0 <= y1
				and tri.y1 >= y0
				and tri.x0 <= x1
				and tri.x1 >= x0
				and tri.z0 <= z1
				and tri.z1 >= z0
				and crosses(tri, p, q)
			then
				return true
			end
		end
	end
	return false
end

-- Floor height reached by walking straight from (x0, y0, z0) to (x1, z1), or nil when a drop, step or wall stops it.
local function walk(floors: Grid, walls: Grid, x0: number, y0: number, z0: number, x1: number, z1: number): number?
	local dx, dz = x1 - x0, z1 - z0
	local steps = math.max(1, math.ceil(math.sqrt(dx * dx + dz * dz) / SAMPLE))
	local x, y, z = x0, y0, z0
	for s = 1, steps do
		local nx = x0 + dx * s / steps
		local nz = z0 + dz * s / steps
		local ny = floorNear(floors, nx, y, nz)
		if ny == nil then
			return nil
		end
		if walled(walls, Math3D.vec3(x, y + BODY_HEIGHT, z), Math3D.vec3(nx, ny + BODY_HEIGHT, nz)) then
			return nil
		end
		local low, high = Math3D.vec3(nx, ny + BODY_HEIGHT, nz), Math3D.vec3(nx, ny + HEADROOM, nz)
		if walled(floors, low, high) or walled(walls, low, high) then
			return nil
		end
		x, y, z = nx, ny, nz
	end
	return y
end

type Bounds = { minX: number, maxX: number, minZ: number, maxZ: number }

-- The ground the arena uses: an add-on's scenery (outer terrain, mountains) is collision too, and flooding it spent
-- the node budget there, leaving cells tens of metres wide inside the arena.
local function playBounds(seeds: { Vec3 }): Bounds
	local b = { minX = math.huge, maxX = -math.huge, minZ = math.huge, maxZ = -math.huge }
	for _, s in seeds do
		b.minX, b.maxX = math.min(b.minX, s.x), math.max(b.maxX, s.x)
		b.minZ, b.maxZ = math.min(b.minZ, s.z), math.max(b.maxZ, s.z)
	end
	local m = ArenaNavGen.PLAY_MARGIN
	return { minX = b.minX - m, maxX = b.maxX + m, minZ = b.minZ - m, maxZ = b.maxZ + m }
end

local activeClearance = CLEARANCE

local function hasClearance(floors: Grid, walls: Grid, x: number, y: number, z: number): boolean
	local c = activeClearance
	for _, d in { { c, 0 }, { -c, 0 }, { 0, c }, { 0, -c } } do
		if walk(floors, walls, x, y, z, x + d[1], z + d[2]) == nil then
			return false
		end
	end
	return true
end

local NEIGHBOURS = {
	{ 1, 0 },
	{ -1, 0 },
	{ 0, 1 },
	{ 0, -1 },
	{ 1, 1 },
	{ 1, -1 },
	{ -1, 1 },
	{ -1, -1 },
}

-- Flood fill from the seeds; nil when the grid needs more than MAX_NODES cells.
local function flood(floors: Grid, walls: Grid, seeds: { Vec3 }, cell: number, bounds: Bounds): { Node }?
	local nodes: { Node } = {}
	local byCell: { [number]: { number } } = {}

	local function nodeAt(i: number, j: number, y: number): number?
		local list = byCell[hashKey(i, j)]
		if list ~= nil then
			for _, n in list do
				if math.abs(nodes[n].y - y) < SAME_LEVEL then
					return n
				end
			end
		end
		return nil
	end

	local function addNode(i: number, j: number, y: number): number
		table.insert(nodes, { i = i, j = j, y = y, links = {} })
		local k = hashKey(i, j)
		local list = byCell[k]
		if list == nil then
			byCell[k] = { #nodes }
		else
			table.insert(list, #nodes)
		end
		return #nodes
	end

	for _, seed in seeds do
		local i = math.floor(seed.x / cell + 0.5)
		local j = math.floor(seed.z / cell + 0.5)
		-- Highest floor under the seed (starts and items hover above it).
		local list = cellTris(floors, i * cell, j * cell)
		local best: number? = nil
		if list ~= nil then
			for _, tri in list do
				local h = heightAt(tri, i * cell, j * cell)
				if h ~= nil and h <= seed.y + 0.5 and (best == nil or h > best) then
					best = h
				end
			end
		end
		if best ~= nil and nodeAt(i, j, best) == nil and hasClearance(floors, walls, i * cell, best, j * cell) then
			addNode(i, j, best)
		end
	end

	local head = 1
	while head <= #nodes do
		if #nodes > ArenaNavGen.MAX_NODES then
			return nil
		end
		local from = nodes[head]
		for _, d in NEIGHBOURS do
			local i, j = from.i + d[1], from.j + d[2]
			local x, z = i * cell, j * cell
			if x < bounds.minX or x > bounds.maxX or z < bounds.minZ or z > bounds.maxZ then
				continue
			end
			local seen = nodeAt(i, j, from.y)
			if seen ~= nil and from.links[seen] then
				continue -- linked already, from the other end
			end
			local y = walk(floors, walls, from.i * cell, from.y, from.j * cell, x, z)
			if y ~= nil then
				-- An existing node's centre passed the clearance test when it was added.
				local n = nodeAt(i, j, y)
				if n == nil and hasClearance(floors, walls, x, y, z) then
					n = addNode(i, j, y)
				end
				if n ~= nil and n ~= head then
					from.links[n] = true
					nodes[n].links[head] = true
				end
			end
		end
		head += 1
	end
	return nodes
end

local function largestComponent(nodes: { Node }): { number }
	local seen: { [number]: boolean } = {}
	local best: { number } = {}
	for start = 1, #nodes do
		if not seen[start] then
			seen[start] = true
			local members = { start }
			local head = 1
			while head <= #members do
				for n in nodes[members[head]].links do
					if not seen[n] then
						seen[n] = true
						table.insert(members, n)
					end
				end
				head += 1
			end
			if #members > #best then
				best = members
			end
		end
	end
	table.sort(best)
	return best
end

local function studsToSim(x: number, y: number, z: number): Vec3
	return Math3D.vec3(x / Units.STUDS_PER_METER, y / Units.STUDS_PER_METER, -z / Units.STUDS_PER_METER)
end

-- `chunks` are add-on collision chunks (studs, vertices relative to the chunk centre); `seeds` are Roblox stud
-- positions. Returns nil when no connected floor of at least MIN_NODES cells is found.
-- `opts.clearance` (m): how far every cell centre must be from a pit edge or wall (default CLEARANCE); AI that drives at
-- 10-25 m/s needs more than the 0.6 m a slow kart does.
function ArenaNavGen.generate(chunks: { Chunk }, seeds: { { number } }, opts: { clearance: number? }?): RawNavmesh?
	activeClearance = if opts ~= nil and opts.clearance ~= nil then opts.clearance :: number else CLEARANCE
	local floors: Grid = {}
	local walls: Grid = {}
	for _, chunk in chunks do
		local mat = SurfaceMaterials.get(chunk.material)
		if not mat.ignore then
			local drivable = mat.collisionReaction ~= "reset"
			local function vertex(index: number): Vec3
				local o = (index - 1) * 3
				return studsToSim(
					chunk.center[1] + chunk.verts[o + 1],
					chunk.center[2] + chunk.verts[o + 2],
					chunk.center[3] + chunk.verts[o + 3]
				)
			end
			for t = 1, #chunk.tris, 3 do
				local tri = makeTri(vertex(chunk.tris[t]), vertex(chunk.tris[t + 1]), vertex(chunk.tris[t + 2]))
				local normal = Math3D.cross(Math3D.sub(tri.b, tri.a), Math3D.sub(tri.c, tri.a))
				local len = Math3D.len(normal)
				if len > 1e-9 then
					local ny = math.abs(normal.y) / len
					if ny >= FLOOR_NORMAL_Y and drivable then
						addToGrid(floors, tri)
					elseif ny < WALL_NORMAL_Y and tri.y1 - tri.y0 >= MIN_WALL_HEIGHT then
						addToGrid(walls, tri)
					end
				end
			end
		end
	end

	local simSeeds: { Vec3 } = {}
	for _, s in seeds do
		table.insert(simSeeds, studsToSim(s[1], s[2], s[3]))
	end

	local bounds = playBounds(simSeeds)
	-- Start near the size that fills the budget on open ground, instead of flooding at 3 m again and again.
	local area = (bounds.maxX - bounds.minX) * (bounds.maxZ - bounds.minZ)
	local cell = math.max(ArenaNavGen.CELL, math.sqrt(area / ArenaNavGen.MAX_NODES))
	local nodes = flood(floors, walls, simSeeds, cell, bounds)
	while nodes == nil do
		cell *= CELL_GROWTH
		nodes = flood(floors, walls, simSeeds, cell, bounds)
	end
	local grid = nodes :: { Node }
	local keep = largestComponent(grid)
	if #keep < MIN_NODES then
		return nil
	end

	local newIndex: { [number]: number } = {}
	for i, old in keep do
		newIndex[old] = i - 1 -- navmesh.xml indices are 0-based
	end
	local scale = Units.STUDS_PER_METER
	local vertices: { { number } } = {}
	local quads: { { number } } = {}
	local adjacents: { { number } } = {}
	local half = cell * 0.5
	for _, old in keep do
		local node = grid[old]
		local cx, cz = node.i * cell, node.j * cell
		local base = #vertices
		-- STK corner order (quad.cpp:L112-L145): counter-clockwise in (x, z).
		for _, d in { { -half, -half }, { half, -half }, { half, half }, { -half, half } } do
			local y = floorNear(floors, cx + d[1], node.y, cz + d[2]) or node.y
			table.insert(vertices, { (cx + d[1]) * scale, y * scale, -(cz + d[2]) * scale })
		end
		-- Raw format stores [a, d, c, b]; ArenaData.toSim undoes the reversal.
		table.insert(quads, { base, base + 3, base + 2, base + 1 })
		local links: { number } = {}
		for n in node.links do
			local mapped = newIndex[n]
			if mapped ~= nil then
				table.insert(links, mapped)
			end
		end
		table.sort(links)
		table.insert(adjacents, links)
	end
	return {
		heightMin = HEIGHT_MIN,
		heightMax = HEIGHT_MAX,
		vertices = vertices,
		quads = quads,
		adjacents = adjacents,
	}
end

-- Seeds of a raw arena data table: battle and CTF starts plus the item-box positions, and a soccer ball's spawn.
function ArenaNavGen.seedsFor(arenaRaw: any): { { number } }
	local seeds: { { number } } = {}
	for _, key in { "battleStarts", "ctfStarts", "items" } do
		for _, entry in arenaRaw[key] or {} do
			table.insert(seeds, entry.pos)
		end
	end
	if type(arenaRaw.ball) == "table" and type(arenaRaw.ball.pos) == "table" then
		table.insert(seeds, arenaRaw.ball.pos)
	end
	return seeds
end

return table.freeze(ArenaNavGen)
