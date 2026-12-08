--!strict
-- tests/CameraHighFps.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Drives the client frame pipeline (FixedStep -> interpolation -> CorrectionSpring -> CameraNormal)
-- at 540 FPS and 60 FPS, including published-server correction bursts, and guards the 120 Hz solver
-- against tick-to-tick chatter.

local ServerInputBuffer = require("../src/shared/net/ServerInputBuffer")
local CameraNormal = require("../src/shared/camera/CameraNormal")
local CorrectionSpring = require("../src/shared/net/CorrectionSpring")
local FixedStep = require("../src/shared/sim/FixedStep")
local FrameTrace = require("../src/shared/camera/FrameTrace")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local ReconciliationSmoother = require("../src/shared/net/ReconciliationSmoother")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat
type RayHit = KartSolver.RayHit

export type TestCase = {
	name: string,
	fn: () -> (),
}

local SPEED = 25.0 -- m/s, also the engine maximum fed to the camera
local DURATION = 4.0
local SETTLE_SEC = 2.5
-- Largest one-frame camera velocity change tolerated at 540 FPS, m/s
local MAX_VELOCITY_STEP = 1.5
-- The same while correcting 1.5 m errors: the spring's first-frame acceleration is omega^2 * error, so the
-- 0.12 s decay chosen for 150 ms ping (omega 30) allows twice the old limit. A discontinuity is far above it.
local MAX_BURST_VELOCITY_STEP = 3.0

type MotionSample = { speed: number, yawRate: number, pitch: number, skid: number }
type Motion = (t: number) -> MotionSample
type Pose = { pos: Vec3, yaw: number, pitch: number, speed: number, skid: number, vel: Vec3 }
type SmootherKind = "spring" | "exponential"
-- Periodic server corrections of min..max metres in random directions.
type Corrections = { hz: number, min: number, max: number, seed: number }
type Options = {
	interpolate: boolean?,
	motion: Motion?,
	corrections: Corrections?,
	smoother: SmootherKind?,
}

type CameraFrame = {
	t: number,
	dt: number,
	cam: Vec3,
	target: Vec3,
	kart: Vec3,
	heading: Vec3,
	speed: number,
}

local function steady(_t: number): MotionSample
	return { speed = SPEED, yawRate = 0.3, pitch = 0, skid = 0 }
end

-- Curves both ways, climbs and drops, skids, and passes the engine maximum as under nitro.
local function varied(t: number): MotionSample
	return {
		speed = 22.5 + 12.5 * math.sin(0.9 * t),
		yawRate = 0.8 * math.sin(1.3 * t),
		pitch = 0.25 * math.sin(1.1 * t),
		skid = 0.5 * math.sin(1.7 * t),
	}
end

local function rotationOf(pose: Pose): Quat
	return Math3D.quatMul(
		Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, pose.yaw),
		Math3D.quatFromAxisAngle({ x = 1, y = 0, z = 0 }, -pose.pitch)
	)
end

local function randomStream(seed: number): () -> number
	local value = seed
	return function(): number
		value = (value * 48271) % 2147483647
		return value / 2147483647
	end
end

type Smoother = {
	peek: (pos: Vec3, rot: Quat) -> (Vec3, Quat),
	record: (beforePos: Vec3, beforeRot: Quat, pos: Vec3, rot: Quat, velBefore: Vec3, velAfter: Vec3) -> (),
	draw: (dt: number, pos: Vec3, rot: Quat) -> (Vec3, Quat),
}

