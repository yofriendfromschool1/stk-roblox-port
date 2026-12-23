--!strict
-- src/shared/hud/ResultsLayout.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/race_result.stkgui and src/states_screens/race_result_gui.cpp:L845-L1010,
-- L1125-L1350, L1548-L1622, L1893-L1933, L2050-L2160 (STK 1.5 rev 18627)
-- Geometry and timing of the results screen, in pixels of the HUD safe area. Pure functions, no Instances.

export type Rect = { x: number, y: number, width: number, height: number }

export type Frame = {
	table: Rect,
	buttonBar: Rect,
	statsX: number,
	statsWidth: number,
	fontPx: number,
	smallFontPx: number,
	titleFontPx: number,
}

export type RowMetrics = {
	step: number, -- distance between rows
	icon: number,
	fontPx: number,
	scrolls: boolean, -- more rows than fit at a readable size
}

export type Columns = {
	rankX: number,
	iconX: number,
	nameX: number,
	nameWidth: number,
	timeX: number,
	timeWidth: number,
}

local ResultsLayout = {}

-- race_result.stkgui: <div x="3%" y="2%" width="94%" height="96%"> holding <div x="2%" y="2%" width="96%" height="96%">
local INNER_X = 0.03 + 0.94 * 0.02
local INNER_Y = 0.02 + 0.96 * 0.02
local INNER_W = 0.94 * 0.96
local INNER_H = 0.96 * 0.96
local TABLE_H = 0.80 -- <div id="result-table" height="80%">
local SPACER_H = 0.02
local BAR_W, BAR_H = 0.75, 0.18 -- <buttonbar id="operations" width="75%" height="18%">

local STATS_X = 0.65 -- displayPostRaceInfo: m_width * 0.65f
local STATS_RIGHT = 0.96 -- displayLapDifficulty: m_width * 0.96f

local TIME_BETWEEN_ROWS = 0.1 -- m_time_between_rows
local TIME_SINGLE_SCROLL = 0.2 -- m_time_single_scroll
local EXTRA_SCROLL_TIME = 1.0 -- m_extra_scroll_time
local SCROLL_SPEED = 0.9 -- renderGlobal: v = 0.9f * m_width / m_time_single_scroll

local ROW_STEP = 1.5 -- m_distance_between_rows = 1.5f * text height
local MIN_ROW_STEP_PX = 19 -- below this the rows scroll instead of shrinking further (phones with more than 12 karts)
local LINE_HEIGHT = 1.2 -- height of a text line over its TextSize

-- displayOneEntry draws the rank only from 10 karts up
ResultsLayout.RANK_MIN_KARTS = 10
-- drawRibbonChild: glow_effect += dt * 3; grow = 10 * sin(glow_effect); half width (90 + grow) * scale
local GLOW_SPEED, GLOW_BASE, GLOW_SWING = 3.0, 90.0, 10.0

function ResultsLayout.frame(vw: number, vh: number, fontScale: number): Frame
	local tableRect = { x = vw * INNER_X, y = vh * INNER_Y, width = vw * INNER_W, height = vh * INNER_H * TABLE_H }
	local barWidth = vw * INNER_W * BAR_W
	local fontPx = math.clamp(math.min(vh * 0.031, vw * 0.02) * fontScale, 13, 48)
	return {
		table = tableRect,
		buttonBar = {
			x = (vw - barWidth) * 0.5,
			y = tableRect.y + tableRect.height + vh * INNER_H * SPACER_H,
			width = barWidth,
			height = vh * INNER_H * BAR_H,
		},
		statsX = vw * STATS_X,
		statsWidth = vw * (STATS_RIGHT - STATS_X),
		fontPx = math.floor(fontPx),
		smallFontPx = math.max(12, math.floor(fontPx * 0.8)),
		titleFontPx = math.floor(fontPx * 1.9),
	}
end

-- determineTableLayout: rows are 1.5 text heights apart and move closer when they would not fit.
function ResultsLayout.rows(areaHeight: number, rowCount: number, fontPx: number): RowMetrics
	local count = math.max(1, rowCount)
	local step = math.floor(fontPx * LINE_HEIGHT * ROW_STEP)
	if step * count > areaHeight then
		step = math.floor(areaHeight / count)
	end
	step = math.max(MIN_ROW_STEP_PX, step)
	return {
		step = step,
		icon = math.floor(math.min(step - 2, fontPx * LINE_HEIGHT * 1.15)),
		fontPx = math.floor(math.min(fontPx, step * 0.78)),
		scrolls = step * count > areaHeight + 1,
	}
end

-- displayOneEntry: optional rank, icon, name column as wide as the longest name, then the time. The name column gives
-- way (and truncates) when the table would run into `rightEdge`.
function ResultsLayout.columns(
	metrics: RowMetrics,
	showRank: boolean,
	widestName: number,
	widestTime: number,
	rightEdge: number
): Columns
	local gap = math.max(8, math.floor(metrics.fontPx * 0.5)) -- m_width_column_space
	local iconX = if showRank then math.floor(metrics.fontPx * 1.7) else 0
	local nameX = iconX + metrics.icon + gap
	local timeWidth = math.ceil(widestTime) + 4
	local room = rightEdge - nameX - (if widestTime > 0 then gap * 2 + timeWidth else 0)
	local nameWidth = math.max(metrics.fontPx * 2, math.min(math.ceil(widestName) + 4, math.floor(room)))
	return {
		rankX = 0,
		iconX = iconX,
		nameX = nameX,
		nameWidth = nameWidth,
		timeX = nameX + nameWidth + gap * 2,
		timeWidth = timeWidth,
	}
end

-- Rows enter from the right edge of the screen one after another and stop at the left column.
function ResultsLayout.rowOffsetX(elapsed: number, index: number, screenWidth: number, leftX: number): number
	local active = elapsed - TIME_BETWEEN_ROWS * (index - 1)
	if active <= 0 then
		return screenWidth - leftX
	end
	return math.max(0, screenWidth - leftX - active * SCROLL_SPEED * screenWidth / TIME_SINGLE_SCROLL)
end

-- The buttons appear once every row has arrived and rested for a second (m_time_overall_scroll).
function ResultsLayout.buttonsDelay(rowCount: number): number
	return (math.max(1, rowCount) - 1) * TIME_BETWEEN_ROWS + TIME_SINGLE_SCROLL + EXTRA_SCROLL_TIME
end

-- A button bar shares its width between its three slots whether or not they are all in use.
function ResultsLayout.buttonSlot(bar: Rect, slot: number): Rect
	local w = bar.width / 3
	return { x = bar.x + (slot - 1) * w, y = bar.y, width = w, height = bar.height }
end

function ResultsLayout.focusGlowSize(clock: number, vw: number, vh: number): (number, number)
	local scale = math.min(vh / 1080, vw / 1350)
	local half = (GLOW_BASE + GLOW_SWING * math.sin(clock * GLOW_SPEED)) * math.max(scale, 0.45)
	return half * 2, half
end

return table.freeze(ResultsLayout)
