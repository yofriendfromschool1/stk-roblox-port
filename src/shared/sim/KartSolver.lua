--!strict
-- src/shared/sim/KartSolver.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/physics/btKart.cpp:L225-L639, L750-L993,
-- src/karts/kart.cpp:L912-L924, L1216-L1245, L1513-L1529, L2610-L2958 (STK 1.5)
-- Pure-math Luau raycast kart physics solver (zero Roblox API dependencies).

local CannonAnimation = require("./CannonAnimation")
local TrackObjectTuning = require("../track/TrackObjectTuning")
local CheckCannon = require("../race/CheckCannon")
local CheckManager = require("../race/CheckManager")
local ContactNormalFilter = require("./ContactNormalFilter")
local FixedStep = require("./FixedStep")
local Flyable = require("./Flyable")
local ItemEffectState = require("./ItemEffectState")
local ItemTuning = require("../ItemTuning")
local ItemWorld = require("../items/ItemWorld")
local KartTuning = require("../KartTuning")
local Math3D = require("./Math3D")
local MaxSpeed = require("../kart/MaxSpeed")
local Nitro = require("../kart/Nitro")
local RaceState = require("./RaceState")
local Skidding = require("../kart/Skidding")
local Slipstream = require("./Slipstream")
local SurfaceMaterials = require("../track/SurfaceMaterials")

export type Vec3 = Math3D.Vec3
export type Quat = Math3D.Quat
export type SkidControl = Skidding.SkidControl

export type RayHit = {
	distance: number,
	point: Vec3,
	normal: Vec3,
	highTireAdhesion: boolean?,
	surfaceGrip: number?,
	materialName: string?,
}

export type SweepHit = {
	fraction: number,
	point: Vec3,
	normal: Vec3,
	materialName: string?,
}

export type Contact = {
	point: Vec3,
	normal: Vec3,
	depth: number,
	materialName: string?,
	isWheel: boolean,
}

export type WorldQuery = {
	raycast: (origin: Vec3, dir: Vec3, length: number) -> RayHit?,
	sweepChassis: ((center: Vec3, rot: Quat, halfExtents: Vec3, delta: Vec3) -> SweepHit?)?,
	checkChassisOverlap: ((center: Vec3, rot: Quat, halfExtents: Vec3) -> boolean)?,
	updraft: ((pos: Vec3, vel: Vec3, dt: number) -> ())?, -- rising air adds to vel.y (TrackObjectWorld)
}

export type KartInput = {
	accel: number,
	brake: boolean,
	steer: number, -- [-1, +1]: negative = left, positive = right (STK convention)
	drift: boolean,
	nitro: boolean?,
	fire: boolean?,
	lookBack: boolean?,
	skidControl: SkidControl?,
	instantSteer: boolean?,
}

export type WheelState = {
	isInContact: boolean,
	suspensionLength: number,
	rawHitDistance: number,
	compressionRatio: number,
	suspensionRelVel: number,
	clippedInvContactDot: number,
	suspensionForce: number,
	contactPointWS: Vec3,
	contactNormalWS: Vec3,
	hardPointWS: Vec3,
	slipAngleRad: number,
	highTireAdhesion: boolean,
	surfaceGrip: number,
	materialName: string,
	slopeGripMinDot: number?, -- per-surface steep-grip limit (SurfaceMaterials)
	normalHoldTicks: number, -- ticks in a row ContactNormalFilter has held the wheel's raw normal back
}

export type KartRaceState = {
	raceTick: number,
	phase: RaceState.RacePhase,
	lap: number,
	nextCheckpoint: number,
	raceFinished: boolean,
	finishTick: number,
	lapStartTick: number?,
	bestLapTicks: number?,
	startupHasPressed: boolean,
	startupBoostMps: number,
	startupPenaltyTicks: number,
	startupBoostFired: boolean,
	countdownHold: boolean?,
}

export type KartState = {
	profile: KartTuning.KartProfile,
	pos: Vec3,
	prevPos: Vec3,
	rot: Quat,
	linVel: Vec3,
	angVel: Vec3,
	speed: number, -- signed forward speed (m/s)
	steer: number, -- smoothed steer in [-1, +1]
	latchedSkidControl: SkidControl,
	brakeTicks: number,
	numWheelsOnGround: number,
	isOnGround: boolean,
	wheels: { WheelState },
	skid: Skidding.SkidState,
	maxSpeedState: MaxSpeed.MaxSpeedState,
	nitro: Nitro.NitroState,
	slipstream: Slipstream.SlipstreamState,
	race: KartRaceState,
	-- Powerup inventory & PA_FIRE edge trigger (powerup.hpp:L22, kart.cpp:L1643-L1654)
	heldPowerup: number,
	heldPowerupCount: number,
	fireWasDown: boolean,
	-- Attachments & unified item-hit effect state (attachment.cpp:L270-L567, swatter.cpp:L48-L490, explosion_animation.cpp, kart.cpp)
	attachmentType: number,
	attachmentTicksLeft: number,
	attachmentInitialSpeed: number,
	-- Kart id the bomb was passed from, -1 = none (Attachment::m_previous_owner, attachment.cpp:L138, L422, L437).
	-- Server-owned: not on the wire, because clients never predict attachment transfers.
	attachmentPrevOwnerId: number,
	swatterPhase: number,
	swatterAnimTicks: number,
	swatterTargetId: number,
	swatterTargetYawRad: number,
	swatterBombMode: boolean,
	swatterDiscardNow: boolean,
	itemEffect: ItemEffectState.State,
	-- Timed impulses & post-skid alignment rotation (btKart.cpp:L504-L533)
	timedImpulseTicks: number,
	timedImpulsePerSec: Vec3,
	timedRotationTicks: number,
	timedRotationRate: number,
	-- Surface state & collision reaction (kart.cpp:L1709-L1737, L2445-L2460)
	activeMaterialName: string,
	resetTriggered: boolean,
	lastCollisionReaction: SurfaceMaterials.CollisionReaction,
	bounceBackTicks: number,
	-- Last non-overlapping pose for static overlap recovery
	lastSafePos: Vec3,
	lastSafeRot: Quat,
	stuckTicks: number,
	-- Continuous driveline rescue pose (src/tracks/track_sector.cpp:L54-L139)
	lastRescueQuadIdx: number,
	lastRescueBranchIdx: number,
	lastRescuePos: Vec3,
	lastRescueYawRad: number,
	rescueTicks: number,
	-- Team id in team modes (TEAM_RED = 0, TEAM_BLUE = 1; nil in non-team modes).
	team: number?,
	airborneDescentTicks: number,
	-- Where the check lines see the kart "coming from" on the tick a cannon flight ends: STK does not
	-- update a check structure's previous position while a kart is animated (check_structure.cpp:L117-L131),
	-- so the first segment after landing starts at the launch point. Cleared at the start of the next step.
	checkPrevOverride: Vec3?,
	rescueJustFinished: boolean,
	-- AI stuck watchdog & race-wide fastest lap (deterministic, replicated in NetState)
	aiStuckTicks: number,
	fastestLapTicks: number,
	fastestLapKartId: string,
	fastestLapHolderName: string,
	-- Telemetry
	maxSlipAngleRad: number,
	frontSteerAngleRad: number,
	maxCompressionRatio: number,
	depenetrationCount: number,
	chassisSweepHitCount: number,
	-- Per-step output, recomputed by every `step`: chassis touched non-drivable geometry
	-- (Kart::crashed(const Material*), src/karts/kart.cpp:L2334-L2463). Not replicated.
	wallCrashed: boolean,
	gravity: number,
	rngState: number,
}

export type NetIncreaseSnapshot = {
	cat: MaxSpeed.SpeedIncreaseCategory,
	maxAddSpeed: number,
	currentSpeedup: number,
	engineForce: number,
	durationTicks: number,
	fadeOutTicks: number,
}

export type NetState = {
	pos: { number },
	prevPos: { number }?,
	rot: { number },
	linVel: { number },
	angVel: { number },
	steer: number,
	latchedSkidControl: SkidControl,
	brakeTicks: number,
	skidState: Skidding.SkidStateName,
	skidTimeTicks: number,
	skidFactor: number,
	steeringFraction: number,
	visualRotation: number,
	hopHeight: number,
	remainingJumpTime: number,
	bonusReady: boolean,
	currentTier: number,
	nitroEnergy: number,
	minNitroTicks: number,
	energyToMinRatio: number,
	nitroActive: boolean,
	timedImpulseTicks: number,
	timedImpulsePerSec: { number },
	timedRotationTicks: number,
	timedRotationRate: number,
	bounceBackTicks: number,
	stuckTicks: number?,
	airborne: boolean?, -- no wheel in contact: replay must release wall-only hits as the server did
	terrainFraction: number,
	terrainTargetFraction: number,
	terrainFadeTicks: number,
	squashFraction: number?,
	squashTargetFraction: number?,
	squashFadeTicks: number?,
	squashDurationTicks: number?,
	heldPowerup: number?,
	heldPowerupCount: number?,
	fireWasDown: boolean?,
	attachmentType: number?,
	attachmentTicksLeft: number?,
	attachmentInitialSpeed: number?,
	attachmentPrevOwnerId: number?,
	swatterPhase: number?,
	swatterAnimTicks: number?,
	swatterTargetId: number?,
	swatterTargetYawRad: number?,
	swatterBombMode: boolean?,
	swatterDiscardNow: boolean?,
	itemEffect: ItemEffectState.NetEffectState?,
	bubbleFraction: number?,
	bubbleTargetFraction: number?,
	bubbleFadeTicks: number?,
	bubbleDurationTicks: number?,
	increases: { NetIncreaseSnapshot },
	slipstreamChargeTicks: number?,
	slipstream: Slipstream.NetSlipstreamState?,
	race: KartRaceState?,
	rngState: number?,
	lastRescueQuadIdx: number?,
	lastRescueBranchIdx: number?,
	lastRescuePos: { number }?,
	lastRescueYawRad: number?,
	rescueTicks: number?,
	aiStuckTicks: number?,
	fastestLapTicks: number?,
	fastestLapKartId: string?,
	fastestLapHolderName: string?,
	itemWorldSnapshot: ItemWorld.ItemWorldSnapshot?,
	flyableSnapshot: Flyable.FlyableSnapshot?,
}

export type KartTelemetry = {
	speedMps: number,
	maxSlipAngleRad: number,
	skidState: Skidding.SkidStateName,
	skidTier: number,
	skidTimeSec: number,
	skidFactor: number,
	steeringFraction: number,
	visualSkidYaw: number,
	hopHeight: number,
	isAirborne: boolean,
	isOnGround: boolean,
	numWheelsOnGround: number,
	currentMaxSpeed: number,
	activeMaterialName: string,
	resetTriggered: boolean,
	lastCollisionReaction: SurfaceMaterials.CollisionReaction,
	nitroEnergy: number,
	nitroMaxEnergy: number,
	nitroActive: boolean,
	nitroBurning: boolean,
	slipstreamMode: Slipstream.SlipstreamMode,
	slipstreamInZone: boolean,
	slipstreamChargeTicks: number,
	slipstreamTimeSec: number,
	slipstreamReady: boolean,
	slipstreamBonusTimeSec: number,
	slipstreamActive: boolean,
	attachmentType: number,
	attachmentTicksLeft: number,
	swatterPhase: number,
	swatterAnimTicks: number,
	swatterTargetId: number,
	swatterTargetYawRad: number,
	swatterBombMode: boolean,
	bubblegumTicks: number,
	bubblegumNolok: boolean,
	effectType: number,
	effectTicksRemaining: number,
	rescueTicks: number,
	inputSuppressed: boolean,
	invulnerableTicks: number,
	isSquashed: boolean,
	plungerFaceTicks: number,
	parachuteDragMult: number,
	maxCompressionRatio: number,
	chassisSweepHits: number,
	raceTick: number,
	racePhase: RaceState.RacePhase,
	lap: number,
	nextCheckpoint: number,
	raceFinished: boolean,
	finishTick: number,
	startupBoostMps: number,
	startupPenaltyTicks: number,
	startupBoostFired: boolean,
	countdownHold: boolean?,
}

local MAX_IGNORE_RAY_PASSES = 4
local STUCK_ESCAPE_TICKS = 60
local DEFAULT_RNG_SEED = 135792468
local KartSolver = {}

-- Debug-only recorder for single-tick horizontal speed drops and rescues. Off by default; the server debug harness
-- (`OpenKartDebugHarness` ops `dropLog*`) switches it on. Never read by the simulation.
KartSolver.debugDrop = { enabled = false, thresholdMps = 10.0, reason = "", log = {} :: { any } }
local dbgFlags: { stuck: boolean, slide: boolean, contact: boolean, normal: any, material: string, overlap: any } =
	{ stuck = false, slide = false, contact = false, normal = nil, material = "", overlap = nil }

local lastStepEndVel: { [any]: { x: number, y: number, z: number } } = setmetatable({}, { __mode = "k" }) :: any

local function pushDebugRecord(record: any)
	local log = KartSolver.debugDrop.log
	table.insert(log, record)
	if #log > 200 then
		table.remove(log, 1)
	end
end

local function coerceSeed(seed: number?): number
	if type(seed) ~= "number" or seed ~= seed then
		return DEFAULT_RNG_SEED
	end
	local s = math.floor(math.abs(seed)) % 4294967296
	if s == 0 then
		return DEFAULT_RNG_SEED
	end
	return s
end

-- Deterministic 32-bit LCG PRNG stored per kart (never math.random()).
function KartSolver.nextRand01(state: KartState): number
	state.rngState = (state.rngState * 1664525 + 1013904223) % 4294967296
	return state.rngState / 4294967296
end

local function newWheelState(): WheelState
	return {
		isInContact = false,
		suspensionLength = KartTuning.suspension.rest,
		rawHitDistance = KartTuning.suspension.rest,
		compressionRatio = 0.0,
		suspensionRelVel = 0,
		clippedInvContactDot = 1.0,
		suspensionForce = 0,
		contactPointWS = { x = 0, y = 0, z = 0 },
		contactNormalWS = { x = 0, y = 1, z = 0 },
		hardPointWS = { x = 0, y = 0, z = 0 },
		slipAngleRad = 0,
		highTireAdhesion = false,
		surfaceGrip = 1.0,
		materialName = "default",
		normalHoldTicks = 0,
	}
end

function KartSolver.createState(
	profile: KartTuning.KartProfile?,
	spawnPos: Vec3?,
	spawnYawRad: number?,
	rngSeed: number?
): KartState
	local prof = profile or KartTuning.buildProfile("medium", "best")
	local pos = if spawnPos then { x = spawnPos.x, y = spawnPos.y, z = spawnPos.z } else { x = 0, y = 0.30, z = 0 }
	local rot = if spawnYawRad and spawnYawRad ~= 0
		then Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, spawnYawRad)
		else Math3D.quatIdentity()

	return {
		profile = prof,
		pos = pos,
		prevPos = { x = pos.x, y = pos.y, z = pos.z },
		rot = rot,
		linVel = { x = 0, y = 0, z = 0 },
		angVel = { x = 0, y = 0, z = 0 },
		speed = 0,
		steer = 0,
		latchedSkidControl = "NONE",
		brakeTicks = 0,
		numWheelsOnGround = 0,
		isOnGround = false,
		wheels = { newWheelState(), newWheelState(), newWheelState(), newWheelState() },
		skid = Skidding.new(),
		maxSpeedState = MaxSpeed.new(prof.maxSpeed),
		nitro = Nitro.new(prof.nitro.max),
		slipstream = Slipstream.new(prof.width, prof.length),
		race = {
			raceTick = 0,
			phase = "TRACK_INTRO_PHASE",
			lap = -1,
			nextCheckpoint = 0,
			raceFinished = false,
			finishTick = -1,
			lapStartTick = RaceState.GO_TICK,
			bestLapTicks = 0,
			startupHasPressed = false,
			startupBoostMps = 0.0,
			startupPenaltyTicks = 0,
			startupBoostFired = false,
			countdownHold = false,
		},
		heldPowerup = ItemTuning.POWERUP_NONE,
		heldPowerupCount = 0,
		fireWasDown = false,
		attachmentType = ItemTuning.ATTACHMENT_NONE,
		attachmentTicksLeft = 0,
		attachmentInitialSpeed = 0.0,
		attachmentPrevOwnerId = -1,
		swatterPhase = ItemTuning.SWATTER_PHASE_AIMING,
		swatterAnimTicks = 0,
		swatterTargetId = 0,
		swatterTargetYawRad = 0.0,
		swatterBombMode = false,
		swatterDiscardNow = false,
		itemEffect = ItemEffectState.create(),
		timedImpulseTicks = 0,
		timedImpulsePerSec = { x = 0, y = 0, z = 0 },
		timedRotationTicks = 0,
		timedRotationRate = 0,
		activeMaterialName = "default",
		resetTriggered = false,
		lastCollisionReaction = "normal",
		bounceBackTicks = 0,
		lastSafePos = { x = pos.x, y = pos.y, z = pos.z },
		lastSafeRot = { w = rot.w, x = rot.x, y = rot.y, z = rot.z },
		stuckTicks = 0,
		lastRescueQuadIdx = 0,
		lastRescueBranchIdx = 0,
		lastRescuePos = { x = pos.x, y = pos.y, z = pos.z },
		lastRescueYawRad = spawnYawRad or 0.0,
		rescueTicks = 0,
		rescueJustFinished = false,
		airborneDescentTicks = 0,
		aiStuckTicks = 0,
		fastestLapTicks = 0,
		fastestLapKartId = "",
		fastestLapHolderName = "",
		maxSlipAngleRad = 0,
		frontSteerAngleRad = 0,
		maxCompressionRatio = 0,
		depenetrationCount = 0,
		chassisSweepHitCount = 0,
		wallCrashed = false,
		gravity = KartTuning.physics.DEFAULT_GRAVITY,
		rngState = coerceSeed(rngSeed),
	}
end

function KartSolver.captureNetState(
	state: KartState,
	itemWorld: ItemWorld.ItemWorldState?,
	flyableWorld: Flyable.FlyableWorldState?
): NetState
	local increases: { NetIncreaseSnapshot } = {}
	for _, cat in MaxSpeed.INCREASE_CATEGORIES do
		local entry = state.maxSpeedState.increases[cat]
		if entry.active then
			table.insert(increases, {
				cat = cat :: MaxSpeed.SpeedIncreaseCategory,
				maxAddSpeed = entry.maxAddSpeed,
				currentSpeedup = entry.currentSpeedup,
				engineForce = entry.engineForce,
				durationTicks = entry.durationTicks,
				fadeOutTicks = entry.fadeOutTicks,
			})
		end
	end
	local terrain = state.maxSpeedState.decreases["TERRAIN"]
	local rawSquash = state.maxSpeedState.decreases["SQUASH"]
	local squash = if rawSquash ~= nil and rawSquash.active then rawSquash else nil
	local rawBubble = state.maxSpeedState.decreases["BUBBLE"]
	local bubble = if rawBubble ~= nil and rawBubble.active then rawBubble else nil
	return {
		pos = { state.pos.x, state.pos.y, state.pos.z },
		prevPos = { state.prevPos.x, state.prevPos.y, state.prevPos.z },
		rot = { state.rot.w, state.rot.x, state.rot.y, state.rot.z },
		linVel = { state.linVel.x, state.linVel.y, state.linVel.z },
		angVel = { state.angVel.x, state.angVel.y, state.angVel.z },
		steer = state.steer,
		latchedSkidControl = state.latchedSkidControl,
		brakeTicks = state.brakeTicks,
		skidState = state.skid.state,
		skidTimeTicks = state.skid.skidTimeTicks,
		skidFactor = state.skid.skidFactor,
		steeringFraction = state.skid.steeringFraction,
		visualRotation = state.skid.visualRotation,
		hopHeight = state.skid.hopHeight,
		remainingJumpTime = state.skid.remainingJumpTime,
		bonusReady = state.skid.bonusReady,
		currentTier = state.skid.currentTier,
		nitroEnergy = state.nitro.energy,
		minNitroTicks = state.nitro.minNitroTicks,
		energyToMinRatio = state.nitro.energyToMinRatio,
		nitroActive = state.nitro.active,
		timedImpulseTicks = state.timedImpulseTicks,
		timedImpulsePerSec = { state.timedImpulsePerSec.x, state.timedImpulsePerSec.y, state.timedImpulsePerSec.z },
		timedRotationTicks = state.timedRotationTicks,
		timedRotationRate = state.timedRotationRate,
		bounceBackTicks = state.bounceBackTicks,
		stuckTicks = state.stuckTicks,
		airborne = state.numWheelsOnGround == 0,
		terrainFraction = if terrain then terrain.currentFraction else 1.0,
		terrainTargetFraction = if terrain then terrain.targetFraction else 1.0,
		terrainFadeTicks = if terrain then terrain.fadeInTicks else 0,
		squashFraction = if squash then squash.currentFraction else 1.0,
		squashTargetFraction = if squash then squash.targetFraction else 1.0,
		squashFadeTicks = if squash then squash.fadeInTicks else 0,
		squashDurationTicks = if squash then squash.durationTicks else 0,
		heldPowerup = state.heldPowerup,
		heldPowerupCount = state.heldPowerupCount,
		fireWasDown = state.fireWasDown,
		attachmentType = state.attachmentType,
		attachmentTicksLeft = state.attachmentTicksLeft,
		attachmentInitialSpeed = state.attachmentInitialSpeed,
		attachmentPrevOwnerId = state.attachmentPrevOwnerId,
		swatterPhase = state.swatterPhase,
		swatterAnimTicks = state.swatterAnimTicks,
		swatterTargetId = state.swatterTargetId,
		swatterTargetYawRad = state.swatterTargetYawRad,
		swatterBombMode = state.swatterBombMode,
		swatterDiscardNow = state.swatterDiscardNow,
		itemEffect = ItemEffectState.captureNet(state.itemEffect),
		bubbleFraction = if bubble then bubble.currentFraction else 1.0,
		bubbleTargetFraction = if bubble then bubble.targetFraction else 1.0,
		bubbleFadeTicks = if bubble then bubble.fadeInTicks else 0,
		bubbleDurationTicks = if bubble then bubble.durationTicks else 0,
		increases = increases,
		slipstreamChargeTicks = state.slipstream.chargeTicks,
		slipstream = Slipstream.captureNet(state.slipstream),
		race = {
			raceTick = state.race.raceTick,
			phase = state.race.phase,
			lap = state.race.lap,
			nextCheckpoint = state.race.nextCheckpoint,
			raceFinished = state.race.raceFinished,
			finishTick = state.race.finishTick,
			lapStartTick = state.race.lapStartTick or RaceState.GO_TICK,
			bestLapTicks = state.race.bestLapTicks or 0,
			startupHasPressed = state.race.startupHasPressed,
			startupBoostMps = state.race.startupBoostMps,
			startupPenaltyTicks = state.race.startupPenaltyTicks,
			startupBoostFired = state.race.startupBoostFired,
		},
		rngState = state.rngState,
		lastRescueQuadIdx = state.lastRescueQuadIdx,
		lastRescueBranchIdx = state.lastRescueBranchIdx,
		lastRescuePos = { state.lastRescuePos.x, state.lastRescuePos.y, state.lastRescuePos.z },
		lastRescueYawRad = state.lastRescueYawRad,
		rescueTicks = state.rescueTicks,
		aiStuckTicks = state.aiStuckTicks,
		fastestLapTicks = state.fastestLapTicks,
		fastestLapKartId = state.fastestLapKartId,
		fastestLapHolderName = state.fastestLapHolderName,
		itemWorldSnapshot = if itemWorld ~= nil then ItemWorld.captureSnapshot(itemWorld) else nil,
		flyableSnapshot = if flyableWorld ~= nil then Flyable.captureSnapshot(flyableWorld) else nil,
	}
