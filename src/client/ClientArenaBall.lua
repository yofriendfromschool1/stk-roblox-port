--!strict
-- src/client/ClientArenaBall.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client-side 120 Hz prediction & server reconciliation for the soccer ball / hockey puck.
-- Prevents the local kart from visually overlapping/clipping through the puck before the next server snapshot.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaData = require(Shared.track.ArenaData)
local Flyable = require(Shared.sim.Flyable)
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

local function cloneV3(v: Vec3): Vec3
	return { x = v.x, y = v.y, z = v.z }
end

function ClientArenaBall.clear()
	ball = nil
	hasServerPose = false
	activeTrackId = ""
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
end

function ClientArenaBall.onServerBall(net: { number })
	local b = ball
	if b == nil or #net < 14 then
		return
	end
	local snap = ClientModeState.get()
	local a = if snap ~= nil then snap.arena else nil
	local inGoalPhase = a ~= nil and a.goalPhase == true
	local serverPos = { x = net[1], y = net[2], z = net[3] }
	local err = Math3D.len(Math3D.sub(serverPos, b.pos))

	if not hasServerPose or inGoalPhase or err > 1.5 then
		SoccerBall.apply(b, net)
		prevPos = cloneV3(b.pos)
		currPos = cloneV3(b.pos)
		prevRot = b.rot
		currRot = b.rot
		hasServerPose = true
		return
	end

	local posAlpha = 0.45
	local velAlpha = 0.55
	b.pos.x += (net[1] - b.pos.x) * posAlpha
	b.pos.y += (net[2] - b.pos.y) * posAlpha
	b.pos.z += (net[3] - b.pos.z) * posAlpha
	b.linVel.x += (net[4] - b.linVel.x) * velAlpha
	b.linVel.y += (net[5] - b.linVel.y) * velAlpha
	b.linVel.z += (net[6] - b.linVel.z) * velAlpha
	b.rot = { w = net[7], x = net[8], y = net[9], z = net[10] }
	b.angVel = { x = net[11], y = net[12], z = net[13] }
	b.hitter = if net[14] >= 0 then net[14] else nil
	currPos = cloneV3(b.pos)
	currRot = b.rot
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
	local snap = ClientModeState.get()
	local a = if snap ~= nil then snap.arena else nil
	local goalPhase = a ~= nil and a.goalPhase == true
	local shouldEnable = active and not goalPhase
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

function ClientArenaBall.getRenderPose(alpha: number): (Vec3?, Quat?)
	if ball == nil or activeTrackId == "" then
		return nil, nil
	end
	local t = math.clamp(alpha, 0, 1)
	local p = Math3D.vecLerp(prevPos, currPos, t)
	local r = Math3D.quatSlerp(prevRot, currRot, t)
	-- Sim frame -> Roblox world frame (Z mirrored)
	return { x = p.x, y = p.y, z = -p.z }, { w = r.w, x = -r.x, y = -r.y, z = r.z }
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
