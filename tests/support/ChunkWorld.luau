-- tests/support/ChunkWorld.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Raycasts against a track's real collision chunks (two-sided triangles, spatial hash). Test support only.
-- The chassis meets walls as Studio's Blockcast and part overlap do: the whole oriented box against the steep
-- triangles themselves, so a fence end beside the kart and a rail beside its lower half stop it (a centre-point
-- wall model let karts through both, and passed an arena whose bots wedged in Studio).
-- Chunks of race-mode-gated objects (`modeCond`) count only in their mode, as GreyboxKartServer.applyModeGates does.

local Math3D = require("../../src/shared/sim/Math3D")
local SurfaceMaterials = require("../../src/shared/track/SurfaceMaterials")
local TrackObjectWorld = require("../../src/shared/sim/TrackObjectWorld")
local Units = require("../../src/shared/Units")

type Vec3 = Math3D.Vec3
type Tri = { a: Vec3, b: Vec3, c: Vec3, material: string }
-- a steep triangle: unit normal and bounding box
type Wall = { a: Vec3, b: Vec3, c: Vec3, n: Vec3, lo: Vec3, hi: Vec3, material: string }

local CELL = 6.0
local SWEEP_BISECTIONS = 7

local ChunkWorld = {}

-- Separating-axis test of a triangle against an oriented box (Akenine-Moller).
local function overlaps(w: Wall, center: Vec3, r: Vec3, u: Vec3, f: Vec3, half: Vec3): boolean
	local function toBox(p: Vec3): (number, number, number)
		local x, y, z = p.x - center.x, p.y - center.y, p.z - center.z
		return x * r.x + y * r.y + z * r.z, x * u.x + y * u.y + z * u.z, x * f.x + y * f.y + z * f.z
	end
	local ax, ay, az = toBox(w.a)
	local bx, by, bz = toBox(w.b)
	local cx, cy, cz = toBox(w.c)
	local hx, hy, hz = half.x, half.y, half.z
	if
		math.min(ax, bx, cx) > hx
		or math.max(ax, bx, cx) < -hx
		or math.min(ay, by, cy) > hy
		or math.max(ay, by, cy) < -hy
		or math.min(az, bz, cz) > hz
		or math.max(az, bz, cz) < -hz
	then
		return false
	end
	local function separated(x: number, y: number, z: number): boolean
		local pa, pb, pc = x * ax + y * ay + z * az, x * bx + y * by + z * bz, x * cx + y * cy + z * cz
		local reach = hx * math.abs(x) + hy * math.abs(y) + hz * math.abs(z)
		return math.min(pa, pb, pc) > reach or math.max(pa, pb, pc) < -reach
	end
	for _, e in { { bx - ax, by - ay, bz - az }, { cx - bx, cy - by, cz - bz }, { ax - cx, ay - cy, az - cz } } do
		if separated(0, -e[3], e[2]) or separated(e[3], 0, -e[1]) or separated(-e[2], e[1], 0) then
			return false
		end
	end
	local ex, ey, ez = bx - ax, by - ay, bz - az
	local gx, gy, gz = cx - ax, cy - ay, cz - az
	return not separated(ey * gz - ez * gy, ez * gx - ex * gz, ex * gy - ey * gx)
end

