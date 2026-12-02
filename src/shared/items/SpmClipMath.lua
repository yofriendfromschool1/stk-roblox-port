--!strict
-- src/shared/items/SpmClipMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from lib/graphics_engine/include/ge_animation.hpp:L51-L58 (LocRotScale -> matrix), L193-L260 (keyframe
-- sampling, forward kinematics) and lib/irrlicht/include/quaternion.h:L349-L373 (STK 1.5 rev 18627)
-- Pure-Luau SPM skeleton clip math shared by the swatter and the thunderbird referee (zero Roblox API). Works in
-- STK space (Irrlicht, +Z forward, metres); `toRoblox` applies the single S = diag(1, 1, -1) similarity.

local Math3D = require("../sim/Math3D")

-- Row-major 3x4 affine: { m00, m01, m02, tx, m10, m11, m12, ty, m20, m21, m22, tz }; column-vector convention.
export type Affine = { number }

export type JointKey = { loc: { number }, rot: { number }, scale: { number }? }
export type FrameKey = { frame: number, joints: { JointKey } }
export type Clip = { FrameKey }

export type RobloxJoint = {
	-- Position in metres in the node frame, Roblox axes (z negated).
	px: number,
	py: number,
	pz: number,
	-- Orthonormal rotation, row-major r11 r12 r13 r21 ... (CFrame.new argument order).
	rot: { number },
	-- Per-axis scale along the part's own axes (keyframed squash).
	sx: number,
	sy: number,
	sz: number,
}

local SpmClipMath = {}

local ONE = table.freeze({ 1, 1, 1 })

local function lerp(a: number, b: number, t: number): number
	return a + (b - a) * t
end

function SpmClipMath.compose(loc: { number }, rot: Math3D.Quat, scale: { number }): Affine
	local q = Math3D.quatNormalize(rot)
	local x, y, z, w = q.x, q.y, q.z, q.w
	local sx, sy, sz = scale[1], scale[2], scale[3]
	-- quaternion::getMatrix (lib/irrlicht/include/quaternion.h:L349-L373), then * S (ge_animation.hpp:L51-L58)
	return {
		(1 - 2 * y * y - 2 * z * z) * sx,
		(2 * x * y - 2 * z * w) * sy,
		(2 * x * z + 2 * y * w) * sz,
		loc[1],
		(2 * x * y + 2 * z * w) * sx,
		(1 - 2 * x * x - 2 * z * z) * sy,
		(2 * y * z - 2 * x * w) * sz,
		loc[2],
		(2 * x * z - 2 * y * w) * sx,
		(2 * y * z + 2 * x * w) * sy,
		(1 - 2 * x * x - 2 * y * y) * sz,
		loc[3],
	}
end

function SpmClipMath.mul(a: Affine, b: Affine): Affine
	local out = table.create(12, 0)
	for r = 0, 2 do
		for c = 0, 3 do
			local v = a[r * 4 + 1] * b[c + 1] + a[r * 4 + 2] * b[4 + c + 1] + a[r * 4 + 3] * b[8 + c + 1]
			if c == 3 then
				v += a[r * 4 + 4]
			end
			out[r * 4 + c + 1] = v
		end
	end
	return out
end

-- General affine inverse (3x3 cofactor expansion); the skin matrices use inverse(W_j(bind)) (sp_mesh.cpp:L148-L166).
function SpmClipMath.inverse(m: Affine): Affine
	local a, b, c = m[1], m[2], m[3]
	local d, e, f = m[5], m[6], m[7]
	local g, h, i = m[9], m[10], m[11]
	local co00, co01, co02 = e * i - f * h, f * g - d * i, d * h - e * g
	local det = a * co00 + b * co01 + c * co02
	local inv = 1.0 / det
	local r00, r01, r02 = co00 * inv, (c * h - b * i) * inv, (b * f - c * e) * inv
	local r10, r11, r12 = co01 * inv, (a * i - c * g) * inv, (c * d - a * f) * inv
	local r20, r21, r22 = co02 * inv, (b * g - a * h) * inv, (a * e - b * d) * inv
	local tx, ty, tz = m[4], m[8], m[12]
	return {
		r00,
		r01,
		r02,
		-(r00 * tx + r01 * ty + r02 * tz),
		r10,
		r11,
		r12,
		-(r10 * tx + r11 * ty + r12 * tz),
		r20,
		r21,
		r22,
		-(r20 * tx + r21 * ty + r22 * tz),
	}
