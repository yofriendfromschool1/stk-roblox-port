--!strict
-- src/shared/vr/VRComfort.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_comfort.cpp:L40-L190 (blink, horizon lock, slope leveling, spin
-- limiter, vertical damping), src/vr/vr_stereo.cpp:L47-L101 (vignette) and src/vr/vr_camera.cpp:L53-L57, L140-L205
-- (cabin jolt spring, roughness, impacts).
--
-- The comfort options change only where the driver's eyes look from: the kart, the driver, the wheel, controls and
-- everything that is simulated or sent stay exactly as they are. With every option off the view IS the chassis frame.
-- Roblox axes: +X right, +Y up, -Z forward.

local VRComfort = {}

VRComfort.SPIN_VIEW_RATE = math.rad(60) -- view yaw rate while spinning
VRComfort.SPIN_ON = 3.0 -- rad/s
VRComfort.SPIN_OFF = 1.5
VRComfort.BUMP_OMEGA = 16.0 -- jolt spring, rad/s
VRComfort.BUMP_ZETA = 0.45
VRComfort.BUMP_MAX_Y = 0.045 -- m at "Full"

local DAMPING_STIFFNESS = { [0] = 0, [1] = 14, [2] = 9, [3] = 6 }
local VIGNETTE_STRENGTH = { [0] = 0, [1] = 0.60, [2] = 0.78, [3] = 0.92 }
local VIGNETTE_INNER = { [0] = 0.75, [1] = 1.00, [2] = 0.83, [3] = 0.68 }
local BUMP_LEVEL = { [0] = 0, [1] = 0.35, [2] = 0.7, [3] = 1.0 }

export type Options = {
	vr_horizon_lock: number,
	vr_pitch_stabilization: number,
	vr_vertical_damping: number,
	vr_crash_fade: boolean,
	vr_spin_limit: boolean,
}

export type View = {
	right: vector,
	up: vector,
	forward: vector,
	offset: vector, -- added to the eye anchor (world)
}

export type State = {
	havePrev: boolean,
	prevOrigin: vector,
	prevVelocity: vector,
	prevAnimation: boolean,
	heightValid: boolean,
	height: number,
	heightSpeed: number,
	prevYaw: number,
	viewYawOffset: number,
	spinHold: number,
	spinDarkness: number,
	fadeTime: number,
}

export type Chassis = {
	velocity: vector, -- kart velocity, world
	animation: boolean, -- a kart animation (rescue, explosion, cannon) has it
	right: vector,
	up: vector,
	forward: vector,
	origin: vector,
	anchor: vector, -- eye anchor, world
}

function VRComfort.new(): State
	return {
		havePrev = false,
		prevOrigin = vector.zero,
		prevVelocity = vector.zero,
		prevAnimation = false,
		heightValid = false,
		height = 0,
		heightSpeed = 0,
		prevYaw = 0,
		viewYawOffset = 0,
		spinHold = 0,
		spinDarkness = 0,
		fadeTime = 10,
	}
end

local function wrap(a: number): number
	while a > math.pi do
		a -= 2 * math.pi
	end
	while a < -math.pi do
		a += 2 * math.pi
	end
	return a
end

-- Turn a vector to the right by `yaw` radians about +Y.
local function turnRight(a: vector, yaw: number): vector
	local c, s = math.cos(yaw), math.sin(yaw)
	return vector.create(a.x * c - a.z * s, a.y, a.x * s + a.z * c)
end

