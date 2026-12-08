--!strict
-- src/shared/net/PredictionCheck.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Decides whether an authoritative snapshot disagrees with what the client predicted for the same
-- input tick. When it agrees, the client keeps its prediction and skips the rewind.
-- OpenKart netcode (STK 1.5 rewinds on every state, rewind_manager.cpp; see docs/decisions.md).
-- Pure Luau (zero Roblox API).

local ItemWorld = require("../items/ItemWorld")
local KartSolver = require("../sim/KartSolver")
local MaxSpeed = require("../kart/MaxSpeed")
local Math3D = require("../sim/Math3D")

export type Digest = {
	exact: { any },
	nitroEnergy: number,
}

export type Pose = {
	pos: Math3D.Vec3,
	rot: Math3D.Quat,
	linVel: Math3D.Vec3,
}

local PredictionCheck = {}

PredictionCheck.POSITION_DEADBAND = 0.15 -- studs (1 stud = 1 m, Units.lua)
PredictionCheck.ROTATION_DEADBAND_RAD = math.rad(0.5)
PredictionCheck.VELOCITY_DEADBAND = 0.1 -- m/s
local NITRO_TOLERANCE = 0.05
local ROTATION_MIN_DOT = math.cos(PredictionCheck.ROTATION_DEADBAND_RAD / 2)

local function increaseMask(active: { [string]: boolean }): number
	local mask = 0
	for i, cat in MaxSpeed.INCREASE_CATEGORIES do
		if active[cat] then
			mask += 2 ^ (i - 1)
		end
	end
	return mask
end

function PredictionCheck.digestState(state: KartSolver.KartState, itemWorld: ItemWorld.ItemWorldState): Digest
	local active: { [string]: boolean } = {}
	for _, cat in MaxSpeed.INCREASE_CATEGORIES do
		active[cat] = state.maxSpeedState.increases[cat].active
	end
	local squash = state.maxSpeedState.decreases["SQUASH"]
	local bubble = state.maxSpeedState.decreases["BUBBLE"]
	local cooldowns, cooldownIds, dynamics, dynamicIds = 0, 0, 0, 0
	for _, entry in itemWorld.items do
		if not entry.original then
			dynamics += 1
			dynamicIds += entry.id
		elseif entry.ticksTillReturn > 0 or entry.deactiveTicks > 0 then
			cooldowns += 1
			cooldownIds += entry.id
		end
	end
	local eff = state.itemEffect
	local race = state.race
	return {
		exact = {
			state.skid.state,
			state.skid.currentTier,
			state.skid.skidTimeTicks,
			state.skid.bonusReady,
			state.nitro.active,
			state.heldPowerup,
			state.heldPowerupCount,
			state.attachmentType,
			state.attachmentTicksLeft,
			state.swatterPhase,
			eff.effectType,
			eff.ticksRemaining,
			eff.plungerFaceTicks,
			eff.invulnerableTicks,
			state.timedImpulseTicks,
			state.bounceBackTicks,
			state.rescueTicks,
			increaseMask(active),
			squash ~= nil and squash.active,
			bubble ~= nil and bubble.active,
			race.raceTick,
			race.lap,
			race.nextCheckpoint,
			race.raceFinished,
			race.finishTick,
			state.rngState,
			state.fastestLapTicks,
			cooldowns,
			cooldownIds,
			dynamics,
			dynamicIds,
		},
		nitroEnergy = state.nitro.energy,
	}
end

