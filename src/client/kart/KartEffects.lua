--!strict
-- src/client/kart/KartEffects.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart.cpp:L1849-L1852, L2306-L2309,
-- src/graphics/slip_stream.cpp:L560-L658, L1123-L1124 (STK 1.5)
-- Builds each kart's per-frame effect inputs from predicted and replicated state, then draws the
-- slipstream funnels once every kart has been posed. No extra snapshot data is used.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local FixedStep = require(Shared.sim.FixedStep)
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local ItemEffectState = require(Shared.sim.ItemEffectState)
local KartSolver = require(Shared.sim.KartSolver)
local KartTuning = require(Shared.KartTuning)
local MaxSpeed = require(Shared.kart.MaxSpeed)
local SlipstreamVfxMath = require(Shared.kart.SlipstreamVfxMath)
local Units = require(Shared.Units)
local KartGfx = require("./KartGfx")
local KartPresentation = require("./KartPresentation")

-- A ZIPPER speed increase whose remaining time jumps by more than this is a new zipper hit
-- (reconciliation only shifts it by a few ticks).
local ZIPPER_RETRIGGER_TICKS = 30

type Entry = {
	id: number,
	visual: KartPresentation.VisualKart,
	speed: number,
	slipstreamTime: number,
	bonusTime: number,
	inZone: boolean,
	hasTargetId: boolean, -- true for the local kart, whose real target is known
	targetId: number?,
}

type Wake = { time: number, inZone: boolean }

export type KartEffects = {
	entries: { Entry },
	wakes: { [string]: Wake },
	zipperTicks: number,
	worldQuery: KartSolver.WorldQuery?,
	raycast: KartGfx.Raycast?,
}

local KartEffects = {}

function KartEffects.create(): KartEffects
	return { entries = {}, wakes = {}, zipperTicks = -1, worldQuery = nil, raycast = nil }
end

function KartEffects.reset(effects: KartEffects)
	table.clear(effects.entries)
	table.clear(effects.wakes)
	effects.zipperTicks = -1
	effects.worldQuery = nil
	effects.raycast = nil
end

function KartEffects.isAIKart(id: string): boolean
	return id == "dummy" or string.match(id, "^ai_") ~= nil or string.match(id, "^Dummy_") ~= nil
end

-- Track-surface raycast in Roblox space, built on the sim's world query.
local function raycastFor(effects: KartEffects, worldQuery: KartSolver.WorldQuery?): KartGfx.Raycast?
	if worldQuery == nil then
		return nil
	end
	if effects.worldQuery ~= worldQuery then
		effects.worldQuery = worldQuery
		effects.raycast = function(origin: Vector3, direction: Vector3, length: number): (Vector3?, Vector3?)
			local hit = worldQuery.raycast({
				x = Units.studsToMeters(origin.X),
				y = Units.studsToMeters(origin.Y),
				z = Units.studsToMeters(-origin.Z),
			}, { x = direction.X, y = direction.Y, z = -direction.Z }, Units.studsToMeters(length))
			if hit == nil then
				return nil, nil
			end
			return Vector3.new(
				Units.metersToStuds(hit.point.x),
				Units.metersToStuds(hit.point.y),
				Units.metersToStuds(-hit.point.z)
			),
				Vector3.new(hit.normal.x, hit.normal.y, -hit.normal.z)
		end
	end
	return effects.raycast
end