local function makeSmoother(kind: SmootherKind): Smoother
	if kind == "spring" then
		local state = CorrectionSpring.new()
		return {
			peek = function(pos: Vec3, rot: Quat): (Vec3, Quat)
				return CorrectionSpring.apply(state, pos, rot)
			end,
			record = function(beforePos: Vec3, beforeRot: Quat, pos: Vec3, rot: Quat, velBefore: Vec3, velAfter: Vec3)
				CorrectionSpring.recordCorrection(state, beforePos, beforeRot, pos, rot, velBefore, velAfter)
			end,
			draw = function(dt: number, pos: Vec3, rot: Quat): (Vec3, Quat)
				CorrectionSpring.step(state, dt)
				return CorrectionSpring.apply(state, pos, rot)
			end,
		}
	end
	local state = ReconciliationSmoother.new()
	return {
		peek = function(pos: Vec3, rot: Quat): (Vec3, Quat)
			return ReconciliationSmoother.apply(state, pos, rot)
		end,
		record = function(beforePos: Vec3, beforeRot: Quat, pos: Vec3, rot: Quat, _velBefore: Vec3, _velAfter: Vec3)
			ReconciliationSmoother.recordCorrection(state, beforePos, beforeRot, pos, rot)
		end,
		draw = function(dt: number, pos: Vec3, rot: Quat): (Vec3, Quat)
			ReconciliationSmoother.decay(state, dt)
			return ReconciliationSmoother.apply(state, pos, rot)
		end,
	}
end

local function runPipeline(nextDt: (frame: number) -> number, options: Options?): { CameraFrame }
	local opts: Options = options or {}
	local motion: Motion = opts.motion or steady
	local interpolate = opts.interpolate ~= false
	local stepper = FixedStep.new()
	local smoother = makeSmoother(opts.smoother or "spring")
	local camera = CameraNormal.createState()
	local start = motion(0)
	local sim: Pose = {
		pos = { x = 0, y = 0.3, z = 0 },
		yaw = 0,
		pitch = start.pitch,
		speed = start.speed,
		skid = start.skid,
		vel = { x = 0, y = 0, z = start.speed },
	}
	local prev: Pose = sim
	local curr: Pose = sim
	local frames: { CameraFrame } = {}
	local t = 0.0
	local frame = 0
	local ticks = 0
	local corrections = opts.corrections
	local random = randomStream(if corrections then corrections.seed else 1)
	local nextCorrection = 1.0
	local posError: Vec3 = { x = 0, y = 0, z = 0 }
	local yawError = 0.0

	local function interpolated(alpha: number): (Vec3, Quat, Vec3)
		return Math3D.vecLerp(prev.pos, curr.pos, alpha),
			Math3D.quatSlerp(rotationOf(prev), rotationOf(curr), alpha),
			Math3D.vecLerp(prev.vel, curr.vel, alpha)
	end

	while t < DURATION do
		frame += 1
		local dt = nextDt(frame)
		t += dt

		if corrections ~= nil and t >= nextCorrection then
			nextCorrection += 1 / corrections.hz
			local alpha = stepper:getAlpha()
			local pos, rot, velBefore = interpolated(alpha)
			local beforePos, beforeRot = smoother.peek(pos, rot)

			local size = corrections.min + (corrections.max - corrections.min) * random()
			local angle = random() * 2 * math.pi
			local direction: Vec3 = { x = math.cos(angle), y = 0, z = math.sin(angle) }
			-- Keep the prediction near the true path instead of random-walking away from it
			if Math3D.len(Math3D.add(posError, Math3D.scale(direction, size))) > 0.9 then
				direction = Math3D.normalize(Math3D.scale(posError, -1), direction)
			end
			local shift = Math3D.scale(direction, size)
			posError = Math3D.add(posError, shift)
			local yawShift = (random() - 0.5) * 0.04
			if math.abs(yawError + yawShift) > 0.04 then
				yawShift = -yawShift
			end
			yawError += yawShift

			local function moved(pose: Pose): Pose
				local copy = table.clone(pose)
				copy.pos = Math3D.add(pose.pos, shift)
				copy.yaw = pose.yaw + yawShift
				return copy
			end
			prev = moved(prev)
			curr = moved(curr)
			sim = curr

			local newPos, newRot, velAfter = interpolated(alpha)
			smoother.record(beforePos, beforeRot, newPos, newRot, velBefore, velAfter)
		end

		stepper:advance(dt, function(fixedDt: number)
			ticks += 1
			prev = sim
			local m = motion(ticks * fixedDt)
			local nextPose: Pose = {
				pos = sim.pos,
				yaw = sim.yaw + m.yawRate * fixedDt,
				pitch = m.pitch,
				speed = m.speed,
				skid = m.skid,
				vel = sim.vel,
			}
			nextPose.vel = Math3D.quatRotateVec(rotationOf(nextPose), { x = 0, y = 0, z = m.speed })
			nextPose.pos = Math3D.add(sim.pos, Math3D.scale(nextPose.vel, fixedDt))
			sim = nextPose
			curr = sim
		end)

		local alpha = if interpolate then stepper:getAlpha() else 1.0
		local interpPos, interpRot = interpolated(alpha)
		local speed = prev.speed + (curr.speed - prev.speed) * alpha
		local pos, rot = smoother.draw(dt, interpPos, interpRot)
		local out = CameraNormal.step(camera, {
			kartPos = pos,
			kartRot = rot,
			speedMps = speed,
			engineMaxSpeed = SPEED,
			visualSkidRotation = prev.skid + (curr.skid - prev.skid) * alpha,
			lookBack = false,
			exploding = false,
			raycast = nil,
		}, dt, KartTuning.camera, KartTuning.camera.presets.Standard)
		local forward = Math3D.quatRotateVec(rot, { x = 0, y = 0, z = 1 })
		table.insert(frames, {
			t = t,
			dt = dt,
			cam = out.position,
			target = out.target,
			kart = CameraNormal.pointToRoblox(pos),
			-- STK -> Roblox axis flip, as in RobloxWorldQuery.stkPoseToRobloxCFrame
			heading = { x = forward.x, y = forward.y, z = -forward.z },
			speed = speed,
		})
	end

	return frames
