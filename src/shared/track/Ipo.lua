--!strict
-- src/shared/track/Ipo.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/animations/ipo.cpp:L29-L640 (STK 1.5)
-- Pure, stateless Blender IPO curve evaluation. Upstream caches the current segment (`m_next_n`);
-- here the segment is searched per call so a curve can be sampled at any tick (client replay).
-- Upstream uses 32-bit floats; Luau uses doubles, so values may differ in the last ~1e-7 relative.
--
-- Emitted curve format (tools/stk2rbx/track_scene.py):
--   scalar channels (LocX..ScaleZ):  points = { { frame, value, handle1Value, handle2Value }, ... }
--   LocXYZ:                          points = { { x, y, z, h1x, h1y, h1z, h2x, h2y, h2z }, ... }
-- Only the handle *value* is kept for scalar curves; the handle's frame is ignored upstream
-- (ipo.cpp:L123-L127).

local Math3D = require("../sim/Math3D")
local TrackObjectTuning = require("./TrackObjectTuning")

type Vec3 = Math3D.Vec3

export type Interpolation = "const" | "linear" | "bezier"
export type Extend = "cyclic" | "const"

export type CurveSpec = {
	channel: string,
	interpolation: string?,
	extend: string?,
	speed: number?,
	points: { { number } },
}

export type Ipo = {
	channel: string,
	interpolation: Interpolation,
	extend: Extend,
	startTime: number,
	endTime: number,
	dims: number,
	-- One entry per point: `dims` numbers, parallel to `times`.
	values: { { number } },
	times: { number },
	-- Bezier handle values per point (scalar channels only, ipo.cpp:L123-L127).
	handle1: { number },
	handle2: { number },
}

local Ipo = {}

local CHANNELS: { [string]: boolean } = {
	LocX = true,
	LocY = true,
	LocZ = true,
	LocXYZ = true,
	RotX = true,
	RotY = true,
	RotZ = true,
	ScaleX = true,
	ScaleY = true,
	ScaleZ = true,
}

-- ipo.cpp:L371-L378
local function getCubicBezier(t: number, p0: number, p1: number, p2: number, p3: number): number
	local c = 3.0 * (p1 - p0)
	local b = 3.0 * (p2 - p1) - c
	local a = p3 - p0 - c - b
	return ((a * t + b) * t + c) * t + p0
end

-- ipo.cpp:L398-L408
local function getCubicBezierDerivative(t: number, p0: number, p1: number, p2: number, p3: number): number
	local c = 3.0 * (p1 - p0)
	local b = 3.0 * (p2 - p1) - c
	local a = p3 - p0 - c - b
	return (3 * a * t + 2 * b) * t + c
end

local function vec3Distance(a: { number }, b: { number }): number
	local dx, dy, dz = a[1] - b[1], a[2] - b[2], a[3] - b[3]
	return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- ipo.cpp:L256-L289 approximateLength
local function approximateLength(
	t0: number,
	t1: number,
	p0: { number },
	p1: { number },
	h0: { number },
	h1: { number }
): number
	local steps = TrackObjectTuning.ipo.BEZIER_LENGTH_STEPS
	local delta = (t1 - t0) / steps
	local prev = {
		getCubicBezier(t0, p0[1], h0[1], h1[1], p1[1]),
		getCubicBezier(t0, p0[2], h0[2], h1[2], p1[2]),
		getCubicBezier(t0, p0[3], h0[3], h1[3], p1[3]),
	}
	local distance = 0.0
	for i = 1, steps do
		local t = t0 + i * delta
		local nxt = {
			getCubicBezier(t, p0[1], h0[1], h1[1], p1[1]),
			getCubicBezier(t, p0[2], h0[2], h1[2], p1[2]),
			getCubicBezier(t, p0[3], h0[3], h1[3], p1[3]),
		}
		distance += vec3Distance(nxt, prev)
		prev = nxt
	end
	return distance
end

-- ipo.cpp:L216-L254 approximateBezier: inserts midpoints strictly between t0 and t1.
local function approximateBezier(
	out: { { number } },
	t0: number,
	t1: number,
	p0: { number },
	p1: { number },
	h0: { number },
	h1: { number },
	recLevel: number
)
	if recLevel > TrackObjectTuning.ipo.BEZIER_MAX_RECURSION then
		return
	end
	if approximateLength(t0, t1, p0, p1, h0, h1) <= TrackObjectTuning.ipo.BEZIER_MAX_SEGMENT_LENGTH then
		return
	end
	local mid = (t0 + t1) * 0.5
	approximateBezier(out, t0, mid, p0, p1, h0, h1, recLevel + 1)
	table.insert(out, {
		getCubicBezier(mid, p0[1], h0[1], h1[1], p1[1]),
		getCubicBezier(mid, p0[2], h0[2], h1[2], p1[2]),
		getCubicBezier(mid, p0[3], h0[3], h1[3], p1[3]),
	})
	approximateBezier(out, mid, t1, p0, p1, h0, h1, recLevel + 1)