end

-- ge_animation.hpp:L193-L242: clamp outside the keyframe range, else lerp loc/scale and slerp rot.
function SpmClipMath.sampleJoint(clip: Clip, frame: number, joint: number): (Math3D.Quat, { number }, { number })
	local first, last = clip[1], clip[#clip]
	local a, b, t = first, first, 0.0
	if frame >= last.frame then
		a, b = last, last
	elseif frame > first.frame then
		for i = 1, #clip - 1 do
			local lo, hi = clip[i], clip[i + 1]
			if frame >= lo.frame and frame < hi.frame then
				a, b = lo, hi
				t = (frame - lo.frame) / (hi.frame - lo.frame)
				break
			end
		end
	end
	local ja, jb = a.joints[joint], b.joints[joint]
	local qa = { x = ja.rot[1], y = ja.rot[2], z = ja.rot[3], w = ja.rot[4] }
	local qb = { x = jb.rot[1], y = jb.rot[2], z = jb.rot[3], w = jb.rot[4] }
	local rot = if t == 0 then qa else Math3D.quatSlerp(qa, qb, t)
	local sa, sb = ja.scale or ONE, jb.scale or ONE
	return rot,
		{ lerp(ja.loc[1], jb.loc[1], t), lerp(ja.loc[2], jb.loc[2], t), lerp(ja.loc[3], jb.loc[3], t) },
		{ lerp(sa[1], sb[1], t), lerp(sa[2], sb[2], t), lerp(sa[3], sb[3], t) }
end

-- Parent-relative joint transform L_j(frame).
function SpmClipMath.jointLocal(clip: Clip, frame: number, joint: number): Affine
	local rot, loc, scale = SpmClipMath.sampleJoint(clip, frame, joint)
	return SpmClipMath.compose(loc, rot, scale)
end

-- Joint-local -> node-frame transforms W_j(frame) for every joint (ge_animation.hpp:L246-L259). `parents` is the
-- 1-based parent index per joint, 0 for the root. Joints are not guaranteed to follow their parents (the thunderbird
-- lists `neck` before `trunk`), so parents are resolved on demand.
function SpmClipMath.jointWorlds(parents: { number }, clip: Clip, frame: number): { Affine }
	local worlds: { Affine } = {}
	local function resolve(j: number): Affine
		local cached = worlds[j]
		if cached ~= nil then
			return cached
		end
		local localMat = SpmClipMath.jointLocal(clip, frame, j)
		local parent = parents[j]
		local world = if parent == 0 then localMat else SpmClipMath.mul(resolve(parent), localMat)
		worlds[j] = world
		return world
	end
	for j = 1, #parents do
		resolve(j)
	end
	return worlds
end

-- S * M * S with S = diag(1, 1, -1), then split into an orthonormal rotation and per-axis scale.
function SpmClipMath.toRoblox(m: Affine): RobloxJoint
	-- Reflect: negate every entry that has exactly one z index.
	local r = {
		m[1],
		m[2],
		-m[3],
		m[5],
		m[6],
		-m[7],
		-m[9],
		-m[10],
		m[11],
	}
	-- Columns of the linear part; their lengths are the scale along the part's own axes.
	local c1 = Math3D.vec3(r[1], r[4], r[7])
	local c2 = Math3D.vec3(r[2], r[5], r[8])
	local c3 = Math3D.vec3(r[3], r[6], r[9])
	local sx, sy = Math3D.len(c1), Math3D.len(c2)
	local u1 = Math3D.normalize(c1)
	local u2 = Math3D.normalize(Math3D.sub(c2, Math3D.scale(u1, Math3D.dot(c2, u1))))
	local u3 = Math3D.cross(u1, u2)
	local sz = Math3D.len(c3)
	return {
		px = m[4],
		py = m[8],
		pz = -m[12],
		rot = { u1.x, u2.x, u3.x, u1.y, u2.y, u3.y, u1.z, u2.z, u3.z },
		sx = sx,
		sy = sy,
		sz = sz,
	}
end

return table.freeze(SpmClipMath)
