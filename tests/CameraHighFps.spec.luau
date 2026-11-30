--!strict
-- tests/CameraHighFps.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Drives the client frame pipeline (FixedStep -> interpolation -> ReconciliationSmoother ->
-- ChaseCamera) at 540 FPS and 60 FPS, and guards the 120 Hz solver against tick-to-tick chatter.

local ChaseCamera = require("../src/shared/camera/ChaseCamera")
local FixedStep = require("../src/shared/sim/FixedStep")
local FrameTrace = require("../src/shared/camera/FrameTrace")
local InputAckClock = require("../src/shared/net/InputAckClock")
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

local SPEED = 25.0 -- m/s
local YAW_RATE = 0.3 -- rad/s
local DURATION = 4.0
local SETTLE_SEC = 2.5
local CORRECTION_AT = 3.0
local CORRECTION_WINDOW = 0.6
local CORRECTION_METERS = 0.5

local comfortCfg = {
	deadzone = KartTuning.camera.verticalDeadzoneStuds,
	tau = KartTuning.camera.verticalTauSec,
	maxVel = KartTuning.camera.verticalMaxVelStudsPerSec,
	lookSmoothSec = KartTuning.camera.lookTargetSmoothSec,
}

type Pose = { pos: Vec3, yaw: number }

type CameraFrame = {
	t: number,
	dt: number,
	cam: Vec3,
	heading: Vec3,
}

local function yawQuat(yaw: number): Quat
	return { w = math.cos(yaw * 0.5), x = 0, y = math.sin(yaw * 0.5), z = 0 }
end

local function runPipeline(nextDt: (frame: number) -> number, interpolate: boolean): { CameraFrame }
	local stepper = FixedStep.new()
	local reconciler = ReconciliationSmoother.new()
	local camera = ChaseCamera.createState(KartTuning.camera)
	local sim: Pose = { pos = { x = 0, y = 0.3, z = 0 }, yaw = 0 }
	local prev: Pose = sim
	local curr: Pose = sim
	local frames: { CameraFrame } = {}
	local t = 0.0
	local frame = 0
	local corrected = false

	while t < DURATION do
		frame += 1
		local dt = nextDt(frame)
		t += dt

		if not corrected and t >= CORRECTION_AT - 1e-9 then
			corrected = true
			local alpha = stepper:getAlpha()
			local before =
				ReconciliationSmoother.apply(reconciler, Math3D.vecLerp(prev.pos, curr.pos, alpha), yawQuat(curr.yaw))
			local shift = {
				x = math.sin(sim.yaw) * CORRECTION_METERS,
				y = 0,
				z = math.cos(sim.yaw) * CORRECTION_METERS,
			}
			prev = { pos = Math3D.add(prev.pos, shift), yaw = prev.yaw }
			curr = { pos = Math3D.add(curr.pos, shift), yaw = curr.yaw }
			sim = curr
			ReconciliationSmoother.recordCorrection(
				reconciler,
				before,
				yawQuat(curr.yaw),
				Math3D.vecLerp(prev.pos, curr.pos, alpha),
				yawQuat(curr.yaw)
			)
		end

		stepper:advance(dt, function(fixedDt: number)
			prev = sim
			local yaw = sim.yaw + YAW_RATE * fixedDt
			sim = {
				pos = {
					x = sim.pos.x + math.sin(yaw) * SPEED * fixedDt,
					y = sim.pos.y,
					z = sim.pos.z + math.cos(yaw) * SPEED * fixedDt,
				},
				yaw = yaw,
			}
			curr = sim
		end)

		local alpha = if interpolate then stepper:getAlpha() else 1.0
		local interpPos = Math3D.vecLerp(prev.pos, curr.pos, alpha)
		local interpRot = Math3D.quatSlerp(yawQuat(prev.yaw), yawQuat(curr.yaw), alpha)
		ReconciliationSmoother.decay(reconciler, dt)
		local pos, rot = ReconciliationSmoother.apply(reconciler, interpPos, interpRot)
		local fwd = Math3D.quatRotateVec(rot, { x = 0, y = 0, z = 1 })
		-- STK -> Roblox axis flip, as in RobloxWorldQuery.stkPoseToRobloxCFrame.
		local look = { x = fwd.x, y = fwd.y, z = -fwd.z }
		local out = ChaseCamera.step(camera, {
			kartPos = { x = pos.x, y = pos.y, z = -pos.z },
			kartLook = look,
			speedMps = SPEED,
			maxSpeedMps = SPEED,
			skidYaw = 0,
			lookBack = false,
			distanceScale = 1,
			heightOffset = 0,
			partnerPos = nil,
		}, dt, KartTuning.camera, comfortCfg)
		table.insert(frames, { t = t, dt = dt, cam = out.camPos, heading = look })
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

