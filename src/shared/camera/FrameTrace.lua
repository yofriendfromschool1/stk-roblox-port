--!strict
-- src/shared/camera/FrameTrace.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Diagnostics for frame-pacing judder: bounded per-frame / per-tick capture plus the metrics
-- that separate sim chatter (tick domain) from presentation spikes (frame domain).
-- OpenKart-original tooling (no upstream counterpart). Pure Luau (zero Roblox API).

export type FrameSample = {
	dt: number,
	steps: number, -- fixed ticks run during this frame
	alpha: number,
	tick: number,
	kartX: number,
	kartY: number,
	kartZ: number,
	camX: number,
	camY: number,
	camZ: number,
	speed: number, -- expected rendered kart speed, studs/s
	correction: number, -- residual reconciliation offset, metres
	replayed: number, -- ticks replayed this frame, -1 when no snapshot was applied
	camDistance: number?, -- camera to drawn kart, studs
	fov: number?, -- vertical FOV, degrees
	foreignCamWrite: boolean?, -- something else moved the camera since last frame
	simMs: number?, -- snapshot apply, replay and fixed ticks
}

export type TickSample = {
	tick: number,
	x: number,
	y: number,
	z: number,
	yaw: number,
}

export type Recorder = {
	maxFrames: number,
	maxTicks: number,
	frames: { FrameSample },
	ticks: { TickSample },
}

export type SpeedStats = {
	frames: number, -- frames fast enough to be measured
	zeroStepFrames: number, -- measured frames where the tracked point did not move
	minRatio: number, -- (displacement / dt) / expected speed
	maxRatio: number,
	rmsError: number, -- RMS of (ratio - 1)
}

export type Summary = {
	frames: number,
	ticks: number,
	meanFps: number,
	meanDtTickFrames: number, -- frame pacing: frames that ran fixed ticks
	meanDtIdleFrames: number, -- frames that ran none
	period2X: number, -- tick-domain alternating amplitude, metres
	period2Y: number,
	period2Z: number,
	period2Yaw: number, -- radians
	kart: SpeedStats,
	cam: SpeedStats,
	maxCorrection: number, -- metres
	maxCorrectionJump: number, -- largest one-frame growth of the residual, metres
	snapshots: number,
	maxReplayed: number,
	camMaxVelocityStep: number, -- largest one-frame change of camera velocity, studs/s
	kartMaxVelocityStep: number,
	foreignCamWrites: number,
	minCamDistance: number,
	maxCamDistance: number,
	minFov: number,
	maxFov: number,
	maxSimMsReplayFrames: number,
	maxSimMsOtherFrames: number,
}

local FrameTrace = {}

function FrameTrace.new(maxFrames: number, maxTicks: number): Recorder
	return { maxFrames = maxFrames, maxTicks = maxTicks, frames = {}, ticks = {} }
end

-- Recording stops when full so a capture is one contiguous window.
function FrameTrace.pushFrame(recorder: Recorder, sample: FrameSample): ()
	if #recorder.frames < recorder.maxFrames then
		table.insert(recorder.frames, sample)
	end
end

function FrameTrace.pushTick(recorder: Recorder, sample: TickSample): ()
	if #recorder.ticks < recorder.maxTicks then
		table.insert(recorder.ticks, sample)
	end
end

function FrameTrace.isFull(recorder: Recorder): boolean
	return #recorder.frames >= recorder.maxFrames
end

-- Amplitude of the sample-to-sample alternating component of a series. A signal
-- base + A * (-1)^i returns A; smooth motion (second difference keeps its sign) returns ~0.
function FrameTrace.period2Amplitude(series: { number }): number
	local sum = 0.0
	local count = 0
	for i = 2, #series - 2 do
		local d2a = series[i + 1] - 2 * series[i] + series[i - 1]
		local d2b = series[i + 2] - 2 * series[i + 1] + series[i]
		sum += math.max(0.0, -d2a * d2b)
		count += 1
	end
	if count == 0 then
		return 0.0
	end
	return math.sqrt(sum / count) / 4.0
end

-- Compare per-frame horizontal displacement of the kart or camera with the expected speed.
function FrameTrace.speedStats(frames: { FrameSample }, track: "kart" | "cam", minSpeed: number): SpeedStats
	local measured = 0
	local zeroSteps = 0
	local minRatio = math.huge
	local maxRatio = -math.huge
	local sumSq = 0.0
	for i = 2, #frames do
		local prev = frames[i - 1]
		local cur = frames[i]
		if cur.speed >= minSpeed and cur.dt > 0 then
			local dx = if track == "kart" then cur.kartX - prev.kartX else cur.camX - prev.camX
			local dz = if track == "kart" then cur.kartZ - prev.kartZ else cur.camZ - prev.camZ
			local distance = math.sqrt(dx * dx + dz * dz)
			local ratio = distance / cur.dt / cur.speed
			measured += 1
			if distance < 1e-6 then
				zeroSteps += 1
			end
			minRatio = math.min(minRatio, ratio)
			maxRatio = math.max(maxRatio, ratio)
			sumSq += (ratio - 1.0) * (ratio - 1.0)
		end
	end
	if measured == 0 then
		return { frames = 0, zeroStepFrames = 0, minRatio = 0, maxRatio = 0, rmsError = 0 }
	end
	return {
		frames = measured,
		zeroStepFrames = zeroSteps,
		minRatio = minRatio,
		maxRatio = maxRatio,
		rmsError = math.sqrt(sumSq / measured),
	}
