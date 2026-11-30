--!strict
-- tests/KartContactLatency.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Server + predicting client at 100 ms round trip while the player rams an AI kart: contact prediction,
-- reconciliation replay and the render poses, run through the real snapshot protocol.

local FixedStep = require("../src/shared/sim/FixedStep")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local Math3D = require("../src/shared/sim/Math3D")
local ReconciliationSmoother = require("../src/shared/net/ReconciliationSmoother")
local RemoteInterp = require("../src/shared/net/RemoteInterp")
local RemoteKartPrediction = require("../src/shared/net/RemoteKartPrediction")
local Units = require("../src/shared/Units")
local World = require("./support/ContactWorld")

local TICKS = 240
local ONE_WAY_TICKS = 6 -- 50 ms each way, so the client predicts 12 ticks past its newest snapshot
local SNAPSHOT_EVERY = 4 -- 30 Hz
local MAX_OVERLAP_METERS = Units.studsToMeters(0.05)
local PLAYER_ID = 1
local AI_ID = -102
local AI_SID = "ai_2"
local START_GAP = 8.0

local tests = {}

type Scenario = {
	name: string,
	playerSpeed: number,
	aiSpeed: number,
	aiAccel: number,
	aiBrake: boolean,
}

type Result = {
	contactTicks: number,
	worstClientOverlap: number,
	worstBlendOverlap: number,
	worstInterpOnlyOverlap: number,
	worstCorrection: number,
	worstRemoteError: number,
	firstPredictedFlipTick: number?,
	firstServerFlipTick: number?,
}

-- True when the order along the approach (+Z) flips while the karts are closer sideways than one kart width.
-- Swapping order a full width apart is driving around after STK's ram side impulse, not passing through.
local function droveThrough(prevPlayer: Math3D.Vec3, prevAi: Math3D.Vec3, player: Math3D.Vec3, ai: Math3D.Vec3): boolean
	if (prevAi.z - prevPlayer.z > 0.0) == (ai.z - player.z > 0.0) then
		return false
	end
	return math.abs(ai.x - player.x) < 0.95 * KartTuning.buildProfileForKart("tux", "best").width
end

local function holdBoost(state: KartSolver.KartState, target: number)
	local add = math.max(0.0, target - state.profile.maxSpeed)
	MaxSpeed.increaseMaxSpeed(state.maxSpeedState, "ZIPPER", add, KartTuning.zipper.force, TICKS, 0)
end

-- SAT overlap of two rendered poses, using the solver's own box test.
local function renderedOverlap(a: RemoteKartPrediction.Pose, b: RemoteKartPrediction.Pose): number
	local prof = KartTuning.buildProfileForKart("tux", "best")
	local sa = KartSolver.createState(prof, a.pos, 0)
	local sb = KartSolver.createState(prof, b.pos, 0)
	sa.rot = a.rot
	sb.rot = b.rot
	return KartSolver.measureMaxKartPenetration({ { id = 1, state = sa }, { id = 2, state = sb } })
end

local function remoteState(state: KartSolver.KartState, input: KartSolver.KartInput): GreyboxProtocol.RemoteKartState
	return {
		id = AI_SID,
		kartId = "tux",
		pos = { state.pos.x, state.pos.y, state.pos.z },
		rot = { state.rot.w, state.rot.x, state.rot.y, state.rot.z },
		linVel = { state.linVel.x, state.linVel.y, state.linVel.z },
		speed = state.speed,
		steer = state.steer,
		attachmentType = state.attachmentType,
		plungerFaceTicks = 0,
		timedImpulseTicks = state.timedImpulseTicks,
		isSquashed = false,
		skidState = state.skid.state,
		nitroActive = state.nitro.active,
		rank = 2,
		heldAccel = input.accel,
		heldBrake = input.brake,
	}
end