end

local function constantDt(fps: number): (number) -> number
	return function(_frame: number): number
		return 1 / fps
	end
end

local function jitteredDt(fps: number, amount: number): (number) -> number
	return function(frame: number): number
		return (1 / fps) * (1 + amount * math.sin(frame * 12.9898))
	end
end

-- Camera and kart must move forward on every frame, at a speed inside [low, high] times the kart's.
local function assertSmooth(frames: { CameraFrame }, label: string, low: number?, high: number?)
	local measured = 0
	for i = 2, #frames do
		local previous = frames[i - 1]
		local current = frames[i]
		if current.t > SETTLE_SEC then
			for _, track in { "cam", "kart" } do
				local a = if track == "cam" then previous.cam else previous.kart
				local b = if track == "cam" then current.cam else current.kart
				local dx = b.x - a.x
				local dz = b.z - a.z
				local forward = dx * current.heading.x + dz * current.heading.z
				assert(
					forward > 0,
					string.format("%s: %s did not advance at t=%.4f (%g)", label, track, current.t, forward)
				)
				local ratio = math.sqrt(dx * dx + dz * dz) / current.dt / current.speed
				assert(
					ratio > (low or 0.85) and ratio < (high or 1.15),
					string.format("%s: %s speed ratio %.3f at t=%.4f", label, track, ratio, current.t)
				)
			end
			measured += 1
		end
	end
	assert(measured > 50, label .. ": not enough measured frames")
end

local function maxCameraVelocityStep(frames: { CameraFrame }): number
	local largest = 0.0
	for i = 3, #frames do
		if frames[i].t > SETTLE_SEC then
			local now = Math3D.scale(Math3D.sub(frames[i].cam, frames[i - 1].cam), 1 / frames[i].dt)
			local before = Math3D.scale(Math3D.sub(frames[i - 1].cam, frames[i - 2].cam), 1 / frames[i - 1].dt)
			largest = math.max(largest, Math3D.len(Math3D.sub(now, before)))
		end
	end
	return largest
end

local function frameAt(frames: { CameraFrame }, t: number): CameraFrame
	for _, frame in frames do
		if math.abs(frame.t - t) < 1e-6 then
			return frame
		end
	end
	error(string.format("no frame at t=%.4f", t))
end

local function makeFlatPlaneWorld(): KartSolver.WorldQuery
	return {
		raycast = function(origin: Vec3, dir: Vec3, length: number): RayHit?
			if math.abs(dir.y) < 1e-9 then
				return nil
			end
			local t = -origin.y / dir.y
			if t >= 0 and t <= length then
				return {
					distance = t,
					point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
					normal = { x = 0, y = 1, z = 0 },
				}
			end
			return nil
		end,
	}
