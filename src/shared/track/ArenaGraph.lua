--!strict
-- src/shared/track/ArenaGraph.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/arena_graph.cpp:L89-L368, arena_node.cpp:L27-L60, quad.cpp:L26-L145 and
-- graph.cpp:L667-L711 / L741-L833 (STK 1.5 rev 18627).
-- Quad navmesh used by the battle / soccer AI. Works in the STK frame (metres, +Z forward).
--
-- Shortest paths: STK builds the full distance and parent matrices with one Dijkstra per source
-- (arena_graph.cpp:L220-L265). Here each row is built lazily on first use and cached in compact
-- buffers (f32 distance, i16 parent: the same 6 bytes per pair as upstream); results are identical
-- (docs/divergences.md). `findPath` is an A* search over the same graph for one-off queries.

local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3

export type Node = {
	index: number,
	p: { Vec3 }, -- the four corners in the original STK order
	center: Vec3, -- 0.25 * (p0 + p1 + p2 + p3), quad.cpp:L33
	lower: Vec3, -- (p0 + p1) / 2, arena_node.cpp:L27
	upper: Vec3, -- (p2 + p3) / 2, arena_node.cpp:L28
	minH: number,
	maxH: number,
	minX: number, -- xz bounding box of the four corners (a cheap reject before the exact quad test)
	maxX: number,
	minZ: number,
	maxZ: number,
	adjacents: { number },
}

type Tree = {
	dist: buffer, -- f32 per node: shortest distance from the root
	parent: buffer, -- i16 per node: previous node on the shortest path from the root (-1 = none)
}

export type Graph = {
	nodes: { Node },
	count: number,
	heightMin: number,
	heightMax: number,
	bbMin: Vec3,
	bbMax: Vec3,
	bbNodes: { number },
	trees: { [number]: Tree },
	nearby: { [number]: { number } },
	full: Graph?, -- set on a graph with links removed (ArenaGraph.without): nearby quads come from the whole mesh
	weight: ((a: number, b: number) -> number)?, -- link length multiplier (ArenaGraph.weighted)
}

export type SimNavmesh = {
	heightMin: number,
	heightMax: number,
	vertices: { Vec3 },
	quads: { { number } },
	adjacents: { { number } },
}

local ArenaGraph = {}

-- arena_graph.cpp:L184: distance matrix initial value for "no edge"
ArenaGraph.UNREACHABLE = 9999.9
-- arena_graph.cpp:L193: parents are -1 when the distance is >= 9899.9
local UNREACHABLE_LIMIT = 9899.9
-- arena_graph.hpp:L92-L97 getDistance for an unknown sector
ArenaGraph.UNKNOWN_DISTANCE = 99999
-- arena_graph.cpp:L346 try_count: only the 8 nearest nodes are saved
local NEARBY_COUNT = 8
local NO_PARENT = -1
-- slack on the bounding-box reject in findRoadSector (metres)
local BOX_MARGIN = 1e-4

-- ===== Min-heap (Dijkstra / A*) =====
type Heap = { keys: { number }, vals: { number }, size: number }

local function heapNew(): Heap
	return { keys = {}, vals = {}, size = 0 }
end

local function heapPush(h: Heap, key: number, val: number)
	h.size += 1
	local i = h.size
	local keys, vals = h.keys, h.vals
	while i > 1 do
		local parent = i // 2
		if keys[parent] <= key then
			break
		end
		keys[i] = keys[parent]
		vals[i] = vals[parent]
		i = parent
	end
	keys[i] = key
	vals[i] = val
end

local function heapPop(h: Heap): (number, number)
	local keys, vals = h.keys, h.vals
	local topKey, topVal = keys[1], vals[1]
	local key, val = keys[h.size], vals[h.size]
	h.size -= 1
	local n = h.size
	local i = 1
	while true do
		local child = i * 2
		if child > n then
			break
		end
		if child < n and keys[child + 1] < keys[child] then
			child += 1
		end
		if keys[child] >= key then
			break
		end
		keys[i] = keys[child]
		vals[i] = vals[child]
		i = child
	end
	if n >= 1 then
		keys[i] = key
		vals[i] = val
	end
	return topKey, topVal
end

local function dist3(a: Vec3, b: Vec3): number
	local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
	return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- ===== Construction =====

