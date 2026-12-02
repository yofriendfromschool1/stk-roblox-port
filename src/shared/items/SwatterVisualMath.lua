--!strict
-- src/shared/items/SwatterVisualMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/swatter.cpp:L48-L52, L108-L226 (updateGraphics), L365-L385 (pointToTarget) and
-- lib/graphics_engine/include/ge_animation.hpp:L51-L58, L193-L260 (keyframe sampling, forward kinematics) (STK 1.5 rev 18627)
-- Pure-Luau swatter and swatted-bomb visual math (zero Roblox API). Works in STK space (Irrlicht, +Z forward,
-- metres); `toRoblox` applies the single S = diag(1, 1, -1) similarity (docs/decisions.md:33).

local FixedStep = require("../sim/FixedStep")
local ItemTuning = require("../ItemTuning")
local SpmClipMath = require("./SpmClipMath")
local SwatterAnimData = require("./SwatterAnimData")

-- Row-major 3x4 affine: { m00, m01, m02, tx, m10, m11, m12, ty, m20, m21, m22, tz }; column-vector convention.
export type Affine = SpmClipMath.Affine

export type RobloxJoint = SpmClipMath.RobloxJoint

export type FlingPose = {
	visible: boolean,
	-- Displacement along the kart's -X (left) axis in metres, tilt about X in Roblox radians.
	offsetXMeters: number,
	tiltRobloxRad: number,
}

local SwatterVisualMath = {}

SwatterVisualMath.CLIP_SWATTER = "swatter"
SwatterVisualMath.CLIP_BOMB_REMOVAL = "bombRemoval"

type Clip = SpmClipMath.Clip

local function clipByName(name: string): Clip
	if name == SwatterVisualMath.CLIP_BOMB_REMOVAL then
		return SwatterAnimData.bombRemoval
	end
	return SwatterAnimData.swatter
end

-- Joint-local -> node-frame transforms W_j(frame) for every joint (ge_animation.hpp:L246-L259). Parts are exported
-- in swatter.spm joint-local space, so W_j is exactly the matrix a part is drawn with.
function SwatterVisualMath.jointWorlds(clipName: string, frame: number): { Affine }
	return SpmClipMath.jointWorlds(SwatterAnimData.parents, clipByName(clipName), frame)
end

-- S * M * S with S = diag(1, 1, -1), then split into an orthonormal rotation and per-axis scale.
function SwatterVisualMath.toRoblox(m: Affine): RobloxJoint
	return SpmClipMath.toRoblox(m)
end

-- Swing clip frame during TO_TARGET / FROM_TARGET (swatter.cpp:L204-L215: restarted at frame 0 and played at
-- SWATTER_ANIMATION_SPEED). `animTicks` is the sim's phase timer (KartSolver.checkSwatterHits):
--   TO_TARGET:   animTicks = ticksLeftAtStart - swingDownTicks
--   FROM_TARGET: animTicks = ticksLeftAtImpact - swingUpTicks, impact one tick after the TO_TARGET deadline
-- AIMING shows the last frame, which equals the rest pose (swatter.cpp:L205-L206 stops at the end frame).
function SwatterVisualMath.swatFrame(phase: number, animTicks: number, ticksLeft: number): number
	local sw = ItemTuning.swatter
	local downTicks = FixedStep.timeToTicks(sw.SWING_DOWN_SEC)
	local upTicks = FixedStep.timeToTicks(sw.SWING_UP_SEC)
	local elapsedTicks: number
	if phase == ItemTuning.SWATTER_PHASE_TO_TARGET then
		elapsedTicks = (animTicks + downTicks) - ticksLeft
	elseif phase == ItemTuning.SWATTER_PHASE_FROM_TARGET then
		-- Impact tick = animTicks + upTicks; the swing started downTicks + 1 ticks before it.
		elapsedTicks = (animTicks + upTicks + downTicks + 1) - ticksLeft
	else
		return sw.ANIM_LAST_FRAME
	end
	local frame = elapsedTicks * FixedStep.FIXED_DT * sw.ANIM_FPS
	return math.clamp(frame, 0, sw.ANIM_LAST_FRAME)
end

-- Bomb-removal clip frame (swatter.cpp:L144-L150): the clip is scrubbed at 25 fps from the swap.
function SwatterVisualMath.bombFrame(ticksLeft: number): number
	local sw = ItemTuning.swatter
	local totalTicks = FixedStep.timeToTicks(sw.BOMB_REMOVE_SEC)
	local elapsedTicks = math.clamp(totalTicks - ticksLeft, 0, totalTicks)
	return math.clamp(elapsedTicks * FixedStep.FIXED_DT * sw.BOMB_FPS, 0, sw.ANIM_LAST_FRAME)
end

-- Node yaw in degrees from the target's position in kart-local STK coordinates (swatter.cpp:L377-L382).
function SwatterVisualMath.nodeYawDegFromLocal(localX: number, localZ: number): number
	return ItemTuning.swatter.ANGLE_OFFSET_DEG + math.deg(math.atan2(-localZ, localX))
end

-- `bearingRad` is the sim's atan2(x, z) of the target in kart-local space (KartSolver.computeLocalAimYaw).
-- No target: the node is reset to rotation 0 (swatter.cpp:L371-L374).
function SwatterVisualMath.nodeYawDeg(hasTarget: boolean, bearingRad: number): number
	if not hasTarget then
		return 0.0
	end
	return SwatterVisualMath.nodeYawDegFromLocal(math.sin(bearingRad), math.cos(bearingRad))
end

-- Bomb removal pins the node to yaw -180 (swatter.cpp:L119, L152).
SwatterVisualMath.BOMB_NODE_YAW_DEG = -180.0

