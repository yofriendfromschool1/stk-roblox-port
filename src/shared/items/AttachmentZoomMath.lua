--!strict
-- src/shared/items/AttachmentZoomMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/attachment.cpp:L139-L140 (m_scaling_end_ticks), L612-L653 (zoom-in scale curves) (STK 1.5 rev 18627)
-- Pure-Luau attachment zoom-in: every freshly set attachment grows from 0.3 to its wanted scale over 0.7 s.
-- The bubblegum shield uses easeInElastic, the parachute its own x/y/z curve, all others a linear blend.
-- Elapsed time comes from a render-clock latch, so the result is independent of the render frame rate.

local ItemTuning = require("../ItemTuning")

export type ZoomScale = { x: number, y: number, z: number }

export type ZoomLatch = {
	atype: number,
	lastTicksLeft: number,
	anchorSec: number?, -- render time at which the zoom started
}

local AttachmentZoomMath = {}

local TWO_PI_OVER_THREE = (2.0 * math.pi) / 3.0 -- attachment.cpp:L637 c4

-- easings.net easeInElastic, as written at attachment.cpp:L640-L641 (input is the remaining ratio, 1 -> 0).
function AttachmentZoomMath.easeInElastic(x: number): number
	if x <= 0 then
		return 0
	elseif x >= 1 then
		return 1
	end
	return -(2.0 ^ (8 * x - 8)) * math.sin((x * 8 - 8.75) * TWO_PI_OVER_THREE)
end

-- attachment.cpp:L614-L615: only the shield is enlarged to the kart (STK `getHighestPoint()` is the kart's top).
function AttachmentZoomMath.wantedScale(atype: number, kartHighestPointM: number): number
	if atype == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD then
		return math.max(1.0, kartHighestPointM * ItemTuning.attachZoom.SHIELD_HEIGHT_FACTOR)
	end
	return 1.0
end

-- Remaining zoom ratio (attachment.cpp:L616-L617): 1 at activation, 0 once the zoom is over.
function AttachmentZoomMath.remainingRatio(elapsedSec: number): number
	local z = ItemTuning.attachZoom
	return math.clamp(1.0 - elapsedSec / z.DURATION_SEC, 0.0, 1.0)
end

-- Per-axis node scale at `elapsedSec` after the attachment was set. `wanted` is `wantedScale`.
function AttachmentZoomMath.scaleAt(atype: number, elapsedSec: number, wanted: number): ZoomScale
	local z = ItemTuning.attachZoom
	local ratio = AttachmentZoomMath.remainingRatio(elapsedSec)
	if ratio <= 0.0 then
		return { x = wanted, y = wanted, z = wanted }
	end
	if atype == ItemTuning.ATTACHMENT_PARACHUTE then
		local progress = 1.0 - ratio
		local x = z.PARACHUTE_ATAN_GAIN * math.atan(z.PARACHUTE_ATAN_SLOPE * progress - z.PARACHUTE_ATAN_OFFSET)
			+ z.PARACHUTE_XY_BASE
		local zz = 1.0 - 2.0 ^ (-z.PARACHUTE_Z_RATE * progress)
		return { x = x * wanted, y = x * wanted, z = zz * wanted }
	end
	if atype == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD then
		ratio = AttachmentZoomMath.easeInElastic(ratio)
	end
	local s = z.START_SCALE * ratio + wanted * (1.0 - ratio)
	return { x = s, y = s, z = s }
end

function AttachmentZoomMath.newLatch(): ZoomLatch
	return { atype = ItemTuning.ATTACHMENT_NONE, lastTicksLeft = 0, anchorSec = nil }
end

function AttachmentZoomMath.resetLatch(latch: ZoomLatch)
	latch.atype = ItemTuning.ATTACHMENT_NONE
	latch.lastTicksLeft = 0
	latch.anchorSec = nil
end

-- Call once per render frame with the kart's replicated attachment. Returns the seconds since the attachment was
-- set, or nil while there is none. A type change or a rise in ticks (renewal) replays the zoom, like Attachment::set().
function AttachmentZoomMath.step(latch: ZoomLatch, nowSec: number, atype: number, ticksLeft: number): number?
	if atype == ItemTuning.ATTACHMENT_NONE then
		AttachmentZoomMath.resetLatch(latch)
		return nil
	end
	local renewed = atype == latch.atype
		and ticksLeft > latch.lastTicksLeft + ItemTuning.attachZoom.RENEW_MIN_RISE_TICKS
	if latch.anchorSec == nil or atype ~= latch.atype or renewed then
		latch.anchorSec = nowSec
	end
	latch.atype = atype
	latch.lastTicksLeft = ticksLeft
	return math.max(0.0, nowSec - (latch.anchorSec :: number))
end

return table.freeze(AttachmentZoomMath)
