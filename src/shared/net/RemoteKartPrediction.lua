--!strict
-- src/shared/net/RemoteKartPrediction.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client-side prediction of other karts: snapshot sync, replay rewind, per-tick advance and the render pose
-- used next to the predicted local kart. Pure Luau (zero Roblox API) so Lune tests run the client's code.
-- Netcode adaptation with no upstream equivalent (docs/decisions.md, "Nearby remote karts").

local GreyboxProtocol = require("./GreyboxProtocol")
local ItemEffectState = require("../sim/ItemEffectState")
local KartSolver = require("../sim/KartSolver")
local KartTuning = require("../KartTuning")
local Math3D = require("../sim/Math3D")
local MaxSpeed = require("../kart/MaxSpeed")
local ReconciliationSmoother = require("./ReconciliationSmoother")
local Skidding = require("../kart/Skidding")

export type Vec3 = Math3D.Vec3
export type Quat = Math3D.Quat

export type Pose = {
	pos: Vec3,
	rot: Quat,
}

type SnapshotBase = {
	pos: Vec3,
	rot: Quat,
	linVel: Vec3,
	speed: number,
	steer: number,
	timedImpulseTicks: number,
	nitroActive: boolean,
	skidState: Skidding.SkidStateName,
}

export type Store = {
	difficulty: string,
	latest: { GreyboxProtocol.RemoteKartState },
	states: { [string]: KartSolver.KartState },
	base: { [string]: SnapshotBase },
	held: { [string]: KartSolver.KartInput },
	-- Orientation at the start of the last advanced tick (position uses KartState.prevPos)
	prevRot: { [string]: Quat },
	smoothers: { [string]: ReconciliationSmoother.ReconciliationSmootherState },
}

local RemoteKartPrediction = {}

-- Remotes closer than this to the predicted local kart are driven with KartSolver.step.
RemoteKartPrediction.SIM_RADIUS_METERS = 10.0
-- Upper bound on solver-stepped remotes per tick, nearest first, to bound client replay cost.
RemoteKartPrediction.MAX_SIMULATED = 3
-- Drawn fully at predicted time inside NEAR, fully at interpolated time beyond FAR.
RemoteKartPrediction.RENDER_NEAR_METERS = 6.0
RemoteKartPrediction.RENDER_FAR_METERS = 16.0

-- Ticks a snapshot-observed boost keeps raising the predicted speed cap (longer than any replay window).
local BOOST_HOLD_TICKS = 240

local function copyVec(v: Vec3): Vec3
	return { x = v.x, y = v.y, z = v.z }
end

local function copyQuat(q: Quat): Quat
	return { w = q.w, x = q.x, y = q.y, z = q.z }
end

function RemoteKartPrediction.new(difficulty: string?): Store
	return {
		difficulty = difficulty or "best",
		latest = {},
		states = {},
		base = {},
		held = {},
		prevRot = {},
		smoothers = {},
	}
end

function RemoteKartPrediction.clear(store: Store)
	table.clear(store.latest)
	table.clear(store.states)
	table.clear(store.base)
	table.clear(store.held)
	table.clear(store.prevRot)
	table.clear(store.smoothers)
end

