--!strict
-- tests/support/ArenaFixtures.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Small synthetic arenas shared by the arena / soccer / AI specs.

local ArenaGraph = require("../../src/shared/track/ArenaGraph")

local ArenaFixtures = {}

-- A cols x rows grid of `cell`-metre quads on the XZ plane (y = 0), corners in STK order
-- p0=(x0,z0) p1=(x1,z0) p2=(x1,z1) p3=(x0,z1) (quad.cpp:L131-L145 expects exactly this orientation).
-- `blocked["c,r"] = true` removes a cell. Quads are numbered row by row from 1.
function ArenaFixtures.grid(
	cols: number,
	rows: number,
	cell: number,
	blocked: { [string]: boolean }?
): ArenaGraph.SimNavmesh
	local vertices: { { x: number, y: number, z: number } } = {}
	local vIndex: { [string]: number } = {}
	local function vertex(ix: number, iz: number): number
		local key = ix .. "," .. iz
		local existing = vIndex[key]
		if existing ~= nil then
			return existing
		end
		table.insert(vertices, { x = ix * cell, y = 0, z = iz * cell })
		vIndex[key] = #vertices
		return #vertices
	end
	local quads: { { number } } = {}
	local cellToQuad: { [string]: number } = {}
	for r = 0, rows - 1 do
		for c = 0, cols - 1 do
			if not (blocked and blocked[c .. "," .. r]) then
				table.insert(quads, { vertex(c, r), vertex(c + 1, r), vertex(c + 1, r + 1), vertex(c, r + 1) })
				cellToQuad[c .. "," .. r] = #quads
			end
		end
	end
	local adjacents: { { number } } = {}
	for r = 0, rows - 1 do
		for c = 0, cols - 1 do
			local q = cellToQuad[c .. "," .. r]
			if q ~= nil then
				local list: { number } = {}
				for _, d in { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } } do
					local n = cellToQuad[(c + d[1]) .. "," .. (r + d[2])]
					if n ~= nil then
						table.insert(list, n)
					end
				end
				adjacents[q] = list
			end
		end
	end
	return { heightMin = -1, heightMax = 5, vertices = vertices, quads = quads, adjacents = adjacents }
end

function ArenaFixtures.quadAt(_nav: ArenaGraph.SimNavmesh, c: number, r: number, cols: number): number
	-- Valid only for grids without blocked cells.
	return r * cols + c + 1
end

return ArenaFixtures
