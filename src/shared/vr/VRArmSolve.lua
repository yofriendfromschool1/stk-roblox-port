--!strict
-- src/shared/vr/VRArmSolve.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_avatar.cpp:L125-L148 (solveElbow), L712-L738 (onPose: head), L741-L850
-- (solveArm), L854-L900 (curlFingers) and L690-L710 (turnWheel).
--
-- The driver's arms follow the controllers by moving the kart character's OWN bones, so the arms keep the driver's mesh,
-- textures and shading. Pure: joint poses are rigid transforms in skeleton space, and the result is the per-joint
-- animation delta `d` the kart animator already knows how to write to a Bone (KartSkeletonMath.boneTransform).

local KartSkeletonMath = require("../kart/KartSkeletonMath")
local VRRig = require("./VRRig")

local VRArmSolve = {}

VRArmSolve.LEAN_MAX = 0.04
VRArmSolve.MIN_REACH = 0.70 -- an arm never folds below this (cartoon arms turn inside out)
VRArmSolve.MAX_WRIST = 1.0 -- radians the hand may turn towards the controller direction
VRArmSolve.WRIST_BACK = 0.03 -- wrist sits just behind the centre of the palm
VRArmSolve.ROLL_FOLLOW = 0.6

export type Quat = { number } -- x, y, z, w
export type Rigid = { q: Quat, p: vector }

export type Target = {
	pos: vector, -- palm centre, skeleton space
	fwd: vector, -- along the fingers
	up: vector, -- back of the hand
	pole: vector, -- direction the elbow bends towards
	curl: { number }, -- thumb, index, middle, ring, little: 0 open .. 1 closed
}

export type Input = {
	targets: { [number]: Target? }, -- [1] left, [2] right
	lean: vector?, -- shoulder shift
	headRotation: Quat?, -- extra head rotation in skeleton space (remote drivers)
	headSink: number?, -- local driver: push the head this far down, out of the eyes
	wheel: { joint: number, hub: vector, axis: vector, angleDeg: number }?, -- axis points at the driver
}

export type Skeleton = {
	rows: VRRig.JointRows,
	bind: { Rigid }, -- parent-relative
}

-- Quaternion helpers ------------------------------------------------------------------------------------------------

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

local function qnorm(q: Quat): Quat
	local len = math.sqrt(q[1] * q[1] + q[2] * q[2] + q[3] * q[3] + q[4] * q[4])
	if len < 1e-9 then
		return { 0, 0, 0, 1 }
	end
	return { q[1] / len, q[2] / len, q[3] / len, q[4] / len }
end

local function qrot(q: Quat, v: vector): vector
	local u = vector.create(q[1], q[2], q[3])
	local t = vector.cross(u, v) * 2
	return v + t * q[4] + vector.cross(u, t)
end

local IDENTITY: Rigid = { q = { 0, 0, 0, 1 }, p = vector.zero }

local function compose(a: Rigid, b: Rigid): Rigid
	return { q = qmul(a.q, b.q), p = a.p + qrot(a.q, b.p) }
end

local function inverse(a: Rigid): Rigid
	local q = qconj(a.q)
	return { q = q, p = -qrot(q, a.p) }
end

local function axisAngle(axis: vector, angle: number): Quat
	local len = vector.magnitude(axis)
	if len < 1e-9 then
		return { 0, 0, 0, 1 }
	end
	local s = math.sin(angle * 0.5) / len
	return { axis.x * s, axis.y * s, axis.z * s, math.cos(angle * 0.5) }
end

local function rotationAbout(pivot: vector, axis: vector, angle: number): Rigid
	local q = axisAngle(axis, angle)
	return { q = q, p = pivot - qrot(q, pivot) }
end