end

function KartSolver.applyNetState(
	state: KartState,
	snap: NetState,
	itemWorld: ItemWorld.ItemWorldState?,
	flyableWorld: Flyable.FlyableWorldState?
)
	state.pos = { x = snap.pos[1], y = snap.pos[2], z = snap.pos[3] }
	if snap.prevPos ~= nil then
		state.prevPos = { x = snap.prevPos[1], y = snap.prevPos[2], z = snap.prevPos[3] }
	else
		state.prevPos = { x = snap.pos[1], y = snap.pos[2], z = snap.pos[3] }
	end
	state.rot = { w = snap.rot[1], x = snap.rot[2], y = snap.rot[3], z = snap.rot[4] }
	state.linVel = { x = snap.linVel[1], y = snap.linVel[2], z = snap.linVel[3] }
	state.angVel = { x = snap.angVel[1], y = snap.angVel[2], z = snap.angVel[3] }
	state.lastSafePos = { x = snap.pos[1], y = snap.pos[2], z = snap.pos[3] }
	state.lastSafeRot = { w = snap.rot[1], x = snap.rot[2], y = snap.rot[3], z = snap.rot[4] }
	state.stuckTicks = snap.stuckTicks or 0
	if snap.airborne == true then
		state.numWheelsOnGround = 0
	elseif snap.airborne == false and state.numWheelsOnGround == 0 then
		state.numWheelsOnGround = 4
	end
	state.steer = snap.steer
	state.latchedSkidControl = snap.latchedSkidControl
	state.brakeTicks = snap.brakeTicks

	state.skid.state = snap.skidState
	state.skid.skidTimeTicks = snap.skidTimeTicks
	state.skid.skidFactor = snap.skidFactor
	state.skid.steeringFraction = snap.steeringFraction
	state.skid.visualRotation = snap.visualRotation
	state.skid.hopHeight = snap.hopHeight
	state.skid.remainingJumpTime = snap.remainingJumpTime
	state.skid.bonusReady = snap.bonusReady
	state.skid.currentTier = snap.currentTier

	state.nitro.energy = snap.nitroEnergy
	state.nitro.minNitroTicks = snap.minNitroTicks
	state.nitro.energyToMinRatio = snap.energyToMinRatio
	state.nitro.active = snap.nitroActive

	state.heldPowerup = snap.heldPowerup or ItemTuning.POWERUP_NONE
	state.heldPowerupCount = snap.heldPowerupCount or 0
	state.fireWasDown = snap.fireWasDown == true
	state.attachmentType = snap.attachmentType or ItemTuning.ATTACHMENT_NONE
	state.attachmentTicksLeft = snap.attachmentTicksLeft or 0
	state.attachmentInitialSpeed = snap.attachmentInitialSpeed or 0.0
	state.attachmentPrevOwnerId = snap.attachmentPrevOwnerId or -1
	state.swatterPhase = snap.swatterPhase or ItemTuning.SWATTER_PHASE_AIMING
	state.swatterAnimTicks = snap.swatterAnimTicks or 0
	state.swatterTargetId = snap.swatterTargetId or 0
	state.swatterTargetYawRad = snap.swatterTargetYawRad or 0.0
	state.swatterBombMode = snap.swatterBombMode == true
	state.swatterDiscardNow = snap.swatterDiscardNow == true
	if snap.itemEffect ~= nil then
		ItemEffectState.applyNet(state.itemEffect, snap.itemEffect)
	else
		ItemEffectState.clear(state.itemEffect)
		state.itemEffect.invulnerableTicks = 0
	end

	state.timedImpulseTicks = snap.timedImpulseTicks
	state.timedImpulsePerSec = {
		x = snap.timedImpulsePerSec[1],
		y = snap.timedImpulsePerSec[2],
		z = snap.timedImpulsePerSec[3],
	}
	state.timedRotationTicks = snap.timedRotationTicks
	state.timedRotationRate = snap.timedRotationRate
	state.bounceBackTicks = snap.bounceBackTicks
	if snap.rngState ~= nil then
		state.rngState = coerceSeed(snap.rngState)
	end
	if snap.lastRescueQuadIdx ~= nil then
		state.lastRescueQuadIdx = snap.lastRescueQuadIdx
	end
	if snap.lastRescueBranchIdx ~= nil then
		state.lastRescueBranchIdx = snap.lastRescueBranchIdx
	end
	if snap.lastRescuePos ~= nil then
		state.lastRescuePos = {
			x = snap.lastRescuePos[1] or state.pos.x,
			y = snap.lastRescuePos[2] or state.pos.y,
			z = snap.lastRescuePos[3] or state.pos.z,
		}
	end
	if snap.lastRescueYawRad ~= nil then
		state.lastRescueYawRad = snap.lastRescueYawRad
	end
	if snap.aiStuckTicks ~= nil then
		state.aiStuckTicks = snap.aiStuckTicks
	end
	if snap.fastestLapTicks ~= nil then
		state.fastestLapTicks = snap.fastestLapTicks
	end
	if snap.fastestLapKartId ~= nil then
		state.fastestLapKartId = snap.fastestLapKartId
	end
	if snap.fastestLapHolderName ~= nil then
		state.fastestLapHolderName = snap.fastestLapHolderName
	end
	if snap.rescueTicks ~= nil then
		state.rescueTicks = snap.rescueTicks
	elseif state.itemEffect.effectType == ItemEffectState.EFFECT_RESCUE then
		state.rescueTicks = state.itemEffect.ticksRemaining
	else
		state.rescueTicks = 0
	end

	MaxSpeed.reset(state.maxSpeedState)
	for _, inc in snap.increases do
		local target = state.maxSpeedState.increases[inc.cat]
		target.active = true
		target.maxAddSpeed = inc.maxAddSpeed
		target.currentSpeedup = inc.currentSpeedup
		target.engineForce = inc.engineForce
		target.durationTicks = inc.durationTicks
		target.fadeOutTicks = inc.fadeOutTicks
	end
	if snap.terrainTargetFraction < 1.0 or snap.terrainFraction < 1.0 then
		MaxSpeed.setSlowdown(state.maxSpeedState, "TERRAIN", snap.terrainTargetFraction, snap.terrainFadeTicks, -1)
		local terrain = state.maxSpeedState.decreases["TERRAIN"]
		if terrain then
			terrain.currentFraction = snap.terrainFraction
		end
	end
	local squashTarget = snap.squashTargetFraction or 1.0
	local squashFrac = snap.squashFraction or 1.0
	if squashTarget < 1.0 or squashFrac < 1.0 then
		MaxSpeed.setSlowdown(
			state.maxSpeedState,
			"SQUASH",
			squashTarget,
			snap.squashFadeTicks or 0,
			snap.squashDurationTicks or 0
		)
		local squash = state.maxSpeedState.decreases["SQUASH"]
		if squash then
			squash.currentFraction = squashFrac
		end
	else
		state.maxSpeedState.decreases["SQUASH"] = nil
	end
	local bubbleTarget = snap.bubbleTargetFraction or 1.0
	local bubbleFrac = snap.bubbleFraction or 1.0
	if bubbleTarget < 1.0 or bubbleFrac < 1.0 then
		MaxSpeed.setSlowdown(
			state.maxSpeedState,
			"BUBBLE",
			bubbleTarget,
			snap.bubbleFadeTicks or 0,
			snap.bubbleDurationTicks or 0
		)
		local bubble = state.maxSpeedState.decreases["BUBBLE"]
		if bubble then
			bubble.currentFraction = bubbleFrac
		end
	else
		state.maxSpeedState.decreases["BUBBLE"] = nil
	end

	if itemWorld ~= nil and snap.itemWorldSnapshot ~= nil then
		ItemWorld.applySnapshot(itemWorld, snap.itemWorldSnapshot)
	end
	if flyableWorld ~= nil and snap.flyableSnapshot ~= nil then
		Flyable.applySnapshot(flyableWorld, snap.flyableSnapshot)
	end
	Slipstream.applyNet(state.slipstream, snap.slipstream, state.profile.width, state.profile.length)
	if snap.slipstreamChargeTicks ~= nil then
		state.slipstream.chargeTicks = snap.slipstreamChargeTicks
	end
	if snap.race ~= nil then
		state.race.raceTick = snap.race.raceTick
		state.race.phase = snap.race.phase
		state.race.lap = snap.race.lap
		state.race.nextCheckpoint = snap.race.nextCheckpoint
		state.race.raceFinished = snap.race.raceFinished
		state.race.finishTick = snap.race.finishTick
		if snap.race.lapStartTick ~= nil then
			state.race.lapStartTick = snap.race.lapStartTick
		end
		if snap.race.bestLapTicks ~= nil then
			state.race.bestLapTicks = snap.race.bestLapTicks
		end
		state.race.startupHasPressed = snap.race.startupHasPressed
		state.race.startupBoostMps = snap.race.startupBoostMps
		state.race.startupPenaltyTicks = snap.race.startupPenaltyTicks
		state.race.startupBoostFired = snap.race.startupBoostFired
	end

	local _, _, fwd = Math3D.quatBasis(state.rot)
	local signed = Math3D.dot(state.linVel, fwd)
	state.speed = if math.abs(signed) < KartTuning.physics.SPEED_DEADBAND then 0.0 else signed
end

function KartSolver.setPowerup(state: KartState, powerupId: number, count: number)
	if powerupId <= ItemTuning.POWERUP_NONE or count <= 0 then
		state.heldPowerup = ItemTuning.POWERUP_NONE
		state.heldPowerupCount = 0
		return
	end
	state.heldPowerup = powerupId
	-- src/items/powerup.cpp:L142, L148 ("Limit to 255", e.g. Time Trial grants numLaps zippers)
	state.heldPowerupCount = math.clamp(math.floor(count), 1, 255)
end

function KartSolver.isShielded(state: KartState): boolean
	return state.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD and state.attachmentTicksLeft > 0
end

-- Marks the active shield for immediate drop on the next step (src/karts/kart.cpp:L1307-L1313)
function KartSolver.decreaseShieldTime(state: KartState)
	if KartSolver.isShielded(state) then
		state.attachmentTicksLeft = 0
	end
end

-- Absorbs one projectile / squash hit if shielded (src/karts/kart.cpp:L1866-L1870, bowling.cpp:L160)
function KartSolver.applyShieldHit(state: KartState): boolean
	if KartSolver.isShielded(state) then
		KartSolver.decreaseShieldTime(state)
		return true
	end
	return false
end

function KartSolver.isDriverInputSuppressed(state: KartState): boolean
	return ItemEffectState.isDriverInputSuppressed(state.itemEffect)
end

-- True during a rescue animation or a cannon flight: both bypass check lines, edge rescue and the AI stuck
-- watchdog while they run (check_structure.cpp:L117-L118).
function KartSolver.isRescuing(state: KartState): boolean
	return (
		state.itemEffect.effectType == ItemEffectState.EFFECT_RESCUE
		or state.itemEffect.effectType == ItemEffectState.EFFECT_CANNON
	) and state.itemEffect.ticksRemaining > 0
end

-- Start of the segment the check structures test this tick: the previous position, or the cannon launch
-- point on the tick a flight ends (the segment then ends at `state.pos`).
function KartSolver.getCheckPrevPos(state: KartState): Vec3
	return state.checkPrevOverride or state.prevPos
end

function KartSolver.countGroundedWheels(state: KartState): number
	local count = 0
	for i = 1, 4 do
		if state.wheels[i].isInContact then
			count += 1
		end
	end
	return count
end

-- Continuously records nearest valid driveline quad center & tangent when grounded on drivable terrain,
-- clamped so it never advances past an uncrossed checkline (src/tracks/track_sector.cpp:L54-L139).
function KartSolver.updateLastRescuePose(
	state: KartState,
	checkpoints: { any },
	drivelinePoints: { { x: number, y: number?, z: number } },
	_worldQuery: WorldQuery?,
	branches: { any }?,
	followerBranchIdx: number?,
	followerQuadIdx: number?
): boolean
	if
		KartSolver.isRescuing(state)
		or ItemEffectState.isDriverInputSuppressed(state.itemEffect)
		or not state.isOnGround
		or state.resetTriggered
		or state.lastCollisionReaction == "reset"
		or #drivelinePoints < 2
	then
		return false
	end
	local mat = SurfaceMaterials.get(state.activeMaterialName)
	if mat.ignore or mat.reset or mat.collisionReaction == "reset" then
		return false
	end
	local hint = if state.lastRescueQuadIdx > 0 then state.lastRescueQuadIdx else nil
	local activeBranch = if followerBranchIdx ~= nil then followerBranchIdx else state.lastRescueBranchIdx
	local activeHint = if followerQuadIdx ~= nil then followerQuadIdx else hint
	local quadIdx, branchIdx =
		CheckManager.findNearestQuadOnGraph(drivelinePoints, branches, state.pos, activeBranch, activeHint, nil)
	if quadIdx <= 0 then
		return false
	end
	if
		not CheckManager.isQuadAllowedForProgress(
			quadIdx,
			state.race.lap,
			state.race.nextCheckpoint,
			checkpoints :: any,
			drivelinePoints,
			branchIdx,
			branches
		)
	then
		return false
	end
	local qPos, qYaw, valid = CheckManager.computeDrivelineQuadPose(
		drivelinePoints,
		quadIdx,
		nil,
		nil,
		state.profile.collisionHeight,
		branches,
		branchIdx
	)
	if not valid then
		return false
	end
	state.lastRescueQuadIdx = quadIdx
	state.lastRescueBranchIdx = branchIdx
	state.lastRescuePos = qPos
	state.lastRescueYawRad = qYaw
	return true
end

-- TutorialWorld::getRescuePositionIndex (tutorial_world.cpp:L33-L59): rescue to the start position nearest the kart
-- on the ground plane, instead of the driveline. Call after `updateLastRescuePose` on tracks that list such points.
function KartSolver.useNearestRescuePoint(
	state: KartState,
	points: { { x: number, y: number, z: number, yawRad: number } }?
)
	if points == nil then
		return
	end
	local best: { x: number, y: number, z: number, yawRad: number }? = nil
	local bestSq = math.huge
	for _, point in points do
		local dx, dz = point.x - state.pos.x, point.z - state.pos.z
		local sq = dx * dx + dz * dz
		if sq < bestSq then
			best, bestSq = point, sq
		end
	end
	if best ~= nil then
		state.lastRescuePos = { x = best.x, y = best.y, z = best.z }
		state.lastRescueYawRad = best.yawRad
	end
end

local function clearSwatterState(state: KartState)
	state.swatterPhase = ItemTuning.SWATTER_PHASE_AIMING
	state.swatterAnimTicks = 0
	state.swatterTargetId = 0
	state.swatterTargetYawRad = 0.0
	state.swatterBombMode = false
	state.swatterDiscardNow = false
end

-- Target orientation of a rescue: tilt world up onto the road-plane normal, then the driveline heading about it
-- (`q1 * q2`, shortestArcQuat(Y, normal) * rotation about Y, src/modes/linear_world.cpp:L860-L866).
function KartSolver.rescueTargetRotation(targetYawRad: number, upNormal: Vec3?): Quat
	local yawRot = if targetYawRad ~= 0
		then Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, targetYawRad)
		else Math3D.quatIdentity()
	if upNormal == nil or upNormal.y > 1.0 - 1e-9 then
		return yawRot
	end
	local tilt = Math3D.quatShortestArc({ x = 0, y = 1, z = 0 }, Math3D.normalize(upNormal, { x = 0, y = 1, z = 0 }))
	return Math3D.quatNormalize(Math3D.quatMul(tilt, yawRot))
end

-- Server-authoritative rescue to target pose (rescue_animation.cpp:L51-L183).
-- Clears active attachment (L76), zeroes velocities, and never modifies nextCheckpoint/lap.
-- `upNormal` is the target quad's road-plane normal (nil = world up): the kart lands flush on banked or slanted quads.
function KartSolver.triggerRescue(state: KartState, targetPos: Vec3, targetYawRad: number, upNormal: Vec3?): boolean
	if KartSolver.isRescuing(state) then
		return false
	end
	if KartSolver.debugDrop.enabled then
		pushDebugRecord({
			kind = "rescue",
			reason = KartSolver.debugDrop.reason,
			kartId = state.profile.kartId,
			tick = state.race.raceTick,
			pos = { state.pos.x, state.pos.y, state.pos.z },
			velBefore = { state.linVel.x, state.linVel.y, state.linVel.z },
			groundedWheels = state.numWheelsOnGround,
			material = state.activeMaterialName,
			resetTriggered = state.resetTriggered,
		})
	end
	state.attachmentType = ItemTuning.ATTACHMENT_NONE
	state.attachmentTicksLeft = 0
	state.attachmentInitialSpeed = 0.0
	state.attachmentPrevOwnerId = -1
	clearSwatterState(state)
	ItemEffectState.setParachuteDrag(state.itemEffect, false)
	state.resetTriggered = false
	state.linVel = { x = 0, y = 0, z = 0 }
	state.angVel = { x = 0, y = 0, z = 0 }
	state.speed = 0.0
	state.steer = 0.0
	state.latchedSkidControl = "NONE"
	state.timedImpulseTicks = 0
	state.timedImpulsePerSec = { x = 0, y = 0, z = 0 }
	state.timedRotationTicks = 0
	state.timedRotationRate = 0.0
	state.stuckTicks = 0
	state.airborneDescentTicks = 0
	local targetRot = KartSolver.rescueTargetRotation(targetYawRad, upNormal)
	local ok = ItemEffectState.triggerRescue(
		state.itemEffect,
		state.pos,
		state.rot,
		targetPos,
		targetRot,
		ItemEffectState.RESCUE_DURATION_SEC,
		ItemEffectState.RESCUE_HEIGHT_M
	)
	if ok then
		state.rescueTicks = state.itemEffect.ticksRemaining
	end
	return ok
end

function KartSolver.isCountdownHold(state: KartState): boolean
	return state.race.countdownHold == true or state.race.phase == "READY_PHASE" or state.race.phase == "SET_PHASE"
end

-- Per-tick cannon test for a stepped kart (check_cannon.cpp:L129-L156): starts the flight when the segment
-- front - velocity * dt -> front crosses a cannon start line. Returns true when a flight started.
function KartSolver.stepCannons(state: KartState, cannons: { CheckCannon.Cannon }): boolean
	if
		#cannons == 0
		or KartSolver.isCountdownHold(state)
		or ItemEffectState.isDriverInputSuppressed(state.itemEffect)
	then
		return false
	end
	local oldPos, newPos =
		CheckCannon.kartTriggerSegment(state.pos, state.rot, state.linVel, state.profile.length, FixedStep.FIXED_DT)
	local cannon = CheckCannon.findTriggered(cannons, oldPos, newPos, false)
	if cannon == nil then
		return false
	end
	return KartSolver.triggerCannon(state, cannon)
end

-- Ported from CheckCannon::update + CannonAnimation constructor (check_cannon.cpp:L129-L156,
-- abstract_kart_animation.cpp:L41-L78): skidding, slipstream and squash end, the kart leaves the physics
-- world and follows the cannon curve. The caller has already tested the trigger segment.
function KartSolver.triggerCannon(state: KartState, cannon: CheckCannon.Cannon): boolean
	if ItemEffectState.isDriverInputSuppressed(state.itemEffect) then
		return false
	end
	local anim =
		CannonAnimation.create(cannon, state.pos, state.rot, state.profile.width, state.skid.visualRotation, true, nil)
	if not ItemEffectState.triggerCannon(state.itemEffect, anim) then
		return false
	end
	Skidding.reset(state.skid)
	Slipstream.reset(state.slipstream, state.profile.width, state.profile.length)
	state.maxSpeedState.increases["SLIPSTREAM"].active = false
	state.maxSpeedState.increases["SLIPSTREAM"].maxAddSpeed = 0
	state.maxSpeedState.increases["SLIPSTREAM"].currentSpeedup = 0
	state.maxSpeedState.increases["SLIPSTREAM"].engineForce = 0
	state.maxSpeedState.increases["SLIPSTREAM"].durationTicks = 0
	state.maxSpeedState.increases["SLIPSTREAM"].fadeOutTicks = 0
	state.maxSpeedState.decreases["SQUASH"] = nil
	ItemEffectState.setParachuteDrag(state.itemEffect, false)
	local noneCtrl: SkidControl = "NONE"
	state.latchedSkidControl = noneCtrl
	state.resetTriggered = false
	state.timedImpulseTicks = 0
	state.timedRotationTicks = 0
	state.stuckTicks = 0
	state.airborneDescentTicks = 0
	return true
end

-- Ported from ExplosionAnimation::create & constructor (explosion_animation.cpp:L44-L124).
function KartSolver.triggerExplosion(state: KartState, worldTicks: number?, directHit: boolean?): boolean
	if not ItemEffectState.canTrigger(state.itemEffect, ItemEffectState.EFFECT_EXPLOSION) then
		return false
	end
	if KartSolver.applyShieldHit(state) then
		return false
	end
	local normal: Vec3 = { x = 0, y = 1, z = 0 }
	for i = 1, 4 do
		if state.wheels[i].isInContact then
			normal = state.wheels[i].contactNormalWS
			break
		end
	end
	local ok = ItemEffectState.triggerExplosion(
		state.itemEffect,
		state.pos,
		state.rot,
		normal,
		state.gravity,
		worldTicks,
		directHit
	)
	if not ok then
		return false
	end
	state.attachmentType = ItemTuning.ATTACHMENT_NONE
	state.attachmentTicksLeft = 0
	state.attachmentInitialSpeed = 0.0
	state.attachmentPrevOwnerId = -1
	ItemEffectState.setParachuteDrag(state.itemEffect, false)
	Skidding.reset(state.skid)
	Slipstream.reset(state.slipstream, state.profile.width, state.profile.length)
	state.maxSpeedState.increases["SLIPSTREAM"].active = false
	state.maxSpeedState.increases["SLIPSTREAM"].maxAddSpeed = 0
	state.maxSpeedState.increases["SLIPSTREAM"].currentSpeedup = 0
	state.maxSpeedState.increases["SLIPSTREAM"].engineForce = 0
	state.maxSpeedState.increases["SLIPSTREAM"].durationTicks = 0
	state.maxSpeedState.increases["SLIPSTREAM"].fadeOutTicks = 0
	state.maxSpeedState.decreases["SQUASH"] = nil
	state.linVel = { x = 0, y = 0, z = 0 }
	state.angVel = { x = 0, y = 0, z = 0 }
	state.speed = 0.0
	state.steer = 0.0
	local noneCtrl: SkidControl = "NONE"
	state.latchedSkidControl = noneCtrl
	state.timedImpulseTicks = 0
	state.timedRotationTicks = 0
	return true
end

