--!strict
-- src/shared/replay/GhostPlayback.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/ghost_kart.cpp:L113-L165, L338-L413,
-- src/karts/controller/ghost_controller.cpp:L38-L82, src/modes/linear_world.cpp:L337-L370 (STK 1.5)
-- Pure-Luau ghost replay sampling, Catmull-Rom / linear + Slerp interpolation, and live split delta.

local AIController = require("../ai/AIController")
local GhostCodec = require("./GhostCodec")
local Math3D = require("../sim/Math3D")

export type PlaybackPose = {
	pos: Math3D.Vec3,
	rot: Math3D.Quat,
	steer: number,
	speedMps: number,
	skidding: boolean,
	nitro: boolean,
	zipper: boolean,
	visible: boolean,
	finished: boolean,
	frameIdx: number,
}

export type LiveDelta = {
	valid: boolean,
	deltaSec: number,
}

local DISCONTINUITY_STUDS = 5.0
local MAX_DERIVED_SPEED_MPS = 80.0

local GhostPlayback = {}

local function catmullRom(p0: Math3D.Vec3, p1: Math3D.Vec3, p2: Math3D.Vec3, p3: Math3D.Vec3, t: number): Math3D.Vec3
	local t2 = t * t
	local t3 = t2 * t
	local function axis(a: number, b: number, c: number, d: number): number
		return 0.5
			* ((2.0 * b) + (-a + c) * t + (2.0 * a - 5.0 * b + 4.0 * c - d) * t2 + (-a + 3.0 * b - 3.0 * c + d) * t3)
	end
	return {
		x = axis(p0.x, p1.x, p2.x, p3.x),
		y = axis(p0.y, p1.y, p2.y, p3.y),
		z = axis(p0.z, p1.z, p2.z, p3.z),
	}
end

local function findSampleIndex(times: { number }, t: number, hintIdx: number?): number
	local n = #times
	if hintIdx ~= nil and hintIdx >= 1 and hintIdx < n then
		if times[hintIdx] <= t and t < times[hintIdx + 1] then
			return hintIdx
		end
		if hintIdx + 1 < n and times[hintIdx + 1] <= t and t < times[hintIdx + 2] then
			return hintIdx + 1
		end
	end
	local lo = 1
	local hi = n - 1
	while lo <= hi do
		local mid = (lo + hi) // 2
		if t < times[mid] then
			hi = mid - 1
		elseif t >= times[mid + 1] then
			lo = mid + 1
		else
			return mid
		end
	end
	return math.clamp(lo, 1, n - 1)
end

