--!strict
-- src/client/ClientArenaBall.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client-side 120 Hz prediction & server reconciliation for the soccer ball / hockey puck.
-- The ball is predicted at the local kart's own tick, so dribbling contact lines up at any ping: it is
-- rewound and replayed together with the kart, and only the drawn ball is smoothed.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaData = require(Shared.track.ArenaData)
local CorrectionSpring = require(Shared.net.CorrectionSpring)
local Flyable = require(Shared.sim.Flyable)
local GoalHoldPrediction = require(Shared.race.modes.GoalHoldPrediction)
local KartSolver = require(Shared.sim.KartSolver)
local Math3D = require(Shared.sim.Math3D)
local SoccerBall = require(Shared.sim.SoccerBall)

local ClientModeState = require("./ClientModeState")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

local ClientArenaBall = {}

local ball: SoccerBall.Ball? = nil
local prevPos: Vec3 = { x = 0, y = 0, z = 0 }
local currPos: Vec3 = { x = 0, y = 0, z = 0 }
local prevRot: Quat = Math3D.quatIdentity()
local currRot: Quat = Math3D.quatIdentity()
local hasServerPose = false
local activeTrackId = ""
local visualError = CorrectionSpring.new()
local drawnBefore: Vec3? = nil
local velocityBefore: Vec3 = { x = 0, y = 0, z = 0 }
local renderAlpha = 1.0

-- Divergence below this keeps the prediction (studs, m/s).
local POSITION_DEADBAND = 0.15
local VELOCITY_DEADBAND = 0.5

export type Predicted = {
	pos: Vec3,
	vel: Vec3,
}

local function cloneV3(v: Vec3): Vec3
	return { x = v.x, y = v.y, z = v.z }
end

function ClientArenaBall.clear()
	ball = nil
	hasServerPose = false
	activeTrackId = ""
	drawnBefore = nil
	CorrectionSpring.reset(visualError)
end

function ClientArenaBall.initForTrack(trackId: string, raceType: string?)
	if raceType ~= "SOCCER" then
		ClientArenaBall.clear()
		return
	end
	local data = ArenaData.get(trackId)
	if data == nil or data.ball == nil then
		ClientArenaBall.clear()
		return
	end
	local b = SoccerBall.create(data.ball :: any)
	ball = b
	prevPos = cloneV3(b.pos)
	currPos = cloneV3(b.pos)
	prevRot = b.rot
	currRot = b.rot
	hasServerPose = false
	activeTrackId = trackId
	drawnBefore = nil
	CorrectionSpring.reset(visualError)
end

function ClientArenaBall.isActive(): boolean
	return ball ~= nil and hasServerPose
end

function ClientArenaBall.capturePredicted(): Predicted?
	local b = ball
	if b == nil then
		return nil
	end
	return { pos = cloneV3(b.pos), vel = cloneV3(b.linVel) }
end

-- Whether the server's ball at an acknowledged tick matches what was predicted for that tick.
function ClientArenaBall.matches(predicted: Predicted?, net: { number }?): boolean
	if ball == nil or net == nil then
		return true
	end
	if predicted == nil or not hasServerPose then
		return false
	end
	local p, v = predicted.pos, predicted.vel
	return Math3D.len({ x = p.x - net[1], y = p.y - net[2], z = p.z - net[3] }) < POSITION_DEADBAND
		and Math3D.len({ x = v.x - net[4], y = v.y - net[5], z = v.z - net[6] }) < VELOCITY_DEADBAND
end

local function drawnPos(alpha: number): Vec3
	return Math3D.add(Math3D.vecLerp(prevPos, currPos, math.clamp(alpha, 0, 1)), visualError.errPos)
end

-- Bracket a rewind: remember where the ball is drawn, then turn the jump into a decaying offset.
function ClientArenaBall.beginCorrection(alpha: number)
	local b = ball
	if b == nil then
		return
	end
	drawnBefore = if hasServerPose then drawnPos(alpha) else nil
	velocityBefore = cloneV3(b.linVel)
end

function ClientArenaBall.endCorrection(alpha: number)
	local b = ball
	local before = drawnBefore
	drawnBefore = nil
	if b == nil or before == nil then
		return
	end
	local identity = Math3D.quatIdentity()
	CorrectionSpring.recordCorrection(
		visualError,
		before,
		identity,
		Math3D.vecLerp(prevPos, currPos, math.clamp(alpha, 0, 1)),
		identity,
		velocityBefore,
		b.linVel
	)
end

-- Rewinds the predicted ball to the server's state; the caller replays forward from there.
function ClientArenaBall.applyAuthoritative(net: { number }?)
	local b = ball
	if b == nil or net == nil or #net < 14 then
		return
	end
	SoccerBall.apply(b, net)
	prevPos = cloneV3(b.pos)
	currPos = cloneV3(b.pos)
	prevRot = b.rot
	currRot = b.rot
	hasServerPose = true
