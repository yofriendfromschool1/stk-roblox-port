--!strict
-- src/shared/hud/RaceHudMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_gui.cpp:L171-L266, L320-L487, L564-L699, L795-L1131,
-- src/states_screens/race_gui_base.cpp:L298-L350, L785-L838, L1212-L1254,
-- src/modes/linear_world.cpp:L304-L331, L1045-L1103,
-- src/font/bold_face.hpp:L35-L37, src/font/bold_face.cpp:L36, src/font/font_with_face.cpp:L402-L423,
-- src/tracks/track.cpp:L837-L850, src/tracks/graph.cpp:L511-L540, L590-L595, src/utils/string_utils.cpp:L565-L655 (STK 1.5)
-- Pure-math HUD layout, mode-conditional visibility, timer formatting, & minimap projection (zero Roblox API).
-- Also the music title/composer popup (race_gui_base.cpp:L606-L718, race_gui.cpp:L327-L331).

local FixedStep = require("../sim/FixedStep")
local KartTuning = require("../KartTuning")
local RaceState = require("../sim/RaceState")

export type HudRect = {
	x: number,
	y: number,
	width: number,
	height: number,
}

export type RankAnchor = {
	x: number,
	y: number,
	fontSize: number,
}

export type MinimapLayout = {
	x: number,
	y: number,
	width: number,
	height: number,
	mapBottom: number,
	playerIconSize: number,
	aiIconSize: number,
}

export type MinimapBounds = {
	minX: number,
	maxX: number,
	minZ: number,
	maxZ: number,
	range: number,
}

export type PlayerStatusBadge = {
	kind: "plunger" | "attachment" | "lapFlag",
	attachmentType: number,
	x: number,
	y: number,
	size: number,
	zIndex: number,
}

export type MusicDescription = {
	visible: boolean,
	t: number, -- seconds since GO
	resize: number, -- 0..1 slide and icon scale
}

export type MusicDescriptionLayout = {
	title: HudRect,
	composer: HudRect,
	icon: HudRect,
}

export type WrongWayState = {
	timerSec: number,
	active: boolean,
	lastQuadIdx: number?,
	lastBranchIdx: number,
}

export type WrongWayInput = {
	dt: number,
	linVel: { x: number, y: number, z: number },
	kartForward: { x: number, y: number, z: number },
	trackDir: { x: number, y: number, z: number },
	isForkNode: boolean?,
	racePhase: string,
	raceFinished: boolean,
	isInAnimation: boolean,
	isPaused: boolean?,
	-- "EASTER_EGG_HUNT" disables wrong-way entirely (easter_egg_hunt.cpp:L233-L235, empty checkForWrongDirection override).
	raceMode: string?,
}

export type Point2D = {
	x: number,
	z: number,
}

export type RaceMode =
	"NORMAL_RACE"
	| "TIME_TRIAL"
	| "LAP_TRIAL"
	| "FOLLOW_THE_LEADER"
	| "EASTER_EGG_HUNT"
	| "THREE_STRIKES"
	| "FREE_FOR_ALL"
	| "CAPTURE_THE_FLAG"
	| "SOCCER"
	| "OVERWORLD"
	| "TUTORIAL"

export type ModeVisibilityOptions = {
	isRacePhase: boolean?,
	hasGhostKarts: boolean?,
	numKarts: number?,
	minimapDisplay: number?, -- 0 bottom-left, 1 right, 2 hidden, 3 center (user_config.hpp:L1278)
	hasNavMesh: boolean?,
	powerupDisplay: number?, -- 0 center, 1 right, 2 hidden (user_config.hpp:L1299)
	isSpectatorTopView: boolean?,
	soccerPlayerList: boolean?,
	isMultitouch: boolean?,
}

export type ModeVisibility = {
	showTimer: boolean,
	showRankDigit: boolean,
	showLaps: boolean,
	showLapsTarget: boolean,
	showLiveDifference: boolean,
	showMiniMap: boolean,
	showPlayerIcons: boolean,
	showPowerups: boolean,
	showSpeedAndEnergy: boolean,
}

local SPEED_ANGLES_DEG = {
	127.05, -- B2: speed_ratio = 0.000
	152.54, -- C:  speed_ratio = 0.125
	177.71, -- D:  speed_ratio = 0.250
	203.45, -- E:  speed_ratio = 0.375
	228.89, -- F:  speed_ratio = 0.500
	254.32, -- G:  speed_ratio = 0.625
	279.63, -- H:  speed_ratio = 0.750
	305.35, -- I:  speed_ratio = 0.875
	330.66, -- J1: speed_ratio = 1.000
}

local NITRO_ANGLES_DEG = {
	117.44, -- B2: state = 0.0
	91.52, -- C:  state = 0.2
	65.52, -- D:  state = 0.4
	39.35, -- E:  state = 0.6
	13.32, -- F:  state = 0.8
	-12.56, -- G1: state = 1.0
}

local RaceHudMath = {
	REF_WIDTH = 800, -- race_gui.cpp:L378
	REF_HEIGHT = 450, -- race_gui.cpp:L379
	SPEED_WIDTH = 128, -- race_gui.cpp:L1018
	SPEED_MARGIN_RIGHT = 24.0, -- race_gui.cpp:L1029
	SPEED_MARGIN_BOTTOM = 10.0, -- race_gui.cpp:L1030
	GAUGE_WIDTH = 94, -- race_gui.cpp:L801
	GAUGE_MARGIN_RIGHT = 9.5, -- race_gui.cpp:L811
	GAUGE_MARGIN_BOTTOM = 11.5, -- race_gui.cpp:L812
	MAX_DISPLAY_SPEED_MPS = 40.0, -- race_gui.cpp:L1052
	SPEED_CENTER_X = 0.546, -- race_gui.cpp:L1076
	SPEED_CENTER_Y = 0.566, -- race_gui.cpp:L1077
	SPEED_START_DEG = SPEED_ANGLES_DEG[1],
	SPEED_MID_DEG = SPEED_ANGLES_DEG[5],
	SPEED_END_DEG = SPEED_ANGLES_DEG[9],
	NITRO_CENTER_X = 0.324, -- race_gui.cpp:L833
	NITRO_CENTER_Y = 0.350, -- race_gui.cpp:L834
	NITRO_START_DEG = NITRO_ANGLES_DEG[1],
	NITRO_END_DEG = NITRO_ANGLES_DEG[6],
	RANK_OFFSET_X_FRAC = 0.64, -- race_gui.cpp:L992
	RANK_OFFSET_Y_FRAC = 0.49, -- race_gui.cpp:L993
	RANK_HEIGHT_FRAC = 0.40, -- race_gui.cpp:L987
	TIMER_MARGIN_RIGHT = 10, -- race_gui.cpp:L426
	-- OpenKart arena score bar (src/client/arena/ArenaHud.lua): 360 px wide, anchored top-centre at y = 12.
	ARENA_SCORE_BAR_HALF_WIDTH = 180,
	ARENA_SCORE_BAR_TOP = 12,
	TIMER_TOP_FRAC = 0.02, -- race_gui.cpp:L469
	TIMER_BOTTOM_FRAC = 0.06, -- race_gui.cpp:L471
	MINIMAP_REF_DIM = 480.0, -- race_gui.cpp:L195
	MINIMAP_SIZE_DEFAULT = 180.0, -- user_config.hpp:L1282
	MINIMAP_PLAYER_ICON_SIZE = 20.0, -- user_config.hpp:L1290
	MINIMAP_AI_ICON_SIZE = 16.0, -- user_config.hpp:L1286
	MINIMAP_MARGIN = 10.0, -- race_gui.cpp:L242-L243
	PLAYER_LIST_X_BASE = 10, -- race_gui_base.cpp:L793
	PLAYER_LIST_Y_BASE = 25, -- race_gui_base.cpp:L796
	PLAYER_LIST_MIN_ICON = 35, -- race_gui_base.cpp:L824
	PLAYER_LIST_MAX_ICON_AT_1024 = 60, -- race_gui_base.cpp:L822
	PLAYER_BADGE_PLUNGER_X = 10, -- race_gui_base.cpp:L1221
	PLAYER_BADGE_ATTACHMENT_X = -20, -- race_gui_base.cpp:L1237, L1251
	PLAYER_BADGE_Y = -10, -- race_gui_base.cpp:L1221, L1237, L1251
	-- Layers within a list entry, continuing portrait 3 / held powerup 4 / count 5 in draw order.
	PLAYER_BADGE_Z_PLUNGER = 6, -- race_gui_base.cpp:L1212-L1226
	PLAYER_BADGE_Z_ATTACHMENT = 7, -- race_gui_base.cpp:L1227-L1242
	PLAYER_BADGE_Z_LAP_FLAG = 8, -- race_gui_base.cpp:L1244-L1254
	POWERUP_SIZE_DEFAULT = 64.0, -- user_config.hpp:L1302
	POWERUP_MARGIN_TOP = 20.0, -- race_gui_base.cpp:L428
	POWERUP_MAX_STACK = 5, -- race_gui_base.cpp:L395
	WRONG_WAY_ANGLE_DEG = 120.0, -- linear_world.cpp:L1073-L1074
	WRONG_WAY_ANGLE_RAD = math.rad(120.0), -- linear_world.cpp:L1073-L1074
	WRONG_WAY_SHOW_SEC = 1.0, -- linear_world.cpp:L1094
	WRONG_WAY_MAX_TIMER_SEC = 2.0, -- linear_world.cpp:L1080-L1081
	WRONG_WAY_MIN_FORWARD_SPEED_MPS = 0.01,
	WRONG_WAY_TEXT = "WRONG WAY!", -- linear_world.cpp:L1096
}

