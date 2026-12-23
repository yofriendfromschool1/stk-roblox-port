--!strict
-- src/shared/sim/RubberBallPath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/rubber_ball.cpp:L142-L168 (initializeControlPoints), L228-L290 (getSuccessorToHitTarget,
-- getNextControlPoint), L595-L645 (interpolate), L782-L850 (updateDistanceToTarget) and
-- src/tracks/track_sector.cpp (STK 1.5 rev 18627)
-- The rubber ball's way along the driveline: where it is on the lap, how far ahead its target is, and the Catmull-Rom
-- curve it flies between driveline points. Pure functions; the state lives in the projectile and in its snapshot.

local ItemTuning = require("../ItemTuning")
local Math3D = require("./Math3D")

type Vec3 = Math3D.Vec3
export type Point = { x: number, y: number?, z: number }

-- The ball's own state on top of the fields every projectile has.
export type State = {
	p0: Vec3, -- control points 0 and 1; 2 and 3 are the driveline points i2 and i3
	p1: Vec3,
	i2: number, -- 0: no curve yet (or no driveline)
	i3: number,
	t: number,
	interval: number, -- length of the current bounce, s (m_interval)
	aiming: boolean, -- m_aiming_at_target
}

type Lap = { cum: { number }, length: number }

local RubberBallPath = {}

local MIN_SPACING = ItemTuning.rubberBall.MIN_INTERPOLATION_DISTANCE
-- A deck more than this far above or below is another level of the track.
local LEVEL_BAND_M = 6.0
-- The remembered sector is searched this many segments back and ahead before the whole lap is.
local WINDOW_BACK, WINDOW_AHEAD = 2, 6
local WINDOW_MAX_DIST_M = 30.0

local lapCache: { [any]: Lap } = setmetatable({}, { __mode = "k" }) :: any

