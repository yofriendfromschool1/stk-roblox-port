--!strict
-- src/client/HudState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Holds the latest per-frame interpolated render state published by GreyboxKartClient
-- so GameHud never binds directly to raw snapshots or un-interpolated physics steps.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local BoostStats = require(Shared.hud.BoostStats)
local MaxSpeed = require(Shared.kart.MaxSpeed)
local RaceHudMath = require(Shared.hud.RaceHudMath)
local RaceState = require(Shared.sim.RaceState)
local Standings = require(Shared.race.Standings)

export type RemoteMinimapPose = {
	id: string,
	kartId: string?,
	x: number,
	z: number,
}

export type FastestLapRecord = {
	kartId: number,
	holderName: string,
	timeTicks: number,
	receivedAtSec: number,
}

export type GhostMinimapPose = {
	id: string,
	kartId: string,
	x: number,
	z: number,
	isPb: boolean,
	label: string,
}

export type GhostLiveDelta = {
	valid: boolean,
	deltaSec: number,
	label: string,
}

export type GhostFinishRow = {
	id: string,
	displayName: string,
	kartId: string,
	totalTimeMs: number,
	bestLapMs: number,
	isPb: boolean,
}

export type GhostRunResultPayload = {
	isNewPB: boolean?,
	prevPbMs: number?,
	isNewTop10: boolean?,
	globalRank: number?,
	persisted: boolean?,
	storageMode: ("cloud" | "session")?,
	totalTimeMs: number?,
	bestLapMs: number?,
	rejectedReason: string?,
}

export type RaceHudPayload = {
	racePhase: RaceState.RacePhase,
	raceTick: number,
	raceElapsedSec: number,
	totalLaps: number,
	nextCheckpoint: number,
	raceFinished: boolean,
	finishTimeSec: number?,
	startupBoostMps: number,
	startupBoostFired: boolean,
	startupPenaltyTicks: number,
	rescueTicks: number?,
	resetSeq: number?,
	wrongWay: boolean?,
}

export type InterpolatedHudState = {
	ready: boolean,
	pos: RaceHudMath.Point2D,
	speedMps: number,
	maxSpeedMps: number,
	nitroEnergy: number,
	nitroMaxEnergy: number,
	nitroUsing: boolean,
	nitroGateOpen: boolean,
	heldPowerup: number,
	heldPowerupCount: number,
	plungerFaceTicks: number,
	standingsEntries: { Standings.StandingsEntry }?,
	remotePoses: { RemoteMinimapPose }?,
	basketballs: { RaceHudMath.Point2D }, -- airborne rubber balls (STK XZ)
	boostStats: BoostStats.State?, -- the local kart's nitro / skid / zipper usage (display only)
	localKartId: number,
	localKartSpecId: string,
	bestLapTicks: number,
	fastestLap: FastestLapRecord?,
	isPaused: boolean,
	raceMode: RaceHudMath.RaceMode,
	raceStartServerTime: number,
	lap: number,
	checkpoint: number,
	distance: number,
	racePhase: string,
	raceTick: number,
	raceElapsedSec: number,
	totalLaps: number,
	nextCheckpoint: number,
	raceFinished: boolean,
	finishTimeSec: number?,
	startupBoostMps: number,
	startupBoostFired: boolean,
	startupPenaltyTicks: number,
	rescueTicks: number,
	resetSeq: number,
	wrongWay: boolean,
	ghostPoses: { GhostMinimapPose }?,
	ghostLiveDelta: GhostLiveDelta?,
	ghostFinishRows: { GhostFinishRow }?,
	ghostRunResult: GhostRunResultPayload?,
	rankingRaceResult: any?,
	playerRankings: { [number]: any }?,
}

local currentState: InterpolatedHudState = {
	ready = false,
	pos = { x = 0.0, z = 0.0 },
	speedMps = 0.0,
	maxSpeedMps = 25.0,
	nitroEnergy = 0.0,
	nitroMaxEnergy = 20.0,
	nitroUsing = false,
	nitroGateOpen = true,
	heldPowerup = 0,
	heldPowerupCount = 0,
	plungerFaceTicks = 0,
	standingsEntries = nil,
	remotePoses = nil,
	basketballs = {},
	boostStats = BoostStats.new(),
	localKartId = 1,
	localKartSpecId = "tux",
	bestLapTicks = -1,
	fastestLap = nil,
	isPaused = false,
	raceMode = "TIME_TRIAL",
	raceStartServerTime = 0.0,
	lap = -1,
	checkpoint = 0,
	distance = 0.0,
	racePhase = "TRACK_INTRO_PHASE",
	raceTick = 0,
	raceElapsedSec = 0.0,
	totalLaps = 5,
	nextCheckpoint = 0,
	raceFinished = false,
	finishTimeSec = nil,
	startupBoostMps = 0.0,
	startupBoostFired = false,
	startupPenaltyTicks = 0,
	rescueTicks = 0,
	resetSeq = 0,
	wrongWay = false,
	ghostPoses = nil,
	ghostLiveDelta = nil,
	ghostFinishRows = nil,
	ghostRunResult = nil,
	rankingRaceResult = nil,
	playerRankings = nil,
}

local HudState = {}
local pauseHandler: (() -> ())? = nil
local pausedListeners: { (paused: boolean) -> () } = {}

