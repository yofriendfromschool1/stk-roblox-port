--!strict
-- tests/support/VividVacuum.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The vivid-vacuum soccer add-on's arena data (tests/fixtures/VividVacuumArena.json, as exported by
-- tools/stk2rbx/arena_emit_data.build_arena_data) and a heightfield floor under it, so AI matches run on its real
-- navmesh without the 150k-triangle collision mesh.

local ArenaData = require("../../src/shared/track/ArenaData")
local KartSolver = require("../../src/shared/sim/KartSolver")
local Math3D = require("../../src/shared/sim/Math3D")
local fs = require("@lune/fs")
local serde = require("@lune/serde")

local VividVacuum = {}

VividVacuum.TRACK_ID = "vivid-vacuum-spec"

local raw: any = serde.decode("json", fs.readFile("tests/fixtures/VividVacuumArena.json"))
raw.trackId = VividVacuum.TRACK_ID

-- The arena as the add-on loader registers it (long quads regridded).
function VividVacuum.arena(): ArenaData.SimArena
	ArenaData.registerDynamic(VividVacuum.TRACK_ID, raw)
	return ArenaData.get(VividVacuum.TRACK_ID) :: ArenaData.SimArena
end

-- The same arena with the author's navmesh exactly as shipped (what live matches used before the regrid).
function VividVacuum.arenaWithUpstreamNavmesh(): ArenaData.SimArena
	return ArenaData.toSim(raw, false)
end

function VividVacuum.release()
	ArenaData.unregisterDynamic(VividVacuum.TRACK_ID)
end

local function inQuad(p: { Math3D.Vec3 }, x: number, z: number): boolean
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

local X0, X1, Z0, Z1, STEP = -96, 96, -20, 20, 1.0
local COLS, ROWS = math.floor((X1 - X0) / STEP) + 1, math.floor((Z1 - Z0) / STEP) + 1

-- Floor height on a 1 m lattice from the upstream navmesh quads (their corner heights are the road surface), holes and
-- the margin filled from the nearest lattice point.
local function buildHeights(): { number }
	local nav = VividVacuum.arenaWithUpstreamNavmesh().navmesh :: any
	local polys: { { Math3D.Vec3 } } = {}
	for _, q in nav.quads do
		table.insert(polys, { nav.vertices[q[1]], nav.vertices[q[2]], nav.vertices[q[3]], nav.vertices[q[4]] })
	end
	local h: { number } = table.create(COLS * ROWS, math.huge)
	for r = 0, ROWS - 1 do
		for c = 0, COLS - 1 do
			local x, z = X0 + c * STEP, Z0 + r * STEP
			for _, p in polys do
				if inQuad(p, x, z) then
					-- plane through p1, p2, p4 (the strips are flat across their width): lerp along the long edge
					local function bary(a: Math3D.Vec3, b: Math3D.Vec3, d: Math3D.Vec3): number?
						local den = (b.z - d.z) * (a.x - d.x) + (d.x - b.x) * (a.z - d.z)
						if math.abs(den) < 1e-12 then
							return nil
						end
						local l1 = ((b.z - d.z) * (x - d.x) + (d.x - b.x) * (z - d.z)) / den
						local l2 = ((d.z - a.z) * (x - d.x) + (a.x - d.x) * (z - d.z)) / den
						local l3 = 1 - l1 - l2
						if l1 >= -1e-6 and l2 >= -1e-6 and l3 >= -1e-6 then
							return l1 * a.y + l2 * b.y + l3 * d.y
						end
						return nil
					end
					local y = bary(p[1], p[2], p[3]) or bary(p[1], p[3], p[4])
					if y ~= nil then
						h[r * COLS + c + 1] = y
						break
					end
				end
			end
		end
	end
	-- dilate into the empty lattice points until everything has a height
	for _ = 1, 40 do
		local filled = 0
		local nextH = table.clone(h)
		for r = 0, ROWS - 1 do
			for c = 0, COLS - 1 do
				if h[r * COLS + c + 1] == math.huge then
					local sum, n = 0, 0
					for _, d in { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } } do
						local rr, cc = r + d[2], c + d[1]
						if rr >= 0 and rr < ROWS and cc >= 0 and cc < COLS then
							local v = h[rr * COLS + cc + 1]
							if v ~= math.huge then
								sum += v
								n += 1
							end
						end
					end
					if n > 0 then
						nextH[r * COLS + c + 1] = sum / n
					end
				else
					filled += 1
				end
			end
		end
		h = nextH
		if filled == COLS * ROWS then
			break
		end
	end
	return h
end

local heights: { number }? = nil

function VividVacuum.floorY(x: number, z: number): number
	if heights == nil then
		heights = buildHeights()
	end
	local hs = heights :: { number }
	local fx = math.clamp((x - X0) / STEP, 0, COLS - 1.001)
	local fz = math.clamp((z - Z0) / STEP, 0, ROWS - 1.001)
	local c, r = math.floor(fx), math.floor(fz)
	local tx, tz = fx - c, fz - r
	local function at(cc: number, rr: number): number
		return hs[rr * COLS + cc + 1]
	end
	local a = at(c, r) * (1 - tx) + at(c + 1, r) * tx
	local b = at(c, r + 1) * (1 - tx) + at(c + 1, r + 1) * tx
	return a * (1 - tz) + b * tz
end

-- Downward-only ray against the heightfield; horizontal rays (ball probes) see no walls.
VividVacuum.query = {
	raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): any
		if dir.y > -0.2 then
			return nil
		end
		local floor0 = VividVacuum.floorY(origin.x, origin.z)
		if origin.y < floor0 - 0.5 then
			return nil
		end
		local t = (origin.y - floor0) / -dir.y
		local hx, hz = origin.x + dir.x * t, origin.z + dir.z * t
		local hy = VividVacuum.floorY(hx, hz)
		t = (origin.y - hy) / -dir.y
		if t < 0 or t > length then
			return nil
		end
		local dx = (VividVacuum.floorY(hx + 0.5, hz) - VividVacuum.floorY(hx - 0.5, hz)) / 1.0
		local dz = (VividVacuum.floorY(hx, hz + 0.5) - VividVacuum.floorY(hx, hz - 0.5)) / 1.0
		return {
			distance = t,
			point = { x = hx, y = hy, z = hz },
			normal = Math3D.normalize({ x = -dx, y = 1, z = -dz }, { x = 0, y = 1, z = 0 }),
			materialName = "road.jpg",
		}
	end,
} :: KartSolver.WorldQuery

return VividVacuum
