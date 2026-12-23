--!strict
-- src/shared/camera/CameraNormal.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/camera/camera_normal.cpp:L77-L452 and
-- src/graphics/camera/camera.cpp:L254-L285 (STK 1.5)
-- State is kept in STK space (metres, +Z forward). step() returns Roblox space (studs) through the
-- reflection S = diag(1, 1, -1), so STK +Z forward is Roblox -Z. Pure Luau (zero Roblox API).
--
-- Smoothing: STK moves its state by dt / T each frame and places the camera from the previous
-- frame's state, which trails a steadily moving target by exactly T seconds at any frame rate.
-- Here the state moves by 1 - exp(-dt / T) towards the midpoint of this frame's and the last
-- frame's input and is used immediately, which keeps that T second trail at 60 and 540 FPS alike.

local Math3D = require("../sim/Math3D")
local Units = require("../Units")

export type Vec3 = Math3D.Vec3
export type Quat = Math3D.Quat

export type Preset = {
	distance: number,
	forwardUpAngleDeg: number,
	smoothPosition: number,
	smoothRotation: number,
	backwardDistance: number,
	backwardUpAngleDeg: number,
	fovDeg: number,
}

export type Config = {
	distanceBase: number,
	distanceSpeedFactor: number,
	minRatio: number,
	minDistanceFactor: number,
	heightBase: number,
	heightSpeedDivisor: number,
	moveTargetHeight: number,
	aboveKart: number,
	restartBack: number,
	restartUp: number,
	initialOffsetUp: number,
	initialOffsetBack: number,
	initialTargetAhead: number,
	upBlendPerFrame: number,
	upBlendReferenceFps: number,
	followSkid: boolean,
	guardMinNormalY: number,
	guardClearance: number,
	guardMinFraction: number,
	guardReleaseTau: number,
}

export type RayHit = {
	distance: number,
	normal: Vec3,
}

export type State = {
	started: boolean,
	kartRot: Quat, -- m_kart_rotation
	offset: Vec3, -- m_camera_offset, kart-local metres
	prevKartRot: Quat, -- last frame's input rotation
	prevWanted: Vec3?, -- last frame's wanted offset
	position: Vec3, -- camera scene node position, STK world
	target: Vec3,
	up: Vec3,
	guardFraction: number,
}

export type Input = {
	kartPos: Vec3, -- smoothed (drawn) kart position, STK metres
	kartRot: Quat, -- smoothed (drawn) kart rotation, STK
	speedMps: number, -- signed forward speed
	engineMaxSpeed: number, -- without zipper or nitro bonus (camera_normal.cpp:L95)
	visualSkidRotation: number, -- radians, STK sign
	lookBack: boolean, -- CM_REVERSE
	ended: boolean?, -- CM_TYPE_END, EC_AHEAD_OF_KART (camera_end.cpp:L154-L163): the kart seen from the front
	exploding: boolean, -- ExplosionAnimation active
	-- Track-only raycast in STK space for the slope guard; omit to disable it.
	raycast: ((origin: Vec3, dir: Vec3, length: number) -> RayHit?)?,
}

export type Output = {
	position: Vec3, -- Roblox studs
	target: Vec3, -- Roblox studs
	up: Vec3, -- Roblox unit vector
}

-- LOCAL_2P shared framing (docs/divergences.md), applied after the STK camera.
local PARTNER_PULL_PER_STUD = 0.75
local PARTNER_MAX_PULL_STUDS = 32.0
local PARTNER_PULL_UP_RATIO = 0.35

local UP: Vec3 = { x = 0.0, y = 1.0, z = 0.0 }

local CameraNormal = {}

function CameraNormal.createState(): State
	return {
		started = false,
		kartRot = Math3D.quatIdentity(),
		offset = { x = 0, y = 0, z = 0 },
		prevKartRot = Math3D.quatIdentity(),
		prevWanted = nil,
		position = { x = 0, y = 0, z = 0 },
		target = { x = 0, y = 0, z = 1 },
		up = { x = 0, y = 1, z = 0 },
		guardFraction = 1.0,
	}
end

-- The next step() restarts the camera at the pose it is given (race start / track change).
function CameraNormal.reset(state: State): ()
	state.started = false
end

local function toWorld(pos: Vec3, rot: Quat, localOffset: Vec3): Vec3
	return Math3D.add(pos, Math3D.quatRotateVec(rot, localOffset))
end