local function applyBase(store: Store, id: string)
	local rs = store.states[id]
	local base = store.base[id]
	if rs == nil or base == nil then
		return
	end
	rs.pos = copyVec(base.pos)
	rs.prevPos = copyVec(base.pos)
	rs.lastSafePos = copyVec(base.pos)
	rs.rot = copyQuat(base.rot)
	rs.lastSafeRot = copyQuat(base.rot)
	store.prevRot[id] = copyQuat(base.rot)
	rs.linVel = copyVec(base.linVel)
	-- Collision prediction mutates these, so replay must start from the snapshot values too
	rs.speed = base.speed
	rs.steer = base.steer
	rs.timedImpulseTicks = base.timedImpulseTicks
	if base.timedImpulseTicks <= 0 then
		rs.timedImpulsePerSec = { x = 0, y = 0, z = 0 }
	end

	-- A solver-stepped remote must not be clamped below a boost the server already granted.
	MaxSpeed.reset(rs.maxSpeedState)
	local nitro = rs.profile.nitro
	if base.nitroActive then
		MaxSpeed.increaseMaxSpeed(
			rs.maxSpeedState,
			"NITRO",
			nitro.maxSpeedIncrease,
			nitro.engineForce,
			BOOST_HOLD_TICKS,
			0
		)
	end
	MaxSpeed.update(rs.maxSpeedState, 0, true)
	local excess = math.abs(base.speed) - rs.maxSpeedState.currentMaxSpeed
	if excess > 0 then
		MaxSpeed.increaseMaxSpeed(rs.maxSpeedState, "ZIPPER", excess, 0, BOOST_HOLD_TICKS, 0)
		MaxSpeed.update(rs.maxSpeedState, 0, true)
	end

	Skidding.reset(rs.skid)
	if base.skidState == "SKID_ACCUMULATE_LEFT" then
		rs.skid.state = "SKID_ACCUMULATE_LEFT"
		rs.latchedSkidControl = "LEFT"
	elseif base.skidState == "SKID_ACCUMULATE_RIGHT" then
		rs.skid.state = "SKID_ACCUMULATE_RIGHT"
		rs.latchedSkidControl = "RIGHT"
	else
		rs.latchedSkidControl = "NONE"
	end
end

-- Applies one authoritative snapshot to the predicted remote states.
-- `ages` gives the seconds since each kart was last sent, for karts this snapshot did not carry: their base is
-- carried forward on its velocity so the replay starts from the snapshot's time.
function RemoteKartPrediction.sync(
	store: Store,
	remotes: { GreyboxProtocol.RemoteKartState },
	ages: { [string]: number }?
)
	store.latest = remotes
	local seen: { [string]: boolean } = {}
	for _, rk in remotes do
		seen[rk.id] = true
		local rKartId = rk.kartId or "tux"
		local rs = store.states[rk.id]
		if rs == nil or rs.profile.kartId ~= rKartId then
			local rProf = KartTuning.buildProfileForKart(rKartId, store.difficulty)
			rs = KartSolver.createState(rProf, { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] }, 0)
			store.states[rk.id] = rs
		end
		local state = rs :: KartSolver.KartState

		local rot: Quat = { w = rk.rot[1], x = rk.rot[2], y = rk.rot[3], z = rk.rot[4] }
		local linVel: Vec3
		local rv = rk.linVel
		if rv ~= nil then
			linVel = { x = rv[1] or 0, y = rv[2] or 0, z = rv[3] or 0 }
		else
			local _, _, rFwd = Math3D.quatBasis(rot)
			linVel = Math3D.scale(rFwd, rk.speed)
		end

		state.attachmentType = rk.attachmentType
		state.attachmentTicksLeft = rk.attachmentTicksLeft or 0
		state.itemEffect.plungerFaceTicks = rk.plungerFaceTicks
		if rk.isExploding then
			state.itemEffect.effectType = ItemEffectState.EFFECT_EXPLOSION
			state.itemEffect.ticksRemaining = math.max(1, state.itemEffect.ticksRemaining)
		elseif rk.isCannon then
			-- Kinematic cannon flight: only the "in animation" gate matters, the pose comes from the snapshot.
			state.itemEffect.effectType = ItemEffectState.EFFECT_CANNON
			state.itemEffect.ticksRemaining = math.max(1, state.itemEffect.ticksRemaining)
		elseif (rk.rescueTicks or 0) > 0 then
			state.itemEffect.effectType = ItemEffectState.EFFECT_RESCUE
			state.itemEffect.ticksRemaining = rk.rescueTicks :: number
		elseif rk.isSquashed then
			state.itemEffect.effectType = ItemEffectState.EFFECT_SQUASH
			state.itemEffect.ticksRemaining = math.max(1, state.itemEffect.ticksRemaining)
		else
			state.itemEffect.effectType = ItemEffectState.EFFECT_NONE
			state.itemEffect.ticksRemaining = 0
		end

		local age = if ages ~= nil then ages[rk.id] or 0 else 0
		store.base[rk.id] = {
			pos = {
				x = rk.pos[1] + linVel.x * age,
				y = rk.pos[2] + linVel.y * age,
				z = rk.pos[3] + linVel.z * age,
			},
			rot = rot,
			linVel = linVel,
			speed = rk.speed,
			steer = rk.steer,
			timedImpulseTicks = rk.timedImpulseTicks or 0,
			nitroActive = rk.nitroActive == true,
			skidState = rk.skidState or "SKID_NONE",
		}
		local skidding = rk.skidState == "SKID_ACCUMULATE_LEFT" or rk.skidState == "SKID_ACCUMULATE_RIGHT"
		store.held[rk.id] = {
			accel = rk.heldAccel or 0.0,
			brake = rk.heldBrake == true,
			steer = rk.steer,
			drift = skidding,
			nitro = rk.nitroActive == true,
			fire = false,
			lookBack = false,
			instantSteer = true, -- the wire steer is already smoothed
		}
		applyBase(store, rk.id)
	end
	for id, _ in store.states do
		if not seen[id] then
			store.states[id] = nil
			store.base[id] = nil
			store.held[id] = nil
			store.prevRot[id] = nil
			store.smoothers[id] = nil
		end
	end
