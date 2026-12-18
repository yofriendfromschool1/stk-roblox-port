--!strict
-- src/shared/kart/KartVisualMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_model.cpp:L142-L145, L1267-L1301,
-- src/items/attachment.cpp:L654-L668 (STK 1.5)
-- Pure-Luau visual wheel spin, steering angle, suspension displacement,
-- and expiring bubblegum-shield flash helpers.

local FixedStep = require("../sim/FixedStep")
local Math3D = require("../sim/Math3D")
local ItemTuning = require("../ItemTuning")

local KartVisualMath = {}

-- The drift hop is graphical only (physical-jump-time 0, data/kart_characteristics.xml:L174) and STK adds it along the
-- kart's own up axis (kart.cpp:L3362-L3365), so on a ceiling or wall it hops away from the road. STK frame, metres.
function KartVisualMath.hopOffset(rot: Math3D.Quat, hopHeight: number): Math3D.Vec3
	local _, up, _ = Math3D.quatBasis(rot)
	return { x = up.x * hopHeight, y = up.y * hopHeight, z = up.z * hopHeight }
end

-- Equilibrium flat-road suspension length: rest (0.30) - g / (4 * stiffness) = 0.291244 m
KartVisualMath.DEFAULT_REST_SUSPENSION_M = 0.2912
KartVisualMath.MIN_VISUAL_SUSPENSION_M = -0.07 -- src/karts/kart_model.cpp:L142
KartVisualMath.MAX_VISUAL_SUSPENSION_M = 0.20 -- src/karts/kart_model.cpp:L143
KartVisualMath.MAX_VISUAL_STEER_RAD = math.rad(30)

local TWO_PI = 2 * math.pi

-- Advance wheel roll rotation in radians wrapped to [0, 2*pi) (kart_model.cpp:L1293-L1295).
function KartVisualMath.advanceWheelSpin(prevRad: number, speedMps: number, dt: number, radiusMeters: number): number
	if radiusMeters <= 1e-4 or dt <= 0 then
		return prevRad % TWO_PI
	end
	local delta = (speedMps * dt) / radiusMeters
	return (prevRad + delta) % TWO_PI
end

-- Map normalized STK steer [-1, +1] (-1 = left, +1 = right) to front wheel yaw radians.
function KartVisualMath.computeSteerWheelAngleRad(steer: number): number
	return math.clamp(steer, -1.0, 1.0) * KartVisualMath.MAX_VISUAL_STEER_RAD
end

local WHEEL_SLOT_BY_NAME: { [string]: number } = {
	WheelFrontLeft = 1,
	WheelFrontRight = 2,
	WheelRearLeft = 3,
	WheelRearRight = 4,
}

-- Slot of an extra wheel chunk ("WheelRearLeft_p2" -> 3) from tools/stk2rbx/kart_emit.py's triangle-cap split;
-- nil for every other part name, including the slot part itself. Engine limit, no STK source.
function KartVisualMath.extraWheelChunkSlot(partName: string): number?
	local base = string.match(partName, "^(%a+)_p%d+$")
	return if base ~= nil then WHEEL_SLOT_BY_NAME[base] else nil
end

-- Compute vertical visual offset for wheel i relative to rest suspension (kart_model.cpp:L1286-L1288).
function KartVisualMath.computeWheelSuspensionOffsetY(
	suspensionLength: number,
	restSuspension: number?,
	minSusp: number?,
	maxSusp: number?
): number
	local rest = restSuspension or KartVisualMath.DEFAULT_REST_SUSPENSION_M
	local lo = minSusp or KartVisualMath.MIN_VISUAL_SUSPENSION_M
	local hi = maxSusp or KartVisualMath.MAX_VISUAL_SUSPENSION_M
	return math.clamp(rest - suspensionLength, lo, hi)
end

-- Shift kart-origin Y=0 (wheel bottom plane) so tires sit on road Y=0 at rest suspension.
function KartVisualMath.computeBodyGroundOffsetY(restSuspension: number?): number
	local rest = restSuspension or KartVisualMath.DEFAULT_REST_SUSPENSION_M
	return -rest
end

-- Expiring bubblegum shield flash visibility (src/items/attachment.cpp:L654-L668).
function KartVisualMath.isBubblegumShieldVisible(attachmentTicksLeft: number): boolean
	if attachmentTicksLeft <= 0 then
		return false
	end
	local bg = ItemTuning.bubblegum
	local slowFlashes = FixedStep.timeToTicks(bg.SHIELD_SLOW_FLASH_THRESHOLD_SEC)
	if attachmentTicksLeft >= slowFlashes then
		return true
	end
	local fastFlashes = FixedStep.timeToTicks(bg.SHIELD_FAST_FLASH_THRESHOLD_SEC)
	local periodSec = if attachmentTicksLeft < fastFlashes
		then bg.SHIELD_FAST_FLASH_PERIOD_SEC
		else bg.SHIELD_SLOW_FLASH_PERIOD_SEC
	local ticksPerFlash = math.max(1, FixedStep.timeToTicks(periodSec))
	local division = attachmentTicksLeft // ticksPerFlash
	return (division % 2) == 0
