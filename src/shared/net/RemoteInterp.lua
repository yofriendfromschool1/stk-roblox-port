--!strict
-- src/shared/net/RemoteInterp.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure Luau remote-kart snapshot interpolation buffer (zero Roblox API).
-- Supports sorted insert, stale drop, bracketed Hermite (lerp without velocities) / slerp, and 60 ms
-- bounded extrapolation over lost snapshots.

local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

export type Snapshot = {
	serverTime: number,
	pos: Vec3,
	rot: Quat,
	vel: Vec3?,
	speed: number,
	steer: number,
}

export type SampledPose = {
	pos: Vec3,
	rot: Quat,
	speed: number,
	steer: number,
}

export type Buffer = {
	maxSamples: number,
	samples: { Snapshot },
	-- Recent gaps between newest samples, and the extra render delay slewed to match them.
	intervals: { number },
	lag: number,
}

local RemoteInterp = {}

RemoteInterp.DEFAULT_INTERP_DELAY_SEC = 0.10
RemoteInterp.MAX_EXTRAPOLATION_SEC = 0.06
-- A bracket farther apart than this (plus what 200 m/s would cover) is a teleport, not motion.
local TELEPORT_METERS = 8.0
local TELEPORT_SPEED = 200.0
-- Velocities say nothing useful about a gap longer than this.
local MAX_HERMITE_SPAN_SEC = 0.25
-- The shared interpolation delay already covers one snapshot at this rate; slower karts get the difference.
local BASE_INTERVAL_SEC = 1 / 30
local MAX_LAG_SEC = 0.15
-- A kart's render clock runs at 0.75x to 1.25x while its delay changes, so it never jumps.
local LAG_SLEW_PER_SEC = 0.25
local INTERVAL_WINDOW = 4
-- A longer gap is a stall or a re-spawn, not this kart's send rate.
local MAX_TRACKED_INTERVAL_SEC = 0.5

local function hermite(a: Snapshot, b: Snapshot, alpha: number, span: number): Vec3
	local va, vb = a.vel, b.vel
	if va == nil or vb == nil or span > MAX_HERMITE_SPAN_SEC then
		return Math3D.vecLerp(a.pos, b.pos, alpha)
	end
	local t2 = alpha * alpha
	local t3 = t2 * alpha
	local h00 = 2 * t3 - 3 * t2 + 1
	local h10 = (t3 - 2 * t2 + alpha) * span
	local h01 = -2 * t3 + 3 * t2
	local h11 = (t3 - t2) * span
	return {
		x = h00 * a.pos.x + h10 * va.x + h01 * b.pos.x + h11 * vb.x,
		y = h00 * a.pos.y + h10 * va.y + h01 * b.pos.y + h11 * vb.y,
		z = h00 * a.pos.z + h10 * va.z + h01 * b.pos.z + h11 * vb.z,
	}
end

function RemoteInterp.createBuffer(maxSamples: number?): Buffer
	return {
		maxSamples = maxSamples or 32,
		samples = {},
		intervals = {},
		lag = 0,
	}
end

local function cloneSnapshot(snap: Snapshot): Snapshot
	return {
		serverTime = snap.serverTime,
		pos = { x = snap.pos.x, y = snap.pos.y, z = snap.pos.z },
		rot = { w = snap.rot.w, x = snap.rot.x, y = snap.rot.y, z = snap.rot.z },
		vel = if snap.vel then { x = snap.vel.x, y = snap.vel.y, z = snap.vel.z } else nil,
		speed = snap.speed,
		steer = snap.steer,
	}
end

