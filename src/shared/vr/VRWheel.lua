--!strict
-- src/shared/vr/VRWheel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_wheel_track.hpp:L27-L186 (grab state and unwrapped angle),
-- src/vr/vr_wheel.hpp:L33-L58 (tuning), src/vr/vr_wheel.cpp:L59-L156 (mount, hand projection, steer) and
-- L228-L263 (horn pad).
--
-- Hands are compared with the wheel only in the kart-local mount frame (Roblox axes: +X right, +Y up, -Z forward), so
-- neither slopes nor turns of the track move one against the other. Whenever the set of holding hands changes, the
-- current wheel angle and hand angle become the anchor; after that the wheel is computed from the anchor alone:
--   wheel = anchor wheel - (hand angle + 2 pi turns - anchor hand angle)
-- Nothing is summed frame by frame and the lock only limits what is read out, so hands brought back to where they were
-- give back exactly the same angle (no centre drift after turning past the lock).

local VRWheel = {}

VRWheel.RADIUS = 0.15 -- m, ring radius on karts without a wheel of their own
VRWheel.GRAB_RADIUS = 0.11 -- how far from the ring a hand may be to grab it
VRWheel.PLANE_DEPTH = 0.14 -- and how far off the disc plane (vr_wheel.cpp:L116)
VRWheel.WHEEL_DOWN = 0.30 -- default hub, below the eye
VRWheel.WHEEL_FWD = 0.42 -- and ahead of it
VRWheel.GRAB_ON = 0.72
VRWheel.GRAB_OFF = 0.42
VRWheel.RELEASE_DELAY = 0.08 -- s the grip has to stay released
VRWheel.MIN_RADIUS = 0.04 -- no usable angle closer to the hub
VRWheel.RETURN_SPEED = 90 -- degrees per second, released wheel
VRWheel.TICK_DEG = 30 -- haptic detent
VRWheel.HORN_RADIUS = 0.09
VRWheel.HORN_DEPTH = 0.08
VRWheel.HORN_COOLDOWN = 0.4

export type Mount = {
	center: vector,
	eye: vector,
	normal: vector, -- hub -> eye: the disc faces the driver
	right: vector,
	up: vector,
	radius: number,
	scale: number, -- rig scale the mount was made with
}

export type Hand = {
	tracked: boolean,
	grip: number, -- 0..1
	x: number, -- disc plane, as the driver sees it
	y: number,
	reachable: boolean,
}

export type Config = {
	lock: number,
	sensitivity: number,
	deadzone: number,
}

export type State = {
	held: { boolean }, -- [1] left, [2] right
	releasing: { number },
	hands: number, -- 0 none, 1 left, 2 right, 3 both
	anchored: boolean,
	anchorWheel: number,
	anchorHand: number,
	prevRaw: number,
	turns: number,
	unclamped: number, -- degrees, clockwise positive
	angleDeg: number, -- shown and steered with
	steer: number, -- -1..1, positive right
}

export type HornState = { inside: { boolean }, wait: number }

function VRWheel.new(): State
	return {
		held = { false, false },
		releasing = { 0, 0 },
		hands = 0,
		anchored = false,
		anchorWheel = 0,
		anchorHand = 0,
		prevRaw = 0,
		turns = 0,
		unclamped = 0,
		angleDeg = 0,
		steer = 0,
	}
end

-- Lets go and centres: the reference the hands were measured against is gone (recentre, another kart or wheel).
function VRWheel.reset(state: State)
	local fresh = VRWheel.new() :: any
	for key, value in fresh do
		(state :: any)[key] = value
	end
end

-- The disc plane for a hub at `center` and a driver eye at `eye` (vr_wheel.cpp:L75-L106).
function VRWheel.mount(center: vector, eye: vector, radius: number, scale: number): Mount
	local n = eye - center
	if vector.dot(n, n) < 1e-6 then
		n = vector.create(0, 0, 1)
	end
	n = vector.normalize(n)
	local right = vector.normalize(vector.create(1, 0, 0) - n * n.x)
	local up = vector.normalize(vector.cross(n, right))
	if up.y < 0 then
		up = -up
	end
	return { center = center, eye = eye, normal = n, right = right, up = up, radius = radius, scale = scale }
end

function VRWheel.sameMount(a: Mount, b: Mount): boolean
	return vector.magnitude(a.center - b.center) <= 0.01
		and vector.magnitude(a.eye - b.eye) <= 0.01
		and math.abs(a.radius - b.radius) <= 0.005
		and math.abs(a.scale - b.scale) <= 0.001
end

-- A kart-local hand position in the disc plane.
function VRWheel.projectHand(m: Mount, pos: vector, tracked: boolean, grip: number): Hand
	local d = pos - m.center
	local x, y = vector.dot(d, m.right), vector.dot(d, m.up)
	local r = math.sqrt(x * x + y * y)
	return {
		tracked = tracked,
		grip = grip,
		x = x,
		y = y,
		reachable = math.abs(vector.dot(d, m.normal)) < VRWheel.PLANE_DEPTH * m.scale
			and math.abs(r - m.radius) < VRWheel.GRAB_RADIUS * m.scale,
	}
end

local function rawAngle(state: State, hands: { Hand }, minRadius: number): number?
	local x, y
	if state.hands == 3 then
		-- always right minus left: level hands read 0, never flipped
		x, y = hands[2].x - hands[1].x, hands[2].y - hands[1].y
	else
		local h = hands[state.hands]
		x, y = h.x, h.y
	end
	if x * x + y * y < minRadius * minRadius then
		return nil
	end
	return math.atan2(y, x)
end