function ChunkWorld.new(chunks: { any }, raceType: string): any
	local grid: { [number]: { Tri } } = {}
	local walls: { [number]: { Wall } } = {}
	local s = Units.STUDS_PER_METER
	local function bucket<T>(into: { [number]: { T } }, item: T, lo: Vec3, hi: Vec3)
		for ix = math.floor(lo.x / CELL), math.floor(hi.x / CELL) do
			for iz = math.floor(lo.z / CELL), math.floor(hi.z / CELL) do
				local key = ix * 100003 + iz
				if into[key] == nil then
					into[key] = {}
				end
				table.insert(into[key], item)
			end
		end
	end
	for _, chunk in chunks do
		if not TrackObjectWorld.evalCondition(chunk.modeCond, false, raceType) then
			continue
		end
		if SurfaceMaterials.get(chunk.material).ignore then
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
			local lo = {
				x = math.min(p[1].x, p[2].x, p[3].x),
				y = math.min(p[1].y, p[2].y, p[3].y),
				z = math.min(p[1].z, p[2].z, p[3].z),
			}
			local hi = {
				x = math.max(p[1].x, p[2].x, p[3].x),
				y = math.max(p[1].y, p[2].y, p[3].y),
				z = math.max(p[1].z, p[2].z, p[3].z),
			}
			bucket(grid, { a = p[1], b = p[2], c = p[3], material = chunk.material }, lo, hi)
			local normal = Math3D.cross(Math3D.sub(p[2], p[1]), Math3D.sub(p[3], p[1]))
			local len = Math3D.len(normal)
			if len > 1e-9 and math.abs(normal.y) / len < 0.5 then
				local wall: Wall = {
					a = p[1],
					b = p[2],
					c = p[3],
					n = Math3D.scale(normal, 1 / len),
					lo = lo,
					hi = hi,
					material = chunk.material,
				}
				bucket(walls, wall, lo, hi)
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

	-- Walls whose boxes meet the space the chassis covers between `a` and `b`.
	local function around(a: Vec3, b: Vec3, radius: number): { Wall }
		local x0, x1 = math.min(a.x, b.x) - radius, math.max(a.x, b.x) + radius
		local y0, y1 = math.min(a.y, b.y) - radius, math.max(a.y, b.y) + radius
		local z0, z1 = math.min(a.z, b.z) - radius, math.max(a.z, b.z) + radius
		local out: { Wall } = {}
		local seen: { [Wall]: boolean } = {}
		for ix = math.floor(x0 / CELL), math.floor(x1 / CELL) do
			for iz = math.floor(z0 / CELL), math.floor(z1 / CELL) do
				for _, w in walls[ix * 100003 + iz] or {} do
					if
						w.hi.x >= x0
						and w.lo.x <= x1
						and w.hi.y >= y0
						and w.lo.y <= y1
						and w.hi.z >= z0
						and w.lo.z <= z1
						and not seen[w]
					then
						seen[w] = true
						table.insert(out, w)
					end
				end
			end
		end
		return out
	end

	local function overlapping(center: Vec3, rot: Math3D.Quat, half: Vec3): boolean
		local r, u, f = Math3D.quatBasis(rot)
		for _, w in around(center, center, Math3D.len(half)) do
			if overlaps(w, center, r, u, f, half) then
				return true
			end
		end
		return false
	end

	local function blockcast(center: Vec3, rot: Math3D.Quat, half: Vec3, delta: Vec3): any
		local r, u, f = Math3D.quatBasis(rot)
		local finish = Math3D.add(center, delta)
		local best: any = nil
		for _, w in around(center, finish, Math3D.len(half)) do
			if not overlaps(w, finish, r, u, f, half) then
				continue
			end
			local n = w.n
			if Math3D.dot(Math3D.sub(center, w.a), n) < 0 then
				n = Math3D.scale(n, -1)
			end
			local into = Math3D.dot(delta, n)
			if into >= -1e-9 then
				continue
			end
			-- like Blockcast, a surface the box already overlaps is not reported
			if overlaps(w, center, r, u, f, half) then
				continue
			end
			local free, hit = 0.0, 1.0
			for _ = 1, SWEEP_BISECTIONS do
				local mid = (free + hit) / 2
				if overlaps(w, Math3D.add(center, Math3D.scale(delta, mid)), r, u, f, half) then
					hit = mid
				else
					free = mid
				end
			end
			if best == nil or free < best.fraction then
				local at = Math3D.add(center, Math3D.scale(delta, free))
				local reach = half.x * math.abs(Math3D.dot(r, n))
					+ half.y * math.abs(Math3D.dot(u, n))
					+ half.z * math.abs(Math3D.dot(f, n))
				best = {
					fraction = free,
					point = Math3D.sub(at, Math3D.scale(n, reach)),
					normal = n,
					materialName = w.material,
				}
			end
		end
		return best
	end

	return {
		raycast = raycast,
		checkChassisOverlap = overlapping,
		-- RobloxWorldQuery.sweepChassis: when the box already overlaps, a shrunk core is cast, then a centre ray
		sweepChassis = function(center: Vec3, rot: Math3D.Quat, half: Vec3, delta: Vec3): any
			local hit = blockcast(center, rot, half, delta)
			local length = Math3D.len(delta)
			if hit ~= nil or length < 1e-6 or not overlapping(center, rot, half) then
				return hit
			end
			local dir = Math3D.scale(delta, 1 / length)
			local r, u, f = Math3D.quatBasis(rot)
			local along = math.abs(Math3D.dot(dir, r)) * half.x
				+ math.abs(Math3D.dot(dir, u)) * half.y
				+ math.abs(Math3D.dot(dir, f)) * half.z
			local margin = along * (1 - 0.45)
			local core = blockcast(center, rot, Math3D.scale(half, 0.45), Math3D.scale(dir, margin + length))
			if core ~= nil and Math3D.dot(core.normal, dir) < -1e-4 then
				core.fraction = math.clamp((core.fraction * (margin + length) - margin) / length, 0, 1)
				return core
			end
			local ray = raycast(Math3D.sub(center, Math3D.scale(dir, along)), dir, 2 * along + length)
			if ray ~= nil and Math3D.dot(ray.normal, dir) < -1e-4 then
				return { fraction = 0, point = ray.point, normal = ray.normal, materialName = ray.materialName }
			end
			return nil
		end,
	}
end

return table.freeze(ChunkWorld)
