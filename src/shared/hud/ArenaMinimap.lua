--!strict
-- src/shared/hud/ArenaMinimap.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/arena_graph.cpp:L61-L86 (differentNodeColor: goal nodes red / blue),
-- src/tracks/arena_graph.cpp:L301-L341 (ArenaGraph::loadGoalNodes: the nodes under each goal line, first_goal -> blue)
-- and src/tracks/graph.cpp:L505-L595 (makeMiniMap / mapPoint2MiniMap: square map of the longer side, the shorter
-- side aligned to the left / top). STK 1.5 rev 18627.
--
-- Arena, soccer and CTF tracks have no driveline to draw, so their mini map is the navmesh itself. This pure module
-- (zero Roblox API) rasterises the navmesh quads onto a square grid and merges the cells into a short list of
-- axis-aligned rectangles that the HUD draws as plain frames. Unit-tested in tests/ArenaMinimap.spec.luau.

local RaceHudMath = require("./RaceHudMath")

export type Kind = "floor" | "red" | "blue"
export type Vec3 = { x: number, y: number, z: number }
export type Navmesh = { vertices: { Vec3 }, quads: { { number } } }
export type Goal = { p1: Vec3, p2: Vec3, firstGoal: boolean }
-- World-space rectangle (STK metres, x / z), x0 < x1 and z0 < z1.
export type Rect = { x0: number, z0: number, x1: number, z1: number, kind: Kind }
export type Built = { bounds: RaceHudMath.MinimapBounds, rects: { Rect }, cellSize: number }

export type CtfFlagMarker = {
	color: string, -- "red" | "blue"
	status: string, -- "base" | "dropped" | "held"
	carrierId: string?,
	worldX: number,
	worldZ: number,
	mapX: number,
	mapY: number,
	baseMapX: number,
	baseMapY: number,
	showBaseGhost: boolean,
	alpha: number,
	carried: boolean,
}

export type CtfMinimapFlags = {
	red: CtfFlagMarker,
	blue: CtfFlagMarker,
}

local ArenaMinimap = {}

-- Spacing of the samples walked along a goal line to find the navmesh nodes under it.
ArenaMinimap.GOAL_SAMPLE_STEP_M = 0.25
ArenaMinimap.DEFAULT_CELLS = 128

local function inTriangle(
	px: number,
	pz: number,
	ax: number,
	az: number,
	bx: number,
	bz: number,
	cx: number,
	cz: number
): boolean
	local d1 = (px - bx) * (az - bz) - (ax - bx) * (pz - bz)
	local d2 = (px - cx) * (bz - cz) - (bx - cx) * (pz - cz)
	local d3 = (px - ax) * (cz - az) - (cx - ax) * (pz - az)
	local hasNeg = d1 < 0 or d2 < 0 or d3 < 0
	local hasPos = d1 > 0 or d2 > 0 or d3 > 0
	return not (hasNeg and hasPos)
end

-- Quads are convex, so two triangles cover them whatever the winding order.
local function inQuad(nav: Navmesh, quad: { number }, px: number, pz: number): boolean
	local a, b, c, d = nav.vertices[quad[1]], nav.vertices[quad[2]], nav.vertices[quad[3]], nav.vertices[quad[4]]
	return inTriangle(px, pz, a.x, a.z, b.x, b.z, c.x, c.z) or inTriangle(px, pz, a.x, a.z, c.x, c.z, d.x, d.z)
end