function ArenaGraph.new(nav: SimNavmesh): Graph
	local nodes: { Node } = {}
	local bbMin = { x = 99999, y = 99999, z = 99999 }
	local bbMax = { x = -99999, y = -99999, z = -99999 }
	for i, q in nav.quads do
		local p: { Vec3 } = {}
		for k = 1, 4 do
			local v = nav.vertices[q[k]]
			assert(v ~= nil, "navmesh quad references a missing vertex")
			p[k] = v
			bbMin.x, bbMin.y, bbMin.z = math.min(bbMin.x, v.x), math.min(bbMin.y, v.y), math.min(bbMin.z, v.z)
			bbMax.x, bbMax.y, bbMax.z = math.max(bbMax.x, v.x), math.max(bbMax.y, v.y), math.max(bbMax.z, v.z)
		end
		nodes[i] = {
			index = i,
			p = p,
			center = {
				x = 0.25 * (p[1].x + p[2].x + p[3].x + p[4].x),
				y = 0.25 * (p[1].y + p[2].y + p[3].y + p[4].y),
				z = 0.25 * (p[1].z + p[2].z + p[3].z + p[4].z),
			},
			lower = { x = 0.5 * (p[1].x + p[2].x), y = 0.5 * (p[1].y + p[2].y), z = 0.5 * (p[1].z + p[2].z) },
			upper = { x = 0.5 * (p[3].x + p[4].x), y = 0.5 * (p[3].y + p[4].y), z = 0.5 * (p[3].z + p[4].z) },
			minH = math.min(p[1].y, p[2].y, p[3].y, p[4].y),
			maxH = math.max(p[1].y, p[2].y, p[3].y, p[4].y),
			minX = math.min(p[1].x, p[2].x, p[3].x, p[4].x),
			maxX = math.max(p[1].x, p[2].x, p[3].x, p[4].x),
			minZ = math.min(p[1].z, p[2].z, p[3].z, p[4].z),
			maxZ = math.max(p[1].z, p[2].z, p[3].z, p[4].z),
			adjacents = nav.adjacents[i] or {},
		}
	end
	local graph: Graph = {
		nodes = nodes,
		count = #nodes,
		heightMin = nav.heightMin,
		heightMax = nav.heightMax,
		bbMin = bbMin,
		bbMax = bbMax,
		bbNodes = {},
		trees = {},
		nearby = {},
	}
	if graph.count > 0 then
		-- graph.cpp:L827-L833 loadBoundingBoxNodes
		graph.bbNodes = {
			ArenaGraph.findOutOfRoadSector(graph, { x = bbMin.x, y = 0, z = bbMin.z }, true),
			ArenaGraph.findOutOfRoadSector(graph, { x = bbMin.x, y = 0, z = bbMax.z }, true),
			ArenaGraph.findOutOfRoadSector(graph, { x = bbMax.x, y = 0, z = bbMin.z }, true),
			ArenaGraph.findOutOfRoadSector(graph, { x = bbMax.x, y = 0, z = bbMax.z }, true),
		}
	end
	return graph
end

-- ===== Quad containment (quad.cpp:L112-L145) =====

local function sideOfLine2D(px: number, pz: number, a: Vec3, b: Vec3): number
	-- vec3.hpp:L209-L214
	return (b.x - a.x) * (pz - a.z) - (b.z - a.z) * (px - a.x)
end

function ArenaGraph.pointInside(graph: Graph, index: number, pos: Vec3, ignoreVertical: boolean): boolean
	local n = graph.nodes[index]
	if not ignoreVertical and (pos.y - n.maxH > graph.heightMax or pos.y - n.minH < graph.heightMin) then
		return false
	end
	local p = n.p
	-- Boundary points belong to the "later" quad (quad.cpp:L131-L134).
	if sideOfLine2D(pos.x, pos.z, p[1], p[3]) < 0 then
		return sideOfLine2D(pos.x, pos.z, p[1], p[2]) >= 0 and sideOfLine2D(pos.x, pos.z, p[2], p[3]) >= 0
	end
	return sideOfLine2D(pos.x, pos.z, p[3], p[4]) > 0 and sideOfLine2D(pos.x, pos.z, p[4], p[1]) >= 0
end

-- Height of quad `index` under (or over) `pos`: a long ramp quad is metres lower at one end than its `maxH`.
function ArenaGraph.heightAt(graph: Graph, index: number, pos: Vec3): number
	local n = graph.nodes[index]
	local p = n.p
	for _, t in { { 1, 2, 3 }, { 1, 3, 4 } } do
		local a, b, c = p[t[1]], p[t[2]], p[t[3]]
		local det = (b.z - c.z) * (a.x - c.x) + (c.x - b.x) * (a.z - c.z)
		if math.abs(det) > 1e-9 then
			local u = ((b.z - c.z) * (pos.x - c.x) + (c.x - b.x) * (pos.z - c.z)) / det
			local v = ((c.z - a.z) * (pos.x - c.x) + (a.x - c.x) * (pos.z - c.z)) / det
			if u >= -1e-3 and v >= -1e-3 and u + v <= 1 + 2e-3 then
				return u * a.y + v * b.y + (1 - u - v) * c.y
			end
		end
	end
	return n.center.y
