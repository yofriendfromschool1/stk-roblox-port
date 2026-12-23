--!strict
-- tests/ResultsScreen.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- STK results screen (race_result_gui.cpp): row spacing, slide-in timing, columns that never run into the stats, and the
-- texts of every mode.

local MatchResultsModel = require("../src/shared/hud/MatchResultsModel")
local ResultsContent = require("../src/shared/hud/ResultsContent")
local ResultsLayout = require("../src/shared/hud/ResultsLayout")

export type TestCase = { name: string, fn: () -> () }

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local SCREENS = { { 1920, 1022 }, { 1280, 662 }, { 1024, 710 }, { 750, 323 }, { 568, 262 }, { 390, 740 } }

local tests: { TestCase } = {
	{
		name = "table, stats and buttons stay on screen and apart at every size",
		fn = function()
			for _, s in SCREENS do
				local vw, vh = s[1], s[2]
				for _, fontScale in { 0.75, 1.0, 1.35 } do
					local f = ResultsLayout.frame(vw, vh, fontScale)
					local where = `{vw}x{vh} font {fontScale}`
					check(f.buttonBar.y >= f.table.y + f.table.height, where .. ": buttons over the table")
					check(f.buttonBar.y + f.buttonBar.height <= vh, where .. ": buttons off screen")
					check(f.statsX + f.statsWidth <= vw, where .. ": stats off screen")
					check(f.buttonBar.height >= 40, where .. ": buttons too small to touch")
					for slot = 1, 3 do
						local r = ResultsLayout.buttonSlot(f.buttonBar, slot)
						check(r.x >= 0 and r.x + r.width <= vw + 0.01, where .. ": slot off screen")
					end
				end
			end
		end,
	},
	{
		name = "rows shrink to fit, then scroll once they would be unreadable",
		fn = function()
			local few = ResultsLayout.rows(750, 5, 30)
			check(not few.scrolls and few.fontPx == 30 and few.step == 54, "5 karts: STK's 1.5 line spacing")
			local many = ResultsLayout.rows(750, 20, 30)
			check(not many.scrolls and many.step * 20 <= 750 and many.fontPx <= many.step, "20 karts fit on a desktop")
			local phone = ResultsLayout.rows(238, 20, 13)
			check(phone.scrolls and phone.step >= 19, "20 karts scroll on a phone")
			check(phone.icon <= phone.step, "icons stay inside their row")
		end,
	},
	{
		name = "a long name gives way so the time never reaches the stats",
		fn = function()
			for _, s in SCREENS do
				local f = ResultsLayout.frame(s[1], s[2], 1.0)
				local m = ResultsLayout.rows(f.table.height, 12, f.fontPx)
				local edge = f.statsX - f.table.x - m.fontPx
				local c = ResultsLayout.columns(m, true, 5000, m.fontPx * 5, edge)
				check(c.nameX > c.iconX and c.timeX > c.nameX + c.nameWidth, "columns in order")
				if s[1] > 500 then
					check(c.timeX + c.timeWidth <= edge + 1, `time runs into the stats at {s[1]}`)
				end
				local short = ResultsLayout.columns(m, false, 40, 60, edge)
				check(short.nameWidth <= math.max(46, m.fontPx * 2), "the time follows the longest name")
			end
		end,
	},
	{
		name = "rows slide in from the right one after another; the buttons follow a second later",
		fn = function()
			local vw, left = 1920, 94
			check(ResultsLayout.rowOffsetX(0, 1, vw, left) == vw - left, "starts at the right edge")
			check(ResultsLayout.rowOffsetX(0.25, 1, vw, left) == 0, "first row has arrived")
			check(ResultsLayout.rowOffsetX(0.25, 4, vw, left) == vw - left, "fourth row has not started")
			check(math.abs(ResultsLayout.buttonsDelay(5) - 1.6) < 1e-6, "5 karts: 0.4 + 0.2 + 1.0 s")
			for i = 1, 12 do
				check(ResultsLayout.rowOffsetX(ResultsLayout.buttonsDelay(12), i, vw, left) == 0, "rows rest by then")
			end
		end,
	},
	{
		name = "soccer: goals under the scoring team, own goals marked, team mates without a goal still listed",
		fn = function()
			local view = MatchResultsModel.build({
				raceType = "SOCCER",
				localSid = "1",
				trackName = "x",
				arenaSnap = {
					kind = "SOCCER",
					over = true,
					redScore = 2,
					blueScore = 0,
					ids = { "1", "2", "3" },
					teams = { ["1"] = 0, ["2"] = 1, ["3"] = 0 },
					names = { ["1"] = "Me", ["2"] = "Nolok", ["3"] = "Puffy" },
					kartIds = { ["1"] = "tux", ["2"] = "nolok", ["3"] = "puffy" },
					scorers = {
						{ id = "1", team = 0, correct = true, time = 10 },
						{ id = "2", team = 0, correct = false, time = 20 },
					},
				},
			})
			local t = assert(ResultsContent.teams(view))
			check(t.title == "Red Team Wins" and t.red.iconKey == "SoccerBallRed", "title and team ball")
			check(#t.red.lines == 3, "two goals and Puffy")
			check(string.find(t.red.lines[1].text, "^Me  ") ~= nil and not t.red.lines[1].red, "goal and time")
			check(
				string.find(t.red.lines[2].text, "Nolok %(Own Goal%)") ~= nil and t.red.lines[2].red,
				"own goal in red"
			)
			check(t.red.lines[3].text == "Puffy", "no goal, still listed")
			check(#t.blue.lines == 1 and t.blue.lines[1].kartId == "nolok", "blue roster")
		end,
	},
	{
		name = "CTF lists score per player with the local player in red; a tie is a draw",
		fn = function()
			local view = MatchResultsModel.build({
				raceType = "CAPTURE_THE_FLAG",
				localSid = "1",
				trackName = "x",
				arenaSnap = {
					kind = "CAPTURE_THE_FLAG",
					over = true,
					redScore = 3,
					blueScore = 3,
					ids = { "1", "2" },
					teams = { ["1"] = 0, ["2"] = 1 },
					names = { ["1"] = "Me", ["2"] = "Nolok" },
					values = { ["1"] = 14, ["2"] = 9 },
				},
			})
			local t = assert(ResultsContent.teams(view))
			check(t.title == "It's a draw" and t.blue.iconKey == "FlagBlue", "draw and flag")
			check(t.red.lines[1].text == "Me  14" and t.red.lines[1].red, "local score in red")
			check(not t.blue.lines[1].red, "others in white")
		end,
	},
	{
		name = "3 Strikes and Free-For-All rows use STK's wording",
		fn = function()
			local view = MatchResultsModel.build({
				raceType = "THREE_STRIKES",
				localSid = "1",
				trackName = "x",
				arenaSnap = {
					kind = "THREE_STRIKES",
					over = true,
					matchDuration = 100,
					ids = { "1", "2" },
					names = { ["1"] = "Me", ["2"] = "Nolok" },
					values = { ["1"] = 2, ["2"] = 0 },
					eliminated = { ["2"] = true },
					elimTimes = { ["2"] = 63.5 },
				},
			})
			local rows = ResultsContent.battleRows(view)
			check(rows[1].isLocal and string.find(rows[1].timeText, "^01:40") ~= nil, "survivor: time only")
			check(string.find(rows[2].timeText, "^Eliminated after 01:03") ~= nil, rows[2].timeText)
			local stats = ResultsContent.stats({ laps = nil, difficulty = "best", bestLapText = "00:20.000" })
			check(#stats == 1 and stats[1].text == "Difficulty: SuperTux", "no laps, no best lap")
			check(stats[1].iconKey == "DifficultyBest", "difficulty emblem")
		end,
	},
	{
		name = "race stats and the button bar",
		fn = function()
			local stats = ResultsContent.stats({
				laps = 3,
				difficulty = "novice",
				bestLapText = "00:31.200",
				bestLapBy = "Tux",
				bestLapKartId = "tux",
			})
			check(stats[1].text == "Laps: 3" and stats[3].text == "Best lap time: 00:31.200", "lines")
			check(stats[4].text == "by Tux" and stats[4].kartId == "tux", "holder with kart icon")
			local solo = ResultsContent.buttons(false, false)
			check(#solo == 3 and solo[1].iconKey == "Back" and solo[2].iconKey == "MainRace", "single player")
			check(solo[3].id == "restart" and solo[3].iconKey == "Restart", "restart")
			local guest, host = ResultsContent.buttons(true, false), ResultsContent.buttons(true, true)
			check(#guest == 2 and guest[1].label == "Leave Server" and guest[2].label == "Back to Lobby", "guest")
			check(host[2].label == "Return to Lobby", "host")
			for _, b in host do
				check(b.id ~= "restart", "nobody restarts a multiplayer match alone")
			end
		end,
	},
}

return tests