end

-- Amplitude limits below which a 60 Hz buzz is not visible from the chase camera.
local MAX_PERIOD2_METERS = 0.002
local MAX_PERIOD2_RAD = 0.001

local function assertNoChatter(states: { KartSolver.KartState }, inputs: { KartSolver.KartInput }, contact: boolean)
	local world = makeFlatPlaneWorld()
	local series: { { x: { number }, y: { number }, z: { number }, yaw: { number } } } = {}
	local participants: { KartSolver.CollisionParticipant } = {}
	for i, state in states do
		series[i] = { x = {}, y = {}, z = {}, yaw = {} }
		participants[i] = { id = i, state = state }
	end
	local contacts = 0
	for tick = 1, 600 do
		for i, state in states do
			KartSolver.step(state, inputs[i], world, FixedStep.FIXED_DT)
		end
		if contact then
			contacts += KartSolver.resolveKartKartCollisions(participants)
		end
		if tick > 240 then
			for i, state in states do
				local fwd = Math3D.quatRotateVec(state.rot, { x = 0, y = 0, z = 1 })
				table.insert(series[i].x, state.pos.x)
				table.insert(series[i].y, state.pos.y)
				table.insert(series[i].z, state.pos.z)
				table.insert(series[i].yaw, math.atan2(fwd.x, fwd.z))
			end
		end
	end
	if contact then
		assert(contacts > 0, "contact scenario never collided")
	end
	for i, s in series do
		local x = FrameTrace.period2Amplitude(s.x)
		local y = FrameTrace.period2Amplitude(s.y)
		local z = FrameTrace.period2Amplitude(s.z)
		local yaw = FrameTrace.period2Amplitude(FrameTrace.unwrapAngles(s.yaw))
		local report = string.format("kart %d period-2 amplitude x=%.5f y=%.5f z=%.5f yaw=%.5f", i, x, y, z, yaw)
		assert(x < MAX_PERIOD2_METERS and y < MAX_PERIOD2_METERS and z < MAX_PERIOD2_METERS, report)
		assert(yaw < MAX_PERIOD2_RAD, report)
	end
end

local function drive(steer: number): KartSolver.KartInput
	return { accel = 1, brake = false, steer = steer, drift = false, nitro = false }
end

type NetScenario = {
	latency: number, -- one-way, ticks
	jitter: number, -- extra upstream delay, 0..jitter ticks
	clientStride: number, -- ticks per client frame (2 = 60 FPS, 1 = 120+ FPS)
	serverPhase: number, -- which tick parity the server Heartbeat runs on
}

-- Constant-speed prediction loop measured in ticks of travel: position == the tick it represents.
-- The client reconciles at the start of a frame, then steps and sends every 4 or 5 ticks; the
-- server simulates two ticks per Heartbeat and snapshots every four. Returns the largest
-- correction after warm-up.
local function largestCorrection(ackMode: "latestPacket" | "buffer", net: NetScenario): number
	local buffered = ServerInputBuffer.new()
	local packets: { { packet: any, arrives: number } } = {}
	local snapshots: { { pos: number, ack: number, arrives: number } } = {}
	local frames: { any } = {}
	local serverTick = 0
	local latestSeq = 0
	local clientSeq = 0
	local clientPos = 0
	local nextSend = 1
	local sent = 0
	local largest = 0
	local input = { accel = 1, brake = false, steer = 0, drift = false }
	for tick = 1, 2400 do
		if tick % net.clientStride == 0 then
			while snapshots[1] ~= nil and snapshots[1].arrives <= tick do
				local snapshot = table.remove(snapshots, 1) :: { pos: number, ack: number, arrives: number }
				local reconciled = snapshot.pos + math.max(0, clientSeq - snapshot.ack)
				if tick > 960 then
					largest = math.max(largest, math.abs(reconciled - clientPos))
				end
				clientPos = reconciled
			end
			for _ = 1, net.clientStride do
				clientSeq += 1
				table.insert(frames, { seq = clientSeq, input = input })
				if #frames > 32 then
					table.remove(frames, 1)
				end
			end
			clientPos += net.clientStride
			if clientSeq >= nextSend then
				sent += 1
				local delay = net.latency + (sent * 7) % (net.jitter + 1)
				local packet = { newestSeq = clientSeq, clientTimeMs = 0, frames = table.clone(frames) }
				table.insert(packets, { packet = packet, arrives = tick + delay })
				nextSend = clientSeq + 4 + sent % 2
			end
		end
		while packets[1] ~= nil and packets[1].arrives <= tick do
			local arrived = table.remove(packets, 1) :: { packet: any, arrives: number }
			latestSeq = math.max(latestSeq, arrived.packet.newestSeq)
			ServerInputBuffer.receive(buffered, arrived.packet, serverTick, 0)
		end
		if tick % 2 == net.serverPhase then
			for _ = 1, 2 do
				serverTick += 1
				ServerInputBuffer.consume(buffered, serverTick)
			end
			if serverTick % 4 == 0 then
				local ack = if ackMode == "buffer" then ServerInputBuffer.ackSeq(buffered, serverTick) else latestSeq
				table.insert(snapshots, { pos = serverTick, ack = ack, arrives = tick + net.latency })
			end
		end
	end
	return largest