end

-- Largest change of velocity between consecutive frames: a hitch or snap shows as a spike.
function FrameTrace.maxVelocityStep(frames: { FrameSample }, track: "kart" | "cam"): number
	local largest = 0.0
	local lastX, lastY, lastZ: number? = nil, nil, nil
	for i = 2, #frames do
		local prev = frames[i - 1]
		local cur = frames[i]
		if cur.dt > 0 then
			local vx = (if track == "kart" then cur.kartX - prev.kartX else cur.camX - prev.camX) / cur.dt
			local vy = (if track == "kart" then cur.kartY - prev.kartY else cur.camY - prev.camY) / cur.dt
			local vz = (if track == "kart" then cur.kartZ - prev.kartZ else cur.camZ - prev.camZ) / cur.dt
			if lastX ~= nil then
				local dx, dy, dz = vx - lastX, vy - (lastY :: number), vz - (lastZ :: number)
				largest = math.max(largest, math.sqrt(dx * dx + dy * dy + dz * dz))
			end
			lastX, lastY, lastZ = vx, vy, vz
		end
	end
	return largest
end

-- Remove 2*pi wraps so heading series can be differenced.
function FrameTrace.unwrapAngles(angles: { number }): { number }
	local out: { number } = {}
	local previous = 0.0
	for i, angle in angles do
		local value = angle
		if i > 1 then
			value = previous + ((angle - previous + math.pi) % (2.0 * math.pi)) - math.pi
		end
		out[i] = value
		previous = value
	end
	return out
end

function FrameTrace.summarize(recorder: Recorder, minSpeed: number): Summary
	local xs: { number } = {}
	local ys: { number } = {}
	local zs: { number } = {}
	local yaws: { number } = {}
	for i, sample in recorder.ticks do
		xs[i] = sample.x
		ys[i] = sample.y
		zs[i] = sample.z
		yaws[i] = sample.yaw
	end

	local dtSum = 0.0
	local tickDtSum, tickFrames = 0.0, 0
	local idleDtSum, idleFrames = 0.0, 0
	local maxCorrection = 0.0
	local maxCorrectionJump = 0.0
	local snapshots = 0
	local maxReplayed = 0
	local foreignCamWrites = 0
	local minCamDistance, maxCamDistance = math.huge, 0.0
	local minFov, maxFov = math.huge, 0.0
	local maxSimReplay, maxSimOther = 0.0, 0.0
	for i, frame in recorder.frames do
		if frame.foreignCamWrite then
			foreignCamWrites += 1
		end
		local camDistance = frame.camDistance
		if camDistance ~= nil then
			minCamDistance = math.min(minCamDistance, camDistance)
			maxCamDistance = math.max(maxCamDistance, camDistance)
		end
		local fov = frame.fov
		if fov ~= nil then
			minFov = math.min(minFov, fov)
			maxFov = math.max(maxFov, fov)
		end
		if frame.replayed >= 0 then
			maxSimReplay = math.max(maxSimReplay, frame.simMs or 0)
		else
			maxSimOther = math.max(maxSimOther, frame.simMs or 0)
		end
		dtSum += frame.dt
		if frame.steps > 0 then
			tickDtSum += frame.dt
			tickFrames += 1
		else
			idleDtSum += frame.dt
			idleFrames += 1
		end
		maxCorrection = math.max(maxCorrection, frame.correction)
		if i > 1 then
			maxCorrectionJump = math.max(maxCorrectionJump, frame.correction - recorder.frames[i - 1].correction)
		end
		if frame.replayed >= 0 then
			snapshots += 1
			maxReplayed = math.max(maxReplayed, frame.replayed)
		end
	end

	return {
		frames = #recorder.frames,
		ticks = #recorder.ticks,
		meanFps = if dtSum > 0 then #recorder.frames / dtSum else 0,
		meanDtTickFrames = if tickFrames > 0 then tickDtSum / tickFrames else 0,
		meanDtIdleFrames = if idleFrames > 0 then idleDtSum / idleFrames else 0,
		period2X = FrameTrace.period2Amplitude(xs),
		period2Y = FrameTrace.period2Amplitude(ys),
		period2Z = FrameTrace.period2Amplitude(zs),
		period2Yaw = FrameTrace.period2Amplitude(FrameTrace.unwrapAngles(yaws)),
		kart = FrameTrace.speedStats(recorder.frames, "kart", minSpeed),
		cam = FrameTrace.speedStats(recorder.frames, "cam", minSpeed),
		maxCorrection = maxCorrection,
		maxCorrectionJump = maxCorrectionJump,
		snapshots = snapshots,
		maxReplayed = maxReplayed,
		camMaxVelocityStep = FrameTrace.maxVelocityStep(recorder.frames, "cam"),
		kartMaxVelocityStep = FrameTrace.maxVelocityStep(recorder.frames, "kart"),
		foreignCamWrites = foreignCamWrites,
		minCamDistance = if minCamDistance == math.huge then 0 else minCamDistance,
		maxCamDistance = maxCamDistance,
		minFov = if minFov == math.huge then 0 else minFov,
		maxFov = maxFov,
		maxSimMsReplayFrames = maxSimReplay,
		maxSimMsOtherFrames = maxSimOther,
	}
end

return table.freeze(FrameTrace)