end

-- graph.cpp:L667-L711. `current` is the previous sector (nil = unknown); `candidates` limits the search
-- (the AI passes the 8 nearby nodes). Returns the quad index or nil.
function ArenaGraph.findRoadSector(
	graph: Graph,
	pos: Vec3,
	current: number?,
	candidates: { number }?,
	ignoreVertical: boolean?
): number?
	local ignore = ignoreVertical == true
	if current ~= nil and ArenaGraph.pointInside(graph, current, pos, ignore) then
		return current
	end
	if candidates ~= nil and current ~= nil then
		for _, idx in candidates do
			if ArenaGraph.pointInside(graph, idx, pos, ignore) then
				return idx
			end
		end
		return nil
	end
	-- Whole-graph scan (a kart off the mesh, a ball in the goal mouth, the first query for a kart). A point inside a
	-- quad is inside its xz bounding box, so the box rejects most quads without the four side-of-line products;
	-- the margin keeps boundary points that floating point puts a hair outside the box.
	local count = graph.count
	local nodes = graph.nodes
	local px, pz = pos.x, pos.z
	local idx = current or 0
	for _ = 1, count do
		idx = if idx < count then idx + 1 else 1
		local n = nodes[idx]
		if
			px >= n.minX - BOX_MARGIN
			and px <= n.maxX + BOX_MARGIN
			and pz >= n.minZ - BOX_MARGIN
			and pz <= n.maxZ + BOX_MARGIN
			and ArenaGraph.pointInside(graph, idx, pos, ignore)
		then
			return idx
		end
	end
	return nil
end

-- arena_node.cpp:L47-L60: squared distance from a point to the node's centre line (lower -> upper)
function ArenaGraph.distance2ToCenterLine(n: Node, pos: Vec3): number
	local a, b = n.lower, n.upper
	local abx, aby, abz = b.x - a.x, b.y - a.y, b.z - a.z
	local len2 = abx * abx + aby * aby + abz * abz
	local t = 0
	if len2 > 1e-12 then
		t = math.clamp(((pos.x - a.x) * abx + (pos.y - a.y) * aby + (pos.z - a.z) * abz) / len2, 0, 1)
	end
	local dx, dy, dz = a.x + abx * t - pos.x, a.y + aby * t - pos.y, a.z + abz * t - pos.z
	return dx * dx + dy * dy + dz * dz
end

-- graph.cpp:L741-L823: closest node centre line. Phase 0 keeps the height window, phase 1 accepts any node.
function ArenaGraph.findOutOfRoadSector(
	graph: Graph,
	pos: Vec3,
	ignoreVertical: boolean?,
	candidates: { number }? -- only these nodes (graph.cpp:L745 all_sectors)
): number
	local ignore = ignoreVertical == true
	for phase = 0, 1 do
		local best, bestD2 = 0, math.huge
		for k = 1, if candidates ~= nil then #candidates else graph.count do
			local i = if candidates ~= nil then candidates[k] else k
			local n = graph.nodes[i]
			local inWindow = ignore
				or phase == 1
				or (pos.y - n.maxH <= graph.heightMax and pos.y - n.minH >= graph.heightMin)
			if inWindow then
				local d2 = ArenaGraph.distance2ToCenterLine(n, pos)
				if d2 < bestD2 then
					best, bestD2 = i, d2
				end
			end
		end
		if best ~= 0 then
			return best
		end
	end
	return 1
end

-- ===== Shortest paths =====

-- arena_graph.cpp:L220-L265 computeDijkstra, rooted at `source`.
local function buildTree(graph: Graph, source: number): Tree
	local n = graph.count
	local dist = buffer.create(n * 4)
	local parent = buffer.create(n * 2)
	for i = 0, n - 1 do
		buffer.writef32(dist, i * 4, ArenaGraph.UNREACHABLE)
		buffer.writei16(parent, i * 2, NO_PARENT)
	end
	local visited: { boolean } = table.create(n, false)
	local d: { number } = table.create(n, ArenaGraph.UNREACHABLE)
	d[source] = 0
	buffer.writef32(dist, (source - 1) * 4, 0)
	local heap = heapNew()
	heapPush(heap, 0, source)
	while heap.size > 0 do
		local curDist, cur = heapPop(heap)
		if not visited[cur] then
			visited[cur] = true
			local node = graph.nodes[cur]
			for _, adj in node.adjacents do
				if not visited[adj] then
					local weight = graph.weight
					local nd = curDist
						+ dist3(node.center, graph.nodes[adj].center)
							* (if weight ~= nil then weight(cur, adj) else 1)
					if nd < d[adj] then
						d[adj] = nd
						buffer.writef32(dist, (adj - 1) * 4, nd)
						buffer.writei16(parent, (adj - 1) * 2, cur)
					end
					heapPush(heap, nd, adj)
				end
			end
		end
	end
	return { dist = dist, parent = parent }