-- Sorted insert by serverTime; replaces duplicate timestamp and drops oldest beyond maxSamples.
function RemoteInterp.push(buf: Buffer, snap: Snapshot): boolean
	local samples = buf.samples
	local n = #samples
	if n >= buf.maxSamples and snap.serverTime <= samples[1].serverTime then
		-- Stale snapshot older than our oldest retained sample
		return false
	end

	if n > 0 then
		local gap = snap.serverTime - samples[n].serverTime
		if gap > 1e-6 and gap <= MAX_TRACKED_INTERVAL_SEC then
			table.insert(buf.intervals, gap)
			if #buf.intervals > INTERVAL_WINDOW then
				table.remove(buf.intervals, 1)
			end
		end
	end

	local cloned = cloneSnapshot(snap)
	local insertIdx = n + 1
	for i = n, 1, -1 do
		if math.abs(samples[i].serverTime - cloned.serverTime) < 1e-6 then
			samples[i] = cloned
			return true
		elseif samples[i].serverTime < cloned.serverTime then
			insertIdx = i + 1
			break
		end
		if i == 1 then
			insertIdx = 1
		end
	end

	table.insert(samples, insertIdx, cloned)
	while #samples > buf.maxSamples do
		table.remove(samples, 1)
	end
	return true
end

-- This kart's send interval: the second longest recent gap, so one lost packet does not count.
function RemoteInterp.arrivalInterval(buf: Buffer): number
	local longest, second = 0, 0
	for _, gap in buf.intervals do
		if gap > longest then
			longest, second = gap, longest
		elseif gap > second then
			second = gap
		end
	end
	return if #buf.intervals > 1 then second else longest
end

-- Advances the kart's extra delay by one frame and returns it; sample at (renderTime - lag).
function RemoteInterp.stepLag(buf: Buffer, dt: number): number
	local target = math.clamp(RemoteInterp.arrivalInterval(buf) - BASE_INTERVAL_SEC, 0, MAX_LAG_SEC)
	local step = LAG_SLEW_PER_SEC * math.max(0, dt)
	buf.lag += math.clamp(target - buf.lag, -step, step)
	return buf.lag
end

function RemoteInterp.sample(buf: Buffer, renderTime: number): SampledPose?
	local samples = buf.samples
	local n = #samples
	if n == 0 then
		return nil
	end
	if n == 1 or renderTime <= samples[1].serverTime then
		local s = samples[1]
		return {
			pos = { x = s.pos.x, y = s.pos.y, z = s.pos.z },
			rot = { w = s.rot.w, x = s.rot.x, y = s.rot.y, z = s.rot.z },
			speed = s.speed,
			steer = s.steer,
		}
	end

	local latest = samples[n]
	if renderTime >= latest.serverTime then
		local dtExtrap = math.min(renderTime - latest.serverTime, RemoteInterp.MAX_EXTRAPOLATION_SEC)
		local vel = latest.vel
		if vel == nil then
			local prev = samples[n - 1]
			local span = latest.serverTime - prev.serverTime
			if span > 1e-5 then
				vel = Math3D.scale(Math3D.sub(latest.pos, prev.pos), 1.0 / span)
			else
				vel = { x = 0, y = 0, z = 0 }
			end
		end
		local extrapPos = Math3D.add(latest.pos, Math3D.scale(vel :: Vec3, dtExtrap))
		return {
			pos = extrapPos,
			rot = { w = latest.rot.w, x = latest.rot.x, y = latest.rot.y, z = latest.rot.z },
			speed = latest.speed,
			steer = latest.steer,
		}
	end

	-- Find bracketing pair samples[i] <= renderTime <= samples[i+1]
	for i = n - 1, 1, -1 do
		local a = samples[i]
		local b = samples[i + 1]
		if renderTime >= a.serverTime and renderTime <= b.serverTime then
			local span = b.serverTime - a.serverTime
			local alpha = if span > 1e-6 then math.clamp((renderTime - a.serverTime) / span, 0.0, 1.0) else 0.0
			if Math3D.len(Math3D.sub(b.pos, a.pos)) > TELEPORT_METERS + TELEPORT_SPEED * span then
				alpha = if alpha < 1.0 then 0.0 else 1.0
			end
			return {
				pos = hermite(a, b, alpha, span),
				rot = Math3D.quatSlerp(a.rot, b.rot, alpha),
				speed = a.speed + (b.speed - a.speed) * alpha,
				steer = a.steer + (b.steer - a.steer) * alpha,
			}
		end
	end

	return nil
end

return RemoteInterp