end

-- Rewinds every remote to the last snapshot before the local kart replays unacknowledged inputs.
function RemoteKartPrediction.resetToSnapshotBase(store: Store)
	for id, _ in store.base do
		applyBase(store, id)
	end
end

local function selectSimulated(store: Store, localPos: Vec3): { [string]: boolean }
	local radiusSq = RemoteKartPrediction.SIM_RADIUS_METERS * RemoteKartPrediction.SIM_RADIUS_METERS
	local nearby: { { id: string, distSq: number } } = {}
	for id, rs in store.states do
		local dx = rs.pos.x - localPos.x
		local dz = rs.pos.z - localPos.z
		local distSq = dx * dx + dz * dz
		if distSq <= radiusSq then
			table.insert(nearby, { id = id, distSq = distSq })
		end
	end
	table.sort(nearby, function(a, b)
		if a.distSq == b.distSq then
			return a.id < b.id
		end
		return a.distSq < b.distSq
	end)
	local chosen: { [string]: boolean } = {}
	for i = 1, math.min(#nearby, RemoteKartPrediction.MAX_SIMULATED) do
		chosen[nearby[i].id] = true
	end
	return chosen
end

-- Advances every remote by one fixed tick. Without a world query all remotes coast on their velocity.
function RemoteKartPrediction.advance(store: Store, dt: number, localPos: Vec3, worldQuery: KartSolver.WorldQuery?)
	local simulated = selectSimulated(store, localPos)
	for id, rs in store.states do
		store.prevRot[id] = copyQuat(rs.rot)
		if ItemEffectState.isDriverInputSuppressed(rs.itemEffect) then
			-- Rescue, explosion and cannon animations are server-authored; hold the snapshot pose
			rs.prevPos = copyVec(rs.pos)
		elseif worldQuery ~= nil and simulated[id] and store.held[id] ~= nil then
			KartSolver.step(rs, store.held[id], worldQuery, dt)
		else
			rs.prevPos = copyVec(rs.pos)
			rs.pos.x += rs.linVel.x * dt
			rs.pos.y += rs.linVel.y * dt
			rs.pos.z += rs.linVel.z * dt
		end
	end
end

function RemoteKartPrediction.buildParticipants(
	store: Store,
	localId: number,
	localState: KartSolver.KartState
): { KartSolver.CollisionParticipant }
	local list: { KartSolver.CollisionParticipant } = {
		{ id = localId, state = localState },
	}
	for idx, rk in store.latest do
		local rs = store.states[rk.id]
		if rs ~= nil then
			table.insert(list, { id = GreyboxProtocol.resolveNumericKartId(rk.id, idx), state = rs })
		end
	end
	return list
end

-- Predicted pose between the last two ticks, matching the local kart's render interpolation, before smoothing.
local function interpolatedPose(store: Store, id: string, alpha: number): Pose?
	local rs = store.states[id]
	if rs == nil then
		return nil
	end
	local prevRot = store.prevRot[id] or rs.rot
	return {
		pos = Math3D.vecLerp(rs.prevPos, rs.pos, alpha),
		rot = Math3D.quatSlerp(prevRot, rs.rot, alpha),
	}
end

-- nil for unknown ids and for rescue/explosion animations, which are only smooth in the interpolation buffer.
function RemoteKartPrediction.predictedPose(store: Store, id: string, alpha: number): Pose?
	local rs = store.states[id]
	local pose = interpolatedPose(store, id, alpha)
	if rs == nil or pose == nil or ItemEffectState.isDriverInputSuppressed(rs.itemEffect) then
		return nil
	end
	local smoother = store.smoothers[id]
	if smoother ~= nil then
		local pos, rot = ReconciliationSmoother.apply(smoother, pose.pos, pose.rot)
		return { pos = pos, rot = rot }
	end
	return pose
end

-- Call before sync(): remembers where each remote is currently drawn at predicted time.
function RemoteKartPrediction.captureRendered(store: Store, alpha: number): { [string]: Pose }
	local out: { [string]: Pose } = {}
	for id, _ in store.states do
		local pose = RemoteKartPrediction.predictedPose(store, id, alpha)
		if pose ~= nil then
			out[id] = pose
		end
	end
	return out
end

-- Call after sync() and replay: turns each correction jump into a decaying visual offset.
function RemoteKartPrediction.recordCorrections(store: Store, before: { [string]: Pose }, alpha: number)
	for id, old in before do
		local fresh = interpolatedPose(store, id, alpha)
		if fresh ~= nil then
			local smoother = store.smoothers[id]
			if smoother == nil then
				smoother = ReconciliationSmoother.new()
				store.smoothers[id] = smoother
			end
			ReconciliationSmoother.recordCorrection(
				smoother :: ReconciliationSmoother.ReconciliationSmootherState,
				old.pos,
				old.rot,
				fresh.pos,
				fresh.rot
			)
		end
	end
end

function RemoteKartPrediction.decaySmoothers(store: Store, dt: number)
	for _, smoother in store.smoothers do
		ReconciliationSmoother.decay(smoother, dt)
	end
end

-- 1 = draw at predicted time (same time base as local collision), 0 = draw from the interpolation buffer.
function RemoteKartPrediction.renderBlendWeight(distanceMeters: number): number
	local near = RemoteKartPrediction.RENDER_NEAR_METERS
	local far = RemoteKartPrediction.RENDER_FAR_METERS
	local t = math.clamp((far - distanceMeters) / (far - near), 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)
end

function RemoteKartPrediction.blendRenderPose(interp: Pose, predicted: Pose, localPos: Vec3): Pose
	local dx = predicted.pos.x - localPos.x
	local dz = predicted.pos.z - localPos.z
	local w = RemoteKartPrediction.renderBlendWeight(math.sqrt(dx * dx + dz * dz))
	if w >= 1.0 then
		return predicted
	elseif w <= 0.0 then
		return interp
	end
	return {
		pos = Math3D.vecLerp(interp.pos, predicted.pos, w),
		rot = Math3D.quatSlerp(interp.rot, predicted.rot, w),
	}
end

return table.freeze(RemoteKartPrediction)
