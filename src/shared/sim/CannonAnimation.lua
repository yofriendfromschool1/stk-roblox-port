--!strict
-- src/shared/sim/CannonAnimation.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/cannon_animation.cpp:L50-L357, src/karts/abstract_kart_animation.cpp:L41-L155 (STK 1.5)
-- Pure kinematic cannon flight for a kart (or rubber ball). The animation owns the kart's pose from the
-- tick it is created until `remainingTicks` reaches 0; the kart's own physics is skipped meanwhile.
--
-- Divergence (docs/divergences.md): upstream stores the running rotation as a 32-bit compressed quaternion
-- (MiniGLM::compressQuaternion) and the created transform compressed; here both stay full double precision
-- so server, client prediction and replay stay bit-identical without the lossy round trip.

local CheckCannon = require("../race/CheckCannon")
local FixedStep = require("./FixedStep")
local Ipo = require("../track/Ipo")
local Math3D = require("./Math3D")
local TrackObjectTuning = require("../track/TrackObjectTuning")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

export type Anim = {
	cannon: CheckCannon.Cannon,
	isKart: boolean,
	createdPos: Vec3,
	createdRot: Quat,
	skidRot: number,
	width: number,
	-- Lateral position on the line in [-1, 1] (cannon_animation.cpp:L197); steering changes it.
	fraction: number,
	-- Running kart rotation (`m_current_rotation`).
	rot: Quat,
	-- Offset of the kart from the curve start, minus the lateral part (`m_delta`).
	delta: Vec3,
	deltaHeading: Quat,
	startLineLength: number,
	endLineLength: number,
	durationSec: number,
	totalTicks: number,
	-- Flyable only: radius used by the height decay (cannon_animation.cpp:L335-L339).
	radius: number,
}

local CannonAnimation = {}

local UP: Vec3 = { x = 0, y = 1, z = 0 }

local function flat(v: Vec3): Vec3
	return Math3D.normalize({ x = v.x, y = 0, z = v.z }, { x = 0, y = 0, z = 1 })
end

-- cannon_animation.cpp:L212-L238 initDeltaHeading
local function computeDeltaHeading(anim: Anim, skidRot: number)
	local d = Ipo.getDerivative(anim.cannon.ipo, 0)
	local tangent = Math3D.normalize(d, { x = 0, y = 0, z = 1 })
	local _, _, forward = Math3D.quatBasis(anim.createdRot)
	local arc = Math3D.quatShortestArc(flat(tangent), flat(forward))
	anim.deltaHeading = Math3D.quatMul(arc, Math3D.quatFromAxisAngle(UP, skidRot))
end

--- CannonAnimation::init (cannon_animation.cpp:L114-L209). `createdPos`/`createdRot` is the kart transform at
--- the trigger tick; `width` the kart width (flyable: its extent X); `radius` flyable extent Y.
function CannonAnimation.create(
	cannon: CheckCannon.Cannon,
	createdPos: Vec3,
	createdRot: Quat,
	width: number,
	skidRot: number,
	isKart: boolean,
	radius: number?
): Anim
	local ipo = cannon.ipo
	local durationSec = ipo.endTime
	local anim: Anim = {
		cannon = cannon,
		isKart = isKart,
		createdPos = { x = createdPos.x, y = createdPos.y, z = createdPos.z },
		createdRot = Math3D.quatNormalize(createdRot),
		skidRot = skidRot,
		width = width,
		fraction = 0,
		rot = Math3D.quatNormalize(createdRot),
		delta = { x = 0, y = 0, z = 0 },
		deltaHeading = Math3D.quatIdentity(),
		startLineLength = 0,
		endLineLength = 0,
		durationSec = durationSec,
		totalTicks = FixedStep.timeToTicks(durationSec),
		radius = radius or 0,
	}

	-- Make sure left/right are correct: a plane through the curve start, along the curve, and up.
	local p0 = Ipo.getVec3(ipo, 0)
	local p1 = Ipo.getVec3(ipo, TrackObjectTuning.cannon.START_PLANE_PROBE_T)
	local _, kartUp = Math3D.quatBasis(anim.createdRot)
	local p2 = Math3D.add(Math3D.scale(Math3D.add(p0, p1), 0.5), Math3D.normalize(kartUp, UP))
	local planeNormal = Math3D.cross(Math3D.sub(p1, p0), Math3D.sub(p2, p0))
	local startLeft, startRight = cannon.startLeft, cannon.startRight
	if Math3D.dot(planeNormal, Math3D.sub(startLeft, p0)) < 0 then
		startLeft, startRight = startRight, startLeft
	end

	-- Take half the kart width into account on each side (cannon_animation.cpp:L142-L155).
	local direction = Math3D.normalize(Math3D.sub(startRight, startLeft), { x = 1, y = 0, z = 0 })
	local adjLeft = Math3D.add(startLeft, Math3D.scale(direction, 0.5 * width))
	local adjRight = Math3D.sub(startRight, Math3D.scale(direction, 0.5 * width))
	anim.startLineLength = Math3D.len(Math3D.sub(adjLeft, adjRight))
	anim.endLineLength = Math3D.len(Math3D.sub(cannon.endLeft, cannon.endRight)) - width

	-- Offset from the curve start and fraction along the start line (cannon_animation.cpp:L176-L202).
	local curveStart = Ipo.getVec3(ipo, 0)
	local delta = Math3D.sub(anim.createdPos, curveStart)
	local v = Math3D.sub(adjLeft, adjRight)
	local l = Math3D.len(v)
	local vn = if l > 0 then Math3D.scale(v, 1 / l) else { x = 1, y = 0, z = 0 }
	local f = Math3D.dot(vn, Math3D.sub(adjLeft, anim.createdPos))
	if f <= 0 then
		f = 0
	elseif f >= l then
		f = 1
	else
		f = f / l
	end
	anim.fraction = 2.0 * f - 1.0
	local lateral = Math3D.scale(Math3D.sub(adjRight, adjLeft), 0.5 * anim.fraction)
	anim.delta = Math3D.sub(delta, lateral)
	computeDeltaHeading(anim, skidRot)
	return anim