-- Ported from Kart::setSquash (src/karts/kart.cpp:L1862-L1882) via unified ItemEffectState.
function KartSolver.applySquashHit(
	state: KartState,
	durationSec: number?,
	slowdown: number?,
	worldTicks: number?
): boolean
	if
		ItemEffectState.isInvulnerable(state.itemEffect) or ItemEffectState.isDriverInputSuppressed(state.itemEffect)
	then
		return false
	end
	if KartSolver.applyShieldHit(state) then
		return false
	end
	if state.attachmentType == ItemTuning.ATTACHMENT_BOMB then
		return KartSolver.triggerExplosion(state, worldTicks, true)
	end
	local rb = ItemTuning.rubberBall
	local dSec = durationSec or rb.SQUASH_DURATION_SEC
	local slow = slowdown or rb.SQUASH_SLOWDOWN
	if not ItemEffectState.triggerSquash(state.itemEffect, dSec, slow) then
		return false
	end
	MaxSpeed.setSlowdown(
		state.maxSpeedState,
		"SQUASH",
		slow,
		FixedStep.timeToTicks(rb.SQUASH_FADE_IN_SEC),
		FixedStep.timeToTicks(dSec)
	)
	return true
end

-- Floor bubblegum contact (src/karts/kart.cpp:L1160-L1180, data/kart_characteristics.xml:L238) via ItemEffectState.
function KartSolver.applyBubblegumHit(state: KartState, worldTicks: number?, fromNolok: boolean?): boolean
	if not ItemEffectState.triggerBubblegumSlow(state.itemEffect, worldTicks, fromNolok) then
		return false
	end
	local bg = ItemTuning.bubblegum
	MaxSpeed.setSlowdown(
		state.maxSpeedState,
		"BUBBLE",
		bg.SPEED_FRACTION,
		FixedStep.timeToTicks(bg.FADE_IN_SEC),
		FixedStep.timeToTicks(bg.DURATION_SEC)
	)
	return true
end

local function roundParachuteInitialSpeed(speedMps: number): number
	local speedCenti = math.clamp(math.floor(speedMps * 100.0), -32768, 32767)
	if speedCenti <= 150 then
		speedCenti = 150
	end
	return speedCenti / 100.0
end

local function applyParachuteToKart(state: KartState, baseDurationSec: number, leftoverTicks: number)
	local initSpeed = roundParachuteInitialSpeed(state.speed)
	local para = ItemTuning.parachute
	local f = math.clamp(initSpeed / para.MAX_SPEED, 0.0, 1.0)
	local speedMult = 1.0 + f * (para.DURATION_SPEED_MULT - 1.0)
	local baseTicks = FixedStep.timeToTicks(baseDurationSec) + leftoverTicks
	state.attachmentType = ItemTuning.ATTACHMENT_PARACHUTE
	state.attachmentTicksLeft = math.floor(baseTicks * speedMult)
	state.attachmentInitialSpeed = initSpeed
	ItemEffectState.setParachuteDrag(state.itemEffect, true)
end

-- Ported from Powerup::use() POWERUP_PARACHUTE (src/items/powerup.cpp:L423-L465, attachment.cpp:L147-L171).
function KartSolver.applyParachuteAttack(
	attacker: KartState,
	attackerRank: number,
	targets: { { state: KartState, rank: number } }
): number
	local hitCount = 0
	local para = ItemTuning.parachute
	for _, entry in targets do
		local target = entry.state
		if
			target ~= attacker
			and entry.rank < attackerRank
			and not ItemEffectState.isInvulnerable(target.itemEffect)
			and not ItemEffectState.isDriverInputSuppressed(target.itemEffect)
		then
			hitCount += 1
			if KartSolver.applyShieldHit(target) then
				continue
			end
			local posFactor = if entry.rank == 1 or attackerRank <= 2
				then 1.0
				else 1.0 - (entry.rank - 1) / (attackerRank - 2)
			local rankMult = 1.0 + posFactor * (para.DURATION_RANK_MULT - 1.0)
			applyParachuteToKart(target, para.DURATION_OTHER_SEC * rankMult, 0)
		end
	end
	return hitCount
end

-- Ported from Kart::blockViewWithPlunger (src/karts/kart.cpp:L606-L618).
function KartSolver.applyPlungerFaceHit(state: KartState, difficulty: string?): boolean
	if KartSolver.applyShieldHit(state) then
		return false
	end
	local diffKey = difficulty or "best"
	local dur = (ItemTuning.plunger.IN_FACE_TIME_BY_DIFF :: { [string]: number })[diffKey]
		or ItemTuning.plunger.IN_FACE_TIME_BY_DIFF.best
	return ItemEffectState.triggerPlungerFace(state.itemEffect, dur)
end

-- Ported from RubberBand::update (src/items/rubber_band.cpp:L304-L312).
function KartSolver.applyRubberBandPull(state: KartState, forceVec: Vec3, grantBoost: boolean)
	local accel = Math3D.scale(forceVec, 1.0 / math.max(1.0, state.profile.mass))
	ItemEffectState.applyRubberBandForce(state.itemEffect, accel, 1)
	if grantBoost then
		MaxSpeed.increaseMaxSpeed(
			state.maxSpeedState,
			"RUBBER",
			ItemTuning.plunger.BAND_SPEED_INCREASE,
			0.0,
			FixedStep.timeToTicks(0.1),
			FixedStep.timeToTicks(ItemTuning.plunger.BAND_FADE_OUT_SEC)
		)
	end
end

-- Ported from Kart::getAlignedTransform (src/karts/kart.cpp:L629-L647):
-- Physical kart transform post-multiplied by visual skid rotation around Y.
function KartSolver.getAlignedRotation(state: KartState): Quat
	local visYaw = state.skid.visualRotation
	if visYaw == 0.0 then
		return { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z }
	end
	return Math3D.quatNormalize(Math3D.quatMul(state.rot, Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, visYaw)))
end

function KartSolver.refreshFlyableProxy(proxy: Flyable.KartProxy, state: KartState, rank: number?)
	proxy.pos = state.pos
	proxy.prevPos = state.prevPos
	proxy.rot = state.rot
	proxy.alignedRot = KartSolver.getAlignedRotation(state)
	proxy.linVel = state.linVel
	proxy.speed = state.speed
	proxy.isInvulnerable = ItemEffectState.isInvulnerable(state.itemEffect)
	proxy.isInAnimation = ItemEffectState.isDriverInputSuppressed(state.itemEffect)
	proxy.finished = state.race.raceFinished == true
	proxy.isShielded = KartSolver.isShielded(state)
	proxy.explosionRadius = state.profile.explosionRadius
	proxy.hasBomb = (state.attachmentType == ItemTuning.ATTACHMENT_BOMB and state.attachmentTicksLeft > 0)
	proxy.team = state.team
	if rank ~= nil then
		proxy.rank = rank
	end
end

function KartSolver.makeFlyableProxy(id: number, state: KartState, rank: number, difficulty: string?): Flyable.KartProxy
	return {
		_state = state,
		id = id,
		team = state.team,
		pos = state.pos,
		prevPos = state.prevPos,
		rot = state.rot,
		alignedRot = KartSolver.getAlignedRotation(state),
		linVel = state.linVel,
		speed = state.speed,
		width = state.profile.width,
		height = state.profile.collisionHeight,
		length = state.profile.length,
		explosionRadius = state.profile.explosionRadius,
		rank = rank,
		finished = state.race.raceFinished == true,
		baseMaxSpeed = state.profile.maxSpeed,
		isInvulnerable = ItemEffectState.isInvulnerable(state.itemEffect),
		isInAnimation = ItemEffectState.isDriverInputSuppressed(state.itemEffect),
		isShielded = KartSolver.isShielded(state),
		hasBomb = (state.attachmentType == ItemTuning.ATTACHMENT_BOMB and state.attachmentTicksLeft > 0),
		onExplode = function(directHit: boolean, worldTicks: number)
			KartSolver.triggerExplosion(state, worldTicks, directHit)
		end,
		onSquash = function(durationSec: number, slowdown: number, worldTicks: number)
			KartSolver.applySquashHit(state, durationSec, slowdown, worldTicks)
		end,
		onShieldHit = function()
			-- bowling.cpp:L160-L163, cake.cpp:L67-L70, rubber_ball.cpp:L876-L878: no invulnerability gate
			KartSolver.decreaseShieldTime(state)
		end,
		onPlungerFace = function()
			KartSolver.applyPlungerFaceHit(state, difficulty)
		end,
		onRubberBandPull = function(forceVec: Vec3, grantBoost: boolean)
			KartSolver.applyRubberBandPull(state, forceVec, grantBoost)
		end,
	}
end

-- Track banana contact -> shield pop or Parachute / Anvil / Bomb attachment (attachment.cpp:L270-L393)
function KartSolver.applyBananaHit(state: KartState, worldTicks: number?, isTimeTrial: boolean?)
	if KartSolver.applyShieldHit(state) then
		return
	end
	local leftoverTicks = 0
	local addNewItem = true
	local newAttachment = ItemTuning.ATTACHMENT_NONE
	local timeBucket = math.floor((worldTicks or 0) / 16)
	local modBase = if isTimeTrial then 2 else 3

	-- Selector indices 0..2 match STK AttachmentType order: PARACHUTE(0), ANVIL(1), BOMB(2) (attachment.cpp:L326, L352-L356)
	local pickedSlot: number
	if state.attachmentType == ItemTuning.ATTACHMENT_BOMB then
		addNewItem = false
		KartSolver.triggerExplosion(state, worldTicks, true)
		pickedSlot = timeBucket % 3
	elseif state.attachmentType == ItemTuning.ATTACHMENT_ANVIL then
		newAttachment = ItemTuning.ATTACHMENT_ANVIL
		leftoverTicks = math.max(0, state.attachmentTicksLeft)
		pickedSlot = 1
	elseif state.attachmentType == ItemTuning.ATTACHMENT_PARACHUTE then
		newAttachment = ItemTuning.ATTACHMENT_PARACHUTE
		leftoverTicks = math.max(0, state.attachmentTicksLeft)
		pickedSlot = 0
	else
		pickedSlot = timeBucket % modBase
	end

	if addNewItem then
		if pickedSlot == 0 then
			newAttachment = ItemTuning.ATTACHMENT_PARACHUTE
		elseif pickedSlot == 1 then
			newAttachment = ItemTuning.ATTACHMENT_ANVIL
		else
			newAttachment = ItemTuning.ATTACHMENT_BOMB
		end

		if newAttachment == ItemTuning.ATTACHMENT_PARACHUTE then
			-- Banana parachute uses duration="3" without speed_mult per attachment.cpp:L362-L374 & L147
			state.attachmentType = ItemTuning.ATTACHMENT_PARACHUTE
			state.attachmentTicksLeft = FixedStep.timeToTicks(ItemTuning.parachute.DURATION_SEC) + leftoverTicks
			state.attachmentInitialSpeed = roundParachuteInitialSpeed(state.speed)
			ItemEffectState.setParachuteDrag(state.itemEffect, true)
		elseif newAttachment == ItemTuning.ATTACHMENT_ANVIL then
			ItemEffectState.setParachuteDrag(state.itemEffect, false)
			state.attachmentType = ItemTuning.ATTACHMENT_ANVIL
			state.attachmentTicksLeft = FixedStep.timeToTicks(ItemTuning.anvil.DURATION_SEC) + leftoverTicks
			state.linVel = Math3D.scale(state.linVel, ItemTuning.anvil.SPEED_FACTOR)
			state.speed *= ItemTuning.anvil.SPEED_FACTOR
		elseif newAttachment == ItemTuning.ATTACHMENT_BOMB then
			ItemEffectState.setParachuteDrag(state.itemEffect, false)
			state.attachmentType = ItemTuning.ATTACHMENT_BOMB
			state.attachmentTicksLeft = FixedStep.timeToTicks(ItemTuning.bomb.DURATION_SEC) + leftoverTicks
			state.attachmentPrevOwnerId = -1
		end
	end
end

function KartSolver.addNitro(state: KartState, amount: number): number
	return Nitro.collect(state.nitro, amount)
end

-- Guarded wheel slip angle (docs/physics-spec.md §4.3):
-- 1) Below SLIP_SPEED_FLOOR (0.05 m/s) returns 0 (avoids atan2(0, 0) and standstill steer rotation).
-- 2) Uses max(|vFwd|, SLIP_EPSILON_SPEED) so negative vFwd (reverse) never returns +-pi.
function KartSolver.computeSlipAngle(vFwd: number, vLat: number): number
	local speedSq = vFwd * vFwd + vLat * vLat
	local floor = KartTuning.physics.SLIP_SPEED_FLOOR
	if speedSq < floor * floor then
		return 0.0
	end
	local denom = math.max(math.abs(vFwd), KartTuning.physics.SLIP_EPSILON_SPEED)
	return math.atan2(vLat, denom)
end

-- Pacejka-lite lateral grip curve mu(alpha) (docs/physics-spec.md §4.3)
function KartSolver.evaluateLateralGrip(alpha: number): number
	local tire = KartTuning.tire
	local bx = tire.B * alpha
	local inner = bx - tire.E * (bx - math.atan(bx))
	return tire.muPeak * math.sin(tire.C * math.atan(inner))
end

-- Smooth digital steer ramp (src/karts/controller/player_controller.cpp:L268-L313)
local function updateSmoothedSteer(state: KartState, input: KartInput, dt: number)
	local target = math.clamp(input.steer, -1.0, 1.0)
	if input.instantSteer then
		state.steer = target
		return
	end
	if KartTuning.turn.disableWhileUnskid and state.latchedSkidControl == "NONE" and state.skid.visualRotation ~= 0 then
		state.steer = 0
		return
	end

	-- The reset rate applies only when steering back through centre (no input, or target on the other side of
	-- zero); a same-side decrease uses the full-steer rate (player_controller.cpp:L284-L287).
	local cur = state.steer
	local resetRate = (target == 0) or (target * cur < 0)
	local rateTime = if resetRate
		then KartTuning.turn.timeResetSteer
		else Math3D.evalPiecewiseLinear(KartTuning.turn.timeFullSteer, math.abs(cur))
	local change = dt / rateTime

	if target > 0 then
		-- Step towards +1, then clamp to the target: a smaller same-side analog value snaps (L288-L292)
		state.steer = math.min(cur + change, target)
	elseif target < 0 then
		state.steer = math.max(cur - change, target) -- L293-L297
	elseif cur > 0 then
		state.steer = math.max(cur - change, 0.0) -- L300-L303
	else
		state.steer = math.min(cur + change, 0.0) -- L305-L309
	end
	state.steer = math.clamp(state.steer, -1.0, 1.0)
end

-- Latch SC_NO_DIRECTION -> SC_LEFT / SC_RIGHT when drift button is held (player_controller.cpp:L152-L174)
local function resolveSkidControl(state: KartState, input: KartInput): SkidControl
	local explicit: SkidControl? = input.skidControl
	if explicit ~= nil then
		state.latchedSkidControl = explicit
		return explicit
	end
	if not input.drift then
		local noneVal: SkidControl = "NONE"
		state.latchedSkidControl = noneVal
		return noneVal
	end
	if state.latchedSkidControl == "LEFT" or state.latchedSkidControl == "RIGHT" then
		return state.latchedSkidControl
	end
	local thresh = KartTuning.skid.minSteerThreshold
	if input.steer < -thresh then
		local leftVal: SkidControl = "LEFT"
		state.latchedSkidControl = leftVal
		return leftVal
	elseif input.steer > thresh then
		local rightVal: SkidControl = "RIGHT"
		state.latchedSkidControl = rightVal
		return rightVal
	else
		local noDirVal: SkidControl = "NO_DIRECTION"
		state.latchedSkidControl = noDirVal
		return noDirVal
	end
end

-- Speed-indexed maximum wheel steer angle (src/karts/kart.cpp:L912-L924). `speed` is SIGNED, as upstream passes
-- m_speed (kart.hpp:L381): a negative value is below the table's first entry, so InterpolationArray::get returns the
-- tightest angle (src/utils/interpolation_array.hpp:L103-L104). Reverse steering is therefore never speed-damped.
local function getMaxSteerAngle(profile: KartTuning.KartProfile, speed: number): number
	local tbl = profile.turnRadius
	local n = #tbl
	if n == 0 then
		return 0
	end
	local function entryAngle(idx: number): number
		return math.sin(1.0 / tbl[idx][2]) * profile.wheelBase
	end
	if speed <= tbl[1][1] then
		return entryAngle(1)
	end
	for i = 2, n do
		if speed <= tbl[i][1] then
			local x0 = tbl[i - 1][1]
			local x1 = tbl[i][1]
			local a0 = entryAngle(i - 1)
			local a1 = entryAngle(i)
			local t = (speed - x0) / (x1 - x0)
			return a0 + (a1 - a0) * t
		end
	end
	return entryAngle(n)
end

-- Maximum speed for a given curve radius (src/karts/kart.cpp:L896-L905, InterpolationArray::getReverse,
-- src/utils/interpolation_array.hpp:L124-L154). Table radii become sin(1/R) with no wheel-base factor.
local function getSpeedForTurnRadius(profile: KartTuning.KartProfile, radius: number): number
	local tbl = profile.turnRadius
	local n = #tbl
	if n == 0 then
		return 0
	end
	if n == 1 then
		return tbl[1][1]
	end
	local function ang(idx: number): number
		return math.sin(1.0 / tbl[idx][2])
	end
	local y = math.sin(1.0 / radius)
	if ang(2) < ang(1) then -- decreasing (the normal case: wider turns at speed)
		if y > ang(1) then
			return tbl[1][1]
		end
		for i = 2, n do
			if y >= ang(i) then
				return tbl[i - 1][1] + (y - ang(i - 1)) / ((ang(i) - ang(i - 1)) / (tbl[i][1] - tbl[i - 1][1]))
			end
		end
		return tbl[n][1]
	end
	if y < ang(1) then
		return tbl[1][1]
	end
	for i = 2, n do
		if y <= ang(i) then
			return tbl[i - 1][1] + (y - ang(i - 1)) / ((ang(i) - ang(i - 1)) / (tbl[i][1] - tbl[i - 1][1]))
		end
	end
	return tbl[n][1]
end

-- Gear force lookup (src/karts/kart.cpp:L1216-L1235)
local function getActualWheelForce(profile: KartTuning.KartProfile, speed: number, addForce: number): number
	local ratios = profile.gearSwitchRatio
	local powers = profile.gearPowerIncrease
	for i = 1, #ratios do
		if speed <= profile.maxSpeed * ratios[i] then
			return profile.enginePower * powers[i] + addForce
		end
	end
	return profile.enginePower + addForce * KartTuning.engine.overGearAddForceMult
end

-- Air friction & Bullet linear damping compensation (src/karts/kart.cpp:L2738-L2773)
local function applyAirFriction(enginePower: number, speed: number, mass: number, dragMultiplier: number?): number
	local eng = KartTuning.engine
	local absSpeed = math.abs(speed)
	local massFactor = mass / eng.airDragRefMass
	local linearComp = eng.airDragLinearComp * absSpeed * massFactor
	local nonlinearDrag = absSpeed * math.sqrt(absSpeed) * eng.airDragNonlinearCoeff * (dragMultiplier or 1.0)
	return enginePower + linearComp - nonlinearDrag
end

local function getEffectiveMass(state: KartState): number
	if state.attachmentType == ItemTuning.ATTACHMENT_ANVIL and state.attachmentTicksLeft > 0 then
		return state.profile.mass + ItemTuning.anvil.WEIGHT_KG
	end
	return state.profile.mass
end

local function getEffectiveInvMass(state: KartState): number
	return 1.0 / getEffectiveMass(state)
end

-- World-space angular impulse using body-frame diagonal inverse inertia (angularFactor pre-baked)
local function applyWorldTorqueImpulse(state: KartState, torqueImpulseWS: Vec3)
	local qConj = Math3D.quatConjugate(state.rot)
	local tauLocal = Math3D.quatRotateVec(qConj, torqueImpulseWS)
	local invI = state.profile.invInertia
	local dOmegaLocal: Vec3 = {
		x = tauLocal.x * invI.x,
		y = tauLocal.y * invI.y,
		z = tauLocal.z * invI.z,
	}
	local dOmegaWS = Math3D.quatRotateVec(state.rot, dOmegaLocal)
	state.angVel.x += dOmegaWS.x
	state.angVel.y += dOmegaWS.y
	state.angVel.z += dOmegaWS.z
end

local function applyImpulseAtPoint(state: KartState, impulseWS: Vec3, relPosWS: Vec3)
	local invM = getEffectiveInvMass(state)
	state.linVel.x += impulseWS.x * invM
	state.linVel.y += impulseWS.y * invM
	state.linVel.z += impulseWS.z * invM

	if relPosWS.x ~= 0 or relPosWS.y ~= 0 or relPosWS.z ~= 0 then
		local torqueImp = Math3D.cross(relPosWS, impulseWS)
		applyWorldTorqueImpulse(state, torqueImp)
	end
end

-- Compute denominator m^-1 + dir . ((I^-1 (r x dir)) x r) for exact stop impulse
local function computeEffectiveInvMass(state: KartState, relPosWS: Vec3, dirWS: Vec3): number
	local rCrossD = Math3D.cross(relPosWS, dirWS)
	local qConj = Math3D.quatConjugate(state.rot)
	local localRcd = Math3D.quatRotateVec(qConj, rCrossD)
	local invI = state.profile.invInertia
	local invIRcdLocal: Vec3 = {
		x = localRcd.x * invI.x,
		y = localRcd.y * invI.y,
		z = localRcd.z * invI.z,
	}
	local invIRcdWS = Math3D.quatRotateVec(state.rot, invIRcdLocal)
	local angularTerm = Math3D.dot(dirWS, Math3D.cross(invIRcdWS, relPosWS))
	return getEffectiveInvMass(state) + angularTerm
end

local function velocityAtRelPos(state: KartState, relPosWS: Vec3): Vec3
	local rotVel = Math3D.cross(state.angVel, relPosWS)
	return {
		x = state.linVel.x + rotVel.x,
		y = state.linVel.y + rotVel.y,
		z = state.linVel.z + rotVel.z,
	}
end

-- Whether a wheel ray hit can hold the kart (ground it and, on `has-gravity`, turn gravity): the surface faces the sky,
-- or the kart is tipped onto it so that it faces the underside (btKart.cpp:L283-L299 takes any hit, at any speed). A
-- wall beside an upright kart does neither (KartTuning.collision.wheelSupportMinNormalY). How well the tyres then grip
-- is computeSlopeGrip's business: none on a plain wall, full on a `has-gravity` one.
function KartSolver.isWheelSupport(rot: Quat, normal: Vec3, materialName: string?): boolean
	local colCfg = KartTuning.collision
	local minNormalY = if SurfaceMaterials.get(materialName).hasGravity
		then colCfg.drivableNormalMinY
		else colCfg.wheelSupportMinNormalY
	if normal.y > minNormalY then
		return true
	end
	local _, up, _ = Math3D.quatBasis(rot)
	return Math3D.dot(normal, up) > colCfg.drivableNormalMinY
end

local function clearWheelContact(wheel: WheelState, hpWS: Vec3, wheelDirWS: Vec3, rayLen: number)
	local susp = KartTuning.suspension
	wheel.isInContact = false
	wheel.normalHoldTicks = 0
	wheel.suspensionLength = susp.rest
	wheel.rawHitDistance = susp.rest
	wheel.compressionRatio = 0.0
	wheel.suspensionRelVel = 0.0
	wheel.contactNormalWS = Math3D.scale(wheelDirWS, -1.0)
	wheel.contactPointWS = Math3D.add(hpWS, Math3D.scale(wheelDirWS, rayLen))
	wheel.clippedInvContactDot = 1.0
	wheel.highTireAdhesion = false
	wheel.surfaceGrip = 1.0
	wheel.slopeGripMinDot = nil
	wheel.materialName = "default"
end

