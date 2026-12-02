--!strict
-- tests/SwatterVisual.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Swatter skeleton clips, phase-to-frame mapping, target aiming and the swatted-bomb fling
-- (src/items/swatter.cpp:L108-L226, L365-L385; lib/graphics_engine/include/ge_animation.hpp:L193-L260).

local FixedStep = require("../src/shared/sim/FixedStep")
local ItemTuning = require("../src/shared/ItemTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SwatterAnimData = require("../src/shared/items/SwatterAnimData")
local SwatterVisualMath = require("../src/shared/items/SwatterVisualMath")

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local CLIP = SwatterVisualMath.CLIP_SWATTER
local HEAD = 4
local DOWN = FixedStep.timeToTicks(ItemTuning.swatter.SWING_DOWN_SEC)
local UP = FixedStep.timeToTicks(ItemTuning.swatter.SWING_UP_SEC)

local function origin(m: SwatterVisualMath.Affine): Math3D.Vec3
	return Math3D.vec3(m[4], m[8], m[12])
end

-- Where a kart-local STK point ends up for node yaw `deg` about +Y (Irrlicht Euler Y, column-vector math).
local function yawed(p: Math3D.Vec3, deg: number): Math3D.Vec3
	local c, s = math.cos(math.rad(deg)), math.sin(math.rad(deg))
	return Math3D.vec3(c * p.x + s * p.z, p.y, -s * p.x + c * p.z)
end

local function headDirection(frame: number, yawDeg: number): Math3D.Vec3
	local sw = ItemTuning.swatter
	local head = yawed(origin(SwatterVisualMath.jointWorlds(CLIP, frame)[HEAD]), yawDeg)
	return Math3D.vec3(head.x + sw.POS_OFFSET.x, head.y + sw.POS_OFFSET.y, head.z + sw.POS_OFFSET.z)
end

return {
	{
		name = "clip data: both clips are 40 frames long and share the same four joints",
		fn = function()
			assert(#SwatterAnimData.names == 4, "Arm, Hand, Swatter, Swatter.001")
			assert(
				SwatterAnimData.swatter[#SwatterAnimData.swatter].frame == ItemTuning.swatter.ANIM_LAST_FRAME,
				"swing ends at 39"
			)
			assert(
				SwatterAnimData.bombRemoval[#SwatterAnimData.bombRemoval].frame == ItemTuning.swatter.ANIM_LAST_FRAME,
				"bomb clip ends at 39"
			)
			for _, key in SwatterAnimData.swatter do
				assert(#key.joints == 4, "every keyframe poses all four joints")
			end
		end,
	},
	{
		name = "sampling: keyframes are exact, in-between frames slerp rotation and lerp scale, rest pose repeats at frame 39",
		fn = function()
			local at0 = SwatterVisualMath.jointWorlds(CLIP, 0)
			local at39 = SwatterVisualMath.jointWorlds(CLIP, 39)
			local past = SwatterVisualMath.jointWorlds(CLIP, 120)
			for j = 1, 4 do
				for k = 1, 12 do
					assertNear(at39[j][k], at0[j][k], 1e-4, "frame 39 equals frame 0")
					assertNear(past[j][k], at39[j][k], 1e-9, "clamped past the last keyframe")
				end
			end
			-- Head squash keyframes 18 -> 19 (scale 1.5, 0.8, 1.169 -> 1.422, 0.831, 1.143): half way at 18.5.
			local k18 = SwatterVisualMath.toRoblox(SwatterVisualMath.jointWorlds(CLIP, 18)[HEAD])
			assertNear(k18.sx, 1.5, 1e-3, "keyframe 18 head scale x")
			local mid = SwatterVisualMath.toRoblox(SwatterVisualMath.jointWorlds(CLIP, 18.5)[HEAD])
			assertNear(mid.sx, (1.5 + 1.421875) / 2, 2e-3, "head scale x half way")
			assertNear(mid.sy, (0.8 + 0.83125) / 2, 2e-3, "head scale y half way")
			-- Rest pose has no scale.
			local rest = SwatterVisualMath.toRoblox(at0[HEAD])
			assertNear(rest.sx, 1, 1e-4, "rest scale x")
			assertNear(rest.sz, 1, 1e-4, "rest scale z")
		end,
	},
	{
		name = "bomb-removal clip keeps STK's baked-in joint scale (0.8 / 1.3 on z) through the whole clip",
		fn = function()
			local a =
				SwatterVisualMath.toRoblox(SwatterVisualMath.jointWorlds(SwatterVisualMath.CLIP_BOMB_REMOVAL, 0)[3])
			local b =
				SwatterVisualMath.toRoblox(SwatterVisualMath.jointWorlds(SwatterVisualMath.CLIP_BOMB_REMOVAL, 30)[3])
			assertNear(a.sz, 0.8, 1e-3, "joint 3 scale z at frame 0")
			assertNear(b.sz, 0.8, 1e-3, "joint 3 scale z at frame 30")
		end,
	},
	{
		name = "toRoblox reflects z once: pure STK +Z translation becomes -Z and the rotation stays a proper rotation",
		fn = function()
			-- 90 degrees about STK +Y, translated 2 m along +Z.
			local c, s = 0, 1
			local m = { c, 0, s, 0, 0, 1, 0, 0, -s, 0, c, 2 }
			local r = SwatterVisualMath.toRoblox(m)
			assertNear(r.pz, -2, 1e-9, "z negated")
			-- S R_y(+90) S = R_y(-90): rotating Roblox +X gives +Z (CFrame.Angles(0, -90 deg, 0)).
			assertNear(r.rot[7], 1, 1e-9, "r31 = +1")
			assertNear(r.rot[3], -1, 1e-9, "r13 = -1")
			local det = r.rot[1] * (r.rot[5] * r.rot[9] - r.rot[6] * r.rot[8])
				- r.rot[2] * (r.rot[4] * r.rot[9] - r.rot[6] * r.rot[7])
				+ r.rot[3] * (r.rot[4] * r.rot[8] - r.rot[5] * r.rot[7])
			assertNear(det, 1, 1e-9, "right-handed")
		end,
	},
	{
		name = "swatFrame: 0 at swing start, 17.5 on the impact tick in both phases, 39 once the clip ends",
		fn = function()
			local startLeft = 900
			local animToTarget = startLeft - DOWN
			assertNear(
				SwatterVisualMath.swatFrame(ItemTuning.SWATTER_PHASE_TO_TARGET, animToTarget, startLeft),
				0,
				1e-9,
				"start"
			)
			-- The sim flips to FROM_TARGET on the first tick with ticksLeft < animTicks.
			local impactLeft = animToTarget - 1
			assertNear(
				SwatterVisualMath.swatFrame(ItemTuning.SWATTER_PHASE_TO_TARGET, animToTarget, impactLeft),
				17.5,
				1e-9,
				"impact frame (0.175 s at 100 fps)"
			)
			local animFromTarget = impactLeft - UP
			assertNear(
				SwatterVisualMath.swatFrame(ItemTuning.SWATTER_PHASE_FROM_TARGET, animFromTarget, impactLeft),
				17.5,
				1e-9,
				"FROM_TARGET continues from the same frame"
			)
			local previous = -1.0
			for left = impactLeft, impactLeft - UP, -1 do
				local f = SwatterVisualMath.swatFrame(ItemTuning.SWATTER_PHASE_FROM_TARGET, animFromTarget, left)
				assert(f >= previous, "monotonic")
				previous = f
			end
			assertNear(previous, 39, 1e-9, "clamped at the last frame")
			assertNear(
				SwatterVisualMath.swatFrame(ItemTuning.SWATTER_PHASE_AIMING, 0, 500),
				39,
				1e-9,
				"AIMING shows the rest pose"
			)
		end,
	},
	{
		name = "swing: the hand reaches its lowest point at the impact frames and returns to rest",
		fn = function()
			local lowestFrame, lowestY = 0, math.huge
			for f = 0, 39, 0.5 do
				local y = origin(SwatterVisualMath.jointWorlds(CLIP, f)[HEAD]).y
				if y < lowestY then
					lowestY, lowestFrame = y, f
				end
			end
			assert(
				lowestFrame >= 15 and lowestFrame <= 20,
				"head lowest around the squash frames, got " .. tostring(lowestFrame)
			)
			local restY = origin(SwatterVisualMath.jointWorlds(CLIP, 0)[HEAD]).y
			assert(lowestY < restY - 0.3, "the swing actually travels down")
			assertNear(origin(SwatterVisualMath.jointWorlds(CLIP, 39)[HEAD]).y, restY, 1e-3, "back at rest")
		end,
	},
	{
		name = "aim: the swatter head at the impact frame points at targets on the left, right, front and rear",
		fn = function()
			-- STK's own yaw formula plus the swatter geometry leave a systematic residual of up to ~34 degrees
			-- (worst near bearing -60, exact at +30 and +150); the head still always points to the target's side.
			local cases = {
				{ name = "front", bearing = 0.0 },
				{ name = "right", bearing = math.pi / 2 },
				{ name = "rear", bearing = math.pi },
				{ name = "left", bearing = -math.pi / 2 },
				{ name = "front-left", bearing = -math.pi / 4 },
				{ name = "rear-right", bearing = 2.4 },
			}
			for _, case in cases do
				local yaw = SwatterVisualMath.nodeYawDeg(true, case.bearing)
				local head = headDirection(17.5, yaw)
				local flat = Math3D.normalize(Math3D.vec3(head.x, 0, head.z))
				local want = Math3D.vec3(math.sin(case.bearing), 0, math.cos(case.bearing))
				local cosine = Math3D.dot(flat, want)
				assert(cosine > 0.8, string.format("%s: head direction cos = %.3f", case.name, cosine))
			end
		end,
	},
	{
		name = "nodeYawDeg: STK formula 105 + atan2(-z, x), identity 15 + bearing, 0 without a target, -180 for bomb removal",
		fn = function()
			for _, b in { 0.0, 0.7, -1.2, math.pi / 2, 2.9, -2.9 } do
				local direct = SwatterVisualMath.nodeYawDegFromLocal(math.sin(b) * 4, math.cos(b) * 4)
				local viaBearing = SwatterVisualMath.nodeYawDeg(true, b)
				assertNear(direct, viaBearing, 1e-9, "distance independent")
				local expected = 15 + math.deg(b)
				assertNear(((viaBearing - expected + 180) % 360) - 180, 0, 1e-6, "15 deg + bearing modulo 360")
			end
			assertNear(SwatterVisualMath.nodeYawDeg(false, 1.3), 0, 1e-12, "no target resets to 0")
			-- Bearing exactly 0 still counts as a target.
			assertNear(SwatterVisualMath.nodeYawDeg(true, 0), 15, 1e-9, "front target")
			assertNear(SwatterVisualMath.BOMB_NODE_YAW_DEG, -180, 1e-12, "bomb removal pins yaw")
		end,
	},
	{
		name = "frame smoother: fills 4-tick snapshot gaps on the render clock, never goes backwards, restarts with the clip",
		fn = function()
			local sm = SwatterVisualMath.newFrameSmoother()
			local fps = ItemTuning.swatter.ANIM_FPS
			local now = 0.0
			local previous = -1.0
			local distinct: { [number]: boolean } = {}
			-- 30 Hz snapshots (4 ticks = 3.33 frames) rendered at 120 Hz.
			for snap = 0, 9 do
				local sampleFrame = snap * 4 * FixedStep.FIXED_DT * fps
				for _ = 1, 4 do
					local f = SwatterVisualMath.smoothFrame(sm, now, sampleFrame, fps)
					assert(f >= previous - 1e-9, "monotonic")
					assert(f <= sampleFrame + 3.4, "never runs more than one snapshot gap ahead")
					distinct[math.floor(f * 1000)] = true
					previous = f
					now += 1 / 120
				end
			end
			local count = 0
			for _ in distinct do
				count += 1
			end
			assert(count >= 30, "far finer than the 10 snapshot steps, got " .. tostring(count))
			-- Clip restart (a new swing): jumps back to the new sample.
			local restart = SwatterVisualMath.smoothFrame(sm, now, 0, fps)
			assertNear(restart, 0, 1e-9, "restart at frame 0")
			-- Clamped at the last frame.
			local end39 = SwatterVisualMath.smoothFrame(sm, now + 5, 39, fps)
			assertNear(end39, 39, 1e-9, "clamped")
		end,
	},
	{
		name = "bombFrame: 25 fps over the 192-tick removal, knock-off window at frames 32.5-35",
		fn = function()
			local total = FixedStep.timeToTicks(ItemTuning.swatter.BOMB_REMOVE_SEC)
			assert(total == 192, "1.6 s = 192 ticks")
			assertNear(SwatterVisualMath.bombFrame(total), 0, 1e-9, "start")
			assertNear(SwatterVisualMath.bombFrame(total - 156), 32.5, 1e-9, "fling starts after 1.3 s")
			assertNear(SwatterVisualMath.bombFrame(total - 168), 35, 1e-9, "bomb hidden after 1.4 s")
			assertNear(SwatterVisualMath.bombFrame(0), 39, 1e-9, "clamped to the last frame")
		end,
	},
	{
		name = "bombFlingPose: still until 32.5, then slides left and tilts monotonically, hidden from 35",
		fn = function()
			local still = SwatterVisualMath.bombFlingPose(10)
			assert(still.visible and still.offsetXMeters == 0 and still.tiltRobloxRad == 0, "stays on the kart")
			local previous = SwatterVisualMath.bombFlingPose(32.5)
			assert(previous.visible and previous.offsetXMeters == 0, "starts at the origin")
			local f = 32.6
			while f < 35 do
				local pose = SwatterVisualMath.bombFlingPose(f)
				assert(pose.visible, "visible before 35")
				assert(pose.offsetXMeters < previous.offsetXMeters, "keeps moving along -X")
				assert(pose.tiltRobloxRad > previous.tiltRobloxRad, "tilt keeps growing")
				previous = pose
				f += 0.1
			end
			assertNear(previous.offsetXMeters, -2.4, 0.11, "almost 2.5 m left")
			-- Irrlicht tilts by degrees, not radians: 2.5 degrees at the end.
			assertNear(math.deg(previous.tiltRobloxRad), 2.4, 0.11, "almost 2.5 degrees")
			assert(not SwatterVisualMath.bombFlingPose(35).visible, "hidden at frame 35")
			assert(not SwatterVisualMath.bombFlingPose(39).visible, "stays hidden")
		end,
	},
	{
		name = "fling latch: samples every 4 ticks still show every fling frame on the render clock",
		fn = function()
			local latch = SwatterVisualMath.newFlingLatch()
			local total = FixedStep.timeToTicks(ItemTuning.swatter.BOMB_REMOVE_SEC)
			local now = 10.0
			local inWindow = 0
			local previous = -1.0
			local lastShown: number? = nil
			for tick = 0, total, 4 do
				local ticksLeft = total - tick
				-- Render at 60 Hz between 30 Hz snapshots.
				for _ = 1, 2 do
					local frame = SwatterVisualMath.stepFlingLatch(latch, now, true, ticksLeft)
					if frame ~= nil then
						assert(frame >= previous, "frame never goes backwards")
						previous = frame
						lastShown = frame
						if frame >= 32.5 then
							inWindow += 1
						end
					end
					now += 1 / 60
				end
			end
			assert(inWindow >= 4, "the 0.1 s fling is drawn over several render frames, got " .. tostring(inWindow))
			assert(lastShown ~= nil and lastShown < 35, "last drawn frame is before the hide frame")
		end,
	},
	{
		name = "fling latch: a snapshot that jumps past the whole fling cannot skip it",
		fn = function()
			local latch = SwatterVisualMath.newFlingLatch()
			local now = 0.0
			local total = FixedStep.timeToTicks(ItemTuning.swatter.BOMB_REMOVE_SEC)
			-- Seen at frame ~20, then one snapshot already past frame 36 (ticksLeft 10).
			local first = SwatterVisualMath.stepFlingLatch(latch, now, true, total - 96)
			assert(first ~= nil, "bomb drawn")
			now += 1 / 60
			local drawnInWindow = 0
			for _ = 1, 40 do
				local frame = SwatterVisualMath.stepFlingLatch(latch, now, true, 10)
				if frame ~= nil and frame >= 32.5 then
					drawnInWindow += 1
				end
				now += 1 / 60
			end
			assert(drawnInWindow >= 4, "fling still animates over time, drew " .. tostring(drawnInWindow))
		end,
	},
	{
		name = "fling latch: finishes if the swatter vanishes late, cancels if it vanishes early, and re-arms",
		fn = function()
			local total = FixedStep.timeToTicks(ItemTuning.swatter.BOMB_REMOVE_SEC)
			-- Vanishes at frame ~33 (ticksLeft 36 -> frame 32.5): the fling plays out.
			local late = SwatterVisualMath.newFlingLatch()
			local now = 0.0
			assert(SwatterVisualMath.stepFlingLatch(late, now, true, total - 150) ~= nil, "drawn")
			local shown = 0
			for _ = 1, 30 do
				now += 1 / 60
				if SwatterVisualMath.stepFlingLatch(late, now, false, nil) ~= nil then
					shown += 1
				end
			end
			assert(shown >= 3 and shown < 30, "late vanish still completes the fling, drew " .. tostring(shown))
			assert(late.anchorSec == nil and not late.done, "latch finished and idle again")
			-- Early vanish: no ghost bomb.
			local early = SwatterVisualMath.newFlingLatch()
			assert(SwatterVisualMath.stepFlingLatch(early, 0, true, total - 30) ~= nil, "drawn")
			assert(SwatterVisualMath.stepFlingLatch(early, 1 / 60, false, nil) == nil, "cancelled")
			assert(early.anchorSec == nil, "cancelled latch is reset")
			-- A finished latch re-arms once the swatter is gone, then handles the next bomb.
			assert(SwatterVisualMath.stepFlingLatch(late, 5, false, nil) == nil, "still idle")
			assert(not late.done, "re-armed")
			assert(SwatterVisualMath.stepFlingLatch(late, 6, true, total) ~= nil, "next removal draws again")
		end,
	},
	{
		name = "rest pose: clip frame 0 (shown on attach) equals the AIMING frame 39",
		fn = function()
			-- swatter.cpp / attachment.cpp:L594-L595 show frame 0 on attach; the port shows frame 39 while AIMING.
			-- They must be the same pose or the swatter would snap when it is first attached.
			local first = SwatterVisualMath.jointWorlds(CLIP, 0)
			local last = SwatterVisualMath.jointWorlds(CLIP, ItemTuning.swatter.ANIM_LAST_FRAME)
			assert(#first == #last and #first > 0, "same joint count")
			for j = 1, #first do
				for i = 1, 12 do
					assertNear(first[j][i], last[j][i], 1e-6, string.format("joint %d element %d", j, i))
				end
			end
			assertNear(SwatterVisualMath.swatFrame(ItemTuning.SWATTER_PHASE_AIMING, 0, 1200), 39, 1e-9, "AIMING frame")
		end,
	},
}
