--!strict
-- src/shared/kart/KartAnimMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_model.cpp:L156-L195 (animation frames, 25 fps), L1081-L1180 (setAnimation),
-- L1185-L1210 (OnAnimationEnd), L1380-L1405 (steer -> frame), src/karts/kart.cpp:L1060-L1063, L1068-L1090
-- (win / lose on finish), L1765-L1793 (jump) and data/kart_characteristics.xml:L195 (jump animation-time 0.5)
-- (STK 1.5 rev 18627).
--
-- Pure-Luau driver / steering-wheel animation. Frame data comes from KartAnimData (rigid fits of STK's skinned
-- animation, tools/stk2rbx/kart_anim.py); the hit / boost / look-back / landing overlays are presentation-only
-- additions that upstream does not have (docs/divergences.md).

local KartAnimMath = {}

export type Rigid = { number } -- { qx, qy, qz, qw, tx, ty, tz }, kart-local studs
export type Group = {
	parts: { string },
	ok: { [string]: boolean },
	pivot: { number },
	samples: { number }, -- flat { frame, qx, qy, qz, qw, tx, ty, tz, ... } sorted by frame
}
export type KartAnim = { fps: number, frames: { [string]: number }, groups: { [string]: Group } }

export type Mode = "drive" | "jump" | "win" | "lose"

export type Overlay = {
	boost: number, -- 0..1
	lookBack: number, -- 0..1
	lean: number, -- signed roll amount, radians (positive = right side down)
	hitKick: number, -- decaying kick amplitude 0..1
	hitTime: number,
	hitSide: number,
	hitHold: number, -- 0..1 sustained recoil while the hit effect lasts
	landY: number, -- studs, damped spring
	landV: number,
}

export type State = {
	mode: Mode,
	clipTime: number, -- seconds since the current clip started
	steer: number, -- smoothed steer
	wasOnGround: boolean,
	finishLatched: boolean,
	prevHit: boolean,
	blendFrom: { [string]: Rigid }?,
	blendLeft: number,
	overlay: Overlay,
	bases: { [string]: Rigid }, -- per-group STK clip pose before overlays (blend source)
	poses: { [string]: Rigid }, -- final per-group pose written by step()
}

export type StepInput = {
	steer: number,
	speedMps: number,
	skidTier: number, -- 0 when not skidding
	onGround: boolean,
	takeoffVyMps: number?, -- vertical speed on the frame the kart left the ground
	landingVyMps: number?, -- downward speed (positive) on the frame it touched down
	gravity: number,
	finished: boolean,
	finishedAsWinner: boolean,
	nitro: boolean,
	lookBack: boolean,
	hit: boolean, -- exploding / squashed / plunger / rescue
}

KartAnimMath.JUMP_ANIMATION_TIME = 0.5 -- data/kart_characteristics.xml:L195
KartAnimMath.JUMP_TRANSITION_SEC = 0.2 -- kart_model.cpp:L1089-L1091, L1131-L1132 (setTransitionTime)

-- Presentation-only constants (not in STK, no upstream citation): smoothing and overlay amplitudes.
KartAnimMath.STEER_SMOOTH_TAU = 0.04
KartAnimMath.LEAN_STEER_RAD = math.rad(3)
KartAnimMath.LEAN_DRIFT_RAD = math.rad(2.5) -- per skid tier, capped at 3 tiers
KartAnimMath.BOOST_PITCH_RAD = math.rad(7)
KartAnimMath.BOOST_ATTACK_TAU = 0.08
KartAnimMath.BOOST_RELEASE_TAU = 0.3
KartAnimMath.LOOKBACK_YAW_RAD = math.rad(35)
KartAnimMath.LOOKBACK_TAU = 0.08
KartAnimMath.HIT_KICK_ROLL_RAD = math.rad(14)
KartAnimMath.HIT_KICK_PITCH_RAD = math.rad(-10)
KartAnimMath.HIT_HOLD_PITCH_RAD = math.rad(-6)
KartAnimMath.HIT_DECAY_TAU = 0.3
KartAnimMath.HIT_WOBBLE_HZ = 3.0
KartAnimMath.LAND_STIFFNESS = 400
KartAnimMath.LAND_DAMPING = 24
KartAnimMath.LAND_IMPULSE_PER_MPS = 0.24 -- studs/s of downward velocity per m/s of impact speed
KartAnimMath.LAND_MAX_VY_MPS = 8
KartAnimMath.WIN_HOP_HEIGHT = 0.03
KartAnimMath.WIN_HOP_HZ = 1.5
KartAnimMath.LOSE_SLUMP_PITCH_RAD = math.rad(-14)
KartAnimMath.LOSE_SLUMP_DROP = -0.04
KartAnimMath.LOSE_SLUMP_SEC = 0.6