end

export type BombArrowState = {
	timeLeftSec: number,
	angleDeg: number,
	urgentFlash: boolean,
}

-- Ported from src/items/attachment.cpp:L684-L692 (60-step counterclockwise dial down to 0 at detonation)
function KartVisualMath.computeBombArrowState(ticksLeft: number): BombArrowState
	local clampedTicks = math.max(0, ticksLeft)
	local timeLeftSec = FixedStep.ticksToTime(clampedTicks)
	local frac60 = math.clamp(timeLeftSec, 0.0, 60.0)
	local angleDeg = -(frac60 * 6.0)
	local urgentFlash = timeLeftSec <= 3.0 and (math.floor(clampedTicks / 12) % 2 == 0)
	return {
		timeLeftSec = timeLeftSec,
		angleDeg = angleDeg,
		urgentFlash = urgentFlash,
	}
end

-- Exact STK 1.5 bomb.spm Hand bone keyframes at frames [0, 15, 30, 45, 60] (attachment.cpp:L684-L692).
-- Frame advances 0 -> 60 as time_left counts down 60 s -> 0 s: frame = 60 - clamp(timeLeftSec, 0, 60).
local BOMB_HAND_KEYFRAMES: { { frame: number, q: Math3D.Quat } } = {
	{ frame = 0, q = { w = 0.79335, x = -0.60876, y = 0.0, z = 0.0 } },
	{ frame = 15, q = { w = 0.56099, x = -0.43046, y = -0.56099, z = 0.43046 } },
	{ frame = 30, q = { w = 0.0, x = 0.0, y = -0.79335, z = 0.60876 } },
	{ frame = 45, q = { w = 0.56099, x = -0.43046, y = 0.56099, z = -0.43046 } },
	{ frame = 60, q = { w = 0.79335, x = -0.60876, y = 0.0, z = 0.0 } },
}

KartVisualMath.BOMB_HAND_PIVOT_STK = { x = 0.0, y = 0.46325, z = -1.1002 }

function KartVisualMath.computeBombHandQuatStk(ticksLeft: number): Math3D.Quat
	local timeLeftSec = FixedStep.ticksToTime(math.max(0, ticksLeft))
	local frame = math.clamp(60.0 - math.clamp(timeLeftSec, 0.0, 60.0), 0.0, 60.0)
	for i = 1, #BOMB_HAND_KEYFRAMES - 1 do
		local a = BOMB_HAND_KEYFRAMES[i]
		local b = BOMB_HAND_KEYFRAMES[i + 1]
		if frame <= b.frame or i == #BOMB_HAND_KEYFRAMES - 1 then
			local span = math.max(1e-6, b.frame - a.frame)
			local t = math.clamp((frame - a.frame) / span, 0.0, 1.0)
			return Math3D.quatSlerp(a.q, b.q, t)
		end
	end
	return BOMB_HAND_KEYFRAMES[1].q
end

KartVisualMath.SQUASH_SCALE_Y = 0.5 -- src/karts/kart.cpp:L1890

-- Compresses a subpart vertically toward the kart's ground/wheel contact plane (Y = 0) without shearing
-- rotated subparts (e.g. pidgin, pepper). Each local size axis scales by sqrt(1 - (1 - s^2) * axisY^2),
-- clamped to Roblox's 0.05-stud minimum part size.
function KartVisualMath.computeSquashedSubpart(
	posX: number,
	posY: number,
	posZ: number,
	rightY: number,
	upY: number,
	lookY: number,
	sizeX: number,
	sizeY: number,
	sizeZ: number,
	squashScaleY: number
): (number, number, number, number, number, number)
	if squashScaleY >= 0.9999 then
		return posX, posY, posZ, sizeX, sizeY, sizeZ
	end
	local s2 = squashScaleY * squashScaleY
	local k = 1.0 - s2
	local sx = math.max(0.05, sizeX * math.sqrt(math.max(0.0, 1.0 - k * rightY * rightY)))
	local sy = math.max(0.05, sizeY * math.sqrt(math.max(0.0, 1.0 - k * upY * upY)))
	local sz = math.max(0.05, sizeZ * math.sqrt(math.max(0.0, 1.0 - k * lookY * lookY)))
	return posX, posY * squashScaleY, posZ, sx, sy, sz
end

return table.freeze(KartVisualMath)