-- camera_normal.cpp:L167-L182 and camera.cpp:L267-L284
function CameraNormal.restart(state: State, kartPos: Vec3, kartRot: Quat, cfg: Config, preset: Preset): ()
	local offsetZ = -cfg.restartBack * math.sqrt(preset.smoothPosition)
	local offsetY = -offsetZ * math.tan(math.rad(preset.forwardUpAngleDeg))
	state.started = true
	state.kartRot = kartRot
	state.prevKartRot = kartRot
	state.prevWanted = nil
	state.offset = { x = 0, y = offsetY + cfg.restartUp, z = offsetZ }
	state.position = toWorld(kartPos, kartRot, { x = 0, y = cfg.initialOffsetUp, z = -cfg.initialOffsetBack })
	state.target = toWorld(kartPos, kartRot, { x = 0, y = 0, z = cfg.initialTargetAhead })
	state.up = Math3D.quatRotateVec(kartRot, UP)
	state.guardFraction = 1.0
end

-- Frame-rate independent blend factor for a time constant in seconds; 0 s follows immediately.
function CameraNormal.smoothingAlpha(dt: number, tau: number): number
	if tau <= 0.0 then
		return 1.0
	end
	return 1.0 - math.exp(-math.max(0.0, dt) / tau)
end

-- Time constant equal to STK's per-frame up vector blend at its reference frame rate.
function CameraNormal.upBlendTau(cfg: Config): number
	return -(1.0 / cfg.upBlendReferenceFps) / math.log(1.0 - cfg.upBlendPerFrame)
end

-- camera_normal.cpp:L98-L119: kart-local offset the follow camera moves towards.
function CameraNormal.wantedOffset(
	speedMps: number,
	engineMaxSpeed: number,
	visualSkidRotation: number,
	cfg: Config,
	preset: Preset
): Vec3
	local skidAngle = math.asin(math.clamp(visualSkidRotation, -1.0, 1.0))
	local ratio = math.max(speedMps / engineMaxSpeed, cfg.minRatio)
	local distance = -preset.distance
	local cameraDistance = (-cfg.distanceBase - cfg.distanceSpeedFactor * ratio) * math.sqrt(preset.smoothPosition)
	local minDistance = distance * cfg.minDistanceFactor
	if cameraDistance > minDistance then
		cameraDistance = minDistance -- don't get too close to the kart
	end
	local camAngle = math.rad(preset.forwardUpAngleDeg)
	local tanUp = if camAngle > 0 then math.tan(camAngle) * distance else 0.0
	return {
		x = cameraDistance * math.sin(skidAngle / 2),
		y = (cfg.heightBase + ratio / cfg.heightSpeedDivisor) - tanUp,
		z = cameraDistance * math.cos(skidAngle / 2),
	}
end

-- camera_normal.cpp:L121-L158. With apply = false only the smoothing state advances.
local function moveCamera(
	state: State,
	input: Input,
	wanted: Vec3,
	dt: number,
	cfg: Config,
	preset: Preset,
	apply: boolean
)
	local rotInput = if preset.smoothRotation > 0
		then Math3D.quatSlerp(state.prevKartRot, input.kartRot, 0.5)
		else input.kartRot
	state.kartRot = Math3D.quatNormalize(
		Math3D.quatSlerp(state.kartRot, rotInput, CameraNormal.smoothingAlpha(dt, preset.smoothRotation))
	)
	local previousWanted = state.prevWanted
	local wantedInput = if preset.smoothPosition > 0 and previousWanted ~= nil
		then Math3D.vecLerp(previousWanted, wanted, 0.5)
		else wanted
	state.offset = Math3D.vecLerp(state.offset, wantedInput, CameraNormal.smoothingAlpha(dt, preset.smoothPosition))

	if apply then
		state.position = toWorld(input.kartPos, state.kartRot, state.offset)
		state.target = toWorld(input.kartPos, state.kartRot, { x = 0, y = cfg.moveTargetHeight, z = 0 })
	end
end

-- camera_normal.cpp:L361-L443. Places the camera only when not smoothing; always eases the up vector.
local function positionCamera(state: State, input: Input, dt: number, cfg: Config, preset: Preset, smoothing: boolean)
	if not smoothing then
		local ahead = input.lookBack or input.ended == true
		local distance = if input.ended == true
			then 2.0 * preset.distance
			elseif input.lookBack then preset.backwardDistance
			else -preset.distance
		local camAngle = math.rad(if ahead then preset.backwardUpAngleDeg else preset.forwardUpAngleDeg)
		local relative = {
			x = 0,
			y = math.abs(distance) * math.tan(camAngle) + cfg.aboveKart,
			z = distance,
		}
		local basis = input.kartRot
		if cfg.followSkid and input.visualSkidRotation ~= 0 then
			basis = Math3D.quatMul(basis, Math3D.quatFromAxisAngle(UP, input.visualSkidRotation))
		end
		state.position = toWorld(input.kartPos, basis, relative)
		state.target = toWorld(input.kartPos, input.kartRot, { x = 0, y = cfg.aboveKart, z = 0 })
	end

	local kartUp = Math3D.quatRotateVec(input.kartRot, UP)
	state.up = Math3D.vecLerp(state.up, kartUp, CameraNormal.smoothingAlpha(dt, CameraNormal.upBlendTau(cfg)))