end

--- Re-derives everything except the serialised fields (cannon_animation.cpp:L428-L436 restoreData).
function CannonAnimation.restore(
	cannon: CheckCannon.Cannon,
	createdPos: Vec3,
	createdRot: Quat,
	width: number,
	skidRot: number,
	fraction: number,
	rot: Quat,
	isKart: boolean,
	radius: number?,
	deltaY: number?
): Anim
	local anim = CannonAnimation.create(cannon, createdPos, createdRot, width, skidRot, isKart, radius)
	if isKart then
		anim.fraction = fraction
		anim.rot = Math3D.quatNormalize(rot)
	elseif deltaY ~= nil then
		anim.delta = { x = anim.delta.x, y = deltaY, z = anim.delta.z }
	end
	return anim
end

--- CannonAnimation::update (cannon_animation.cpp:L259-L357), one fixed tick. `remainingTicks` is
--- `endTicks - now` after this tick's advance (0 on the final tick, abstract_kart_animation.cpp:L128-L133).
--- `steer` is the raw control value in [-1, 1] (cannon_animation.cpp:L327-L329). Returns the new pose.
function CannonAnimation.step(anim: Anim, remainingTicks: number, steer: number, dt: number): (Vec3, Quat)
	local ipo = anim.cannon.ipo
	local timer = FixedStep.ticksToTime(remainingTicks)
	local cannonTimer = anim.durationSec - timer

	local tangent = Math3D.normalize(Ipo.getDerivative(ipo, cannonTimer), { x = 0, y = 0, z = 1 })
	local _, up, forward = Math3D.quatBasis(anim.rot)

	-- Heading only (pitch is deliberately not followed, cannon_animation.cpp:L280-L283).
	local heading = Math3D.quatShortestArc(flat(forward), flat(tangent))

	-- Slowly align to the up vector: 5 % toward world up per tick (cannon_animation.cpp:L289-L295).
	local upN = Math3D.normalize(up, UP)
	local blend = TrackObjectTuning.cannon.UP_BLEND
	local targetUp = Math3D.normalize(Math3D.add(Math3D.scale(UP, blend), Math3D.scale(upN, 1 - blend)), UP)
	local qUp = Math3D.quatShortestArc(upN, targetUp)

	-- The timer counts backwards, so f goes 1 -> 0 (cannon_animation.cpp:L307).
	local f = timer / math.max(anim.durationSec, 1e-9)
	local currentWidth = anim.startLineLength * f + anim.endLineLength * (1.0 - f)

	local allHeading: Quat
	if anim.isKart then
		local currentDelta = Math3D.quatSlerp(Math3D.quatIdentity(), anim.deltaHeading, f)
		allHeading = Math3D.quatMul(Math3D.quatMul(anim.rot, currentDelta), heading)
		anim.rot = Math3D.quatNormalize(Math3D.quatMul(qUp, allHeading))
		anim.fraction = math.clamp(anim.fraction + steer * dt * TrackObjectTuning.cannon.STEER_FRACTION_RATE, -1.0, 1.0)
	else
		-- Rubber ball: height above ground decays toward its radius (cannon_animation.cpp:L333-L340).
		local height = (anim.delta.y - anim.radius) * TrackObjectTuning.cannon.BALL_HEIGHT_DECAY + anim.radius
		anim.delta = { x = anim.delta.x, y = height, z = anim.delta.z }
		allHeading = Math3D.quatIdentity()
	end

	-- Sideways = gravity x tangent, deliberately not normalised (cannon_animation.cpp:L344).
	local sideways = Math3D.cross(UP, tangent)
	local curveXyz = Ipo.getVec3(ipo, cannonTimer)
	local rotatedDelta = Math3D.add(
		Math3D.scale(sideways, 0.5 * anim.fraction * currentWidth),
		Math3D.quatRotateVec(allHeading, anim.delta)
	)
	return Math3D.add(curveXyz, rotatedDelta), anim.rot
end

--- ~CannonAnimation (cannon_animation.cpp:L243-L247): leave at engine max speed along the kart's forward axis.
function CannonAnimation.exitVelocity(rot: Quat, engineMaxSpeed: number): Vec3
	return Math3D.quatRotateVec(rot, { x = 0, y = 0, z = engineMaxSpeed })
end

return CannonAnimation