local function lapOf(centers: { Point }): Lap
	local cached = lapCache[centers]
	if cached ~= nil and #cached.cum == #centers then
		return cached
	end
	local cum = table.create(#centers, 0)
	local total = 0.0
	for i, c in centers do
		cum[i] = total
		local n = centers[i % #centers + 1]
		local dx, dy, dz = n.x - c.x, (n.y or 0) - (c.y or 0), n.z - c.z
		total += math.sqrt(dx * dx + dy * dy + dz * dz)
	end
	local lap = { cum = cum, length = math.max(total, 1e-3) }
	lapCache[centers] = lap
	return lap
end

function RubberBallPath.create(): State
	return {
		p0 = { x = 0, y = 0, z = 0 },
		p1 = { x = 0, y = 0, z = 0 },
		i2 = 0,
		i3 = 0,
		t = 0,
		interval = ItemTuning.rubberBall.INTERVAL_SEC,
		aiming = false,
	}
end

function RubberBallPath.clone(state: State): State
	local copy = table.clone(state)
	copy.p0 = { x = state.p0.x, y = state.p0.y, z = state.p0.z }
	copy.p1 = { x = state.p1.x, y = state.p1.y, z = state.p1.z }
	return copy
end

function RubberBallPath.lapLength(centers: { Point }): number
	return lapOf(centers).length
end

-- Squared distance from `pos` to segment i -> i+1 (horizontal, plus the height off the segment) and the fraction along it.
local function toSegment(centers: { Point }, i: number, pos: Vec3): (number, number, number)
	local a, b = centers[i], centers[i % #centers + 1]
	local sx, sz = b.x - a.x, b.z - a.z
	local lenSq = sx * sx + sz * sz
	local f = if lenSq > 1e-9 then math.clamp(((pos.x - a.x) * sx + (pos.z - a.z) * sz) / lenSq, 0, 1) else 0
	local dx, dz = a.x + sx * f - pos.x, a.z + sz * f - pos.z
	local ay = a.y or pos.y
	local dy = ay + ((b.y or ay) - ay) * f - pos.y
	return dx * dx + dz * dz, dy, f
end

-- Driveline segment under `pos` (TrackSector::update): near the remembered one if possible, else the closest on this
-- level of the track, else the closest of all.
function RubberBallPath.sector(centers: { Point }, pos: Vec3, hint: number?): number
	local n = #centers
	local best, bestSq = 0, math.huge
	local function consider(i: number, sameLevel: boolean)
		local flatSq, dy = toSegment(centers, i, pos)
		if sameLevel and math.abs(dy) > LEVEL_BAND_M then
			return
		end
		local d = flatSq + dy * dy
		if d < bestSq then
			best, bestSq = i, d
		end
	end
	if hint ~= nil then
		for k = -WINDOW_BACK, math.min(WINDOW_AHEAD, n - WINDOW_BACK - 1) do
			consider((hint - 1 + k) % n + 1, true)
		end
		if best > 0 and bestSq < WINDOW_MAX_DIST_M * WINDOW_MAX_DIST_M then
			return best
		end
		best, bestSq = 0, math.huge
	end
	for i = 1, n do
		consider(i, true)
	end
	if best == 0 then
		for i = 1, n do
			consider(i, false)
		end
	end
	return math.max(best, 1)
end

-- Height of the driveline under `pos`.
function RubberBallPath.roadHeight(centers: { Point }, sector: number, pos: Vec3): number
	local _, dy = toSegment(centers, sector, pos)
	return pos.y + dy
end

-- getDistanceFromStart
function RubberBallPath.distanceAlong(centers: { Point }, sector: number, pos: Vec3): number
	local lap = lapOf(centers)
	local _, _, f = toSegment(centers, sector, pos)
	local nextCum = lap.cum[sector + 1] or lap.length
	return lap.cum[sector] + (nextCum - lap.cum[sector]) * f
end

-- m_distance_to_target: how far the target is ahead of the ball along the lap. Just behind the ball = almost a full lap.
function RubberBallPath.distanceAhead(centers: { Point }, ballAlong: number, targetAlong: number): number
	local d = targetAlong - ballAlong
	if d < 0 then
		d += RubberBallPath.lapLength(centers)
	end
	return d
end

local function pointAt(centers: { Point }, i: number, fallbackY: number): Vec3
	local c = centers[i]
	return { x = c.x, y = c.y or fallbackY, z = c.z }
end

-- getNextControlPoint: the first driveline point at least MIN_SPACING further along.
local function nextControl(centers: { Point }, from: number): number
	local lap = lapOf(centers)
	local n = #centers
	local i = from % n + 1
	for _ = 1, n do
		local d = lap.cum[i] - lap.cum[from]
		if d < 0 or d >= MIN_SPACING then
			break
		end
		i = i % n + 1
	end
	return i
end

-- initializeControlPoints: a curve that leaves `pos` in the direction it came from (`from`) and joins the driveline.
function RubberBallPath.start(state: State, centers: { Point }, from: Vec3, pos: Vec3, sector: number)
	state.p0 = { x = from.x, y = from.y, z = from.z }
	state.p1 = { x = pos.x, y = pos.y, z = pos.z }
	state.i2 = nextControl(centers, sector % #centers + 1)
	state.i3 = nextControl(centers, state.i2)
	state.t = 0
end

local function catmull(a: number, b: number, c: number, d: number, t: number): (number, number)
	local k3, k2, k1 = -a + 3 * b - 3 * c + d, 2 * a - 5 * b + 4 * c - d, c - a
	return 0.5 * (((k3 * t + k2) * t + k1) * t + 2 * b), 0.5 * ((3 * k3 * t + 2 * k2) * t + k1)
end

-- interpolate: moves `distance` metres along the curve and returns the point there. Upstream advances t by
-- speed / chord length, which speeds the ball up and slows it down within every section; here t advances by the true
-- arc length, so the ball keeps the speed updateWeightedSpeed gave it (docs/divergences.md).
function RubberBallPath.advance(state: State, centers: { Point }, distance: number): Vec3
	local remaining = distance
	local out = state.p1
	for _ = 1, 8 do
		local p0, p1 = state.p0, state.p1
		local p2, p3 = pointAt(centers, state.i2, p1.y), pointAt(centers, state.i3, p1.y)
		local _, vx = catmull(p0.x, p1.x, p2.x, p3.x, state.t)
		local _, vz = catmull(p0.z, p1.z, p2.z, p3.z, state.t)
		local rate = math.sqrt(vx * vx + vz * vz)
		-- never slower than a quarter of the chord: a kink in the driveline must not stall the ball
		local chord = Math3D.len(Math3D.sub(p2, p1))
		rate = math.max(rate, 0.25 * chord, 0.1)
		local t = state.t + remaining / rate
		if t <= 1.0 then
			state.t = t
			out = {
				x = (catmull(p0.x, p1.x, p2.x, p3.x, t)),
				y = (catmull(p0.y, p1.y, p2.y, p3.y, t)),
				z = (catmull(p0.z, p1.z, p2.z, p3.z, t)),
			}
			return out
		end
		remaining -= (1.0 - state.t) * rate
		state.p0, state.p1 = p1, p2
		state.i2, state.i3 = state.i3, nextControl(centers, state.i3)
		state.t = 0
		out = p2
	end
	return out
end

return table.freeze(RubberBallPath)
