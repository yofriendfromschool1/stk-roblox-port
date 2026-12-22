--!strict
-- src/shared/hud/MatchResultsModel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_result_gui.cpp:L678-L825, L854-L964, L1548-L1698 (STK 1.5 rev 18627)
-- Pure-Luau view model for post-match results across Race, Soccer, Capture The Flag, 3-Strikes Battle, and Free For All.

local ArenaModeTuning = require("../race/modes/ArenaModeTuning")
local RaceHudMath = require("./RaceHudMath")

export type LayoutKind = "RACE" | "SOCCER" | "CAPTURE_THE_FLAG" | "THREE_STRIKES" | "FREE_FOR_ALL"

export type TeamRosterEntry = {
	id: string,
	name: string,
	kartId: string,
	isLocal: boolean,
	goals: number,
	ownGoals: number,
	captures: number,
	returns: number,
	tags: number,
	score: number,
}

export type GoalTimelineEntry = {
	id: string,
	name: string,
	kartId: string,
	team: number,
	ownGoal: boolean,
	timeSec: number,
	timeText: string,
}

export type BattleRow = {
	rank: number,
	id: string,
	name: string,
	kartId: string,
	isLocal: boolean,
	lives: number,
	eliminated: boolean,
	score: number,
	col3Text: string,
	col4Text: string,
}

export type ResultsView = {
	layoutKind: LayoutKind,
	title: string,
	bannerText: string?,
	bannerColor: { number }?,
	finalScore: { redScore: number, blueScore: number, label: string }?,
	redRoster: { TeamRosterEntry },
	blueRoster: { TeamRosterEntry },
	goalTimeline: { GoalTimelineEntry },
	columns: { string },
	rows: { BattleRow },
	trackName: string,
}

export type BuildOptions = {
	raceType: string,
	arenaSnap: { [string]: any }?,
	localSid: string,
	localDisplayName: string?,
	localKartId: string?,
	trackName: string,
}

local MatchResultsModel = {}

local RED_BANNER_RGB = table.freeze({ 220, 62, 56 })
local BLUE_BANNER_RGB = table.freeze({ 64, 132, 245 })
local DRAW_BANNER_RGB = table.freeze({ 245, 215, 95 })
local VICTORY_BANNER_RGB = table.freeze({ 255, 215, 70 })
local NEUTRAL_BANNER_RGB = table.freeze({ 235, 240, 250 })

local function resolveName(a: { [string]: any }, sid: string, localSid: string, localDisplayName: string?): string
	local names = a.names
	if type(names) == "table" and type(names[sid]) == "string" and #names[sid] > 0 then
		return names[sid]
	end
	if sid == localSid and type(localDisplayName) == "string" and #localDisplayName > 0 then
		return localDisplayName
	end
	return sid
end

local function resolveKartId(a: { [string]: any }, sid: string, localSid: string, localKartId: string?): string
	local kartIds = a.kartIds
	if type(kartIds) == "table" and type(kartIds[sid]) == "string" and #kartIds[sid] > 0 then
		return kartIds[sid]
	end
	if sid == localSid and type(localKartId) == "string" and #localKartId > 0 then
		return localKartId
	end
	return "tux"
end

local function collectAllIds(a: { [string]: any }): { string }
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	local function add(id: string)
		if not seen[id] then
			seen[id] = true
			table.insert(out, id)
		end
	end
	if type(a.ids) == "table" then
		for _, id in a.ids do
			add(tostring(id))
		end
	end
	if type(a.order) == "table" then
		for _, id in a.order do
			add(tostring(id))
		end
	end
	if type(a.teams) == "table" then
		for sid in a.teams do
			add(tostring(sid))
		end
	end
	if type(a.values) == "table" then
		for sid in a.values do
			add(tostring(sid))
		end
	end
	-- `names` also labels people who have left (their goals stay listed); it only makes a roster without `ids`.
	if type(a.ids) ~= "table" and type(a.names) == "table" then
		for sid in a.names do
			add(tostring(sid))
		end
	end
	return out
end

-- Determine team outcome strictly from numeric redScore vs blueScore (race_result_gui.cpp:L696-L702, L1566-L1572).
function MatchResultsModel.teamOutcome(redScore: number, blueScore: number): (string, { number })
	if redScore > blueScore then
		return "RED TEAM WINS", RED_BANNER_RGB :: any
	elseif blueScore > redScore then
		return "BLUE TEAM WINS", BLUE_BANNER_RGB :: any
	end
	return "DRAW", DRAW_BANNER_RGB :: any
end

