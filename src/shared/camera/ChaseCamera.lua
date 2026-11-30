--!strict
-- src/shared/camera/ChaseCamera.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/camera/camera_normal.cpp:L98-L146, L224-L241, L344-L349,
-- src/graphics/camera/camera.cpp:L139-L141, L200-L204 (STK 1.5)
-- Per-render-frame chase camera: speed-proportional pull-back, skid_angle/2 offset, yaw-only
-- horizontal basis, comfort-filtered vertical scalar and CM_REVERSE look-back.
-- Pure Luau (zero Roblox API) so frame pacing can be tested headlessly.
-- Positions are in Roblox space (studs); camera offsets are kept in STK metres.

local Math3D = require("../sim/Math3D")
local Units = require("../Units")
local CameraComfort = require("./CameraComfort")

export type Vec3 = Math3D.Vec3

export type Config = {
	distanceBase: number,
	distanceSpeedFactor: number,
	minRatio: number,
	minDistance: number,
	heightBase: number,
	heightSpeedDivisor: number,
	lookTargetY: number,
	smoothPosition: number,
	smoothRotation: number,
	backwardDistance: number,
	backwardUpAngleDeg: number,
	backwardAboveKart: number,
	reverseReturnBack: number,
	reverseReturnUp: number,
}

export type State = {
	smoothedYaw: number?,
	offsetX: number,
	offsetY: number,
	offsetZ: number,
	wasLookingBack: boolean,
	comfort: CameraComfort.CameraComfortState,
	velY: number,
}

export type Input = {
	kartPos: Vec3, -- interpolated physical render position, studs
	kartLook: Vec3, -- interpolated physical forward unit vector
	speedMps: number, -- must be interpolated with the same alpha as kartPos
	maxSpeedMps: number,
	skidYaw: number, -- interpolated visual skid yaw
	lookBack: boolean,
	distanceScale: number,
	heightOffset: number,
	partnerPos: Vec3?, -- LOCAL_2P second kart, studs
}

export type Output = {
	camPos: Vec3,
	lookTarget: Vec3,
	lookY: number?, -- nil while looking back
}

-- STK-side render comfort constants carried over from the original client implementation.
local LOOK_LEAD_METERS = 2.0
local PARTNER_PULL_PER_STUD = 0.75
local PARTNER_MAX_PULL_STUDS = 32.0
local PARTNER_PULL_UP_RATIO = 0.35
local MIN_HEIGHT_ABOVE_KART_STUDS = 0.5

local ChaseCamera = {}

function ChaseCamera.createState(cfg: Config): State
	return {
		smoothedYaw = nil,
		offsetX = 0.0,
		offsetY = cfg.heightBase,
		offsetZ = -cfg.distanceBase * math.sqrt(cfg.smoothPosition),
		wasLookingBack = false,
		comfort = CameraComfort.createState(),
		velY = 0.0,
	}
end

-- Drop yaw and vertical follow history (session start / teleport). Offsets are retained.
function ChaseCamera.resetFollow(state: State): ()
	state.smoothedYaw = nil
	state.comfort = CameraComfort.createState()
end