local IDENTITY: Rigid = table.freeze({ 0, 0, 0, 1, 0, 0, 0 })

local function newIdentity(): Rigid
	return { 0, 0, 0, 1, 0, 0, 0 }
end

local function clamp(v: number, lo: number, hi: number): number
	return if v < lo then lo elseif v > hi then hi else v
end

local function expApproach(current: number, target: number, tau: number, dt: number): number
	if tau <= 0 then
		return target
	end
	return current + (target - current) * (1 - math.exp(-dt / tau))
end

-- Quaternion helpers (x, y, z, w) -------------------------------------------------------------------------

local function qmul(
	ax: number,
	ay: number,
	az: number,
	aw: number,
	bx: number,
	by: number,
	bz: number,
	bw: number
): (number, number, number, number)
	return aw * bx + ax * bw + ay * bz - az * by,
		aw * by - ax * bz + ay * bw + az * bx,
		aw * bz + ax * by - ay * bx + az * bw,
		aw * bw - ax * bx - ay * by - az * bz
end

local function qrotate(x: number, y: number, z: number, w: number, vx: number, vy: number, vz: number)
	-- v' = q * v * q^-1
	local tx = 2 * (y * vz - z * vy)
	local ty = 2 * (z * vx - x * vz)
	local tz = 2 * (x * vy - y * vx)
	return vx + w * tx + (y * tz - z * ty), vy + w * ty + (z * tx - x * tz), vz + w * tz + (x * ty - y * tx)
end

-- Rotation by `yaw` about +Y, then `pitch` about +X, then `roll` about +Z (Roblox axes; the kart faces -Z).
local function eulerQuat(pitch: number, yaw: number, roll: number): (number, number, number, number)
	local sy, cy = math.sin(yaw * 0.5), math.cos(yaw * 0.5)
	local sx, cx = math.sin(pitch * 0.5), math.cos(pitch * 0.5)
	local sz, cz = math.sin(roll * 0.5), math.cos(roll * 0.5)
	local x1, y1, z1, w1 = qmul(0, sy, 0, cy, sx, 0, 0, cx)
	return qmul(x1, y1, z1, w1, 0, 0, sz, cz)
end

KartAnimMath.eulerQuat = eulerQuat
KartAnimMath.qrotate = qrotate

local function lerpRigidInto(out: Rigid, a: Rigid, b: Rigid, t: number)
	-- shortest-arc nlerp, then lerp translation
	local dot = a[1] * b[1] + a[2] * b[2] + a[3] * b[3] + a[4] * b[4]
	local s = if dot < 0 then -1 else 1
	local qx = a[1] + (s * b[1] - a[1]) * t
	local qy = a[2] + (s * b[2] - a[2]) * t
	local qz = a[3] + (s * b[3] - a[3]) * t
	local qw = a[4] + (s * b[4] - a[4]) * t
	local n = math.sqrt(qx * qx + qy * qy + qz * qz + qw * qw)
	if n < 1e-9 then
		qx, qy, qz, qw, n = 0, 0, 0, 1, 1
	end
	out[1], out[2], out[3], out[4] = qx / n, qy / n, qz / n, qw / n
	out[5] = a[5] + (b[5] - a[5]) * t
	out[6] = a[6] + (b[6] - a[6]) * t
	out[7] = a[7] + (b[7] - a[7]) * t
end

local function copyRigid(out: Rigid, src: Rigid)
	for i = 1, 7 do
		out[i] = src[i]
	end
end

-- STK frame table ---------------------------------------------------------------------------------------

-- `start-explosion` / `end-explosion` are the older spellings of the losing frames (kart_model.cpp:L185-L186).
local function frameOf(frames: { [string]: number }, key: string): number?
	local v = frames[key]
	if v ~= nil and v >= 0 then
		return v
	end
	if key == "start-losing" then
		return frameOf(frames, "start-explosion")
	elseif key == "end-losing" then
		return frameOf(frames, "end-explosion")
	end
	return nil
end

KartAnimMath.frameOf = frameOf