export type PowerupLayout = {
	iconSize: number,
	rects: { HudRect },
	manyText: string?,
	manyRect: HudRect?,
}

-- Mode-conditional visibility matching race_gui.cpp & src/modes/*.hpp (STK 1.5)
-- Battle, capture-the-flag and soccer worlds: no laps (race_gui.cpp:L1377 + raceHasLaps() == false in
-- soccer_world.hpp:L150, three_strikes_battle.hpp:L122, free_for_all.hpp:L56), no wrong-way detection.
function RaceHudMath.isArenaMode(mode: string?): boolean
	return mode == "THREE_STRIKES" or mode == "FREE_FOR_ALL" or mode == "CAPTURE_THE_FLAG" or mode == "SOCCER"
end

function RaceHudMath.getModeVisibility(mode: RaceMode, opts: ModeVisibilityOptions?): ModeVisibility
	local o: ModeVisibilityOptions = opts or {}
	local isRacePhase = if o.isRacePhase ~= nil then o.isRacePhase else true
	local isTutorial = (mode == "TUTORIAL")
	local isOverworld = (mode == "OVERWORLD")
	local isArenaMode = (mode == "THREE_STRIKES" or mode == "FREE_FOR_ALL" or mode == "CAPTURE_THE_FLAG")
	local isSoccer = (mode == "SOCCER")
	local isLinear = (mode == "NORMAL_RACE" or mode == "TIME_TRIAL" or mode == "LAP_TRIAL")

	local minimapDisplay = o.minimapDisplay or 0
	local hasNavMesh = if o.hasNavMesh ~= nil then o.hasNavMesh else not (isArenaMode or isSoccer)
	local showMiniMap = (minimapDisplay ~= 2) and (not (isArenaMode or isSoccer) or hasNavMesh)

	if not isRacePhase then
		return {
			showTimer = false,
			showRankDigit = false,
			showLaps = false,
			showLapsTarget = false,
			showLiveDifference = false,
			showMiniMap = showMiniMap,
			showPlayerIcons = false,
			showPowerups = false,
			showSpeedAndEnergy = false,
		}
	end

	local hasTimer = not isOverworld and not isTutorial
	-- EasterEggHunt::init sets m_display_rank = false (easter_egg_hunt.cpp:L47); no lap counter in FTL (raceHasLaps false)
	local showRankDigit = (mode ~= "SOCCER" and mode ~= "EASTER_EGG_HUNT" and not isOverworld)
	local showLaps = isLinear and not isTutorial
	local showLapsTarget = (mode == "NORMAL_RACE" or mode == "TIME_TRIAL")
	local numKarts = o.numKarts or 1
	local showLiveDifference = isLinear and (o.hasGhostKarts == true) and numKarts >= 2 and not isTutorial

	local soccerList = if o.soccerPlayerList ~= nil then o.soccerPlayerList else true
	local showPlayerIcons = not isTutorial and (not isSoccer or soccerList)
	local notTopView = not (o.isMultitouch == false and o.isSpectatorTopView == true) and (o.isSpectatorTopView ~= true)
	local showPowerups = notTopView and ((o.powerupDisplay or 0) ~= 2) and not (o.isMultitouch == true)
	local showSpeedAndEnergy = notTopView and not (o.isMultitouch == true)

	return {
		showTimer = hasTimer,
		showRankDigit = showRankDigit,
		showLaps = showLaps,
		showLapsTarget = showLapsTarget,
		showLiveDifference = showLiveDifference,
		showMiniMap = showMiniMap,
		showPlayerIcons = showPlayerIcons,
		showPowerups = showPowerups,
		showSpeedAndEnergy = showSpeedAndEnergy,
	}
end

-- Fullscreen single-player viewport scale factor (race_gui.cpp:L378-L379)
function RaceHudMath.computeScale(viewportW: number, viewportH: number): number
	if viewportW <= 0 or viewportH <= 0 then
		return 1.0
	end
	return math.sqrt(viewportW / RaceHudMath.REF_WIDTH) * math.sqrt(viewportH / RaceHudMath.REF_HEIGHT)
end

-- Speedometer bounding rectangle in screen pixels (race_gui.cpp:L1018-L1035)
function RaceHudMath.computeSpeedometerRect(viewportW: number, viewportH: number): HudRect
	local scale = RaceHudMath.computeScale(viewportW, viewportH)
	local meter = math.floor(RaceHudMath.SPEED_WIDTH * scale)
	local offsetX = math.floor(viewportW - meter - RaceHudMath.SPEED_MARGIN_RIGHT * scale)
	local offsetY = math.floor(viewportH - RaceHudMath.SPEED_MARGIN_BOTTOM * scale)
	return {
		x = offsetX,
		y = offsetY - meter,
		width = meter,
		height = meter,
	}
end

-- Nitro energy meter bounding rectangle in screen pixels (race_gui.cpp:L801-L819)
function RaceHudMath.computeEnergyMeterRect(viewportW: number, viewportH: number): HudRect
	local scale = RaceHudMath.computeScale(viewportW, viewportH)
	local gauge = math.floor(RaceHudMath.GAUGE_WIDTH * scale)
	local offsetX = math.floor(viewportW - gauge - RaceHudMath.GAUGE_MARGIN_RIGHT * scale)
	local offsetY = math.floor(viewportH - RaceHudMath.GAUGE_MARGIN_BOTTOM * scale)
	return {
		x = offsetX,
		y = offsetY - gauge,
		width = gauge,
		height = gauge,
	}
end

-- Boost bars (OpenKart addition, see BoostBars.lua): three thin bars, each with a tiny label. Desktop: left of the
-- speedometer, bottom-aligned with it. When that would run into the minimap side (narrow screens) and on touch layouts
-- they hang under the lap counter and rank pill at the top right instead, clear of the touch controls.
RaceHudMath.BOOST_BARS_WIDTH = 156
RaceHudMath.BOOST_BARS_ROW_HEIGHT = 10
RaceHudMath.BOOST_BARS_GAP = 4
RaceHudMath.BOOST_BARS_RANK_PILL_DROP = 30 -- 4 px gap + the 20 px rank pill + 6 px gap (GameHud localRankPill)

function RaceHudMath.computeBoostBarsRect(viewportW: number, viewportH: number, isTouch: boolean): HudRect
	local scale = RaceHudMath.computeScale(viewportW, viewportH)
	local width = math.floor(RaceHudMath.BOOST_BARS_WIDTH * scale)
	local height = math.floor((RaceHudMath.BOOST_BARS_ROW_HEIGHT * 3 + RaceHudMath.BOOST_BARS_GAP * 2) * scale)
	if not isTouch then
		local speed = RaceHudMath.computeSpeedometerRect(viewportW, viewportH)
		local x = speed.x - width - math.floor(12 * scale)
		if x >= math.floor(viewportW * 0.34) then
			return { x = x, y = speed.y + speed.height - height, width = width, height = height }
		end
	end
	local lap = RaceHudMath.computeLapRect(viewportW, viewportH)
	return {
		x = math.max(0, lap.x + lap.width - width),
		y = lap.y + lap.height + RaceHudMath.BOOST_BARS_RANK_PILL_DROP,
		width = width,
		height = height,
	}
end

-- Gauge-center rank anchor inside speedometer rect (race_gui.cpp:L987-L995)
function RaceHudMath.computeRankAnchor(speedRect: HudRect): RankAnchor
	return {
		x = speedRect.x + math.floor(RaceHudMath.RANK_OFFSET_X_FRAC * speedRect.width),
		y = speedRect.y + speedRect.height - math.floor(
			RaceHudMath.RANK_HEIGHT_FRAC * speedRect.height * 0 + RaceHudMath.RANK_OFFSET_Y_FRAC * speedRect.height
		),
		fontSize = math.max(14, math.floor(RaceHudMath.RANK_HEIGHT_FRAC * speedRect.height)),
	}
end

-- Elapsed timer formatting matching StringUtils::timeToString(time, 3, true, false) (string_utils.cpp:L565-L655)
function RaceHudMath.formatRaceTime(seconds: number): string
	if seconds ~= seconds or seconds <= 0 then
		return "00:00.000"
	end
	local msTotal = math.floor(seconds * 1000.0 + 0.5)
	if msTotal >= 60 * 60 * 1000 then
		return "59:59.999"
	end
	local ms = msTotal % 1000
	local totalSec = math.floor(msTotal / 1000)
	local sec = totalSec % 60
	local min = math.floor(totalSec / 60) % 60
	return string.format("%02d:%02d.%03d", min, sec, ms)
end

-- Top-right global race timer rect (race_gui.cpp:L426, L468-L471)
function RaceHudMath.computeTimerRect(viewportW: number, viewportH: number): HudRect
	local y = math.floor(viewportH * RaceHudMath.TIMER_TOP_FRAC)
	local h = math.max(24, math.floor(viewportH * (RaceHudMath.TIMER_BOTTOM_FRAC - RaceHudMath.TIMER_TOP_FRAC)))
	-- Reserve width for "99:99.999" (approx 5.6 * height in monospace/digit font)
	local timerWidth = math.floor(h * 5.8)
	local distFromRight = RaceHudMath.TIMER_MARGIN_RIGHT + timerWidth
	return {
		x = math.max(0, viewportW - distFromRight),
		y = y,
		width = timerWidth,
		height = h,
	}
end

-- Multitouch layout in screen-height units (race_gui_multitouch.cpp:L203-L271, scale 1.2 from
-- user_config.hpp:L584). Rects are full-viewport coordinates, as the touch ScreenGui ignores insets.
local TOUCH_SCALE = 1.2
local TOUCH_BTN = 0.125 * TOUCH_SCALE
local TOUCH_MARGIN = 0.075 * TOUCH_SCALE
local TOUCH_COL = TOUCH_BTN + TOUCH_MARGIN
local TOUCH_ENERGY_ANCHOR = 1.15 -- race_gui_multitouch.cpp:L521-L528
local TOUCH_ENERGY_SCALE_REF = 760.0

-- Height the controls occupy from the bottom of the screen (race_gui_multitouch.cpp:L238)
function RaceHudMath.computeTouchControlsHeight(fullH: number): number
	return math.ceil((2 * TOUCH_COL + TOUCH_MARGIN / 2) * fullH)
end

local function touchNitroButtonRect(fullW: number, fullH: number): HudRect
	local size = TOUCH_BTN * fullH
	return {
		x = 0.97 * fullW - size,
		y = (1.0 - TOUCH_MARGIN - TOUCH_COL) * fullH - size,
		width = size,
		height = size,
	}
end

-- Nitro meter drawn around the touch nitro button (race_gui_multitouch.cpp:L521-L528 calling
-- RaceGUI::drawEnergyMeter, race_gui.cpp:L801-L819)
function RaceHudMath.computeTouchEnergyMeterRect(fullW: number, fullH: number): HudRect
	local button = touchNitroButtonRect(fullW, fullH)
	local scale = TOUCH_SCALE * fullH / TOUCH_ENERGY_SCALE_REF
	local size = math.floor(RaceHudMath.GAUGE_WIDTH * scale)
	local right = button.x + button.width * TOUCH_ENERGY_ANCHOR
	local bottom = button.y + button.height * TOUCH_ENERGY_ANCHOR
	return {
		x = math.floor(right - size - RaceHudMath.GAUGE_MARGIN_RIGHT * scale),
		y = math.floor(bottom - RaceHudMath.GAUGE_MARGIN_BOTTOM * scale - size),
		width = size,
		height = size,
	}
end

-- Bounding rects of every control a layout shows (src/client/TouchControls.lua)
function RaceHudMath.computeTouchControlRects(fullW: number, fullH: number, mode: string): { HudRect }
	local function rect(x: number, y: number, w: number, ht: number): HudRect
		return { x = x, y = y, width = w, height = ht }
	end
	local button = TOUCH_BTN * fullH
	local small = 0.75 * button
	local smallMargin = 0.75 * TOUCH_MARGIN
	local rects: { HudRect } = {}
	-- Pause and rescue, top left of centre
	for _, x in { 0.30, 0.30 + 0.75 * TOUCH_COL } do
		table.insert(rects, rect(x * fullW, smallMargin * fullH, small, small))
	end
	-- Right-hand action columns: nitro, drift, fire, look back
	for column = 0, 1 do
		for row = 0, 1 do
			local right = 0.97 * fullW - column * TOUCH_COL * fullH
			local bottom = (1.0 - TOUCH_MARGIN - row * TOUCH_COL) * fullH
			table.insert(rects, rect(right - button, bottom - button, button, button))
		end
	end
	local wheel = 0.35 * TOUCH_SCALE * fullH
	if mode == "steering_wheel" then
		table.insert(rects, rect(0.03 * fullW, (1.0 - 0.6 * TOUCH_MARGIN) * fullH - wheel, wheel, wheel))
	elseif mode == "buttons" then
		table.insert(rects, rect(0.03 * fullW, (1.0 - TOUCH_MARGIN) * fullH - wheel * 0.46, wheel, wheel * 0.46))
		for row = 0, 1 do
			local right = 0.97 * fullW - 2 * TOUCH_COL * fullH
			local bottom = (1.0 - TOUCH_MARGIN - row * TOUCH_COL) * fullH
			table.insert(rects, rect(right - button, bottom - button, button, button))
		end
	else
		table.insert(rects, rect(0.05 * fullW, (1.0 - TOUCH_MARGIN) * fullH - wheel, wheel / 2, wheel))
	end
	return rects
end

-- Bounding box of the Pause and Reset buttons in safe-area coordinates (the viewport minus the
-- top bar). Their rects come from computeTouchControlRects (race_gui_multitouch.cpp:L203-L271).
function RaceHudMath.computeTouchTopRowBounds(viewportW: number, fullH: number, insetTop: number?): HudRect
	local small = 0.75 * TOUCH_BTN * fullH
	local left = 0.30 * viewportW
	local right = (0.30 + 0.75 * TOUCH_COL) * viewportW + small
	local top = 0.75 * TOUCH_MARGIN * fullH - (insetTop or 0)
	return { x = left, y = top, width = right - left, height = small }
end

-- Soccer ball camera widgets (OpenKart, no STK equivalent) ----------------------------------------

-- "BALL CAM" pill, safe-area coordinates: centred under the arena score bar and its info line.
-- On touch, rightLimit is the minimap's left edge (it reaches the centre on narrow phones) and minY the
-- bottom of the Pause/Reset row, which grows past the score bar on tablets.
function RaceHudMath.computeBallCamPillRect(viewportW: number, rightLimit: number?, minY: number?): HudRect
	local width = 112
	local x = math.floor(viewportW / 2) - width // 2
	if rightLimit ~= nil then
		x = math.min(x, math.floor(rightLimit) - width - 6)
	end
	return { x = x, y = math.max(88, math.ceil(minY or 0)), width = width, height = 24 }
end

-- Column of the touch toggle, counted leftwards from nitro: next to fire, past the "buttons" pedals.
function RaceHudMath.ballCamTouchColumn(mode: string): number
	return if mode == "buttons" then 3 else 2
end

-- Touch toggle, full-viewport coordinates: a small button in the fire button's row, so it stays below
-- the touch minimap.
function RaceHudMath.computeBallCamTouchRect(fullW: number, fullH: number, mode: string): HudRect
	local size = 0.75 * TOUCH_BTN * fullH
	local right = 0.97 * fullW - RaceHudMath.ballCamTouchColumn(mode) * TOUCH_COL * fullH
	local bottom = (1.0 - TOUCH_MARGIN - TOUCH_COL) * fullH
	return { x = right - size, y = bottom - size, width = size, height = size }
end

-- Where the off-screen ball arrow's centre may sit, safe-area coordinates: below the score strip and,
-- on touch, above the control rows, or between the two control blocks where the screen is too short.
function RaceHudMath.computeBallArrowArea(safeW: number, safeH: number, fullH: number, mode: string?): HudRect
	local top = 136
	if mode ~= nil then
		top = math.max(top, (0.75 * TOUCH_MARGIN + 0.75 * TOUCH_BTN) * fullH - (fullH - safeH) + 56)
	end
	local left, right, bottom = 40, safeW - 40, safeH - 40
	if mode ~= nil then
		-- the tilt slider is the tallest control
		local aboveControls = (1.0 - TOUCH_MARGIN - 0.35 * TOUCH_SCALE) * fullH - (fullH - safeH) - 24
		if aboveControls - top >= 80 then
			bottom = aboveControls
		else
			left = 0.03 * safeW + 0.35 * TOUCH_SCALE * fullH + 24
			right = RaceHudMath.computeBallCamTouchRect(safeW, fullH, mode).x - 24
		end
	end
	return { x = left, y = top, width = math.max(0, right - left), height = math.max(0, bottom - top) }
end

export type BallArrow = { x: number, y: number, rotationDeg: number }

-- right / up / forward are the ball's camera-space coordinates. Returns nil while the ball is on
-- screen, otherwise the arrow position on the edge of area and its clockwise rotation from "up".
function RaceHudMath.computeBallArrow(
	right: number,
	up: number,
	forward: number,
	tanHalfFovY: number,
	aspect: number,
	area: HudRect
): BallArrow?
	if forward > 0 then
		local limit = forward * tanHalfFovY
		if math.abs(right) <= limit * aspect and math.abs(up) <= limit then
			return nil
		end
	end
	-- Screen direction, y down. A ball behind the camera points towards the bottom edge.
	local dx, dy = right, -up
	if forward <= 0 then
		dy = math.max(0, -up) - forward
	end
	if math.abs(dx) < 1e-6 and math.abs(dy) < 1e-6 then
		dx, dy = 0, 1
	end
	local halfW, halfH = area.width / 2, area.height / 2
	local reach = math.min(
		if math.abs(dx) > 1e-9 then halfW / math.abs(dx) else math.huge,
		if math.abs(dy) > 1e-9 then halfH / math.abs(dy) else math.huge
	)
	return {
		x = area.x + halfW + dx * reach,
		y = area.y + halfH + dy * reach,
		rotationDeg = math.deg(math.atan2(dx, -dy)),
	}
end

export type FpsPillContext = "menu" | "menuMain" | "race" | "touchRace" | "arenaRace"

-- FPS pill rect in safe-area coordinates. OpenKart-original (STK's counter is a plain text line,
-- irr_driver.cpp:L1892-L1907). Menus: top-right in the margin beside the (centred, 70 % wide) screen
-- title; the main menu has no back button but a player-name bar top-right, so top-left. Desktop race:
-- top centre. Touch race: under the Pause button, out of the Reset button's way.
function RaceHudMath.computeFpsPillRect(
	viewportW: number,
	viewportH: number,
	context: FpsPillContext,
	insetTop: number?
): HudRect
	local w, h, margin = 88, 26, 8
	if context == "menu" then
		return { x = viewportW - w - margin, y = 4, width = w, height = h }
	elseif context == "menuMain" then
		return { x = margin, y = 4, width = w, height = h }
	elseif context == "arenaRace" then
		-- The arena / soccer score bar owns the top-centre strip (src/client/arena/ArenaHud.lua); park the pill
		-- just left of it, level with the bar, instead of on top of "FIRST TO N GOALS".
		local barLeft = math.floor(viewportW / 2) - RaceHudMath.ARENA_SCORE_BAR_HALF_WIDTH
		return { x = math.max(margin, barLeft - margin - w), y = RaceHudMath.ARENA_SCORE_BAR_TOP, width = w, height = h }
	elseif context == "touchRace" then
		local row = RaceHudMath.computeTouchTopRowBounds(viewportW, viewportH + (insetTop or 0), insetTop)
		-- The Pause button draws a halo ~1.4x its hit rect (src/client/TouchControls.lua), so leave
		-- room for it as well as the button.
		return { x = row.x, y = row.y + row.height + 12, width = w, height = h }
	end
	return { x = math.floor((viewportW - w) / 2), y = 6, width = w, height = h }
end

-- Minimap screen rect & icon sizes (race_gui.cpp:L194-L265, L584-L588). `insetTop` is the height
-- removed from the top of the viewport before `viewportH` (the Roblox top bar).
function RaceHudMath.computeMinimapLayout(
	viewportW: number,
	viewportH: number,
	displayMode: number?,
	isMultitouch: boolean?,
	insetTop: number?
): MinimapLayout
	local scaling = math.min(viewportW, viewportH) / RaceHudMath.MINIMAP_REF_DIM
	local mapWidth = math.floor(RaceHudMath.MINIMAP_SIZE_DEFAULT * scaling)
	local mapHeight = mapWidth
	local playerIconSize = math.floor(RaceHudMath.MINIMAP_PLAYER_ICON_SIZE * scaling)
	local aiIconSize = math.floor(RaceHudMath.MINIMAP_AI_ICON_SIZE * scaling)
	local mode = displayMode or 0

	local mapLeft: number
	local mapBottom: number
	if isMultitouch == true then
		-- race_gui.cpp:L199-L216, L259-L265: on touch the map shrinks to fit above the right-hand
		-- controls (never below 15 % of the screen height). It sits left of the timer / lap column
		-- rather than under it (docs/divergences.md).
		local inset = insetTop or 0
		local fullH = viewportH + inset
		local topMargin = 4
		local controlsTop = fullH - RaceHudMath.computeTouchControlsHeight(fullH) - inset
		local available = controlsTop - topMargin - 4
		local fitted = math.floor(math.clamp(available, 0.15 * fullH, mapWidth))
		local shrink = fitted / math.max(1, mapWidth)
		mapWidth = fitted
		mapHeight = fitted
		local lapRect = RaceHudMath.computeLapRect(viewportW, viewportH)
		local timerRect = RaceHudMath.computeTimerRect(viewportW, viewportH)
		local rightEdge = math.floor(math.min(lapRect.x, timerRect.x) - 8)
		-- Keep the map clear of the Pause/Reset buttons: on tablets the map's left edge would
		-- otherwise land on the Reset button (docs/divergences.md, "Touch HUD Mini-Map Placement").
		local row = RaceHudMath.computeTouchTopRowBounds(viewportW, fullH, inset)
		if topMargin < row.y + row.height and topMargin + mapHeight > row.y then
			local room = rightEdge - (row.x + row.width + 8)
			local clamped = math.max(math.floor(0.15 * fullH), math.min(mapWidth, math.floor(room)))
			if clamped < mapWidth then
				shrink = shrink * clamped / mapWidth
				mapWidth = clamped
				mapHeight = clamped
			end
		end
		playerIconSize = math.floor(playerIconSize * shrink)
		aiIconSize = math.floor(aiIconSize * shrink)
		mapLeft = rightEdge - mapWidth
		mapBottom = math.floor(viewportH - topMargin - mapHeight)
	elseif mode == 1 then
		mapLeft = math.floor(viewportW - mapWidth - RaceHudMath.MINIMAP_MARGIN * scaling)
		mapBottom = math.floor(3 * viewportH / 4 - mapHeight)
	elseif mode == 3 then
		mapLeft = math.min(math.floor(viewportW / 2), math.max(0, viewportW - mapWidth))
		mapBottom = math.floor(RaceHudMath.MINIMAP_MARGIN * scaling)
	else
		mapLeft = math.floor(RaceHudMath.MINIMAP_MARGIN * scaling)
		mapBottom = math.floor(RaceHudMath.MINIMAP_MARGIN * scaling)
	end

	local upperY = math.floor(viewportH - mapBottom - mapHeight)
	return {
		x = mapLeft,
		y = upperY,
		width = mapWidth,
		height = mapHeight,
		mapBottom = mapBottom,
		playerIconSize = playerIconSize,
		aiIconSize = aiIconSize,
	}
end

-- Bounding box & square span matching Graph::makeMiniMap (graph.cpp:L511-L542)
function RaceHudMath.computeMinimapBounds(points: { Point2D }): MinimapBounds
	if #points == 0 then
		return { minX = -1, maxX = 1, minZ = -1, maxZ = 1, range = 2 }
	end
	local minX, maxX = math.huge, -math.huge
	local minZ, maxZ = math.huge, -math.huge
	for _, p in points do
		if p.x < minX then
			minX = p.x
		end
		if p.x > maxX then
			maxX = p.x
		end
		if p.z < minZ then
			minZ = p.z
		end
		if p.z > maxZ then
			maxZ = p.z
		end
	end
	local dx = maxX - minX
	local dz = maxZ - minZ
	local range = math.max(dx, dz, 1e-6)
	return {
		minX = minX,
		maxX = maxX,
		minZ = minZ,
		maxZ = maxZ,
		range = range,
	}
end

-- World XZ -> local minimap pixels [0..mapWidth, 0..mapHeight]
-- Matches Track::mapPoint2MiniMap (track.cpp:L837-L850), Graph::mapPoint2MiniMap (graph.cpp:L590-L595),
-- and RaceGUI::drawGlobalMiniMap lower_y - draw_at.y (race_gui.cpp:L584-L588, L695-L698).
function RaceHudMath.projectToMinimap(
	x: number,
	z: number,
	bounds: MinimapBounds,
	mapWidth: number,
	mapHeight: number,
	invertXZ: boolean?
): (number, number)
	local scale = mapWidth / math.max(bounds.range, 1e-6)
	local px: number
	local pz: number
	if invertXZ then
		-- Matches Graph::createMeshSP invert_x_z (-X, -Z flips bounds [-max, -min])
		px = bounds.maxX - x
		pz = bounds.maxZ - z
	else
		px = x - bounds.minX
		pz = z - bounds.minZ
	end
	local drawX = px * scale
	local drawY = pz * scale * (mapHeight / math.max(mapWidth, 1e-6))
	return drawX, mapHeight - drawY
end

export type MinimapMarker = {
	x: number, -- marker centre in local minimap pixels
	y: number,
	size: number,
}

-- One basketball icon per airborne rubber ball, centred on its projected position and sized like the
-- player icon (marker_half_size = m_minimap_player_size / 2, src/states_screens/race_gui.cpp:L751-L768).
function RaceHudMath.computeBasketballMarkers(
	balls: { Point2D },
	bounds: MinimapBounds,
	mapWidth: number,
	mapHeight: number,
	invertXZ: boolean?,
	playerIconSize: number
): { MinimapMarker }
	local size = 2 * (playerIconSize // 2)
	local markers: { MinimapMarker } = table.create(#balls)
	for _, ball in balls do
		local x, y = RaceHudMath.projectToMinimap(ball.x, ball.z, bounds, mapWidth, mapHeight, invertXZ)
		table.insert(markers, { x = x, y = y, size = size })
	end
	return markers
end

-- Top-left player icon column layout (race_gui_base.cpp:L793-L838, L1023, L1054)
function RaceHudMath.computePlayerIconRect(
	viewportW: number,
	viewportH: number,
	numKarts: number,
	bottomMargin: number,
	rankIndex: number,
	isLocal: boolean
): HudRect
	local xBase = RaceHudMath.PLAYER_LIST_X_BASE
	local yBase = RaceHudMath.PLAYER_LIST_Y_BASE
	local ySpace = math.max(RaceHudMath.PLAYER_LIST_MIN_ICON, viewportH - bottomMargin - yBase)
	local karts = math.max(1, numKarts)

	local playerW = math.floor(ySpace / karts) - 2
	local iconWidthMax = math.floor(RaceHudMath.PLAYER_LIST_MAX_ICON_AT_1024 * (viewportW / 1024.0))
	local iconWidthMin = RaceHudMath.PLAYER_LIST_MIN_ICON
	if iconWidthMin > iconWidthMax then
		iconWidthMin, iconWidthMax = iconWidthMax, iconWidthMin
	end
	playerW = math.clamp(playerW, iconWidthMin, iconWidthMax)

	local w = if isLocal then playerW else math.floor(playerW * 5 / 6)
	local pos = math.max(1, rankIndex)
	return {
		x = xBase,
		y = yBase + (pos - 1) * (playerW + 2),
		width = w,
		height = w,
	}
end

-- How many player-list rows fit above the bottom margin; STK stops there and writes "Top N"
-- (race_gui_base.cpp:L866-L870, L944-L961)
function RaceHudMath.computePlayerListCount(
	viewportH: number,
	bottomMargin: number,
	playerW: number,
	numKarts: number
): number
	local space = viewportH - bottomMargin - RaceHudMath.PLAYER_LIST_Y_BASE
	local fits = math.floor((space + 2) / math.max(1, playerW + 2))
	return math.clamp(fits, 1, math.max(1, numKarts))
end

-- Status badges on one top-left list entry (RaceGUIBase::drawPlayerIcon, race_gui_base.cpp:L1212-L1254).
-- Each badge is a square as wide as the entry's icon, offset from the icon's top-left corner, with no
-- blink or fade. Returned in upstream draw order. attachmentType 0 is ItemTuning.ATTACHMENT_NONE
-- (Attachment::ATTACH_NOTHING).
function RaceHudMath.computePlayerStatusBadges(
	iconW: number,
	attachmentType: number?,
	plungerTicks: number?,
	finished: boolean?
): { PlayerStatusBadge }
	local badges: { PlayerStatusBadge } = {}
	if (plungerTicks or 0) > 0 then -- L1213
		table.insert(badges, {
			kind = "plunger",
			attachmentType = 0,
			x = RaceHudMath.PLAYER_BADGE_PLUNGER_X,
			y = RaceHudMath.PLAYER_BADGE_Y,
			size = iconW,
			zIndex = RaceHudMath.PLAYER_BADGE_Z_PLUNGER,
		})
	end
	local attached = attachmentType or 0
	if attached ~= 0 then -- L1228
		table.insert(badges, {
			kind = "attachment",
			attachmentType = attached,
			x = RaceHudMath.PLAYER_BADGE_ATTACHMENT_X,
			y = RaceHudMath.PLAYER_BADGE_Y,
			size = iconW,
			zIndex = RaceHudMath.PLAYER_BADGE_Z_ATTACHMENT,
		})
	end
	if finished == true then -- L1245; same rect as the attachment (L1251), drawn over it
		table.insert(badges, {
			kind = "lapFlag",
			attachmentType = 0,
			x = RaceHudMath.PLAYER_BADGE_ATTACHMENT_X,
			y = RaceHudMath.PLAYER_BADGE_Y,
			size = iconW,
			zIndex = RaceHudMath.PLAYER_BADGE_Z_LAP_FLAG,
		})
	end
	return badges
end

-- Speed ratio [0, 1] with STK's 8-segment 3D border snap (race_gui.cpp:L1048-L1123)
function RaceHudMath.snapSpeedRatio(speedMps: number): number
	if speedMps <= 0 then
		return 0.0
	end
	local ratio = math.clamp(speedMps / RaceHudMath.MAX_DISPLAY_SPEED_MPS, 0.0, 1.0)
	for i = 0, 7 do
		local edge = 0.125 * i
		if (ratio - edge < 0.00625 and ratio - edge >= 0.0) or (edge - ratio < 0.0045 and edge - ratio >= 0.0) then
			ratio = math.max(0.0, edge - 0.0045)
			break
		end
	end
	return ratio
end

-- Nitro ratio [0, 1] with STK's 5-segment 3D border snap (race_gui.cpp:L805-L877)
function RaceHudMath.snapNitroRatio(energy: number, maxEnergy: number): number
	if maxEnergy <= 0 or energy <= 0 then
		return 0.0
	end
	local ratio = math.clamp(energy / maxEnergy, 0.0, 1.0)
	for i = 0, 4 do
		local edge = 0.2 * i
		if (ratio - edge < 0.006 and ratio - edge >= 0.0) or (edge - ratio < 0.003 and edge - ratio >= 0.0) then
			ratio = math.max(0.0, edge - 0.003)
			break
		end
	end
	return ratio
end

local function interpolateSegmentAngle(angles: { number }, ratio: number): number
	local segments = #angles - 1
	local clamped = math.clamp(ratio, 0.0, 1.0)
	local scaled = clamped * segments
	local idx = math.min(math.floor(scaled) + 1, segments)
	local localT = scaled - (idx - 1)
	return angles[idx] + (angles[idx + 1] - angles[idx]) * localT
end

-- Clockwise sweep angle in degrees around SPEED_CENTER (127.05 -> 330.66)
function RaceHudMath.computeSpeedSweepAngleDeg(snappedRatio: number): number
	return interpolateSegmentAngle(SPEED_ANGLES_DEG, snappedRatio)
end

-- Counter-clockwise sweep angle in degrees around NITRO_CENTER (117.44 -> -12.56)
function RaceHudMath.computeNitroSweepAngleDeg(snappedRatio: number): number
	return interpolateSegmentAngle(NITRO_ANGLES_DEG, snappedRatio)
end

-- Held powerup icon strip & xN badge layout ported from RaceGUIBase::drawPowerupIcons
-- (src/states_screens/race_gui_base.cpp:L380-L456, user_config.hpp:L1298-L1303).
function RaceHudMath.computePowerupLayout(
	viewportW: number,
	viewportH: number,
	count: number,
	powerupDisplay: number?,
	powerupSize: number?
): PowerupLayout
	local displayMode = powerupDisplay or 0
	if displayMode == 2 or count < 1 or viewportW <= 0 or viewportH <= 0 then
		return {
			iconSize = 0,
			rects = {},
			manyText = nil,
			manyRect = nil,
		}
	end

	local n = math.floor(count)
	local manyPowerups = 0
	if n > RaceHudMath.POWERUP_MAX_STACK then
		manyPowerups = n
		n = 1
	end

	local scale = RaceHudMath.computeScale(viewportW, viewportH)
	local baseSize = powerupSize or RaceHudMath.POWERUP_SIZE_DEFAULT
	local nSize = math.floor(baseSize * scale)
	local itemSpacing = math.floor(scale * baseSize * 0.5)

	local x1: number
	if displayMode == 1 or (viewportW / viewportH) > 2.0 then
		x1 = math.floor(3 * (viewportW / 4)) - math.floor((n * itemSpacing) / 2)
	else
		x1 = math.floor(viewportW / 2) - math.floor((n * itemSpacing) / 2)
	end
	local y1 = math.floor(RaceHudMath.POWERUP_MARGIN_TOP * scale)

	local rects: { HudRect } = table.create(n)
	local x2 = 0
	for i = 0, n - 1 do
		x2 = math.floor((x1 + i * itemSpacing) - (itemSpacing / 2))
		rects[i + 1] = {
			x = x2,
			y = y1,
			width = nSize,
			height = nSize,
		}
	end

	local manyText: string? = nil
	local manyRect: HudRect? = nil
	if manyPowerups > 0 then
		manyText = "x" .. tostring(manyPowerups)
		manyRect = {
			x = x2 + nSize,
			y = y1,
			width = nSize,
			height = nSize,
		}
	end

	return {
		iconSize = nSize,
		rects = rects,
		manyText = manyText,
		manyRect = manyRect,
	}
end

-- Countdown center anchor matching RaceGUIBase::drawGlobalReadySetGo (race_gui_base.cpp:L741-L743)
function RaceHudMath.computeCountdownAnchor(viewportW: number, viewportH: number): HudRect
	local scale = RaceHudMath.computeScale(viewportW, viewportH)
	local w = math.floor(320 * scale)
	local h = math.floor(96 * scale)
	return {
		x = math.floor(viewportW * 0.5 - w * 0.5),
		y = math.floor(viewportH * 0.4 - h * 0.5),
		width = w,
		height = h,
	}
end

-- Top-right lap counter rect under timer (race_gui.cpp:L1287-L1292)
function RaceHudMath.computeLapRect(viewportW: number, viewportH: number): HudRect
	local timerRect = RaceHudMath.computeTimerRect(viewportW, viewportH)
	local y = math.max(timerRect.y + timerRect.height + 6, math.floor(viewportH * 0.12))
	local h = math.max(22, math.floor(timerRect.height * 0.9))
	local w = math.floor(h * 5.2)
	return {
		x = math.max(0, viewportW - RaceHudMath.TIMER_MARGIN_RIGHT - w),
		y = y,
		width = w,
		height = h,
	}
end

function RaceHudMath.formatLapText(lap: number, totalLaps: number): string
	local displayLap = math.clamp(lap + 1, 1, totalLaps)
	return string.format("Lap %d / %d", displayLap, totalLaps)
end

-- Exact STK time formatter (src/utils/string_utils.cpp:L554-L682, default precision = 2: mm:ss.cc).
function RaceHudMath.formatStkTime(seconds: number, precision: number?, displayMinutesIfZero: boolean?): string
	local prec = math.clamp(math.floor(precision or 2), 0, 3)
	local power = 10 ^ prec
	local neg = seconds < 0
	local absSec = if neg then -seconds else seconds
	local intTime = math.floor(absSec * power + 0.5)
	local sub = intTime % power
	local totalSec = math.floor(intTime / power)
	local sec = totalSec % 60
	local totalMin = math.floor(totalSec / 60)
	local sign = if neg then "-" else ""
	if totalMin > 0 or displayMinutesIfZero ~= false then
		if prec == 0 then
			return string.format("%s%02d:%02d", sign, totalMin, sec)
		end
		return string.format("%s%02d:%02d.%0" .. tostring(prec) .. "d", sign, totalMin, sec, sub)
	end
	if prec == 0 then
		return string.format("%s%d", sign, sec)
	end
	return string.format("%s%d.%0" .. tostring(prec) .. "d", sign, sec, sub)
end

function RaceHudMath.formatOrdinal(rank: number): string
	local r = math.max(1, math.floor(rank))
	local mod100 = r % 100
	if mod100 >= 11 and mod100 <= 13 then
		return string.format("%dth", r)
	end
	local mod10 = r % 10
	if mod10 == 1 then
		return string.format("%dst", r)
	elseif mod10 == 2 then
		return string.format("%dnd", r)
	elseif mod10 == 3 then
		return string.format("%drd", r)
	end
	return string.format("%dth", r)
end

-- STK shows the popup from GO until MUSIC_PHASE ends, stk_config.xml:L217 seconds later
local MUSIC_CREDIT_SEC = FixedStep.ticksToTime(KartTuning.race.MUSIC_END_TICKS)
RaceHudMath.MUSIC_CREDIT_SEC = MUSIC_CREDIT_SEC

-- A function of the race tick alone, so a rescue or a prediction replay cannot restart it. Hidden
-- with music off (race_gui_base.cpp:L612-L613) and outside GO and MUSIC (race_gui.cpp:L327-L331).
function RaceHudMath.computeMusicDescription(
	racePhase: string,
	raceTick: number,
	musicEnabled: boolean,
	hasMusic: boolean
): MusicDescription
	if not musicEnabled or not hasMusic or (racePhase ~= "GO_PHASE" and racePhase ~= "MUSIC_PHASE") then
		return { visible = false, t = 0.0, resize = 0.0 }
	end
	local t = FixedStep.ticksToTime(RaceState.getTicksSinceGo(raceTick))
	-- Ramps over the first and last tenth (race_gui_base.cpp:L623-L637)
	local progress = t / MUSIC_CREDIT_SEC
	local resize = 1.0
	if progress < 0.1 then
		resize = progress / 0.1
	elseif progress > 0.9 then
		resize = 1.0 - (progress - 0.9) / 0.1
	end
	return { visible = true, t = t, resize = math.clamp(resize, 0.0, 1.0) }
end

-- Line height of STK's regular font: face size (27 + 3 * 5 - 10) * 0.7 px at 1280x720 with the
-- default font setting (regular_face.hpp:L34-L36, font_with_face.cpp:L402-L423, user_config.hpp:L715),
-- times 7/5 for the line (regular_face.cpp:L34).
function RaceHudMath.computeStkFontHeight(viewportW: number, viewportH: number, fontScale: number?): number
	local widthFactor = math.max(0, viewportW) / 1280
	local heightFactor = math.max(0, viewportH) / 720
	local minFactor = math.min(widthFactor, heightFactor)
	local scale = (widthFactor ^ 3 * heightFactor ^ 3 * minFactor ^ 2) ^ (1 / 8)
	local faceSize = math.floor((27 + 3 * 5 - 10) * 0.7 * scale * (fontScale or 1.0))
	return math.max(10, math.floor(faceSize * 7 / 5))
end

-- C++ float-to-int conversion
local function truncate(value: number): number
	return if value < 0 then math.ceil(value) else math.floor(value)
end

local function centredRect(centerX: number, centerY: number, width: number, height: number): HudRect
	return { x = centerX - width / 2, y = centerY - height / 2, width = width, height = height }
end

-- Screen-pixel rectangles on the full viewport (race_gui_base.cpp:L624-L716). `fh` is the font line
-- height; the title and composer widths are their measured text widths.
function RaceHudMath.computeMusicDescriptionLayout(
	viewportW: number,
	viewportH: number,
	fh: number,
	t: number,
	resize: number,
	titleW: number,
	composerW: number
): MusicDescriptionLayout
	local maxWidth = math.floor(viewportW * 2 / 3)
	local textWidth = math.max(math.min(titleW, maxWidth), math.min(composerW, maxWidth))
	local halfScreen = math.floor(viewportW / 2)
	local halfText = math.floor(textWidth / 2)
	local textCenterX = halfScreen + fh
	local textY = truncate(viewportH - fh * 2 * resize ^ 3 + fh * (1 - resize))

	local iconSize = fh * 2
	local pulseX = truncate(math.sin(t * 9) * fh / 4)
	local pulseY = truncate(math.cos(t * 9) * fh / 4)
	local iconW = truncate(iconSize * resize + pulseX * resize * resize)
	local iconH = truncate(iconSize * resize + pulseY * resize * resize)
	local noteX = halfScreen - halfText - math.floor(iconSize / 2) - fh
	local noteY = viewportH - math.floor(fh * 5 / 2)

	return {
		title = centredRect(textCenterX, textY, textWidth, fh),
		composer = centredRect(textCenterX, textY + fh, textWidth, fh),
		icon = centredRect(noteX + fh, noteY + math.floor(iconSize / 2), iconW, iconH),
	}
end

function RaceHudMath.createWrongWayState(): WrongWayState
	return {
		timerSec = 0.0,
		active = false,
		lastQuadIdx = nil,
		lastBranchIdx = 0,
	}
end

function RaceHudMath.resetWrongWayState(state: WrongWayState)
	state.timerSec = 0.0
	state.active = false
	state.lastQuadIdx = nil
	state.lastBranchIdx = 0
end

-- Wrong-way detection ported from LinearWorld::checkForWrongDirection (src/modes/linear_world.cpp:L304-L331, L1045-L1103, STK 1.5).
-- Uses local Z forward velocity (dot(linVel, kartForward) > 0.01 m/s) in place of STK's legacy PLIB getVelocityLC().getY() check,
-- clears immediately when turning back into the forward hemisphere, and suppresses during countdown/finish/animation/pause.
function RaceHudMath.stepWrongWay(state: WrongWayState, input: WrongWayInput): boolean
	if
		input.raceMode == "EASTER_EGG_HUNT"
		or RaceHudMath.isArenaMode(input.raceMode)
		or input.isPaused == true
		or input.raceFinished == true
		or input.isInAnimation == true
		or (input.racePhase ~= "MUSIC_PHASE" and input.racePhase ~= "RACE_PHASE")
	then
		state.timerSec = 0.0
		state.active = false
		return false
	end

	-- linear_world.cpp:L1058-L1059: suppress updates at fork nodes with > 1 successor
	if input.isForkNode == true then
		return state.active
	end

	local dt = math.max(0.0, input.dt)
	local tx, ty, tz = input.trackDir.x, input.trackDir.y, input.trackDir.z
	local trackLen = math.sqrt(tx * tx + ty * ty + tz * tz)
	if trackLen <= 1e-6 then
		state.timerSec = 0.0
		state.active = false
		return false
	end

	local vx, vy, vz = input.linVel.x, input.linVel.y, input.linVel.z
	local velLen = math.sqrt(vx * vx + vy * vy + vz * vz)
	local fx, fy, fz = input.kartForward.x, input.kartForward.y, input.kartForward.z
	local fwdLen = math.sqrt(fx * fx + fy * fy + fz * fz)

	local localFwdSpeed = if fwdLen > 1e-6 then (vx * fx + vy * fy + vz * fz) / fwdLen else 0.0
	local headingDot = if fwdLen > 1e-6 then (fx * tx + fy * ty + fz * tz) / (fwdLen * trackLen) else 0.0
	local cosAngle = if velLen > 1e-4
		then math.clamp((vx * tx + vy * ty + vz * tz) / (velLen * trackLen), -1.0, 1.0)
		else 1.0
	local angleRad = if velLen > 1e-4 then math.acos(cosAngle) else 0.0

	local isDrivingWrongWay = (velLen > 1e-4)
		and (angleRad > RaceHudMath.WRONG_WAY_ANGLE_RAD)
		and (localFwdSpeed > RaceHudMath.WRONG_WAY_MIN_FORWARD_SPEED_MPS)
	local isFacingForward = (headingDot > 0.0) or ((velLen > 1e-4) and (cosAngle > 0.0))

	if isDrivingWrongWay then
		state.timerSec = math.min(state.timerSec + dt, RaceHudMath.WRONG_WAY_MAX_TIMER_SEC)
	elseif isFacingForward then
		state.timerSec = 0.0
	else
		state.timerSec = math.max(0.0, state.timerSec - dt)
	end

	state.active = state.timerSec > RaceHudMath.WRONG_WAY_SHOW_SEC
	return state.active
end

-- Line height of STK's BoldFace title font (bold_face.hpp:L35-L37, bold_face.cpp:L36, font_with_face.cpp:L402-L423).
function RaceHudMath.computeStkTitleFontHeight(viewportW: number, viewportH: number, fontScale: number?): number
	local widthFactor = math.max(0, viewportW) / 1280
	local heightFactor = math.max(0, viewportH) / 720
	local minFactor = math.min(widthFactor, heightFactor)
	local scale = (widthFactor ^ 3 * heightFactor ^ 3 * minFactor ^ 2) ^ (1 / 8)
	local faceSize = math.floor((120 + 3 * 5 - 10) * 0.3 * scale * (fontScale or 1.0))
	return math.max(18, math.floor(faceSize * 7 / 5))
end

-- Centered "WRONG WAY!" banner rect at 25% viewport height (RaceGUIBase::drawAllMessages, race_gui_base.cpp:L299-L335).
function RaceHudMath.computeWrongWayRect(viewportW: number, viewportH: number, fontScale: number?): HudRect
	local h = RaceHudMath.computeStkTitleFontHeight(viewportW, viewportH, fontScale)
	local w = math.floor(math.min(viewportW * 0.60, h * 8.5))
	local x = math.floor((viewportW - w) * 0.5)
	local y = math.floor(viewportH * 0.25)
	return {
		x = x,
		y = y,
		width = w,
		height = h,
	}
end

-- Live split-time difference formatting & color ramp (race_gui.cpp:L510-L559).
function RaceHudMath.formatLiveDelta(deltaSec: number): string
	local sign = if deltaSec < 0.0 then "-" else "+"
	local absVal = math.abs(deltaSec)
	if absVal >= 60.0 then
		local mins = math.floor(absVal / 60.0)
		local secs = absVal - mins * 60.0
		return string.format("%s%d:%05.2f", sign, mins, secs)
	end
	return string.format("%s%.2fs", sign, absVal)
end

function RaceHudMath.computeLiveDiffColor(deltaSec: number): (number, number, number)
	if deltaSec > 2.5 then
		return 255, 0, 0
	elseif deltaSec > 1.0 then
		return 255, 60, 0
	elseif deltaSec > 0.3 then
		return 255, 120, 0
	elseif deltaSec > 0.0 then
		return 255, 180, 0
	elseif deltaSec > -0.3 then
		return 210, 230, 0
	elseif deltaSec > -1.0 then
		return 105, 255, 0
	elseif deltaSec > -2.5 then
		return 0, 210, 30
	end
	return 0, 160, 60
end

function RaceHudMath.computeLiveDiffRect(viewportW: number, viewportH: number): HudRect
	local lapRect = RaceHudMath.computeLapRect(viewportW, viewportH)
	local h = math.clamp(math.floor(viewportH * 0.04), 22, 34)
	local w = math.floor(h * 5.6)
	return {
		x = math.max(0, viewportW - RaceHudMath.TIMER_MARGIN_RIGHT - w),
		y = lapRect.y + lapRect.height + 4,
		width = w,
		height = h,
	}
end

RaceHudMath.SQUASH_ICON_SCALE_Y = 0.5 -- race_gui_base.cpp:L1141-L1151

-- Smoothly transitions the top-left ranking portrait vertical scale between 1.0 and 0.5 when squashed.
function RaceHudMath.stepIconSquashScale(currentScale: number, isSquashed: boolean, dt: number): number
	local target = if isSquashed then RaceHudMath.SQUASH_ICON_SCALE_Y else 1.0
	local alpha = math.clamp(1.0 - math.exp(-14.0 * math.max(0, dt)), 0.0, 1.0)
	local nextScale = currentScale + (target - currentScale) * alpha
	if math.abs(target - nextScale) < 0.005 then
		nextScale = target
	end
	return math.clamp(nextScale, RaceHudMath.SQUASH_ICON_SCALE_Y, 1.0)
end

RaceHudMath.RESCUE_SLIDE_PX = 100 -- race_gui_base.cpp:L1131 (`100*sinf(0.5f*M_PI*t)`, screen pixels)
RaceHudMath.EXPLOSION_SPLIT_PX = 50 -- race_gui_base.cpp:L1158 (`50.0f*sinf(0.5f*M_PI*t)`, screen pixels)

export type ExplosionQuadrant = {
	x: number,
	y: number,
	width: number,
	height: number,
	imageOffsetX: number,
	imageOffsetY: number,
}

-- Horizontal portrait offset (px, negative = left of the slot) while the kart is in a rescue animation
-- (race_gui_base.cpp:L1126-L1136). `t` is AbstractKartAnimation::getAnimationTimer(), the seconds LEFT in
-- the animation (abstract_kart_animation.cpp:L149-L155), so the copy jumps to ~95 px left at the start of
-- a 1.2 s rescue, peaks at 100 px at t = 1 s and eases back to the slot at t = 0.
function RaceHudMath.computeRescueSlideOffset(remainingSec: number): number
	if remainingSec <= 0 then
		return 0
	end
	return -RaceHudMath.RESCUE_SLIDE_PX * math.sin(0.5 * math.pi * remainingSec)
end

-- Outward diagonal offset (px) for each quadrant during an explosion hit animation
-- (race_gui_base.cpp:L1153-L1187). `t` is seconds LEFT in ExplosionAnimation (1.5 s direct, 0.75 s splash),
-- peaking at 50 px when t = 1.0 s and returning smoothly to 0 as t -> 0.
function RaceHudMath.computeExplosionSplitOffset(remainingSec: number): number
	if remainingSec <= 0 then
		return 0
	end
	return RaceHudMath.EXPLOSION_SPLIT_PX * math.sin(0.5 * math.pi * remainingSec)
end

-- Four corner-flying portrait quadrants inside a square slot (race_gui_base.cpp:L1153-L1187).
-- Returns nil when not exploding (`remainingSec` nil or <= 0). Each quadrant clips a full-size copy of the
-- portrait shifted by `(imageOffsetX, imageOffsetY)` so all 4 tile [0, slotW) x [0, slotW) seamlessly at t = 0.
function RaceHudMath.computeExplosionQuadrants(slotW: number, remainingSec: number?): { ExplosionQuadrant }?
	if remainingSec == nil or remainingSec <= 0 then
		return nil
	end
	local tAnim = RaceHudMath.computeExplosionSplitOffset(remainingSec)
	local halfW = math.floor(slotW * 0.5)
	local remW = slotW - halfW
	return {
		{ x = -tAnim, y = -tAnim, width = halfW, height = halfW, imageOffsetX = 0, imageOffsetY = 0 },
		{ x = halfW + tAnim, y = -tAnim, width = remW, height = halfW, imageOffsetX = -halfW, imageOffsetY = 0 },
		{ x = -tAnim, y = halfW + tAnim, width = halfW, height = remW, imageOffsetX = 0, imageOffsetY = -halfW },
		{
			x = halfW + tAnim,
			y = halfW + tAnim,
			width = remW,
			height = remW,
			imageOffsetX = -halfW,
			imageOffsetY = -halfW,
		},
	}
end

-- Portrait rect inside its square list slot (race_gui_base.cpp:L1141-L1151: squash keeps x and w, shrinks the
-- height about the slot's centre line). While the kart is rescued (`rescueRemainingSec` > 0) STK stops drawing
-- the slot icon and draws a full-size copy `computeRescueSlideOffset` pixels to the left (L1112-L1136); a
-- rescued kart is never drawn squashed (L1138 needs no kart animation), and the rect returns to x = 0 at t = 0.
function RaceHudMath.computePlayerPortraitRect(slotW: number, squashScale: number, rescueRemainingSec: number?): HudRect
	if rescueRemainingSec ~= nil and rescueRemainingSec > 0 then
		return { x = RaceHudMath.computeRescueSlideOffset(rescueRemainingSec), y = 0, width = slotW, height = slotW }
	end
	local scale = math.clamp(squashScale, RaceHudMath.SQUASH_ICON_SCALE_Y, 1.0)
	local height = slotW * scale
	return { x = 0, y = (slotW - height) * 0.5, width = slotW, height = height }
end

return table.freeze(RaceHudMath)
