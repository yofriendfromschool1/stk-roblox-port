--!strict
-- tests/ArenaMinimap.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Arena / soccer mini map: the navmesh outline (not a driveline V), goal nodes red / blue, square map bounds.

local ArenaMinimap = require("../src/shared/hud/ArenaMinimap")
local RaceHudMath = require("../src/shared/hud/RaceHudMath")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

-- A 2 x 4 grid of 10 m quads: x in [-10, 10], z in [-20, 20] (a miniature soccer field, 20 x 40 m).
local function fieldNavmesh(): ArenaMinimap.Navmesh
	local vertices: { ArenaMinimap.Vec3 } = {}
	for row = 0, 4 do
		for col = 0, 2 do
			table.insert(vertices, { x = -10 + col * 10, y = 0, z = -20 + row * 10 })
		end
	end
	local quads: { { number } } = {}
	for row = 0, 3 do
		for col = 0, 1 do
			local a = row * 3 + col + 1
			table.insert(quads, { a, a + 1, a + 4, a + 3 })
		end
	end
	return { vertices = vertices, quads = quads }
end

local function area(rects: { ArenaMinimap.Rect }, kind: string?): number
	local total = 0
	for _, r in rects do
		if kind == nil or r.kind == kind then
			total += (r.x1 - r.x0) * (r.z1 - r.z0)
		end
	end
	return total
end

local tests: { TestCase } = {
	{
		name = "bounds are the square span of the longer navmesh side, aligned to the shorter side's origin",
		fn = function()
			local b = ArenaMinimap.bounds(fieldNavmesh())
			check(b.minX == -10 and b.maxX == 10 and b.minZ == -20 and b.maxZ == 20, "min/max")
			check(b.range == 40, "range is the longer side")
		end,
	},
	{
		name = "the rasterised floor covers the field and stays inside its outline",
		fn = function()
			local built = ArenaMinimap.build(fieldNavmesh(), {}, 40)
			-- a V of line segments has no area; the navmesh fill must cover the whole 20 x 40 m field
			local fieldArea = 20 * 40
			check(math.abs(area(built.rects) - fieldArea) < fieldArea * 0.02, "area " .. area(built.rects))
			for _, r in built.rects do
				check(r.x0 >= -10 - 1e-6 and r.x1 <= 10 + 1e-6, "x inside the field")
				check(r.z0 >= -20 - 1e-6 and r.z1 <= 20 + 1e-6, "z inside the field")
				check(r.x1 > r.x0 and r.z1 > r.z0, "positive size")
			end
		end,
	},
	{
		name = "cells merge into few rectangles",
		fn = function()
			local built = ArenaMinimap.build(fieldNavmesh(), {}, 40)
			check(#built.rects == 1, "a plain rectangle collapses to one rect, got " .. #built.rects)
		end,
	},
	{
		name = "goal lines mark the quads under them: first goal blue, the other red",
		fn = function()
			-- goals across the short ends, 1 m inside the field (like icy: z = -64.5 / +64.5 on a 160 m field)
			local goals: { ArenaMinimap.Goal } = {
				{ p1 = { x = 5, y = 0, z = 19 }, p2 = { x = -5, y = 0, z = 19 }, firstGoal = true },
				{ p1 = { x = -5, y = 0, z = -19 }, p2 = { x = 5, y = 0, z = -19 }, firstGoal = false },
			}
			local kinds = ArenaMinimap.goalKinds(fieldNavmesh(), goals)
			local blue, red = 0, 0
			for _, k in kinds do
				if k == "blue" then
					blue += 1
				else
					red += 1
				end
			end
			-- each goal line crosses the 2 end quads of its row
			check(blue == 2 and red == 2, string.format("blue %d red %d", blue, red))
			local built = ArenaMinimap.build(fieldNavmesh(), goals, 40)
			check(
				math.abs(area(built.rects, "blue") - 20 * 10) < 20 * 10 * 0.1,
				"blue area " .. area(built.rects, "blue")
			)
			check(math.abs(area(built.rects, "red") - 20 * 10) < 20 * 10 * 0.1, "red area " .. area(built.rects, "red"))
		end,
	},
	{
		name = "projection puts the field's near corner at the map origin and keeps it inside the map",
		fn = function()
			local built = ArenaMinimap.build(fieldNavmesh(), {}, 40)
			local size = 160
			local x0, y0 = RaceHudMath.projectToMinimap(-10, -20, built.bounds, size, size, false)
			check(math.abs(x0) < 1e-6 and math.abs(y0 - size) < 1e-6, "near corner")
			local x1, y1 = RaceHudMath.projectToMinimap(10, 20, built.bounds, size, size, false)
			check(x1 <= size + 1e-6 and y1 >= -1e-6, "far corner inside the map")
			-- the shorter side is half the map wide (20 m of 40 m), aligned to the left
			check(math.abs(x1 - size / 2) < 1e-6, "short side spans half the map")
		end,
	},
	{
		name = "the real icy field produces a bounded set of rectangles",
		fn = function()
			local ArenaData = require("../src/shared/track/ArenaData")
			local arena = ArenaData.get("icy_soccer_field")
			check(arena ~= nil and arena.navmesh ~= nil, "icy arena data")
			local data = arena :: any
			local built = ArenaMinimap.build(data.navmesh, data.goals)
			check(#built.rects > 20 and #built.rects < 1200, "rect count " .. #built.rects)
			check(area(built.rects, "blue") > 0 and area(built.rects, "red") > 0, "both goals found")
			-- navmesh.xml bounds: x -46.01..45.99, z -79.25..79.32 (stk-assets icy_soccer_field)
			check(math.abs(built.bounds.range - 158.57) < 0.5, "range " .. built.bounds.range)
		end,
	},
}

return tests