function GhostPlayback.sampleAt(decoded: GhostCodec.DecodedGhost, timeSec: number, hintIdx: number?): PlaybackPose
	local samples = decoded.samples
	local times = decoded.sampleTimes
	local n = #samples
	if n == 0 then
		return {
			pos = { x = 0, y = 0, z = 0 },
			rot = Math3D.quatIdentity(),
			steer = 0,
			speedMps = 0,
			skidding = false,
			nitro = false,
			zipper = false,
			visible = false,
			finished = false,
			frameIdx = 1,
		}
	end
	if timeSec <= 0.0 then
		local first = samples[1]
		return {
			pos = { x = first.pos.x, y = first.pos.y, z = first.pos.z },
			rot = { w = first.rot.w, x = first.rot.x, y = first.rot.y, z = first.rot.z },
			steer = first.steer,
			speedMps = 0.0,
			skidding = false,
			nitro = false,
			zipper = false,
			visible = false,
			finished = false,
			frameIdx = 1,
		}
	end
	if n == 1 or timeSec >= decoded.totalTimeSec then
		local last = samples[n]
		return {
			pos = { x = last.pos.x, y = last.pos.y, z = last.pos.z },
			rot = { w = last.rot.w, x = last.rot.x, y = last.rot.y, z = last.rot.z },
			steer = last.steer,
			speedMps = 0.0,
			skidding = false,
			nitro = false,
			zipper = false,
			visible = true,
			finished = true,
			frameIdx = n,
		}
	end

	local idx = findSampleIndex(times, timeSec, hintIdx)
	local s0 = samples[idx]
	local s1 = samples[idx + 1]
	local t0 = times[idx]
	local t1 = times[idx + 1]
	local span = math.max(1e-6, t1 - t0)
	local alpha = math.clamp((timeSec - t0) / span, 0.0, 1.0)

	local segDist = Math3D.len(Math3D.sub(s1.pos, s0.pos))
	local pos: Math3D.Vec3
	if idx > 1 and (idx + 2) <= n and segDist <= DISCONTINUITY_STUDS then
		local sPrev = samples[idx - 1]
		local sNext = samples[idx + 2]
		if
			Math3D.len(Math3D.sub(s0.pos, sPrev.pos)) <= DISCONTINUITY_STUDS
			and Math3D.len(Math3D.sub(sNext.pos, s1.pos)) <= DISCONTINUITY_STUDS
		then
			pos = catmullRom(sPrev.pos, s0.pos, s1.pos, sNext.pos, alpha)
		else
			pos = Math3D.vecLerp(s0.pos, s1.pos, alpha)
		end
	else
		pos = Math3D.vecLerp(s0.pos, s1.pos, alpha)
	end

	local rot = Math3D.quatSlerp(s0.rot, s1.rot, alpha)
	local steer = s0.steer + (s1.steer - s0.steer) * alpha
	local speedMps = math.min(MAX_DERIVED_SPEED_MPS, segDist / span)

	return {
		pos = pos,
		rot = rot,
		steer = steer,
		speedMps = speedMps,
		skidding = s0.skidding,
		nitro = s0.nitro,
		zipper = s0.zipper,
		visible = true,
		finished = false,
		frameIdx = idx,
	}
end

function GhostPlayback.computeTrackDistances(
	decoded: GhostCodec.DecodedGhost,
	drivelineCenters: { AIController.DrivelinePoint }
): { number }
	local samples = decoded.samples
	local n = #samples
	local out = table.create(n, 0.0)
	if n == 0 or #drivelineCenters == 0 then
		return out
	end
	local prog = AIController.createState(drivelineCenters, samples[1].pos)
	out[1] = prog.totalDistance
	for i = 2, n do
		AIController.updateProgress(prog, samples[i].pos, drivelineCenters)
		out[i] = prog.totalDistance
	end
	return out
end

-- Port of GhostKart::getTimeForDistance (ghost_kart.cpp:L340-L413) + LinearWorld::updateLiveDifference (linear_world.cpp:L337-L370).
function GhostPlayback.computeLiveDelta(
	decoded: GhostCodec.DecodedGhost,
	ghostDistances: { number },
	playerOverallDist: number,
	currentTimeSec: number,
	ghostFrameIdx: number
): LiveDelta
	local n = #ghostDistances
	if n < 2 or currentTimeSec <= 0.0 or playerOverallDist <= 0.0 then
		return { valid = false, deltaSec = 0.0 }
	end

	local curIdx = math.clamp(ghostFrameIdx, 2, n)
	local curDist = ghostDistances[curIdx]
	local searchForward = curDist < playerOverallDist

	local lowerIdx = curIdx - 1
	local upperIdx = curIdx
	local upperRatio = 0.0
	local times = decoded.sampleTimes

	while lowerIdx >= 1 and upperIdx <= n do
		local dLo = ghostDistances[lowerIdx]
		local dHi = ghostDistances[upperIdx]
		if dLo <= playerOverallDist and dHi >= playerOverallDist then
			local lowDiff = playerOverallDist - dLo
			local highDiff = dHi - playerOverallDist
			local denom = lowDiff + highDiff
			upperRatio = if denom <= 1e-6 then 0.0 else (lowDiff / denom)
			local ghostTime = times[lowerIdx] * (1.0 - upperRatio) + times[upperIdx] * upperRatio
			return {
				valid = true,
				deltaSec = currentTimeSec - ghostTime,
			}
		end
		if searchForward then
			lowerIdx += 1
			upperIdx += 1
		else
			lowerIdx -= 1
			upperIdx -= 1
		end
	end

	return { valid = false, deltaSec = 0.0 }
end

return table.freeze(GhostPlayback)