local function run(scenario: Scenario, solverRemotes: boolean): Result
	local dt = FixedStep.FIXED_DT
	local aiInput = World.input(scenario.aiAccel, scenario.aiBrake, false)
	local playerInput = World.input(1.0, false, true)
	local function makePair(): (KartSolver.KartState, KartSolver.KartState)
		local p = World.makeKart(0, 0, 0, scenario.playerSpeed)
		KartSolver.addNitro(p, p.nitro.maxEnergy)
		return p, World.makeKart(0, START_GAP, 0, scenario.aiSpeed)
	end
	local serverPlayer, serverAi = makePair()
	local localState = makePair()

	local store = RemoteKartPrediction.new("best")
	RemoteKartPrediction.sync(store, { remoteState(serverAi, aiInput) })
	local interp = RemoteInterp.createBuffer()
	local localSmoother = ReconciliationSmoother.new()
	local query: KartSolver.WorldQuery? = if solverRemotes then World.query else nil

	local serverAiAt: { Math3D.Vec3 } = {}
	local clientLocalAt: { Math3D.Vec3 } = {}
	local inFlight: { { arriveTick: number, serverTick: number, payload: buffer } } = {}
	local result: Result = {
		contactTicks = 0,
		worstClientOverlap = 0.0,
		worstBlendOverlap = 0.0,
		worstInterpOnlyOverlap = 0.0,
		worstCorrection = 0.0,
		worstRemoteError = 0.0,
		firstPredictedFlipTick = nil,
		firstServerFlipTick = nil,
	}
	local clientAiAt: { Math3D.Vec3 } = {}

	local function clientTick(countContact: boolean)
		holdBoost(localState, scenario.playerSpeed)
		KartSolver.step(localState, playerInput, World.query, dt)
		RemoteKartPrediction.advance(store, dt, localState.pos, query)
		local participants = RemoteKartPrediction.buildParticipants(store, PLAYER_ID, localState)
		local count, hitPairs, residual = KartSolver.resolveKartKartPenetration(participants)
		KartSolver.applyKartKartEffects(hitPairs, { numKarts = #participants, applyAttachments = false })
		if countContact and count > 0 then
			result.contactTicks += 1
		end
		result.worstClientOverlap = math.max(result.worstClientOverlap, residual)
	end

	for tick = 1, TICKS do
		-- Server: input produced at client tick N is applied at server tick N, one way later
		local serverTick = tick - ONE_WAY_TICKS
		if serverTick >= 1 then
			holdBoost(serverPlayer, scenario.playerSpeed)
			KartSolver.step(serverPlayer, playerInput, World.query, dt)
			KartSolver.step(serverAi, aiInput, World.query, dt)
			KartSolver.resolveKartKartCollisions({
				{ id = PLAYER_ID, state = serverPlayer },
				{ id = AI_ID, state = serverAi },
			})
			serverAiAt[serverTick] = { x = serverAi.pos.x, y = serverAi.pos.y, z = serverAi.pos.z }
			if serverTick % SNAPSHOT_EVERY == 0 then
				local payload = GreyboxProtocol.packSnapshot(
					serverTick,
					serverTick,
					0,
					KartSolver.captureNetState(serverPlayer),
					"",
					{ remoteState(serverAi, aiInput) },
					tick * dt
				)
				table.insert(
					inFlight,
					{ arriveTick = tick + ONE_WAY_TICKS, serverTick = serverTick, payload = payload }
				)
			end
		end

		-- Client: reconcile, replaying the unacknowledged inputs
		while #inFlight > 0 and inFlight[1].arriveTick <= tick do
			local msg = table.remove(inFlight, 1) :: { arriveTick: number, serverTick: number, payload: buffer }
			local snap = GreyboxProtocol.unpackSnapshot(msg.payload, nil)
			assert(snap ~= nil and snap.remoteKarts ~= nil, "snapshot failed to unpack")
			local packet = snap :: GreyboxProtocol.TelemetryPacket
			local remotes = packet.remoteKarts :: { GreyboxProtocol.RemoteKartState }
			local beforeRemotes = RemoteKartPrediction.captureRendered(store, 1.0)
			local beforePos, beforeRot = ReconciliationSmoother.apply(localSmoother, localState.pos, localState.rot)
			RemoteKartPrediction.sync(store, remotes)
			RemoteInterp.push(interp, {
				serverTime = packet.serverTime or 0.0,
				pos = { x = remotes[1].pos[1], y = remotes[1].pos[2], z = remotes[1].pos[3] },
				rot = { w = remotes[1].rot[1], x = remotes[1].rot[2], y = remotes[1].rot[3], z = remotes[1].rot[4] },
				speed = remotes[1].speed,
				steer = remotes[1].steer,
			})
			local uncorrected = localState.pos
			KartSolver.applyNetState(localState, packet.netState)
			RemoteKartPrediction.resetToSnapshotBase(store)
			for _ = msg.serverTick + 1, tick - 1 do
				clientTick(false)
			end
			RemoteKartPrediction.recordCorrections(store, beforeRemotes, 1.0)
			ReconciliationSmoother.recordCorrection(localSmoother, beforePos, beforeRot, localState.pos, localState.rot)
			if tick - 1 > msg.serverTick then
				result.worstCorrection =
					math.max(result.worstCorrection, Math3D.len(Math3D.sub(localState.pos, uncorrected)))
			end
		end

		clientTick(true)
		clientLocalAt[tick] = { x = localState.pos.x, y = localState.pos.y, z = localState.pos.z }
		local predictedAi = store.states[AI_SID]
		clientAiAt[tick] = { x = predictedAi.pos.x, y = predictedAi.pos.y, z = predictedAi.pos.z }
		local crossed = tick > 1
			and droveThrough(clientLocalAt[tick - 1], clientAiAt[tick - 1], clientLocalAt[tick], clientAiAt[tick])
		if crossed and result.firstPredictedFlipTick == nil then
			result.firstPredictedFlipTick = tick
		end

		-- Render
		ReconciliationSmoother.decay(localSmoother, dt)
		RemoteKartPrediction.decaySmoothers(store, dt)
		local localPos, localRot = ReconciliationSmoother.apply(localSmoother, localState.pos, localState.rot)
		local localPose = { pos = localPos, rot = localRot }
		local predicted = RemoteKartPrediction.predictedPose(store, AI_SID, 1.0)
		local sampled = RemoteInterp.sample(interp, tick * dt - RemoteInterp.DEFAULT_INTERP_DELAY_SEC)
		if predicted ~= nil and sampled ~= nil then
			local interpPose = { pos = sampled.pos, rot = sampled.rot }
			local blended = RemoteKartPrediction.blendRenderPose(interpPose, predicted, localPos)
			result.worstBlendOverlap = math.max(result.worstBlendOverlap, renderedOverlap(localPose, blended))
			result.worstInterpOnlyOverlap =
				math.max(result.worstInterpOnlyOverlap, renderedOverlap(localPose, interpPose))
		end
	end

	-- Compare each predicted tick against where the server's AI kart really was on that tick
	for tick = 1, #serverAiAt do
		local mine = clientLocalAt[tick]
		local aiPos = serverAiAt[tick]
		local crossed = tick > 1 and droveThrough(clientLocalAt[tick - 1], serverAiAt[tick - 1], mine, aiPos)
		if crossed and result.firstServerFlipTick == nil then
			result.firstServerFlipTick = tick
		end
		result.worstRemoteError = math.max(result.worstRemoteError, Math3D.len(Math3D.sub(clientAiAt[tick], aiPos)))
	end
	return result
end

local SCENARIOS: { Scenario } = {}
for _, speed in { 25.0, 35.0 } do
	table.insert(SCENARIOS, {
		name = string.format("%d m/s into a parked AI", speed),
		playerSpeed = speed,
		aiSpeed = 0.0,
		aiAccel = 0.0,
		aiBrake = false,
	})
	table.insert(SCENARIOS, {
		name = string.format("%d m/s into a cruising AI", speed),
		playerSpeed = speed,
		aiSpeed = 12.0,
		aiAccel = 1.0,
		aiBrake = false,
	})
	table.insert(SCENARIOS, {
		name = string.format("%d m/s into a braking AI", speed),
		playerSpeed = speed,
		aiSpeed = 15.0,
		aiAccel = 0.0,
		aiBrake = true,
	})
end

for _, scenario in SCENARIOS do
	table.insert(tests, {
		name = "100 ms latency: " .. scenario.name .. " never tunnels or renders overlapped",
		fn = function()
			local r = run(scenario, true)
			local coasting = run(scenario, false)
			print(
				string.format(
					"  [latency] %s: contacts=%d overlap=%.4f render=%.4f oldRender=%.3f correction=%.3f "
						.. "aiErr=%.3f (coast: aiErr=%.3f correction=%.3f)",
					scenario.name,
					r.contactTicks,
					r.worstClientOverlap,
					r.worstBlendOverlap,
					r.worstInterpOnlyOverlap,
					r.worstCorrection,
					r.worstRemoteError,
					coasting.worstRemoteError,
					coasting.worstCorrection
				)
			)
			assert(r.contactTicks > 0, "never made contact")
			assert(
				r.firstPredictedFlipTick == nil,
				"predicted local passed the predicted AI at tick " .. tostring(r.firstPredictedFlipTick)
			)
			assert(
				r.firstServerFlipTick == nil,
				"predicted local passed the server AI at tick " .. tostring(r.firstServerFlipTick)
			)
			assert(r.worstClientOverlap < MAX_OVERLAP_METERS, "client overlap " .. r.worstClientOverlap)
			assert(r.worstBlendOverlap < MAX_OVERLAP_METERS, "rendered overlap " .. r.worstBlendOverlap)
			assert(
				r.worstCorrection < ReconciliationSmoother.DEFAULT_SNAP_THRESHOLD_METERS,
				"correction would snap: " .. r.worstCorrection
			)
		end,
	})
end

-- Control: the harness has to see the artefact players reported, or the render assertion proves nothing.
table.insert(tests, {
	name = "control: drawing the AI from the interpolation buffer overlaps the predicted local kart",
	fn = function()
		local r = run(SCENARIOS[2], true)
		assert(r.worstInterpOnlyOverlap > 0.3, "interp-only overlap was only " .. r.worstInterpOnlyOverlap)
	end,
})

return tests