end

local function treeFor(graph: Graph, source: number): Tree
	local t = graph.trees[source]
	if t == nil then
		t = buildTree(graph, source)
		graph.trees[source] = t
	end
	return t
end

-- Shortest distance from `from` to `to`; 99999 for an unknown sector (arena_graph.hpp:L92-L97).
function ArenaGraph.distance(graph: Graph, from: number?, to: number?): number
	if from == nil or to == nil then
		return ArenaGraph.UNKNOWN_DISTANCE
	end
	return buffer.readf32(treeFor(graph, from).dist, (to - 1) * 4)
end

-- arena_graph.hpp:L84-L89 getNextNode(i, j) = parent[j][i]: the node after `from` on the way to `to`.
-- nil when `to` cannot be reached (parent -1).
function ArenaGraph.nextNode(graph: Graph, from: number, to: number): number?
	if from == to then
		return to
	end
	local p = buffer.readi16(treeFor(graph, to).parent, (from - 1) * 2)
	if p == NO_PARENT then
		return nil
	end
	return p
end

-- The full node chain from `from` to `to` following nextNode (inclusive). nil when unreachable.
function ArenaGraph.path(graph: Graph, from: number, to: number): { number }?
	if ArenaGraph.distance(graph, from, to) >= UNREACHABLE_LIMIT and from ~= to then
		return nil
	end
	local out = { from }
	local cur = from
	local guard = graph.count + 1
	while cur ~= to and guard > 0 do
		local nxt = ArenaGraph.nextNode(graph, cur, to)
		if nxt == nil then
			return nil
		end
		cur = nxt
		table.insert(out, cur)
		guard -= 1
	end
	if cur ~= to then
		return nil
	end
	return out
end

-- A* over the same graph (edge cost = centre-to-centre distance, heuristic = straight-line distance, which
-- never overestimates). Ties on f are broken by the lower node index. Returns (path, length); path is nil
-- (and length 99999) when `to` cannot be reached.
function ArenaGraph.findPath(graph: Graph, from: number, to: number): ({ number }?, number)
	if from == to then
		return { from }, 0
	end
	local goal = graph.nodes[to].center
	local g: { [number]: number } = { [from] = 0 }
	local came: { [number]: number } = {}
	local closed: { [number]: boolean } = {}
	local heap = heapNew()
	-- key = f with the index folded in as a tiny tie-breaker
	heapPush(heap, dist3(graph.nodes[from].center, goal), from)
	while heap.size > 0 do
		local _, cur = heapPop(heap)
		if cur == to then
			local path = { cur }
			while came[cur] ~= nil do
				cur = came[cur]
				table.insert(path, 1, cur)
			end
			return path, g[to]
		end
		if not closed[cur] then
			closed[cur] = true
			local node = graph.nodes[cur]
			for _, adj in node.adjacents do
				if not closed[adj] then
					local ng = g[cur] + dist3(node.center, graph.nodes[adj].center)
					local old = g[adj]
					if
						old == nil
						or ng < old - 1e-9
						or (math.abs(ng - old) <= 1e-9 and cur < (came[adj] or math.huge))
					then
						g[adj] = ng
						came[adj] = cur
						heapPush(heap, ng + dist3(graph.nodes[adj].center, goal) + adj * 1e-9, adj)
					end
				end
			end
		end
	end
	return nil, ArenaGraph.UNKNOWN_DISTANCE
end

-- arena_graph.cpp:L343-L368: the 8 nodes with the smallest graph distance to `index` (excluding itself).
-- Quad whose centre is closest to `pos` in the horizontal plane (a point the mesh does not cover).
function ArenaGraph.nearestNode(graph: Graph, pos: Vec3): number?
	local best: number? = nil
	local bestD = math.huge
	for i, n in graph.nodes do
		local dx, dz = n.center.x - pos.x, n.center.z - pos.z
		local d = dx * dx + dz * dz
		if d < bestD then
			best, bestD = i, d
		end
	end
	return best
end

