--!strict
-- src/shared/net/CorrectionSpring.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Critically damped residual error spring that hides the local kart's server corrections while
-- keeping both the drawn position and the drawn velocity continuous. OpenKart replacement for STK's
-- src/network/smooth_network_body.cpp, whose velocity steps at its stage boundaries read as judder
-- at high frame rates (docs/divergences.md, docs/decisions.md section 13). Netcode presentation
-- constants, no STK equivalent. Pure Luau (zero Roblox API).

local Math3D = require("../sim/Math3D")

export type Vec3 = Math3D.Vec3
export type Quat = Math3D.Quat

export type State = {
	omega: number, -- spring natural frequency, rad/s
	snapThresholdMeters: number,
	maxVelocityCarry: number, -- m/s
	errPos: Vec3,
	errVel: Vec3,
	errRot: Vec3, -- rotation vector, radians
	errAngVel: Vec3,
}

local CorrectionSpring = {}

-- An error is down to 10% after about 0.13 s; a 2 m error moves at most 0.37 m per 60 FPS frame.
CorrectionSpring.DEFAULT_OMEGA = 30.0
-- Moderate corrections at high ping glide; only teleports (rescue, goal reset) jump.
CorrectionSpring.DEFAULT_SNAP_THRESHOLD_METERS = 8.0
-- Largest physics velocity change hidden by one correction, so a mispredicted wall hit
-- cannot carry the drawn kart far past it.
CorrectionSpring.DEFAULT_MAX_VELOCITY_CARRY = 8.0

local REST_VALUE = 1e-5

function CorrectionSpring.new(omega: number?, snapThresholdMeters: number?, maxVelocityCarry: number?): State
	return {
		omega = omega or CorrectionSpring.DEFAULT_OMEGA,
		snapThresholdMeters = snapThresholdMeters or CorrectionSpring.DEFAULT_SNAP_THRESHOLD_METERS,
		maxVelocityCarry = maxVelocityCarry or CorrectionSpring.DEFAULT_MAX_VELOCITY_CARRY,
		errPos = { x = 0, y = 0, z = 0 },
		errVel = { x = 0, y = 0, z = 0 },
		errRot = { x = 0, y = 0, z = 0 },
		errAngVel = { x = 0, y = 0, z = 0 },
	}
end

function CorrectionSpring.reset(state: State): ()
	state.errPos = { x = 0, y = 0, z = 0 }
	state.errVel = { x = 0, y = 0, z = 0 }
	state.errRot = { x = 0, y = 0, z = 0 }
	state.errAngVel = { x = 0, y = 0, z = 0 }
end

local function toRotationVector(q: Quat): Vec3
	local sign = if q.w < 0 then -1.0 else 1.0
	local x, y, z = q.x * sign, q.y * sign, q.z * sign
	local sinHalf = math.sqrt(x * x + y * y + z * z)
	if sinHalf < 1e-9 then
		return { x = 2 * x, y = 2 * y, z = 2 * z }
	end
	local scale = 2.0 * math.atan2(sinHalf, q.w * sign) / sinHalf
	return { x = x * scale, y = y * scale, z = z * scale }
end

local function fromRotationVector(r: Vec3): Quat
	local angle = Math3D.len(r)
	if angle < 1e-9 then
		return Math3D.quatIdentity()
	end
	return Math3D.quatFromAxisAngle(r, angle)
end

function CorrectionSpring.apply(state: State, pos: Vec3, rot: Quat): (Vec3, Quat)
	return Math3D.add(pos, state.errPos), Math3D.quatNormalize(Math3D.quatMul(fromRotationVector(state.errRot), rot))
end

-- Call when a snapshot replaces the predicted pose: drawnBefore is what apply() gave for the old
-- prediction, newPos / newRot the corrected prediction at the same render time, and the velocities
-- are the physics velocities before and after. Returns true when the error was too large and snapped.
function CorrectionSpring.recordCorrection(
	state: State,
	drawnBeforePos: Vec3,
	drawnBeforeRot: Quat,
	newPos: Vec3,
	newRot: Quat,
	velocityBefore: Vec3,
	velocityAfter: Vec3
): boolean
	local errPos = Math3D.sub(drawnBeforePos, newPos)
	if Math3D.len(errPos) > state.snapThresholdMeters then
		CorrectionSpring.reset(state)
		return true
	end
	local carry = Math3D.sub(velocityBefore, velocityAfter)
	local carrySpeed = Math3D.len(carry)
	if carrySpeed > state.maxVelocityCarry then
		carry = Math3D.scale(carry, state.maxVelocityCarry / carrySpeed)
	end
	state.errPos = errPos
	state.errVel = Math3D.add(state.errVel, carry)
	state.errRot = toRotationVector(Math3D.quatNormalize(Math3D.quatMul(drawnBeforeRot, Math3D.quatConjugate(newRot))))
	return false
end

-- Exact critically damped solution, so any frame rate follows the same curve.
local function relax(x: Vec3, v: Vec3, omega: number, dt: number): (Vec3, Vec3)
	local decay = math.exp(-omega * dt)
	local j = Math3D.add(v, Math3D.scale(x, omega))
	local nextX = Math3D.scale(Math3D.add(x, Math3D.scale(j, dt)), decay)
	local nextV = Math3D.scale(Math3D.sub(v, Math3D.scale(j, omega * dt)), decay)
	if Math3D.len(nextX) < REST_VALUE and Math3D.len(nextV) < REST_VALUE * omega then
		return { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 0 }
	end
	return nextX, nextV
end

function CorrectionSpring.step(state: State, dt: number): ()
	if dt <= 0.0 then
		return
	end
	state.errPos, state.errVel = relax(state.errPos, state.errVel, state.omega, dt)
	state.errRot, state.errAngVel = relax(state.errRot, state.errAngVel, state.omega, dt)
end

return table.freeze(CorrectionSpring)
