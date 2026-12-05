--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original (no STK counterpart): platform layout math for phones, tablets and desktops.
-- Logged in docs/divergences.md ("Responsive UI layers"). Pure functions, no Instances.

export type DeviceClass = "phone" | "tablet" | "desktop"

export type Rect = { x: number, y: number, width: number, height: number }

local ResponsiveMath = {}

-- Apple HIG / Material minimum comfortable touch target, in pixels.
ResponsiveMath.MIN_TOUCH_TARGET = 44

-- Short side (pixels) below which a viewport is treated as a phone held in landscape.
-- 932x430 (largest phone) is under it, 1024x768 (smallest tablet) is over it.
ResponsiveMath.PHONE_MAX_SHORT_SIDE = 480
-- Short side below which a non-phone viewport is a tablet rather than a desktop window.
ResponsiveMath.TABLET_MAX_SHORT_SIDE = 800

-- Boxes scroll instead of squeezing, so phones shrink only slightly: buttons keep tappable sizes.
local PHONE_SCALE_MIN = 0.9
local PHONE_DESIGN_HEIGHT = 360
local DESKTOP_SCALE_MAX = 1.2

function ResponsiveMath.classify(viewportX: number, viewportY: number): DeviceClass
	local short = math.min(viewportX, viewportY)
	if short < ResponsiveMath.PHONE_MAX_SHORT_SIDE then
		return "phone"
	end
	if short < ResponsiveMath.TABLET_MAX_SHORT_SIDE then
		return "tablet"
	end
	return "desktop"
end

-- UIScale for interactive menu content. Phones shrink fixed-offset content so it fits the safe
-- height; tablets stay at 1.0; large desktop windows grow gently (clamped) so 1440p is readable.
function ResponsiveMath.uiScale(viewportX: number, viewportY: number, safeHeight: number): number
	local class = ResponsiveMath.classify(viewportX, viewportY)
	if class == "phone" then
		return math.clamp(safeHeight / PHONE_DESIGN_HEIGHT, PHONE_SCALE_MIN, 1.0)
	elseif class == "tablet" then
		return 1.0
	end
	return math.clamp(safeHeight / 1100, 1.0, DESKTOP_SCALE_MAX)
end

function ResponsiveMath.rectsOverlap(a: Rect, b: Rect): boolean
	return a.x < b.x + b.width and b.x < a.x + a.width and a.y < b.y + b.height and b.y < a.y + a.height
end

function ResponsiveMath.rectInside(inner: Rect, outer: Rect): boolean
	return inner.x >= outer.x
		and inner.y >= outer.y
		and inner.x + inner.width <= outer.x + outer.width
		and inner.y + inner.height <= outer.y + outer.height
end

-- Fits a column of fixed-height rows (offset layout) into a box; returns how many rows are
-- fully visible and whether the content needs to scroll.
function ResponsiveMath.fitRows(
	boxHeight: number,
	rowHeight: number,
	rowGap: number,
	rowCount: number
): (number, boolean)
	if rowCount <= 0 then
		return 0, false
	end
	local pitch = rowHeight + rowGap
	local visible = math.clamp(math.floor((boxHeight + rowGap) / pitch), 0, rowCount)
	return visible, visible < rowCount
end

return ResponsiveMath