-- The knocked-off bomb slides along -X and tilts about X by the same number of metres/degrees from frame 32.5,
-- and is hidden from frame 35 (swatter.cpp:L155-L166).
function SwatterVisualMath.bombFlingPose(frame: number): FlingPose
	local sw = ItemTuning.swatter
	if frame >= sw.BOMB_HIDE_FRAME then
		return { visible = false, offsetXMeters = 0, tiltRobloxRad = 0 }
	end
	local d = math.max(0, frame - sw.BOMB_FLY_START_FRAME)
	-- Irrlicht Euler X of -d degrees becomes +d degrees about Roblox +X after the z reflection.
	return { visible = true, offsetXMeters = -d, tiltRobloxRad = math.rad(d) }
end

----------------------------------------------------------------------------------------------------
-- Frame smoother: replicated karts update `ticksLeft` at snapshot rate, which would make the 0.39 s swing step
-- every 3+ frames. Between samples the frame is extrapolated on the render clock, bounded to one snapshot gap,
-- and never goes backwards unless the clip restarts.
----------------------------------------------------------------------------------------------------

export type FrameSmoother = {
	sampleFrame: number,
	sampleSec: number,
	shown: number,
}

-- Four ticks (a 30 Hz snapshot gap) of clip time at `fps`.
local function maxExtrapolationFrames(fps: number): number
	return 4 * FixedStep.FIXED_DT * fps
end

function SwatterVisualMath.newFrameSmoother(): FrameSmoother
	return { sampleFrame = -1, sampleSec = 0, shown = 0 }
end

function SwatterVisualMath.smoothFrame(sm: FrameSmoother, nowSec: number, tickFrame: number, fps: number): number
	local limit = maxExtrapolationFrames(fps)
	if tickFrame ~= sm.sampleFrame then
		if tickFrame < sm.shown - limit - 1e-6 then
			sm.shown = tickFrame -- the clip restarted (new swing / new removal)
		end
		sm.sampleFrame = tickFrame
		sm.sampleSec = nowSec
	end
	local ahead = math.min(math.max(0, nowSec - sm.sampleSec) * fps, limit)
	local frame = math.max(sm.shown, tickFrame + ahead)
	-- The clip never plays past its last frame.
	frame = math.min(frame, ItemTuning.swatter.ANIM_LAST_FRAME)
	sm.shown = frame
	return frame
end

function SwatterVisualMath.resetFrameSmoother(sm: FrameSmoother)
	sm.sampleFrame = -1
	sm.sampleSec = 0
	sm.shown = 0
end

----------------------------------------------------------------------------------------------------
-- Render-clock latch: replicated kart state arrives at snapshot rate (and can drop), but the fling lasts only
-- 12 ticks. The latch anchors the bomb-removal clip to the render clock when first seen, so the fling plays
-- every frame and still completes if the swatter attachment disappears first.
----------------------------------------------------------------------------------------------------

export type FlingLatch = {
	anchorSec: number?, -- render time at which clip frame 0 happened
	done: boolean,
	lastFrame: number,
}

-- Below this clip frame a vanished swatter cancels the fling; from here it plays out (dropped snapshots).
SwatterVisualMath.ABORT_BELOW_FRAME = 30.0

function SwatterVisualMath.newFlingLatch(): FlingLatch
	return { anchorSec = nil, done = false, lastFrame = 0 }
end

-- `ticksLeft` is the swatter's remaining ticks, or nil when the attachment is gone. Returns the clip frame to
-- draw the bomb at, or nil when the bomb should not be drawn.
function SwatterVisualMath.stepFlingLatch(
	latch: FlingLatch,
	nowSec: number,
	bombMode: boolean,
	ticksLeft: number?
): number?
	local sw = ItemTuning.swatter
	if latch.done then
		if not bombMode then
			-- Ready for the next bomb removal.
			latch.done = false
			latch.anchorSec = nil
			latch.lastFrame = 0
		end
		return nil
	end
	local fromTicks: number? = nil
	if bombMode and ticksLeft ~= nil then
		local sampled = SwatterVisualMath.bombFrame(ticksLeft)
		fromTicks = sampled
		if latch.anchorSec == nil then
			latch.anchorSec = nowSec - sampled / sw.BOMB_FPS
		end
	elseif latch.anchorSec == nil then
		return nil
	elseif latch.lastFrame < SwatterVisualMath.ABORT_BELOW_FRAME then
		-- The swatter vanished long before the knock-off (reset, respawn): no ghost bomb.
		SwatterVisualMath.resetFlingLatch(latch)
		return nil
	end
	local anchor = latch.anchorSec :: number
	local fromClock = (nowSec - anchor) * sw.BOMB_FPS
	-- Replicated ticks only pull the clip forward until the fling is about to start; from then on the render clock
	-- alone advances it, so a snapshot that jumps past the 0.1 s fling cannot skip it.
	local tickFrame = math.min(fromTicks or 0, sw.BOMB_FLY_START_FRAME - 1)
	if tickFrame > fromClock then
		-- Pulled forward: keep the clock running from here instead of stalling until it catches up.
		latch.anchorSec = nowSec - tickFrame / sw.BOMB_FPS
		fromClock = tickFrame
	end
	local frame = math.max(latch.lastFrame, fromClock)
	latch.lastFrame = frame
	if frame >= sw.BOMB_HIDE_FRAME then
		latch.done = true
		return nil
	end
	return frame
end

function SwatterVisualMath.resetFlingLatch(latch: FlingLatch)
	latch.anchorSec = nil
	latch.done = false
	latch.lastFrame = 0
end

return table.freeze(SwatterVisualMath)
