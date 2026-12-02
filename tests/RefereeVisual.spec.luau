--!strict
-- tests/RefereeVisual.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Thunderbird referee animation: loop frames, wing bones, traffic-light motion and start placement
-- (src/graphics/referee.cpp:L82-L93, L154-L185, L315-L324; sp_mesh.cpp:L148-L166).

local RefereeAnimData = require("../src/shared/items/RefereeAnimData")
local RefereeVisualMath = require("../src/shared/race/RefereeVisualMath")
local SpmClipMath = require("../src/shared/items/SpmClipMath")

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local function finite(v: number): boolean
	return v == v and v > -math.huge and v < math.huge
end

local rig = RefereeVisualMath.newRig()
local function boneIndex(name: string): number
	local i = table.find(rig.boneNames, name)
	assert(i ~= nil, "no bone " .. name)
	return i
end

local function identityError(m: { number }): number
	local ident = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 }
	local worst = 0.0
	for i = 1, 12 do
		worst = math.max(worst, math.abs(m[i] - ident[i]))
	end
	return worst
end

local function affineDistance(a: { number }, b: { number }): number
	local worst = 0.0
	for i = 1, 12 do
		worst = math.max(worst, math.abs(a[i] - b[i]))
	end
	return worst
end

return {
	{
		name = "start loop wraps 265 -> 290 at 25 fps (1 s) like Irrlicht's looping node",
		fn = function()
			assertNear(RefereeVisualMath.startFrame(0), 265, 1e-9, "starts on the first frame")
			assertNear(RefereeVisualMath.startFrame(0.4), 275, 1e-9, "10 frames after 0.4 s")
			assertNear(
				RefereeVisualMath.startFrame(1.0),
				290,
				1e-9,
				"the end frame is shown, not wrapped, at exactly 1 s"
			)
			assertNear(RefereeVisualMath.startFrame(1.04), 266, 1e-9, "wraps back to the start")
			assertNear(RefereeVisualMath.startFrame(7.2), 265 + (7.2 * 25) % 25, 1e-6, "periodic")
			for i = 0, 3000 do
				local f = RefereeVisualMath.startFrame(i / 540)
				assert(finite(f) and f >= 265 and f <= 290, "frame stays in the loop")
			end
			assertNear(RefereeVisualMath.startFrame(-5), 265, 1e-9, "negative time clamps")
		end,
	},
	{
		name = "rescue loop is 625 -> 700 with a 3 s period (referee.cpp:L319-L323)",
		fn = function()
			assertNear(RefereeVisualMath.rescueFrame(0), 625, 1e-9, "start")
			assertNear(RefereeVisualMath.rescueFrame(1.5), 662.5, 1e-9, "half way")
			assertNear(RefereeVisualMath.rescueFrame(3.0), 625, 1e-9, "wraps after 3 s")
			assertNear(RefereeVisualMath.rescueFrame(4.5), 662.5, 1e-9, "periodic")
		end,
	},
	{
		name = "rig: importer rest frames equal G applied to the STK bind pose, bind pose gives identity bones",
		fn = function()
			assert(#rig.boneNames == 30, "30 body bones")
			local bind = SpmClipMath.jointWorlds(RefereeAnimData.body.parents, RefereeAnimData.body.bind, 0)
			for j = 1, #rig.boneNames do
				local expected = SpmClipMath.mul(rig.toPart, bind[j])
				for _, i in { 4, 8, 12 } do
					assertNear(rig.restWorld[j][i], expected[i], 1e-4, rig.boneNames[j] .. " rest position " .. i)
				end
			end
			for j, t in RefereeVisualMath.boneTransforms(rig, "bind", 0) do
				assert(identityError(t) < 1e-4, rig.boneNames[j] .. " is not identity in the bind pose")
			end
		end,
	},
	{
		name = "wings flap: both wing bones swing through the start loop, finite and rigid",
		fn = function()
			local left, right = boneIndex("wing1_l"), boneIndex("wing1_r")
			local maxL, maxR, minL = 0.0, 0.0, math.huge
			for i = 0, 100 do
				local frame = 265 + 25 * i / 100
				local ts = RefereeVisualMath.boneTransforms(rig, "start", frame)
				for j, t in ts do
					for k = 1, 12 do
						assert(finite(t[k]), string.format("%s element %d is not finite", rig.boneNames[j], k))
					end
					-- A skin deformation is rigid: orthonormal rows, unit determinant.
					assertNear(t[1] * t[1] + t[2] * t[2] + t[3] * t[3], 1, 1e-3, rig.boneNames[j] .. " row 1")
				end
				local aL, aR = RefereeVisualMath.rotationAngle(ts[left]), RefereeVisualMath.rotationAngle(ts[right])
				maxL, maxR, minL = math.max(maxL, aL), math.max(maxR, aR), math.min(minL, aL)
			end
			assert(maxL > 0.15 and maxR > 0.15, string.format("wings barely move: %.3f / %.3f rad", maxL, maxR))
			assert(maxL - minL > 0.1, "the left wing angle varies over the loop")
			assert(math.abs(maxL - maxR) < 0.3 * math.max(maxL, maxR), "the wings flap with similar amplitude")
		end,
	},
	{
		name = "flap is smooth and seamless at 60 FPS and 540 FPS",
		fn = function()
			local function angleAt(fps: number, seconds: number): { number }
				local out = {}
				local left = boneIndex("wing1_l")
				for i = 0, math.floor(seconds * fps) do
					local frame = RefereeVisualMath.startFrame(i / fps)
					out[i + 1] =
						RefereeVisualMath.rotationAngle(RefereeVisualMath.boneTransforms(rig, "start", frame)[left])
				end
				return out
			end
			local hi = angleAt(540, 2.5)
			local lo = angleAt(60, 2.5)
			local biggestStep = 0.0
			for i = 2, #hi do
				biggestStep = math.max(biggestStep, math.abs(hi[i] - hi[i - 1]))
			end
			assert(biggestStep < 0.05, string.format("wing angle jumps %.4f rad between 540 FPS frames", biggestStep))
			for k = 0, 150 do
				assertNear(lo[k + 1], hi[k * 9 + 1], 1e-9, "same instant, same pose")
			end
			-- The loop's last frame matches its first one (Irrlicht comment at CAnimatedMeshSceneNode.cpp:L100-L101).
			local left = boneIndex("wing1_l")
			local first = RefereeVisualMath.boneTransforms(rig, "start", 265)[left]
			local last = RefereeVisualMath.boneTransforms(rig, "start", 290)[left]
			assert(affineDistance(first, last) < 0.25, "no pop at the wrap")
		end,
	},
	{
		name = "rescue loop bones are finite over its whole 3 s period",
		fn = function()
			for i = 0, 300 do
				local frame = RefereeVisualMath.rescueFrame(i / 100)
				for j, t in RefereeVisualMath.boneTransforms(rig, "rescue", frame) do
					for k = 1, 12 do
						assert(finite(t[k]), string.format("%s element %d at frame %.1f", rig.boneNames[j], k, frame))
					end
				end
			end
		end,
	},
	{
		name = "traffic light: rigid and visible in the start loop, collapsed in the rescue loop",
		fn = function()
			for i = 0, 25 do
				local m = RefereeVisualMath.lightMotion(rig, "start", 265 + i)
				assertNear(RefereeVisualMath.lightScale(m), 1.0, 1e-3, "unscaled in the start loop")
				for k = 1, 12 do
					assert(finite(m[k]), "finite light motion")
				end
			end
			local hidden = RefereeVisualMath.lightMotion(rig, "rescue", 660)
			assert(
				RefereeVisualMath.lightScale(hidden) < RefereeVisualMath.LIGHT_VISIBLE_SCALE,
				"light hidden while rescuing"
			)
			assert(
				identityError(RefereeVisualMath.lightMotion(rig, "bind", 0)) < 1e-4,
				"bind pose leaves the light alone"
			)
		end,
	},
	{
		name = "start placement: referee.xml offset, bird faces the kart",
		fn = function()
			local p = RefereeVisualMath.startPlacement()
			assertNear(p.x, -1.2, 1e-9, "x")
			assertNear(p.y, 2.0, 1e-9, "y")
			assertNear(p.z, -2.0, 1e-9, "z is negated for Roblox")
			assertNear(
				math.deg(p.yawRad),
				-(180 + math.deg(math.atan2(-1.2, 2.0))),
				1e-6,
				"149.04 degrees, negated for Roblox"
			)
			-- CFrame.Angles(0, yaw, 0) turns LookVector (0, 0, -1) into (-sin yaw, 0, -cos yaw).
			local lookX, lookZ = -math.sin(p.yawRad), -math.cos(p.yawRad)
			local toKartX, toKartZ = -p.x, -p.z
			local len = math.sqrt(toKartX * toKartX + toKartZ * toKartZ)
			assertNear(lookX * toKartX / len + lookZ * toKartZ / len, 1.0, 1e-9, "faces the kart")
		end,
	},
}