-- Single wheel raycast with 0.95x inward seam-snag fallback (src/physics/btKart.cpp:L225-L359)
local function raycastWheel(
	state: KartState,
	wheelIndex: number,
	worldQuery: WorldQuery,
	wheelDirWS: Vec3,
	fraction: number
): boolean
	local susp = KartTuning.suspension
	local wheel = state.wheels[wheelIndex]
	local hpLocal = state.profile.wheelHardpoints[wheelIndex]
	local scaledHp: Vec3 = { x = hpLocal.x * fraction, y = hpLocal.y * fraction, z = hpLocal.z * fraction }
	local hpWS = Math3D.add(state.pos, Math3D.quatRotateVec(state.rot, scaledHp))
	wheel.hardPointWS = hpWS

	local minSuspLen = susp.rest - susp.travel
	local maxSuspLen = susp.rest + susp.travel
	local rayLen = maxSuspLen + susp.rayExtraLength
	local bias = KartTuning.collision.wheelRayOriginBias

	-- Start slightly above hardpoint along chassis +Y so bottomed-out wheels still catch the surface,
	-- while skipping ignore="Y" layers such as oasis-water.png.
	local castOrigin = Math3D.sub(hpWS, Math3D.scale(wheelDirWS, bias))
	local remainingLen = rayLen + bias
	local accumulatedDist = 0.0
	local validHit: RayHit? = nil
	local trueDist = 0.0

	for _ = 1, MAX_IGNORE_RAY_PASSES do
		local hit = worldQuery.raycast(castOrigin, wheelDirWS, remainingLen)
		if hit == nil then
			break
		end
		local mat = SurfaceMaterials.get(hit.materialName)
		if mat.ignore then
			local stepDist = hit.distance + 1e-3
			if stepDist >= remainingLen then
				break
			end
			accumulatedDist += stepDist
			castOrigin = Math3D.add(castOrigin, Math3D.scale(wheelDirWS, stepDist))
			remainingLen -= stepDist
		else
			trueDist = accumulatedDist + hit.distance - bias
			if trueDist < maxSuspLen then
				validHit = hit
			end
			break
		end
	end

	if validHit ~= nil then
		local mat = SurfaceMaterials.get(validHit.materialName)
		local rawNormalWS = Math3D.normalize(validHit.normal, { x = 0, y = 1, z = 0 })
		-- A normal that snaps far from last tick's for a tick or two is a ray grazing a seam or lip, not the surface.
		local normalWS, heldTicks = ContactNormalFilter.apply(
			if wheel.isInContact then wheel.contactNormalWS else nil,
			wheel.normalHoldTicks,
			rawNormalWS
		)
		wheel.normalHoldTicks = heldTicks
		wheel.isInContact = true
		wheel.contactNormalWS = normalWS
		wheel.contactPointWS = validHit.point
		wheel.rawHitDistance = trueDist
		wheel.compressionRatio = math.clamp((susp.rest - trueDist) / susp.travel, 0.0, 2.0)
		wheel.suspensionLength = math.clamp(trueDist, minSuspLen, maxSuspLen)
		wheel.materialName = validHit.materialName or mat.name
		wheel.highTireAdhesion = if validHit.highTireAdhesion ~= nil
			then validHit.highTireAdhesion
			else mat.highTireAdhesion
		wheel.surfaceGrip = (validHit.surfaceGrip or 1.0) * mat.friction
		wheel.slopeGripMinDot = mat.slopeGripMinDot

		local denom = Math3D.dot(normalWS, wheelDirWS)
		if denom >= susp.minContactDot then
			wheel.suspensionRelVel = 0.0
			wheel.clippedInvContactDot = susp.maxInvContactDot
		else
			local invDot = -1.0 / denom
			local relPos = Math3D.sub(validHit.point, state.pos)
			local vPoint = velocityAtRelPos(state, relPos)
			local projVel = Math3D.dot(normalWS, vPoint)
			wheel.suspensionRelVel = projVel * invDot
			wheel.clippedInvContactDot = invDot
		end
		return true
	end

	clearWheelContact(wheel, hpWS, wheelDirWS, rayLen)
	return false
end

-- A wall beside the kart never catches it. When no wheel is on a surface that can hold it (KartSolver.isWheelSupport),
-- every wheel is released if the kart was airborne, so a fall past a wall neither grips it nor turns gravity towards
-- it, or if any hit is `has-gravity`. A kart already standing keeps its plain-wall hits (tipped against a step, it
-- drives off them as btKart would). Returns the number of wheels left in contact.
local function releaseWallOnlyContacts(state: KartState, wheelDirWS: Vec3, numGrounded: number): number
	local turnsGravity = false
	for _, wheel in state.wheels do
		if wheel.isInContact then
			if KartSolver.isWheelSupport(state.rot, wheel.contactNormalWS, wheel.materialName) then
				return numGrounded
			end
			turnsGravity = turnsGravity or SurfaceMaterials.get(wheel.materialName).hasGravity
		end
	end
	if state.numWheelsOnGround > 0 and not turnsGravity then
		return numGrounded
	end
	local susp = KartTuning.suspension
	local rayLen = susp.rest + susp.travel + susp.rayExtraLength
	for _, wheel in state.wheels do
		if wheel.isInContact then
			clearWheelContact(wheel, wheel.hardPointWS, wheelDirWS, rayLen)
		end
	end
	return 0
end

-- The normal of the `has-gravity` surface just under an airborne kart's underside, which sets gravity and the
-- self-righting direction (kart.cpp:L1560-L1573, L1625-L1638; btKart.cpp:L441): a kart that hops on a pipe wall or an
-- upside-down road falls back onto it. nil when there is none, or when it is a wall beside an upright kart.
local function airborneGravityUp(state: KartState, worldQuery: WorldQuery, chassisUp: Vec3): Vec3?
	local colCfg = KartTuning.collision
	local from: Vec3 = { x = 0, y = 0, z = 0 }
	for i = 1, 4 do
		from = Math3D.add(from, Math3D.scale(state.wheels[i].hardPointWS, 0.25))
	end
	from = Math3D.add(from, Math3D.scale(chassisUp, colCfg.wheelRayOriginBias)) -- upstream's 0.3 m epsilon
	local hit =
		worldQuery.raycast(from, Math3D.scale(chassisUp, -1.0), colCfg.wheelRayOriginBias + colCfg.gravityProbeM)
	if hit == nil or not SurfaceMaterials.get(hit.materialName).hasGravity then
		return nil
	end
	local normal = Math3D.normalize(hit.normal, chassisUp)
	return if Math3D.dot(normal, chassisUp) > colCfg.drivableNormalMinY then normal else nil
end

-- Steep-slope wheel adhesion (src/karts/kart.cpp:L2906-L2958)
local function computeSlopeGrip(wheel: WheelState, gravityUp: Vec3): (number, boolean)
	if wheel.highTireAdhesion then
		return 1.0, false
	end
	local tire = KartTuning.tire
	local d = Math3D.dot(wheel.contactNormalWS, gravityUp)
	if wheel.slopeGripMinDot ~= nil and d >= wheel.slopeGripMinDot then
		return 1.0, false
	end
	if d > tire.slidingFullNormalDot then
		return 1.0, false
	elseif d < tire.slidingMinNormalDot then
		return 0.0, true
	end
	return math.clamp((d - tire.slidingMinNormalDot) / tire.slidingRampDivisor, 0.0, 1.0), true
end

-- Unit surface normal under the kart: the sum of the contacting wheels' normals, or world up when airborne.
-- Stands in for Kart::getNormal() = TerrainInfo normal (kart.cpp:L3452-L3455), which btKart::adjustSpeed uses
-- (btKart.cpp:L974); one wheel's normal can differ from the rest at a seam of a slanted/banked surface.
local function computeKartNormal(state: KartState): Vec3
	local nx, ny, nz = 0.0, 0.0, 0.0
	for i = 1, 4 do
		local w = state.wheels[i]
		if w.isInContact then
			nx += w.contactNormalWS.x
			ny += w.contactNormalWS.y
			nz += w.contactNormalWS.z
		end
	end
	return Math3D.normalize({ x = nx, y = ny, z = nz }, { x = 0, y = 1, z = 0 })
end

-- Speed floor/ceiling enforcement (src/physics/btKart.cpp:L963-L993)
local function adjustSpeed(state: KartState, minSpeed: number, maxSpeed: number, groundNormal: Vec3)
	local speed = Math3D.len(state.linVel)
	if minSpeed > 0 and speed < minSpeed then
		if speed > 1e-6 then
			local upComp = Math3D.scale(groundNormal, Math3D.dot(groundNormal, state.linVel))
			local planar = Math3D.sub(state.linVel, upComp)
			local planarLen = Math3D.len(planar)
			if planarLen > 1e-6 then
				local ratio = minSpeed / planarLen
				state.linVel = Math3D.add(Math3D.scale(planar, ratio), upComp)
			end
		else
			-- Standing start (upstream does nothing at zero speed): launch along forward projected onto the
			-- surface plane so the kart is not pushed into or off a slanted surface.
			local _, _, fwd = Math3D.quatBasis(state.rot)
			local inPlane = Math3D.sub(fwd, Math3D.scale(groundNormal, Math3D.dot(groundNormal, fwd)))
			state.linVel = Math3D.scale(Math3D.normalize(inPlane, fwd), minSpeed)
		end
	elseif speed > 0 and maxSpeed >= 0 and speed > maxSpeed then
		local ratio = maxSpeed / speed
		state.linVel = Math3D.scale(state.linVel, ratio)
	end
end

local function computeChassisHalfExtents(profile: KartTuning.KartProfile): Vec3
	assert(
		profile.width > 0 and profile.collisionHeight > 0 and profile.length > 0,
		string.format(
			"KartProfile '%s' has non-positive collision dimensions (w=%.4f h=%.4f l=%.4f)",
			tostring(profile.kartId),
			profile.width,
			profile.collisionHeight,
			profile.length
		)
	)
	return {
		x = 0.5 * profile.width,
		y = 0.5 * profile.collisionHeight,
		z = 0.5 * profile.length,
	}
end

local function computeBoxCenter(pos: Vec3, rot: Quat, halfExtents: Vec3): Vec3
	local _, up, _ = Math3D.quatBasis(rot)
	return Math3D.add(pos, Math3D.scale(up, halfExtents.y))
end

local function gatherWheelBottomContacts(state: KartState, minSuspLen: number, contacts: { Contact }): number
	local maxComp = 0.0
	for i = 1, 4 do
		local w = state.wheels[i]
		if w.isInContact then
			if w.compressionRatio > maxComp then
				maxComp = w.compressionRatio
			end
			if w.rawHitDistance < minSuspLen then
				table.insert(contacts, {
					point = w.contactPointWS,
					normal = w.contactNormalWS,
					depth = minSuspLen - w.rawHitDistance,
					materialName = w.materialName,
					isWheel = true,
				})
				state.depenetrationCount += 1
			end
		end
	end
	return maxComp
end

-- Bullet reports kart-vs-terrain hits to Kart::crashed (src/physics/physics.cpp:L667); here a chassis
-- contact steeper than a drivable surface stands in for that terrain hit.
-- A floor, not a wall: faces world up, or is a `has-gravity` surface facing the kart's up. On those the road can be
-- the inside of a pipe or a loop, where gravity follows the surface normal (kart.cpp:L1513-L1529).
local function isFloorContact(state: KartState, normal: Vec3, materialName: string?): boolean
	local minDot = KartTuning.collision.drivableNormalMinY
	if normal.y > minDot then
		return true
	end
	if not SurfaceMaterials.get(materialName).hasGravity then
		return false
	end
	local _, up, _ = Math3D.quatBasis(state.rot)
	return Math3D.dot(normal, up) > minDot
end

local function noteWallCrash(state: KartState, normal: Vec3, materialName: string?)
	dbgFlags.contact = true
	dbgFlags.normal = normal
	if not isFloorContact(state, normal, materialName) then
		state.wallCrashed = true
	end
end

local function gatherChassisOverlapContacts(
	state: KartState,
	worldQuery: WorldQuery,
	halfExtents: Vec3,
	contacts: { Contact }
): boolean
	local checkFn = worldQuery.checkChassisOverlap
	local sweepFn = worldQuery.sweepChassis
	if checkFn == nil then
		return false
	end

	local boxCenter = computeBoxCenter(state.pos, state.rot, halfExtents)
	if not checkFn(boxCenter, state.rot, halfExtents) then
		return false
	end
	if sweepFn == nil then
		return true
	end

	local colCfg = KartTuning.collision
	-- 1) Sweep from last non-overlapping pose to current pose to recover penetration normal
	local safeCenter = computeBoxCenter(state.lastSafePos, state.lastSafeRot, halfExtents)
	local recoveryDelta = Math3D.sub(boxCenter, safeCenter)
	local recoveryDist = Math3D.len(recoveryDelta)
	if recoveryDist > 1e-5 then
		local recHit = sweepFn(safeCenter, state.lastSafeRot, halfExtents, recoveryDelta)
		if recHit ~= nil and not SurfaceMaterials.get(recHit.materialName).ignore then
			local recNormal = Math3D.normalize(recHit.normal, { x = 0, y = 1, z = 0 })
			local depth = (1.0 - math.clamp(recHit.fraction, 0.0, 1.0)) * recoveryDist + colCfg.sweepSkinWidth
			table.insert(contacts, {
				point = recHit.point,
				normal = recNormal,
				depth = depth,
				materialName = recHit.materialName,
				isWheel = false,
			})
			state.chassisSweepHitCount += 1
			noteWallCrash(state, recNormal, recHit.materialName)
		end
	end

	-- 2) 6-axis shrunk-core outward probes handle pure rotation and multi-wall inside corners
	local right, up, fwd = Math3D.quatBasis(state.rot)
	local coreR = colCfg.overlapCoreRatio
	local perpR = colCfg.overlapPerpRatio
	local probes: { { dir: Vec3, core: Vec3, sweepDist: number } } = {
		{
			dir = right,
			core = { x = halfExtents.x * coreR, y = halfExtents.y * perpR, z = halfExtents.z * perpR },
			sweepDist = halfExtents.x * (1.0 - coreR) + colCfg.sweepSkinWidth,
		},
		{
			dir = Math3D.scale(right, -1.0),
			core = { x = halfExtents.x * coreR, y = halfExtents.y * perpR, z = halfExtents.z * perpR },
			sweepDist = halfExtents.x * (1.0 - coreR) + colCfg.sweepSkinWidth,
		},
		{
			dir = fwd,
			core = { x = halfExtents.x * perpR, y = halfExtents.y * perpR, z = halfExtents.z * coreR },
			sweepDist = halfExtents.z * (1.0 - coreR) + colCfg.sweepSkinWidth,
		},
		{
			dir = Math3D.scale(fwd, -1.0),
			core = { x = halfExtents.x * perpR, y = halfExtents.y * perpR, z = halfExtents.z * coreR },
			sweepDist = halfExtents.z * (1.0 - coreR) + colCfg.sweepSkinWidth,
		},
		{
			dir = up,
			core = { x = halfExtents.x * perpR, y = halfExtents.y * coreR, z = halfExtents.z * perpR },
			sweepDist = halfExtents.y * (1.0 - coreR) + colCfg.sweepSkinWidth,
		},
		{
			dir = Math3D.scale(up, -1.0),
			core = { x = halfExtents.x * perpR, y = halfExtents.y * coreR, z = halfExtents.z * perpR },
			sweepDist = halfExtents.y * (1.0 - coreR) + colCfg.sweepSkinWidth,
		},
	}

	for _, probe in probes do
		local hit = sweepFn(boxCenter, state.rot, probe.core, Math3D.scale(probe.dir, probe.sweepDist))
		if hit ~= nil and not SurfaceMaterials.get(hit.materialName).ignore then
			local penDepth = probe.sweepDist * (1.0 - math.clamp(hit.fraction, 0.0, 1.0))
			if penDepth > 0.0 then
				local hitNormal = Math3D.normalize(hit.normal, Math3D.scale(probe.dir, -1.0))
				table.insert(contacts, {
					point = hit.point,
					normal = hitNormal,
					depth = penDepth,
					materialName = hit.materialName,
					isWheel = false,
				})
				state.chassisSweepHitCount += 1
				noteWallCrash(state, hitNormal, hit.materialName)
			end
		end
	end

	return true
end

local function evalWallRestitution(speedMps: number): number
	return Math3D.evalPiecewiseLinear(KartTuning.collision.wallRestitution, math.abs(speedMps))
end

local function resolveContacts(state: KartState, contacts: { Contact })
	local colCfg = KartTuning.collision
	for _, c in contacts do
		if SurfaceMaterials.get(c.materialName).collisionReaction == "reset" then
			state.resetTriggered = true
			state.lastCollisionReaction = "reset"
		end
		if c.depth > 0.0 then
			state.pos = Math3D.add(state.pos, Math3D.scale(c.normal, c.depth))
		end
		local vn = Math3D.dot(state.linVel, c.normal)
		if vn < 0.0 then
			local noBounce = c.isWheel
				or isFloorContact(state, c.normal, c.materialName)
				or (math.abs(vn) < colCfg.restContactBounceVel)
			local restitution = if noBounce then 0.0 else evalWallRestitution(state.speed)
			state.linVel = Math3D.sub(state.linVel, Math3D.scale(c.normal, (1.0 + restitution) * vn))
		end
		local relC = Math3D.sub(c.point, state.pos)
		local vPoint = velocityAtRelPos(state, relC)
		local vcn = Math3D.dot(vPoint, c.normal)
		if vcn < 0.0 then
			local effInv = computeEffectiveInvMass(state, relC, c.normal)
			if effInv > 1e-9 then
				applyImpulseAtPoint(state, Math3D.scale(c.normal, -vcn / effInv), relC)
			end
		end
	end
end

-- Raises a kart that ended a cannon flight below the landing surface so it rests above it
-- (TrackObjectTuning.cannon.LANDING_*). Bullet's wheel rays do this for free upstream.
-- A grounded chassis that still overlaps the surface after contact resolution (a hard landing that bottoms out the
-- suspension, a road seam) is lifted out along the ground normal, and loses only its into-surface velocity: Bullet
-- applies a normal contact impulse only, so tangential speed survives a landing (btKart.cpp suspension rays keep the
-- wheels on the surface; Kart::crashed zeroes the terrain impulse, kart.cpp:L2376). Returns true when the chassis is free.
local function liftOutAlongNormal(state: KartState, worldQuery: WorldQuery, halfExtents: Vec3, normal: Vec3): boolean
	local colCfg = KartTuning.collision
	local overlapFn = worldQuery.checkChassisOverlap
	if overlapFn == nil then
		return false
	end
	for i = 1, colCfg.stuckLiftMaxSteps do
		local lifted = Math3D.add(state.pos, Math3D.scale(normal, colCfg.stuckLiftStepM * i))
		if not overlapFn(computeBoxCenter(lifted, state.rot, halfExtents), state.rot, halfExtents) then
			state.pos = lifted
			local vn = Math3D.dot(state.linVel, normal)
			if vn < 0.0 then
				state.linVel = Math3D.sub(state.linVel, Math3D.scale(normal, vn))
			end
			return true
		end
	end
	return false
end

-- Pushes an embedded chassis out along the shortest of ±world-up and ±chassis axes (see KartTuning.collision.embedEscape*).
-- Returns true when a free pose was found and applied; velocity keeps its component along the push (gravity then acts).
-- `sideways`: a grounded chassis (caught on a post or a fence end) goes out level only, never through its floor.
local function escapeEmbeddedChassis(
	state: KartState,
	worldQuery: WorldQuery,
	halfExtents: Vec3,
	sideways: boolean?
): boolean
	local overlapFn = worldQuery.checkChassisOverlap
	if overlapFn == nil then
		return false
	end
	local colCfg = KartTuning.collision
	local right, up, fwd = Math3D.quatBasis(state.rot)
	local dirs: { Vec3 } = {
		{ x = 0, y = -1, z = 0 },
		{ x = 0, y = 1, z = 0 },
		Math3D.scale(up, -1.0),
		up,
		right,
		Math3D.scale(right, -1.0),
		fwd,
		Math3D.scale(fwd, -1.0),
	}
	if sideways then
		dirs = {}
		for _, d in { right, Math3D.scale(right, -1.0), fwd, Math3D.scale(fwd, -1.0) } do
			table.insert(dirs, Math3D.normalize({ x = d.x, y = 0, z = d.z }, { x = 1, y = 0, z = 0 }))
		end
	end
	for i = 1, colCfg.embedEscapeMaxSteps do
		for _, dir in dirs do
			local moved = Math3D.add(state.pos, Math3D.scale(dir, colCfg.embedEscapeStepM * i))
			if not overlapFn(computeBoxCenter(moved, state.rot, halfExtents), state.rot, halfExtents) then
				state.pos = moved
				local vn = Math3D.dot(state.linVel, dir)
				if vn < 0.0 then
					state.linVel = Math3D.sub(state.linVel, Math3D.scale(dir, vn))
				end
				return true
			end
		end
	end
	return false
end

-- An airborne chassis whose new pose overlaps geometry: find a free pose beside it and lose only the into-surface
-- speed, so gravity keeps acting (Bullet applies a normal contact impulse only; docs/divergences.md). Returns false when
-- no sideways pose within the stuckLift range is free.
local function deflectAirborneChassis(state: KartState, worldQuery: WorldQuery, halfExtents: Vec3): boolean
	local overlapFn = worldQuery.checkChassisOverlap
	if overlapFn == nil then
		return false
	end
	local colCfg = KartTuning.collision
	local blocked = state.pos
	local rot = state.lastSafeRot
	local function free(pos: Vec3): boolean
		return not overlapFn(computeBoxCenter(pos, rot, halfExtents), rot, halfExtents)
	end
	-- The turn alone was in the way: keep the translation and the velocity.
	if free(blocked) then
		state.rot = { w = rot.w, x = rot.x, y = rot.y, z = rot.z }
		state.angVel = { x = 0, y = 0, z = 0 }
		return true
	end

	-- Surface normal, swept from behind the last free pose so the sweep does not start inside the contact tolerance.
	local normal: Vec3? = nil
	local delta = Math3D.sub(blocked, state.lastSafePos)
	local dist = Math3D.len(delta)
	if worldQuery.sweepChassis ~= nil and dist > 1e-6 then
		local back = Math3D.scale(delta, colCfg.airSweepBackoffM / dist)
		local hit = worldQuery.sweepChassis(
			computeBoxCenter(Math3D.sub(state.lastSafePos, back), rot, halfExtents),
			rot,
			halfExtents,
			Math3D.add(delta, back)
		)
		if hit ~= nil and not SurfaceMaterials.get(hit.materialName).ignore then
			normal = Math3D.normalize(hit.normal, { x = 0, y = 1, z = 0 })
		end
	end

	local right, _, fwd = Math3D.quatBasis(rot)
	local side = Math3D.normalize({ x = right.x, y = 0, z = right.z }, { x = 1, y = 0, z = 0 })
	local ahead = Math3D.normalize({ x = fwd.x, y = 0, z = fwd.z }, { x = 0, y = 0, z = 1 })
	local dirs: { Vec3 } = {
		side,
		Math3D.scale(side, -1.0),
		ahead,
		Math3D.scale(ahead, -1.0),
		Math3D.normalize(Math3D.add(side, ahead), side),
		Math3D.normalize(Math3D.sub(side, ahead), side),
		Math3D.normalize(Math3D.sub(ahead, side), side),
		Math3D.scale(Math3D.normalize(Math3D.add(side, ahead), side), -1.0),
	}
	if normal ~= nil then
		table.insert(dirs, 1, normal)
	end
	for i = 1, colCfg.stuckLiftMaxSteps do
		for _, dir in dirs do
			local moved = Math3D.add(blocked, Math3D.scale(dir, colCfg.stuckLiftStepM * i))
			if free(moved) then
				-- The real surface normal when the sweep found one; otherwise the way out stands in for it.
				local n = normal or dir
				local vn = Math3D.dot(state.linVel, n)
				if vn < 0.0 then
					state.linVel = Math3D.sub(state.linVel, Math3D.scale(n, vn))
				end
				state.pos = moved
				state.rot = { w = rot.w, x = rot.x, y = rot.y, z = rot.z }
				state.angVel = { x = 0, y = 0, z = 0 }
				return true
			end
		end
	end
	return false