local function stepTrack(
	state: State,
	hands: { Hand },
	dt: number,
	lock: number,
	sensitivity: number,
	minRadius: number
)
	for i = 1, 2 do
		local h = hands[i]
		if state.held[i] then
			-- a dip of the grip or of tracking has to last to count
			if not h.tracked or h.grip <= VRWheel.GRAB_OFF then
				state.releasing[i] += dt
				if state.releasing[i] >= VRWheel.RELEASE_DELAY then
					state.held[i] = false
				end
			else
				state.releasing[i] = 0
			end
		elseif
			h.tracked
			and h.grip >= VRWheel.GRAB_ON
			and h.reachable
			and h.x * h.x + h.y * h.y >= minRadius * minRadius
		then
			state.held[i] = true
			state.releasing[i] = 0
		end
	end

	local now = (if state.held[1] then 1 else 0) + (if state.held[2] then 2 else 0)
	if now ~= state.hands then
		-- While a hand stays on the wheel the unclamped angle carries over: taking the clamped one here would move
		-- the centre by as much as the wheel had been turned past the lock.
		if state.hands == 0 then
			state.unclamped = state.angleDeg
		end
		state.hands = now
		state.anchored = false
	end

	if state.hands == 0 then
		state.angleDeg *= math.max(0, 1 - 6 * dt)
		local stepped = VRWheel.RETURN_SPEED * dt
		if math.abs(state.angleDeg) <= stepped then
			state.angleDeg = 0
		else
			state.angleDeg -= if state.angleDeg > 0 then stepped else -stepped
		end
		state.unclamped = state.angleDeg
		return
	end
	-- a hand that may be letting go: keep the wheel still meanwhile
	for i = 1, 2 do
		if state.held[i] and state.releasing[i] > 0 then
			return
		end
	end

	local raw = rawAngle(state, hands, minRadius)
	if raw == nil then
		return
	end
	if not state.anchored then
		state.anchorWheel = state.unclamped
		state.anchorHand = raw
		state.prevRaw = raw
		state.turns = 0
		state.anchored = true
	else
		if raw - state.prevRaw < -math.pi then
			state.turns += 1
		elseif raw - state.prevRaw > math.pi then
			state.turns -= 1
		end
		state.prevRaw = raw
	end
	-- hand angles grow counter clockwise, the wheel is clockwise positive
	local turned = raw + 2 * math.pi * state.turns - state.anchorHand
	state.unclamped = state.anchorWheel - math.deg(turned) * sensitivity
	state.angleDeg = math.clamp(state.unclamped, -lock, lock)
	if math.abs(state.angleDeg) < 0.005 then
		state.angleDeg = 0
	end
end

-- One frame of grabbing and turning (VRWheel::solve, vr_wheel.cpp:L126-L147). `hands` = { left, right }.
function VRWheel.solve(state: State, mount: Mount, hands: { Hand }, dt: number, cfg: Config)
	local lock = math.max(30, cfg.lock)
	local deadzone = math.min(lock * 0.5, cfg.deadzone)
	stepTrack(state, hands, dt, lock, math.max(0.1, cfg.sensitivity), VRWheel.MIN_RADIUS * mount.scale)
	local target = 0
	local a = math.abs(state.angleDeg)
	if a > deadzone then
		target = (a - deadzone) / math.max(1, lock - deadzone)
	end
	target = math.min(1, target) * (if state.angleDeg < 0 then -1 else 1)
	state.steer += (target - state.steer) * math.min(1, dt * 30)
	if math.abs(target - state.steer) < 0.0005 then
		state.steer = target
	end
end

-- Kart-local point on the rim, `deg` counter clockwise from 3 o'clock (VRWheel::rimPoint).
function VRWheel.rimPoint(m: Mount, deg: number): vector
	local a = math.rad(deg)
	return m.center + (m.right * math.cos(a) + m.up * math.sin(a)) * m.radius
end

-- Where on the rim a holding hand is: its angle now, counter clockwise degrees. A hand stays where it took hold and
-- goes round with the wheel.
function VRWheel.grabAngle(grabHandDeg: number, grabWheelDeg: number, wheelDeg: number): number
	return grabHandDeg - (wheelDeg - grabWheelDeg)
end

function VRWheel.hornRadius(m: Mount): number
	return math.min(VRWheel.HORN_RADIUS * m.scale, math.max(0.06 * m.scale, 0.75 * m.radius))
end

function VRWheel.newHorn(): HornState
	return { inside = { true, true }, wait = 0 } -- no honk on first sight
end

-- A hand entering the pad in the middle of the wheel honks; no grip needed (VRWheel::updateHorn).
-- Returns which hands tapped: left, right.
function VRWheel.stepHorn(
	horn: HornState,
	state: State,
	m: Mount,
	positions: { vector },
	tracked: { boolean },
	dt: number
): (boolean, boolean)
	local radius = VRWheel.hornRadius(m)
	local depth = VRWheel.HORN_DEPTH * m.scale
	horn.wait = math.max(0, horn.wait - dt)
	local taps = { false, false }
	for h = 1, 2 do
		if not tracked[h] then
			horn.inside[h] = true -- don't honk when tracking comes back
			continue
		end
		local d = positions[h] - m.center
		local dn = math.abs(vector.dot(d, m.normal))
		local r = vector.magnitude(d - m.normal * vector.dot(d, m.normal))
		if r < radius and dn < depth then
			if state.held[h] then
				continue -- still holding the wheel: decide later
			end
			if not horn.inside[h] and horn.wait <= 0 then
				horn.wait = VRWheel.HORN_COOLDOWN
				taps[h] = true
			end
			horn.inside[h] = true
		elseif r > radius * 1.25 or dn > depth * 1.25 then
			horn.inside[h] = false
		end
	end
	return taps[1], taps[2]
end

return VRWheel