function ArenaMinimap.bounds(nav: Navmesh): RaceHudMath.MinimapBounds
	local points: { RaceHudMath.Point2D } = table.create(#nav.vertices)
	for i, v in nav.vertices do
		points[i] = { x = v.x, z = v.z }
	end
	return RaceHudMath.computeMinimapBounds(points)
end

-- Quad index -> "red" | "blue" for every navmesh quad under a goal line (arena_graph.cpp:L321-L326: the first goal
-- is blue, the other red). STK walks the shortest node path between the two goal end points, which for a straight
-- goal line is the set of quads the line passes through.
function ArenaMinimap.goalKinds(nav: Navmesh, goals: { Goal }): { [number]: Kind }
	local kinds: { [number]: Kind } = {}
	for _, goal in goals do
		local kind: Kind = if goal.firstGoal then "blue" else "red"
		local dx, dz = goal.p2.x - goal.p1.x, goal.p2.z - goal.p1.z
		local length = math.sqrt(dx * dx + dz * dz)
		local steps = math.max(1, math.ceil(length / ArenaMinimap.GOAL_SAMPLE_STEP_M))
		for s = 0, steps do
			local t = s / steps
			local px, pz = goal.p1.x + dx * t, goal.p1.z + dz * t
			for qi, quad in nav.quads do
				if inQuad(nav, quad, px, pz) then
					kinds[qi] = kind
				end
			end
		end
	end
	return kinds
end

-- Rasterise the navmesh onto a cells x cells grid over the square map and merge it into rectangles. Goal quads win
-- over plain floor so the goal mouths stay visible.
function ArenaMinimap.build(nav: Navmesh, goals: { Goal }, cells: number?): Built
	local n = math.max(4, math.floor(cells or ArenaMinimap.DEFAULT_CELLS))
	local bounds = ArenaMinimap.bounds(nav)
	local cell = bounds.range / n
	local goalKinds = ArenaMinimap.goalKinds(nav, goals)

	local grid: { { Kind? } } = {}
	for j = 1, n do
		local row: { Kind? } = {}
		grid[j] = row
	end
	for qi, quad in nav.quads do
		local kind: Kind = goalKinds[qi] or "floor"
		local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
		for k = 1, 4 do
			local v = nav.vertices[quad[k]]
			minX, maxX = math.min(minX, v.x), math.max(maxX, v.x)
			minZ, maxZ = math.min(minZ, v.z), math.max(maxZ, v.z)
		end
		local i0 = math.max(1, math.floor((minX - bounds.minX) / cell))
		local i1 = math.min(n, math.ceil((maxX - bounds.minX) / cell) + 1)
		local j0 = math.max(1, math.floor((minZ - bounds.minZ) / cell))
		local j1 = math.min(n, math.ceil((maxZ - bounds.minZ) / cell) + 1)
		for j = j0, j1 do
			local cz = bounds.minZ + (j - 0.5) * cell
			for i = i0, i1 do
				local cx = bounds.minX + (i - 0.5) * cell
				if (kind ~= "floor" or grid[j][i] == nil) and inQuad(nav, quad, cx, cz) then
					grid[j][i] = kind
				end
			end
		end
	end

	-- Row runs, merged with the identical run of the row below (same columns and kind) into one taller rectangle.
	local rects: { Rect } = {}
	local open: { [string]: Rect } = {}
	for j = 1, n do
		local z0 = bounds.minZ + (j - 1) * cell
		local z1 = z0 + cell
		local nextOpen: { [string]: Rect } = {}
		local i = 1
		while i <= n do
			local cellKind: Kind? = grid[j][i]
			if cellKind == nil then
				i += 1
			else
				local runKind: Kind = cellKind
				local start = i
				while i + 1 <= n and grid[j][i + 1] == runKind do
					i += 1
				end
				local key = string.format("%d:%d:%s", start, i, runKind)
				local rect = open[key]
				if rect ~= nil then
					rect.z1 = z1
				else
					rect = {
						x0 = bounds.minX + (start - 1) * cell,
						z0 = z0,
						x1 = bounds.minX + i * cell,
						z1 = z1,
						kind = runKind,
					}
					table.insert(rects, rect)
				end
				nextOpen[key] = rect
				i += 1
			end
		end
		open = nextOpen
	end
	return { bounds = bounds, rects = rects, cellSize = cell }
end

-- Live CTF flag positions & carrier tracking on the minimap (src/states_screens/race_gui.cpp:L596-L645).
function ArenaMinimap.computeCtfFlags(
	arenaSnap: { [string]: any }?,
	localSid: string,
	localPos: { x: number, z: number }?,
	remotePoses: { any }?,
	bounds: RaceHudMath.MinimapBounds,
	mapW: number,
	mapH: number,
	clockSec: number
): CtfMinimapFlags?
	if arenaSnap == nil or arenaSnap.kind ~= "CAPTURE_THE_FLAG" then
		return nil
	end

	local function buildMarker(color: string, f: any): CtfFlagMarker
		local status = if type(f) == "table" and type(f.status) == "string" then f.status else "base"
		local holder = if type(f) == "table" and type(f.holder) == "string" then f.holder else nil
		local posTbl = if type(f) == "table" and type(f.pos) == "table" then f.pos else { 0, 0, 0 }
		local baseTbl = if type(f) == "table" and type(f.base) == "table" then f.base else posTbl

		local wx = tonumber(posTbl[1]) or 0
		local wz = tonumber(posTbl[3]) or 0
		local carried = (status == "held" and holder ~= nil)
		if carried and holder ~= nil then
			if holder == localSid and localPos ~= nil then
				wx, wz = localPos.x, localPos.z
			elseif remotePoses ~= nil then
				for _, rp in remotePoses do
					if rp.id == holder then
						wx, wz = rp.x, rp.z
						break
					end
				end
			end
		end

		local bx = tonumber(baseTbl[1]) or wx
		local bz = tonumber(baseTbl[3]) or wz
		local mapX, mapY = RaceHudMath.projectToMinimap(wx, wz, bounds, mapW, mapH, false)
		local baseMapX, baseMapY = RaceHudMath.projectToMinimap(bx, bz, bounds, mapW, mapH, false)
		local alpha = if status == "dropped" then (0.35 + 0.65 * (0.5 + 0.5 * math.sin(clockSec * 8.0))) else 1.0

		return {
			color = color,
			status = status,
			carrierId = if carried then holder else nil,
			worldX = wx,
			worldZ = wz,
			mapX = mapX,
			mapY = mapY,
			baseMapX = baseMapX,
			baseMapY = baseMapY,
			showBaseGhost = (status ~= "base"),
			alpha = alpha,
			carried = carried,
		}
	end

	return {
		red = buildMarker("red", arenaSnap.red),
		blue = buildMarker("blue", arenaSnap.blue),
	}
end

return ArenaMinimap