function ChaseCamera.step(
	state: State,
	input: Input,
	dt: number,
	cfg: Config,
	comfortCfg: CameraComfort.CameraComfortConfig
): Output
	local kartPos = input.kartPos
	local kartLook = input.kartLook

	local ratio = math.max(input.speedMps / input.maxSpeedMps, cfg.minRatio)
	local wantedBack = math.max(
		(cfg.distanceBase + cfg.distanceSpeedFactor * ratio) * math.sqrt(cfg.smoothPosition),
		cfg.minDistance
	) * input.distanceScale
	local wantedUp = (cfg.heightBase + ratio / cfg.heightSpeedDivisor) + input.heightOffset

	local skidAngle = math.asin(math.clamp(input.skidYaw, -1.0, 1.0))
	local camDist = -wantedBack
	local wantedOffsetX = camDist * math.sin(skidAngle * 0.5)
	local wantedOffsetY = wantedUp
	local wantedOffsetZ = camDist * math.cos(skidAngle * 0.5)

	local posLerp = 1.0 - math.exp(-dt / math.max(1e-4, cfg.smoothPosition))
	local rotLerp = 1.0 - math.exp(-dt / math.max(1e-4, cfg.smoothRotation))
	state.offsetX += (wantedOffsetX - state.offsetX) * posLerp
	state.offsetY += (wantedOffsetY - state.offsetY) * posLerp
	state.offsetZ += (wantedOffsetZ - state.offsetZ) * posLerp

	local targetYaw: number
	if math.sqrt(kartLook.x * kartLook.x + kartLook.z * kartLook.z) > 1e-4 then
		targetYaw = math.atan2(-kartLook.x, -kartLook.z)
	else
		targetYaw = state.smoothedYaw or 0.0
	end
	local yaw: number
	local previousYaw = state.smoothedYaw
	if previousYaw == nil then
		yaw = targetYaw
	else
		local dYaw = ((targetYaw - previousYaw + math.pi) % (2.0 * math.pi)) - math.pi
		yaw = previousYaw + dYaw * rotLerp
	end
	state.smoothedYaw = yaw

	if input.lookBack then
		-- CM_REVERSE snaps immediately (smoothing = false, camera_normal.cpp:L226-L230)
		-- while background normal state keeps advancing above (L344-L349).
		local backDistStuds = Units.metersToStuds(cfg.backwardDistance)
		local aboveStuds = Units.metersToStuds(cfg.backwardAboveKart)
		local upTanStuds = backDistStuds * math.tan(math.rad(cfg.backwardUpAngleDeg))
		state.velY = 0.0
		state.wasLookingBack = true
		return {
			camPos = {
				x = kartPos.x - math.sin(targetYaw) * backDistStuds,
				y = kartPos.y + aboveStuds + upTanStuds,
				z = kartPos.z - math.cos(targetYaw) * backDistStuds,
			},
			lookTarget = { x = kartPos.x, y = kartPos.y + aboveStuds, z = kartPos.z },
			lookY = nil,
		}
	end

	local lookLeadY = kartLook.y * Units.metersToStuds(LOOK_LEAD_METERS)
	local rawLookY = kartPos.y + Units.metersToStuds(cfg.lookTargetY) + lookLeadY
	if state.wasLookingBack then
		-- CM_REVERSE -> CM_NORMAL snaps behind kart instead of sweeping through chassis (camera.cpp:L200-L204)
		state.smoothedYaw = targetYaw
		yaw = targetYaw
		CameraComfort.reset(state.comfort, kartPos.y, rawLookY)
		state.offsetX = 0.0
		state.offsetY = cfg.reverseReturnUp
		state.offsetZ = -cfg.reverseReturnBack
		state.wasLookingBack = false
	end

	local smoothCamY, smoothLookY, camVelY = CameraComfort.step(state.comfort, kartPos.y, rawLookY, dt, comfortCfg)
	state.velY = camVelY

	-- Yaw-only horizontal basis (same convention as CFrame.fromOrientation(0, yaw, 0)).
	local rightX, rightZ = math.cos(yaw), -math.sin(yaw)
	local lookX, lookZ = -math.sin(yaw), -math.cos(yaw)
	local sideStuds = Units.metersToStuds(state.offsetX)
	local upStuds = Units.metersToStuds(state.offsetY)
	local forwardStuds = Units.metersToStuds(state.offsetZ)

	local anchorX, anchorZ = kartPos.x, kartPos.z
	local extraPull = 0.0
	local partner = input.partnerPos
	if partner ~= nil then
		anchorX = (kartPos.x + partner.x) * 0.5
		anchorZ = (kartPos.z + partner.z) * 0.5
		local separation = Math3D.len(Math3D.sub(kartPos, partner))
		extraPull = math.clamp(separation * PARTNER_PULL_PER_STUD, 0, PARTNER_MAX_PULL_STUDS)
	end

	local camY = smoothCamY + upStuds + extraPull * PARTNER_PULL_UP_RATIO
	if partner == nil then
		camY = math.max(camY, kartPos.y + MIN_HEIGHT_ABOVE_KART_STUDS)
	end

	return {
		camPos = {
			x = anchorX + rightX * sideStuds + lookX * (forwardStuds - extraPull),
			y = camY,
			z = anchorZ + rightZ * sideStuds + lookZ * (forwardStuds - extraPull),
		},
		lookTarget = { x = anchorX, y = smoothLookY, z = anchorZ },
		lookY = smoothLookY,
	}
end

return table.freeze(ChaseCamera)
