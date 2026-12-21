--!strict
-- tests/RaceHudMath.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local CheckManager = require("../src/shared/race/CheckManager")
local ItemTuning = require("../src/shared/ItemTuning")
local RaceHudMath = require("../src/shared/hud/RaceHudMath")
local RaceState = require("../src/shared/sim/RaceState")
local Standings = require("../src/shared/race/Standings")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

-- Three karts in running order: ai_1, local, ai_2
local function badgeEntries(): { Standings.StandingsEntry }
	return {
		{ id = "local", lap = 1, checkpoint = 1, distance = 200.0 },
		{ id = "ai_1", lap = 1, checkpoint = 1, distance = 300.0 },
		{ id = "ai_2", lap = 1, checkpoint = 1, distance = 100.0 },
	}
end

local function findEntry(entries: { Standings.StandingsEntry }, id: string): Standings.StandingsEntry
	for _, entry in entries do
		if entry.id == id then
			return entry
		end
	end
	error("missing entry " .. id)
end

local function badgesFor(entry: Standings.StandingsEntry): { RaceHudMath.PlayerStatusBadge }
	return RaceHudMath.computePlayerStatusBadges(40, entry.attachmentType, entry.plungerTicks, entry.finished)
end

-- The single list row that currently carries a badge
local function badgeRow(ranked: { Standings.RankedEntry }): number
	local found = 0
	for row, r in ranked do
		if #badgesFor(r.entry) > 0 then
			assert(found == 0, "only one row may carry the badge")
			found = row
		end
	end
	return found
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function assertNear(actual: number, expected: number, eps: number?, label: string?)
	local tolerance = eps or 1e-6
	if actual ~= actual or math.abs(actual - expected) > tolerance then
		local prefix = if label then label .. ": " else ""
		error(string.format("%sexpected %s (+/-%g), got %s", prefix, tostring(expected), tolerance, tostring(actual)))
	end
end

local function assertEqual(actual: any, expected: any, label: string?)
	if actual ~= expected then
		local prefix = if label then label .. ": " else ""
		error(string.format("%sexpected %s, got %s", prefix, tostring(expected), tostring(actual)))
	end
end

local function intersects(a: RaceHudMath.HudRect, b: RaceHudMath.HudRect): boolean
	return a.x < b.x + b.width and b.x < a.x + a.width and a.y < b.y + b.height and b.y < a.y + a.height
end