-- Minimal rotation taking direction a to direction b about `pivot`, at most `limit` radians.
local function aim(pivot: vector, a: vector, b: vector, limit: number?): Rigid
	if vector.dot(a, a) < 1e-10 or vector.dot(b, b) < 1e-10 then
		return IDENTITY
	end
	a, b = vector.normalize(a), vector.normalize(b)
	local axis = vector.cross(a, b)
	local sine, cosine = vector.magnitude(axis), vector.dot(a, b)
	if sine < 1e-6 then
		if cosine > 0 or limit ~= nil then
			return IDENTITY
		end
		-- opposite directions: any perpendicular axis
		axis = vector.cross(a, if math.abs(a.x) < 0.9 then vector.create(1, 0, 0) else vector.create(0, 1, 0))
		return rotationAbout(pivot, axis, math.pi)
	end
	local angle = math.atan2(sine, cosine)
	return rotationAbout(pivot, axis, if limit ~= nil then math.min(limit, angle) else angle)
end

-- Elbow position of a two bone chain reaching for T.
function VRArmSolve.solveElbow(S: vector, T: vector, l1: number, l2: number, pole: vector): vector
	local d = T - S
	local dist = vector.magnitude(d)
	if dist < 1e-5 then
		return S + vector.create(0, -l1, 0)
	end
	local dir = d / dist
	dist = math.clamp(dist, math.abs(l1 - l2) + 1e-3, (l1 + l2) * 0.999)
	local a = (l1 * l1 - l2 * l2 + dist * dist) / (2 * dist)
	local h = math.sqrt(math.max(0, l1 * l1 - a * a))
	local perp = pole - dir * vector.dot(pole, dir)
	if vector.dot(perp, perp) < 1e-8 then
		perp = if math.abs(dir.y) < 0.9 then vector.create(0, -1, 0) else vector.create(1, 0, 0)
		perp -= dir * vector.dot(perp, dir)
	end
	return S + dir * a + vector.normalize(perp) * h
end

-- Skeleton ---------------------------------------------------------------------------------------------------------

function VRArmSolve.skeleton(rows: VRRig.JointRows): Skeleton
	local bind: { Rigid } = {}
	for i, row in rows do
		bind[i] = {
			q = qnorm({ row[3] :: number, row[4] :: number, row[5] :: number, row[6] :: number }),
			p = vector.create(row[7] :: number, row[8] :: number, row[9] :: number),
		}
	end
	return { rows = rows, bind = bind }
end

-- Skeleton-space transform of every joint for the animation deltas `out` (7 numbers a joint; nil = bind pose).
function VRArmSolve.worlds(skel: Skeleton, out: { number }?): { Rigid }
	local worlds: { Rigid } = {}
	local function resolve(i: number, depth: number): Rigid
		local known = worlds[i]
		if known ~= nil then
			return known
		end
		local pose = skel.bind[i]
		if out ~= nil then
			local o = (i - 1) * 7
			if out[o + 4] ~= nil then
				pose = compose(pose, {
					q = qnorm({ out[o + 1], out[o + 2], out[o + 3], out[o + 4] }),
					p = vector.create(out[o + 5], out[o + 6], out[o + 7]),
				})
			end
		end
		local parent = skel.rows[i][2] :: number
		local world = if parent > 0 and depth < 64 then compose(resolve(parent, depth + 1), pose) else pose
		worlds[i] = world
		return world
	end
	for i = 1, #skel.rows do
		resolve(i, 0)
	end
	return worlds
end

