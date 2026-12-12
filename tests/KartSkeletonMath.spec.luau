--!strict
-- tests/KartSkeletonMath.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local KartAnimMath = require("../src/shared/kart/KartAnimMath")
local KartSkeletonMath = require("../src/shared/kart/KartSkeletonMath")

local KARTS = {
	"adiumy",
	"amanda",
	"beastie",
	"emule",
	"gavroche",
	"gnu",
	"hexley",
	"kiki",
	"konqi",
	"nolok",
	"pidgin",
	"puffy",
	"sara_the_racer",
	"sara_the_wizard",
	"suzanne",
	"tux",
	"wilber",
	"xue",
}

local function load(id: string): KartSkeletonMath.Data
	local data = (require :: any)("../src/shared/kart/skeleton/" .. id)
	return data :: KartSkeletonMath.Data
end

local tux = load("tux")

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

-- rotation + translation pose algebra (rotation matrices avoided: quaternions only)
type Pose = { q: { number }, t: { number } }

local function qnorm(q: { number }): { number }
	local n = math.sqrt(q[1] * q[1] + q[2] * q[2] + q[3] * q[3] + q[4] * q[4])
	return { q[1] / n, q[2] / n, q[3] / n, q[4] / n }
end

local function poseMul(a: Pose, b: Pose): Pose
	local rx, ry, rz = KartSkeletonMath.qrotate(a.q, b.t[1], b.t[2], b.t[3])
	return {
		q = qnorm(KartSkeletonMath.qmul(a.q, b.q)),
		t = { a.t[1] + rx, a.t[2] + ry, a.t[3] + rz },
	}
end

local function poseInverse(a: Pose): Pose
	local inv = KartSkeletonMath.qconj(a.q)
	local x, y, z = KartSkeletonMath.qrotate(inv, a.t[1], a.t[2], a.t[3])
	return { q = inv, t = { -x, -y, -z } }
end

local function angleBetween(a: { number }, b: { number }): number
	local d = math.abs(a[1] * b[1] + a[2] * b[2] + a[3] * b[3] + a[4] * b[4])
	return 2 * math.acos(math.min(1, d))
end

local function stepState(
	state: KartAnimMath.State,
	anim: KartAnimMath.KartAnim,
	overrides: { [string]: any },
	seconds: number
)
	local base: KartAnimMath.StepInput = {
		steer = 0,
		speedMps = 20,
		skidTier = 0,
		onGround = true,
		takeoffVyMps = nil,
		landingVyMps = nil,
		gravity = 9.80665,
		finished = false,
		finishedAsWinner = false,
		nitro = false,
		lookBack = false,
		hit = false,
	}
	for k, v in overrides do
		(base :: any)[k] = v
	end
	for _ = 1, math.floor(seconds * 60 + 0.5) do
		KartAnimMath.step(state, anim, base, 1 / 60)
	end
end

local function animOf(data: KartSkeletonMath.Data, okWinLose: boolean): KartAnimMath.KartAnim
	local groups: { [string]: KartAnimMath.Group } = {}
	if data.driver ~= nil then
		groups.driver = {
			parts = data.driver.parts,
			ok = { steer = true, win = okWinLose, lose = okWinLose, jump = true },
			pivot = data.driver.pivot,
			samples = {},
		}
	end
	return { fps = data.fps, frames = data.frames, groups = groups }
end