-- Frame of the default (steering) animation, kart_model.cpp:L1380-L1405. Positive steer is right.
function KartAnimMath.steerFrame(frames: { [string]: number }, steer: number, backing: boolean): number?
	local left, straight, right = frames["left"], frames["straight"], frames["right"]
	if left == nil or straight == nil or right == nil then
		return nil
	end
	local backLeft, backStraight, backRight = frames["backpedal-left"], frames["backpedal"], frames["backpedal-right"]
	local useBack = backing and backStraight ~= nil and backLeft ~= nil and backRight ~= nil
	if useBack then
		if steer > 0 then
			return (backStraight :: number) - ((backStraight :: number) - (backRight :: number)) * steer
		elseif steer < 0 then
			return (backStraight :: number) + ((backStraight :: number) - (backLeft :: number)) * steer
		end
		return backStraight
	end
	if steer > 0 then
		return straight - (straight - right) * steer
	elseif steer < 0 then
		return straight + (straight - left) * steer
	end
	return straight
end

-- Clip frame ranges after kart_model.cpp:L1164-L1172 / L1185-L1210. `first` is played once, then `loopA..loopB`
-- repeats when `loopB` exists; otherwise the last frame is held.
export type Clip = { first: number, last: number, loopA: number, loopB: number? }

function KartAnimMath.clipFor(frames: { [string]: number }, kind: string): Clip?
	local startKey, loopKey, endKey
	if kind == "win" then
		startKey, loopKey, endKey = "start-winning", "start-winning-loop", "end-winning"
	elseif kind == "lose" then
		startKey, loopKey, endKey = "start-losing", "start-losing-loop", "end-losing"
	else
		startKey, loopKey, endKey = "start-jump", "start-jump-loop", "end-jump"
	end
	local first = frameOf(frames, startKey)
	if first == nil then
		return nil
	end
	local loopStart = frameOf(frames, loopKey)
	local finish = frameOf(frames, endKey)
	-- setAnimation: end = type + 2, else type + 1 (L1164-L1166)
	local last = finish or loopStart or first
	return { first = first, last = last, loopA = loopStart or first, loopB = finish }
end

-- Frame reached `t` seconds into the clip.
function KartAnimMath.clipFrame(clip: Clip, t: number, fps: number): number
	local f = clip.first + t * fps
	if f <= clip.last then
		return f
	end
	local loopB = clip.loopB
	if loopB == nil or loopB <= clip.loopA then
		return clip.last
	end
	local span = loopB - clip.loopA
	local over = f - clip.last
	return clip.loopA + (over % span)
end

-- Frames between state-machine steps for a kart `distStuds` from the camera (1 = every frame). Presentation-only.
function KartAnimMath.updatePeriod(distStuds: number, nearStuds: number, farStuds: number): number
	if distStuds > farStuds then
		return 4
	elseif distStuds > nearStuds then
		return 2
	end
	return 1
end

-- Win when in the top half or first (kart.cpp:L1086-L1090).
function KartAnimMath.finishWins(rank: number, numKarts: number): boolean
	return rank <= 0.5 * numKarts or rank == 1
end

-- A jump animation only starts when the estimated air time exceeds animation-time (kart.cpp:L1771-L1782).
function KartAnimMath.jumpTriggered(takeoffVy: number, gravity: number): boolean
	if gravity <= 0 then
		return false
	end
	return 2.0 * takeoffVy / gravity > KartAnimMath.JUMP_ANIMATION_TIME
end

local function row(samples: { number }, i: number): Rigid
	local o = (i - 1) * 8
	return {
		samples[o + 2],
		samples[o + 3],
		samples[o + 4],
		samples[o + 5],
		samples[o + 6],
		samples[o + 7],
		samples[o + 8],
	}
end

-- Sample a flat {frame, qx, qy, qz, qw, tx, ty, tz} table at a fractional frame (clamped at both ends).
function KartAnimMath.sample(samples: { number }, frame: number, out: Rigid)
	local n = #samples // 8
	if n == 0 then
		copyRigid(out, IDENTITY)
		return
	end
	if frame <= samples[1] then
		copyRigid(out, row(samples, 1))
		return
	end
	if frame >= samples[(n - 1) * 8 + 1] then
		copyRigid(out, row(samples, n))
		return
	end
	local lo, hi = 1, n
	while hi - lo > 1 do
		local mid = (lo + hi) // 2
		if samples[(mid - 1) * 8 + 1] <= frame then
			lo = mid
		else
			hi = mid
		end
	end
	local f1, f2 = samples[(lo - 1) * 8 + 1], samples[(hi - 1) * 8 + 1]
	lerpRigidInto(out, row(samples, lo), row(samples, hi), (frame - f1) / (f2 - f1))