function MatchResultsModel.build(opts: BuildOptions): ResultsView
	local a = opts.arenaSnap
	local kind = if a ~= nil and type(a.kind) == "string" then a.kind else opts.raceType

	if kind == "SOCCER" and a ~= nil then
		local redScore = tonumber(a.redScore) or 0
		local blueScore = tonumber(a.blueScore) or 0
		local bannerText, bannerColor = MatchResultsModel.teamOutcome(redScore, blueScore)
		local teams = if type(a.teams) == "table" then a.teams else {}
		local scorers = if type(a.scorers) == "table" then a.scorers else {}

		local goalsById: { [string]: number } = {}
		local ownGoalsById: { [string]: number } = {}
		local timeline: { GoalTimelineEntry } = {}
		local startIdx = math.max(1, #scorers - 9) -- race_result_gui.cpp:L1640-L1644: max 10 scorers
		for i, s in scorers do
			local sid = tostring(s.id or "")
			local ownGoal = s.correct == false
			if ownGoal then
				ownGoalsById[sid] = (ownGoalsById[sid] or 0) + 1
			else
				goalsById[sid] = (goalsById[sid] or 0) + 1
			end
			if i >= startIdx then
				local tSec = tonumber(s.time) or 0
				table.insert(timeline, {
					id = sid,
					name = resolveName(a, sid, opts.localSid, opts.localDisplayName),
					kartId = resolveKartId(a, sid, opts.localSid, opts.localKartId),
					team = tonumber(s.team) or ArenaModeTuning.TEAM_RED,
					ownGoal = ownGoal,
					timeSec = tSec,
					timeText = RaceHudMath.formatStkTime(tSec),
				})
			end
		end

		local redRoster: { TeamRosterEntry } = {}
		local blueRoster: { TeamRosterEntry } = {}
		for _, sid in collectAllIds(a) do
			local entry: TeamRosterEntry = {
				id = sid,
				name = resolveName(a, sid, opts.localSid, opts.localDisplayName),
				kartId = resolveKartId(a, sid, opts.localSid, opts.localKartId),
				isLocal = sid == opts.localSid,
				goals = goalsById[sid] or 0,
				ownGoals = ownGoalsById[sid] or 0,
				captures = 0,
				returns = 0,
				tags = 0,
				score = goalsById[sid] or 0,
			}
			if teams[sid] == ArenaModeTuning.TEAM_BLUE then
				table.insert(blueRoster, entry)
			else
				table.insert(redRoster, entry)
			end
		end
		local function sortSoccer(x: TeamRosterEntry, y: TeamRosterEntry): boolean
			if x.goals ~= y.goals then
				return x.goals > y.goals
			end
			return x.name < y.name
		end
		table.sort(redRoster, sortSoccer)
		table.sort(blueRoster, sortSoccer)

		return {
			layoutKind = "SOCCER",
			title = "Soccer Results",
			bannerText = bannerText,
			bannerColor = bannerColor,
			finalScore = {
				redScore = redScore,
				blueScore = blueScore,
				label = string.format("Red %d  —  %d Blue", redScore, blueScore),
			},
			redRoster = redRoster,
			blueRoster = blueRoster,
			goalTimeline = timeline,
			columns = { "Kart", "Goals" },
			rows = {},
			trackName = opts.trackName,
		}
	elseif kind == "CAPTURE_THE_FLAG" and a ~= nil then
		local redScore = tonumber(a.redScore) or 0
		local blueScore = tonumber(a.blueScore) or 0
		local bannerText, bannerColor = MatchResultsModel.teamOutcome(redScore, blueScore)
		local teams = if type(a.teams) == "table" then a.teams else {}
		local values = if type(a.values) == "table" then a.values else {}
		local captures = if type(a.captures) == "table" then a.captures else {}
		local returns = if type(a.returns) == "table" then a.returns else {}
		local tags = if type(a.tags) == "table" then a.tags else {}

		local redRoster: { TeamRosterEntry } = {}
		local blueRoster: { TeamRosterEntry } = {}
		for _, sid in collectAllIds(a) do
			local entry: TeamRosterEntry = {
				id = sid,
				name = resolveName(a, sid, opts.localSid, opts.localDisplayName),
				kartId = resolveKartId(a, sid, opts.localSid, opts.localKartId),
				isLocal = sid == opts.localSid,
				goals = 0,
				ownGoals = 0,
				captures = tonumber(captures[sid]) or 0,
				returns = tonumber(returns[sid]) or 0,
				tags = tonumber(tags[sid]) or 0,
				score = tonumber(values[sid]) or 0,
			}
			if teams[sid] == ArenaModeTuning.TEAM_BLUE then
				table.insert(blueRoster, entry)
			else
				table.insert(redRoster, entry)
			end
		end
		local function sortCtf(x: TeamRosterEntry, y: TeamRosterEntry): boolean
			if x.score ~= y.score then
				return x.score > y.score
			end
			if x.captures ~= y.captures then
				return x.captures > y.captures
			end
			return x.name < y.name
		end
		table.sort(redRoster, sortCtf)
		table.sort(blueRoster, sortCtf)

		return {
			layoutKind = "CAPTURE_THE_FLAG",
			title = "Capture The Flag Results",
			bannerText = bannerText,
			bannerColor = bannerColor,
			finalScore = {
				redScore = redScore,
				blueScore = blueScore,
				label = string.format("Red %d  —  %d Blue", redScore, blueScore),
			},
			redRoster = redRoster,
			blueRoster = blueRoster,
			goalTimeline = {},
			columns = { "Kart", "Captures", "Ret/Tags", "Points" },
			rows = {},
			trackName = opts.trackName,
		}
	elseif kind == "THREE_STRIKES" and a ~= nil then
		local values = if type(a.values) == "table" then a.values else {}
		local eliminatedMap = if type(a.eliminated) == "table" then a.eliminated else {}
		local elimTimes = if type(a.elimTimes) == "table" then a.elimTimes else {}
		local matchDuration = tonumber(a.matchDuration) or 0
		local ids = collectAllIds(a)

		table.sort(ids, function(x: string, y: string): boolean
			local ex = eliminatedMap[x] == true or (tonumber(values[x]) or 0) <= 0
			local ey = eliminatedMap[y] == true or (tonumber(values[y]) or 0) <= 0
			if ex ~= ey then
				return not ex
			end
			if ex then
				local tx = tonumber(elimTimes[x]) or 0
				local ty = tonumber(elimTimes[y]) or 0
				if tx ~= ty then
					return tx > ty
				end
			else
				local lx = tonumber(values[x]) or 0
				local ly = tonumber(values[y]) or 0
				if lx ~= ly then
					return lx > ly
				end
			end
			return x < y
		end)

		local rows: { BattleRow } = {}
		local localRank = 0
		for i, sid in ids do
			local lives = math.max(0, tonumber(values[sid]) or 0)
			local isElim = eliminatedMap[sid] == true or lives <= 0
			local survivalSec = if isElim then (tonumber(elimTimes[sid]) or 0) else matchDuration
			local isLocal = sid == opts.localSid
			if isLocal then
				localRank = i
			end
			table.insert(rows, {
				rank = i,
				id = sid,
				name = resolveName(a, sid, opts.localSid, opts.localDisplayName),
				kartId = resolveKartId(a, sid, opts.localSid, opts.localKartId),
				isLocal = isLocal,
				lives = lives,
				eliminated = isElim,
				score = lives,
				col3Text = tostring(lives),
				col4Text = if isElim
					then "Elim. " .. RaceHudMath.formatStkTime(survivalSec)
					else "Survived " .. RaceHudMath.formatStkTime(survivalSec),
			})
		end
		local bannerText = if localRank == 1 then "VICTORY" else "MATCH OVER"
		local bannerColor = if localRank == 1 then VICTORY_BANNER_RGB else NEUTRAL_BANNER_RGB

		return {
			layoutKind = "THREE_STRIKES",
			title = "Battle Results",
			bannerText = bannerText,
			bannerColor = bannerColor :: any,
			finalScore = nil,
			redRoster = {},
			blueRoster = {},
			goalTimeline = {},
			columns = { "Pos", "Kart", "Lives Left", "Survival Time" },
			rows = rows,
			trackName = opts.trackName,
		}
	elseif kind == "FREE_FOR_ALL" and a ~= nil then
		local values = if type(a.values) == "table" then a.values else {}
		local ids = collectAllIds(a)

		table.sort(ids, function(x: string, y: string): boolean
			local sx = tonumber(values[x]) or 0
			local sy = tonumber(values[y]) or 0
			if sx ~= sy then
				return sx > sy
			end
			return x < y
		end)

		local rows: { BattleRow } = {}
		local localRank = 0
		for i, sid in ids do
			local sc = tonumber(values[sid]) or 0
			local isLocal = sid == opts.localSid
			if isLocal then
				localRank = i
			end
			table.insert(rows, {
				rank = i,
				id = sid,
				name = resolveName(a, sid, opts.localSid, opts.localDisplayName),
				kartId = resolveKartId(a, sid, opts.localSid, opts.localKartId),
				isLocal = isLocal,
				lives = 0,
				eliminated = false,
				score = sc,
				col3Text = tostring(sc),
				col4Text = "",
			})
		end
		local bannerText = if localRank == 1 then "VICTORY" else "MATCH OVER"
		local bannerColor = if localRank == 1 then VICTORY_BANNER_RGB else NEUTRAL_BANNER_RGB

		return {
			layoutKind = "FREE_FOR_ALL",
			title = "Battle Results",
			bannerText = bannerText,
			bannerColor = bannerColor :: any,
			finalScore = nil,
			redRoster = {},
			blueRoster = {},
			goalTimeline = {},
			columns = { "Pos", "Kart", "Score / Hits", "" },
			rows = rows,
			trackName = opts.trackName,
		}
	end

	return {
		layoutKind = "RACE",
		title = "Race Results",
		bannerText = nil,
		bannerColor = nil,
		finalScore = nil,
		redRoster = {},
		blueRoster = {},
		goalTimeline = {},
		columns = { "Pos", "Kart", "Finish Time", "Best Lap" },
		rows = {},
		trackName = opts.trackName,
	}
end

return table.freeze(MatchResultsModel)
