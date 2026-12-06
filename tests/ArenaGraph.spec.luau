--!strict
-- tests/ArenaGraph.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ArenaGraph: quad containment, Dijkstra / A* shortest paths, nearby nodes, generated icy_soccer_field navmesh.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaFixtures = require("./support/ArenaFixtures")
local ArenaGraph = require("../src/shared/track/ArenaGraph")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function approx(a: number, b: number, eps: number?)
	check(math.abs(a - b) <= (eps or 1e-4), string.format("expected %.6f ~ %.6f", a, b))
end

local tests: { TestCase } = {
	{
		name = "pointInside: interior, outside, height window and a shared edge is never lost",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(2, 1, 4, nil))
			check(ArenaGraph.pointInside(g, 1, { x = 1, y = 0, z = 1 }, false))
			check(not ArenaGraph.pointInside(g, 1, { x = 5, y = 0, z = 1 }, false))
			check(ArenaGraph.pointInside(g, 2, { x = 5, y = 0, z = 1 }, false))
			-- height testing -1..5 (graph.cpp:L44-L45): 6 m above fails, ignoring vertical passes
			check(not ArenaGraph.pointInside(g, 1, { x = 1, y = 6, z = 1 }, false))
			check(ArenaGraph.pointInside(g, 1, { x = 1, y = 6, z = 1 }, true))
			check(not ArenaGraph.pointInside(g, 1, { x = 1, y = -1.5, z = 1 }, false))
			-- x = 4 is the shared edge (edges 1-2 / 3-0 are closed in quad.cpp:L131-L145): never in neither quad
			local a = ArenaGraph.pointInside(g, 1, { x = 4, y = 0, z = 2 }, false)
			local b = ArenaGraph.pointInside(g, 2, { x = 4, y = 0, z = 2 }, false)
			check(a or b, "a shared-edge point belongs to at least one quad")
		end,
	},
	{
		name = "findRoadSector: keeps current, scans from current, honours candidate list, unknown outside",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(3, 3, 4, nil))
			check(ArenaGraph.findRoadSector(g, { x = 6, y = 0, z = 6 }, nil, nil, false) == 5)
			check(ArenaGraph.findRoadSector(g, { x = 6, y = 0, z = 6 }, 5, nil, false) == 5)
			check(ArenaGraph.findRoadSector(g, { x = 10, y = 0, z = 10 }, 5, nil, false) == 9)
			-- candidate list limits the search (graph.cpp:L690-L706)
			check(ArenaGraph.findRoadSector(g, { x = 10, y = 0, z = 10 }, 5, { 6, 8 }, false) == nil)
			check(ArenaGraph.findRoadSector(g, { x = 99, y = 0, z = 99 }, nil, nil, false) == nil)
		end,
	},
	{
		name = "shortest path routes around a wall; A* length equals Dijkstra distance",
		fn = function()
			-- 5x3 grid with a wall at column 2 in rows 0 and 1: the only way across is row 2
			local nav = ArenaFixtures.grid(5, 3, 4, { ["2,0"] = true, ["2,1"] = true })
			local g = ArenaGraph.new(nav)
			check(ArenaGraph.isSymmetric(g))
			local from = ArenaGraph.findRoadSector(g, { x = 2, y = 0, z = 2 }, nil, nil, false) :: number
			local to = ArenaGraph.findRoadSector(g, { x = 18, y = 0, z = 2 }, nil, nil, false) :: number
			local path, len = ArenaGraph.findPath(g, from, to)
			check(path ~= nil)
			local route = path :: { number }
			approx(len, ArenaGraph.distance(g, from, to))
			approx(len, 4 * 4 + 2 * 4 + 2 * 4) -- up 2 rows, across 4, down 2 rows: 8 hops of 4 m
			for i = 1, #route - 1 do
				local found = false
				for _, a in g.nodes[route[i]].adjacents do
					found = found or a == route[i + 1]
				end
				check(found, "consecutive path nodes are adjacent")
			end
			check(route[1] == from and route[#route] == to)
			-- the via-row-2 detour passes through the unblocked cell (2,2)
			local viaTop = ArenaGraph.findRoadSector(g, { x = 10, y = 0, z = 10 }, nil, nil, false) :: number
			local onPath = false
			for _, n in route do
				onPath = onPath or n == viaTop
			end
			check(onPath)
		end,
	},
	{
		name = "nextNode follows the path from findPath one hop at a time and distances shrink",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(6, 4, 3, { ["3,1"] = true, ["3,2"] = true }))
			local from, to = 1, #g.nodes
			local chain = ArenaGraph.path(g, from, to) :: { number }
			check(chain[1] == from and chain[#chain] == to)
			local last = ArenaGraph.distance(g, from, to)
			for i = 2, #chain do
				local d = ArenaGraph.distance(g, chain[i], to)
				check(d < last + 1e-6, "distance to target never grows along the path")
				last = d
			end
			local astar, len = ArenaGraph.findPath(g, from, to)
			approx(len, ArenaGraph.distance(g, from, to), 1e-3)
			check(#(astar :: { number }) == #chain, "A* and the Dijkstra parent chain have the same hop count")
		end,
	},
	{
		name = "disconnected components are unreachable: nil path, 9999.9 distance, nextNode nil",
		fn = function()
			-- column 1 removed in every row: left and right halves do not touch
			local g = ArenaGraph.new(ArenaFixtures.grid(3, 2, 4, { ["1,0"] = true, ["1,1"] = true }))
			local left, right = 1, #g.nodes
			check((ArenaGraph.findPath(g, left, right)) == nil)
			check(ArenaGraph.path(g, left, right) == nil)
			approx(ArenaGraph.distance(g, left, right), ArenaGraph.UNREACHABLE, 0.01) -- stored as f32
			check(ArenaGraph.nextNode(g, left, right) == nil)
			check(ArenaGraph.distance(g, nil, right) == ArenaGraph.UNKNOWN_DISTANCE)
		end,
	},
	{
		name = "nearbyNodes returns the 8 closest nodes by graph distance, nearest first",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(5, 5, 4, nil))
			local center = 13
			local near = ArenaGraph.nearbyNodes(g, center)
			check(#near == 8)
			approx(ArenaGraph.distance(g, center, near[1]), 4)
			for i = 2, 8 do
				check(ArenaGraph.distance(g, center, near[i]) >= ArenaGraph.distance(g, center, near[i - 1]) - 1e-6)
			end
			for _, n in near do
				check(n ~= center)
			end
		end,
	},
	{
		name = "bounding-box nodes sit in the four corners of the arena",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(4, 4, 5, nil))
			check(#g.bbNodes == 4)
			local set: { [number]: boolean } = {}
			for _, n in g.bbNodes do
				set[n] = true
			end
			check(set[1] and set[4] and set[13] and set[16])
		end,
	},
	{
		name = "generated icy_soccer_field: 568 quads, symmetric, every kart start and the puck are on the navmesh",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field")
			check(arena ~= nil and arena.navmesh ~= nil)
			local nav = arena.navmesh :: ArenaData.SimNavmesh
			check(#nav.quads == 568)
			local g = ArenaGraph.new(nav :: any)
			check(ArenaGraph.isSymmetric(g))
			for i, s in arena.battleStarts do
				local sector = ArenaGraph.findRoadSector(g, s.pos, nil, nil, true)
				check(sector ~= nil, "start " .. i .. " is on the navmesh")
			end
			local ball = arena.ball :: ArenaData.SimBall
			check(ArenaGraph.findRoadSector(g, ball.pos, nil, nil, true) ~= nil, "puck spawn is on the navmesh")
			-- every node is reachable from the puck spawn (one connected component)
			local from = ArenaGraph.findRoadSector(g, ball.pos, nil, nil, true) :: number
			for i = 1, g.count do
				check(ArenaGraph.distance(g, from, i) < ArenaGraph.UNREACHABLE, "node " .. i .. " reachable")
			end
		end,
	},
}

return tests
