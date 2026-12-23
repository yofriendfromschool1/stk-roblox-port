--!strict
-- src/shared/records/HighscoreModel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from src/race/highscores.hpp and src/states_screens/high_score_selection.cpp (STK 1.5): the
-- player's own best time per mode, track, difficulty, number of karts, laps and direction. STK keeps them in a local
-- file; OpenKart keeps one table per player on the server (docs/divergences.md). Pure.

export type Mode = "NORMAL_RACE" | "TIME_TRIAL" | "EASTER_EGG_HUNT" | "LAP_TRIAL" | "GRAND_PRIX"

export type Record = {
	mode: Mode,
	track: string, -- track id, or the cup id for a Grand Prix
	difficulty: string,
	karts: number,
	laps: number, -- 0 where the mode has none
	reverse: boolean,
	time: number, -- seconds; lower is better
	kart: string, -- the kart driven
	more: { Entry }?, -- the next best runs with the same settings, best first (the race setup screen lists five)
}

export type Entry = { time: number, kart: string }

export type Profile = { [string]: Record }

export type Tab = { mode: Mode, label: string, icon: string } -- icon: a MenuIcons key

local HighscoreModel = {}

-- Bound on one player's table, well inside a DataStore value.
HighscoreModel.MAX_RECORDS = 1000
HighscoreModel.ENTRIES_PER_KEY = 5 -- Highscores::HIGHSCORE_LEN (highscores.hpp)

-- high_score_selection.stkgui, tabs "race_mode".
local TABS: { Tab } = {
	{ mode = "NORMAL_RACE", label = "Normal Race", icon = "ModeNormal" },
	{ mode = "TIME_TRIAL", label = "Time Trial", icon = "ModeTimeTrial" },
	{ mode = "EASTER_EGG_HUNT", label = "Egg Hunt", icon = "ModeEaster" },
	{ mode = "LAP_TRIAL", label = "Lap Trial", icon = "ModeLapTrial" },
	{ mode = "GRAND_PRIX", label = "Grand Prix", icon = "ModeGP" },
}
HighscoreModel.TABS = table.freeze(TABS)

local MODES: { [string]: boolean } = {}
for _, tab in HighscoreModel.TABS do
	MODES[tab.mode] = true
end

local DIFFICULTY_ORDER: { [string]: number } = { novice = 1, intermediate = 2, expert = 3, best = 4 }
local DIFFICULTY_NAMES: { [string]: string } =
	{ novice = "Novice", intermediate = "Intermediate", expert = "Expert", best = "SuperTux" }

local function isText(value: any): boolean
	return type(value) == "string" and #value > 0 and #value <= 80 and not string.find(value, "|", 1, true)
end

local function wholeIn(value: any, lo: number, hi: number): number?
	if type(value) ~= "number" or value ~= value or value < lo or value > hi then
		return nil
	end
	return math.floor(value)
end

-- A record as stored or received; nil when any field is out of range.
function HighscoreModel.sanitize(raw: any): Record?
	if type(raw) ~= "table" or not MODES[raw.mode] then
		return nil
	end
	local karts, laps = wholeIn(raw.karts, 1, 64), wholeIn(raw.laps, 0, 99)
	local time = raw.time
	if
		not isText(raw.track)
		or not DIFFICULTY_ORDER[raw.difficulty]
		or karts == nil
		or laps == nil
		or type(time) ~= "number"
		or not (time > 0 and time < 1e6)
	then
		return nil
	end
	local more: { Entry } = {}
	if type(raw.more) == "table" then
		for _, e in ipairs(raw.more :: { any }) do
			if #more >= HighscoreModel.ENTRIES_PER_KEY - 1 then
				break
			end
			if type(e) == "table" and type(e.time) == "number" and e.time >= time and e.time < 1e6 then
				table.insert(more, { time = e.time, kart = if isText(e.kart) then e.kart else "tux" })
			end
		end
	end
	return {
		mode = raw.mode,
		track = raw.track,
		difficulty = raw.difficulty,
		karts = karts,
		laps = laps,
		reverse = raw.reverse == true,
		time = time,
		kart = if isText(raw.kart) then raw.kart else "tux",
		more = if #more > 0 then more else nil,
	}
end

-- Every run a record holds, best first.
function HighscoreModel.entries(record: Record): { Entry }
	local out: { Entry } = { { time = record.time, kart = record.kart } }
	for _, e in (record.more or {}) :: { Entry } do
		table.insert(out, e)
	end
	return out
end

function HighscoreModel.key(record: Record): string
	return string.format(
		"%s|%s|%s|%d|%d|%s",
		record.mode,
		record.track,
		record.difficulty,
		record.karts,
		record.laps,
		if record.reverse then "r" else "f"
	)
end