end

-- A kart held up only by the rim of its box slides off the side its middle hangs over (KartTuning.collision.tipOff*).
local function tipOffLedge(state: KartState, worldQuery: WorldQuery, halfExtents: Vec3, contact: Vec3)
	local colCfg = KartTuning.collision
	local center = computeBoxCenter(state.pos, state.rot, halfExtents)
	if worldQuery.raycast(center, { x = 0, y = -1, z = 0 }, halfExtents.y + colCfg.tipOffProbeM) ~= nil then
		return
	end
	local away = { x = center.x - contact.x, y = 0, z = center.z - contact.z }
	if Math3D.lenSq(away) < 1e-6 then
		return
	end
	local dir = Math3D.normalize(away, { x = 1, y = 0, z = 0 })
	local speed = Math3D.dot(state.linVel, dir)
	if speed < colCfg.tipOffSpeed then
		state.linVel = Math3D.add(state.linVel, Math3D.scale(dir, colCfg.tipOffSpeed - speed))
	end
end

local function liftOutOfSurface(state: KartState, worldQuery: WorldQuery)
	local cfg = TrackObjectTuning.cannon
	local origin: Vec3 = { x = state.pos.x, y = state.pos.y + cfg.LANDING_PROBE_UP_M, z = state.pos.z }
	local hit = worldQuery.raycast(origin, { x = 0, y = -1, z = 0 }, cfg.LANDING_PROBE_UP_M + cfg.LANDING_PROBE_DOWN_M)
	if hit ~= nil and hit.point.y + cfg.LANDING_CLEARANCE_M > state.pos.y then
		state.pos = { x = state.pos.x, y = hit.point.y + cfg.LANDING_CLEARANCE_M, z = state.pos.z }
	end
	state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
	state.lastSafeRot = { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z }
end

local function stepImpl(state: KartState, input: KartInput, worldQuery: WorldQuery, dt: number)
	state.prevPos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
	state.wallCrashed = false
	state.checkPrevOverride = nil
	state.rescueJustFinished = false
	if ItemEffectState.isDriverInputSuppressed(state.itemEffect) then
		local wasRescue = state.itemEffect.effectType == ItemEffectState.EFFECT_RESCUE
		local effStep = ItemEffectState.tick(state.itemEffect, input.steer)
		state.rescueTicks = 0
		state.rescueTicks = if state.itemEffect.effectType == ItemEffectState.EFFECT_RESCUE
			then state.itemEffect.ticksRemaining
			else 0
		if effStep.explosionPos ~= nil then
			state.pos = effStep.explosionPos
		end
		if effStep.explosionRot ~= nil then
			state.rot = effStep.explosionRot
		end
		state.linVel = { x = 0, y = 0, z = 0 }
		state.angVel = { x = 0, y = 0, z = 0 }
		state.speed = 0.0
		state.steer = 0.0
		local noneCtrl: SkidControl = "NONE"
		state.latchedSkidControl = noneCtrl
		state.maxSlipAngleRad = 0.0
		state.frontSteerAngleRad = 0.0
		MaxSpeed.update(state.maxSpeedState, 1, false)
		if effStep.finishedExplosion then
			state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
			state.lastSafeRot = { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z }
			if wasRescue then
				-- Matches CheckManager::resetAfterKartMove (world.cpp:L955): landing a rescue must not fire a checkline.
				state.prevPos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
				state.rescueJustFinished = true
			end
		end
		if effStep.finishedCannon == true then
			-- ~CannonAnimation (cannon_animation.cpp:L243-L247): leave at engine max speed along the kart's
			-- forward axis with no spin; the first check segment starts at the launch point.
			local maxSpeed = state.profile.maxSpeed
			state.linVel = CannonAnimation.exitVelocity(state.rot, maxSpeed)
			state.speed = maxSpeed
			state.checkPrevOverride = effStep.cannonOrigin
			liftOutOfSurface(state, worldQuery)
		end
		return
	end
	local effStep = ItemEffectState.tick(state.itemEffect)
	state.rescueTicks = 0

	local profile = state.profile
	local suspCfg = KartTuning.suspension
	local stabCfg = KartTuning.stability
	local engCfg = KartTuning.engine
	local gravity = state.gravity
	local gravityUp: Vec3 = { x = 0, y = 1, z = 0 }

	-- 1. Smooth steer input & resolve drift latch
	updateSmoothedSteer(state, input, dt)
	local skidControl: SkidControl = resolveSkidControl(state, input)

	-- Refresh forward signed speed before controller/skidding update
	local chassisRight, chassisUp, chassisFwd = Math3D.quatBasis(state.rot)
	local rawSignedSpeed = Math3D.dot(state.linVel, chassisFwd)
	state.speed = if math.abs(rawSignedSpeed) < KartTuning.physics.SPEED_DEADBAND then 0.0 else rawSignedSpeed

	-- 2. 4-wheel suspension raycasts with 0.95x inward seam fallback (btKart.cpp:L225-L243)
	local wheelDirWS = Math3D.scale(chassisUp, -1.0)
	local numGrounded = 0
	for i = 1, 4 do
		local hit = raycastWheel(state, i, worldQuery, wheelDirWS, 1.0)
		if not hit then
			hit = raycastWheel(state, i, worldQuery, wheelDirWS, suspCfg.seamRetryFraction)
		end
		if hit then
			numGrounded += 1
		end
	end
	if numGrounded > 0 then
		numGrounded = releaseWallOnlyContacts(state, wheelDirWS, numGrounded)
	end
	state.numWheelsOnGround = numGrounded
	state.isOnGround = (numGrounded == 4)
	if numGrounded > 0 then
		state.airborneDescentTicks = 0
	end

	-- 2b. Surface material effects: slowdown, reset, pushback (kart.cpp:L1709-L1737, L2445-L2460)
	state.resetTriggered = false
	state.lastCollisionReaction = "normal"
	if state.bounceBackTicks > 0 then
		state.bounceBackTicks -= 1
	end

	local selectedMat: SurfaceMaterials.SurfaceMaterial? = nil
	if numGrounded > 0 then
		for i = 1, 4 do
			local w = state.wheels[i]
			if w.isInContact then
				local mat = SurfaceMaterials.get(w.materialName)
				local shouldSelect = (selectedMat == nil)
					or (mat.collisionReaction ~= "normal" and (selectedMat :: SurfaceMaterials.SurfaceMaterial).collisionReaction == "normal")
					or (mat.reset and not (selectedMat :: SurfaceMaterials.SurfaceMaterial).reset)
					or (
						(selectedMat :: SurfaceMaterials.SurfaceMaterial).collisionReaction == "normal"
						and not (selectedMat :: SurfaceMaterials.SurfaceMaterial).reset
						and (
							(mat.isZipper and not (selectedMat :: SurfaceMaterials.SurfaceMaterial).isZipper)
							or (
								not (selectedMat :: SurfaceMaterials.SurfaceMaterial).isZipper
								and (
									(
										mat.hasGravity
										and not (selectedMat :: SurfaceMaterials.SurfaceMaterial).hasGravity
									)
									or (
										mat.hasGravity
											== (selectedMat :: SurfaceMaterials.SurfaceMaterial).hasGravity
										and mat.maxSpeedFraction
											< (selectedMat :: SurfaceMaterials.SurfaceMaterial).maxSpeedFraction
									)
								)
							)
						)
					)
				if shouldSelect then
					selectedMat = mat
				end
			end
		end
	end

	local isStartPhase = KartSolver.isCountdownHold(state)

	local zipperInstantMinSpeed = 0.0
	if selectedMat ~= nil then
		state.activeMaterialName = selectedMat.name
		if isStartPhase then
			-- World::update calls makeKartRest() during start phase (world.cpp:L1208): suppress floor boosts,
			-- zippers, pushbacks, and reset triggers before GO! while keeping surface material name for telemetry.
			MaxSpeed.setSlowdown(state.maxSpeedState, "TERRAIN", 1.0, 0, -1)
		elseif selectedMat.collisionReaction == "reset" or (selectedMat.reset and state.isOnGround) then
			state.resetTriggered = true
			state.lastCollisionReaction = "reset"
		elseif selectedMat.collisionReaction == "push" then
			state.lastCollisionReaction = "push"
			if state.bounceBackTicks <= FixedStep.timeToTicks(0.2) then
				local dir = Math3D.normalize(state.linVel, chassisFwd)
				local push = { x = dir.x, y = 0.1, z = dir.z }
				applyImpulseAtPoint(state, Math3D.scale(push, -4000.0), { x = 0, y = 0, z = 0 })
				state.bounceBackTicks = FixedStep.timeToTicks(2.0)
			end
		elseif selectedMat.isZipper and state.isOnGround then
			-- Track <zipper> pad (kart.cpp:L1716-L1720, L2182-L2238, L2658-L2659)
			MaxSpeed.setSlowdown(state.maxSpeedState, "TERRAIN", 1.0, 0, -1)
			if KartSolver.debugDrop.enabled then
				local aiSlow = state.maxSpeedState.decreases["AI"]
				pushDebugRecord({
					kind = "zipper",
					kartId = state.profile.kartId,
					tick = state.race.raceTick,
					brake = input.brake,
					rawSignedSpeed = rawSignedSpeed,
					speed = Math3D.len(state.linVel),
					aiFraction = if aiSlow ~= nil and aiSlow.active then aiSlow.currentFraction else 1.0,
					currentMax = state.maxSpeedState.currentMaxSpeed,
					zipperTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "ZIPPER"),
					activates = not input.brake and rawSignedSpeed >= 0.0,
					pos = { state.pos.x, state.pos.y, state.pos.z },
					vel = { state.linVel.x, state.linVel.y, state.linVel.z },
					n1 = {
						state.wheels[1].contactNormalWS.x,
						state.wheels[1].contactNormalWS.y,
						state.wheels[1].contactNormalWS.z,
					},
					grounded = numGrounded,
					material = selectedMat.name,
				})
			end
			if not input.brake and rawSignedSpeed >= 0.0 then
				local z = KartTuning.zipper
				local maxInc = if selectedMat.zipperMaxSpeedIncrease >= 0
					then selectedMat.zipperMaxSpeedIncrease
					else z.maxSpeedIncrease
				local durSec = if selectedMat.zipperDuration >= 0 then selectedMat.zipperDuration else z.duration
				local gain = if selectedMat.zipperSpeedGain >= 0 then selectedMat.zipperSpeedGain else z.speedGain
				local fadeSec = if selectedMat.zipperFadeOutTime >= 0
					then selectedMat.zipperFadeOutTime
					else z.fadeOutTime
				local force = if selectedMat.zipperEngineForce >= 0 then selectedMat.zipperEngineForce else z.force
				zipperInstantMinSpeed = MaxSpeed.instantSpeedIncrease(
					state.maxSpeedState,
					"ZIPPER",
					maxInc,
					gain,
					force,
					FixedStep.timeToTicks(durSec),
					FixedStep.timeToTicks(fadeSec),
					math.max(0.0, rawSignedSpeed),
					true
				)
				if selectedMat.zipperMinSpeed > 0.0 then
					zipperInstantMinSpeed = math.max(zipperInstantMinSpeed, selectedMat.zipperMinSpeed)
				end
			end
		else
			MaxSpeed.setSlowdown(
				state.maxSpeedState,
				"TERRAIN",
				selectedMat.maxSpeedFraction,
				FixedStep.timeToTicks(selectedMat.slowdownTime),
				-1
			)
		end
	else
		state.activeMaterialName = "air"
	end

	-- 3. Drift state machine (Skidding::update) & MaxSpeed update
	local releaseBonus =
		Skidding.update(state.skid, 1, state.isOnGround, rawSignedSpeed, state.steer, skidControl, gravity)
	local instantMinSpeed = zipperInstantMinSpeed
	if releaseBonus ~= nil then
		if releaseBonus.timedRotationTicks > 0 then
			state.timedRotationTicks = releaseBonus.timedRotationTicks
			state.timedRotationRate = releaseBonus.timedRotationTotalRad
				/ FixedStep.ticksToTime(releaseBonus.timedRotationTicks)
		end
		if releaseBonus.tier >= 1 and releaseBonus.bonusTicks > 0 then
			local cat: MaxSpeed.SpeedIncreaseCategory = if releaseBonus.tier == 1 then "SKIDDING" else "RED_SKIDDING"
			instantMinSpeed = math.max(
				instantMinSpeed,
				MaxSpeed.instantSpeedIncrease(
					state.maxSpeedState,
					cat,
					releaseBonus.bonusSpeed,
					releaseBonus.instantGain,
					releaseBonus.bonusForce,
					releaseBonus.bonusTicks,
					releaseBonus.fadeOutTicks,
					math.max(0.0, rawSignedSpeed),
					state.isOnGround
				)
			)
		end
	end
	MaxSpeed.update(state.maxSpeedState, 1, state.isOnGround)
	Nitro.update(
		state.nitro,
		profile.nitro,
		state.maxSpeedState,
		1,
		Nitro.isControlEngaged(input.nitro == true, input.accel, input.brake),
		state.isOnGround
	)
	MaxSpeed.update(state.maxSpeedState, 0, state.isOnGround)

	-- Front wheel steer angle from speed-indexed R(v) * skidding.steeringFraction (kart.cpp:L2649-L2651)
	local frontSteerAngle = getMaxSteerAngle(profile, rawSignedSpeed) * state.skid.steeringFraction
	state.frontSteerAngleRad = frontSteerAngle

	-- 4. Powertrain: gears, nitro engineMult, air drag, brakes, reverse, parking brake (kart.cpp:L2779-L2893)
	local effMass = getEffectiveMass(state)
	local isParachute = (state.attachmentType == ItemTuning.ATTACHMENT_PARACHUTE and state.attachmentTicksLeft > 0)
	ItemEffectState.setParachuteDrag(state.itemEffect, isParachute)
	local dragMultiplier = ItemEffectState.getAirDragMultiplier(state.itemEffect)
	if not isStartPhase and effStep.externalPullAccel ~= nil then
		applyImpulseAtPoint(state, Math3D.scale(effStep.externalPullAccel, effMass * dt), { x = 0, y = 0, z = 0 })
	end
	local baseWheelForce = getActualWheelForce(profile, rawSignedSpeed, state.maxSpeedState.additionalEngineForce)
	if MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "NITRO") > 0 then
		baseWheelForce *= profile.nitro.engineMult
	end

	-- Floor bubblegum zeroes engine power and applies yaw torque (kart.cpp:L1385-L1386, L2791-L2798)
	local bubblegumActive = ItemEffectState.isThrottleSuppressed(state.itemEffect)
		or effStep.activeType == ItemEffectState.EFFECT_BUBBLEGUM_SLOW
	if effStep.activeType == ItemEffectState.EFFECT_BUBBLEGUM_SLOW and effStep.bubblegumTorqueY ~= 0.0 then
		applyWorldTorqueImpulse(state, { x = 0, y = effStep.bubblegumTorqueY * dt, z = 0 })
	end

	local accel = math.clamp(input.accel, 0.0, 1.0)
	local appliedEngineForce = 0.0
	local brakeLimit = 0.0

	if accel > 0 then
		if bubblegumActive then
			appliedEngineForce = 0.0
		else
			local power = baseWheelForce
			if rawSignedSpeed < 0 then
				power *= engCfg.reverseAccelMultiplier
			end
			power = applyAirFriction(power, rawSignedSpeed, effMass, dragMultiplier)
			appliedEngineForce = power * accel
		end
		state.brakeTicks = 0
	else
		local brakingPower = baseWheelForce
		local netPower = applyAirFriction(baseWheelForce, rawSignedSpeed, effMass, dragMultiplier)
		if input.brake then
			if rawSignedSpeed > 0 then
				appliedEngineForce = netPower - brakingPower * engCfg.brakePowerMultiplier
				state.brakeTicks += 1
				local mult = 1.0 + FixedStep.ticksToTime(state.brakeTicks) * profile.brakeTimeIncrease
				brakeLimit = profile.brakeFactor * mult
			else
				brakeLimit = 0.0
				local maxRev = state.maxSpeedState.currentMaxSpeed * profile.maxSpeedReverseRatio
				if -rawSignedSpeed < maxRev then
					appliedEngineForce = netPower - brakingPower * engCfg.brakePowerMultiplier
				else
					appliedEngineForce = 0.0
				end
			end
		else
			state.brakeTicks = 0
			if math.abs(rawSignedSpeed) < engCfg.parkBrakeMaxSpeed then
				appliedEngineForce = 0.0
				brakeLimit = engCfg.parkBrakeForce
			else
				appliedEngineForce = netPower - brakingPower
				brakeLimit = 0.0
			end
		end
	end

	-- 5. Apply gravity & airborne stabilization (btKart.cpp:L438-L461, kart.cpp:L1513-L1529, L1632-L1638)
	local effectiveGravityUp = gravityUp
	if selectedMat ~= nil and selectedMat.hasGravity and numGrounded > 0 then
		local nx, ny, nz = 0.0, 0.0, 0.0
		for i = 1, 4 do
			local w = state.wheels[i]
			if w.isInContact then
				nx += w.contactNormalWS.x
				ny += w.contactNormalWS.y
				nz += w.contactNormalWS.z
			end
		end
		effectiveGravityUp = Math3D.normalize({ x = nx, y = ny, z = nz }, gravityUp)
	elseif numGrounded == 0 and not isStartPhase then
		effectiveGravityUp = airborneGravityUp(state, worldQuery, chassisUp) or gravityUp
	end
	state.linVel.x -= effectiveGravityUp.x * gravity * dt
	state.linVel.y -= effectiveGravityUp.y * gravity * dt
	state.linVel.z -= effectiveGravityUp.z * gravity * dt
	if not isStartPhase and worldQuery.updraft ~= nil then
		worldQuery.updraft(state.pos, state.linVel, dt)
	end

	-- OpenKart airborne nitro (docs/divergences.md, STK gate at kart.cpp:L2268): with no wheel on the ground there is
	-- no traction, so the nitro engine force the wheels would apply becomes forward thrust on the horizontal heading,
	-- up to the boosted target speed (MaxSpeed currentMaxSpeed). Only while the nitro burn is active and throttle held.
	if numGrounded == 0 and state.nitro.active and accel > 0 and not isStartPhase then
		local _, _, nitroFwd = Math3D.quatBasis(state.rot)
		local horiz = Math3D.normalize({ x = nitroFwd.x, y = 0, z = nitroFwd.z }, nitroFwd)
		local vAlong = Math3D.dot(state.linVel, horiz)
		local target = state.maxSpeedState.currentMaxSpeed
		if vAlong < target then
			local dv = math.min(baseWheelForce * accel / effMass * dt, target - vAlong)
			state.linVel = Math3D.add(state.linVel, Math3D.scale(horiz, dv))
		end
	end

	if numGrounded == 0 then
		-- Zero pitch & roll angVel, then apply uprighting torque impulse (btKart.cpp:L448-L460)
		local axis = Math3D.cross(chassisUp, effectiveGravityUp)
		state.angVel.x = 0
		state.angVel.z = 0
		applyWorldTorqueImpulse(state, Math3D.scale(axis, stabCfg.smoothFlyingImpulse))
	end

	if not state.isOnGround then
		local damp = KartTuning.air.angularDampingPerTick
		state.angVel.x *= damp.x
		state.angVel.y *= damp.y
		state.angVel.z *= damp.z
	end

	-- 6. Suspension spring-damper forces & off-ground wheel pull (btKart.cpp:L465-L500, L586-L639)
	for i = 1, 4 do
		local w = state.wheels[i]
		if not w.isInContact then
			-- Pulls lifted wheel toward ground; adds -8 m/s^2 airborne gravity across 4 wheels
			w.suspensionForce = -stabCfg.trackConnectionAccel * effMass
		else
			local lengthDiff = suspCfg.rest - w.suspensionLength
			if suspCfg.expSpringResponse then
				lengthDiff *= math.abs(lengthDiff) / suspCfg.rest
			end
			local springTerm = suspCfg.stiffness * lengthDiff * w.clippedInvContactDot
			local damping = if w.suspensionRelVel < 0
				then KartTuning.wheels.dampingCompression
				else KartTuning.wheels.dampingRelaxation
			local fWheel = (springTerm - damping * w.suspensionRelVel) * effMass
			w.suspensionForce = math.clamp(fWheel, 0.0, suspCfg.maxForce)
		end

		local impulse = Math3D.scale(w.contactNormalWS, w.suspensionForce * dt)
		local relPos = if w.isInContact then Math3D.sub(w.contactPointWS, state.pos) else { x = 0, y = 0, z = 0 }
		applyImpulseAtPoint(state, impulse, relPos)
	end

	-- 4-wheel speed-proportional downforce (btKart.cpp:L493-L500), tick-rate normalized
	if numGrounded == 4 and stabCfg.downwardImpulseFactor ~= 0 then
		local downMag = -math.abs(rawSignedSpeed) * stabCfg.downwardImpulseFactor * (dt * KartTuning.physics.FPS)
		local downImp = Math3D.scale(chassisUp, downMag)
		applyImpulseAtPoint(state, downImp, { x = 0, y = 0, z = 0 })
	end

	-- 7. Longitudinal & slip-angle lateral tire impulses (docs/physics-spec.md §4.3)
	local wheelFwdImp = { 0.0, 0.0, 0.0, 0.0 }
	local wheelLatImp = { 0.0, 0.0, 0.0, 0.0 }
	local wheelFwdDirs: { Vec3 } = {}
	local wheelAxleDirs: { Vec3 } = {}
	local wheelRelLat: { Vec3 } = {}
	local wheelVLat = { 0.0, 0.0, 0.0, 0.0 }
	local maxAbsSlip = 0.0

	local isDrifting = (state.skid.state == "SKID_ACCUMULATE_LEFT" or state.skid.state == "SKID_ACCUMULATE_RIGHT")
	local knockbackGrip = if state.timedImpulseTicks > 0 then 0.0 else 1.0
	local totalBrakeStopNeeded = 0.0
	local totalBrakeDesired = 0.0
	local isReversing = rawSignedSpeed < -KartTuning.reverse.minSpeed

	for i = 1, 4 do
		local w = state.wheels[i]
		w.slipAngleRad = 0.0
		wheelFwdDirs[i] = chassisFwd
		wheelAxleDirs[i] = chassisRight
		wheelRelLat[i] = { x = 0, y = 0, z = 0 }

		if w.isInContact then
			local isFront = (i == 1 or i == 2)
			local steerAng = if isFront then frontSteerAngle else 0.0

			-- Rotate chassisRight around chassisUp by +steerAng (steer > 0 turns +Z toward +X right)
			local rawAxle = if steerAng ~= 0
				then Math3D.quatRotateVec(Math3D.quatFromAxisAngle(chassisUp, steerAng), chassisRight)
				else chassisRight
			-- Project axle onto contact plane
			local nDotAxle = Math3D.dot(rawAxle, w.contactNormalWS)
			local axle = Math3D.normalize(Math3D.sub(rawAxle, Math3D.scale(w.contactNormalWS, nDotAxle)), chassisRight)
			-- Wheel forward = axle x normal (check: (+1,0,0) x (0,1,0) = (0,0,+1) = +Z forward!)
			local fwd = Math3D.normalize(Math3D.cross(axle, w.contactNormalWS), chassisFwd)

			wheelAxleDirs[i] = axle
			wheelFwdDirs[i] = fwd

			-- Project out suspension axis first so vertical lever arm induces zero phantom lift/roll torque (btKart.cpp:L858-L878)
			local relPos = Math3D.sub(w.contactPointWS, state.pos)
			local deltaVec = Math3D.sub(w.hardPointWS, w.contactPointWS)
			local deltaLen = Math3D.len(deltaVec)
			local relLat = relPos
			if deltaLen > 1e-6 then
				local dUnit = Math3D.scale(deltaVec, 1.0 / deltaLen)
				relLat = Math3D.sub(relLat, Math3D.scale(dUnit, Math3D.dot(relLat, dUnit)))
			end
			local upDot = Math3D.dot(relLat, chassisUp)
			relLat = Math3D.sub(relLat, Math3D.scale(chassisUp, upDot * (1.0 - stabCfg.rollInfluence)))
			wheelRelLat[i] = relLat

			local vPoint = velocityAtRelPos(state, relPos)
			local vFwd = Math3D.dot(vPoint, fwd)
			local vLat = Math3D.dot(vPoint, axle)
			wheelVLat[i] = vLat

			-- Guarded slip angle (zero-velocity floor & reverse |v_fwd| guard)
			local alpha = KartSolver.computeSlipAngle(vFwd, vLat)
			w.slipAngleRad = alpha
			if math.abs(alpha) > maxAbsSlip then
				maxAbsSlip = math.abs(alpha)
			end

			-- Effective grip scale
			local slopeGrip, slidingActive = computeSlopeGrip(w, effectiveGravityUp)
			local driftGrip = if not isFront and isDrifting then KartTuning.tire.driftRearGripScale else 1.0
			local gEff = slopeGrip * w.surfaceGrip * driftGrip * knockbackGrip

			-- Longitudinal impulse: 0.4 front / 0.6 rear 4WD split (kart.cpp:L3084-L3085)
			local driveSplit = if isFront then engCfg.frontWheelDriveSplit else engCfg.rearWheelDriveSplit
			local jFwd = 0.0
			if appliedEngineForce ~= 0 then
				jFwd = (appliedEngineForce * driveSplit) * dt
			elseif brakeLimit > 0 then
				local stopImp = -vFwd * effMass / numGrounded
				local maxImp = brakeLimit
				jFwd = math.clamp(stopImp, -maxImp, maxImp)
				if math.abs(jFwd) < engCfg.lowBrakeShakeThreshold then
					jFwd *= engCfg.lowBrakeShakeScale
				end
				totalBrakeStopNeeded = -rawSignedSpeed * effMass
				totalBrakeDesired += jFwd
			end

			-- Lateral impulse from Pacejka-lite curve with per-wheel stop cap
			local jLat = 0.0
			if isReversing and gEff > 0 and w.suspensionForce > 0 then
				-- Upstream's no-slip side constraint (see KartTuning.reverse): without it the full reverse steer angle
				-- saturates the Pacejka curve and the kart spins out instead of following the front wheels.
				local effInvMass = computeEffectiveInvMass(state, relLat, axle)
				jLat = -vLat * KartTuning.reverse.lateralContactDamping * math.min(gEff, 1.0) / effInvMass
			elseif alpha ~= 0 and gEff > 0 and w.suspensionForce > 0 then
				local mu = math.abs(KartSolver.evaluateLateralGrip(alpha))
				local fLat = -Math3D.sign(vLat) * mu * gEff * w.suspensionForce
				local effInvMass = computeEffectiveInvMass(state, relLat, axle)
				local jStop = math.abs(vLat) / effInvMass
				jLat = math.clamp(fLat * dt, -jStop, jStop)
			end

			-- Traction circle coupling when sliding (btKart.cpp:L794-L828)
			if (slidingActive or state.timedImpulseTicks > 0) and gEff < 1.0 then
				local maxCombined = gEff * KartTuning.tire.muPeak * w.suspensionForce * dt
				local fx = jFwd * KartTuning.tire.fwdTractionScale
				local fy = jLat
				local mag = math.sqrt(fx * fx + fy * fy)
				if mag > maxCombined and mag > 1e-9 then
					local scale = maxCombined / mag
					jFwd *= scale
					jLat *= scale
				end
			end

			wheelFwdImp[i] = jFwd
			wheelLatImp[i] = jLat
		end
	end
	state.maxSlipAngleRad = maxAbsSlip

	-- Clamp combined parking/braking impulse so braking never overshoots zero speed
	if appliedEngineForce == 0 and brakeLimit > 0 and math.abs(totalBrakeDesired) > 1e-9 then
		if
			math.abs(totalBrakeDesired) > math.abs(totalBrakeStopNeeded)
			and totalBrakeDesired * totalBrakeStopNeeded > 0
		then
			local brakeScale = math.abs(totalBrakeStopNeeded) / math.abs(totalBrakeDesired)
			for i = 1, 4 do
				wheelFwdImp[i] *= brakeScale
			end
		end
	end

	-- Symmetric 4-wheel lateral overshoot clamp: computes exact combined dv_lat at every wheel
	-- so symmetric wheel pairs never reverse v_lat or jitter at low speeds while keeping zero yaw bias.
	local sumLatImp: Vec3 = { x = 0, y = 0, z = 0 }
	local sumLatTorque: Vec3 = { x = 0, y = 0, z = 0 }
	for i = 1, 4 do
		if wheelLatImp[i] ~= 0 then
			local imp = Math3D.scale(wheelAxleDirs[i], wheelLatImp[i])
			sumLatImp = Math3D.add(sumLatImp, imp)
			sumLatTorque = Math3D.add(sumLatTorque, Math3D.cross(wheelRelLat[i], imp))
		end
	end

	local latScale = 1.0
	if Math3D.lenSq(sumLatImp) > 0 or Math3D.lenSq(sumLatTorque) > 0 then
		local qConj = Math3D.quatConjugate(state.rot)
		local tauLoc = Math3D.quatRotateVec(qConj, sumLatTorque)
		local invI = profile.invInertia
		local dOmegaCombined = Math3D.quatRotateVec(state.rot, {
			x = tauLoc.x * invI.x,
			y = tauLoc.y * invI.y,
			z = tauLoc.z * invI.z,
		})
		local dLinCombined = Math3D.scale(sumLatImp, getEffectiveInvMass(state))

		for i = 1, 4 do
			if wheelLatImp[i] ~= 0 and math.abs(wheelVLat[i]) > 1e-9 then
				local dvPoint = Math3D.add(dLinCombined, Math3D.cross(dOmegaCombined, wheelRelLat[i]))
				local dvLat = Math3D.dot(dvPoint, wheelAxleDirs[i])
				-- If combined impulse reverses vLat[i], scale all lateral impulses down uniformly
				if wheelVLat[i] * (wheelVLat[i] + dvLat) < 0 and math.abs(dvLat) > 1e-9 then
					local s = math.abs(wheelVLat[i]) / math.abs(dvLat)
					if s < latScale then
						latScale = s
					end
				end
			end
		end
	end

	-- Apply longitudinal impulses centrally (COMPATIBLE_0_7_3, btKart.cpp:L842-L845) & lateral impulses
	for i = 1, 4 do
		if wheelFwdImp[i] ~= 0 then
			applyImpulseAtPoint(state, Math3D.scale(wheelFwdDirs[i], wheelFwdImp[i]), { x = 0, y = 0, z = 0 })
		end
		if wheelLatImp[i] ~= 0 then
			applyImpulseAtPoint(state, Math3D.scale(wheelAxleDirs[i], wheelLatImp[i] * latScale), wheelRelLat[i])
		end
	end

	-- 8. Timed central knockback impulse (btKart.cpp:L504-L510)
	if not isStartPhase and state.timedImpulseTicks > 0 then
		applyImpulseAtPoint(state, Math3D.scale(state.timedImpulsePerSec, dt), { x = 0, y = 0, z = 0 })
		state.timedImpulseTicks -= 1
	end

	-- 9. Bullet-equivalent chassis linear damping when grounded (kart.cpp:L1523-L1529)
	local linDamp = if state.isOnGround then stabCfg.chassisLinearDamping else KartTuning.air.linearDamping
	if linDamp > 0 then
		local dampFactor = (1.0 - linDamp) ^ dt
		state.linVel.x *= dampFactor
		state.linVel.y *= dampFactor
		state.linVel.z *= dampFactor
	end

	-- 10. Post-skid timed chassis rotation alignment (btKart.cpp:L514-L533)
	if state.timedRotationTicks > 0 then
		local dYaw = state.timedRotationRate * dt
		local qAdd = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, dYaw)
		state.rot = Math3D.quatNormalize(Math3D.quatMul(state.rot, qAdd))
		state.timedRotationTicks -= 1
	end

	-- 10b. Pre-sweep boost/cap speed enforcement so instant boosts (Tier 1/2, nitro, zipper)
	-- are always swept and projected against walls rather than bypassing collision (fix 3).
	local groundNormal = if numGrounded > 0 then computeKartNormal(state) else gravityUp
	adjustSpeed(state, instantMinSpeed, state.maxSpeedState.effectiveCapSpeed, groundNormal)

	-- World::update calls makeKartRest() during start phase (world.cpp:L1208): hold horizontal position and yaw
	-- rock-solid before GO! even on sloped start pads, zippers, or wind/external impulses.
	if isStartPhase then
		state.linVel.x = 0.0
		state.linVel.z = 0.0
		if numGrounded > 0 then
			state.linVel.y = 0.0
		end
		state.angVel.x = 0.0
		state.angVel.y = 0.0
		state.angVel.z = 0.0
	end

	-- 10c. Unified resting contact manifold pass (wheel bottom-out + static chassis overlap recovery)
	local colCfg = KartTuning.collision
	local minSuspLen = suspCfg.rest - suspCfg.travel
	local halfExtents = computeChassisHalfExtents(profile)

	local maxComp = 0.0
	for pass = 1, colCfg.maxContactResolvePasses do
		local contacts: { Contact } = {}
		if pass == 1 then
			maxComp = gatherWheelBottomContacts(state, minSuspLen, contacts)
		end
		local overlapped = gatherChassisOverlapContacts(state, worldQuery, halfExtents, contacts)
		if #contacts == 0 then
			if not overlapped then
				break
			end
			-- Fallback positional push if overlapped without geometric probe hits
			local fallbackDir = Math3D.sub(state.lastSafePos, state.pos)
			if Math3D.lenSq(fallbackDir) > 1e-10 then
				state.pos = Math3D.vecLerp(state.pos, state.lastSafePos, 0.5)
			end
			break
		end
		resolveContacts(state, contacts)
	end
	state.maxCompressionRatio = maxComp

	-- 11. Swept chassis collide-and-slide translation + post-rotation overlap guard
	if worldQuery.sweepChassis ~= nil then
		local sweepFn = worldQuery.sweepChassis
		local remainingDt = dt
		for _ = 1, colCfg.maxSweepIters do
			if remainingDt <= 1e-6 then
				break
			end
			local delta = Math3D.scale(state.linVel, remainingDt)
			local deltaDist = Math3D.len(delta)
			if deltaDist < 1e-6 then
				state.pos = Math3D.add(state.pos, delta)
				break
			end
			local boxCenter = computeBoxCenter(state.pos, state.rot, halfExtents)
			local sweepHit = sweepFn(boxCenter, state.rot, halfExtents, delta)
			if sweepHit == nil or SurfaceMaterials.get(sweepHit.materialName).ignore then
				state.pos = Math3D.add(state.pos, delta)
				break
			end

			state.chassisSweepHitCount += 1
			if SurfaceMaterials.get(sweepHit.materialName).collisionReaction == "reset" then
				state.resetTriggered = true
				state.lastCollisionReaction = "reset"
			end

			local hitNormal = Math3D.normalize(sweepHit.normal, { x = 0, y = 1, z = 0 })
			dbgFlags.slide = true
			dbgFlags.material = sweepHit.materialName or ""
			noteWallCrash(state, hitNormal, sweepHit.materialName)
			local skinFrac = colCfg.sweepSkinWidth / deltaDist
			local frac = math.clamp(sweepHit.fraction, 0.0, 1.0)
			local safeFrac = math.max(0.0, frac - skinFrac)
			state.pos = Math3D.add(state.pos, Math3D.scale(delta, safeFrac))
			if frac <= 1e-4 then
				state.pos = Math3D.add(state.pos, Math3D.scale(hitNormal, colCfg.sweepSkinWidth))
			end

			local vn = Math3D.dot(state.linVel, hitNormal)
			if vn < 0 then
				local noBounce = isFloorContact(state, hitNormal, sweepHit.materialName)
					or (math.abs(vn) < colCfg.restContactBounceVel)
				local restitution = if noBounce then 0.0 else evalWallRestitution(state.speed)
				state.linVel = Math3D.sub(state.linVel, Math3D.scale(hitNormal, (1.0 + restitution) * vn))
			end
			if numGrounded == 0 and not isStartPhase and hitNormal.y > colCfg.drivableNormalMinY then
				tipOffLedge(state, worldQuery, halfExtents, sweepHit.point)
			end
			remainingDt *= math.max(0.0, 1.0 - safeFrac)
		end
	else
		state.pos.x += state.linVel.x * dt
		state.pos.y += state.linVel.y * dt
		state.pos.z += state.linVel.z * dt
	end

	state.rot = Math3D.quatIntegrateAngVel(state.rot, state.angVel, dt)

	-- Post-rotation static overlap guard so angular spin cannot rotate a corner into a wall
	if worldQuery.checkChassisOverlap ~= nil then
		for _ = 1, 2 do
			local rotContacts: { Contact } = {}
			if not gatherChassisOverlapContacts(state, worldQuery, halfExtents, rotContacts) then
				break
			end
			if #rotContacts > 0 then
				resolveContacts(state, rotContacts)
			else
				state.rot = {
					w = state.lastSafeRot.w,
					x = state.lastSafeRot.x,
					y = state.lastSafeRot.y,
					z = state.lastSafeRot.z,
				}
				state.angVel = { x = 0, y = 0, z = 0 }
				break
			end
		end
		local overlapped =
			worldQuery.checkChassisOverlap(computeBoxCenter(state.pos, state.rot, halfExtents), state.rot, halfExtents)
		local liftNormal = groundNormal
		local liftMaterial: string? = nil
		for _, wheel in state.wheels do
			if wheel.isInContact then
				liftNormal = wheel.contactNormalWS
				liftMaterial = wheel.materialName
				break
			end
		end
		if overlapped and numGrounded > 0 and isFloorContact(state, liftNormal, liftMaterial) then
			dbgFlags.stuck = true
			if KartSolver.debugDrop.enabled and (worldQuery :: any).debugOverlap ~= nil then
				dbgFlags.overlap = (worldQuery :: any).debugOverlap()
			end
			overlapped = not liftOutAlongNormal(state, worldQuery, halfExtents, liftNormal)
		elseif overlapped and numGrounded == 0 then
			overlapped = not deflectAirborneChassis(state, worldQuery, halfExtents)
			if overlapped then
				dbgFlags.stuck = true
			end
		end
		if overlapped then
			state.stuckTicks += 1
			dbgFlags.stuck = true
			if KartSolver.debugDrop.enabled and (worldQuery :: any).debugOverlap ~= nil then
				dbgFlags.overlap = (worldQuery :: any).debugOverlap()
			end
			local lastSafeOverlaps = worldQuery.checkChassisOverlap(
				computeBoxCenter(state.lastSafePos, state.lastSafeRot, halfExtents),
				state.lastSafeRot,
				halfExtents
			)
			if state.stuckTicks >= STUCK_ESCAPE_TICKS and lastSafeOverlaps then
				escapeEmbeddedChassis(state, worldQuery, halfExtents, numGrounded > 0)
				state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
				state.lastSafeRot = { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z }
				state.stuckTicks = 0
			else
				if state.stuckTicks > STUCK_ESCAPE_TICKS then
					state.stuckTicks = STUCK_ESCAPE_TICKS
				end
				local blockedDelta = Math3D.sub(state.pos, state.lastSafePos)
				local blockedLen = Math3D.len(blockedDelta)
				if blockedLen > 1e-6 then
					-- Prefer the real surface normal (swept from the last non-overlapping pose) so only the into-surface
					-- component is removed and tangential speed survives; without one, remove the speed along the blocked
					-- travel direction.
					local slideNormal: Vec3? = nil
					if worldQuery.sweepChassis ~= nil then
						local safeHit = worldQuery.sweepChassis(
							computeBoxCenter(state.lastSafePos, state.lastSafeRot, halfExtents),
							state.lastSafeRot,
							halfExtents,
							blockedDelta
						)
						if safeHit ~= nil then
							slideNormal = Math3D.normalize(safeHit.normal, { x = 0, y = 1, z = 0 })
						end
					end
					local vSlide = if slideNormal ~= nil then Math3D.dot(state.linVel, slideNormal) else 0.0
					if slideNormal ~= nil and vSlide < 0.0 then
						state.linVel = Math3D.sub(state.linVel, Math3D.scale(slideNormal, vSlide))
					else
						local blockedDir = Math3D.scale(blockedDelta, 1.0 / blockedLen)
						local vBlocked = Math3D.dot(state.linVel, blockedDir)
						if vBlocked > 0.0 then
							state.linVel = Math3D.sub(state.linVel, Math3D.scale(blockedDir, vBlocked))
						end
					end
				end
				state.angVel = { x = 0, y = 0, z = 0 }
				state.rot = {
					w = state.lastSafeRot.w,
					x = state.lastSafeRot.x,
					y = state.lastSafeRot.y,
					z = state.lastSafeRot.z,
				}
				state.pos = { x = state.lastSafePos.x, y = state.lastSafePos.y, z = state.lastSafePos.z }
			end
		else
			state.stuckTicks = 0
			state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
			state.lastSafeRot = { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z }
		end
	else
		state.stuckTicks = 0
		state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
		state.lastSafeRot = { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z }
	end

	-- 12. Post-contact max-speed ceiling enforcement without re-injecting projected boost into walls
	adjustSpeed(state, 0.0, state.maxSpeedState.effectiveCapSpeed, groundNormal)
	if isStartPhase then
		state.linVel.x = 0.0
		state.linVel.z = 0.0
		if numGrounded > 0 then
			state.linVel.y = 0.0
		end
		state.angVel.x = 0.0
		state.angVel.y = 0.0
		state.angVel.z = 0.0
	end

	-- Update signed forward speed telemetry (kart.cpp:L1838)
	local _, _, newFwd = Math3D.quatBasis(state.rot)
	local signedAfter = Math3D.dot(state.linVel, newFwd)
	state.speed = if math.abs(signedAfter) < KartTuning.physics.SPEED_DEADBAND then 0.0 else signedAfter