return {
	{
		name = "Bone.Transform equals restLocal^-1 * animLocal when the importer keeps the node frame",
		fn = function()
			local rest: Pose = { q = qnorm({ 0.1, 0.4, -0.2, 0.9 }), t = { 0.3, 0.5, -0.1 } }
			local anim: Pose = { q = qnorm({ -0.3, 0.2, 0.5, 0.7 }), t = { 0.35, 0.45, -0.05 } }
			local delta = poseMul(poseInverse(rest), anim)
			local qx, qy, qz, qw, tx, ty, tz = KartSkeletonMath.boneTransform(
				0,
				0,
				0,
				1,
				delta.q[1],
				delta.q[2],
				delta.q[3],
				delta.q[4],
				delta.t[1],
				delta.t[2],
				delta.t[3]
			)
			assertNear(qx, delta.q[1], 1e-9, "qx")
			assertNear(qy, delta.q[2], 1e-9, "qy")
			assertNear(qz, delta.q[3], 1e-9, "qz")
			assertNear(qw, delta.q[4], 1e-9, "qw")
			assertNear(tx, delta.t[1], 1e-9, "tx")
			assertNear(ty, delta.t[2], 1e-9, "ty")
			assertNear(tz, delta.t[3], 1e-9, "tz")
		end,
	},
	{
		name = "Bone.Transform reproduces the animated pose of a chain whatever frame the importer chose per bone",
		fn = function()
			-- Two joints (parent p, child c). The importer re-orients each bone frame by a fixed rotation Q:
			-- boneFrame = flip * nodeFrame * Q. Posing with Q^-1 * d * Q must land on the same world pose as the node chain.
			local flip = KartSkeletonMath.FLIP_Y180
			local restP: Pose = { q = qnorm({ 0.2, -0.1, 0.3, 0.9 }), t = { 0, 0.2, 0 } }
			local restC: Pose = { q = qnorm({ -0.4, 0.1, 0.0, 0.9 }), t = { 0.1, 0.3, 0.05 } }
			local animP: Pose = { q = qnorm({ 0.5, 0.2, -0.1, 0.8 }), t = { 0.02, 0.21, 0 } }
			local animC: Pose = { q = qnorm({ 0.0, 0.6, 0.3, 0.7 }), t = { 0.12, 0.28, 0.1 } }
			local qP = qnorm({ 0.3, 0.7, -0.2, 0.6 })
			local qC = qnorm({ -0.5, 0.2, 0.4, 0.7 })
			local zero = { q = { 0, 0, 0, 1 }, t = { 0, 0, 0 } } :: Pose

			-- node worlds
			local nodeRestP = restP
			local nodeRestC = poseMul(restP, restC)
			local nodeAnimP = animP
			local nodeAnimC = poseMul(animP, animC)

			-- Q from the node and bone world rotations (what KartAnimator measures at bind time)
			local boneRestP = KartSkeletonMath.qmul(flip, KartSkeletonMath.qmul(nodeRestP.q, qP))
			local boneRestC = KartSkeletonMath.qmul(flip, KartSkeletonMath.qmul(nodeRestC.q, qC))
			local measuredP = KartSkeletonMath.correction(nodeRestP.q, boneRestP, flip)
			local measuredC = KartSkeletonMath.correction(nodeRestC.q, boneRestC, flip)
			assertNear(angleBetween(measuredP, qP), 0, 1e-6, "Q of parent recovered")
			assertNear(angleBetween(measuredC, qC), 0, 1e-6, "Q of child recovered")

			-- Roblox composition: bone world = parent bone world * CFrame * Transform, CFrame = Qp^-1 * local * Qc
			local function boneLocal(parentQ: { number }?, nodeLocal: Pose, q: { number }): Pose
				local pInv = if parentQ then KartSkeletonMath.qconj(parentQ) else { 0, 0, 0, 1 }
				local rotated = KartSkeletonMath.qmul(KartSkeletonMath.qmul(pInv, nodeLocal.q), q)
				local px, py, pz = KartSkeletonMath.qrotate(pInv, nodeLocal.t[1], nodeLocal.t[2], nodeLocal.t[3])
				return { q = qnorm(rotated), t = { px, py, pz } }
			end
			local cfP = boneLocal(nil, restP, qP)
			local cfC = boneLocal(qP, restC, qC)

			local function transformFor(rest: Pose, anim: Pose, q: { number }): Pose
				local d = poseMul(poseInverse(rest), anim)
				local qx, qy, qz, qw, tx, ty, tz = KartSkeletonMath.boneTransform(
					q[1],
					q[2],
					q[3],
					q[4],
					d.q[1],
					d.q[2],
					d.q[3],
					d.q[4],
					d.t[1],
					d.t[2],
					d.t[3]
				)
				return { q = { qx, qy, qz, qw }, t = { tx, ty, tz } }
			end
			local tP = transformFor(restP, animP, qP)
			local tC = transformFor(restC, animC, qC)

			local worldP = poseMul(poseMul(zero, cfP), tP)
			local worldC = poseMul(poseMul(worldP, cfC), tC)

			-- expected: node chain world * Q (the bone frame rotation) -- compare positions and node-relative rotation
			for i, pair in { { worldP, nodeAnimP, qP }, { worldC, nodeAnimC, qC } } do
				local got: Pose = pair[1] :: any
				local want: Pose = pair[2] :: any
				local q = pair[3] :: { number }
				assertNear(got.t[1], want.t[1], 1e-6, "pos x " .. i)
				assertNear(got.t[2], want.t[2], 1e-6, "pos y " .. i)
				assertNear(got.t[3], want.t[3], 1e-6, "pos z " .. i)
				local wantRot = KartSkeletonMath.qmul(want.q, q)
				assertNear(angleBetween(got.q, wantRot), 0, 1e-6, "rotation " .. i)
			end
		end,
	},
	{
		name = "restWorldQuats resolves a joint listed before its parent",
		fn = function()
			local s = math.sqrt(0.5)
			local joints = {
				{ "child", 2, 0, 0, 0, 1, 0, 0, 0 },
				{ "parent", 0, 0, s, 0, s, 0, 0, 0 }, -- 90 degrees about Y
			}
			local world = KartSkeletonMath.restWorldQuats(joints)
			assertNear(angleBetween(world[1], world[2]), 0, 1e-9, "identity child inherits the parent rotation")
			assertNear(angleBetween(world[2], { 0, s, 0, s }), 0, 1e-9, "parent")
		end,
	},
	{
		name = "quatFromMatrix round-trips rotations in every branch",
		fn = function()
			for _, q in
				{
					{ 0, 0, 0, 1 },
					{ 1, 0, 0, 0 },
					{ 0, 1, 0, 0 },
					{ 0, 0, 1, 0 },
					qnorm({ 0.3, -0.5, 0.2, 0.1 }),
					qnorm({ 0.1, 0.2, 0.9, 0.3 }),
				}
			do
				local x, y, z, w = q[1], q[2], q[3], q[4]
				local got = KartSkeletonMath.quatFromMatrix(
					1 - 2 * y * y - 2 * z * z,
					2 * x * y - 2 * z * w,
					2 * x * z + 2 * y * w,
					2 * x * y + 2 * z * w,
					1 - 2 * x * x - 2 * z * z,
					2 * y * z - 2 * x * w,
					2 * x * z - 2 * y * w,
					2 * y * z + 2 * x * w,
					1 - 2 * x * x - 2 * y * y
				)
				assertNear(angleBetween(got, q), 0, 1e-7, "round trip")
			end
		end,
	},
	{
		name = "sampleTrack clamps at both ends and interpolates between keys",
		fn = function()
			local half = math.sqrt(0.5)
			-- identity at frame 10, 90 degrees about Y + 1 stud in x at frame 20
			local track = { 10, 0, 0, 0, 1, 0, 0, 0, 20, 0, half, 0, half, 1, 0, 0 }
			local out: { number } = {}
			KartSkeletonMath.sampleTrack(track, 0, out, 0)
			assertNear(out[4], 1, 1e-9, "clamped low rotation")
			assertNear(out[5], 0, 1e-9, "clamped low translation")
			KartSkeletonMath.sampleTrack(track, 99, out, 0)
			assertNear(out[2], half, 1e-9, "clamped high rotation")
			assertNear(out[5], 1, 1e-9, "clamped high translation")
			KartSkeletonMath.sampleTrack(track, 15, out, 0)
			assertNear(
				angleBetween({ out[1], out[2], out[3], out[4] }, { 0, 0, 0, 1 }),
				math.rad(45),
				1e-6,
				"slerp midpoint is 45 degrees"
			)
			assertNear(out[5], 0.5, 1e-9, "translation midpoint")
			KartSkeletonMath.sampleTrack({}, 5, out, 7)
			assertNear(out[11], 1, 1e-9, "empty track is identity (offset write)")
		end,
	},
	{
		name = "steering strip: left <-> straight <-> right frames blend smoothly",
		fn = function()
			local frames = tux.frames
			local left, straight, right = frames["left"], frames["straight"], frames["right"]
			assertNear(
				KartSkeletonMath.frameFor("drive", -1, 0, frames, tux.fps, false) :: number,
				left,
				1e-9,
				"full left"
			)
			assertNear(
				KartSkeletonMath.frameFor("drive", 0, 0, frames, tux.fps, false) :: number,
				straight,
				1e-9,
				"straight"
			)
			assertNear(
				KartSkeletonMath.frameFor("drive", 1, 0, frames, tux.fps, false) :: number,
				right,
				1e-9,
				"full right"
			)
			assertNear(
				KartSkeletonMath.frameFor("drive", 0.5, 0, frames, tux.fps, false) :: number,
				(straight + right) / 2,
				1e-9,
				"half right"
			)

			-- the head joint turns monotonically from straight towards the right pose as the steer grows
			local head = 0
			for i, j in tux.joints do
				if j[1] == "Head" then
					head = i
				end
			end
			assert(head > 0 and tux.tracks[head] ~= nil, "tux Head is animated")
			local rest = { 0, 0, 0, 1 }
			local previous = 0
			for _, steer in { 0, 0.25, 0.5, 0.75, 1 } do
				local frame = KartSkeletonMath.frameFor("drive", steer, 0, frames, tux.fps, false) :: number
				local out: { number } = {}
				KartSkeletonMath.sampleTrack(tux.tracks[head], frame, out, 0)
				local ang = angleBetween({ out[1], out[2], out[3], out[4] }, rest)
				assert(ang + 1e-9 >= previous, "head angle grows with steer")
				previous = ang
			end
			assert(previous > math.rad(5), "full steer turns the head")
		end,
	},
	{
		name = "backing up uses the backpedal strip when the kart has one",
		fn = function()
			local data = load("beastie")
			local f = KartSkeletonMath.frameFor("drive", 0, 0, data.frames, data.fps, true)
			assertNear(f :: number, data.frames["backpedal"], 1e-9, "backpedal straight")
			local forward = KartSkeletonMath.frameFor("drive", 0, 0, data.frames, data.fps, false)
			assertNear(forward :: number, data.frames["straight"], 1e-9, "forward straight")
		end,
	},
	{
		name = "win then lose clips: start frame, loop and finish latch",
		fn = function()
			local anim = animOf(tux, true)
			local winState = KartAnimMath.newState(anim)
			stepState(winState, anim, { finished = true, finishedAsWinner = true }, 1 / 60)
			assert(winState.mode == "win", "finish as winner enters win")
			local startFrame =
				KartSkeletonMath.frameFor(winState.mode, winState.steer, 0, tux.frames, tux.fps, false) :: number
			assertNear(startFrame, tux.frames["start-winning"], 1e-9, "win clip starts at start-winning")
			-- 20 s later the clip is looping inside [start-winning-loop, end-winning]
			stepState(winState, anim, { finished = true, finishedAsWinner = true }, 20)
			local looped = KartSkeletonMath.frameFor(
				winState.mode,
				winState.steer,
				winState.clipTime,
				tux.frames,
				tux.fps,
				false
			) :: number
			assert(
				looped >= tux.frames["start-winning-loop"] and looped <= tux.frames["end-winning"],
				"win loops inside the loop range"
			)

			local loseState = KartAnimMath.newState(anim)
			stepState(loseState, anim, { finished = true, finishedAsWinner = false }, 1 / 60)
			assert(loseState.mode == "lose", "finish as loser enters lose")
			local loseFrame =
				KartSkeletonMath.frameFor(loseState.mode, loseState.steer, 0, tux.frames, tux.fps, false) :: number
			assertNear(loseFrame, tux.frames["start-losing"], 1e-9, "lose clip starts at start-losing")
			-- the finish latch ignores later input
			stepState(loseState, anim, { finished = false, finishedAsWinner = true }, 1)
			assert(loseState.mode == "lose", "mode stays latched")
		end,
	},
	{
		name = "jump -> drive transition blends from the pose on screen",
		fn = function()
			local anim = animOf(tux, true)
			local state = KartAnimMath.newState(anim)
			local pose = KartSkeletonMath.newPose(tux)
			-- take off with enough vertical speed for a jump animation, fly for 0.6 s
			stepState(state, anim, { onGround = false, takeoffVyMps = 8 }, 1 / 60)
			assert(state.mode == "jump", "jump mode entered")
			stepState(state, anim, { onGround = false }, 0.6)
			KartSkeletonMath.update(pose, tux, state, false)
			local shown = table.clone(pose.out)
			-- land: one step flips to drive with a blend
			stepState(state, anim, { onGround = true, landingVyMps = 3 }, 1 / 60)
			assert(state.mode == "drive" and state.blendFrom ~= nil, "blend started on landing")
			KartSkeletonMath.update(pose, tux, state, false)
			local worst = 0
			for _, j in pose.animated do
				local o = (j - 1) * 7
				worst = math.max(
					worst,
					angleBetween(
						{ pose.out[o + 1], pose.out[o + 2], pose.out[o + 3], pose.out[o + 4] },
						{ shown[o + 1], shown[o + 2], shown[o + 3], shown[o + 4] }
					)
				)
			end
			assert(worst < math.rad(12), "first blended frame stays close to the jump pose: " .. math.deg(worst))
			-- after the transition time the pose is the plain steering pose
			stepState(state, anim, {}, KartAnimMath.JUMP_TRANSITION_SEC + 0.1)
			KartSkeletonMath.update(pose, tux, state, false)
			assert(state.blendFrom == nil, "blend finished")
			for _, j in pose.animated do
				local o = (j - 1) * 7
				local target: { number } = {}
				KartSkeletonMath.sampleTrack(tux.tracks[j], tux.frames["straight"], target, 0)
				assertNear(
					angleBetween(
						{ pose.out[o + 1], pose.out[o + 2], pose.out[o + 3], pose.out[o + 4] },
						{ target[1], target[2], target[3], target[4] }
					),
					0,
					1e-6,
					"back on the steering pose"
				)
			end
		end,
	},
	{
		name = "changed flags only mark joints that moved",
		fn = function()
			local anim = animOf(tux, true)
			local state = KartAnimMath.newState(anim)
			local pose = KartSkeletonMath.newPose(tux)
			stepState(state, anim, { steer = 0 }, 1)
			KartSkeletonMath.update(pose, tux, state, false)
			KartSkeletonMath.update(pose, tux, state, false)
			for _, j in pose.animated do
				assert(pose.changed[j] == false, "steady state flags nothing")
			end
			stepState(state, anim, { steer = 1 }, 0.5)
			KartSkeletonMath.update(pose, tux, state, false)
			local anyMoved = false
			for _, j in pose.animated do
				anyMoved = anyMoved or pose.changed[j]
			end
			assert(anyMoved, "steering moves some joint")
		end,
	},
	{
		name = "unrigged fallback: no tracks keeps bones at rest and win/lose fall back to the procedural hop",
		fn = function()
			local bare: KartSkeletonMath.Data = {
				fps = 25,
				frames = {},
				joints = { { "Root", 0, 0, 0, 0, 1, 0, 0, 0 } },
				parts = { Body_0 = { 1 } },
				tracks = {},
				driver = { parts = { "Body_0" }, pivot = { 0, 0.5, 0 } },
			}
			assert(not KartSkeletonMath.hasClip(bare.frames, "win"), "no win clip")
			local pose = KartSkeletonMath.newPose(bare)
			local anim = animOf(bare, false)
			local state = KartAnimMath.newState(anim)
			stepState(state, anim, { finished = true, finishedAsWinner = true }, 0.4)
			KartSkeletonMath.update(pose, bare, state, false)
			assert(#pose.animated == 0, "nothing to animate")
			assertNear(pose.out[4], 1, 1e-9, "bone stays at bind pose")
			-- the driver group still hops procedurally
			local driverPose = state.poses.driver
			assert(
				math.abs(driverPose[6]) > 1e-4 or math.abs(driverPose[1]) > 1e-4,
				"procedural win hop moves the driver"
			)
		end,
	},
	{
		name = "fromDecoded converts add-on JSON (string keys) to the generated-module shape",
		fn = function()
			local decoded = {
				fps = 25,
				frames = { left = 0, straight = 10, right = 20 },
				joints = { { "A", 0, 0, 0, 0, 1, 0, 0, 0 }, { "B", 1, 0, 0, 0, 1, 0.1, 0, 0 } },
				parts = { Driver = { 1, 2 } },
				tracks = { ["2"] = { 0, 0, 0, 0, 1, 0, 0, 0, 20, 0, 0.1, 0, 0.995, 0, 0, 0 } },
				driver = { parts = { "Driver" }, pivot = { 0, 0.4, 0 } },
			}
			local data = KartSkeletonMath.fromDecoded(decoded)
			assert(data ~= nil, "decoded")
			local d = data :: KartSkeletonMath.Data
			assert(d.tracks[2] ~= nil and d.tracks["2" :: any] == nil, "numeric track keys")
			assert(d.driver ~= nil and d.driver.parts[1] == "Driver", "driver kept")
			assert(KartSkeletonMath.fromDecoded({}) == nil, "garbage rejected")
		end,
	},
	{
		name = "every generated kart skeleton is internally consistent",
		fn = function()
			for _, id in KARTS do
				local data = load(id)
				local count = #data.joints
				assert(count > 0, id .. " has joints")
				for i, j in data.joints do
					assert(type(j[1]) == "string", id .. " joint name")
					local parent = j[2] :: number
					assert(parent >= 0 and parent <= count and parent ~= i, id .. " parent index in range")
					local qlen = math.sqrt(j[3] * j[3] + j[4] * j[4] + j[5] * j[5] + j[6] * j[6])
					assertNear(qlen, 1, 1e-4, id .. " rest quaternion normalized")
				end
				for part, list in data.parts do
					local inPart: { [number]: boolean } = {}
					for _, idx in list do
						assert(idx >= 1 and idx <= count, id .. "/" .. part .. " joint index in range")
						inPart[idx] = true
					end
					-- every ancestor of a part joint is part of the part, so a Transform chain reaches the root
					for _, idx in list do
						local parent = data.joints[idx][2] :: number
						assert(
							parent == 0 or inPart[parent],
							id .. "/" .. part .. " includes the ancestors of joint " .. idx
						)
					end
				end
				for idx, flat in data.tracks do
					assert(idx >= 1 and idx <= count, id .. " track joint index")
					assert(#flat % 8 == 0 and #flat >= 16, id .. " track rows")
					local last = -math.huge
					for r = 0, #flat // 8 - 1 do
						local o = r * 8
						assert(flat[o + 1] > last, id .. " track frames ascend")
						last = flat[o + 1]
						local len = math.sqrt(flat[o + 2] ^ 2 + flat[o + 3] ^ 2 + flat[o + 4] ^ 2 + flat[o + 5] ^ 2)
						assertNear(len, 1, 2e-3, id .. " delta quaternion normalized")
						assert(flat[o + 5] >= -1e-6, id .. " delta quaternion keeps w >= 0")
					end
				end
				for _, key in { "left", "straight", "right" } do
					assert(data.frames[key] ~= nil, id .. " has the " .. key .. " frame")
				end
				if data.driver ~= nil then
					for _, name in data.driver.parts do
						assert(data.parts[name] ~= nil, id .. " driver part " .. name .. " is a skinned part")
					end
				end
			end
		end,
	},
	{
		name = "every kart with a win clip poses cleanly through win, lose and jump (no NaN, no collapsed quaternion)",
		fn = function()
			for _, id in KARTS do
				local data = load(id)
				local pose = KartSkeletonMath.newPose(data)
				local anim = animOf(data, true)
				for _, scenario in
					{
						{ finished = true, finishedAsWinner = true },
						{ finished = true, finishedAsWinner = false },
						{ onGround = false, takeoffVyMps = 9 },
					}
				do
					local state = KartAnimMath.newState(anim)
					for _ = 1, 60 * 6 do
						KartAnimMath.step(state, anim, {
							steer = 0.3,
							speedMps = 15,
							skidTier = 0,
							onGround = scenario.onGround ~= false,
							takeoffVyMps = scenario.takeoffVyMps,
							landingVyMps = nil,
							gravity = 9.80665,
							finished = scenario.finished == true,
							finishedAsWinner = scenario.finishedAsWinner == true,
							nitro = false,
							lookBack = false,
							hit = false,
						}, 1 / 60)
						KartSkeletonMath.update(pose, data, state, false)
						for _, j in pose.animated do
							local o = (j - 1) * 7
							local len = 0
							for k = 1, 4 do
								local v = pose.out[o + k]
								assert(v == v, id .. " NaN in pose")
								len += v * v
							end
							assertNear(math.sqrt(len), 1, 1e-3, id .. " pose quaternion stays normalized")
							for k = 5, 7 do
								local v = pose.out[o + k]
								assert(v == v and math.abs(v) < 1000, id .. " finite translation")
							end
						end
					end
				end
			end
		end,
	},
	{
		name = "skeleton update is cheap enough for 12 karts at 60 fps",
		fn = function()
			local data = load("beastie") -- the heaviest rig (99 bones, dense keyframes)
			local anim = animOf(data, true)
			local states, poses = {}, {}
			for i = 1, 12 do
				states[i] = KartAnimMath.newState(anim)
				poses[i] = KartSkeletonMath.newPose(data)
			end
			local started = os.clock()
			for frame = 1, 300 do
				for i = 1, 12 do
					KartAnimMath.step(states[i], anim, {
						steer = math.sin(frame / 20 + i),
						speedMps = 20,
						skidTier = 0,
						onGround = true,
						takeoffVyMps = nil,
						landingVyMps = nil,
						gravity = 9.80665,
						finished = false,
						finishedAsWinner = false,
						nitro = false,
						lookBack = false,
						hit = false,
					}, 1 / 60)
					KartSkeletonMath.update(poses[i], data, states[i], false)
				end
			end
			local perKartUs = (os.clock() - started) / (300 * 12) * 1e6
			print(
				string.format(
					"  KartSkeletonMath.update: %.1f us per kart-frame (12 karts x 300 frames, beastie)",
					perKartUs
				)
			)
			assert(perKartUs < 400, "skeleton update too slow: " .. perKartUs .. " us")
		end,
	},
}