end

-- State machine -----------------------------------------------------------------------------------------

function KartAnimMath.newState(anim: KartAnim?): State
	local poses: { [string]: Rigid } = {}
	local bases: { [string]: Rigid } = {}
	if anim ~= nil then
		for name in anim.groups do
			poses[name] = newIdentity()
			bases[name] = newIdentity()
		end
	end
	return {
		mode = "drive",
		clipTime = 0,
		steer = 0,
		wasOnGround = true,
		finishLatched = false,
		prevHit = false,
		blendFrom = nil,
		blendLeft = 0,
		overlay = {
			boost = 0,
			lookBack = 0,
			lean = 0,
			hitKick = 0,
			hitTime = 0,
			hitSide = 1,
			hitHold = 0,
			landY = 0,
			landV = 0,
		},
		bases = bases,
		poses = poses,
	}
end

local function enterMode(state: State, mode: Mode, transition: boolean)
	if transition then
		local snap: { [string]: Rigid } = {}
		for name, base in state.bases do
			snap[name] = { table.unpack(base) }
		end
		state.blendFrom = snap
		state.blendLeft = KartAnimMath.JUMP_TRANSITION_SEC
	else
		state.blendFrom = nil
		state.blendLeft = 0
	end
	state.mode = mode
	state.clipTime = 0
end

local function stepOverlay(state: State, input: StepInput, dt: number)
	local o = state.overlay
	o.boost = expApproach(
		o.boost,
		if input.nitro then 1 else 0,
		if input.nitro then KartAnimMath.BOOST_ATTACK_TAU else KartAnimMath.BOOST_RELEASE_TAU,
		dt
	)
	o.lookBack = expApproach(o.lookBack, if input.lookBack then 1 else 0, KartAnimMath.LOOKBACK_TAU, dt)

	local speedScale = clamp(math.abs(input.speedMps) / 10, 0, 1)
	local steer = clamp(state.steer, -1, 1)
	local lean = steer * KartAnimMath.LEAN_STEER_RAD * speedScale
	if input.skidTier > 0 and steer ~= 0 then
		lean += (if steer > 0 then 1 else -1) * math.min(input.skidTier, 3) * KartAnimMath.LEAN_DRIFT_RAD
	end
	o.lean = expApproach(o.lean, lean, 0.08, dt)

	-- Hit: kick on the rising edge, sustained recoil while the effect lasts.
	if input.hit and not state.prevHit then
		o.hitKick = 1
		o.hitTime = 0
		o.hitSide = if steer < 0 then -1 else 1
	end
	state.prevHit = input.hit
	o.hitTime += dt
	o.hitKick = o.hitKick * math.exp(-dt / KartAnimMath.HIT_DECAY_TAU)
	if o.hitKick < 1e-3 then
		o.hitKick = 0
	end
	o.hitHold = expApproach(o.hitHold, if input.hit then 1 else 0, 0.1, dt)

	-- Landing bounce: damped spring pushed down by the impact speed.
	if input.landingVyMps ~= nil and input.landingVyMps > 0 then
		o.landV -= math.min(input.landingVyMps, KartAnimMath.LAND_MAX_VY_MPS) * KartAnimMath.LAND_IMPULSE_PER_MPS
	end
	local acc = -KartAnimMath.LAND_STIFFNESS * o.landY - KartAnimMath.LAND_DAMPING * o.landV
	o.landV += acc * dt
	o.landY += o.landV * dt
	if math.abs(o.landY) < 1e-4 and math.abs(o.landV) < 1e-3 then
		o.landY, o.landV = 0, 0
	end
end

-- Procedural win hop / lose slump for karts whose STK clip is not a good rigid fit (`ok.win` / `ok.lose` false).
local function proceduralResult(mode: Mode, t: number): (number, number, number) -- pitch, dy, roll
	if mode == "win" then
		local s = math.abs(math.sin(math.pi * KartAnimMath.WIN_HOP_HZ * t))
		return math.rad(-3) * s, KartAnimMath.WIN_HOP_HEIGHT * s, math.rad(2) * math.sin(2 * math.pi * 0.75 * t)
	end
	local k = 1 - math.exp(-t / (KartAnimMath.LOSE_SLUMP_SEC / 3))
	return KartAnimMath.LOSE_SLUMP_PITCH_RAD * k, KartAnimMath.LOSE_SLUMP_DROP * k, 0
end

local scratchA: Rigid = newIdentity()