end

export type ItemStepOptions = {
	isServer: boolean?,
	kartId: number?,
	rollPowerup: ((state: KartState, ev: ItemWorld.ItemPickupEvent) -> (number, number))?,
	advanceItemWorld: boolean?,
	flyableWorld: Flyable.FlyableWorldState?,
	allKartProxies: { Flyable.KartProxy }?,
	drivelineCenters: { Flyable.DrivelinePoint }?,
	rank: number?,
	difficulty: string?,
}

local function finalizeExpiredAttachment(
	state: KartState,
	itemWorld: ItemWorld.ItemWorldState?,
	kartId: number,
	worldQuery: WorldQuery,
	worldTicks: number?
)
	if state.attachmentType == ItemTuning.ATTACHMENT_NONE or state.attachmentTicksLeft > 0 then
		return
	end
	if state.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD and itemWorld ~= nil then
		-- Bubblegum shield drops ITEM_BUBBLEGUM at kart ground position on pop or expiry (attachment.cpp:L545-L560)
		local _, kartUp = Math3D.quatBasis(state.rot)
		ItemWorld.dropBubblegum(itemWorld, state.pos, kartId, worldQuery, state.profile.kartId == "nolok", kartUp)
	elseif state.attachmentType == ItemTuning.ATTACHMENT_BOMB then
		KartSolver.triggerExplosion(state, worldTicks, true)
		return
	end
	state.attachmentType = ItemTuning.ATTACHMENT_NONE
	state.attachmentTicksLeft = 0
	state.attachmentInitialSpeed = 0.0
	clearSwatterState(state)
	ItemEffectState.setParachuteDrag(state.itemEffect, false)
end

function KartSolver.step(state: KartState, input: KartInput, worldQuery: WorldQuery, dt: number)
	local dbg = KartSolver.debugDrop
	if not dbg.enabled then
		stepImpl(state, input, worldQuery, dt)
		return
	end
	local vb = state.linVel
	local velBefore = { x = vb.x, y = vb.y, z = vb.z }
	local posBefore = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
	-- Velocity removed between two solver steps (item hit, explosion, rescue, teleport) never shows inside `step`.
	local lastEnd = lastStepEndVel[state]
	if lastEnd ~= nil then
		local hsLast = math.sqrt(lastEnd.x * lastEnd.x + lastEnd.z * lastEnd.z)
		local hsNow = math.sqrt(vb.x * vb.x + vb.z * vb.z)
		if hsLast - hsNow > dbg.thresholdMps then
			pushDebugRecord({
				kind = "external",
				kartId = state.profile.kartId,
				tick = state.race.raceTick,
				pos = { posBefore.x, posBefore.y, posBefore.z },
				velBefore = { lastEnd.x, lastEnd.y, lastEnd.z },
				velAfter = { vb.x, vb.y, vb.z },
				effectType = state.itemEffect.effectType,
				isRescue = KartSolver.isRescuing(state),
				groundedWheels = state.numWheelsOnGround,
				material = state.activeMaterialName,
				attachment = state.attachmentType,
				resetTriggered = state.resetTriggered,
			})
		end
	end
	local rescuingBefore = KartSolver.isRescuing(state)
	dbgFlags.stuck, dbgFlags.slide, dbgFlags.contact, dbgFlags.normal, dbgFlags.material = false, false, false, nil, ""
	dbgFlags.overlap = nil
	stepImpl(state, input, worldQuery, dt)
	local hsBefore = math.sqrt(velBefore.x * velBefore.x + velBefore.z * velBefore.z)
	local va = state.linVel
	lastStepEndVel[state] = { x = va.x, y = va.y, z = va.z }
	local hsAfter = math.sqrt(va.x * va.x + va.z * va.z)
	if hsBefore - hsAfter > dbg.thresholdMps then
		local _, _, fwd = Math3D.quatBasis(state.rot)
		local n = dbgFlags.normal
		pushDebugRecord({
			kind = "drop",
			kartId = state.profile.kartId,
			tick = state.race.raceTick,
			pos = { posBefore.x, posBefore.y, posBefore.z },
			posAfter = { state.pos.x, state.pos.y, state.pos.z },
			velBefore = { velBefore.x, velBefore.y, velBefore.z },
			velAfter = { va.x, va.y, va.z },
			groundedWheels = state.numWheelsOnGround,
			material = state.activeMaterialName,
			isRescue = rescuingBefore or KartSolver.isRescuing(state),
			stuckBranch = dbgFlags.stuck,
			overlap = dbgFlags.overlap,
			slideHit = dbgFlags.slide,
			slideMaterial = dbgFlags.material,
			contactHit = dbgFlags.contact,
			wallCrashFired = state.wallCrashed,
			resetTriggered = state.resetTriggered,
			stuckTicks = state.stuckTicks,
			lastHitNormal = if n ~= nil then { n.x, n.y, n.z } else nil,
			fwdY = fwd.y,
		})
	end