end

-- A spectator does not predict the ball: it draws it between the last two server snapshots.
function ClientArenaBall.pushAuthoritative(net: { number }?)
	local b = ball
	if b == nil or net == nil or #net < 14 then
		return
	end
	local fromPos, fromRot = currPos, currRot
	SoccerBall.apply(b, net)
	local first = not hasServerPose
	prevPos = if first then cloneV3(b.pos) else fromPos
	prevRot = if first then b.rot else fromRot
	currPos = cloneV3(b.pos)
	currRot = b.rot
	hasServerPose = true
end

-- Goal resets and race starts must not glide.
function ClientArenaBall.snap()
	drawnBefore = nil
	CorrectionSpring.reset(visualError)
end

-- Call once per render frame with the local kart's interpolation alpha, so ball and kart share a time.
function ClientArenaBall.stepVisual(dt: number, alpha: number)
	CorrectionSpring.step(visualError, dt)
	renderAlpha = alpha
end

local function inGoalPhase(): boolean
	local snap = ClientModeState.get()
	local a = if snap ~= nil then snap.arena else nil
	return a ~= nil and a.goalPhase == true
end

export type GoalHold = { pos: Vec3, rot: Quat }

-- The server puts the karts back one tick before the phase ends, and the mode state that says it has
-- ended can trail: the kart reset itself releases the hold, for the kart and the ball (GoalHoldPrediction).
local goalGate = GoalHoldPrediction.new()

function ClientArenaBall.releaseGoalHold()
	GoalHoldPrediction.onKartsReset(goalGate, inGoalPhase())
end

-- The server pins every kart where it is during the goal phase (ArenaSession freezeKarts), so the
-- prediction must too or every snapshot rewinds. Take before a tick, apply after it.
function ClientArenaBall.goalHold(state: KartSolver.KartState): GoalHold?
	if not GoalHoldPrediction.active(goalGate, inGoalPhase()) then
		return nil
	end
	if ball == nil then
		return nil
	end
	local rot = state.rot
	return { pos = cloneV3(state.pos), rot = { w = rot.w, x = rot.x, y = rot.y, z = rot.z } }
end

function ClientArenaBall.applyGoalHold(state: KartSolver.KartState, hold: GoalHold?)
	if hold == nil then
		return
	end
	state.pos = cloneV3(hold.pos)
	state.rot = { w = hold.rot.w, x = hold.rot.x, y = hold.rot.y, z = hold.rot.z }
	state.linVel = { x = 0, y = 0, z = 0 }
	state.angVel = { x = 0, y = 0, z = 0 }
	state.speed = 0
end

function ClientArenaBall.stepAndCollideLocalKart(
	localState: KartSolver.KartState,
	localKartId: number,
	worldQuery: KartSolver.WorldQuery?,
	dt: number,
	active: boolean
)
	local b = ball
	if b == nil or worldQuery == nil then
		return
	end
	local shouldEnable = active and not GoalHoldPrediction.active(goalGate, inGoalPhase())
	if b.enabled ~= shouldEnable then
		SoccerBall.setEnabled(b, shouldEnable)
	end

	prevPos = cloneV3(b.pos)
	prevRot = b.rot
	if b.enabled then
		SoccerBall.step(b, worldQuery, dt)
		SoccerBall.collideKart(b, localKartId, localState, worldQuery)
	end
	currPos = cloneV3(b.pos)
	currRot = b.rot
end

function ClientArenaBall.getRenderPose(): (Vec3?, Quat?)
	if ball == nil or activeTrackId == "" then
		return nil, nil
	end
	local p = drawnPos(renderAlpha)
	local r = Math3D.quatSlerp(prevRot, currRot, math.clamp(renderAlpha, 0, 1))
	-- Sim frame -> Roblox world frame (Z mirrored)
	return { x = p.x, y = p.y, z = -p.z }, { w = r.w, x = -r.x, y = -r.y, z = r.z }
end

-- Drawn ball position in the sim (STK) frame, for the ball camera.
function ClientArenaBall.getSimRenderPos(): Vec3?
	if not ClientArenaBall.isActive() then
		return nil
	end
	return drawnPos(renderAlpha)
end

function ClientArenaBall.flyableObjects(): { Flyable.ObjectProxy }?
	local b = ball
	if b == nil or not b.enabled then
		return nil
	end
	return {
		{
			pos = b.pos,
			prevPos = b.prevPos,
			radius = b.radius,
			halfHeight = b.halfHeight,
			isSphere = b.isSphere,
			onHit = function(ownerId: number)
				b.hitter = ownerId
				b.lastKartContactTick = b.tick
			end,
			onExplosion = function(centre: Vec3, directHit: boolean, impactVel: Vec3?)
				SoccerBall.handleExplosion(b, centre, directHit, impactVel)
			end,
		},
	}
end

return ClientArenaBall
