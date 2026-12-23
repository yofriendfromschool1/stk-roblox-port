--!strict
-- src/shared/hud/ResultsContent.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_result_gui.cpp:L195-L345 (buttons), L678-L790 (CTF), L905-L945 (row text),
-- L1548-L1690 (soccer), L2050-L2160 (laps, difficulty, best lap) (STK 1.5 rev 18627)
-- What the results screen says: row texts, team columns, stats lines and the button bar. Pure, no Instances.

local ArenaModeTuning = require("../race/modes/ArenaModeTuning")
local MatchResultsModel = require("./MatchResultsModel")

export type Row = {
	id: string,
	kartId: string,
	name: string,
	timeText: string,
	isLocal: boolean,
	rank: number,
	note: string?, -- coloured suffix (rating change)
	noteSign: number?,
}

export type TeamLine = {
	kartId: string,
	text: string,
	red: boolean, -- own goal (soccer) or the local player (CTF)
}

export type TeamColumn = { score: number, iconKey: string, lines: { TeamLine } }

export type TeamView = { title: string, red: TeamColumn, blue: TeamColumn }

export type StatLine = { text: string, iconKey: string?, kartId: string? }

export type Button = { id: "menu" | "setup" | "restart", slot: number, label: string, iconKey: string }

local ResultsContent = {}

local DIFFICULTY: { [string]: { name: string, icon: string } } = table.freeze({
	novice = { name = "Novice", icon = "DifficultyEasy" },
	intermediate = { name = "Intermediate", icon = "DifficultyMedium" },
	expert = { name = "Expert", icon = "DifficultyHard" },
	best = { name = "SuperTux", icon = "DifficultyBest" },
}) :: any

function ResultsContent.battleRows(view: MatchResultsModel.ResultsView): { Row }
	local rows: { Row } = {}
	for i, b in view.rows do
		local text = b.col3Text
		if view.layoutKind == "THREE_STRIKES" then
			-- col4Text is "Elim. <time>" / "Survived <time>"
			local clock = string.match(b.col4Text, "%S+$") or ""
			text = if b.eliminated then "Eliminated after " .. clock else clock
		end
		rows[i] = {
			id = b.id,
			kartId = b.kartId,
			name = b.name,
			timeText = text,
			isLocal = b.isLocal,
			rank = b.rank,
		}
	end
	return rows
end

local function soccerColumn(
	view: MatchResultsModel.ResultsView,
	team: number,
	roster: { MatchResultsModel.TeamRosterEntry }
): { TeamLine }
	local lines: { TeamLine } = {}
	local scored: { [string]: boolean } = {}
	for _, g in view.goalTimeline do
		if g.team == team then
			scored[g.id] = true
			table.insert(lines, {
				kartId = g.kartId,
				text = string.format("%s%s  %s", g.name, if g.ownGoal then " (Own Goal)" else "", g.timeText),
				red = g.ownGoal,
			})
		end
	end
	-- OpenKart: team members without a goal follow, so every kart in the match is listed (STK lists scorers only)
	for _, entry in roster do
		if not scored[entry.id] then
			table.insert(lines, { kartId = entry.kartId, text = entry.name, red = false })
		end
	end
	return lines
end

local function ctfColumn(roster: { MatchResultsModel.TeamRosterEntry }): { TeamLine }
	local lines: { TeamLine } = {}
	for _, entry in roster do
		table.insert(lines, {
			kartId = entry.kartId,
			text = string.format("%s  %d", entry.name, entry.score),
			red = entry.isLocal,
		})
	end
	return lines
end

function ResultsContent.teams(view: MatchResultsModel.ResultsView): TeamView?
	local score = view.finalScore
	if score == nil then
		return nil
	end
	local soccer = view.layoutKind == "SOCCER"
	local title = if score.redScore > score.blueScore
		then "Red Team Wins"
		elseif score.blueScore > score.redScore then "Blue Team Wins"
		else "It's a draw"
	return {
		title = title,
		red = {
			score = score.redScore,
			iconKey = if soccer then "SoccerBallRed" else "FlagRed",
			lines = if soccer
				then soccerColumn(view, ArenaModeTuning.TEAM_RED, view.redRoster)
				else ctfColumn(view.redRoster),
		},
		blue = {
			score = score.blueScore,
			iconKey = if soccer then "SoccerBallBlue" else "FlagBlue",
			lines = if soccer
				then soccerColumn(view, ArenaModeTuning.TEAM_BLUE, view.blueRoster)
				else ctfColumn(view.blueRoster),
		},
	}
end

-- displayLapDifficulty: "Laps: n", "Difficulty: x", "Best lap time: t", "by <name>"
function ResultsContent.stats(
	opts: {
		laps: number?, -- nil in modes without laps
		difficulty: string,
		bestLapText: string?,
		bestLapBy: string?,
		bestLapKartId: string?,
	}
): { StatLine }
	local lines: { StatLine } = {}
	if opts.laps ~= nil then
		table.insert(lines, { text = string.format("Laps: %d", opts.laps) })
	end
	local diff = DIFFICULTY[opts.difficulty] or DIFFICULTY.intermediate
	table.insert(lines, { text = "Difficulty: " .. diff.name, iconKey = diff.icon })
	if opts.laps ~= nil and opts.bestLapText ~= nil then
		table.insert(lines, { text = "Best lap time: " .. opts.bestLapText })
		if opts.bestLapBy ~= nil and opts.bestLapBy ~= "" then
			table.insert(lines, { text = "by " .. opts.bestLapBy, kartId = opts.bestLapKartId })
		end
	end
	return lines
end

-- enableAllButtons: left / middle / right; a network game shows only left ("Quit the server") and right ("Continue").
function ResultsContent.buttons(inMultiplayer: boolean, isHost: boolean): { Button }
	if inMultiplayer then
		return {
			{ id = "menu", slot = 1, label = "Leave Server", iconKey = "MainQuit" },
			{
				id = "setup",
				slot = 3,
				label = if isHost then "Return to Lobby" else "Back to Lobby",
				iconKey = "GreenCheck",
			},
		}
	end
	return {
		{ id = "menu", slot = 1, label = "Back to the menu", iconKey = "Back" },
		{ id = "setup", slot = 2, label = "Setup New Race", iconKey = "MainRace" },
		{ id = "restart", slot = 3, label = "Restart", iconKey = "Restart" },
	}
end

return table.freeze(ResultsContent)