local function assertSmooth(frames: { CameraFrame }, label: string)
	local measured = 0
	for i = 2, #frames do
		local previous = frames[i - 1]
		local current = frames[i]
		if current.t > SETTLE_SEC then
			local dx = current.cam.x - previous.cam.x
			local dz = current.cam.z - previous.cam.z
			local forward = dx * current.heading.x + dz * current.heading.z
			assert(forward > 0, string.format("%s: camera did not advance at t=%.4f (%g)", label, current.t, forward))
			local inCorrection = current.t >= CORRECTION_AT - 0.02 and current.t <= CORRECTION_AT + CORRECTION_WINDOW
			if not inCorrection then
				local ratio = math.sqrt(dx * dx + dz * dz) / current.dt / SPEED
				assert(
					ratio > 0.85 and ratio < 1.15,
					string.format("%s: camera speed ratio %.3f at t=%.4f", label, ratio, current.t)
				)
			end
			measured += 1
		end
	end
	assert(measured > 50, label .. ": not enough measured frames")
end

local function cameraAt(frames: { CameraFrame }, t: number): Vec3
	for _, frame in frames do
		if math.abs(frame.t - t) < 1e-6 then
			return frame.cam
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
local function largestCorrection(ackMode: "latestPacket" | "ackClock", net: NetScenario): number
	local clock = InputAckClock.new()
	local packets: { { seq: number, arrives: number } } = {}
	local snapshots: { { pos: number, ack: number, arrives: number } } = {}
	local serverTick = 0
	local latestSeq = 0
	local clientSeq = 0
	local clientPos = 0
	local nextSend = 1
	local sent = 0
	local largest = 0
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
			clientSeq += net.clientStride
			clientPos += net.clientStride
			if clientSeq >= nextSend then
				sent += 1
				local delay = net.latency + (sent * 7) % (net.jitter + 1)
				table.insert(packets, { seq = clientSeq, arrives = tick + delay })
				nextSend = clientSeq + 4 + sent % 2
			end
		end
		while packets[1] ~= nil and packets[1].arrives <= tick do
			local packet = table.remove(packets, 1) :: { seq: number, arrives: number }
			if packet.seq > latestSeq then
				latestSeq = packet.seq
				InputAckClock.observe(clock, packet.seq, serverTick)
			end
		end
		if tick % 2 == net.serverPhase then
			serverTick += 2
			if serverTick % 4 == 0 then
				local ack = if ackMode == "ackClock" then InputAckClock.ackSeq(clock, serverTick) else latestSeq
				table.insert(snapshots, { pos = serverTick, ack = ack, arrives = tick + net.latency })
			end
		end
	end
	return largest
end