function ArenaGraph.nearbyNodes(graph: Graph, index: number): { number }
	local full = graph.full
	if full ~= nil then
		return ArenaGraph.nearbyNodes(full, index)
	end
	local hit = graph.nearby[index]
	if hit ~= nil then
		return hit
	end
	local tree = treeFor(graph, index)
	local order: { number } = {}
	for j = 1, graph.count do
		if j ~= index then
			table.insert(order, j)
		end
	end
	table.sort(order, function(a: number, b: number): boolean
		local da = buffer.readf32(tree.dist, (a - 1) * 4)
		local db = buffer.readf32(tree.dist, (b - 1) * 4)
		if da ~= db then
			return da < db
		end
		return a < b
	end)
	local out: { number } = {}
	for k = 1, math.min(NEARBY_COUNT, #order) do
		out[k] = order[k]
	end
	graph.nearby[index] = out
	return out
end

-- The same quads with the links `blocked` reports removed, for pathfinding only: sector lookups (nearby quads) are
-- unchanged. Links are asked about once per pair.
function ArenaGraph.without(graph: Graph, blocked: (a: number, b: number) -> boolean): Graph
	local cut: { [number]: boolean } = {}
	local function isCut(a: number, b: number): boolean
		local lo, hi = math.min(a, b), math.max(a, b)
		local key = lo * 100003 + hi
		local v = cut[key]
		if v == nil then
			v = blocked(lo, hi)
			cut[key] = v
		end
		return v
	end
	local out = table.clone(graph)
	out.nodes = table.create(graph.count)
	out.trees, out.nearby, out.full = {}, {}, graph
	for i, n in graph.nodes do
		local node = table.clone(n)
		node.adjacents = {}
		for _, a in n.adjacents do
			if not isCut(i, a) then
				table.insert(node.adjacents, a)
			end
		end
		out.nodes[i] = node
	end
	return out
end

-- The graph with floating quads set down: `drop(node)` returns how far the quad hangs above its floor, or nil.
function ArenaGraph.lowered(graph: Graph, drop: (node: Node) -> number?): Graph
	local nodes = table.clone(graph.nodes)
	local moved = false
	for i, n in graph.nodes do
		local d = drop(n)
		if d ~= nil then
			local node = table.clone(n)
			local function down(v: Vec3): Vec3
				return { x = v.x, y = v.y - d, z = v.z }
			end
			node.center, node.lower, node.upper = down(n.center), down(n.lower), down(n.upper)
			node.p = { down(n.p[1]), down(n.p[2]), down(n.p[3]), down(n.p[4]) }
			node.minH, node.maxH = n.minH - d, n.maxH - d
			nodes[i] = node
			moved = true
		end
	end
	if not moved then
		return graph
	end
	local out = table.clone(graph)
	out.nodes, out.trees, out.nearby = nodes, {}, {}
	return out
end

-- The graph with the centres `move(node)` returns (the arena AI aims at centres; quads and links are unchanged).
function ArenaGraph.recentred(graph: Graph, move: (node: Node) -> Vec3): Graph
	local out = table.clone(graph)
	out.nodes, out.trees, out.nearby = table.create(graph.count), {}, {}
	for i, n in graph.nodes do
		local node = table.clone(n)
		node.center = move(n)
		out.nodes[i] = node
	end
	return out
end

-- True when the quads are linked in the mesh but not in this graph (ArenaGraph.without).
function ArenaGraph.isCut(graph: Graph, a: number, b: number): boolean
	local full = graph.full
	return full ~= nil
		and table.find(full.nodes[a].adjacents, b) ~= nil
		and table.find(graph.nodes[a].adjacents, b) == nil
end

-- The graph with each link's length multiplied by `factor(a, b)` (>= 1), so paths go round a costly link where they
-- can without losing it. Links are asked about once per pair, when a path first looks at them.
function ArenaGraph.weighted(graph: Graph, factor: (a: number, b: number) -> number): Graph
	local known: { [number]: number } = {}
	local out = table.clone(graph)
	out.trees, out.nearby, out.full = {}, {}, graph.full or graph
	out.weight = function(a: number, b: number): number
		local lo, hi = math.min(a, b), math.max(a, b)
		local key = lo * 100003 + hi
		local v = known[key]
		if v == nil then
			v = factor(lo, hi)
			known[key] = v
		end
		return v
	end
	return out
end

-- Straight-line check used by tests: every quad is connected to its neighbours symmetrically.
function ArenaGraph.isSymmetric(graph: Graph): boolean
	for i, n in graph.nodes do
		for _, a in n.adjacents do
			local found = false
			for _, back in graph.nodes[a].adjacents do
				if back == i then
					found = true
					break
				end
			end
			if not found then
				return false
			end
		end
	end
	return true
end

return ArenaGraph