function VRComfort.update(state: State, dt: number, k: Chassis, opts: Options): View
	local out: View = { right = k.right, up = k.up, forward = k.forward, offset = vector.zero }

	-- blink across teleports, rescues and violent hits
	local jumped = false
	if state.havePrev then
		local moved = vector.magnitude(k.origin - state.prevOrigin)
		jumped = moved > math.max(3, vector.magnitude(k.velocity) * dt * 3)
		local a = vector.create(state.prevVelocity.x, 0, state.prevVelocity.z)
		local b = vector.create(k.velocity.x, 0, k.velocity.z)
		local al, bl = vector.magnitude(a), vector.magnitude(b)
		local reversed = al > 7 and bl > 7 and vector.dot(a, b) < -0.2 * al * bl
		if opts.vr_crash_fade and (jumped or reversed or k.animation ~= state.prevAnimation) then
			-- stay dark if already dark
			state.fadeTime = if state.fadeTime < 0.16 then math.min(state.fadeTime, 0.06) else 0
		end
	end
	state.fadeTime += dt

	-- horizon lock and slope pitch
	local rollKeep = 0.5 * math.clamp(opts.vr_horizon_lock, 0, 2)
	local pitchKeep = 0.5 * math.clamp(opts.vr_pitch_stabilization, 0, 2)
	local worldUp = vector.create(0, 1, 0)
	-- on walls and loops "level" means nothing: fade the correction out
	local level = math.clamp((k.up.y - 0.35) / 0.35, 0, 1)
	local side = vector.cross(k.forward, worldUp)
	if (rollKeep > 0 or pitchKeep > 0) and level > 0 and vector.dot(side, side) > 0.01 then
		side = vector.normalize(side)
		local over = vector.cross(side, k.forward)
		local pitch = math.asin(math.clamp(k.forward.y, -1, 1))
		local roll = math.atan2(vector.dot(k.up, side), vector.dot(k.up, over))
		local yaw = math.atan2(k.forward.x, -k.forward.z)
		local p = pitch - math.clamp(pitch * pitchKeep * level, -math.rad(25), math.rad(25))
		local r = roll - math.clamp(roll * rollKeep * level, -math.rad(60), math.rad(60))
		local f = vector.create(math.sin(yaw) * math.cos(p), math.sin(p), -math.cos(yaw) * math.cos(p))
		local s = vector.normalize(vector.cross(f, worldUp))
		local o = vector.cross(s, f)
		out.forward = f
		out.up = o * math.cos(r) + s * math.sin(r)
		out.right = s * math.cos(r) - o * math.sin(r)
	end

	-- spin limiter
	local flat = math.abs(k.forward.y) < 0.9
	local yaw = if flat then math.atan2(k.forward.x, -k.forward.z) else state.prevYaw
	local turned = if state.havePrev and not jumped then wrap(yaw - state.prevYaw) else 0
	state.prevYaw = yaw
	local darkness = 0
	if opts.vr_spin_limit and dt > 0 then
		local rate = math.abs(turned) / dt
		if rate > VRComfort.SPIN_ON or (state.spinHold > 0 and (k.animation or rate > VRComfort.SPIN_OFF)) then
			state.spinHold = 0.25
		else
			state.spinHold = math.max(0, state.spinHold - dt)
		end
		if state.spinHold > 0 then
			-- the view turns the same way as the kart, only slowly
			local step = VRComfort.SPIN_VIEW_RATE * dt
			state.viewYawOffset = wrap(state.viewYawOffset - turned + math.clamp(turned, -step, step))
			darkness = 1
		else
			state.viewYawOffset *= math.exp(-5 * dt)
		end
	else
		state.viewYawOffset = 0
		state.spinHold = 0
	end
	if math.abs(state.viewYawOffset) < 0.001 then
		state.viewYawOffset = 0
	end
	state.spinDarkness += (darkness - state.spinDarkness) * math.min(1, dt * 6)
	if state.viewYawOffset ~= 0 then
		out.right = turnRight(out.right, state.viewYawOffset)
		out.up = turnRight(out.up, state.viewYawOffset)
		out.forward = turnRight(out.forward, state.viewYawOffset)
	end

	-- vertical damping
	local damping = math.clamp(math.floor(opts.vr_vertical_damping), 0, 3)
	if damping == 0 or jumped or k.animation or level < 1 or dt <= 0 then
		state.heightValid = false
	elseif not state.heightValid or math.abs(k.anchor.y - state.height) > 0.6 then
		state.height = k.anchor.y
		state.heightSpeed = k.velocity.y
		state.heightValid = true
	else
		-- follows the height and its rate, so ramps have no lag while bumps and the drift hop are smoothed
		local w = DAMPING_STIFFNESS[damping] * dt
		local predicted = state.height + state.heightSpeed * dt
		local err = k.anchor.y - predicted
		state.height = predicted + math.min(1, 2 * w) * err
		state.heightSpeed += math.min(0.5, w * w) * err / dt
		out.offset = vector.create(0, math.clamp(state.height - k.anchor.y, -0.12, 0.12), 0)
	end

	state.prevOrigin = k.origin
	state.prevVelocity = k.velocity
	state.prevAnimation = k.animation
	state.havePrev = true
	return out
end

-- How dark the whole view is to be right now (blink on rescues and hits), 0..1.
function VRComfort.blink(state: State, enabled: boolean): number
	local t = state.fadeTime
	if not enabled or t >= 0.45 then
		return 0
	end
	if t < 0.06 then
		return 0.92 * t / 0.06
	end
	return if t < 0.16 then 0.92 else 0.92 * (0.45 - t) / 0.29
end

-- Vignette ---------------------------------------------------------------------------------------------------------