-- Adds the run(s) of `record` to its settings' table. Returns whether anything changed: a run slower than the five kept
-- (or the very same run again, when two copies of a table are merged) is dropped.
function HighscoreModel.submit(profile: Profile, record: Record): boolean
	local valid = HighscoreModel.sanitize(record)
	if valid == nil then
		return false
	end
	local key = HighscoreModel.key(valid)
	local old = profile[key]
	if old == nil then
		local count = 0
		for _ in profile do
			count += 1
		end
		if count >= HighscoreModel.MAX_RECORDS then
			return false
		end
		profile[key] = valid
		return true
	end
	local runs = HighscoreModel.entries(old)
	local changed = false
	for _, run in HighscoreModel.entries(valid) do
		local known = false
		for _, have in runs do
			known = known or (have.time == run.time and have.kart == run.kart)
		end
		if not known then
			table.insert(runs, run)
			changed = true
		end
	end
	if not changed then
		return false
	end
	table.sort(runs, function(a, b)
		return a.time < b.time
	end)
	local before = HighscoreModel.entries(old)
	while #runs > HighscoreModel.ENTRIES_PER_KEY do
		table.remove(runs)
	end
	local best = table.remove(runs, 1) :: Entry
	local kept = table.clone(old)
	kept.time, kept.kart = best.time, best.kart
	kept.more = if #runs > 0 then runs else nil
	profile[key] = kept
	local after = HighscoreModel.entries(kept)
	if #after ~= #before then
		return true
	end
	for i, run in after do
		if run.time ~= before[i].time or run.kart ~= before[i].kart then
			return true
		end
	end
	return false
end

-- The race setup screen's list: the runs with exactly these settings, best first (track_info_screen.cpp:L590-L640).
function HighscoreModel.top(
	records: { Record },
	settings: {
		mode: string,
		track: string,
		difficulty: string,
		karts: number,
		laps: number,
		reverse: boolean,
	}
): { Entry }
	for _, r in records do
		if
			r.mode == settings.mode
			and r.track == settings.track
			and r.difficulty == settings.difficulty
			and r.karts == settings.karts
			and r.laps == settings.laps
			and r.reverse == settings.reverse
		then
			return HighscoreModel.entries(r)
		end
	end
	return {}
end

-- The better of two tables, record by record (a second server may have written meanwhile).
function HighscoreModel.merge(stored: any, mine: Profile): Profile
	local out: Profile = {}
	if type(stored) == "table" then
		for _, raw in stored :: any do
			local record = HighscoreModel.sanitize(raw)
			if record ~= nil then
				HighscoreModel.submit(out, record)
			end
		end
	end
	for _, record in mine do
		HighscoreModel.submit(out, record)
	end
	return out
end

-- One tab's rows, by track name, then difficulty, karts, laps and direction.
function HighscoreModel.list(records: { Record }, mode: Mode, trackName: (string) -> string): { Record }
	local out: { Record } = {}
	for _, record in records do
		if record.mode == mode then
			table.insert(out, record)
		end
	end
	table.sort(out, function(a, b)
		local an, bn = trackName(a.track), trackName(b.track)
		if an ~= bn then
			return an < bn
		end
		if a.difficulty ~= b.difficulty then
			return DIFFICULTY_ORDER[a.difficulty] < DIFFICULTY_ORDER[b.difficulty]
		end
		if a.karts ~= b.karts then
			return a.karts < b.karts
		end
		if a.laps ~= b.laps then
			return a.laps < b.laps
		end
		return not a.reverse and b.reverse
	end)
	return out
end

-- high_score_selection.cpp:L139-L161 columns; a Grand Prix has no laps or direction, an egg hunt no laps.
function HighscoreModel.columns(mode: Mode): { string }
	local first = if mode == "GRAND_PRIX" then "Grand Prix" else "Track"
	if mode == "GRAND_PRIX" or mode == "EASTER_EGG_HUNT" then
		return { first, "Difficulty", "Number of karts", "Time" }
	end
	return { first, "Difficulty", "Number of karts", "Laps", "Reverse", "Time" }
end

function HighscoreModel.formatTime(seconds: number): string
	local centis = math.floor(seconds * 100 + 0.5)
	return string.format("%02d:%02d.%02d", centis // 6000, (centis // 100) % 60, centis % 100)
end

function HighscoreModel.row(record: Record, trackName: string): { string }
	local difficulty = DIFFICULTY_NAMES[record.difficulty] or record.difficulty
	local time = HighscoreModel.formatTime(record.time)
	if record.mode == "GRAND_PRIX" or record.mode == "EASTER_EGG_HUNT" then
		return { trackName, difficulty, tostring(record.karts), time }
	end
	return {
		trackName,
		difficulty,
		tostring(record.karts),
		tostring(record.laps),
		if record.reverse then "Yes" else "No",
		time,
	}
end

function HighscoreModel.emptyText(mode: Mode): string
	if mode == "LAP_TRIAL" then
		return "Lap Trial is not part of OpenKart yet."
	end
	return "No high scores yet. Finish a race to set one."
end

return table.freeze(HighscoreModel)
