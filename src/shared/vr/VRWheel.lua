--!strict
-- src/shared/vr/VRWheel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Virtual steering wheel: one or two hands grab the wheel and the
-- rotation of the grabbing hands about the wheel axis steers the kart. The rotation of the hand around the axis is its
-- tangential motion divided by the grip radius, so a hand sliding along the rim and a hand turning the wheel agree.
-- The kart's visual wheel follows the resulting steer through KartAnimator (steer -> animation frame, kart_model.cpp:
-- L1380-L1405), so nothing here moves a mesh.

local VRTuning = require("./VRTuning")

local VRWheel = {}

export type Vec3 = { x: number, y: number, z: number }

export type Frame = {
	center: Vec3, -- kart-local wheel centre
	right: Vec3, -- unit, in the wheel plane (kart +X)
	up: Vec3, -- unit, in the wheel plane (angle 0 = hand at the top of the wheel)
}

export type Hand = {
	pos: Vec3,
	gripHeld: boolean,
}

export type Grab = {
	startAngle: number, -- degrees, hand angle when grabbed
	startWheel: number, -- wheel angle when grabbed
}

export type State = {
	angleDeg: number, -- current wheel angle, positive = clockwise seen from the driver (steer right)
	grabs: { [string]: Grab? }, -- keyed "left" / "right"
	grabbing: boolean,
	lastDetent: number,
}

function VRWheel.new(): State
	return { angleDeg = 0, grabs = {}, grabbing = false, lastDetent = 0 }
end

-- Wheel frame from its centre and tilt: the plane faces the driver (+Z kart-local = rearwards), leaning back by tiltDeg.
function VRWheel.makeFrame(center: Vec3, tiltDeg: number?): Frame
	local tilt = math.rad(tiltDeg or VRTuning.WHEEL_TILT_DEG)
	-- Plane normal points to the driver: (0, sin tilt, cos tilt). Up in the plane is perpendicular to it and to +X.
	return {
		center = center,
		right = { x = 1, y = 0, z = 0 },
		up = { x = 0, y = math.cos(tilt), z = -math.sin(tilt) },
	}
end

local function dot(a: Vec3, b: Vec3): number
	return a.x * b.x + a.y * b.y + a.z * b.z
end

function VRWheel.wrapDeg(angle: number): number
	local a = (angle + 180) % 360 - 180
	return a
end

-- Distance from the wheel centre.
function VRWheel.distance(frame: Frame, pos: Vec3): number
	local dx, dy, dz = pos.x - frame.center.x, pos.y - frame.center.y, pos.z - frame.center.z
	return math.sqrt(dx * dx + dy * dy + dz * dz)
end

function VRWheel.inGrabZone(frame: Frame, pos: Vec3, radius: number?): boolean
	return VRWheel.distance(frame, pos) <= (radius or VRTuning.WHEEL_GRAB_RADIUS)
end

-- True inside the horn pad at the hub: a disc of `radius` in the wheel plane, with some depth along the wheel axis.
-- `margin` widens it (the pad's exit hysteresis).
function VRWheel.inHub(frame: Frame, pos: Vec3, margin: number?): boolean
	local m = margin or 0
	local r, u = frame.right, frame.up
	local off = { x = pos.x - frame.center.x, y = pos.y - frame.center.y, z = pos.z - frame.center.z }
	-- right x up: the wheel plane's normal, pointing at the driver.
	local normal = { x = r.y * u.z - r.z * u.y, y = r.z * u.x - r.x * u.z, z = r.x * u.y - r.y * u.x }
	local px, py, depth = dot(off, r), dot(off, u), dot(off, normal)
	return math.sqrt(px * px + py * py) <= VRTuning.HORN_PAD_RADIUS + m
		and depth <= VRTuning.HORN_PAD_FRONT + m
		and depth >= -(VRTuning.HORN_PAD_BEHIND + m)
end

-- Angle of a point about the wheel axis, degrees, 0 at the top, positive toward +right (clockwise for the driver).
-- nil when the point sits on the axis (no direction).
function VRWheel.handAngleDeg(frame: Frame, pos: Vec3): number?
	local off = { x = pos.x - frame.center.x, y = pos.y - frame.center.y, z = pos.z - frame.center.z }
	local px, py = dot(off, frame.right), dot(off, frame.up)
	if px * px + py * py < 1e-6 then
		return nil
	end
	return math.deg(math.atan2(px, py))
end

-- Wheel angle -> steer in [-1, 1] with a dead zone, clamped at the lock angle.
function VRWheel.angleToSteer(angleDeg: number): number
	local dz = VRTuning.WHEEL_DEADZONE_DEG
	local lock = VRTuning.WHEEL_LOCK_DEG
	local mag = math.abs(angleDeg)
	if mag <= dz then
		return 0
	end
	local steer = math.clamp((mag - dz) / (lock - dz), 0, 1)
	return if angleDeg < 0 then -steer else steer
end

-- Per-frame update. `hands` holds the hands that could touch the wheel; a grab begins on the frame the grip is held
-- inside the zone (but not on the hub, which is the horn pad) and ends when it is released (it is not lost by drifting out of the zone, as real hands do not let go).
-- Returns the steer (-1..1), whether any hand holds the wheel, and the haptic detents crossed this frame (signed count).
function VRWheel.step(
	state: State,
	frame: Frame,
	hands: { [string]: Hand? },
	allowGrab: boolean,
	dt: number
): (number, boolean, number)
	local previousAngle = state.angleDeg
	-- Begin / end grabs.
	for side, hand in hands do
		local grab = state.grabs[side]
		if hand == nil or not hand.gripHeld or not allowGrab then
			state.grabs[side] = nil
		elseif grab == nil and VRWheel.inGrabZone(frame, hand.pos) and not VRWheel.inHub(frame, hand.pos) then
			local a = VRWheel.handAngleDeg(frame, hand.pos)
			if a ~= nil then
				state.grabs[side] = { startAngle = a, startWheel = state.angleDeg }
			end
		end
	end
	for side in state.grabs do
		if hands[side] == nil then
			state.grabs[side] = nil
		end
	end

	-- Wheel angle = mean over the grabbing hands of (start wheel + hand rotation since the grab).
	local sum, n = 0, 0
	for side, grab in state.grabs do
		local hand = hands[side]
		if grab ~= nil and hand ~= nil then
			local a = VRWheel.handAngleDeg(frame, hand.pos)
			if a ~= nil then
				sum += grab.startWheel + VRWheel.wrapDeg(a - grab.startAngle)
				n += 1
			end
		end
	end
	state.grabbing = n > 0
	if n > 0 then
		state.angleDeg = math.clamp(sum / n, -VRTuning.WHEEL_LOCK_DEG, VRTuning.WHEEL_LOCK_DEG)
	else
		-- Released: spring back to centre.
		local step = VRTuning.WHEEL_RETURN_DEG_PER_S * math.max(dt, 0)
		if math.abs(state.angleDeg) <= step then
			state.angleDeg = 0
		else
			state.angleDeg -= step * (if state.angleDeg > 0 then 1 else -1)
		end
	end

	-- Detents crossed (counted in multiples of the detent angle).
	local detent = VRTuning.WHEEL_DETENT_DEG
	local from = math.floor(previousAngle / detent)
	local to = math.floor(state.angleDeg / detent)
	local crossed = to - from
	state.lastDetent = to
	return VRWheel.angleToSteer(state.angleDeg), state.grabbing, crossed
end

function VRWheel.reset(state: State)
	state.angleDeg = 0
	table.clear(state.grabs)
	state.grabbing = false
	state.lastDetent = 0
end

return VRWheel