end

function KartSolver.stepWithItems(
	state: KartState,
	input: KartInput,
	worldQuery: WorldQuery,
	dt: number,
	itemWorld: ItemWorld.ItemWorldState?,
	opts: ItemStepOptions?
): { ItemWorld.ItemPickupEvent }
	local options: ItemStepOptions = opts or {}
	local kartId = options.kartId or 1
	if itemWorld ~= nil and options.advanceItemWorld ~= false then
		ItemWorld.tick(itemWorld)
	end

	if KartSolver.isShielded(state) then
		ItemEffectState.clearPlungerFace(state.itemEffect)
	end

	local suppressedAtStart = ItemEffectState.isDriverInputSuppressed(state.itemEffect)
	local itemUseSuppressedAtStart = ItemEffectState.isItemUseSuppressed(state.itemEffect)

	-- Decrement active attachment duration BEFORE physics/fire/hits (attachment.cpp:L462-L567)
	if state.attachmentType ~= ItemTuning.ATTACHMENT_NONE then
		-- Suspend bomb countdown during active kart animation (attachment.cpp:L468)
		if not (state.attachmentType == ItemTuning.ATTACHMENT_BOMB and suppressedAtStart) then
			state.attachmentTicksLeft -= 1
			if state.attachmentType == ItemTuning.ATTACHMENT_PARACHUTE then
				local initSpeed = state.attachmentInitialSpeed
				local para = ItemTuning.parachute
				local f = math.clamp(initSpeed / para.MAX_SPEED, 0.0, 1.0)
				local thresh = initSpeed * (para.LBOUND_FRACTION + f * (para.UBOUND_FRACTION - para.LBOUND_FRACTION))
				if state.speed <= thresh then
					state.attachmentTicksLeft = -1
				end
			end
		end
	end

	KartSolver.step(state, input, worldQuery, dt)

	-- A cannon flight keeps items usable (kart.cpp:L1740); explosion and rescue do not.
	local inputSuppressed = ItemEffectState.isItemUseSuppressed(state.itemEffect) or itemUseSuppressedAtStart
	local fireDown = (input.fire == true)
	local fireClicked = fireDown and not state.fireWasDown and not inputSuppressed
	state.fireWasDown = fireDown

	if fireClicked and itemWorld ~= nil and state.heldPowerupCount > 0 then
		local firedPowerup = state.heldPowerup
		state.heldPowerupCount -= 1
		if state.heldPowerupCount <= 0 then
			state.heldPowerup = ItemTuning.POWERUP_NONE
			state.heldPowerupCount = 0
		end
		if firedPowerup == ItemTuning.POWERUP_ZIPPER then
			-- Ported from src/items/powerup.cpp:L285-L287 & kart.cpp handleZipper
			local z = KartTuning.zipper
			local instantMinSpeed = MaxSpeed.instantSpeedIncrease(
				state.maxSpeedState,
				"ZIPPER",
				z.maxSpeedIncrease,
				z.speedGain,
				z.force,
				FixedStep.timeToTicks(z.duration),
				FixedStep.timeToTicks(z.fadeOutTime),
				math.max(0.0, state.speed),
				state.isOnGround
			)
			if instantMinSpeed > state.speed then
				-- btKart::adjustSpeed (btKart.cpp:L963-L993): scale the in-plane velocity about the surface
				-- normal instead of adding raw forward, which tilts into a pitched/banked surface.
				local surfaceNormal = if state.numWheelsOnGround > 0
					then computeKartNormal(state)
					else { x = 0, y = 1, z = 0 }
				adjustSpeed(state, instantMinSpeed, -1.0, surfaceNormal)
				local _, _, fwd = Math3D.quatBasis(state.rot)
				state.speed = math.max(state.speed, Math3D.dot(state.linVel, fwd))
			end
		elseif firedPowerup == ItemTuning.POWERUP_BUBBLEGUM then
			-- Look-back + fire drops ITEM_BUBBLEGUM; forward fire activates/extends shield (powerup.cpp:L318-L386)
			if input.lookBack == true then
				local _, kartUp = Math3D.quatBasis(state.rot)
				ItemWorld.dropBubblegum(
					itemWorld,
					state.pos,
					kartId,
					worldQuery,
					state.profile.kartId == "nolok",
					kartUp,
					state.team
				)
			else
				ItemEffectState.setParachuteDrag(state.itemEffect, false)
				local shieldTicks = FixedStep.timeToTicks(ItemTuning.bubblegum.SHIELD_DURATION_SEC)
				if KartSolver.isShielded(state) then
					state.attachmentTicksLeft += shieldTicks
				else
					state.attachmentType = ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
					state.attachmentTicksLeft = shieldTicks
					state.attachmentInitialSpeed = 0.0
				end
			end
		elseif firedPowerup == ItemTuning.POWERUP_SWITCH then
			-- Global swapper toggle (powerup.cpp:L288-L297, item_manager.cpp:L560-L591)
			ItemWorld.switchItems(itemWorld)
		elseif firedPowerup == ItemTuning.POWERUP_SWATTER then
			-- Timed melee swatter attachment or bomb-removal swing (powerup.cpp:L312-L316, swatter.cpp:L76-L83)
			ItemEffectState.setParachuteDrag(state.itemEffect, false)
			local wasBomb = (state.attachmentType == ItemTuning.ATTACHMENT_BOMB)
			local durationSec = if wasBomb then ItemTuning.swatter.BOMB_REMOVE_SEC else ItemTuning.swatter.DURATION_SEC
			state.attachmentType = ItemTuning.ATTACHMENT_SWATTER
			state.attachmentTicksLeft = FixedStep.timeToTicks(durationSec)
			state.attachmentInitialSpeed = 0.0
			state.swatterPhase = ItemTuning.SWATTER_PHASE_AIMING
			state.swatterAnimTicks = 0
			state.swatterTargetId = 0
			state.swatterTargetYawRad = 0.0
			state.swatterBombMode = wasBomb
			state.swatterDiscardNow = false
		elseif firedPowerup == ItemTuning.POWERUP_PARACHUTE then
			local proxies = options.allKartProxies
			if proxies ~= nil then
				for _, p in proxies do
					local pState = (p :: any)._state
					if pState ~= nil then
						KartSolver.refreshFlyableProxy(p, pState, p.rank)
					end
				end
				local ownerRank = options.rank or 2
				local paraTargets: { { state: KartState, rank: number } } = {}
				for _, p in proxies do
					local targetState = (p :: any)._state
					if targetState ~= nil and targetState ~= state then
						table.insert(paraTargets, { state = targetState, rank = p.rank })
					end
				end
				KartSolver.applyParachuteAttack(state, ownerRank, paraTargets)
			end
		elseif firedPowerup == ItemTuning.POWERUP_BOWLING and options.flyableWorld ~= nil then
			local ownerProxy = KartSolver.makeFlyableProxy(kartId, state, options.rank or 1, options.difficulty)
			Flyable.spawnBowling(options.flyableWorld, ownerProxy, input.lookBack == true, options.allKartProxies)
		elseif firedPowerup == ItemTuning.POWERUP_CAKE and options.flyableWorld ~= nil then
			local ownerProxy = KartSolver.makeFlyableProxy(kartId, state, options.rank or 1, options.difficulty)
			if options.allKartProxies ~= nil then
				for _, p in options.allKartProxies do
					local pState = (p :: any)._state
					if pState ~= nil then
						KartSolver.refreshFlyableProxy(p, pState, p.rank)
					end
				end
			end
			Flyable.spawnCake(
				options.flyableWorld,
				ownerProxy,
				options.allKartProxies or { ownerProxy },
				input.lookBack == true
			)
		elseif firedPowerup == ItemTuning.POWERUP_PLUNGER and options.flyableWorld ~= nil then
			local ownerProxy = KartSolver.makeFlyableProxy(kartId, state, options.rank or 1, options.difficulty)
			if options.allKartProxies ~= nil then
				for _, p in options.allKartProxies do
					local pState = (p :: any)._state
					if pState ~= nil then
						KartSolver.refreshFlyableProxy(p, pState, p.rank)
					end
				end
			end
			Flyable.spawnPlunger(
				options.flyableWorld,
				ownerProxy,
				options.allKartProxies or { ownerProxy },
				input.lookBack == true,
				itemWorld.isBattle
			)
		elseif firedPowerup == ItemTuning.POWERUP_RUBBERBALL and options.flyableWorld ~= nil then
			local ownerProxy = KartSolver.makeFlyableProxy(kartId, state, options.rank or 1, options.difficulty)
			if options.allKartProxies ~= nil then
				for _, p in options.allKartProxies do
					local pState = (p :: any)._state
					if pState ~= nil then
						KartSolver.refreshFlyableProxy(p, pState, p.rank)
					end
				end
			end
			Flyable.spawnRubberBall(
				options.flyableWorld,
				ownerProxy,
				options.allKartProxies or { ownerProxy },
				options.drivelineCenters
			)
		end
	end

	local events: { ItemWorld.ItemPickupEvent } = {}
	if itemWorld ~= nil and not inputSuppressed then
		events = ItemWorld.checkHits(
			itemWorld,
			state.pos,
			kartId,
			state.profile.nitro.smallContainer,
			state.profile.nitro.bigContainer,
			KartSolver.isShielded(state),
			state.team
		)
		for _, ev in events do
			if ev.isNitro then
				Nitro.collect(state.nitro, ev.nitroAmount)
			elseif ev.isBonusBox then
				if options.isServer and options.rollPowerup ~= nil then
					local powerupId, count = options.rollPowerup(state, ev)
					KartSolver.setPowerup(state, powerupId, count)
				end
			elseif ev.isBanana then
				KartSolver.applyBananaHit(state, itemWorld.elapsedTicks, not itemWorld.haveBonusBoxes)
			elseif ev.isBubblegum then
				KartSolver.applyBubblegumHit(state, itemWorld.elapsedTicks, ev.fromNolok)
			end
		end
	end

	finalizeExpiredAttachment(state, itemWorld, kartId, worldQuery, if itemWorld then itemWorld.elapsedTicks else 0)
	return events
end

