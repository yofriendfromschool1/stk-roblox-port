--!strict
-- src/shared/replay/GhostRecorder.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/replay/replay_recorder.cpp:L115-L312 (STK 1.5)
-- Server-authoritative 20 Hz ghost recorder with anti-cheat & completion validation.

local FixedStep = require("../sim/FixedStep")
local GhostCodec = require("./GhostCodec")
local ItemEffectState = require("../sim/ItemEffectState")
local KartSolver = require("../sim/KartSolver")
local Math3D = require("../sim/Math3D")
local MaxSpeed = require("../kart/MaxSpeed")
local RaceState = require("../sim/RaceState")

export type RecorderOptions = {
	userId: number,
	displayName: string,
	kartId: string,
	trackId: string,
	laps: number,
	reverse: boolean,
	minSaneTimeMs: number?,
}

export type RecorderState = {
	userId: number,
	displayName: string,
	kartId: string,
	trackId: string,
	laps: number,
	reverse: boolean,
	minSaneTimeMs: number?,
	samples: { GhostCodec.GhostSample },
	lastSampleTick: number,
	prevPos: Math3D.Vec3?,
	cheated: boolean,
	cheatReason: string?,
	finalized: boolean,
}

export type FinishResult = {
	ok: boolean,
	reason: string?,
	meta: GhostCodec.GhostMetadata?,
	payload: string?,
}

local MAX_STEP_JUMP_STUDS = 15.0
local MAX_SANE_AVG_SPEED_MPS = 75.0

local GhostRecorder = {}

local function captureSample(state: KartSolver.KartState): GhostCodec.GhostSample
	return {
		pos = { x = state.pos.x, y = state.pos.y, z = state.pos.z },
		rot = KartSolver.getAlignedRotation(state),
		steer = state.steer,
		skidding = state.skid.state ~= "SKID_NONE",
		nitro = state.nitro.active == true,
		zipper = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "ZIPPER") > 0,
	}
end

function GhostRecorder.create(opts: RecorderOptions): RecorderState
	return {
		userId = opts.userId,
		displayName = opts.displayName,
		kartId = opts.kartId,
		trackId = opts.trackId,
		laps = math.clamp(math.floor(opts.laps + 0.5), 1, 20),
		reverse = opts.reverse == true,
		minSaneTimeMs = opts.minSaneTimeMs,
		samples = {},
		lastSampleTick = -1,
		prevPos = nil,
		cheated = false,
		cheatReason = nil,
		finalized = false,
	}
end

function GhostRecorder.markCheated(rec: RecorderState, reason: string): ()
	if not rec.cheated then
		rec.cheated = true
		rec.cheatReason = reason
	end
end

function GhostRecorder.recordTick(rec: RecorderState, raceTick: number, state: KartSolver.KartState): ()
	if rec.finalized or raceTick < RaceState.GO_TICK then
		return
	end

	if rec.prevPos ~= nil then
		local inRescueOrCannon = KartSolver.isRescuing(state)
			or state.itemEffect.effectType == ItemEffectState.EFFECT_CANNON
		if not inRescueOrCannon and Math3D.len(Math3D.sub(state.pos, rec.prevPos)) > MAX_STEP_JUMP_STUDS then
			GhostRecorder.markCheated(rec, "teleport")
		end
	end
	rec.prevPos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }

	local ticksSinceGo = raceTick - RaceState.GO_TICK
	if (ticksSinceGo % GhostCodec.SAMPLE_STRIDE_TICKS) == 0 and #rec.samples < GhostCodec.MAX_SAMPLES then
		if raceTick > rec.lastSampleTick then
			table.insert(rec.samples, captureSample(state))
			rec.lastSampleTick = raceTick
		end
	end
end

function GhostRecorder.finish(
	rec: RecorderState,
	finishTick: number,
	state: KartSolver.KartState,
	trackLengthM: number?,
	nowEpoch: number?
): FinishResult
	if rec.finalized then
		return { ok = false, reason = "already_finalized" }
	end
	rec.finalized = true

	if rec.cheated then
		return { ok = false, reason = rec.cheatReason or "cheat_flagged" }
	end
	if not state.race.raceFinished or state.race.lap < rec.laps then
		return { ok = false, reason = "incomplete_race" }
	end
	if finishTick <= RaceState.GO_TICK then
		return { ok = false, reason = "invalid_finish_tick" }
	end

	local totalTimeMs = math.max(1, math.round(RaceState.getRaceElapsedSec(finishTick) * 1000.0))
	local minSaneMs = rec.minSaneTimeMs
	if minSaneMs == nil then
		if trackLengthM ~= nil and trackLengthM > 0 then
			minSaneMs = math.floor(((trackLengthM * rec.laps) / MAX_SANE_AVG_SPEED_MPS) * 1000.0)
		else
			minSaneMs = rec.laps * 2000
		end
	end
	if totalTimeMs < (minSaneMs :: number) then
		return { ok = false, reason = "implausible_time" }
	end

	if finishTick > rec.lastSampleTick and #rec.samples < GhostCodec.MAX_SAMPLES then
		table.insert(rec.samples, captureSample(state))
		rec.lastSampleTick = finishTick
	end
	if #rec.samples < 2 then
		return { ok = false, reason = "insufficient_samples" }
	end

	local bestLapTicks = state.race.bestLapTicks or -1
	local bestLapMs = if bestLapTicks > 0
		then math.max(1, math.round(FixedStep.ticksToTime(bestLapTicks) * 1000.0))
		else totalTimeMs

	local meta: GhostCodec.GhostMetadata = {
		userId = rec.userId,
		displayName = rec.displayName,
		kartId = rec.kartId,
		trackId = rec.trackId,
		laps = rec.laps,
		reverse = rec.reverse,
		totalTimeMs = totalTimeMs,
		bestLapMs = bestLapMs,
		recordedAt = math.floor(nowEpoch or 0),
		version = GhostCodec.VERSION,
	}

	local payload, err = GhostCodec.encode(meta, rec.samples)
	if payload == nil then
		return { ok = false, reason = err or "encode_failed" }
	end
	return {
		ok = true,
		meta = meta,
		payload = payload,
	}
end

return table.freeze(GhostRecorder)