export type MotionInput = {
	speedFraction: number, -- |speed| / engine max speed
	yawRate: number, -- rad/s
	drifting: boolean,
	grounded: boolean,
	bumpSpeed: number, -- of the jolt spring, m/s
}

-- How much the world is rushing, smoothed (updateMotion). Returns the new value.
function VRComfort.stepMotion(current: number, input: MotionInput?, dt: number): number
	local target = 0
	if input ~= nil then
		local speed = math.min(1, math.abs(input.speedFraction))
		target = 0.75 * speed
		target = math.max(target, math.min(1, math.abs(input.yawRate) / 1.4) * math.min(1, speed * 2))
		if input.drifting then
			target = math.max(target, 0.7)
		end
		if not input.grounded then
			target = 1
		end
		target = math.max(target, math.min(1, math.abs(input.bumpSpeed) * 3))
	end
	if dt <= 0 then
		return current
	end
	local rate = if target > current then 6 else 2
	return current + (target - current) * math.min(1, dt * rate)
end

export type Vignette = {
	inner: number, -- clear radius, fraction of the half view
	outer: number, -- fully dark from here
	alpha: number, -- darkness outside, 0 = not drawn
}

function VRComfort.vignette(level: number, motion: number, spinDarkness: number): Vignette
	level = math.clamp(math.floor(level), 0, 3)
	if (level == 0 or motion < 0.02) and spinDarkness < 0.02 then
		return { inner = 1, outer = 1.45, alpha = 0 }
	end
	local r = VIGNETTE_INNER[level] - 0.10 * motion
	return {
		inner = r,
		outer = r + 0.45,
		alpha = math.max(VIGNETTE_STRENGTH[level] * motion, 0.8 * spinDarkness),
	}
end

-- Cabin jolt --------------------------------------------------------------------------------------------------------

export type Jolt = {
	havePrev: boolean,
	prevForwardSpeed: number,
	prevVy: number,
	prevGrounded: boolean,
	y: number,
	vy: number,
	time: number,
	roughness: number,
	impact: number, -- for haptics, 0..1, consumed by the caller
}

export type JoltInput = {
	forwardSpeed: number, -- m/s
	verticalSpeed: number, -- m/s, world
	grounded: boolean,
	offRoad: number, -- 0..1: 1 - the surface's max speed fraction
}

function VRComfort.newJolt(): Jolt
	return {
		havePrev = false,
		prevForwardSpeed = 0,
		prevVy = 0,
		prevGrounded = true,
		y = 0,
		vy = 0,
		time = 0,
		roughness = 0,
		impact = 0,
	}
end

-- Spring-damper vertical jolt, terrain roughness and impact detection (VRCamera::update).
function VRComfort.stepJolt(s: Jolt, k: JoltInput, dt: number)
	if s.havePrev then
		local change = k.verticalSpeed - s.prevVy
		if k.grounded and not s.prevGrounded and s.prevVy < -2 then
			s.vy += s.prevVy * 0.35 -- compress
			s.impact = math.max(s.impact, math.min(1, -s.prevVy / 12))
		elseif math.abs(change) > 1.2 and k.grounded then
			s.vy += change * 0.25 -- curb / bump
		end
		local dlong = k.forwardSpeed - s.prevForwardSpeed
		if dlong < -4 then -- a sudden loss of speed that brakes can't do
			s.impact = math.max(s.impact, math.min(1, -dlong / 14))
		end
	end
	s.prevForwardSpeed = k.forwardSpeed
	s.prevVy = k.verticalSpeed
	s.prevGrounded = k.grounded
	s.havePrev = true

	local rough = if k.grounded then math.clamp(k.offRoad, 0, 1) else 0
	rough *= math.min(1, math.abs(k.forwardSpeed) / 12)
	s.roughness += (rough - s.roughness) * math.min(1, dt * 6)

	s.time += dt
	local w, z = VRComfort.BUMP_OMEGA, VRComfort.BUMP_ZETA
	local buzz = (math.sin(s.time * 71) + 0.6 * math.sin(s.time * 113 + 1.7)) * s.roughness * 0.35
	local acc = -w * w * s.y - 2 * z * w * s.vy + buzz * w * 2
	s.vy += acc * dt
	s.y = math.clamp(s.y + s.vy * dt, -VRComfort.BUMP_MAX_Y, VRComfort.BUMP_MAX_Y)
end

-- The jolt applied to the view: nothing when off or with "No boost blur" on.
function VRComfort.joltOffset(s: Jolt, level: number, reduceEffects: boolean, rigScale: number): number
	if reduceEffects then
		return 0
	end
	return s.y * rigScale * BUMP_LEVEL[math.clamp(math.floor(level), 0, 3)]
end

return VRComfort