-- Ported from Swatter::updateAndTestFinished / chooseTarget / pointToTarget / squashThingsAround
-- (src/items/swatter.cpp:L234-L408, data/kart_characteristics.xml:L260-L261).
function KartSolver.checkSwatterHits(
	attacker: KartState,
	targets: { any },
	worldTicks: number?,
	isBattle: boolean?
): number
	if
		attacker.attachmentType ~= ItemTuning.ATTACHMENT_SWATTER
		or attacker.attachmentTicksLeft <= 0
		or attacker.swatterBombMode
		or attacker.swatterDiscardNow
		or ItemEffectState.isDriverInputSuppressed(attacker.itemEffect)
	then
		return 0
	end

	local participants: { CollisionParticipant } = table.create(#targets)
	for idx, entry in targets do
		if type(entry) == "table" and (entry :: any).state ~= nil and type((entry :: any).id) == "number" then
			table.insert(participants, entry :: CollisionParticipant)
		else
			table.insert(participants, { id = idx, state = entry :: KartState })
		end
	end
	-- Deterministic victim choice across server, client, and replay: stable ascending kartId order.
	table.sort(participants, function(a: CollisionParticipant, b: CollisionParticipant): boolean
		return a.id < b.id
	end)

	local sw = ItemTuning.swatter
	local totalTicks = FixedStep.timeToTicks(sw.DURATION_SEC)
	local startGuardTicks = FixedStep.timeToTicks(sw.START_GUARD_SEC)
	local endGuardTicks = FixedStep.timeToTicks(sw.END_GUARD_SEC)
	local swingDownTicks = FixedStep.timeToTicks(sw.SWING_DOWN_SEC)
	local swingUpTicks = FixedStep.timeToTicks(sw.SWING_UP_SEC)

	local function computeLocalAimYaw(targetPos: Vec3): number
		local delta = Math3D.sub(targetPos, attacker.pos)
		local localDelta = Math3D.quatRotateVec(Math3D.quatConjugate(attacker.rot), delta)
		if localDelta.x * localDelta.x + localDelta.z * localDelta.z <= 1e-8 then
			return 0.0
		end
		return math.atan2(localDelta.x, localDelta.z)
	end

	local function findParticipantById(id: number): CollisionParticipant?
		for _, p in participants do
			if p.id == id then
				return p
			end
		end
		return nil
	end

	local function isSameTeam(a: number?, b: number?): boolean
		return a ~= nil and b ~= nil and a >= 0 and a == b
	end

	local phase = attacker.swatterPhase
	if phase == ItemTuning.SWATTER_PHASE_AIMING then
		if
			(totalTicks - attacker.attachmentTicksLeft) < startGuardTicks
			or attacker.attachmentTicksLeft < endGuardTicks
		then
			attacker.swatterTargetId = 0
			attacker.swatterTargetYawRad = 0.0
			return 0
		end

		local closest: CollisionParticipant? = nil
		local minKartDist2 = math.huge
		for _, p in participants do
			local ks = p.state
			if
				ks ~= attacker
				and not isSameTeam(attacker.team, p.team or ks.team)
				and not ItemEffectState.isDriverInputSuppressed(ks.itemEffect)
				and not ItemEffectState.isInvulnerable(ks.itemEffect)
				and not (ks.itemEffect.effectType == ItemEffectState.EFFECT_SQUASH and ks.itemEffect.ticksRemaining > 0)
			then
				local dx = ks.pos.x - attacker.pos.x
				local dy = ks.pos.y - attacker.pos.y
				local dz = ks.pos.z - attacker.pos.z
				local d2 = dx * dx + dy * dy + dz * dz
				if d2 < minKartDist2 then
					minKartDist2 = d2
					closest = p
				end
			end
		end

		if closest == nil then
			attacker.swatterTargetId = 0
			attacker.swatterTargetYawRad = 0.0
			return 0
		end

		attacker.swatterTargetId = closest.id
		attacker.swatterTargetYawRad = computeLocalAimYaw(closest.state.pos)

		-- Hit-test against the swatter's actual world-space swing position (swatter.cpp:L270-L276).
		local swatterPosWS = Math3D.add(attacker.pos, Math3D.quatRotateVec(attacker.rot, sw.POS_OFFSET))
		local sx = closest.state.pos.x - swatterPosWS.x
		local sy = closest.state.pos.y - swatterPosWS.y
		local sz = closest.state.pos.z - swatterPosWS.z
		local dist2 = sx * sx + sy * sy + sz * sz
		if dist2 < sw.DISTANCE_SQUARED then
			attacker.swatterPhase = ItemTuning.SWATTER_PHASE_TO_TARGET
			attacker.swatterAnimTicks = attacker.attachmentTicksLeft - swingDownTicks
		end
		return 0
	elseif phase == ItemTuning.SWATTER_PHASE_TO_TARGET then
		local locked = findParticipantById(attacker.swatterTargetId)
		if locked ~= nil then
			attacker.swatterTargetYawRad = computeLocalAimYaw(locked.state.pos)
		end
		if attacker.attachmentTicksLeft < attacker.swatterAnimTicks and attacker.attachmentTicksLeft > swingUpTicks then
			local hits = 0
			if
				locked ~= nil
				and locked.state ~= attacker
				and not isSameTeam(attacker.team, locked.team or locked.state.team)
			then
				if KartSolver.applySquashHit(locked.state, sw.SQUASH_DURATION_SEC, sw.SQUASH_SLOWDOWN, worldTicks) then
					hits = 1
				end
			end
			attacker.swatterPhase = ItemTuning.SWATTER_PHASE_FROM_TARGET
			attacker.swatterAnimTicks = attacker.attachmentTicksLeft - swingUpTicks
			if isBattle == true then
				attacker.swatterDiscardNow = true
				attacker.attachmentTicksLeft = math.min(attacker.attachmentTicksLeft, swingUpTicks)
			end
			return hits
		end
		return 0
	elseif phase == ItemTuning.SWATTER_PHASE_FROM_TARGET then
		if attacker.attachmentTicksLeft < attacker.swatterAnimTicks and attacker.attachmentTicksLeft > 0 then
			attacker.swatterPhase = ItemTuning.SWATTER_PHASE_AIMING
			attacker.swatterTargetId = 0
			attacker.swatterTargetYawRad = 0.0
		end
		return 0
	end

	return 0
end

export type CollisionParticipant = {
	id: number,
	state: KartState,
	team: number?,
}

local function normalizeXZAxis(v: Vec3, fallbackX: number, fallbackZ: number): (number, number)
	local lenSq = v.x * v.x + v.z * v.z
	if lenSq < 1e-10 then
		return fallbackX, fallbackZ
	end
	local inv = 1.0 / math.sqrt(lenSq)
	return v.x * inv, v.z * inv
end

-- Contact data captured before any correction, matching Bullet building its manifolds ahead of the solve
-- and Physics::KartKartCollision reading cached pre-contact velocities (src/physics/physics.cpp:L183-L223,
-- src/karts/moveable.cpp:L157).
export type KartKartHitPair = {
	aId: number,
	bId: number,
	aState: KartState,
	bState: KartState,
	nx: number, -- contact normal in XZ, A -> B
	nz: number,
	aContactLocalX: number, -- contact point on each kart's local X axis (physics.cpp:L458)
	bContactLocalX: number,
	aPreSpeed: number,
	bPreSpeed: number,
	aPreVelLocalX: number,
	bPreVelLocalX: number,
}

export type KartKartEffectOptions = {
	numKarts: number, -- karts in the race, not only those touching (attachment.cpp:L423, L438)
	applyAttachments: boolean, -- false on the predicting client: attachments are server-owned
}

-- 2D (XZ) oriented boxes of one vertically-overlapping kart pair.
type KartPairBox = {
	dx: number, -- box centre offset B - A
	dz: number,
	aRx: number,
	aRz: number,
	aFx: number,
	aFz: number,
	aHalfX: number,
	aHalfZ: number,
	bRx: number,
	bRz: number,
	bFx: number,
	bFz: number,
	bHalfX: number,
	bHalfZ: number,
}

local function buildKartPairBox(aState: KartState, bState: KartState): KartPairBox?
	if
		ItemEffectState.isDriverInputSuppressed(aState.itemEffect)
		or ItemEffectState.isDriverInputSuppressed(bState.itemEffect)
	then
		return nil
	end
	local hA = computeChassisHalfExtents(aState.profile)
	local hB = computeChassisHalfExtents(bState.profile)
	local aRight, aUp, aFwd = Math3D.quatBasis(aState.rot)
	local bRight, bUp, bFwd = Math3D.quatBasis(bState.rot)
	local cA = computeBoxCenter(aState.pos, aState.rot, hA)
	local cB = computeBoxCenter(bState.pos, bState.rot, hB)

	-- 3D oriented chassis-up vertical overlap test (Bullet 3D hull overlap: kart.cpp:L659-L731, physics.cpp:L674-L678)
	local diff3 = Math3D.sub(cB, cA)
	local avgUp = Math3D.normalize(Math3D.add(aUp, bUp), { x = 0, y = 1, z = 0 })
	local projUpA = hA.x * math.abs(Math3D.dot(aRight, avgUp))
		+ hA.y * math.abs(Math3D.dot(aUp, avgUp))
		+ hA.z * math.abs(Math3D.dot(aFwd, avgUp))
	local projUpB = hB.x * math.abs(Math3D.dot(bRight, avgUp))
		+ hB.y * math.abs(Math3D.dot(bUp, avgUp))
		+ hB.z * math.abs(Math3D.dot(bFwd, avgUp))
	if math.abs(Math3D.dot(diff3, avgUp)) >= (projUpA + projUpB) then
		return nil
	end

	local dx = cB.x - cA.x
	local dz = cB.z - cA.z
	local radA = math.sqrt(hA.x * hA.x + hA.y * hA.y + hA.z * hA.z)
	local radB = math.sqrt(hB.x * hB.x + hB.y * hB.y + hB.z * hB.z)
	if (dx * dx + dz * dz) > (radA + radB) * (radA + radB) then
		return nil
	end

	local aRx, aRz = normalizeXZAxis(aRight, 1.0, 0.0)
	local aFx, aFz = normalizeXZAxis(aFwd, 0.0, 1.0)
	local bRx, bRz = normalizeXZAxis(bRight, 1.0, 0.0)
	local bFx, bFz = normalizeXZAxis(bFwd, 0.0, 1.0)

	return {
		dx = dx,
		dz = dz,
		aRx = aRx,
		aRz = aRz,
		aFx = aFx,
		aFz = aFz,
		aHalfX = hA.x,
		aHalfZ = hA.z,
		bRx = bRx,
		bRz = bRz,
		bFx = bFx,
		bFz = bFz,
		bHalfX = hB.x,
		bHalfZ = hB.z,
	}
end

local function satAxis(box: KartPairBox, axisIdx: number): (number, number)
	if axisIdx == 1 then
		return box.aRx, box.aRz
	elseif axisIdx == 2 then
		return box.aFx, box.aFz
	elseif axisIdx == 3 then
		return box.bRx, box.bRz
	end
	return box.bFx, box.bFz
end

-- Half-extents of both boxes projected onto a unit XZ axis.
local function projectPairExtents(box: KartPairBox, ux: number, uz: number): (number, number)
	local eA = box.aHalfX * math.abs(box.aRx * ux + box.aRz * uz) + box.aHalfZ * math.abs(box.aFx * ux + box.aFz * uz)
	local eB = box.bHalfX * math.abs(box.bRx * ux + box.bRz * uz) + box.bHalfZ * math.abs(box.bFx * ux + box.bFz * uz)
	return eA, eB
end

-- 4-axis SAT: overlap flag, minimum penetration, and its axis oriented A -> B.
local function satMinimumAxis(box: KartPairBox): (boolean, number, number, number)
	local minPen = math.huge
	local bestNx = 1.0
	local bestNz = 0.0
	for axisIdx = 1, 4 do
		local ux, uz = satAxis(box, axisIdx)
		local eA, eB = projectPairExtents(box, ux, uz)
		local cProj = box.dx * ux + box.dz * uz
		local pen = (eA + eB) - math.abs(cProj)
		if pen <= 0.0 then
			return false, 0.0, 0.0, 0.0
		end
		if pen < minPen then
			minPen = pen
			if cProj < 0.0 then
				bestNx, bestNz = -ux, -uz
			else
				bestNx, bestNz = ux, uz
			end
		end
	end
	if minPen == math.huge then
		return false, 0.0, 0.0, 0.0
	end
	return true, minPen, bestNx, bestNz
end

-- Chooses the face the pair actually met on. The minimum-penetration axis alone lets a fast, off-centre hit
-- resolve sideways so karts slide through each other. Instead, take the SAT axis that was still separated at
-- the start-of-tick positions and closed last (largest time of impact), keeping the side B was on then.
local function selectContactNormal(
	box: KartPairBox,
	aState: KartState,
	bState: KartState,
	minNx: number,
	minNz: number
): (number, number)
	local colCfg = KartTuning.collision
	local relX = (bState.pos.x - bState.prevPos.x) - (aState.pos.x - aState.prevPos.x)
	local relZ = (bState.pos.z - bState.prevPos.z) - (aState.pos.z - aState.prevPos.z)
	local maxDisp = colCfg.kartSweptMaxDisplacement
	-- A larger jump is a teleport, not motion, so it says nothing about the contact face.
	if relX * relX + relZ * relZ > maxDisp * maxDisp then
		return minNx, minNz
	end
	local prevDx = box.dx - relX
	local prevDz = box.dz - relZ

	local bestT = -1.0
	local bestPen = math.huge
	local nx, nz = minNx, minNz
	for axisIdx = 1, 4 do
		local ux, uz = satAxis(box, axisIdx)
		local eA, eB = projectPairExtents(box, ux, uz)
		local prevProj = prevDx * ux + prevDz * uz
		local prevGap = math.abs(prevProj) - (eA + eB)
		if prevGap >= -colCfg.kartSweptContactSlop then
			local side = if prevProj < 0.0 then -1.0 else 1.0
			local penNow = (eA + eB) - side * (box.dx * ux + box.dz * uz)
			if penNow > 0.0 then
				local gap = math.max(prevGap, 0.0)
				local t = gap / (gap + penNow)
				if t > bestT or (t == bestT and penNow < bestPen) then
					bestT = t
					bestPen = penNow
					nx, nz = side * ux, side * uz
				end
			end
		end
	end
	return nx, nz
end

-- Contact point at the middle of the overlap region, returned on each kart's local X axis.
local function computeContactLocalX(box: KartPairBox, nx: number, nz: number): (number, number)
	local tx, tz = -nz, nx
	local eAn, eBn = projectPairExtents(box, nx, nz)
	local eAt, eBt = projectPairExtents(box, tx, tz)
	local midN = 0.5 * (eAn + (box.dx * nx + box.dz * nz) - eBn)
	local centreT = box.dx * tx + box.dz * tz
	local midT = 0.5 * (math.max(-eAt, centreT - eBt) + math.min(eAt, centreT + eBt))
	local px = nx * midN + tx * midT
	local pz = nz * midN + tz * midT
	return px * box.aRx + pz * box.aRz, (px - box.dx) * box.bRx + (pz - box.dz) * box.bRz
end

function KartSolver.measureMaxKartPenetration(participants: { CollisionParticipant }): number
	local n = #participants
	local maxPen = 0.0
	for i = 1, n - 1 do
		local aState = participants[i].state
		for j = i + 1, n do
			local box = buildKartPairBox(aState, participants[j].state)
			if box ~= nil then
				local hit, pen = satMinimumAxis(box)
				if hit and pen > maxPen then
					maxPen = pen
				end
			end
		end
	end
	return maxPen
end

local function refreshForwardSpeed(state: KartState)
	local _, _, fwd = Math3D.quatBasis(state.rot)
	local signed = Math3D.dot(state.linVel, fwd)
	state.speed = if math.abs(signed) < KartTuning.physics.SPEED_DEADBAND then 0.0 else signed
end

-- Geometry and velocity half of kart-kart contact (Bullet's solver role): iterated pairwise 2D OBB SAT,
-- mass-weighted positional separation and normal momentum exchange. Kart body friction is 0
-- (data/kart_characteristics.xml:L133, src/karts/kart.cpp:L747), so only the normal component changes.
-- Returns: contacts detected before correction, their data, residual penetration (m), and the deepest
-- penetration seen on each correction pass.
function KartSolver.resolveKartKartPenetration(
	participants: { CollisionParticipant },
	maxPasses: number?
): (number, { KartKartHitPair }, number, { number })
	local n = #participants
	if n < 2 then
		return 0, {}, 0.0, {}
	end
	-- Deterministic pair order by sorted kart id for replay & client/server bit parity.
	local sorted = table.clone(participants)
	table.sort(sorted, function(a, b)
		return a.id < b.id
	end)

	local colCfg = KartTuning.collision
	local hitPairs: { KartKartHitPair } = {}
	-- Contact normal per pair, fixed for the whole tick so sustained throttle cannot flip it mid-solve.
	local normals: { [number]: { number } } = {}
	local detected: { [number]: boolean } = {}

	for i = 1, n - 1 do
		local aState = sorted[i].state
		for j = i + 1, n do
			local bState = sorted[j].state
			local box = buildKartPairBox(aState, bState)
			if box == nil then
				continue
			end
			local hit, minPen, minNx, minNz = satMinimumAxis(box)
			if not hit or minPen <= colCfg.kartPenTolerance then
				continue
			end
			local nx, nz = selectContactNormal(box, aState, bState, minNx, minNz)
			local pairKey = (i - 1) * n + j
			normals[pairKey] = { nx, nz }
			detected[pairKey] = true
			local aLocalX, bLocalX = computeContactLocalX(box, nx, nz)
			local aRight = Math3D.quatBasis(aState.rot)
			local bRight = Math3D.quatBasis(bState.rot)
			table.insert(hitPairs, {
				aId = sorted[i].id,
				bId = sorted[j].id,
				aState = aState,
				bState = bState,
				nx = nx,
				nz = nz,
				aContactLocalX = aLocalX,
				bContactLocalX = bLocalX,
				aPreSpeed = aState.speed,
				bPreSpeed = bState.speed,
				aPreVelLocalX = Math3D.dot(aState.linVel, aRight),
				bPreVelLocalX = Math3D.dot(bState.linVel, bRight),
			})
		end
	end

	local passPens: { number } = {}
	if #hitPairs == 0 then
		return 0, hitPairs, 0.0, passPens
	end

	-- Each kart's Bullet restitution follows its own speed (kart.cpp:L1454), captured before correction.
	local restitutions: { number } = table.create(n, 0.0)
	for i = 1, n do
		restitutions[i] = evalWallRestitution(sorted[i].state.speed)
	end

	for pass = 1, maxPasses or colCfg.kartMaxPasses do
		local passMaxPen = 0.0
		for i = 1, n - 1 do
			local aState = sorted[i].state
			for j = i + 1, n do
				local bState = sorted[j].state
				local box = buildKartPairBox(aState, bState)
				if box == nil then
					continue
				end
				local hit, minPen, minNx, minNz = satMinimumAxis(box)
				if not hit or minPen <= colCfg.kartPenTolerance then
					continue
				end
				local pairKey = (i - 1) * n + j
				local normal = normals[pairKey]
				if normal == nil then
					-- Pair created by an earlier correction this tick: separate it, but it gets no effects.
					local newNx, newNz = selectContactNormal(box, aState, bState, minNx, minNz)
					normal = { newNx, newNz }
					normals[pairKey] = normal
				end
				local nx, nz = normal[1], normal[2]
				local eA, eB = projectPairExtents(box, nx, nz)
				local depth = (eA + eB) - (box.dx * nx + box.dz * nz)
				if depth <= colCfg.kartPenTolerance then
					continue
				end
				passMaxPen = math.max(passMaxPen, depth)

				local invMA = getEffectiveInvMass(aState)
				local invMB = getEffectiveInvMass(bState)
				local invSum = invMA + invMB
				local shareA = invMA / invSum
				local shareB = invMB / invSum

				-- Mass-weighted positional separation along the contact normal
				aState.pos.x -= nx * depth * shareA
				aState.pos.z -= nz * depth * shareA
				bState.pos.x += nx * depth * shareB
				bState.pos.z += nz * depth * shareB
				aState.lastSafePos = { x = aState.pos.x, y = aState.pos.y, z = aState.pos.z }
				bState.lastSafePos = { x = bState.pos.x, y = bState.pos.y, z = bState.pos.z }

				-- Mass-weighted normal momentum exchange. Restitution is rA * rB (btManifoldResult.cpp:L39-L42),
				-- applied on the first pass to detected contacts above the resting threshold only.
				local vRelN = (bState.linVel.x - aState.linVel.x) * nx + (bState.linVel.z - aState.linVel.z) * nz
				if vRelN < 0.0 then
					local rest = 0.0
					if pass == 1 and detected[pairKey] and -vRelN >= colCfg.restContactBounceVel then
						rest = restitutions[i] * restitutions[j]
					end
					local jNorm = -(1.0 + rest) * vRelN / invSum
					aState.linVel.x -= nx * (jNorm * invMA)
					aState.linVel.z -= nz * (jNorm * invMA)
					bState.linVel.x += nx * (jNorm * invMB)
					bState.linVel.z += nz * (jNorm * invMB)
				end

				refreshForwardSpeed(aState)
				refreshForwardSpeed(bState)
			end
		end
		table.insert(passPens, passMaxPen)
		if passMaxPen <= colCfg.kartPenTolerance then
			break
		end
	end

	return #hitPairs, hitPairs, KartSolver.measureMaxKartPenetration(sorted), passPens
end

-- Pushes a kart out of a non-kart obstacle along the horizontal contact normal (nx, nz) (pointing from the
-- obstacle at the kart) and removes the approaching normal speed relative to the obstacle: Bullet contact
-- with restitution kart * object where a track object's restitution is 0 (btManifoldResult.cpp:L39-L42,
-- physical_object.cpp default restitution 0). `invMassObstacle` is 0 for a kinematic body. `restitution`
-- (optional, default 0) is the combined restitution for obstacles that bounce (the soccer ball).
-- Returns the normal impulse magnitude the obstacle must absorb (opposite direction), 0 when separating.
function KartSolver.applyObstacleContact(
	state: KartState,
	nx: number,
	nz: number,
	depth: number,
	obstacleVelX: number,
	obstacleVelZ: number,
	invMassObstacle: number,
	restitution: number?
): number
	local invMassKart = getEffectiveInvMass(state)
	local invSum = invMassKart + invMassObstacle
	if invSum <= 0 then
		return 0.0
	end
	local share = invMassKart / invSum
	state.pos.x += nx * depth * share
	state.pos.z += nz * depth * share
	state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
	local vRelN = (state.linVel.x - obstacleVelX) * nx + (state.linVel.z - obstacleVelZ) * nz
	local impulse = 0.0
	if vRelN < 0.0 then
		-- `restitution` (default 0, the track-object case) is the Bullet combined value of both bodies:
		-- the soccer ball passes ball * kart restitution (physics.cpp, btManifoldResult.cpp:L39-L42).
		impulse = -(1.0 + (restitution or 0.0)) * vRelN / invSum
		state.linVel.x += nx * impulse * invMassKart
		state.linVel.z += nz * impulse * invMassKart
	end
	refreshForwardSpeed(state)
	return impulse
end

-- Moves a bomb between karts (Attachment::set + clear, src/items/attachment.cpp:L116-L190, L426-L432).
local function passBomb(from: KartState, fromId: number, to: KartState)
	clearSwatterState(to)
	ItemEffectState.setParachuteDrag(to.itemEffect, false)
	to.attachmentType = ItemTuning.ATTACHMENT_BOMB
	to.attachmentTicksLeft = from.attachmentTicksLeft + FixedStep.timeToTicks(ItemTuning.bomb.TIME_INCREASE_SEC)
	to.attachmentInitialSpeed = 0.0
	to.attachmentPrevOwnerId = fromId
	from.attachmentType = ItemTuning.ATTACHMENT_NONE
	from.attachmentTicksLeft = 0
	from.attachmentInitialSpeed = 0.0
end

-- Ported from Attachment::handleCollisionWithKart (src/items/attachment.cpp:L401-L459), called once for
-- the first kart of the pair (src/physics/physics.cpp:L443-L446).
local function handleBombOnKartContact(pair: KartKartHitPair, numKarts: number)
	local a = pair.aState
	local b = pair.bState
	if a.attachmentType == ItemTuning.ATTACHMENT_BOMB then
		if KartSolver.isShielded(b) then
			KartSolver.decreaseShieldTime(b)
		elseif b.attachmentType == ItemTuning.ATTACHMENT_BOMB then
			-- Two bombs: both explode on their next item step
			a.attachmentTicksLeft = 0
			b.attachmentTicksLeft = 0
		elseif a.attachmentPrevOwnerId ~= pair.bId or numKarts <= 2 then
			passBomb(a, pair.aId, b)
		end
	elseif
		b.attachmentType == ItemTuning.ATTACHMENT_BOMB and (b.attachmentPrevOwnerId ~= pair.aId or numKarts <= 2)
	then
		if KartSolver.isShielded(a) then
			KartSolver.decreaseShieldTime(a)
		else
			passBomb(b, pair.bId, a)
		end
	end
end

-- Timed push along the kart's own local X, skipped while one is already running
-- (src/physics/physics.cpp:L529-L556).
local function pushKartSideways(state: KartState, signedImpulse: number)
	if state.timedImpulseTicks > 0 then
		return
	end
	local right = Math3D.quatBasis(state.rot)
	state.timedImpulsePerSec = Math3D.scale(right, signedImpulse)
	state.timedImpulseTicks = FixedStep.timeToTicks(KartTuning.collision.kartImpulseTime)
	state.angVel = { x = 0.0, y = 0.0, z = 0.0 }
end

-- Gameplay half of kart-kart contact, run once per detected pair per tick. Ported from
-- Physics::KartKartCollision (src/physics/physics.cpp:L438-L558).
function KartSolver.applyKartKartEffects(hitPairs: { KartKartHitPair }, opts: KartKartEffectOptions)
	local colCfg = KartTuning.collision

	for _, pair in hitPairs do
		if opts.applyAttachments then
			handleBombOnKartContact(pair, opts.numKarts)
		end

		local aIsRight = pair.aContactLocalX < pair.bContactLocalX -- physics.cpp:L458-L467
		local left = if aIsRight then pair.bState else pair.aState
		local right = if aIsRight then pair.aState else pair.bState
		local leftSpeed = if aIsRight then pair.bPreSpeed else pair.aPreSpeed
		local rightSpeed = if aIsRight then pair.aPreSpeed else pair.bPreSpeed
		local velLeft = if aIsRight then pair.bPreVelLocalX else pair.aPreVelLocalX
		local velRight = if aIsRight then pair.aPreVelLocalX else pair.bPreVelLocalX

		-- Base kart mass, without attachment weight (physics.cpp:L472-L475)
		local rightMass = right.profile.mass
		local fRight = if rightMass > 0 then left.profile.mass / rightMass else colCfg.kartRatioFallback
		fRight *= if rightSpeed > 0 then leftSpeed / rightSpeed else colCfg.kartRatioFallback -- L477-L480
		fRight = math.clamp(fRight, colCfg.kartRatioMin, colCfg.kartRatioMax) -- L483-L486
		local fLeft = 1.0 / fRight

		-- Ramming bonus from sideways velocity (physics.cpp:L489-L523)
		local velDiff = velRight + velLeft
		if velDiff < 0.0 then
			if math.abs(velLeft) > colCfg.kartRamVelFloor then
				fLeft *= 1.0 - velDiff / math.abs(velLeft)
			end
			fLeft = math.min(fLeft, colCfg.kartRamBonusMax)
		else
			if math.abs(velRight) > colCfg.kartRamVelFloor then
				fRight *= 1.0 + velDiff / math.abs(velRight)
			end
			fRight = math.min(fRight, colCfg.kartRamBonusMax)
		end

		-- Squared factors (physics.cpp:L525-L527)
		pushKartSideways(right, colCfg.kartImpulse * fRight * fRight)
		pushKartSideways(left, -colCfg.kartImpulse * fLeft * fLeft)
	end
end

function KartSolver.resolveKartKartCollisions(
	participants: { CollisionParticipant },
	opts: KartKartEffectOptions?
): number
	local collisions, hitPairs = KartSolver.resolveKartKartPenetration(participants)
	if collisions > 0 then
		KartSolver.applyKartKartEffects(hitPairs, opts or { numKarts = #participants, applyAttachments = true })
	end
	return collisions
end

export type SlipstreamParticipant = {
	id: number,
	state: KartState,
	disableSlipstream: boolean?,
	isGhost: boolean?,
	isEliminated: boolean?,
}

-- Multi-participant STK 1.5 slipstream pass sorted deterministically by kart id.
-- Ported from src/graphics/slip_stream.cpp:L855-L1148 & src/karts/kart.cpp:L1503-L1505 (STK 1.5).
function KartSolver.stepSlipstream(participants: { SlipstreamParticipant }, dt: number, worldTick: number): number
	if #participants == 0 then
		return 0
	end
	local ssParticipants: { Slipstream.Participant } = table.create(#participants)
	for _, p in participants do
		local s = p.state
		table.insert(ssParticipants, {
			id = p.id,
			pos = s.pos,
			prevPos = s.prevPos,
			rot = s.rot,
			linVel = s.linVel,
			speed = s.speed,
			isOnGround = s.isOnGround,
			width = s.profile.width,
			length = s.profile.length,
			slipstreamCfg = s.profile.slipstream,
			maxSpeedState = s.maxSpeedState,
			slipstream = s.slipstream,
			disableSlipstream = p.disableSlipstream,
			isGhost = p.isGhost,
			isInAnimation = ItemEffectState.isDriverInputSuppressed(s.itemEffect),
			isEliminated = p.isEliminated,
			onApplyInstantSpeed = function(newMinSpeed: number)
				if newMinSpeed > s.speed then
					local _, _, fwd = Math3D.quatBasis(s.rot)
					s.linVel = Math3D.add(s.linVel, Math3D.scale(fwd, newMinSpeed - s.speed))
					s.speed = newMinSpeed
				end
			end,
		})
	end
	return Slipstream.stepAll(ssParticipants, dt, worldTick)
end

KartSolver.evalWallRestitution = evalWallRestitution
KartSolver.getMaxSteerAngle = getMaxSteerAngle
KartSolver.getSpeedForTurnRadius = getSpeedForTurnRadius

function KartSolver.stepRaceInput(
	state: KartState,
	rawInput: KartInput,
	raceTick: number,
	phase: RaceState.RacePhase
): KartInput
	local r = state.race
	r.raceTick = raceTick
	r.phase = phase
	r.countdownHold = RaceState.isStartPhase(phase)
	if RaceState.isStartPhase(phase) then
		if phase == "READY_PHASE" then
			-- Holding accel/brake/nitro during READY triggers 1.0s penalty & forfeits start boost (player_controller.cpp:L331-L345)
			if rawInput.accel > 0 or rawInput.brake or rawInput.nitro == true then
				r.startupHasPressed = true
				r.startupBoostMps = 0.0
				if r.startupPenaltyTicks == 0 then
					r.startupPenaltyTicks = KartTuning.startup.penaltyTicks
				end
			end
		elseif phase == "SET_PHASE" and r.startupPenaltyTicks == 0 then
			if rawInput.accel > 0 then
				if not r.startupHasPressed then
					r.startupHasPressed = true
					local ok, boost = RaceState.isInStartBonusWindow(raceTick, state.profile)
					r.startupBoostMps = if ok then boost else 0.0
				end
			elseif r.startupHasPressed then
				-- Releasing throttle before Set->Go forfeits the start boost (kart.cpp:L2612-L2615)
				r.startupBoostMps = 0.0
			end
		end
	else
		if
			not r.startupBoostFired
			and r.startupBoostMps > 0.0
			and r.startupPenaltyTicks == 0
			and rawInput.accel > 0
			and RaceState.getTicksSinceGo(raceTick) <= 1
		then
			r.startupBoostFired = true
			local newMinSpeed = MaxSpeed.instantSpeedIncrease(
				state.maxSpeedState,
				"ZIPPER",
				r.startupBoostMps * KartTuning.startup.minSpeedFraction,
				r.startupBoostMps,
				KartTuning.startup.engineForce,
				FixedStep.timeToTicks(KartTuning.startup.durationSec),
				FixedStep.timeToTicks(KartTuning.startup.fadeOutSec),
				state.speed,
				state.isOnGround
			)
			if newMinSpeed > state.speed then
				local _, _, fwd = Math3D.quatBasis(state.rot)
				state.linVel = Math3D.add(state.linVel, Math3D.scale(fwd, newMinSpeed - state.speed))
				state.speed = newMinSpeed
			end
		end
		if r.startupPenaltyTicks > 0 then
			r.startupPenaltyTicks -= 1
		end
	end
	return RaceState.filterInputForPhase(phase, rawInput, r.startupPenaltyTicks)
end

function KartSolver.getTelemetry(state: KartState): KartTelemetry
	local eff = state.itemEffect
	local bubbleTicks = if eff.effectType == ItemEffectState.EFFECT_BUBBLEGUM_SLOW then eff.ticksRemaining else 0
	return {
		speedMps = state.speed,
		maxSlipAngleRad = state.maxSlipAngleRad,
		skidState = state.skid.state,
		skidTier = state.skid.currentTier,
		skidTimeSec = FixedStep.ticksToTime(state.skid.skidTimeTicks),
		skidFactor = state.skid.skidFactor,
		steeringFraction = state.skid.steeringFraction,
		visualSkidYaw = state.skid.visualRotation,
		hopHeight = state.skid.hopHeight,
		isAirborne = state.numWheelsOnGround == 0,
		isOnGround = state.isOnGround,
		numWheelsOnGround = state.numWheelsOnGround,
		currentMaxSpeed = state.maxSpeedState.currentMaxSpeed,
		activeMaterialName = state.activeMaterialName,
		resetTriggered = state.resetTriggered,
		lastCollisionReaction = state.lastCollisionReaction,
		nitroEnergy = state.nitro.energy,
		nitroMaxEnergy = state.nitro.maxEnergy,
		nitroActive = state.nitro.active,
		nitroBurning = Nitro.isBurning(state.nitro),
		slipstreamMode = state.slipstream.mode,
		slipstreamInZone = state.slipstream.inZone,
		slipstreamChargeTicks = state.slipstream.chargeTicks,
		slipstreamTimeSec = state.slipstream.slipstreamTime,
		slipstreamReady = Slipstream.isReady(state.slipstream, state.profile.slipstream),
		slipstreamBonusTimeSec = state.slipstream.bonusTime,
		slipstreamActive = Slipstream.inUse(state.slipstream)
			or MaxSpeed.isSpeedIncreaseActive(state.maxSpeedState, "SLIPSTREAM"),
		attachmentType = state.attachmentType,
		attachmentTicksLeft = state.attachmentTicksLeft,
		swatterPhase = state.swatterPhase,
		swatterAnimTicks = state.swatterAnimTicks,
		swatterTargetId = state.swatterTargetId,
		swatterTargetYawRad = state.swatterTargetYawRad,
		swatterBombMode = state.swatterBombMode,
		bubblegumTicks = bubbleTicks,
		bubblegumNolok = eff.bubblegumNolok,
		effectType = eff.effectType,
		effectTicksRemaining = eff.ticksRemaining,
		rescueTicks = state.rescueTicks,
		inputSuppressed = ItemEffectState.isDriverInputSuppressed(eff),
		invulnerableTicks = eff.invulnerableTicks,
		isSquashed = MaxSpeed.isSpeedDecreaseActive(state.maxSpeedState, "SQUASH")
			or (eff.effectType == ItemEffectState.EFFECT_SQUASH and eff.ticksRemaining > 0),
		plungerFaceTicks = eff.plungerFaceTicks,
		parachuteDragMult = ItemEffectState.getAirDragMultiplier(eff),
		maxCompressionRatio = state.maxCompressionRatio,
		chassisSweepHits = state.chassisSweepHitCount,
		raceTick = state.race.raceTick,
		racePhase = state.race.phase,
		lap = state.race.lap,
		nextCheckpoint = state.race.nextCheckpoint,
		raceFinished = state.race.raceFinished,
		finishTick = state.race.finishTick,
		startupBoostMps = state.race.startupBoostMps,
		startupPenaltyTicks = state.race.startupPenaltyTicks,
		startupBoostFired = state.race.startupBoostFired,
	}
end

return table.freeze(KartSolver)