local function solveArm(
	W: { Rigid },
	arm: VRRig.Arm,
	tgt: Target,
	side: number,
	lean: vector,
	moved: { [number]: boolean }
)
	local function apply(joints: { number }, d: Rigid)
		for _, j in joints do
			W[j] = compose(d, W[j])
			moved[j] = true
		end
	end
	local shift: Rigid = { q = IDENTITY.q, p = lean }
	apply(arm.upper, shift)
	apply(arm.lower, shift)
	apply(arm.hand, shift)

	local S = W[arm.shoulder].p
	local elbow = arm.elbow
	local E = if elbow ~= nil then W[elbow].p else S
	local H
	if arm.wrist ~= nil then
		H = W[arm.wrist].p
	elseif elbow ~= nil then
		H = E + (E - S) * 0.9 -- e.g. a front leg
	else
		H = S + vector.create(if side == 1 then -0.08 else 0.08, -0.02, -0.06)
	end

	local goal = tgt.pos - tgt.fwd * VRArmSolve.WRIST_BACK
	local toGoal = goal - S
	local goalDist = vector.magnitude(toGoal)
	if goalDist < 1e-5 then
		return
	end
	toGoal /= goalDist

	local l1, l2 = vector.magnitude(E - S), vector.magnitude(H - E)
	if elbow == nil or l1 < 1e-4 or l2 < 1e-4 then
		local d = aim(S, H - S, goal - S) -- one segment: just aim
		apply(arm.upper, d)
		apply(arm.lower, d)
		apply(arm.hand, d)
		return
	end
	local reach = l1 + l2
	local dist = math.clamp(goalDist, VRArmSolve.MIN_REACH * reach, 0.999 * reach)
	local T = S + toGoal * dist
	local Enew = VRArmSolve.solveElbow(S, T, l1, l2, tgt.pole)

	local d1 = aim(S, E - S, Enew - S) -- swing the elbow
	local E1 = d1.p + qrot(d1.q, E)
	local H1 = d1.p + qrot(d1.q, H)
	local d2 = aim(E1, H1 - E1, T - E1) -- then the forearm
	local H2 = d2.p + qrot(d2.q, H1)
	local toHere = compose(d2, d1)

	-- the hand: roll with the controller about the forearm, then turn (limited) towards where it points
	local forearm = vector.normalize(T - E1)
	local worldUp = vector.create(0, 1, 0)
	local a = worldUp - tgt.fwd * vector.dot(worldUp, tgt.fwd)
	local b = tgt.up - tgt.fwd * vector.dot(tgt.up, tgt.fwd)
	local roll = 0
	if vector.dot(a, a) > 1e-6 and vector.dot(b, b) > 1e-6 then
		roll = math.atan2(vector.dot(vector.cross(a, b), tgt.fwd), vector.dot(a, b))
	end
	local d3 = rotationAbout(H2, forearm, roll * VRArmSolve.ROLL_FOLLOW)
	local fingers, count = vector.zero, 0
	for _, j in arm.hand do
		if j ~= arm.wrist then
			fingers += toHere.p + qrot(toHere.q, W[j].p)
			count += 1
		end
	end
	if count > 0 then
		d3 = compose(aim(H2, fingers / count - H2, tgt.fwd, VRArmSolve.MAX_WRIST), d3)
	end

	apply(arm.upper, d1)
	apply(arm.lower, toHere)
	apply(arm.hand, compose(d3, toHere))
end

local FINGERS: { VRRig.Finger } = { "thumb", "index", "middle", "ring", "little" }

-- Grip and trigger curl the character's finger bones (rigs that have them). The animated pose already holds a wheel,
-- so half travel means "as is".
local function curlFingers(
	W: { Rigid },
	rows: VRRig.JointRows,
	arm: VRRig.Arm,
	tgt: Target,
	moved: { [number]: boolean }
)
	local wrist = arm.wrist
	if wrist == nil then
		return
	end
	local hasMiddle = false
	for _, j in arm.hand do
		hasMiddle = hasMiddle or VRRig.fingerOf(tostring(rows[j][1])) == "middle"
	end
	for f, finger in FINGERS do
		local chain: { number } = {}
		for _, j in arm.hand do
			if j ~= wrist and VRRig.fingerOf(tostring(rows[j][1])) == finger then
				table.insert(chain, j)
			end
		end
		if #chain == 0 then
			continue
		end
		local curl = tgt.curl[f] or 0
		if finger == "index" and not hasMiddle then
			curl = math.max(curl, tgt.curl[3] or 0) -- mitten hands
		end
		local angle = curl - 0.5
		local root = W[wrist].p
		for k, joint in chain do
			local at = W[joint].p
			local dir = if k < #chain then W[chain[k + 1]].p - at else at - root
			local axis = vector.cross(dir, -tgt.up)
			if vector.dot(axis, axis) < 1e-10 then
				continue
			end
			local r = rotationAbout(at, axis, angle)
			for n = k, #chain do
				W[chain[n]] = compose(r, W[chain[n]])
				moved[chain[n]] = true
			end
		end
	end
