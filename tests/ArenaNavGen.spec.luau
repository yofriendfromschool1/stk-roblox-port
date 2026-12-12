--!strict
-- tests/ArenaNavGen.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local ArenaNavGen = require("../src/shared/track/ArenaNavGen")
local Units = require("../src/shared/Units")

local S = Units.STUDS_PER_METER

-- One quad (two triangles) as a collision chunk, corners in metres.
local function quadChunk(material: string, a: { number }, b: { number }, c: { number }, d: { number })
	local verts = {}
	for _, p in { a, b, c, d } do
		table.insert(verts, p[1] * S)
		table.insert(verts, p[2] * S)
		table.insert(verts, p[3] * S)
	end
	return { material = material, center = { 0, 0, 0 }, verts = verts, tris = { 1, 2, 3, 1, 3, 4 } }
end

local floor = quadChunk("Floor.png", { -15, 0, -15 }, { 15, 0, -15 }, { 15, 0, 15 }, { -15, 0, 15 })

-- A full-width wall along x = 0 with a doorway between z = -3 and z = 3 when `door` is set.
local function walls(door: boolean)
	if not door then
		return { quadChunk("Walls.png", { 0.4, 0, -15 }, { 0.4, 0, 15 }, { 0.4, 3, 15 }, { 0.4, 3, -15 }) }
	end
	return {
		quadChunk("Walls.png", { 0.4, 0, -15 }, { 0.4, 0, -3.5 }, { 0.4, 3, -3.5 }, { 0.4, 3, -15 }),
		quadChunk("Walls.png", { 0.4, 0, 3.5 }, { 0.4, 0, 15 }, { 0.4, 3, 15 }, { 0.4, 3, 3.5 }),
	}
end

local function graphOf(chunks: { any }, seeds: { { number } }): ArenaGraph.Graph
	local nav = assert(ArenaNavGen.generate(chunks, seeds), "no navmesh")
	local data = ArenaData.toSim({
		trackId = "t",
		name = "t",
		kind = "battle",
		isCtf = false,
		maxPlayers = 8,
		battleStarts = {},
		ctfStarts = {},
		flags = {},
		goals = {},
		items = {},
		navmesh = nav,
	} :: any)
	return ArenaGraph.new(data.navmesh :: any)
end

-- Simulation-frame node under (x, z), or nil.
local function nodeAt(graph: ArenaGraph.Graph, x: number, z: number): number?
	return ArenaGraph.findRoadSector(graph, { x = x, y = 0.2, z = z }, nil, nil, false)
end

return {
	{
		name = "open floor becomes a connected graph whose quads contain their own centres",
		fn = function()
			local graph = graphOf({ floor }, { { -9 * S, 1 * S, 0 } })
			assert(graph.count > 40, "node count " .. graph.count)
			for i, node in graph.nodes do
				assert(ArenaGraph.pointInside(graph, i, node.center, false), "quad winding")
			end
			local a = assert(nodeAt(graph, -9, 9), "near corner")
			local b = assert(nodeAt(graph, 9, -9), "far corner")
			assert(ArenaGraph.distance(graph, a, b) < ArenaGraph.UNREACHABLE, "corners connect")
		end,
	},
	{
		name = "a wall blocks links and only a doorway connects the two halves",
		fn = function()
			local closed = graphOf({ floor, table.unpack(walls(false)) }, { { -9 * S, 1 * S, 0 } })
			assert(nodeAt(closed, 9, 0) == nil, "nothing past a solid wall is reachable")
			local open = graphOf({ floor, table.unpack(walls(true)) }, { { -9 * S, 1 * S, 0 } })
			local a = assert(nodeAt(open, -9, 9), "left side")
			local b = assert(nodeAt(open, 9, 9), "right side")
			-- The route detours through the doorway, so it is much longer than the straight 18 m.
			assert(ArenaGraph.distance(open, a, b) > 20, "went through the doorway")
			assert(ArenaGraph.distance(open, a, b) < ArenaGraph.UNREACHABLE, "halves connect")
		end,
	},
	{
		name = "scenery far outside the starts and items does not coarsen the graph",
		fn = function()
			-- One plane out to 600 m, like an add-on's outer terrain; the arena is the few metres around the seeds.
			local land = quadChunk("Land.png", { -300, 0, -300 }, { 300, 0, -300 }, { 300, 0, 300 }, { -300, 0, 300 })
			local seeds = { { -9 * S, 1 * S, 0 }, { 9 * S, 1 * S, 0 } }
			local graph = graphOf({ land }, seeds)
			local reach = 9 + ArenaNavGen.PLAY_MARGIN
			for _, node in graph.nodes do
				assert(math.abs(node.center.x) <= reach + 1e-6, "node outside the play area: " .. node.center.x)
			end
			assert(nodeAt(graph, 0, 0) ~= nil and graph.count < ArenaNavGen.MAX_NODES, "fine cells, " .. graph.count)
		end,
	},
	{
		name = "no node lies under a ceiling too low for a kart",
		fn = function()
			-- The underside of a ramp's low end, 0.8 m over the floor on the +x side.
			local roof = quadChunk("Ramp.png", { 3, 0.8, -15 }, { 15, 0.8, -15 }, { 15, 0.8, 15 }, { 3, 0.8, 15 })
			local graph = graphOf({ floor, roof }, { { -9 * S, 1 * S, 0 } })
			assert(nodeAt(graph, -9, 0) ~= nil, "open floor")
			assert(nodeAt(graph, 9, 0) == nil, "under the ramp")
		end,
	},
	{
		name = "a point high above the floor is on no quad",
		fn = function()
			local graph = graphOf({ floor }, { { -9 * S, 1 * S, 0 } })
			local function quadAtHeight(y: number): number?
				return ArenaGraph.findRoadSector(graph, { x = -9, y = y, z = 0 }, nil, nil, false)
			end
			assert(quadAtHeight(1.0) ~= nil, "an item resting on the floor")
			assert(quadAtHeight(4.0) == nil, "an item on something above it")
		end,
	},
	{
		name = "no floor under the seeds yields no navmesh",
		fn = function()
			assert(ArenaNavGen.generate({}, { { 0, 0, 0 } }) == nil, "nothing to stand on")
		end,
	},
}