function KartAnimMath.step(state: State, anim: KartAnim, input: StepInput, dt: number)
	state.steer = expApproach(state.steer, clamp(input.steer, -1, 1), KartAnimMath.STEER_SMOOTH_TAU, dt)

	-- Mode transitions (the finish latch ends all others, kart.cpp:L1060-L1063).
	if input.finished and not state.finishLatched then
		state.finishLatched = true
		enterMode(state, if input.finishedAsWinner then "win" else "lose", false)
	end
	if not state.finishLatched then
		if state.wasOnGround and not input.onGround then
			if
				state.mode == "drive"
				and input.takeoffVyMps ~= nil
				and KartAnimMath.jumpTriggered(input.takeoffVyMps, input.gravity)
			then
				enterMode(state, "jump", false)
			end
		elseif not state.wasOnGround and input.onGround and state.mode == "jump" then
			enterMode(state, "drive", true)
		end
	end
	state.wasOnGround = input.onGround
	state.clipTime += dt

	stepOverlay(state, input, dt)
	local o = state.overlay
	local fps = anim.fps
	local backing = input.speedMps < 0

	local blendAmount: number? = nil
	local blendSrc = state.blendFrom
	if blendSrc ~= nil then
		state.blendLeft = math.max(0, state.blendLeft - dt)
		blendAmount = clamp(1 - state.blendLeft / KartAnimMath.JUMP_TRANSITION_SEC, 0, 1)
		if state.blendLeft <= 0 then
			state.blendFrom = nil
		end
	end

	for name, group in anim.groups do
		local pose = state.poses[name]
		if pose == nil then
			pose = newIdentity()
			state.poses[name] = pose
		end
		local frames = anim.frames
		-- 1. STK clip / steering pose
		local base = scratchA
		copyRigid(base, IDENTITY)
		local proc: boolean = false
		if state.mode == "drive" then
			local frame = KartAnimMath.steerFrame(frames, state.steer, backing)
			if frame ~= nil and group.ok.steer then
				KartAnimMath.sample(group.samples, frame, base)
			end
		else
			local clip = KartAnimMath.clipFor(frames, state.mode)
			if clip ~= nil and group.ok[state.mode] then
				KartAnimMath.sample(group.samples, KartAnimMath.clipFrame(clip, state.clipTime, fps), base)
			elseif state.mode == "win" or state.mode == "lose" then
				proc = true
			end
		end

		-- 2. transition blend (jump -> drive, kart_model.cpp:L1131-L1132)
		if blendSrc ~= nil and blendAmount ~= nil and blendSrc[name] ~= nil then
			lerpRigidInto(base, blendSrc[name], base, blendAmount)
		end
		local keep = state.bases[name]
		if keep == nil then
			keep = newIdentity()
			state.bases[name] = keep
		end
		copyRigid(keep, base)

		-- 3. overlays (driver only: the wheel only follows STK's own animation)
		local px, py, pz = group.pivot[1], group.pivot[2], group.pivot[3]
		local pitch, yaw, roll, dy = 0, 0, 0, 0
		if name == "driver" then
			pitch = KartAnimMath.BOOST_PITCH_RAD * o.boost
			yaw = KartAnimMath.LOOKBACK_YAW_RAD * o.lookBack
			roll = -o.lean
			dy = o.landY
			if o.hitKick > 0 then
				local wob = math.cos(2 * math.pi * KartAnimMath.HIT_WOBBLE_HZ * o.hitTime)
				roll += o.hitSide * KartAnimMath.HIT_KICK_ROLL_RAD * o.hitKick * wob
				pitch += KartAnimMath.HIT_KICK_PITCH_RAD * o.hitKick
			end
			pitch += KartAnimMath.HIT_HOLD_PITCH_RAD * o.hitHold
			if proc then
				local p, d, r = proceduralResult(state.mode, state.clipTime)
				pitch += p
				dy += d
				roll += r
			end
		end
		local ox, oy, oz, ow = eulerQuat(pitch, yaw, roll)
		-- final(x) = O(C(x)) with O(x) = Ro (x - P) + P + (0, dy, 0)
		local fx, fy, fz, fw = qmul(ox, oy, oz, ow, base[1], base[2], base[3], base[4])
		local rx, ry, rz = qrotate(ox, oy, oz, ow, base[5] - px, base[6] - py, base[7] - pz)
		pose[1], pose[2], pose[3], pose[4] = fx, fy, fz, fw
		pose[5], pose[6], pose[7] = rx + px, ry + py + dy, rz + pz
	end
end

return KartAnimMath