function PredictionCheck.digestNet(ns: KartSolver.NetState): Digest
	local active: { [string]: boolean } = {}
	for _, inc in ns.increases do
		active[inc.cat] = true
	end
	local cooldowns, cooldownIds, dynamics, dynamicIds = 0, 0, 0, 0
	local iw = ns.itemWorldSnapshot
	if iw ~= nil then
		for _, cd in iw.trackCooldowns do
			cooldowns += 1
			cooldownIds += cd.id
		end
		for _, item in iw.dynamicItems do
			dynamics += 1
			dynamicIds += item.id
		end
	end
	local eff = ns.itemEffect
	local race = ns.race
	return {
		exact = {
			ns.skidState,
			ns.currentTier,
			ns.skidTimeTicks,
			ns.bonusReady,
			ns.nitroActive,
			ns.heldPowerup,
			ns.heldPowerupCount,
			ns.attachmentType,
			ns.attachmentTicksLeft,
			ns.swatterPhase,
			if eff ~= nil then eff.effectType else 0,
			if eff ~= nil then eff.ticksRemaining else 0,
			if eff ~= nil then eff.plungerFaceTicks else 0,
			if eff ~= nil then eff.invulnerableTicks else 0,
			ns.timedImpulseTicks,
			ns.bounceBackTicks,
			ns.rescueTicks,
			increaseMask(active),
			(ns.squashDurationTicks or 0) > 0,
			(ns.bubbleDurationTicks or 0) > 0,
			if race ~= nil then race.raceTick else 0,
			if race ~= nil then race.lap else 0,
			if race ~= nil then race.nextCheckpoint else 0,
			if race ~= nil then race.raceFinished else false,
			if race ~= nil then race.finishTick else -1,
			ns.rngState,
			ns.fastestLapTicks,
			cooldowns,
			cooldownIds,
			dynamics,
			dynamicIds,
		},
		nitroEnergy = ns.nitroEnergy,
	}
end

local FIELD_NAMES = {
	"skid state",
	"skid tier",
	"skid ticks",
	"skid bonus",
	"nitro active",
	"powerup",
	"powerup count",
	"attachment",
	"attachment ticks",
	"swatter",
	"effect",
	"effect ticks",
	"plunger ticks",
	"invulnerable ticks",
	"impulse ticks",
	"bounce ticks",
	"rescue ticks",
	"speed boosts",
	"squash",
	"bubble",
	"race tick",
	"lap",
	"checkpoint",
	"finished",
	"finish tick",
	"rng",
	"fastest lap",
	"item cooldowns",
	"item cooldown ids",
	"dropped items",
	"dropped item ids",
}

-- Why the snapshot disagrees with the predicted tick, or nil when the prediction stands.
function PredictionCheck.rewindReason(pose: Pose?, digest: Digest?, ns: KartSolver.NetState): string?
	if pose == nil or digest == nil then
		return "no history"
	end
	if not PredictionCheck.poseWithinDeadband(pose, ns) then
		return "pose"
	end
	local field = PredictionCheck.firstDifference(digest, PredictionCheck.digestNet(ns))
	if field == nil then
		return nil
	end
	return "state: " .. (FIELD_NAMES[field] or "nitro energy")
end

-- Index of the first differing discrete field, or nil when the two agree.
function PredictionCheck.firstDifference(predicted: Digest, authoritative: Digest): number?
	for i = 1, math.max(#predicted.exact, #authoritative.exact) do
		if predicted.exact[i] ~= authoritative.exact[i] then
			return i
		end
	end
	if math.abs(predicted.nitroEnergy - authoritative.nitroEnergy) > NITRO_TOLERANCE then
		return 0
	end
	return nil
end

function PredictionCheck.poseWithinDeadband(predicted: Pose, ns: KartSolver.NetState): boolean
	local p, v, r = ns.pos, ns.linVel, ns.rot
	local pos = Math3D.sub(predicted.pos, { x = p[1], y = p[2], z = p[3] })
	if Math3D.len(pos) >= PredictionCheck.POSITION_DEADBAND then
		return false
	end
	local vel = Math3D.sub(predicted.linVel, { x = v[1], y = v[2], z = v[3] })
	if Math3D.len(vel) >= PredictionCheck.VELOCITY_DEADBAND then
		return false
	end
	local q = predicted.rot
	return math.abs(q.w * r[1] + q.x * r[2] + q.y * r[3] + q.z * r[4]) >= ROTATION_MIN_DOT
end

return table.freeze(PredictionCheck)
