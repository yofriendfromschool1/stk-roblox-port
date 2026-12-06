--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original (no STK counterpart): platform layout math for phones, tablets and desktops.
-- Logged in docs/divergences.md ("Responsive UI layers"). Pure functions, no Instances.

export type DeviceClass = "phone" | "tablet" | "desktop"

export type Rect = { x: number, y: number, width: number, height: number }

export type ModeGridLayout = {
	cols: number,
	rows: number,
	cellW: number,
	cellH: number,
	padX: number,
	padY: number,
	scrollVertical: boolean,
}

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

-- Responsive centered UIGridLayout math for the Singleplayer "Select a game mode" box.
-- Guarantees cols * cellW + (cols - 1) * padX <= innerW so cards never clip horizontally.
function ResponsiveMath.computeModeGridLayout(containerW: number, containerH: number, cardCount: number): ModeGridLayout
	local count = math.max(1, cardCount)
	local innerW = math.max(120, containerW - 24)
	local innerH = math.max(120, containerH - 20)

	local cols: number
	local padX: number
	local padY: number
	if innerW >= 520 and count <= 10 then
		cols = math.min(5, count)
		padX = 12
		padY = 10
	else
		cols = math.min(3, count)
		padX = 8
		padY = 8
	end

	local rows = math.ceil(count / cols)
	local rawCellW = math.floor((innerW - padX * (cols - 1)) / cols)
	local cellW = math.clamp(rawCellW, 72, 190)
	-- Clamp against rawCellW if innerW is tight so total width never exceeds innerW.
	if cols * cellW + padX * (cols - 1) > innerW then
		cellW = math.max(32, rawCellW)
	end

	local maxCellH = math.floor((innerH - padY * (rows - 1)) / rows)
	local cellH: number
	local scrollVertical: boolean
	if maxCellH >= 86 then
		cellH = math.clamp(maxCellH, 86, 156)
		scrollVertical = false
	else
		cellH = math.clamp(math.floor(cellW * 0.85), 76, 128)
		scrollVertical = true
	end

	return {
		cols = cols,
		rows = rows,
		cellW = cellW,
		cellH = cellH,
		padX = padX,
		padY = padY,
		scrollVertical = scrollVertical,
	}
end

return ResponsiveMath
