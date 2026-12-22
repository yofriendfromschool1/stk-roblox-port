-- tests/support/ChunkWorld.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Raycasts against a track's real collision chunks (two-sided triangles, spatial hash). Test support only.
-- Chunks of race-mode-gated objects (`modeCond`) count only in their mode, as GreyboxKartServer.applyModeGates does.

local Math3D = require("../../src/shared/sim/Math3D")
local NavWorld = require("./NavWorld")
local SurfaceMaterials = require("../../src/shared/track/SurfaceMaterials")
local TrackObjectWorld = require("../../src/shared/sim/TrackObjectWorld")
local Units = require("../../src/shared/Units")

type Vec3 = Math3D.Vec3
type Tri = { a: Vec3, b: Vec3, c: Vec3, material: string }

local CELL = 6.0

local ChunkWorld = {}

function ChunkWorld.new(chunks: { any }, raceType: string): any
	local grid: { [number]: { Tri } } = {}
	local walls: { [number]: { NavWorld.Wall } } = {}
	local s = Units.STUDS_PER_METER
	for _, chunk in chunks do
		if not TrackObjectWorld.evalCondition(chunk.modeCond, false, raceType) then
			continue
		end
		for t = 1, #chunk.tris, 3 do
			local p: { Vec3 } = {}
			for k = 0, 2 do
				local o = (chunk.tris[t + k] - 1) * 3
				p[k + 1] = {
					x = (chunk.center[1] + chunk.verts[o + 1]) / s,
					y = (chunk.center[2] + chunk.verts[o + 2]) / s,
					z = -(chunk.center[3] + chunk.verts[o + 3]) / s,
				}
			end
			local tri: Tri = { a = p[1], b = p[2], c = p[3], material = chunk.material }
			if SurfaceMaterials.get(chunk.material).ignore then
				continue
			end
			-- steep faces become wall segments: the pair of corners farthest apart in plan view
			local normal = Math3D.cross(Math3D.sub(p[2], p[1]), Math3D.sub(p[3], p[1]))
			local len = Math3D.len(normal)
			local low, high = math.min(p[1].y, p[2].y, p[3].y), math.max(p[1].y, p[2].y, p[3].y)
			if len > 1e-9 and math.abs(normal.y) / len < 0.5 and high - low >= 0.3 then
				local a, b, far = p[1], p[2], 0.0
				for i = 1, 3 do
					for j = i + 1, 3 do
						local d = (p[i].x - p[j].x) ^ 2 + (p[i].z - p[j].z) ^ 2
						if d > far then
							a, b, far = p[i], p[j], d
						end
					end
				end
				local flat = math.sqrt(normal.x * normal.x + normal.z * normal.z)
				if far > 0.01 then
					-- the corners as (distance along a->b, height): a sloped face is only tall across its whole length
					local corners: { { number } } = {}
					for i = 1, 3 do
						local along = ((p[i].x - a.x) * (b.x - a.x) + (p[i].z - a.z) * (b.z - a.z)) / far
						corners[i] = { along, p[i].y }
					end
					local function span(at: number): (number, number)
						local bottom, top = math.huge, -math.huge
						for i = 1, 3 do
							local u, v = corners[i], corners[i % 3 + 1]
							local from, to = math.min(u[1], v[1]), math.max(u[1], v[1])
							if at >= from - 1e-6 and at <= to + 1e-6 then
								if to - from < 1e-6 then
									bottom, top = math.min(bottom, u[2], v[2]), math.max(top, u[2], v[2])
								else
									local y = u[2] + (v[2] - u[2]) * (at - u[1]) / (v[1] - u[1])
									bottom, top = math.min(bottom, y), math.max(top, y)
								end
							end
						end
						return bottom, top
					end
					NavWorld.addWall(walls, {
						span = span,
						a = a,
						b = b,
						nx = normal.x / flat,
						nz = normal.z / flat,
						minY = low + 0.1,
						maxY = high + 0.1,
						twoSided = true,
					})
				end
			end
			for ix = math.floor(math.min(p[1].x, p[2].x, p[3].x) / CELL), math.floor(math.max(p[1].x, p[2].x, p[3].x) / CELL) do
				for iz = math.floor(math.min(p[1].z, p[2].z, p[3].z) / CELL), math.floor(math.max(p[1].z, p[2].z, p[3].z) / CELL) do
					local key = ix * 100003 + iz
					if grid[key] == nil then
						grid[key] = {}
					end
					table.insert(grid[key], tri)
				end
			end
		end
	end
	local function raycast(origin: Vec3, dir: Vec3, length: number): any
		local best, bestTri = length, nil
		local ex, ez = origin.x + dir.x * math.min(length, 60), origin.z + dir.z * math.min(length, 60)
		for ix = math.floor(math.min(origin.x, ex) / CELL), math.floor(math.max(origin.x, ex) / CELL) do
			for iz = math.floor(math.min(origin.z, ez) / CELL), math.floor(math.max(origin.z, ez) / CELL) do
				for _, tri in grid[ix * 100003 + iz] or {} do
					local e1, e2 = Math3D.sub(tri.b, tri.a), Math3D.sub(tri.c, tri.a)
					local h = Math3D.cross(dir, e2)
					local det = Math3D.dot(e1, h)
					if math.abs(det) < 1e-9 then
						continue
					end
					local sv = Math3D.sub(origin, tri.a)
					local u = Math3D.dot(sv, h) / det
					if u < 0 or u > 1 then
						continue
					end
					local q = Math3D.cross(sv, e1)
					local v = Math3D.dot(dir, q) / det
					if v < 0 or u + v > 1 then
						continue
					end
					local d = Math3D.dot(e2, q) / det
					if d >= 0 and d <= best then
						best, bestTri = d, tri
					end
				end
			end
		end
		if bestTri == nil then
			return nil
		end
		local tri = bestTri :: Tri
		local n = Math3D.cross(Math3D.sub(tri.b, tri.a), Math3D.sub(tri.c, tri.a))
		n = Math3D.scale(n, 1 / math.max(1e-9, Math3D.len(n)))
		if Math3D.dot(n, dir) > 0 then
			n = Math3D.scale(n, -1)
		end
		return {
			distance = best,
			point = Math3D.add(origin, Math3D.scale(dir, best)),
			normal = n,
			materialName = tri.material,
		}
	end
	return NavWorld.walled(raycast, walls)
end

return table.freeze(ChunkWorld)