end

-- Poses the driver on top of the animation deltas `base`. Returns, for every joint that moved, the delta to write
-- instead: { [joint] = { qx, qy, qz, qw, tx, ty, tz } }. Joints not listed keep the animation's own delta.
function VRArmSolve.solve(skel: Skeleton, rig: VRRig.Result, base: { number }?, input: Input): { [number]: { number } }
	local original = VRArmSolve.worlds(skel, base)
	local W: { Rigid } = table.clone(original)
	local moved: { [number]: boolean } = {}
	local rows = skel.rows

	local wheel = input.wheel
	if wheel ~= nil and math.abs(wheel.angleDeg) > 0.01 then
		-- clockwise as the driver sees it is a negative turn about the axis that points at them
		local turn = rotationAbout(wheel.hub, wheel.axis, -math.rad(wheel.angleDeg))
		for j = 1, #rows do
			local p, depth = j, 0
			while p > 0 and p ~= wheel.joint and depth < 64 do
				p, depth = rows[p][2] :: number, depth + 1
			end
			if p == wheel.joint then
				W[j] = compose(turn, W[j])
				moved[j] = true
			end
		end
	end

	local lean = input.lean or vector.zero
	for side = 1, 2 do
		local arm, tgt = rig.arms[side], input.targets[side]
		if arm ~= nil and tgt ~= nil then
			solveArm(W, arm, tgt, side, lean, moved)
			curlFingers(W, rows, arm, tgt, moved)
		end
	end

	local head = rig.head
	if head ~= nil then
		local rotation = input.headRotation
		if rotation ~= nil then
			local pivot = W[head].p
			local turn: Rigid = { q = rotation, p = pivot - qrot(rotation, pivot) }
			for _, j in rig.headParts do
				W[j] = compose(turn, W[j])
				moved[j] = true
			end
		end
		local sink = input.headSink
		if sink ~= nil and sink > 0 then
			-- A Bone cannot be scaled to nothing (the reference collapses the head), so the head drops into the torso.
			local drop: Rigid = { q = IDENTITY.q, p = vector.create(0, -sink, 0) }
			for _, j in rig.headParts do
				W[j] = compose(drop, W[j])
				moved[j] = true
			end
		end
	end

	-- A moved joint's delta is bind^-1 * (parent's new world)^-1 * new world. Children of a moved joint that did not
	-- move themselves get one too, so they stay where the animation had them.
	local result: { [number]: { number } } = {}
	for j = 1, #rows do
		local parent = rows[j][2] :: number
		if moved[j] or (parent > 0 and moved[parent]) then
			local parentWorld = if parent > 0 then W[parent] else IDENTITY
			local d = compose(inverse(skel.bind[j]), compose(inverse(parentWorld), W[j]))
			local q = qnorm(d.q)
			result[j] = { q[1], q[2], q[3], q[4], d.p.x, d.p.y, d.p.z }
		end
	end
	return result
end

-- The delta `KartSkeletonMath.boneTransform` wants for a joint that goes back to the animation.
function VRArmSolve.baseDelta(base: { number }, joint: number): { number }
	local o = (joint - 1) * 7
	if base[o + 4] == nil then
		return { 0, 0, 0, 1, 0, 0, 0 }
	end
	return { base[o + 1], base[o + 2], base[o + 3], base[o + 4], base[o + 5], base[o + 6], base[o + 7] }
end

VRArmSolve.boneTransform = KartSkeletonMath.boneTransform

return VRArmSolve