local tests: { TestCase } = {
	{
		name = "InputAckClock removes snapshot-rate prediction pulses",
		fn = function()
			local lan = { latency = 3, jitter = 3, clientStride = 1, serverPhase = 0 }
			local before = largestCorrection("latestPacket", lan)
			assert(before >= 2, string.format("acknowledging the latest packet should pulse (got %g ticks)", before))
			for _, latency in { 0, 3, 12 } do
				for _, stride in { 1, 2 } do
					for _, phase in { 0, 1 } do
						local net = { latency = latency, jitter = 3, clientStride = stride, serverPhase = phase }
						local after = largestCorrection("ackClock", net)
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
		name = "InputAckClock holds a steady offset, drops on late packets and recovers after the window",
		fn = function()
			local lag = InputAckClock.SAFETY_TICKS
			local clock = InputAckClock.new()
			assert(InputAckClock.ackSeq(clock, 500) == 0, "no input yet")
			InputAckClock.observe(clock, 101, 40)
			assert(InputAckClock.ackSeq(clock, 40) == 100 - lag, "ack trails the packet by the safety lag")
			assert(InputAckClock.ackSeq(clock, 46) == 106 - lag, "ack advances with server ticks")
			InputAckClock.observe(clock, 109, 46)
			assert(InputAckClock.ackSeq(clock, 46) == 106 - lag, "an earlier arrival does not move the ack")
			InputAckClock.observe(clock, 100, 50)
			assert(InputAckClock.ackSeq(clock, 50) == 99 - lag, "a late packet pulls the ack back at once")
			for i = 1, InputAckClock.WINDOW_PACKETS do
				InputAckClock.observe(clock, 63 + 50 + i * 4, 50 + i * 4)
			end
			assert(InputAckClock.ackSeq(clock, 400) == 462 - lag, "offset recovers once the late sample expires")
			InputAckClock.shift(clock, 8)
			assert(InputAckClock.ackSeq(clock, 400) == 470 - lag, "server debt shed advances the ack at once")
			InputAckClock.observe(clock, 475, 404)
			assert(InputAckClock.ackSeq(clock, 404) == 474 - lag, "packets after the shed agree with the shift")
		end,
	},
	{
		name = "540 FPS camera advances on every frame at kart speed, including zero-tick frames",
		fn = function()
			assertSmooth(runPipeline(constantDt(540), true), "540 FPS")
		end,
	},
	{
		name = "60 FPS camera advances on every frame at kart speed",
		fn = function()
			assertSmooth(runPipeline(constantDt(60), true), "60 FPS")
		end,
	},
	{
		name = "jittered 540 FPS frame pacing keeps camera motion monotonic",
		fn = function()
			assertSmooth(runPipeline(jitteredDt(540, 0.2), true), "540 FPS jittered")
		end,
	},
	{
		name = "540 FPS and 60 FPS camera trajectories agree at shared timestamps",
		fn = function()
			local fast = runPipeline(constantDt(540), true)
			local slow = runPipeline(constantDt(60), true)
			for _, t in { 2.6, 2.8, 3.0 - 1 / 60, 3.8 } do
				local shared = math.floor(t * 60 + 0.5) / 60
				local gap = Math3D.len(Math3D.sub(cameraAt(fast, shared), cameraAt(slow, shared)))
				assert(gap < 0.05, string.format("trajectory gap %.4f studs at t=%.4f", gap, shared))
			end
		end,
	},
	{
		name = "harness detects missing interpolation as zero-step stutter at 540 FPS",
		fn = function()
			local ok = pcall(assertSmooth, runPipeline(constantDt(540), false), "no interpolation")
			assert(not ok, "uninterpolated pipeline must fail the smoothness assertion")
		end,
	},
	{
		name = "ChaseCamera look-back sits ahead of the kart and releases with the CM_REVERSE snap",
		fn = function()
			local camera = ChaseCamera.createState(KartTuning.camera)
			local input = {
				kartPos = { x = 0, y = 0, z = 0 },
				kartLook = { x = 0, y = 0, z = -1 },
				speedMps = 0,
				maxSpeedMps = SPEED,
				skidYaw = 0,
				lookBack = true,
				distanceScale = 1,
				heightOffset = 0,
				partnerPos = nil,
			}
			local back = ChaseCamera.step(camera, input, 1 / 60, KartTuning.camera, comfortCfg)
			assert(back.camPos.z < 0 and back.lookY == nil, "look-back camera must be in front of the kart")
			input.lookBack = false
			local forward = ChaseCamera.step(camera, input, 1 / 60, KartTuning.camera, comfortCfg)
			assert(forward.camPos.z > 0, "released camera must be behind the kart")
			assert(math.abs(forward.camPos.z - KartTuning.camera.reverseReturnBack) < 1e-9, "reverse return distance")
			assert(camera.offsetY == KartTuning.camera.reverseReturnUp, "reverse return height")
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