function KartEffects.localInput(
	effects: KartEffects,
	id: number,
	visual: KartPresentation.VisualKart,
	state: KartSolver.KartState,
	profile: KartTuning.KartProfile,
	speed: number,
	numKarts: number,
	worldQuery: KartSolver.WorldQuery?,
	hideStarsForCamera: boolean?
): KartPresentation.EffectsInput
	local slipstream = state.slipstream
	local zipperTicks = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "ZIPPER")
	local triggered = zipperTicks > math.max(effects.zipperTicks, 0) + ZIPPER_RETRIGGER_TICKS
	effects.zipperTicks = zipperTicks

	local time = slipstream.slipstreamTime
	table.insert(effects.entries, {
		id = id,
		visual = visual,
		speed = speed,
		slipstreamTime = time,
		bonusTime = slipstream.bonusTime,
		inZone = slipstream.inZone,
		hasTargetId = true,
		targetId = slipstream.currentTargetId,
	})
	return {
		engineMaxSpeed = profile.maxSpeed,
		wheelsOnGround = state.isOnGround,
		bubblegumStuck = ItemEffectState.isBubblegumStuck(state.itemEffect),
		bubblegumNolok = state.itemEffect.bubblegumNolok,
		numKarts = numKarts,
		zipperTriggered = triggered,
		slipstreamReady = slipstream.inZone
			and slipstream.chargeTicks > FixedStep.timeToTicks(profile.slipstream.minCollectTime),
		raycast = raycastFor(effects, worldQuery),
		invulnerableTicks = state.itemEffect.invulnerableTicks,
		hideStarsForCamera = hideStarsForCamera,
	}
end

function KartEffects.remoteInput(
	effects: KartEffects,
	visual: KartPresentation.VisualKart,
	kart: GreyboxProtocol.RemoteKartState,
	index: number,
	profile: KartTuning.KartProfile,
	isOnGround: boolean,
	numKarts: number,
	worldQuery: KartSolver.WorldQuery?,
	smoothedInvulnerableTicks: number?
): KartPresentation.EffectsInput
	local time = kart.slipstreamTime or 0
	local wake = effects.wakes[kart.id]
	if wake == nil then
		wake = { time = 0, inZone = false }
		effects.wakes[kart.id] = wake
	end
	wake.inZone = SlipstreamVfxMath.inferInZone(wake.time, time, wake.inZone)
	wake.time = time

	table.insert(effects.entries, {
		id = GreyboxProtocol.resolveNumericKartId(kart.id, index),
		visual = visual,
		speed = kart.speed,
		slipstreamTime = time,
		bonusTime = kart.slipstreamBonusTime or 0,
		inZone = wake.inZone,
		hasTargetId = false,
		targetId = nil,
	})
	return {
		engineMaxSpeed = profile.maxSpeed,
		wheelsOnGround = isOnGround,
		bubblegumStuck = kart.bubblegumStuck == true,
		bubblegumNolok = kart.bubblegumNolok == true,
		numKarts = numKarts,
		zipperTriggered = false, -- zipper boosts of other karts are not replicated
		slipstreamReady = wake.inZone and time >= profile.slipstream.minCollectTime,
		raycast = raycastFor(effects, worldQuery),
		invulnerableTicks = smoothedInvulnerableTicks or (kart.invulnerableTicks or 0),
		hideStarsForCamera = false,
	}
end

-- Call once per frame after every kart's KartPresentation.update.
function KartEffects.drawSlipstreams(effects: KartEffects, profile: KartTuning.KartProfile, dt: number)
	local karts: { SlipstreamVfxMath.RemoteKart } = {}
	local positions: { [number]: Vector3 } = {}
	for _, entry in effects.entries do
		local p = entry.visual.originCf.Position
		positions[entry.id] = p
		table.insert(karts, { id = entry.id, position = { x = p.X, y = p.Y, z = p.Z }, speed = entry.speed })
	end

	for i, entry in effects.entries do
		local targetId = entry.targetId
		if not entry.hasTargetId and entry.inZone then
			local forward = entry.visual.originCf.LookVector
			targetId = SlipstreamVfxMath.pickVisualTarget(
				karts[i].position,
				{ x = forward.X, y = forward.Y, z = forward.Z },
				entry.id,
				karts
			)
		end
		local target = if targetId ~= nil then positions[targetId] else nil
		KartPresentation.updateSlipstream(entry.visual, {
			inZone = entry.inZone,
			slipstreamTime = entry.slipstreamTime,
			bonusTime = entry.bonusTime,
			speed = entry.speed,
			minCollectTime = profile.slipstream.minCollectTime,
			maxCollectTime = profile.slipstream.maxCollectTime,
			targetPosition = if target then { x = target.X, y = target.Y, z = target.Z } else nil,
		}, dt)
	end
	table.clear(effects.entries)
end

return table.freeze(KartEffects)
