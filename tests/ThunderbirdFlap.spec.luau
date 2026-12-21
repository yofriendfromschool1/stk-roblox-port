--!strict
-- tests/ThunderbirdFlap.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Thunderbird wing flap: the real thunderbird.spm skeleton clips play alongside the descent / Ready-Set-Go / fly-away
-- of the start referee and through the whole rescue (src/graphics/referee.cpp:L154-L185 setFrameLoop(265, 290),
-- L315-L324 rescue loop 625-700, data/models/referee.xml:L10-L18; Irrlicht 25 fps, CAnimatedMeshSceneNode.cpp:L35, L95-L112).

local FixedStep = require("../src/shared/sim/FixedStep")
local RaceState = require("../src/shared/sim/RaceState")
local RefereeAnimData = require("../src/shared/items/RefereeAnimData")
local RefereeVisualMath = require("../src/shared/race/RefereeVisualMath")
local StartRefereePose = require("../src/shared/race/StartRefereePose")

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local rig = RefereeVisualMath.newRig()

local function boneIndex(name: string): number
	local i = table.find(rig.boneNames, name)
	assert(i ~= nil, "no bone " .. name)
	return i :: number
end

-- How far a wing bone is bent at a clip frame (radians).
local function wingAngle(name: string, clip: RefereeVisualMath.ClipName, frame: number): number
	return RefereeVisualMath.rotationAngle(RefereeVisualMath.boneTransforms(rig, clip, frame)[boneIndex(name)])
end

local function spread(values: { number }): number
	local lo, hi = math.huge, -math.huge
	for _, v in values do
		lo = math.min(lo, v)
		hi = math.max(hi, v)
	end
	return hi - lo
end

local WING_BONES = { "wing1_l", "wing1_r" }

return {
	{
		name = "frame ranges come from referee.xml and the clips key the wings inside them",
		fn = function()
			local c = RefereeAnimData.config
			assert(c.firstStartFrame == 265 and c.lastStartFrame == 290, "start loop 265-290 (referee.xml:L14-L15)")
			assert(c.firstRescueFrame == 625 and c.lastRescueFrame == 700, "rescue loop 625-700 (referee.xml:L12-L13)")
			for _, clip in
				{
					{ RefereeAnimData.body.start, c.firstStartFrame, c.lastStartFrame },
					{ RefereeAnimData.body.rescue, c.firstRescueFrame, c.lastRescueFrame },
				}
			do
				local keys, first, last = clip[1] :: { RefereeAnimData.FrameKey }, clip[2] :: number, clip[3] :: number
				local inside = 0
				for _, k in keys do
					if k.frame >= first and k.frame <= last then
						inside += 1
					end
				end
				assert(
					inside >= 6,
					"the loop " .. first .. "-" .. last .. " has its own wing keyframes, found " .. inside
				)
			end
		end,
	},
	{
		name = "both loops wrap at 25 fps: start every 25 frames, rescue every 75 frames",
		fn = function()
			assertNear(RefereeVisualMath.startFrame(0), 265, 1e-9, "start begins on its first frame")
			assertNear(RefereeVisualMath.startFrame(0.5), 277.5, 1e-9, "12.5 frames after half a second")
			assertNear(
				RefereeVisualMath.startFrame(1.0),
				290,
				1e-9,
				"the last frame itself is still played (wrap needs > last)"
			)
			assertNear(RefereeVisualMath.startFrame(1.2), 270, 1e-6, "30 frames in wraps to 265 + fmod(30, 25)")
			assertNear(RefereeVisualMath.startFrame(2.2), 270, 1e-6, "keeps wrapping every 25 frames")
			for t = 0, 5, 0.37 do
				local f = RefereeVisualMath.startFrame(t)
				assert(f >= 265 and f < 290 + 1e-9, "start frame stays in 265-290 at t=" .. t)
			end
			assertNear(RefereeVisualMath.rescueFrame(0), 625, 1e-9, "rescue begins on its first frame")
			assertNear(RefereeVisualMath.rescueFrame(1.5), 662.5, 1e-9, "37.5 frames in")
			assertNear(RefereeVisualMath.rescueFrame(3.0), 625, 1e-9, "75 frames = three seconds wraps")
		end,
	},
	{
		name = "the wings really flap: the start loop sweeps a wide, periodic angle on both wings",
		fn = function()
			for _, wing in WING_BONES do
				local angles = {}
				for f = 265, 290 do
					table.insert(angles, wingAngle(wing, "start", f))
				end
				assert(spread(angles) > 0.4, wing .. " sweeps more than 0.4 rad over the loop, got " .. spread(angles))
				-- The loop must close: its last key equals its first so the wrap has no pop.
				assertNear(wingAngle(wing, "start", 290), wingAngle(wing, "start", 265), 0.02, wing .. " loop closes")
			end
		end,
	},
	{
		name = "the rescue loop is three flap cycles of the start loop",
		fn = function()
			for _, wing in WING_BONES do
				for offset = 0, 24, 3 do
					local startAngle = wingAngle(wing, "start", 265 + offset)
					for cycle = 0, 2 do
						assertNear(
							wingAngle(wing, "rescue", 625 + offset + 25 * cycle),
							startAngle,
							0.03,
							string.format(
								"%s rescue frame %d matches start frame %d",
								wing,
								625 + offset + 25 * cycle,
								265 + offset
							)
						)
					end
				end
			end
		end,
	},
	{
		name = "flap plays during the descent, Ready, Set, Go and the fly-away of the start referee",
		fn = function()
			local phases: { [string]: { number } } = {}
			local descentHeights: { number } = {}
			local last = RaceState.GO_TICK + FixedStep.timeToTicks(2.0)
			for tick = 0, last, FixedStep.timeToTicks(0.1) do
				local pose = StartRefereePose.compute(RaceState.phaseAtTick(tick), tick)
				if not pose.visible then
					continue -- the node is removed once the Go phase has ended (race_gui_base.cpp:L478-L518)
				end
				-- The node is attached on the first visible frame, so its clock starts with the track intro.
				local frame = RefereeVisualMath.startFrame(FixedStep.ticksToTime(tick))
				local list = phases[RaceState.phaseAtTick(tick)] or {}
				table.insert(list, wingAngle("wing1_l", "start", frame))
				phases[RaceState.phaseAtTick(tick)] = list
				if RaceState.phaseAtTick(tick) == "TRACK_INTRO_PHASE" then
					table.insert(descentHeights, pose.heightOffsetM)
				end
			end
			assert(#descentHeights > 3, "the intro has several samples")
			assert(descentHeights[#descentHeights] < descentHeights[1], "the referee descends during the track intro")
			for _, phase in { "TRACK_INTRO_PHASE", "READY_PHASE", "SET_PHASE", "GO_PHASE" } do
				local angles = phases[phase]
				assert(angles ~= nil and #angles > 3, phase .. " was sampled")
				assert(spread(angles :: { number }) > 0.1, "the wing keeps flapping in " .. phase)
			end
		end,
	},
	{
		name = "the bone transforms are finite for every frame of both loops (no NaN pops at the wrap)",
		fn = function()
			for _, spec in { { "start", 265, 290 }, { "rescue", 625, 700 } } do
				local clip = spec[1] :: RefereeVisualMath.ClipName
				for f = spec[2] :: number, spec[3] :: number, 0.5 do
					for _, t in RefereeVisualMath.boneTransforms(rig, clip, f) do
						for k = 1, 12 do
							assert(t[k] == t[k] and math.abs(t[k]) < 1e4, clip .. " frame " .. f .. " finite")
						end
					end
				end
			end
		end,
	},
}