local tests: { TestCase } = {
	{
		name = "1920x1080 HUD rects match the STK 1.5 formulas",
		fn = function()
			local function rectNear(r: any, x: number, y: number, size: number, label: string)
				assertNear(r.x, x, 1.5, label .. " x")
				assertNear(r.y, y, 1.5, label .. " y")
				assertNear(r.width, size, 1, label .. " width")
			end
			-- race_gui.cpp:L1018-L1038: 128 * 2.4, 24 px and 10 px scaled margins
			rectNear(RaceHudMath.computeSpeedometerRect(1920, 1080), 1555, 749, 307, "speedometer")
			-- race_gui.cpp:L801-L819: 94 * 2.4, 9.5 px and 11.5 px scaled margins
			rectNear(RaceHudMath.computeEnergyMeterRect(1920, 1080), 1672, 827, 225, "nitro")
			-- race_gui.cpp:L194-L243: 180 * min(w, h) / 480, 10 px scaled margins
			rectNear(RaceHudMath.computeMinimapLayout(1920, 1080, 0), 22, 653, 405, "minimap")
			-- race_gui_base.cpp:L403-L440: 64 * 2.4, top margin 20 * 2.4
			local powerup = RaceHudMath.computePowerupLayout(1920, 1080, 1, 0)
			assertEqual(powerup.iconSize, 153, "powerup size")
			assertNear(powerup.rects[1].y, 48, 1, "powerup top")
		end,
	},
	{
		name = "multitouch hides the speedometer and powerup strip (race_gui.cpp:L397-L402)",
		fn = function()
			local desktop = RaceHudMath.getModeVisibility("NORMAL_RACE", { numKarts = 8 })
			assertEqual(desktop.showSpeedAndEnergy, true, "desktop gauges")
			assertEqual(desktop.showPowerups, true, "desktop powerups")
			local touch = RaceHudMath.getModeVisibility("NORMAL_RACE", { numKarts = 8, isMultitouch = true })
			assertEqual(touch.showSpeedAndEnergy, false, "touch gauges")
			assertEqual(touch.showPowerups, false, "touch powerups")
			assertEqual(touch.showMiniMap, true, "touch minimap")
			assertEqual(touch.showPlayerIcons, true, "touch player list")
		end,
	},
	{
		name = "ball cam pill and touch button overlap nothing in the soccer HUD",
		fn = function()
			local screens = {
				{ 640, 360, 36 },
				{ 666, 374, 58 },
				{ 667, 375, 58 },
				{ 750, 362, 58 },
				{ 844, 390, 58 },
				{ 874, 402, 58 },
				{ 932, 430, 36 },
				{ 1024, 768, 58 },
				{ 1180, 820, 58 },
				{ 1920, 1080, 58 },
				{ 2560, 1440, 58 },
			}
			for _, screen in screens do
				local fullW, fullH, inset = screen[1], screen[2], screen[3]
				local safeH = fullH - inset
				local label = string.format("%dx%d", fullW, fullH)
				local touchMap = RaceHudMath.computeMinimapLayout(fullW, safeH, 0, true, inset)
				local topRow = RaceHudMath.computeTouchTopRowBounds(fullW, fullH, inset)
				local pill = RaceHudMath.computeBallCamPillRect(fullW, touchMap.x, topRow.y + topRow.height + 6)
				local pillRect = { x = pill.x, y = pill.y + inset, width = pill.width, height = pill.height }
				-- score bar (360x48 at y 12) and its info line (to y 84), src/client/arena/ArenaHud.lua
				local scoreStrip = { x = fullW / 2 - 180, y = inset + 12, width = 360, height = 72 }
				local map = RaceHudMath.computeMinimapLayout(fullW, safeH, 0, true, inset)
				local mapRect = { x = map.x, y = map.y + inset, width = map.width, height = map.height }
				local timer = RaceHudMath.computeTimerRect(fullW, safeH)
				local others = {
					scoreStrip,
					mapRect,
					{ x = timer.x, y = timer.y + inset, width = timer.width, height = timer.height },
					RaceHudMath.computeTouchEnergyMeterRect(fullW, fullH),
				}
				assert(not intersects(pillRect, scoreStrip), label .. " pill under the score strip")
				assert(not intersects(pillRect, mapRect), label .. " pill under the minimap")
				for _, mode in { "steering_wheel", "accelerometer", "gyroscope", "buttons" } do
					local button = RaceHudMath.computeBallCamTouchRect(fullW, fullH, mode)
					local where = label .. " " .. mode
					assert(button.x >= 0 and button.y >= 0 and button.x + button.width <= fullW, where .. " on screen")
					assert(button.height >= 30, where .. " usable size")
					assert(not intersects(button, pillRect), where .. " button under the pill")
					for index, other in others do
						assert(not intersects(button, other), where .. " touch button overlaps HUD " .. index)
					end
					local area = RaceHudMath.computeBallArrowArea(fullW, safeH, fullH, mode)
					assert(area.width >= 40 and area.height >= 40, where .. " arrow has room")
					local arrowRect =
						{ x = area.x - 22, y = area.y + inset - 22, width = area.width + 44, height = area.height + 44 }
					assert(not intersects(arrowRect, button), where .. " arrow over the toggle")
					for index, control in RaceHudMath.computeTouchControlRects(fullW, fullH, mode) do
						local at = string.format("%s control %d", where, index)
						assert(not intersects(button, control), at .. " under the ball cam button")
						assert(not intersects(pillRect, control), at .. " under the ball cam pill")
						if index > 2 then
							assert(not intersects(arrowRect, control), at .. " under the ball arrow area")
						end
					end
				end
				local desktopMap = RaceHudMath.computeMinimapLayout(fullW, safeH, 0, false, inset)
				assert(not intersects(RaceHudMath.computeBallCamPillRect(fullW), {
					x = desktopMap.x,
					y = desktopMap.y,
					width = desktopMap.width,
					height = desktopMap.height,
				}), label .. " pill under the desktop minimap")
			end
		end,
	},
	{
		name = "ball arrow appears only off screen and points at the ball",
		fn = function()
			local area = { x = 40, y = 120, width = 1000, height = 500 }
			local tanFov = math.tan(math.rad(40))
			local function arrow(r: number, u: number, f: number)
				return RaceHudMath.computeBallArrow(r, u, f, tanFov, 16 / 9, area)
			end
			assert(arrow(0, 0, 10) == nil, "dead ahead is on screen")
			assert(arrow(5, 1, 10) == nil, "inside the frustum")
			local right = assert(arrow(40, 0, 10), "far right")
			assert(math.abs(right.x - 1040) < 1e-6 and math.abs(right.rotationDeg - 90) < 1e-6, "right edge")
			local left = assert(arrow(-40, 0, 10), "far left")
			assert(math.abs(left.x - 40) < 1e-6 and math.abs(left.rotationDeg + 90) < 1e-6, "left edge")
			local behind = assert(arrow(0, 3, -10), "behind")
			assert(math.abs(behind.y - 620) < 1e-6 and math.abs(behind.rotationDeg - 180) < 1e-6, "bottom edge")
			local exact = assert(arrow(0, 0, 0), "degenerate")
			assert(exact.x == exact.x and exact.y == exact.y, "no NaN")
		end,
	},
	{
		name = "touch HUD never overlaps the on-screen controls on phone and tablet screens",
		fn = function()
			-- { viewport width, viewport height, top bar inset }
			local screens = {
				{ 874, 402, 58 },
				{ 750, 362, 58 },
				{ 640, 360, 36 },
				{ 1180, 820, 58 },
				{ 667, 375, 36 },
				{ 667, 375, 58 },
				{ 844, 390, 36 },
				{ 844, 390, 58 },
				{ 932, 430, 36 },
				{ 932, 430, 58 },
				{ 1024, 768, 36 },
				{ 1024, 768, 58 },
				{ 1920, 1080, 58 },
				{ 2560, 1440, 58 },
			}
			for _, screen in screens do
				local fullW, fullH, inset = screen[1], screen[2], screen[3]
				local safeH = fullH - inset
				local label = string.format("%dx%d", fullW, fullH)
				local map = RaceHudMath.computeMinimapLayout(fullW, safeH, 0, true, inset)
				local mapRect = { x = map.x, y = map.y + inset, width = map.width, height = map.height }
				assert(mapRect.x >= 0 and mapRect.y >= inset, label .. " minimap on screen")
				assert(mapRect.height >= math.floor(0.15 * fullH), label .. " minimap readable")
				local timer = RaceHudMath.computeTimerRect(fullW, safeH)
				local lap = RaceHudMath.computeLapRect(fullW, safeH)
				assert(map.x + map.width <= math.min(timer.x, lap.x), label .. " minimap clear of timer and lap")

				local margin = RaceHudMath.computeTouchControlsHeight(fullH)
				local playerW = RaceHudMath.computePlayerIconRect(fullW, safeH, 8, margin, 1, true).width
				local rows = RaceHudMath.computePlayerListCount(safeH, margin, playerW, 8)
				local first = RaceHudMath.computePlayerIconRect(fullW, safeH, 8, margin, 1, true)
				local list = { x = first.x, y = first.y + inset, width = playerW, height = rows * (playerW + 2) - 2 }

				-- FPS pill (touch race) sits under Pause, clear of every control, the map and the HUD text
				local pill = RaceHudMath.computeFpsPillRect(fullW, safeH, "touchRace", inset)
				local pillRect = { x = pill.x, y = pill.y + inset, width = pill.width, height = pill.height }
				assert(not intersects(pillRect, mapRect), label .. " fps pill under the minimap")
				assert(not intersects(pillRect, list), label .. " fps pill under the player list")
				assert(
					not intersects(
						pillRect,
						{ x = timer.x, y = timer.y + inset, width = timer.width, height = timer.height }
					),
					label .. " fps pill under timer"
				)
				assert(
					not intersects(pillRect, { x = lap.x, y = lap.y + inset, width = lap.width, height = lap.height }),
					label .. " fps pill under lap"
				)
				assert(
					pillRect.x + pillRect.width <= fullW and pillRect.y + pillRect.height <= fullH,
					label .. " fps pill on screen"
				)
				local meter = RaceHudMath.computeTouchEnergyMeterRect(fullW, fullH)
				assert(meter.x + meter.width <= fullW and meter.y + meter.height <= fullH, label .. " meter on screen")
				for _, mode in { "steering_wheel", "accelerometer", "gyroscope", "buttons" } do
					local controls = RaceHudMath.computeTouchControlRects(fullW, fullH, mode)
					for index, control in controls do
						local where = string.format("%s %s control %d", label, mode, index)
						assert(not intersects(pillRect, control), where .. " under the fps pill")
						-- STK's Pause/Reset are 0.75 of a button (42 px at 375 high): accepted, never smaller
						assert(math.min(control.width, control.height) >= 40, where .. " is a usable touch target")
						assert(not intersects(mapRect, control), where .. " under the minimap")
						assert(not intersects(list, control), where .. " under the player list")
						-- The meter wraps the nitro button (the 4th rect) and touches nothing else
						if index ~= 4 then
							assert(not intersects(meter, control), where .. " under the nitro meter")
						end
					end
				end
			end
		end,
	},
	{
		name = "menu FPS pill stays out of the screen title, back button and name bar",
		fn = function()
			for _, size in { { 667, 339 }, { 750, 323 }, { 844, 354 }, { 932, 394 }, { 1024, 732 }, { 1920, 1022 } } do
				local w, h = size[1], size[2]
				local label = string.format("%dx%d", w, h)
				-- Screen titles are 70 % wide, centred (MenuGui makeHeader, LobbyPanel header)
				local header = { x = 0.15 * w, y = 0.005 * h, width = 0.70 * w, height = 0.085 * h }
				local back = { x = 0, y = 0, width = 64, height = 64 }
				local nameBar = { x = w - 12 - 230, y = 6, width = 230, height = 34 }
				local menu = RaceHudMath.computeFpsPillRect(w, h, "menu", 36)
				assert(not intersects(menu, header), label .. " pill over the title")
				assert(not intersects(menu, back), label .. " pill over the back button")
				assert(menu.x + menu.width <= w and menu.y >= 0, label .. " pill on screen")
				local main = RaceHudMath.computeFpsPillRect(w, h, "menuMain", 36)
				assert(not intersects(main, nameBar), label .. " main-menu pill over the name bar")
				assert(main.x >= 0 and main.y >= 0, label .. " main-menu pill on screen")
			end
		end,
	},
	{
		name = "player list stops at the bottom margin like STK's Top N",
		fn = function()
			assertEqual(RaceHudMath.computePlayerListCount(1080, 0, 60, 8), 8, "all fit on desktop")
			assertEqual(RaceHudMath.computePlayerListCount(344, 212, 35, 8), 2, "phone shows the leaders")
			assertEqual(RaceHudMath.computePlayerListCount(100, 90, 35, 8), 1, "always at least one")
		end,
	},
	{
		name = "computeScale matches sqrt(W/800) * sqrt(H/450) from race_gui.cpp:L378-L379",
		fn = function()
			assertNear(RaceHudMath.computeScale(800, 450), 1.0, 1e-6, "800x450 base scale")
			assertNear(RaceHudMath.computeScale(1280, 720), 1.6, 1e-6, "1280x720 scale")
			assertNear(RaceHudMath.computeScale(1920, 1080), 2.4, 1e-6, "1920x1080 scale")
		end,
	},
	{
		name = "computeSpeedometerRect and computeEnergyMeterRect match bottom-right layout",
		fn = function()
			-- At 800x450 (scale = 1.0): speedometer 128x128 at (648, 312); energy 94x94 at (696, 344)
			local sRect = RaceHudMath.computeSpeedometerRect(800, 450)
			assert(sRect.width == 128 and sRect.height == 128, "speedometer size at 800x450")
			assert(sRect.x == 648 and sRect.y == 312, "speedometer pos at 800x450")

			local eRect = RaceHudMath.computeEnergyMeterRect(800, 450)
			assert(eRect.width == 94 and eRect.height == 94, "energy meter size at 800x450")
			assert(eRect.x == 696 and eRect.y == 344, "energy meter pos at 800x450")

			-- Energy meter sits slightly closer to bottom-right corner than speedometer at 1920x1080 too
			local s1080 = RaceHudMath.computeSpeedometerRect(1920, 1080)
			local e1080 = RaceHudMath.computeEnergyMeterRect(1920, 1080)
			assert(s1080.width == 307 and e1080.width == 225, "1080p scaled dimensions")
			assert(e1080.x + e1080.width > s1080.x + s1080.width, "energy aligns further right than speedometer")
		end,
	},
	{
		name = "snapSpeedRatio enforces zero gate, 40 m/s ceiling, and 1/8 segment border snap",
		fn = function()
			assertNear(RaceHudMath.snapSpeedRatio(-5.0), 0.0, 1e-6, "reverse speed hidden")
			assertNear(RaceHudMath.snapSpeedRatio(0.0), 0.0, 1e-6, "zero speed hidden")
			assertNear(RaceHudMath.snapSpeedRatio(50.0), 1.0, 1e-6, "clamped above 40 m/s")
			assertNear(RaceHudMath.snapSpeedRatio(20.0), 0.5 - 0.0045, 1e-6, "border snap at 0.5")
			assertNear(RaceHudMath.snapSpeedRatio(10.0), 0.25 - 0.0045, 1e-6, "border snap at 0.25")
			assertNear(RaceHudMath.snapSpeedRatio(15.0), 0.375 - 0.0045, 1e-6, "border snap at 0.375")
			assertNear(RaceHudMath.snapSpeedRatio(12.0), 0.30, 1e-6, "mid-segment unclipped")
		end,
	},
	{
		name = "snapNitroRatio enforces bounds and 1/5 segment border snap",
		fn = function()
			assertNear(RaceHudMath.snapNitroRatio(0.0, 20.0), 0.0, 1e-6, "empty nitro")
			assertNear(RaceHudMath.snapNitroRatio(25.0, 20.0), 1.0, 1e-6, "clamped full nitro")
			assertNear(RaceHudMath.snapNitroRatio(4.0, 20.0), 0.2 - 0.003, 1e-6, "border snap at 0.2")
			assertNear(RaceHudMath.snapNitroRatio(10.0, 20.0), 0.5, 1e-6, "mid-segment unclipped")
		end,
	},
	{
		name = "radial sweep angles traverse monotonically within half-plane bounds",
		fn = function()
			local s0 = RaceHudMath.computeSpeedSweepAngleDeg(0.0)
			local sHalf = RaceHudMath.computeSpeedSweepAngleDeg(0.5)
			local sFull = RaceHudMath.computeSpeedSweepAngleDeg(1.0)
			assert(s0 < sHalf and sHalf < sFull, "speed sweep increases CW monotonically")
			assert(sHalf - s0 < 180.0 and sFull - sHalf < 180.0, "each speed half spans < 180 deg")

			local n0 = RaceHudMath.computeNitroSweepAngleDeg(0.0)
			local nFull = RaceHudMath.computeNitroSweepAngleDeg(1.0)
			assert(n0 > nFull, "nitro sweep decreases CCW monotonically")
			assert(n0 - nFull < 180.0, "nitro arc spans < 180 deg")
		end,
	},
	{
		name = "getModeVisibility reproduces STK per-mode HUD flags from src/modes/*.hpp",
		fn = function()
			local normal = RaceHudMath.getModeVisibility("NORMAL_RACE", { isRacePhase = true, numKarts = 4 })
			assert(
				normal.showTimer and normal.showRankDigit and normal.showLaps and normal.showLapsTarget,
				"normal race"
			)
			assert(normal.showMiniMap and normal.showPlayerIcons and normal.showSpeedAndEnergy, "normal race widgets")

			local lapTrial = RaceHudMath.getModeVisibility("LAP_TRIAL", { isRacePhase = true, numKarts = 2 })
			assert(lapTrial.showTimer and lapTrial.showLaps and not lapTrial.showLapsTarget, "lap trial hides target")

			local soccer = RaceHudMath.getModeVisibility("SOCCER", { isRacePhase = true, soccerPlayerList = false })
			assert(soccer.showTimer and not soccer.showRankDigit and not soccer.showLaps, "soccer mode")
			assert(not soccer.showPlayerIcons, "soccer player list option respected")

			local overworld = RaceHudMath.getModeVisibility("OVERWORLD", { isRacePhase = true })
			assert(not overworld.showTimer and not overworld.showRankDigit and not overworld.showLaps, "overworld")

			local tutorial = RaceHudMath.getModeVisibility("TUTORIAL", { isRacePhase = true })
			assert(not tutorial.showTimer and not tutorial.showLaps and not tutorial.showPlayerIcons, "tutorial")

			local ftl = RaceHudMath.getModeVisibility("FOLLOW_THE_LEADER", { isRacePhase = true, numKarts = 6 })
			assert(
				ftl.showTimer and ftl.showRankDigit and not ftl.showLaps and ftl.showMiniMap,
				"FTL: timer + rank, no laps"
			)

			local egg = RaceHudMath.getModeVisibility("EASTER_EGG_HUNT", { isRacePhase = true, numKarts = 1 })
			assert(
				egg.showTimer and not egg.showRankDigit and not egg.showLaps,
				"egg hunt: timer, no rank (m_display_rank)"
			)

			local countdown = RaceHudMath.getModeVisibility("TIME_TRIAL", { isRacePhase = false })
			assert(not countdown.showTimer and countdown.showMiniMap and not countdown.showSpeedAndEnergy, "countdown")
		end,
	},
	{
		name = "formatRaceTime, computeTimerRect, computeRankAnchor, and computePlayerIconRect match STK",
		fn = function()
			assert(RaceHudMath.formatRaceTime(0) == "00:00.000", "zero time")
			assert(RaceHudMath.formatRaceTime(-2.5) == "00:00.000", "negative clamped")
			assert(RaceHudMath.formatRaceTime(65.432) == "01:05.432", "mm:ss.mmm formatting")
			assert(RaceHudMath.formatRaceTime(4000.0) == "59:59.999", "capped at 59:59.999")

			local tRect = RaceHudMath.computeTimerRect(800, 450)
			assert(tRect.y == 9 and tRect.x + tRect.width == 790, "top-right timer margin 10 and 2% Y")

			local sRect = RaceHudMath.computeSpeedometerRect(800, 450)
			local rAnchor = RaceHudMath.computeRankAnchor(sRect)
			assert(rAnchor.x == sRect.x + math.floor(0.64 * sRect.width), "rank X = 0.64 * meter_width")
			assert(
				rAnchor.y == sRect.y + sRect.height - math.floor(0.49 * sRect.height),
				"rank Y = -0.49 * meter_height"
			)

			local pRect = RaceHudMath.computePlayerIconRect(1024, 720, 1, 180, 1, true)
			assert(pRect.x == 10 and pRect.y == 25 and pRect.width == 60, "top-left local kart icon at 1024w")
		end,
	},
	{
		name = "projectToMinimap matches Graph::makeMiniMap & Track::mapPoint2MiniMap for outline and kart dot",
		fn = function()
			local layout = RaceHudMath.computeMinimapLayout(800, 450, 0)
			assert(layout.width == 168 and layout.x == 9 and layout.mapBottom == 9, "minimap layout at 800x450")

			-- Symmetric 512x512 arena: origin maps to exact center of minimap
			local arenaPts = {
				{ x = -256, z = -256 },
				{ x = 256, z = 256 },
			}
			local bounds = RaceHudMath.computeMinimapBounds(arenaPts)
			assertNear(bounds.range, 512, 1e-6, "arena range")

			local cx, cy = RaceHudMath.projectToMinimap(0, 0, bounds, 200, 200, false)
			assertNear(cx, 100, 1e-6, "origin maps to minimap center X")
			assertNear(cy, 100, 1e-6, "origin maps to minimap center Y")

			-- Corners: (+X, +Z_stk) -> right-top (200, 0); (-X, -Z_stk) -> left-bottom (0, 200)
			local rtx, rty = RaceHudMath.projectToMinimap(256, 256, bounds, 200, 200, false)
			assertNear(rtx, 200, 1e-6, "maxX -> right edge")
			assertNear(rty, 0, 1e-6, "maxZ -> top edge")
			local lbx, lby = RaceHudMath.projectToMinimap(-256, -256, bounds, 200, 200, false)
			assertNear(lbx, 0, 1e-6, "minX -> left edge")
			assertNear(lby, 200, 1e-6, "minZ -> bottom edge")

			-- Soccer blue-team invertXZ flips both axes cleanly even on asymmetric bounds
			local asymBounds = RaceHudMath.computeMinimapBounds({ { x = -10, z = 0 }, { x = 30, z = 20 } })
			assertNear(asymBounds.range, 40, 1e-6, "asymmetric max(dx, dz)")
			local ix, iy = RaceHudMath.projectToMinimap(30, 20, asymBounds, 100, 100, true)
			assertNear(ix, 0, 1e-6, "inverted maxX -> 0")
			assertNear(iy, 100, 1e-6, "inverted maxZ -> mapHeight")
		end,
	},
	{
		name = "computeBasketballMarkers projects every ball with the player icon size (race_gui.cpp:L751-L768)",
		fn = function()
			local layout = RaceHudMath.computeMinimapLayout(1920, 960, 0)
			assertEqual(layout.playerIconSize, 40, "20 px at 2x scaling")
			local bounds = RaceHudMath.computeMinimapBounds({ { x = -256, z = -256 }, { x = 256, z = 256 } })
			local markers = RaceHudMath.computeBasketballMarkers(
				{ { x = 0, z = 0 }, { x = 256, z = 256 }, { x = -256, z = -256 } },
				bounds,
				200,
				200,
				false,
				layout.playerIconSize
			)
			assertEqual(#markers, 3, "one marker per ball")
			assertNear(markers[1].x, 100, 1e-6, "centre x")
			assertNear(markers[1].y, 100, 1e-6, "centre y")
			assertNear(markers[2].x, 200, 1e-6, "max corner x")
			assertNear(markers[2].y, 0, 1e-6, "max corner y")
			assertNear(markers[3].x, 0, 1e-6, "min corner x")
			assertNear(markers[3].y, 200, 1e-6, "min corner y")
			for _, marker in markers do
				assertEqual(marker.size, layout.playerIconSize, "sized like the player icon")
			end

			local inverted = RaceHudMath.computeBasketballMarkers({ { x = 256, z = 256 } }, bounds, 200, 200, true, 21)
			assertNear(inverted[1].x, 0, 1e-6, "inverted x")
			assertNear(inverted[1].y, 200, 1e-6, "inverted y")
			assertEqual(inverted[1].size, 20, "integer half size like upstream")

			local cleared = RaceHudMath.computeBasketballMarkers({}, bounds, 200, 200, false, 20)
			assertEqual(#cleared, 0, "no balls, no markers: the HUD destroys all of them")
		end,
	},
	{
		name = "computePowerupLayout matches RaceGUIBase::drawPowerupIcons (race_gui_base.cpp:L380-L456)",
		fn = function()
			-- Empty or hidden returns zero icons
			local empty = RaceHudMath.computePowerupLayout(800, 450, 0, 0)
			assertEqual(#empty.rects, 0, "count 0 has no icons")
			local hidden = RaceHudMath.computePowerupLayout(800, 450, 2, 2)
			assertEqual(#hidden.rects, 0, "display=2 hides powerup HUD")

			-- At reference 800x450: scale=1, nSize=64, itemSpacing=32, y1=20
			-- count=1 -> x1 = 400 - 16 = 384, x2 = 384 - 16 = 368 (centered on 400)
			local single = RaceHudMath.computePowerupLayout(800, 450, 1, 0)
			assertEqual(#single.rects, 1, "count 1 emits 1 icon")
			assertEqual(single.iconSize, 64, "ref iconSize=64")
			assertEqual(single.rects[1].x, 368, "single centered x2")
			assertEqual(single.rects[1].y, 20, "top margin 20")
			assertEqual(single.manyText, nil, "no xN label for count=1")

			-- count=3 -> 3 overlapping icons spaced by 32 px
			local triple = RaceHudMath.computePowerupLayout(800, 450, 3, 0)
			assertEqual(#triple.rects, 3, "count 3 emits 3 stacked icons")
			assertEqual(triple.rects[2].x - triple.rects[1].x, 32, "spacing is 32 px")
			assertEqual(triple.rects[3].x - triple.rects[2].x, 32, "spacing is 32 px")

			-- count=6 (> MAX_STACK=5) -> collapses to 1 icon + "x6" label
			local many = RaceHudMath.computePowerupLayout(800, 450, 6, 0)
			assertEqual(#many.rects, 1, "count > 5 renders 1 icon")
			assertEqual(many.manyText, "x6", "count > 5 renders x6 label")
			assertEqual(many.manyRect ~= nil, true, "count > 5 computes manyRect")

			-- Ultrawide W/H > 2.0 shifts anchor to 3*W/4 (race_gui_base.cpp:L411-L415)
			local ultrawide = RaceHudMath.computePowerupLayout(1000, 450, 1, 0)
			assertEqual(ultrawide.rects[1].x > 650, true, "ultrawide shifts to 3/4 viewport width")
		end,
	},
	{
		name = "player status badges use the STK rects and draw order (race_gui_base.cpp:L1212-L1254)",
		fn = function()
			local playerW = RaceHudMath.computePlayerIconRect(1024, 720, 8, 180, 1, true).width
			local aiW = RaceHudMath.computePlayerIconRect(1024, 720, 8, 180, 2, false).width
			for _, w in { playerW, aiW } do
				local all = RaceHudMath.computePlayerStatusBadges(w, ItemTuning.ATTACHMENT_PARACHUTE, 60, true)
				assertEqual(#all, 3, "plunger, attachment and lap flag")
				assertEqual(all[1].kind, "plunger", "drawn first")
				assertEqual(all[2].kind, "attachment", "drawn second")
				assertEqual(all[3].kind, "lapFlag", "drawn last, over the attachment")
				assertEqual(all[1].x, 10, "plunger x+10")
				assertEqual(all[2].x, -20, "attachment x-20")
				assertEqual(all[3].x, -20, "lap flag shares the attachment rect")
				for i, badge in all do
					assertEqual(badge.y, -10, "y-10")
					assertEqual(badge.size, w, "badge is as wide as the kart icon")
					assertEqual(badge.zIndex > 5, true, "above the held powerup and its count")
					if i > 1 then
						assertEqual(badge.zIndex > all[i - 1].zIndex, true, "later draws sit on top")
					end
				end
			end
		end,
	},
	{
		name = "attachment badge shows for the affected kart only, local or AI",
		fn = function()
			for _, affected in { "local", "ai_2" } do
				local entries = badgeEntries()
				findEntry(entries, affected).attachmentType = ItemTuning.ATTACHMENT_PARACHUTE
				for _, ranked in Standings.compute(entries) do
					local badges = badgesFor(ranked.entry)
					if ranked.id == affected then
						assertEqual(#badges, 1, affected .. " has one badge")
						assertEqual(badges[1].kind, "attachment", "attachment badge")
						assertEqual(badges[1].attachmentType, ItemTuning.ATTACHMENT_PARACHUTE, "parachute")
					else
						assertEqual(#badges, 0, ranked.id .. " has no badge")
					end
				end
			end
		end,
	},
	{
		name = "attachment badge follows its kart when the standings reorder",
		fn = function()
			local entries = badgeEntries()
			local target = findEntry(entries, "ai_2")
			target.attachmentType = ItemTuning.ATTACHMENT_PARACHUTE
			assertEqual(badgeRow(Standings.compute(entries)), 3, "starts third")
			target.distance = 500.0
			assertEqual(badgeRow(Standings.compute(entries)), 1, "moves to first with its kart")
		end,
	},
	{
		name = "status badges clear as soon as the state ends",
		fn = function()
			local entries = badgeEntries()
			local target = findEntry(entries, "ai_1")
			target.attachmentType = ItemTuning.ATTACHMENT_BOMB
			target.plungerTicks = 1
			assertEqual(#badgesFor(target), 2, "plunger and bomb")
			target.plungerTicks = 0
			assertEqual(#badgesFor(target), 1, "plunger gone at 0 ticks")
			target.attachmentType = ItemTuning.ATTACHMENT_NONE
			assertEqual(#badgesFor(target), 0, "attachment gone on ATTACHMENT_NONE")
			target.finished = true
			local finished = badgesFor(target)
			assertEqual(#finished, 1, "finished kart shows the flag")
			assertEqual(finished[1].kind, "lapFlag", "lap flag")
			assertEqual(#RaceHudMath.computePlayerStatusBadges(40, nil, nil, nil), 0, "missing state draws nothing")
		end,
	},
}

local function describe(raceTick: number, musicEnabled: boolean?, hasMusic: boolean?)
	local phase = RaceState.phaseAtTick(raceTick)
	return RaceHudMath.computeMusicDescription(phase, raceTick, musicEnabled ~= false, hasMusic ~= false)
end

table.insert(tests, {
	name = "music credit: from GO for 8 s, sliding in and out over the first and last tenth",
	fn = function()
		local go = RaceState.GO_TICK
		assert(RaceHudMath.MUSIC_CREDIT_SEC == 8.0, "stk_config.xml credits music=8")
		for _, tick in { 0, 200, RaceState.READY_START_TICK, RaceState.SET_START_TICK, go - 1 } do
			assert(not describe(tick).visible, "hidden before GO at " .. tick)
		end
		local atGo = describe(go)
		assert(atGo.visible and atGo.t == 0 and atGo.resize == 0, "appears at GO, fully slid out")
		local half = describe(go + 48) -- 0.4 s
		assert(half.visible and math.abs(half.resize - 0.5) < 1e-9, "halfway in at 0.4 s")
		assert(math.abs(describe(go + 96).resize - 1) < 1e-9, "fully in at 0.8 s")
		assert(describe(go + 480).resize == 1, "held mid-window")
		assert(math.abs(describe(go + 864).resize - 1) < 1e-9, "starts leaving at 7.2 s")
		assert(math.abs(describe(go + 912).resize - 0.5) < 1e-9, "halfway out at 7.6 s")
		local last = describe(go + 959)
		assert(last.visible and last.resize > 0 and last.resize < 0.02, "almost gone")
		assert(not describe(RaceState.RACE_START_TICK).visible, "gone when MUSIC_PHASE ends")
		assert(not describe(go + 5000).visible, "never returns during the race")
		assert(not describe(0).visible, "a new race starts hidden")
		for _, phase in { "DELAY_FINISH_PHASE", "RESULT_DISPLAY_PHASE" } do
			assert(not RaceHudMath.computeMusicDescription(phase, go + 100, true, true).visible, "hidden in " .. phase)
		end
	end,
})

table.insert(tests, {
	name = "music credit: hidden with music off or on a silent track",
	fn = function()
		local tick = RaceState.GO_TICK + 240
		assert(describe(tick).visible, "control")
		assert(not describe(tick, false, true).visible, "music off")
		assert(not describe(tick, true, false).visible, "no track music")
	end,
})

table.insert(tests, {
	name = "music credit: layout follows drawGlobalMusicDescription",
	fn = function()
		local fh = RaceHudMath.computeStkFontHeight(1280, 720, 1.0)
		assert(fh == 30, "22 px face and 7/5 line at 720p, got " .. fh)
		assert(RaceHudMath.computeStkFontHeight(1920, 1080, 1.0) == 46, "scales with resolution")

		-- Fully slid in, t = 0: sin = 0, cos = 1, so only the height pulses
		local l = RaceHudMath.computeMusicDescriptionLayout(1280, 720, 30, 0, 1, 100, 200)
		local textY = 720 - 60
		assert(l.title.x == 640 + 30 - 100 and l.title.width == 200, "centred one fh right of the middle")
		assert(l.title.y == textY - 15, "title centred on text_y")
		assert(l.composer.y == l.title.y + 30, "composer one line below")
		local noteX = 640 - 100 - 30 - 30
		local noteY = 720 - 75
		assert(l.icon.width == 60 and l.icon.height == 67, "icon 2 fh plus pulse")
		assert(l.icon.x == noteX + 30 - 30 and l.icon.y == noteY + 30 - 33.5, "icon centre")

		local hidden = RaceHudMath.computeMusicDescriptionLayout(1280, 720, 30, 0, 0, 100, 200)
		assert(hidden.title.y == 720 + 30 - 15, "text starts below the screen")
		assert(hidden.icon.width == 0 and hidden.icon.height == 0, "icon starts at zero size")

		local wide = RaceHudMath.computeMusicDescriptionLayout(900, 720, 30, 0, 1, 5000, 100)
		assert(wide.title.width == 600, "text capped at two thirds of the screen")
	end,
})

table.insert(tests, {
	name = "wrong way: triggers after > 1.0 s backwards at both 60 FPS and 540 FPS",
	fn = function()
		for _, fps in { 60, 540 } do
			local dt = 1.0 / fps
			local state = RaceHudMath.createWrongWayState()
			local triggered = false
			for i = 1, fps * 2 do
				local active = RaceHudMath.stepWrongWay(state, {
					dt = dt,
					linVel = { x = 0, y = 0, z = -15 },
					kartForward = { x = 0, y = 0, z = -1 },
					trackDir = { x = 0, y = 0, z = 1 },
					isForkNode = false,
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
					isPaused = false,
				})
				local elapsed = i * dt
				if elapsed <= 1.0 - 1e-6 then
					assertEqual(active, false, string.format("%d FPS: hidden at %.4fs", fps, elapsed))
				end
				if active then
					triggered = true
				end
			end
			assertEqual(triggered, true, string.format("%d FPS: triggered after 1.0 s", fps))
			assert(state.timerSec <= RaceHudMath.WRONG_WAY_MAX_TIMER_SEC + 1e-6, "timer capped at 2.0 s")
		end
	end,
})

table.insert(tests, {
	name = "wrong way: brief spins, wide drifts (<120 deg), standstill, reverse gear, and forks do not trigger",
	fn = function()
		-- 1) Brief spin (< 1.0 s) does not trigger
		local spinState = RaceHudMath.createWrongWayState()
		for _ = 1, 50 do -- 50/60 = 0.833 s
			assertEqual(
				RaceHudMath.stepWrongWay(spinState, {
					dt = 1 / 60,
					linVel = { x = 0, y = 0, z = -12 },
					kartForward = { x = 0, y = 0, z = -1 },
					trackDir = { x = 0, y = 0, z = 1 },
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				}),
				false,
				"brief spin < 1.0 s"
			)
		end

		-- 2) Wide drift at 115 deg (<= 120 deg threshold) does not trigger
		local driftRad = math.rad(115)
		local driftState = RaceHudMath.createWrongWayState()
		for _ = 1, 120 do
			assertEqual(
				RaceHudMath.stepWrongWay(driftState, {
					dt = 1 / 60,
					linVel = { x = math.sin(driftRad) * 15, y = 0, z = math.cos(driftRad) * 15 },
					kartForward = { x = math.sin(driftRad), y = 0, z = math.cos(driftRad) },
					trackDir = { x = 0, y = 0, z = 1 },
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				}),
				false,
				"115 deg drift"
			)
		end

		-- 3) Standing still while facing backwards does not trigger
		local idleState = RaceHudMath.createWrongWayState()
		for _ = 1, 120 do
			assertEqual(
				RaceHudMath.stepWrongWay(idleState, {
					dt = 1 / 60,
					linVel = { x = 0, y = 0, z = 0 },
					kartForward = { x = 0, y = 0, z = -1 },
					trackDir = { x = 0, y = 0, z = 1 },
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				}),
				false,
				"standing still"
			)
		end

		-- 4) Reversing in reverse gear while facing forward (localFwdSpeed < 0) does not trigger
		local revGearState = RaceHudMath.createWrongWayState()
		for _ = 1, 120 do
			assertEqual(
				RaceHudMath.stepWrongWay(revGearState, {
					dt = 1 / 60,
					linVel = { x = 0, y = 0, z = -6 },
					kartForward = { x = 0, y = 0, z = 1 },
					trackDir = { x = 0, y = 0, z = 1 },
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				}),
				false,
				"reverse gear facing forward"
			)
		end

		-- 5) Fork node suppresses accumulation
		local forkState = RaceHudMath.createWrongWayState()
		for _ = 1, 120 do
			assertEqual(
				RaceHudMath.stepWrongWay(forkState, {
					dt = 1 / 60,
					linVel = { x = 0, y = 0, z = -15 },
					kartForward = { x = 0, y = 0, z = -1 },
					trackDir = { x = 0, y = 0, z = 1 },
					isForkNode = true,
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				}),
				false,
				"fork node"
			)
		end
	end,
})

table.insert(tests, {
	name = "wrong way: clears immediately on turning forward, rescue, finish, pause, or countdown",
	fn = function()
		local function triggerState(): RaceHudMath.WrongWayState
			local s = RaceHudMath.createWrongWayState()
			for _ = 1, 90 do
				RaceHudMath.stepWrongWay(s, {
					dt = 1 / 60,
					linVel = { x = 0, y = 0, z = -15 },
					kartForward = { x = 0, y = 0, z = -1 },
					trackDir = { x = 0, y = 0, z = 1 },
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				})
			end
			assertEqual(s.active, true, "precondition active")
			return s
		end

		-- Turn back forward -> clears on single step
		local sTurn = triggerState()
		assertEqual(
			RaceHudMath.stepWrongWay(sTurn, {
				dt = 1 / 60,
				linVel = { x = 0, y = 0, z = 5 },
				kartForward = { x = 0, y = 0, z = 1 },
				trackDir = { x = 0, y = 0, z = 1 },
				racePhase = "RACE_PHASE",
				raceFinished = false,
				isInAnimation = false,
			}),
			false,
			"cleared on turning forward"
		)
		assertEqual(sTurn.timerSec, 0, "timer reset on turning forward")

		-- Rescue / explosion animation -> clears immediately
		local sRescue = triggerState()
		assertEqual(
			RaceHudMath.stepWrongWay(sRescue, {
				dt = 1 / 60,
				linVel = { x = 0, y = 0, z = -15 },
				kartForward = { x = 0, y = 0, z = -1 },
				trackDir = { x = 0, y = 0, z = 1 },
				racePhase = "RACE_PHASE",
				raceFinished = false,
				isInAnimation = true,
			}),
			false,
			"cleared on rescue/animation"
		)

		-- Race finished -> clears immediately
		local sFin = triggerState()
		assertEqual(
			RaceHudMath.stepWrongWay(sFin, {
				dt = 1 / 60,
				linVel = { x = 0, y = 0, z = -15 },
				kartForward = { x = 0, y = 0, z = -1 },
				trackDir = { x = 0, y = 0, z = 1 },
				racePhase = "RACE_PHASE",
				raceFinished = true,
				isInAnimation = false,
			}),
			false,
			"cleared on finish"
		)

		-- Paused -> clears immediately
		local sPause = triggerState()
		assertEqual(
			RaceHudMath.stepWrongWay(sPause, {
				dt = 1 / 60,
				linVel = { x = 0, y = 0, z = -15 },
				kartForward = { x = 0, y = 0, z = -1 },
				trackDir = { x = 0, y = 0, z = 1 },
				racePhase = "RACE_PHASE",
				raceFinished = false,
				isInAnimation = false,
				isPaused = true,
			}),
			false,
			"cleared on pause"
		)

		-- Countdown phases suppress
		for _, phase in { "TRACK_INTRO_PHASE", "READY_PHASE", "SET_PHASE", "GO_PHASE" } do
			local sCd = triggerState()
			assertEqual(
				RaceHudMath.stepWrongWay(sCd, {
					dt = 1 / 60,
					linVel = { x = 0, y = 0, z = -15 },
					kartForward = { x = 0, y = 0, z = -1 },
					trackDir = { x = 0, y = 0, z = 1 },
					racePhase = phase,
					raceFinished = false,
					isInAnimation = false,
				}),
				false,
				"suppressed in " .. phase
			)
		end
	end,
})

table.insert(tests, {
	name = "wrong way: works across branching, multi-level, and reverse-mode ported tracks",
	fn = function()
		-- Sandtrack fork node (fromQuad = 148)
		local sand = TrackRegistry.get("sandtrack")
		local _, isFork148 =
			CheckManager.getDrivelineQuadDirection(sand.drivelineQuadCenters, 148, sand.drivelineBranches, 0)
		assertEqual(isFork148, true, "sandtrack quad 148 is a fork")

		-- Sandtrack temple branch & XR591 & Abyss multi-level checks
		for _, trackCfg in
			{
				sand,
				TrackRegistry.get("xr591"),
				TrackRegistry.get("abyss"),
				TrackRegistry.getOriented("sandtrack", true),
			}
		do
			local qIdx, brIdx = CheckManager.findNearestQuadOnGraph(
				trackCfg.drivelineQuadCenters,
				trackCfg.drivelineBranches,
				trackCfg.startPos,
				0,
				nil
			)
			assert(qIdx > 0, trackCfg.trackId .. " resolved start quad")
			local dir, isFork = CheckManager.getDrivelineQuadDirection(
				trackCfg.drivelineQuadCenters,
				qIdx,
				trackCfg.drivelineBranches,
				brIdx
			)
			assertEqual(isFork, false, trackCfg.trackId .. " start is not a fork")
			local len = math.sqrt(dir.x * dir.x + dir.y * dir.y + dir.z * dir.z)
			assert(len > 1e-4, trackCfg.trackId .. " tangent nonzero")
			local fwd = { x = math.sin(trackCfg.startYawRad), y = 0, z = math.cos(trackCfg.startYawRad) }
			local dotFwd = (fwd.x * dir.x + fwd.z * dir.z) / len
			assert(dotFwd > 0.3, trackCfg.trackId .. " start yaw aligns with driveline tangent")

			-- Driving opposite to dir triggers; driving along dir does not
			local revFwd = { x = -dir.x / len, y = -dir.y / len, z = -dir.z / len }
			local s = RaceHudMath.createWrongWayState()
			for _ = 1, 90 do
				RaceHudMath.stepWrongWay(s, {
					dt = 1 / 60,
					linVel = { x = revFwd.x * 15, y = revFwd.y * 15, z = revFwd.z * 15 },
					kartForward = revFwd,
					trackDir = dir,
					isForkNode = isFork,
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				})
			end
			assertEqual(s.active, true, trackCfg.trackId .. " triggers when driving backwards")
		end
	end,
})

table.insert(tests, {
	name = "wrong way: banner rect never overlaps desktop powerups or mobile touch controls",
	fn = function()
		for _, vp in { { 800, 450 }, { 1280, 720 }, { 1920, 1080 } } do
			local ww = RaceHudMath.computeWrongWayRect(vp[1], vp[2], 1.0)
			local pu = RaceHudMath.computePowerupLayout(vp[1], vp[2], 3, 0)
			for _, pr in pu.rects do
				assert(not intersects(ww, pr), string.format("%dx%d wrong way clear of powerup", vp[1], vp[2]))
			end
		end

		local screens = { { 874, 402, 58 }, { 750, 362, 58 }, { 640, 360, 36 }, { 1180, 820, 58 } }
		for _, screen in screens do
			local fullW, fullH, inset = screen[1], screen[2], screen[3]
			local safeH = fullH - inset
			local ww = RaceHudMath.computeWrongWayRect(fullW, safeH, 1.0)
			local wwFull = { x = ww.x, y = ww.y + inset, width = ww.width, height = ww.height }
			for _, mode in { "steering_wheel", "accelerometer", "gyroscope", "buttons" } do
				for idx, ctrl in RaceHudMath.computeTouchControlRects(fullW, fullH, mode) do
					assert(
						not intersects(wwFull, ctrl),
						string.format("%dx%d %s ctrl %d clear of wrong way", fullW, fullH, mode, idx)
					)
				end
			end
		end
	end,
})

table.insert(tests, {
	name = "arena modes hide the lap counter and are recognised as arena modes",
	fn = function()
		for _, mode in { "SOCCER", "THREE_STRIKES", "FREE_FOR_ALL", "CAPTURE_THE_FLAG" } do
			assertEqual(RaceHudMath.isArenaMode(mode), true, mode .. " is an arena mode")
			local vis =
				RaceHudMath.getModeVisibility(mode :: RaceHudMath.RaceMode, { isRacePhase = true, hasNavMesh = true })
			assertEqual(vis.showLaps, false, mode .. " has no lap counter (race_gui.cpp:L1377 raceHasLaps)")
			assertEqual(vis.showMiniMap, true, mode .. " keeps its mini map")
		end
		for _, mode in { "NORMAL_RACE", "TIME_TRIAL", "FOLLOW_THE_LEADER", "EASTER_EGG_HUNT" } do
			assertEqual(RaceHudMath.isArenaMode(mode), false, mode .. " is not an arena mode")
		end
		assertEqual(
			RaceHudMath.getModeVisibility("NORMAL_RACE", { isRacePhase = true }).showLaps,
			true,
			"races keep laps"
		)
	end,
})

table.insert(tests, {
	name = "the FPS pill never covers the arena score bar or its info line",
	fn = function()
		-- ArenaHud: ScoreBar 360 x 48 at (centre, 12); info label 360 x 22 at (centre - 180, 62)
		for _, size in { { 1280, 720 }, { 1920, 1080 }, { 800, 450 }, { 640, 360 } } do
			local w, h = size[1], size[2]
			local bar = { x = math.floor(w / 2) - 180, y = 12, width = 360, height = 48 }
			local info = { x = math.floor(w / 2) - 180, y = 62, width = 360, height = 22 }
			local pill = RaceHudMath.computeFpsPillRect(w, h, "arenaRace", 0)
			assert(not intersects(pill, bar), string.format("%dx%d pill clear of the score bar", w, h))
			assert(not intersects(pill, info), string.format("%dx%d pill clear of the info line", w, h))
			assert(pill.x >= 0 and pill.x + pill.width <= w, string.format("%dx%d pill on screen", w, h))
			-- the plain race pill is centred and WOULD overlap the bar (the bug this context fixes)
			if w >= 800 then
				assert(intersects(RaceHudMath.computeFpsPillRect(w, h, "race", 0), bar), "race pill overlaps the bar")
			end
		end
	end,
})

table.insert(tests, {
	name = "wrong-way detection stays off in arena modes",
	fn = function()
		local state = RaceHudMath.createWrongWayState()
		for _, mode in { "SOCCER", "FREE_FOR_ALL", "THREE_STRIKES", "CAPTURE_THE_FLAG" } do
			local active = RaceHudMath.stepWrongWay(
				state,
				{
					raceMode = mode,
					dt = 5.0,
					linVel = { x = 0, y = 0, z = -20 },
					kartForward = { x = 0, y = 0, z = 1 },
					trackDir = { x = 0, y = 0, z = -1 },
					racePhase = "RACE_PHASE",
				} :: any
			)
			assertEqual(active, false, mode .. " never shows wrong way")
		end
	end,
})

table.insert(tests, {
	name = "standings portrait: squash stays inside its slot, rescue slide is left of it and returns to (0, 0)",
	fn = function()
		for _, slotW in { 24, 67, 81 } do
			local squashScale = 1.0
			local maxFinal = 0
			-- 0.5 s normal, 1.2 s squash only (no rescue), 2 s recovery, at 60 FPS
			for frame = 0, 225 do
				local t = frame / 60.0
				local squashed = t >= 1.1 and t < 1.7
				squashScale = RaceHudMath.stepIconSquashScale(squashScale, squashed, 1 / 60)
				local rect = RaceHudMath.computePlayerPortraitRect(slotW, squashScale)
				assertEqual(rect.x, 0, "squash alone never moves x (frame " .. frame .. ")")
				assertEqual(rect.width, slotW, "width is the slot width")
				assertEqual(rect.y >= 0 and rect.y + rect.height <= slotW + 1e-9, true, "vertically inside the slot")
				maxFinal = math.max(maxFinal, rect.height)
			end
			assertNear(maxFinal, slotW, 1e-9, "unsquashed portrait fills the slot")
			local squashedRect = RaceHudMath.computePlayerPortraitRect(slotW, 0.5)
			assertNear(squashedRect.y, slotW / 4, 1e-9, "squash draws y+w/4 .. y+3w/4 (race_gui_base.cpp:L1141-L1151)")
			assertNear(squashedRect.height, slotW / 2, 1e-9, "squash halves the height")

			-- Rescue (race_gui_base.cpp:L1126-L1136): remaining time t = 1.2 s .. 0 in 144 ticks
			local minX, prevX = 0, 0
			for tick = 144, 1, -1 do
				local rect = RaceHudMath.computePlayerPortraitRect(slotW, 0.5, tick / 120.0)
				assertEqual(rect.width, slotW, "rescue copy keeps the full slot width")
				assertEqual(rect.height, slotW, "rescued kart is never drawn squashed")
				assertEqual(rect.y, 0, "rescue slide is purely horizontal")
				assertEqual(rect.x <= 0, true, "slides LEFT of the slot, never right")
				assertNear(rect.x, -100 * math.sin(0.5 * math.pi * tick / 120.0), 1e-9, "100 * sin(pi/2 * t) px")
				minX = math.min(minX, rect.x)
				if tick == 144 then
					prevX = rect.x
				end
			end
			assertNear(prevX, -100 * math.sin(0.6 * math.pi), 1e-9, "starts ~95 px left")
			assertNear(minX, -100, 0.05, "peaks at 100 px left (t = 1 s)")
			-- Past t = 1 s the offset eases monotonically back to the slot centre
			local last = -100
			for tick = 120, 0, -1 do
				local x = RaceHudMath.computePlayerPortraitRect(slotW, 1.0, tick / 120.0).x
				assertEqual(x >= last - 1e-9, true, "monotone return (tick " .. tick .. ")")
				last = x
			end
			local done = RaceHudMath.computePlayerPortraitRect(slotW, 1.0, 0)
			assertEqual(done.x, 0, "back at x = 0 when the rescue ends")
			assertEqual(done.y, 0, "back at y = 0")
			assertEqual(RaceHudMath.computePlayerPortraitRect(slotW, 1.0, nil).x, 0, "no rescue -> slot origin")
		end
		-- out-of-range scales are clamped, never extend past the slot
		local clamped = RaceHudMath.computePlayerPortraitRect(50, 3.0)
		assertEqual(clamped.height, 50, "scale above 1 clamps")
		assertEqual(RaceHudMath.computeRescueSlideOffset(-1), 0, "negative remaining time is no slide")
	end,
})

return tests