end

local function parseInterpolation(s: string?): Interpolation
	-- ipo.cpp:L66-L72: anything but const/linear is bezier.
	if s == "const" then
		return "const"
	elseif s == "linear" then
		return "linear"
	end
	return "bezier"
end

local function parseExtend(s: string?): Extend
	-- ipo.cpp:L74-L84: extrap / cyclic_extrap are unsupported and fall back to const.
	if s == "cyclic" then
		return "cyclic"
	end
	return "const"
end

-- ipo.cpp:L147-L214 readCurve (LocXYZ): bezier is flattened to a polyline, times follow `speed`.
local function readCurve(spec: CurveSpec, interpolation: Interpolation, reverse: boolean): Ipo
	local nodes = spec.points
	local n = #nodes
	local speed = spec.speed or TrackObjectTuning.ipo.DEFAULT_CURVE_SPEED
	local values: { { number } } = {}
	local handle1: { { number } } = {}
	local handle2: { { number } } = {}
	for i = 1, n do
		local node = nodes[if reverse then n - i + 1 else i]
		local point = { node[1], node[2], node[3] }
		if interpolation == "bezier" then
			local ha = { node[4], node[5], node[6] }
			local hb = { node[7], node[8], node[9] }
			-- Reverse mode swaps the two handles (ipo.cpp:L161-L164).
			if reverse then
				ha, hb = hb, ha
			end
			handle1[i] = ha
			handle2[i] = hb
			if i > 1 then
				local endPoint = values[#values]
				approximateBezier(values, 0.0, 1.0, endPoint, point, handle2[i - 1], handle1[i], 0)
			end
		end
		table.insert(values, point)
	end
	local times: { number } = {}
	if #values > 0 then
		times[1] = 0.0
		for i = 2, #values do
			times[i] = vec3Distance(values[i], values[i - 1]) / speed + times[i - 1]
		end
	end
	return {
		channel = spec.channel,
		interpolation = if interpolation == "bezier" then "linear" else interpolation,
		extend = parseExtend(spec.extend),
		startTime = 0.0,
		endTime = if #times > 0 then times[#times] else -999999.9,
		dims = 3,
		values = values,
		times = times,
		handle1 = {},
		handle2 = {},
	}
end

-- ipo.cpp:L95-L133 readIPO (single axis, Blender frame -> time).
local function readScalar(spec: CurveSpec, interpolation: Interpolation, fps: number): Ipo
	local values: { { number } } = {}
	local times: { number } = {}
	local handle1: { number } = {}
	local handle2: { number } = {}
	local startTime, endTime = 999999.9, -999999.9
	for i, node in spec.points do
		local t = (node[1] - TrackObjectTuning.ipo.FIRST_FRAME) / fps
		values[i] = { node[2] }
		times[i] = t
		startTime = math.min(startTime, t)
		endTime = math.max(endTime, t)
		if interpolation == "bezier" then
			handle1[i] = node[3] or node[2]
			handle2[i] = node[4] or node[2]
		end
	end
	return {
		channel = spec.channel,
		interpolation = interpolation,
		extend = parseExtend(spec.extend),
		startTime = startTime,
		endTime = endTime,
		dims = 1,
		values = values,
		times = times,
		handle1 = handle1,
		handle2 = handle2,
	}
end

--- Builds an Ipo from emitted curve data. Returns nil for an unknown channel (ipo.cpp:L47-L58).
--- `reverse` is only meaningful for LocXYZ (cannon in reverse mode, ipo.cpp:L55-L59 callers).
function Ipo.new(spec: CurveSpec, fps: number?, reverse: boolean?): Ipo?
	if not CHANNELS[spec.channel] then
		return nil
	end
	local interpolation: Interpolation = parseInterpolation(spec.interpolation)
	if spec.channel == "LocXYZ" then
		return readCurve(spec, interpolation, reverse == true)
	end
	return readScalar(spec, interpolation, fps or TrackObjectTuning.ipo.DEFAULT_FPS)
end

--- ipo.cpp:L283-L312 adjustTime. Cyclic wrap is `start + fmod(t, end - start)` exactly as upstream
--- (not `fmod(t - start, ...)`); that only differs from a plain modulo when startTime ~= 0.
function Ipo.adjustTime(ipo: Ipo, time: number): number
	if time < ipo.startTime then
		if ipo.extend == "cyclic" then
			local span = ipo.endTime - ipo.startTime
			if span <= 0 then
				return ipo.startTime
			end
			return ipo.startTime + math.fmod(time, span)
		end
		return ipo.startTime
	elseif time > ipo.endTime then
		if ipo.extend == "cyclic" then
			local span = ipo.endTime - ipo.startTime
			if span <= 0 then
				return ipo.startTime
			end
			return ipo.startTime + math.fmod(time, span)
		end
		return ipo.endTime
	end
	return time
end

-- Stateless equivalent of Ipo::updateNextN (ipo.cpp:L537-L552): returns the segment start `n`
-- (1-based) so the segment is (n, n + 1); first point with time < times[k], clamped.
local function segmentIndex(ipo: Ipo, time: number): number
	local count = #ipo.times
	local nextN = 2
	while nextN < count and time >= ipo.times[nextN] do
		nextN += 1
	end
	return nextN - 1
end

--- Value of axis `index` (1-based; scalar channels use 1) at `time` seconds (ipo.cpp:L556-L572, L316-L350).
function Ipo.get(ipo: Ipo, time: number, index: number?): number
	local axis = index or 1
	local count = #ipo.times
	if count == 0 then
		return 0
	end
	if count == 1 then
		return ipo.values[1][axis]
	end
	local t = Ipo.adjustTime(ipo, time)
	local n = segmentIndex(ipo, t)
	if ipo.interpolation == "const" then
		return ipo.values[n][axis]
	end
	local t0, t1 = ipo.times[n], ipo.times[n + 1]
	if t1 <= t0 then
		return ipo.values[n + 1][axis]
	end
	if ipo.interpolation == "linear" then
		return ipo.values[n][axis] + (t - t0) * (ipo.values[n + 1][axis] - ipo.values[n][axis]) / (t1 - t0)
	end
	local u = (t - t0) / (t1 - t0)
	return getCubicBezier(u, ipo.values[n][1], ipo.handle2[n], ipo.handle1[n + 1], ipo.values[n + 1][1])
end

--- LocXYZ position at `time` (ipo.cpp:L513-L519).
function Ipo.getVec3(ipo: Ipo, time: number): Vec3
	return { x = Ipo.get(ipo, time, 1), y = Ipo.get(ipo, time, 2), z = Ipo.get(ipo, time, 3) }
end

--- LocXYZ derivative (ipo.cpp:L583-L621, L342-L367). Bezier never occurs here: 3D curves are flattened.
function Ipo.getDerivative(ipo: Ipo, time: number): Vec3
	local count = #ipo.times
	if count < 2 or ipo.interpolation == "const" then
		return { x = 0, y = 0, z = 0 }
	end
	local t = Ipo.adjustTime(ipo, time)
	local n = segmentIndex(ipo, t)
	local dt = ipo.times[n + 1] - ipo.times[n]
	if dt <= 0 then
		return { x = 0, y = 0, z = 0 }
	end
	local a, b = ipo.values[n], ipo.values[n + 1]
	return { x = (b[1] - a[1]) / dt, y = (b[2] - a[2]) / dt, z = (b[3] - a[3]) / dt }
end

--- Scalar derivative for bezier/linear single-axis curves (ipo.cpp:L342-L367 with index 0).
function Ipo.getScalarDerivative(ipo: Ipo, time: number): number
	local count = #ipo.times
	if count < 2 or ipo.interpolation == "const" then
		return 0
	end
	local t = Ipo.adjustTime(ipo, time)
	local n = segmentIndex(ipo, t)
	local t0, t1 = ipo.times[n], ipo.times[n + 1]
	if t1 <= t0 then
		return 0
	end
	if ipo.interpolation == "linear" then
		return (ipo.values[n + 1][1] - ipo.values[n][1]) / (t1 - t0)
	end
	local u = (t - t0) / (t1 - t0)
	return getCubicBezierDerivative(u, ipo.values[n][1], ipo.handle2[n], ipo.handle1[n + 1], ipo.values[n + 1][1])
end

return Ipo