end

local tests: { TestCase } = {
	{
		name = "tick-tagged inputs remove snapshot-rate prediction pulses",
		fn = function()
			local lan = { latency = 3, jitter = 3, clientStride = 1, serverPhase = 0 }
			local before = largestCorrection("latestPacket", lan)
			assert(before >= 2, string.format("acknowledging the latest packet should pulse (got %g ticks)", before))
			for _, latency in { 0, 3, 12 } do
				for _, stride in { 1, 2 } do
					for _, phase in { 0, 1 } do
						local net = { latency = latency, jitter = 3, clientStride = stride, serverPhase = phase }
						local after = largestCorrection("buffer", net)
						assert(
							after == 0,
							string.format("latency %d stride %d phase %d: %g ticks", latency, stride, phase, after)
						)
					end
				end
			end
		end,
	},
	{
		name = "server debt shed advances the acknowledged tick at once",
		fn = function()
			local buffered = ServerInputBuffer.new()
			assert(ServerInputBuffer.ackSeq(buffered, 500) == 0, "no input yet")
			local input = { accel = 1, brake = false, steer = 0, drift = false }
			local packet = { newestSeq = 101, clientTimeMs = 0, frames = { { seq = 101, input = input } } }
			ServerInputBuffer.receive(buffered, packet, 40, 0)
			local ack = ServerInputBuffer.ackSeq(buffered, 46)
			ServerInputBuffer.shift(buffered, 8)
			assert(ServerInputBuffer.ackSeq(buffered, 46) == ack + 8, "ack follows the shed")
		end,
	},
	{
		name = "540 FPS camera advances on every frame at kart speed, including zero-tick frames",
		fn = function()
			assertSmooth(runPipeline(constantDt(540)), "540 FPS")
		end,
	},
	{
		name = "60 FPS camera advances on every frame at kart speed",
		fn = function()
			assertSmooth(runPipeline(constantDt(60)), "60 FPS")
		end,
	},
	{
		name = "jittered 540 FPS frame pacing keeps camera motion monotonic",
		fn = function()
			assertSmooth(runPipeline(jitteredDt(540, 0.2)), "540 FPS jittered")
		end,
	},
	{
		name = "60 and 540 FPS trajectories agree within 1 cm through curves, slopes, skid and boost",
		fn = function()
			local fast = runPipeline(constantDt(540), { motion = varied })
			local slow = runPipeline(constantDt(60), { motion = varied })
			local worstCam, worstTarget = 0.0, 0.0
			for step = 120, 238 do
				local a, b = frameAt(fast, step / 60), frameAt(slow, step / 60)
				worstCam = math.max(worstCam, Math3D.len(Math3D.sub(a.cam, b.cam)))
				worstTarget = math.max(worstTarget, Math3D.len(Math3D.sub(a.target, b.target)))
			end
			local report = string.format("camera gap %.5f, target gap %.5f studs", worstCam, worstTarget)
			print("  [camera] 60 vs 540: " .. report)
			assert(worstCam < 0.01 and worstTarget < 0.01, report)
			local step = maxCameraVelocityStep(fast)
			print(string.format("  [camera] 540 FPS varied drive: worst velocity step %.3f m/s", step))
			assert(step < MAX_VELOCITY_STEP, string.format("540 FPS velocity step %.3f m/s", step))
		end,
	},
	{
		name = "published-server correction bursts at 20 and 30 Hz stay smooth at 540 FPS",
		fn = function()
			for _, hz in { 20, 30 } do
				for _, seed in { 7, 1234, 98765 } do
					for pacingIndex, pacing in { constantDt(540), jitteredDt(540, 0.2) } do
						local bursts = { hz = hz, min = 0.3, max = 1.5, seed = seed }
						local frames = runPipeline(pacing, { corrections = bursts })
						local label = string.format("%d Hz seed %d pacing %d", hz, seed, pacingIndex)
						-- drawn speed may briefly run further from true speed while a stiffer spring closes the gap
						assertSmooth(frames, label, 0.35, 1.9)
						local step = maxCameraVelocityStep(frames)
						print(string.format("  [camera] %s: worst velocity step %.3f m/s", label, step))
						assert(step < MAX_BURST_VELOCITY_STEP, string.format("%s: velocity step %.3f m/s", label, step))
					end
				end
			end
		end,
	},
	{
		name = "control: the former exponential residual smoother hitches on the same bursts",
		fn = function()
			local bursts = { hz = 20, min = 0.3, max = 1.5, seed = 1234 }
			local frames = runPipeline(constantDt(540), { corrections = bursts, smoother = "exponential" })
			local step = maxCameraVelocityStep(frames)
			print(string.format("  [camera] exponential smoother: worst velocity step %.3f m/s", step))
			assert(step > 3 * MAX_BURST_VELOCITY_STEP, string.format("harness missed the hitch (%.3f m/s)", step))
		end,
	},
	{
		name = "harness detects missing interpolation as zero-step stutter at 540 FPS",
		fn = function()
			local ok = pcall(assertSmooth, runPipeline(constantDt(540), { interpolate = false }), "no interpolation")
			assert(not ok, "uninterpolated pipeline must fail the smoothness assertion")
		end,
	},
	{
		name = "FrameTrace separates alternating chatter from smooth motion",
		fn = function()
			local chatter: { number } = {}
			local smooth: { number } = {}
			for i = 1, 100 do
				chatter[i] = i * 0.2 + 0.05 * (if i % 2 == 0 then 1 else -1)
				smooth[i] = 0.001 * i * i
			end
			assert(math.abs(FrameTrace.period2Amplitude(chatter) - 0.05) < 1e-9, "chatter amplitude")
			assert(FrameTrace.period2Amplitude(smooth) < 1e-9, "smooth series")
			local unwrapped = FrameTrace.unwrapAngles({ 3.1, -3.1 })
			assert(math.abs(unwrapped[2] - (2 * math.pi - 3.1)) < 1e-9, "angle unwrap")
		end,
	},
	{
		name = "120 Hz solver has no tick-to-tick chatter on a flat plane",
		fn = function()
			local profile = KartTuning.buildProfileForKart("tux", "best")
			local state = KartSolver.createState(profile, { x = 0, y = 0.30, z = 0 }, 0)
			assertNoChatter({ state }, { drive(0.3) }, false)
		end,
	},
	{
		name = "120 Hz solver has no tick-to-tick chatter during sustained kart-kart contact",
		fn = function()
			local profile = KartTuning.buildProfileForKart("tux", "best")
			local a = KartSolver.createState(profile, { x = -0.6, y = 0.30, z = 0 }, 0)
			local b = KartSolver.createState(profile, { x = 0.6, y = 0.30, z = 0 }, 0)
			assertNoChatter({ a, b }, { drive(0.15), drive(-0.15) }, true)
		end,
	},
}

return tests