function HudState.setFastestLap(record: FastestLapRecord?)
	currentState.fastestLap = record
end

function HudState.setPaused(paused: boolean)
	currentState.isPaused = paused
	for _, cb in ipairs(pausedListeners) do
		cb(paused)
	end
end

function HudState.onPausedChanged(cb: (paused: boolean) -> ()): () -> ()
	table.insert(pausedListeners, cb)
	return function()
		local idx = table.find(pausedListeners, cb)
		if idx then
			table.remove(pausedListeners, idx)
		end
	end
end

function HudState.setBasketballs(balls: { RaceHudMath.Point2D })
	currentState.basketballs = balls
end

-- Advances the local kart's nitro / skid / zipper usage counters (BoostStats.lua). `preRace` (intro, ready, set)
-- clears them so each race starts from zero; `running` is false while paused or finished.
function HudState.stepBoostStats(
	dt: number,
	preRace: boolean,
	running: boolean,
	nitroActive: boolean,
	skidState: string,
	skidTier: number,
	maxSpeedState: MaxSpeed.MaxSpeedState
)
	local stats = currentState.boostStats :: BoostStats.State
	if preRace then
		BoostStats.reset(stats)
		return
	end
	BoostStats.step(stats, dt, {
		running = running,
		nitroActive = nitroActive,
		skidState = skidState,
		skidTier = skidTier,
		zipperActive = MaxSpeed.isSpeedIncreaseActive(maxSpeedState, "ZIPPER"),
	})
end

function HudState.setPauseHandler(fn: (() -> ())?)
	pauseHandler = fn
end

function HudState.requestPause()
	if pauseHandler ~= nil then
		pauseHandler()
	end
end

function HudState.setGhosts(poses: { GhostMinimapPose }?, liveDelta: GhostLiveDelta?, finishRows: { GhostFinishRow }?)
	currentState.ghostPoses = poses
	currentState.ghostLiveDelta = liveDelta
	currentState.ghostFinishRows = finishRows
end

function HudState.setGhostRunResult(result: GhostRunResultPayload?)
	currentState.ghostRunResult = result
end

function HudState.setRankingRaceResult(result: any?)
	currentState.rankingRaceResult = result
end

function HudState.setPlayerRankings(profiles: { [number]: any }?)
	currentState.playerRankings = profiles
end

function HudState.publish(
	posX: number,
	posZ: number,
	speedMps: number,
	maxSpeedMps: number,
	nitroEnergy: number,
	nitroMaxEnergy: number,
	nitroUsing: boolean,
	raceMode: RaceHudMath.RaceMode,
	raceStartServerTime: number,
	lap: number,
	checkpoint: number,
	distance: number,
	heldPowerup: number?,
	heldPowerupCount: number?,
	nitroGateOpen: boolean?,
	plungerFaceTicks: number?,
	standingsEntries: { Standings.StandingsEntry }?,
	remotePoses: { RemoteMinimapPose }?,
	localKartId: number?,
	raceHud: RaceHudPayload?,
	localKartSpecId: string?,
	bestLapTicks: number?
)
	currentState.ready = true
	currentState.pos.x = posX
	currentState.pos.z = posZ
	currentState.speedMps = speedMps
	currentState.maxSpeedMps = maxSpeedMps
	currentState.nitroEnergy = nitroEnergy
	currentState.nitroMaxEnergy = nitroMaxEnergy
	currentState.nitroUsing = nitroUsing
	currentState.nitroGateOpen = if nitroGateOpen ~= nil then nitroGateOpen else true
	currentState.heldPowerup = heldPowerup or 0
	currentState.heldPowerupCount = heldPowerupCount or 0
	currentState.plungerFaceTicks = plungerFaceTicks or 0
	currentState.standingsEntries = standingsEntries
	currentState.remotePoses = remotePoses
	currentState.localKartId = localKartId or 1
	if localKartSpecId ~= nil then
		currentState.localKartSpecId = localKartSpecId
	end
	if bestLapTicks ~= nil then
		currentState.bestLapTicks = bestLapTicks
	end
	currentState.raceMode = raceMode
	currentState.raceStartServerTime = raceStartServerTime
	currentState.lap = lap
	currentState.checkpoint = checkpoint
	currentState.distance = distance
	if raceHud ~= nil then
		currentState.racePhase = raceHud.racePhase
		currentState.raceTick = raceHud.raceTick
		currentState.raceElapsedSec = raceHud.raceElapsedSec
		currentState.totalLaps = raceHud.totalLaps
		currentState.nextCheckpoint = raceHud.nextCheckpoint
		currentState.raceFinished = raceHud.raceFinished
		currentState.finishTimeSec = raceHud.finishTimeSec
		currentState.startupBoostMps = raceHud.startupBoostMps
		currentState.startupBoostFired = raceHud.startupBoostFired
		currentState.startupPenaltyTicks = raceHud.startupPenaltyTicks
		currentState.rescueTicks = raceHud.rescueTicks or 0
		currentState.resetSeq = raceHud.resetSeq or 0
		currentState.wrongWay = raceHud.wrongWay == true
	end
end

function HudState.get(): InterpolatedHudState
	return currentState
end

return HudState