end

-- OpenKart slope guard (docs/divergences.md): pull the camera towards its aim point while ground
-- lies between them. Pulls in at once, eases back out. STK state is left untouched.
local function guardPosition(state: State, input: Input, dt: number, cfg: Config): Vec3
	local raycast = input.raycast
	local delta = Math3D.sub(state.position, state.target)
	local length = Math3D.len(delta)
	if raycast == nil or length < 1e-6 then
		return state.position
	end
	local fraction = 1.0
	local hit = raycast(state.target, Math3D.scale(delta, 1.0 / length), length + cfg.guardClearance)
	if hit ~= nil and hit.normal.y >= cfg.guardMinNormalY then
		fraction = math.clamp((hit.distance - cfg.guardClearance) / length, cfg.guardMinFraction, 1.0)
	end
	if fraction < state.guardFraction then
		state.guardFraction = fraction
	else
		state.guardFraction += (fraction - state.guardFraction) * CameraNormal.smoothingAlpha(dt, cfg.guardReleaseTau)
	end
	return Math3D.add(state.target, Math3D.scale(delta, state.guardFraction))
end

function CameraNormal.pointToRoblox(p: Vec3): Vec3
	return {
		x = Units.metersToStuds(p.x),
		y = Units.metersToStuds(p.y),
		z = Units.metersToStuds(-p.z),
	}
end

-- camera_normal.cpp:L303-L350, once per rendered frame.
function CameraNormal.step(state: State, input: Input, dt: number, cfg: Config, preset: Preset): Output
	if not state.started then
		CameraNormal.restart(state, input.kartPos, input.kartRot, cfg, preset)
	end
	local wanted =
		CameraNormal.wantedOffset(input.speedMps, input.engineMaxSpeed, input.visualSkidRotation, cfg, preset)
	local smoothing = not input.lookBack
		and input.ended ~= true
		and (preset.smoothPosition ~= 0 or preset.smoothRotation ~= 0)

	if input.exploding then
		-- The camera stops where it is and keeps aiming at the kart (L316-L332).
		state.target = Math3D.add(input.kartPos, { x = 0, y = cfg.aboveKart, z = 0 })
	else
		if smoothing then
			moveCamera(state, input, wanted, dt, cfg, preset, true)
		end
		positionCamera(state, input, dt, cfg, preset, smoothing)
	end
	if not smoothing then
		-- The follow state keeps advancing behind the reverse and unsmoothed cameras (L344-L349).
		moveCamera(state, input, wanted, dt, cfg, preset, false)
	end
	state.prevKartRot = input.kartRot
	state.prevWanted = wanted

	local position = guardPosition(state, input, dt, cfg)
	local up = Math3D.normalize(state.up, UP)
	return {
		position = CameraNormal.pointToRoblox(position),
		target = CameraNormal.pointToRoblox(state.target),
		up = { x = up.x, y = up.y, z = -up.z },
	}
end

-- LOCAL_2P: centre between both karts and pull back with their separation (studs).
function CameraNormal.applyPartnerFraming(output: Output, kartPos: Vec3, partnerPos: Vec3): Output
	local shift = { x = (partnerPos.x - kartPos.x) * 0.5, y = 0, z = (partnerPos.z - kartPos.z) * 0.5 }
	local pull =
		math.clamp(Math3D.len(Math3D.sub(kartPos, partnerPos)) * PARTNER_PULL_PER_STUD, 0, PARTNER_MAX_PULL_STUDS)
	local view = Math3D.sub(output.target, output.position)
	local forward = Math3D.normalize({ x = view.x, y = 0, z = view.z }, { x = 0, y = 0, z = -1 })
	local position = Math3D.add(Math3D.add(output.position, shift), Math3D.scale(forward, -pull))
	position.y += pull * PARTNER_PULL_UP_RATIO
	return {
		position = position,
		target = Math3D.add(output.target, shift),
		up = output.up,
	}
end

return table.freeze(CameraNormal)
