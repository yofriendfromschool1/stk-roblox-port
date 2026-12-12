--!strict
-- src/shared/kart/KartSkeletonMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_model.cpp:L1081-L1210 (setAnimation / OnAnimationEnd), L1380-L1405 (steer -> frame) and
-- lib/graphics_engine/include/ge_animation.hpp:L193-L260 (keyframe interpolation) (STK 1.5 rev 18627).
--
-- Pure-Luau skeleton sampler for kart `Bone` rigs (zero Roblox API, so Lune can test it). Data comes from
-- tools/stk2rbx/kart_skin.py:
--   joints[i] = { name, parent (0 = none), qx, qy, qz, qw, tx, ty, tz }  parent-relative bind pose, Roblox axes
--   tracks[i] = flat { frame, qx, qy, qz, qw, tx, ty, tz, ... }           d = bind^-1 * pose of animated joint i
--
-- A bone's `Transform` is `Q^-1 * d * Q`, where `Q` is the fixed rotation Roblox's importer applied to re-orient the
-- bone frame (-Z along the bone). `Q` is measured from the real `Bone.CFrame` chain by `correction`, so the same code
-- serves every kart and add-on without per-mesh calibration files.

local KartAnimMath = require("./KartAnimMath")

local KartSkeletonMath = {}

export type Quat = { number } -- { x, y, z, w }

export type Data = {
	fps: number,
	frames: { [string]: number },
	joints: { { any } },
	parts: { [string]: { number } },
	tracks: { [number]: { number } },
	driver: { parts: { string }, pivot: { number } }?,
}

export type Pose = {
	animated: { number }, -- 1-based joint indices that have a track
	out: { number }, -- 7 numbers per joint index: qx, qy, qz, qw, tx, ty, tz
	target: { number },
	snap: { number }?,
	snapToken: any?,
	changed: { boolean }, -- per joint index: out differs from the previous update
	frame: number,
}

