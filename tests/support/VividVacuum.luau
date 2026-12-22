--!strict
-- tests/support/VividVacuum.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The vivid-vacuum soccer add-on as it plays in Studio:
--   * tests/fixtures/VividVacuumArena.json: its arena data as exported by tools/stk2rbx/arena_emit_data.build_arena_data
--     (goals, puck, starts, items and the author's sliver navmesh);
--   * tests/fixtures/VividVacuumFloor.txt: the REAL collision surface, one top-down ray per 0.5 m (x -96..96, sim
--     z -16..16) from y = 9 against the add-on's `Surfaces` folder, run-length encoded as `<hex height in dm + 100><count>`
--     (`ff` = no collision under that point: the pits down the middle, the void past the rim). Walls and banks show as
--     the height of whatever the ray hits first, so they are real obstacles here, unlike the old floor-only stand-in.
-- The query below answers the solver's raycast / chassis sweep / overlap against that surface, and `collisionChunks`
-- turns it into the triangle chunks AddonService hands to ArenaNavGen.

local ArenaData = require("../../src/shared/track/ArenaData")
local ArenaNavGen = require("../../src/shared/track/ArenaNavGen")
local KartSolver = require("../../src/shared/sim/KartSolver")
local Math3D = require("../../src/shared/sim/Math3D")
local fs = require("@lune/fs")
local serde = require("@lune/serde")

local VividVacuum = {}

VividVacuum.TRACK_ID = "vivid-vacuum-spec"
VividVacuum.raw = nil :: any

local raw: any = serde.decode("json", fs.readFile("tests/fixtures/VividVacuumArena.json"))
raw.trackId = VividVacuum.TRACK_ID
VividVacuum.raw = raw

-- ===== real collision surface =====

local X0, Z0, STEP = -96.0, -16.0, 0.5
local COLS, ROWS = 385, 65
local VOID = 255

local grid: { number } = table.create(COLS * ROWS, VOID)
do
	local text = fs.readFile("tests/fixtures/VividVacuumFloor.txt")
	local r = 0
	for line in string.gmatch(text, "[^\r\n]+") do
		local c = 0
		for hex, count in string.gmatch(line, "(%x%x)(%d+)") do
			local v = tonumber(hex, 16) :: number
			for _ = 1, tonumber(count) :: number do
				grid[r * COLS + c + 1] = v
				c += 1
			end
		end
		assert(c == COLS, "floor row " .. r .. " has " .. c .. " cells")
		r += 1
	end
	assert(r == ROWS, "floor rows " .. r)
end

-- Void connected to the border of the sampled box is the outside of the arena: the add-on's vertical `clear` walls stand
-- along the rim, and a top-down ray cannot see a vertical face, so those cells act as wall columns. Void ringed by floor
-- (the pits down the middle) stays void: karts fall into it, as in the game.
local WALL_Y = 8.0
local outside: { boolean } = table.create(COLS * ROWS, false)
do
	local queue: { number } = {}
	local function push(ix: number, iz: number)
		local k = iz * COLS + ix + 1
		if ix >= 0 and ix < COLS and iz >= 0 and iz < ROWS and grid[k] == VOID and not outside[k] then
			outside[k] = true
			table.insert(queue, k)
		end
	end
	for ix = 0, COLS - 1 do
		push(ix, 0)
		push(ix, ROWS - 1)
	end
	for iz = 0, ROWS - 1 do
		push(0, iz)
		push(COLS - 1, iz)
	end
	local head = 1
	while head <= #queue do
		local k = queue[head] - 1
		head += 1
		local ix, iz = k % COLS, k // COLS
		push(ix + 1, iz)
		push(ix - 1, iz)
		push(ix, iz + 1)
		push(ix, iz - 1)
	end
end

-- Real floor only (what ArenaNavGen sees).
local function cell(ix: number, iz: number): number?
	if ix < 0 or ix >= COLS or iz < 0 or iz >= ROWS then
		return nil
	end
	local v = grid[iz * COLS + ix + 1]
	if v == VOID then
		return nil
	end
	return (v - 100) * 0.1
end

-- Floor or rim wall (what the solver collides with).
local function solid(ix: number, iz: number): number?
	if ix < 0 or ix >= COLS or iz < 0 or iz >= ROWS then
		return WALL_Y
	end
	local v = grid[iz * COLS + ix + 1]
	if v == VOID then
		return if outside[iz * COLS + ix + 1] then WALL_Y else nil
	end
	return (v - 100) * 0.1
end

-- Collision height under (x, z), nil over a pit or past the rim. Bilinear between four real samples, else the nearest sample
-- when it is within half a cell.
function VividVacuum.heightAt(x: number, z: number): number?
	local fx, fz = (x - X0) / STEP, (z - Z0) / STEP
	local ix, iz = math.floor(fx), math.floor(fz)
	local tx, tz = fx - ix, fz - iz
	local a, b, c, d = solid(ix, iz), solid(ix + 1, iz), solid(ix, iz + 1), solid(ix + 1, iz + 1)
	if a ~= nil and b ~= nil and c ~= nil and d ~= nil then
		-- a wall or step (> 0.8 m between neighbours) is not interpolated: take the nearer sample
		local lo = math.min(a, b, c, d)
		local hi = math.max(a, b, c, d)
		if hi - lo < 0.8 then
			local top = a * (1 - tx) + b * tx
			local bottom = c * (1 - tx) + d * tx
			return top * (1 - tz) + bottom * tz
		end
	end
	return solid(math.floor(fx + 0.5), math.floor(fz + 0.5))
end

-- Height of the nearest real floor (for placing karts and the puck).
function VividVacuum.floorY(x: number, z: number): number
	local h = VividVacuum.heightAt(x, z)
	if h ~= nil then
		return h
	end
	for r = 1, 12 do
		for _, d in { { r, 0 }, { -r, 0 }, { 0, r }, { 0, -r } } do
			local v = VividVacuum.heightAt(x + d[1] * STEP, z + d[2] * STEP)
			if v ~= nil then
				return v
			end
		end
	end
	return 0
end

local function gradient(x: number, z: number, y: number): Math3D.Vec3
	local function h(px: number, pz: number): number
		return VividVacuum.heightAt(px, pz) or y
	end
	-- The gentler of the two sides on each axis: a flat top beside a drop still faces up (a ray cannot hit the side
	-- face of a ledge from above), while a real slope reads the same from both.
	local function gentler(a: number, b: number): number
		return if math.abs(a) < math.abs(b) then a else b
	end
	local dx = gentler((h(x + 0.25, z) - y) / 0.25, (y - h(x - 0.25, z)) / 0.25)
	local dz = gentler((h(x, z + 0.25) - y) / 0.25, (y - h(x, z - 0.25)) / 0.25)
	return Math3D.normalize({ x = -dx, y = 1, z = -dz }, { x = 0, y = 1, z = 0 })
end

-- ===== WorldQuery =====

local function wallNormal(x: number, z: number, y: number, away: Math3D.Vec3): Math3D.Vec3
	local n = gradient(x, z, y)
	local hx, hz = n.x, n.z
	local len = math.sqrt(hx * hx + hz * hz)
	if len < 1e-3 then
		return Math3D.normalize({ x = -away.x, y = 0, z = -away.z }, { x = 0, y = 1, z = 0 })
	end
	return { x = hx / len, y = 0, z = hz / len }
end

local function raycast(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): KartSolver.RayHit?
	if dir.y < -0.7 then
		-- (near) vertical: exact column lookup
		local h = VividVacuum.heightAt(origin.x, origin.z)
		if h == nil or origin.y < h - 0.3 then
			return nil
		end
		local t = (origin.y - h) / -dir.y
		if t > length then
			return nil
		end
		return {
			distance = t,
			point = { x = origin.x + dir.x * t, y = h, z = origin.z + dir.z * t },
			normal = gradient(origin.x, origin.z, h),
			materialName = "road.jpg",
		}
	end
	local step = 0.1
	local dist = 0.0
	while dist < length do
		dist = math.min(length, dist + step)
		local x, y, z = origin.x + dir.x * dist, origin.y + dir.y * dist, origin.z + dir.z * dist
		local h = VividVacuum.heightAt(x, z)
		if h ~= nil and y < h then
			local n = gradient(x, z, y)
			if math.abs(dir.y) < 0.5 and h - y > 0.15 then
				n = wallNormal(x, z, y, dir)
			end
			return { distance = dist, point = { x = x, y = h, z = z }, normal = n, materialName = "road.jpg" }
		end
		if dist >= length then
			break
		end
	end
	return nil
end

local STEP_UP = 0.35 -- ground higher than this above the chassis bottom blocks it; lower is a slope the wheels climb

local function footprint(center: Math3D.Vec3, rot: Math3D.Quat, half: Math3D.Vec3): { Math3D.Vec3 }
	local pts: { Math3D.Vec3 } = {}
	for _, sx in { -1, 0, 1 } do
		for _, sz in { -1, 0, 1 } do
			local p = Math3D.add(center, Math3D.quatRotateVec(rot, { x = sx * half.x, y = 0, z = sz * half.z }))
			table.insert(pts, p)
		end
	end
	return pts
end

local function overlaps(center: Math3D.Vec3, rot: Math3D.Quat, half: Math3D.Vec3): boolean
	local bottom = center.y - half.y
	for _, p in footprint(center, rot, half) do
		local h = VividVacuum.heightAt(p.x, p.z)
		if h ~= nil and h > bottom + STEP_UP then
			return true
		end
	end
	return false
end

VividVacuum.query = {
	raycast = raycast,
	checkChassisOverlap = overlaps,
	sweepChassis = function(
		center: Math3D.Vec3,
		rot: Math3D.Quat,
		half: Math3D.Vec3,
		delta: Math3D.Vec3
	): KartSolver.SweepHit?
		local steps = 8
		local last = Math3D.len(delta)
		if last < 1e-6 then
			return nil
		end
		for i = 1, steps do
			local f = i / steps
			local c = Math3D.add(center, Math3D.scale(delta, f))
			if overlaps(c, rot, half) then
				local bottom = c.y - half.y
				for _, p in footprint(c, rot, half) do
					local h = VividVacuum.heightAt(p.x, p.z)
					if h ~= nil and h > bottom + STEP_UP then
						return {
							fraction = (i - 1) / steps,
							point = { x = p.x, y = h, z = p.z },
							normal = wallNormal(p.x, p.z, c.y, delta),
							materialName = "road.jpg",
						}
					end
				end
			end
		end
		return nil
	end,
} :: KartSolver.WorldQuery

-- ===== collision chunks for ArenaNavGen =====

-- Two triangles per metre cell, in studs (Roblox frame: z negated), one chunk centred on the origin. Cells missing any
-- corner are holes.
function VividVacuum.collisionChunks(): { ArenaNavGen.Chunk }
	local verts: { number } = {}
	local tris: { number } = {}
	local index: { [number]: number } = {}
	local function vertex(ix: number, iz: number): number?
		local h = cell(ix, iz)
		if h == nil then
			return nil
		end
		local key = iz * 1000 + ix
		local hit = index[key]
		if hit ~= nil then
			return hit
		end
		local x, z = X0 + ix * STEP, Z0 + iz * STEP
		table.insert(verts, x)
		table.insert(verts, h)
		table.insert(verts, -z)
		index[key] = #verts // 3
		return index[key]
	end
	for iz = 0, ROWS - 3, 2 do
		for ix = 0, COLS - 3, 2 do
			local a, b, c, d = vertex(ix, iz), vertex(ix + 2, iz), vertex(ix, iz + 2), vertex(ix + 2, iz + 2)
			if a ~= nil and b ~= nil and c ~= nil and d ~= nil then
				for _, i in { a, c, b, b, c, d } do
					table.insert(tris, i)
				end
			end
		end
	end
	return { { material = "", center = { 0, 0, 0 }, verts = verts, tris = tris } }
end

-- ===== arena =====

-- The arena as AddonService registers it: add-on data, then (sliver navmesh on a soccer pitch) the AI navmesh rebuilt from
-- the collision; ArenaData regrids the author's navmesh for the ball bounds.
function VividVacuum.arena(): ArenaData.SimArena
	ArenaData.registerDynamic(VividVacuum.TRACK_ID, raw)
	if ArenaData.hasSliverNavmesh(raw) then
		local generated = ArenaNavGen.generate(
			VividVacuum.collisionChunks(),
			ArenaNavGen.seedsFor(raw),
			{ clearance = ArenaNavGen.SOCCER_CLEARANCE }
		)
		if generated ~= nil then
			ArenaData.registerAiNavmesh(VividVacuum.TRACK_ID, generated :: any)
		end
	end
	return ArenaData.get(VividVacuum.TRACK_ID) :: ArenaData.SimArena
end

-- The same arena with the author's navmesh exactly as shipped (what live matches used before any fix).
function VividVacuum.arenaWithUpstreamNavmesh(): ArenaData.SimArena
	return ArenaData.toSim(raw, false)
end

function VividVacuum.release()
	ArenaData.unregisterDynamic(VividVacuum.TRACK_ID)
end

return VividVacuum