-- glTF imports come back turned 180 degrees about Y (assets/karts/*/roblox_assets.json `importFlipY180`).
KartSkeletonMath.FLIP_Y180 = { 0, 1, 0, 0 } :: Quat
KartSkeletonMath.CHANGE_EPS = 1e-6

local function qmul(a: Quat, b: Quat): Quat
	local ax, ay, az, aw = a[1], a[2], a[3], a[4]
	local bx, by, bz, bw = b[1], b[2], b[3], b[4]
	return {
		aw * bx + ax * bw + ay * bz - az * by,
		aw * by - ax * bz + ay * bw + az * bx,
		aw * bz + ax * by - ay * bx + az * bw,
		aw * bw - ax * bx - ay * by - az * bz,
	}
end

local function qconj(q: Quat): Quat
	return { -q[1], -q[2], -q[3], q[4] }
end

local function qnormalize(q: Quat): Quat
	local n = math.sqrt(q[1] * q[1] + q[2] * q[2] + q[3] * q[3] + q[4] * q[4])
	if n < 1e-12 then
		return { 0, 0, 0, 1 }
	end
	return { q[1] / n, q[2] / n, q[3] / n, q[4] / n }
end

local function qrotate(q: Quat, vx: number, vy: number, vz: number): (number, number, number)
	local x, y, z, w = q[1], q[2], q[3], q[4]
	local cx, cy, cz = y * vz - z * vy, z * vx - x * vz, x * vy - y * vx
	local dx, dy, dz = y * cz - z * cy, z * cx - x * cz, x * cy - y * cx
	return vx + 2 * (w * cx + dx), vy + 2 * (w * cy + dy), vz + 2 * (w * cz + dz)
end

KartSkeletonMath.qmul = qmul
KartSkeletonMath.qconj = qconj
KartSkeletonMath.qrotate = qrotate

-- Rotation matrix (row-major r00 r01 r02 / r10 ... as Roblox GetComponents returns them) -> quaternion.
function KartSkeletonMath.quatFromMatrix(
	r00: number,
	r01: number,
	r02: number,
	r10: number,
	r11: number,
	r12: number,
	r20: number,
	r21: number,
	r22: number
): Quat
	local t = r00 + r11 + r22
	if t > 0 then
		local k = math.sqrt(t + 1) * 2
		return qnormalize({ (r21 - r12) / k, (r02 - r20) / k, (r10 - r01) / k, 0.25 * k })
	elseif r00 > r11 and r00 > r22 then
		local k = math.sqrt(1 + r00 - r11 - r22) * 2
		return qnormalize({ 0.25 * k, (r01 + r10) / k, (r02 + r20) / k, (r21 - r12) / k })
	elseif r11 > r22 then
		local k = math.sqrt(1 + r11 - r00 - r22) * 2
		return qnormalize({ (r01 + r10) / k, 0.25 * k, (r12 + r21) / k, (r02 - r20) / k })
	end
	local k = math.sqrt(1 + r22 - r00 - r11) * 2
	return qnormalize({ (r02 + r20) / k, (r12 + r21) / k, 0.25 * k, (r10 - r01) / k })
end

-- Bind rotation of every joint in the kart (parent-relative rotations multiplied down the chain). Joints may be listed
-- before their parent, so parents are resolved on demand.
function KartSkeletonMath.restWorldQuats(joints: { { any } }): { Quat }
	local world: { Quat? } = {}
	local function resolve(i: number): Quat
		local cached = world[i]
		if cached ~= nil then
			return cached
		end
		local j = joints[i]
		local local_: Quat = { j[3], j[4], j[5], j[6] }
		local parent = j[2] :: number
		local result = if parent == 0 then qnormalize(local_) else qnormalize(qmul(resolve(parent), local_))
		world[i] = result
		return result
	end
	local out: { Quat } = {}
	for i = 1, #joints do
		out[i] = resolve(i)
	end
	return out
end

-- Fixed rotation `Q` of one bone: roblox bone frame = flip * jointWorld * Q, so Q = (flip * jointWorld)^-1 * boneWorld.
function KartSkeletonMath.correction(jointWorld: Quat, boneWorld: Quat, flip: Quat?): Quat
	local f = flip or KartSkeletonMath.FLIP_Y180
	return qnormalize(qmul(qconj(qmul(f, jointWorld)), boneWorld))
end

local function mulS(ax: number, ay: number, az: number, aw: number, bx: number, by: number, bz: number, bw: number)
	return aw * bx + ax * bw + ay * bz - az * by,
		aw * by - ax * bz + ay * bw + az * bx,
		aw * bz + ax * by - ay * bx + az * bw,
		aw * bw - ax * bx - ay * by - az * bz
end

-- `Bone.Transform` components for the joint delta `d` (dq, dt): Q^-1 * d * Q. Allocation free: it runs per bone per frame.
function KartSkeletonMath.boneTransform(
	qx: number,
	qy: number,
	qz: number,
	qw: number,
	dqx: number,
	dqy: number,
	dqz: number,
	dqw: number,
	dtx: number,
	dty: number,
	dtz: number
): (number, number, number, number, number, number, number)
	local ix, iy, iz = -qx, -qy, -qz
	local ax, ay, az, aw = mulS(ix, iy, iz, qw, dqx, dqy, dqz, dqw)
	local rx, ry, rz, rw = mulS(ax, ay, az, aw, qx, qy, qz, qw)
	-- translation: rotate by Q^-1
	local cx, cy, cz = iy * dtz - iz * dty, iz * dtx - ix * dtz, ix * dty - iy * dtx
	local ex, ey, ez = iy * cz - iz * cy, iz * cx - ix * cz, ix * cy - iy * cx
	return rx, ry, rz, rw, dtx + 2 * (qw * cx + ex), dty + 2 * (qw * cy + ey), dtz + 2 * (qw * cz + ez)
end

-- Keyframe sampling -------------------------------------------------------------------------------------------

-- Write the delta of one track at a fractional frame into out[o + 1 .. o + 7] (clamped at both ends; slerp between keys).
function KartSkeletonMath.sampleTrack(track: { number }, frame: number, out: { number }, o: number)
	local n = #track // 8
	if n == 0 then
		out[o + 1], out[o + 2], out[o + 3], out[o + 4], out[o + 5], out[o + 6], out[o + 7] = 0, 0, 0, 1, 0, 0, 0
		return
	end
	local last = (n - 1) * 8
	if frame <= track[1] or n == 1 then
		for k = 1, 7 do
			out[o + k] = track[1 + k]
		end
		return
	end
	if frame >= track[last + 1] then
		for k = 1, 7 do
			out[o + k] = track[last + 1 + k]
		end
		return
	end
	local lo, hi = 1, n
	while hi - lo > 1 do
		local mid = (lo + hi) // 2
		if track[(mid - 1) * 8 + 1] <= frame then
			lo = mid
		else
			hi = mid
		end
	end
	local a = (lo - 1) * 8
	local b = (hi - 1) * 8
	local f1, f2 = track[a + 1], track[b + 1]
	local t = (frame - f1) / (f2 - f1)
	local ax, ay, az, aw = track[a + 2], track[a + 3], track[a + 4], track[a + 5]
	local bx, by, bz, bw = track[b + 2], track[b + 3], track[b + 4], track[b + 5]
	local dot = ax * bx + ay * by + az * bz + aw * bw
	if dot < 0 then
		bx, by, bz, bw = -bx, -by, -bz, -bw
		dot = -dot
	end
	local wa, wb
	if dot > 0.9995 then
		wa, wb = 1 - t, t
	else
		local theta = math.acos(math.min(1, dot))
		local s = math.sin(theta)
		wa, wb = math.sin((1 - t) * theta) / s, math.sin(t * theta) / s
	end
	local qx, qy, qz, qw = wa * ax + wb * bx, wa * ay + wb * by, wa * az + wb * bz, wa * aw + wb * bw
	local inv = 1 / math.sqrt(qx * qx + qy * qy + qz * qz + qw * qw)
	out[o + 1], out[o + 2], out[o + 3], out[o + 4] = qx * inv, qy * inv, qz * inv, qw * inv
	for k = 0, 2 do
		local va, vb = track[a + 6 + k], track[b + 6 + k]
		out[o + 5 + k] = va + (vb - va) * t
	end
end

-- STK frame the skeleton shows: the steering strip while driving (kart_model.cpp:L1380-L1405), the win / lose / jump clip
-- otherwise. nil when the kart has no such frames, in which case the rig stays at its bind pose.
function KartSkeletonMath.frameFor(
	mode: KartAnimMath.Mode,
	steer: number,
	clipTime: number,
	frames: { [string]: number },
	fps: number,
	backing: boolean
): number?
	if mode == "drive" then
		return KartAnimMath.steerFrame(frames, steer, backing)
	end
	local clip = KartAnimMath.clipFor(frames, mode)
	if clip == nil then
		return nil
	end
	return KartAnimMath.clipFrame(clip, clipTime, fps)
end

-- Whether the skeleton can show a one-shot clip; false lets KartAnimMath fall back to its procedural hop / slump.
function KartSkeletonMath.hasClip(frames: { [string]: number }, kind: string): boolean
	return KartAnimMath.clipFor(frames, kind) ~= nil
end

function KartSkeletonMath.newPose(data: Data): Pose
	local animated: { number } = {}
	for j in data.tracks do
		table.insert(animated, j)
	end
	table.sort(animated)
	local out: { number } = {}
	local target: { number } = {}
	local changed: { boolean } = {}
	for i = 1, #data.joints do
		local o = (i - 1) * 7
		out[o + 1], out[o + 2], out[o + 3], out[o + 4], out[o + 5], out[o + 6], out[o + 7] = 0, 0, 0, 1, 0, 0, 0
		target[o + 1], target[o + 2], target[o + 3], target[o + 4], target[o + 5], target[o + 6], target[o + 7] =
			0, 0, 0, 1, 0, 0, 0
		changed[i] = false
	end
	return {
		animated = animated,
		out = out,
		target = target,
		snap = nil,
		snapToken = nil,
		changed = changed,
		frame = -1,
	}
end

local function lerpPoseInto(pose: Pose, from: { number }, amount: number)
	local out, target = pose.out, pose.target
	for _, j in pose.animated do
		local o = (j - 1) * 7
		local dot = from[o + 1] * target[o + 1]
			+ from[o + 2] * target[o + 2]
			+ from[o + 3] * target[o + 3]
			+ from[o + 4] * target[o + 4]
		local s = if dot < 0 then -1 else 1
		local qx = from[o + 1] + (s * target[o + 1] - from[o + 1]) * amount
		local qy = from[o + 2] + (s * target[o + 2] - from[o + 2]) * amount
		local qz = from[o + 3] + (s * target[o + 3] - from[o + 3]) * amount
		local qw = from[o + 4] + (s * target[o + 4] - from[o + 4]) * amount
		local inv = 1 / math.sqrt(qx * qx + qy * qy + qz * qz + qw * qw)
		out[o + 1], out[o + 2], out[o + 3], out[o + 4] = qx * inv, qy * inv, qz * inv, qw * inv
		for k = 5, 7 do
			out[o + k] = from[o + k] + (target[o + k] - from[o + k]) * amount
		end
	end
end

-- Pose every animated joint for the state machine's current mode. `state` is the KartAnimMath state; its jump -> drive
-- transition blend (kart_model.cpp:L1131-L1132) is mirrored here by lerping from the pose that was on screen when the
-- blend began.
function KartSkeletonMath.update(pose: Pose, data: Data, state: KartAnimMath.State, backing: boolean)
	local frame = KartSkeletonMath.frameFor(state.mode, state.steer, state.clipTime, data.frames, data.fps, backing)
	local out, target = pose.out, pose.target
	local previous: { number }? = nil
	local blendFrom = state.blendFrom
	if blendFrom ~= nil and state.blendLeft > 0 then
		if pose.snapToken ~= blendFrom then
			local snap: { number } = {}
			for _, j in pose.animated do
				local o = (j - 1) * 7
				for k = 1, 7 do
					snap[o + k] = out[o + k]
				end
			end
			pose.snap = snap
			pose.snapToken = blendFrom
		end
		previous = pose.snap
	else
		pose.snap = nil
		pose.snapToken = nil
	end

	-- Remember what was shown so `changed` only flags joints that really moved.
	local before: { [number]: number } = {}
	for _, j in pose.animated do
		local o = (j - 1) * 7
		before[o + 1], before[o + 2], before[o + 3], before[o + 4] = out[o + 1], out[o + 2], out[o + 3], out[o + 4]
		before[o + 5], before[o + 6], before[o + 7] = out[o + 5], out[o + 6], out[o + 7]
	end

	if frame == nil then
		for _, j in pose.animated do
			local o = (j - 1) * 7
			target[o + 1], target[o + 2], target[o + 3], target[o + 4] = 0, 0, 0, 1
			target[o + 5], target[o + 6], target[o + 7] = 0, 0, 0
		end
	else
		for _, j in pose.animated do
			KartSkeletonMath.sampleTrack(data.tracks[j], frame, target, (j - 1) * 7)
		end
	end
	pose.frame = frame or -1

	if previous ~= nil then
		local amount = math.clamp(1 - state.blendLeft / KartAnimMath.JUMP_TRANSITION_SEC, 0, 1)
		lerpPoseInto(pose, previous, amount)
	else
		for _, j in pose.animated do
			local o = (j - 1) * 7
			for k = 1, 7 do
				out[o + k] = target[o + k]
			end
		end
	end

	local eps = KartSkeletonMath.CHANGE_EPS
	for _, j in pose.animated do
		local o = (j - 1) * 7
		local moved = false
		for k = 1, 7 do
			if math.abs(out[o + k] - before[o + k]) > eps then
				moved = true
				break
			end
		end
		pose.changed[j] = moved
	end
end

-- Convert decoded add-on JSON (string keys) into the numeric-keyed shape of the generated modules.
function KartSkeletonMath.fromDecoded(decoded: any): Data?
	if type(decoded) ~= "table" or type(decoded.joints) ~= "table" or type(decoded.tracks) ~= "table" then
		return nil
	end
	local tracks: { [number]: { number } } = {}
	for key, flat in decoded.tracks do
		local j = tonumber(key)
		if j ~= nil and type(flat) == "table" then
			tracks[j] = flat
		end
	end
	local driver = nil
	if
		type(decoded.driver) == "table"
		and type(decoded.driver.parts) == "table"
		and type(decoded.driver.pivot) == "table"
	then
		driver = decoded.driver
	end
	return {
		fps = decoded.fps or 25,
		frames = decoded.frames or {},
		joints = decoded.joints,
		parts = decoded.parts or {},
		tracks = tracks,
		driver = driver,
	}
end

return KartSkeletonMath
