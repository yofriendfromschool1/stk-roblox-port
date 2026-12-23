--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported from src/states_screens/main_menu_screen.cpp, race_setup_screen.cpp, and track_info_screen.cpp (STK 1.5).

local CatalogData = require("./CatalogData")
local ArenaData = require("../track/ArenaData")
local ArenaModeTuning = require("../race/modes/ArenaModeTuning")
local RaceModeTuning = require("../race/modes/RaceModeTuning")
local EasterEggSets = require("../track/EasterEggSets")
local GrandPrix = require("../race/modes/GrandPrix")
local GrandPrixData = require("../race/modes/GrandPrixData")
local TutorialState = require("../race/TutorialState")

export type Screen =
	"MENU"
	| "MODE"
	| "TRACK"
	| "KART"
	| "CONFIG"
	| "LOBBY"
	| "ONLINE_HUB"
	| "SERVER_LIST"
	| "CREATE_SERVER"
	| "ONLINE_TRACKS"
	| "LOADING"
	| "RACING"
	| "OPTIONS"
	| "ABOUT"
	| "RANKINGS"
	| "HIGHSCORES"
	| "ACHIEVEMENTS"
	| "ADDONS"
	| "HELP"
	| "PROFILE"

export type PlayMode = "SINGLEPLAYER" | "LOCAL_2P" | "ONLINE"
export type RaceType =
	"NORMAL_RACE"
	| "TIME_TRIAL"
	| "FOLLOW_THE_LEADER"
	| "EASTER_EGG_HUNT"
	| "THREE_STRIKES"
	| "FREE_FOR_ALL"
	| "CAPTURE_THE_FLAG"
	| "SOCCER"
export type Difficulty = "novice" | "intermediate" | "expert" | "best"

-- Battle / soccer options (race_manager.hpp: m_time_target, m_hit_capture_limit, m_num_goals, red/blue AI counts).
-- nil fields take the upstream default for the mode (ArenaModeTuning).
export type ArenaConfig = {
	timeLimit: number?, -- seconds: FFA / CTF / soccer time mode
	hitLimit: number?, -- FFA
	goalTarget: number?, -- soccer goal mode (nil + timeLimit nil = default goal count)
	captureLimit: number?, -- CTF
	redAi: number?, -- AI karts on the red team (soccer / CTF); the rest play blue
	team: number?, -- 0 = red, 1 = blue: the human's team (soccer / CTF); nil = auto-balance
}

export type GhostSlotSelection = {
	kind: "pb" | "global",
	userId: number,
	displayName: string?,
	kartId: string?,
	totalTimeMs: number?,
}

export type SessionConfig = {
	playMode: PlayMode,
	raceType: RaceType,
	trackId: string,
	kartId: string,
	difficulty: Difficulty,
	laps: number,
	aiCount: number,
	reverse: boolean,
	-- Grand Prix cup id (race_manager.hpp MAJOR_MODE_GRAND_PRIX). nil = single race; "" = menu state while the
	-- player is still choosing a cup. The server takes trackId/laps from the cup for every race.
	gpId: string?,
	arena: ArenaConfig?,
	ghostSlots: { GhostSlotSelection }?,
	-- The Help screen's tutorial run (TutorialState.sessionConfig): one kart on the tutorial track.
	tutorial: boolean?,
}

export type MenuState = {
	screen: Screen,
	previousScreen: Screen,
	config: SessionConfig,
	-- True while an online lobby runs its timed kart-select -> track-vote window (network_karts.stkgui,
	-- tracks.stkgui): the KART screen then confirms through the server instead of opening CONFIG.
	onlineSelection: boolean,
}

local VALID_PLAY_MODES: { [string]: boolean } = {
	SINGLEPLAYER = true,
	LOCAL_2P = true,
	ONLINE = true,
}

local VALID_RACE_TYPES: { [string]: boolean } = {
	NORMAL_RACE = true,
	TIME_TRIAL = true,
	FOLLOW_THE_LEADER = true,
	EASTER_EGG_HUNT = true,
	THREE_STRIKES = true,
	FREE_FOR_ALL = true,
	CAPTURE_THE_FLAG = true,
	SOCCER = true,
}

-- Arena track kind a race type needs ("battle" | "soccer"); nil for the racing modes.
local ARENA_KIND: { [string]: string } = {
	THREE_STRIKES = "battle",
	FREE_FOR_ALL = "battle",
	CAPTURE_THE_FLAG = "battle",
	SOCCER = "soccer",
}

local VALID_DIFFICULTIES: { [string]: boolean } = {
	novice = true,
	intermediate = true,
	expert = true,
	best = true,
}

local MenuFlow = {}

-- Menu / lobby pseudo-track: the server replaces it with a playable track when the race starts.
MenuFlow.RANDOM_TRACK_ID = "random"

-- Racing modes list only racing tracks; each arena mode lists only the maps that host it. STK filters CTF by the
-- map's ctf flag alone, FFA / 3 Strikes by arena and Soccer by soccer (server_lobby.cpp:L314-L358).
local function trackFitsRaceType(entry: CatalogData.TrackEntry, raceType: string?): boolean
	local kind = if raceType ~= nil then ARENA_KIND[raceType] else nil
	if kind == nil then
		return entry.arena == nil
	end
	local modes = entry.modes
	if modes ~= nil then
		-- Add-on arenas: the catalog says it, before the map (and its ArenaData) has been loaded.
		return table.find(modes, if raceType == "CAPTURE_THE_FLAG" then "ctf" else kind) ~= nil
	end
	if raceType == "CAPTURE_THE_FLAG" then
		if entry.arena ~= nil and entry.arena ~= kind then
			return false
		end
		-- Both battle arenas with CTF flag bases and racing tracks with CTF bases (e.g. olivermath) host CTF
		local data = ArenaData.get(entry.id)
		return data ~= nil and data.isCtf
	end
	return entry.arena == kind
end

-- Arena tracks without a navmesh (olivermath) cannot host AI karts (track.cpp:L654-L660).
function MenuFlow.arenaHasNavmesh(trackId: string): boolean
	local data = ArenaData.get(trackId)
	return data ~= nil and data.navmesh ~= nil
end

function MenuFlow.isArenaRaceType(raceType: string?): boolean
	return raceType ~= nil and ARENA_KIND[raceType] ~= nil
end

function MenuFlow.arenaKind(raceType: string?): string?
	return if raceType ~= nil then ARENA_KIND[raceType] else nil
end

local MODE_LABELS: { [string]: string } = { battle = "Battle", ctf = "CTF", soccer = "Soccer" }

-- What an arena's select card calls it: every mode of a map that hosts several.
function MenuFlow.arenaLabel(entry: CatalogData.TrackEntry): string
	local modes = entry.modes
	if modes ~= nil and #modes > 1 then
		local names: { string } = {}
		for _, mode in modes do
			table.insert(names, MODE_LABELS[mode] or mode)
		end
		return table.concat(names, " / ")
	end
	return if entry.arena == "soccer" then "Soccer Field" else "Battle Arena"
end

-- Catalog tracks the TRACK screen / lobby may offer for a race type.
function MenuFlow.tracksFor(raceType: string?): { CatalogData.TrackEntry }
	local out: { CatalogData.TrackEntry } = {}
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.playable and trackFitsRaceType(entry, raceType) then
			table.insert(out, entry)
		end
	end
	return out
end

local function isPlayableTrack(trackId: string, raceType: string?): boolean
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.id == trackId and entry.playable and trackFitsRaceType(entry, raceType) then
			return true
		end
	end
	return false
end

local function trackEntry(trackId: string): CatalogData.TrackEntry?
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.id == trackId then
			return entry
		end
	end
	return nil
end

-- A uniformly random playable track id. `pick(n)` returns an integer in [1, n] (defaults to math.random).
function MenuFlow.pickRandomTrackId(pick: ((number) -> number)?, raceType: string?): string
	local playable: { string } = {}
	for _, entry in ipairs(MenuFlow.tracksFor(raceType)) do
		table.insert(playable, entry.id)
	end
	if #playable == 0 then
		return "sandtrack"
	end
	local index = if pick ~= nil then pick(#playable) else math.random(1, #playable)
	return playable[math.clamp(index, 1, #playable)]
end

-- Easter Egg Hunt is only offered on racing tracks with at least one egg (track.cpp:L634-L650, Track::hasEasterEggs;
-- easter_egg_screen.cpp:L232-L236 skips arenas and soccer fields). An add-on's eggs are in its Model, so until that has
-- loaded the catalog says whether its author placed any.
function MenuFlow.trackHasEasterEggs(trackId: string): boolean
	if EasterEggSets.has(trackId) then
		return true
	end
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.id == trackId then
			return entry.arena == nil and entry.modes ~= nil and table.find(entry.modes, "egghunt") ~= nil
		end
	end
	return false
end

function MenuFlow.getGrandPrix(gpId: string): GrandPrix.CupDef?
	for _, cup in GrandPrixData do
		if cup.id == gpId then
			return cup
		end
	end
	return nil
end

local function isPlayableKart(kartId: string): boolean
	for _, entry in ipairs(CatalogData.karts) do
		if entry.id == kartId and entry.playable then
			return true
		end
	end
	return false
end

local function defaultTrackId(raceType: string?): string
	local list = MenuFlow.tracksFor(raceType)
	if list[1] ~= nil then
		return list[1].id
	end
	return "sandtrack"
end

local function firstEggTrackId(): string
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.playable and MenuFlow.trackHasEasterEggs(entry.id) then
			return entry.id
		end
	end
	return defaultTrackId()
end

local function defaultKartId(): string
	if isPlayableKart("tux") then
		return "tux"
	end
	for _, entry in ipairs(CatalogData.karts) do
		if entry.playable then
			return entry.id
		end
	end
	return "tux"
end

-- `keepRandom` leaves trackId == RANDOM_TRACK_ID untouched (menu state); without it the server-side
-- sanitize resolves it with `pick`.
function MenuFlow.sanitizeSessionConfig(
	raw: { [string]: any }?,
	keepRandom: boolean?,
	pick: ((number) -> number)?
): SessionConfig
	local src: { [string]: any } = if type(raw) == "table" then raw else {}
	-- A tutorial request is not a choice of settings: everything but the flag comes from TutorialState.
	if src.tutorial == true then
		return (TutorialState.sessionConfig() :: any) :: SessionConfig
	end
	local playMode: PlayMode = if type(src.playMode) == "string" and VALID_PLAY_MODES[src.playMode]
		then src.playMode :: PlayMode
		else "SINGLEPLAYER"
	local raceType: RaceType = if type(src.raceType) == "string" and VALID_RACE_TYPES[src.raceType]
		then src.raceType :: RaceType
		else "NORMAL_RACE"
	local trackId = if type(src.trackId) == "string" and isPlayableTrack(src.trackId, raceType)
		then src.trackId
		elseif src.trackId == MenuFlow.RANDOM_TRACK_ID then (if keepRandom == true
			then MenuFlow.RANDOM_TRACK_ID
			else MenuFlow.pickRandomTrackId(pick, raceType))
		else defaultTrackId(raceType)
	-- Arena modes are single-seat here.
	if MenuFlow.isArenaRaceType(raceType) then
		if playMode == "LOCAL_2P" then
			playMode = "SINGLEPLAYER"
		end
	end
	-- Easter Egg Hunt is solo free-roam (easter_egg_hunt.cpp:L53-L57 "No AI exists for this game mode") and only
	-- exists on tracks with eggs; it never runs online or as a Grand Prix.
	if raceType == "EASTER_EGG_HUNT" then
		if playMode == "LOCAL_2P" then
			playMode = "SINGLEPLAYER"
		end
		if not MenuFlow.trackHasEasterEggs(trackId) then
			trackId = firstEggTrackId()
		end
	end
	local kartId = if type(src.kartId) == "string" and isPlayableKart(src.kartId) then src.kartId else defaultKartId()
	local difficulty: Difficulty = if type(src.difficulty) == "string" and VALID_DIFFICULTIES[src.difficulty]
		then src.difficulty :: Difficulty
		else "intermediate"
	local lapsRaw = if type(src.laps) == "number" then math.floor(src.laps + 0.5) else 5
	local laps = math.clamp(lapsRaw, 1, 20)
	local aiRaw = if type(src.aiCount) == "number" then math.floor(src.aiCount + 0.5) else 3
	local aiCount = if raceType == "TIME_TRIAL" or raceType == "EASTER_EGG_HUNT"
		then 0
		elseif raceType == "FOLLOW_THE_LEADER" then math.clamp(aiRaw, RaceModeTuning.FTL_MIN_KARTS - 1, 11)
		elseif MenuFlow.isArenaRaceType(raceType) then math.clamp(
			aiRaw,
			if MenuFlow.arenaHasNavmesh(trackId) then 1 else 0,
			11
		)
		else math.clamp(aiRaw, 0, 11)
	local arena: ArenaConfig? = nil
	if MenuFlow.isArenaRaceType(raceType) then
		arena = MenuFlow.sanitizeArenaConfig(src.arena, raceType, aiCount)
	end
	local reverse = src.reverse == true
	local gpId: string? = nil
	if raceType ~= "EASTER_EGG_HUNT" and playMode ~= "ONLINE" and type(src.gpId) == "string" then
		if src.gpId == "" and keepRandom == true then
			gpId = ""
		elseif MenuFlow.getGrandPrix(src.gpId) ~= nil then
			gpId = src.gpId
		end
	end
	if MenuFlow.isArenaRaceType(raceType) then
		gpId = nil
	end
	if gpId ~= nil and gpId ~= "" then
		-- Every GP race comes from the cup: first race here, later ones from GrandPrix.currentTrack (server).
		local cup = MenuFlow.getGrandPrix(gpId)
		if cup ~= nil and cup.tracks[1] ~= nil then
			trackId = cup.tracks[1].trackId
			laps = cup.tracks[1].laps
			reverse = cup.tracks[1].reverse
		end
	end

	local ghostSlots: { GhostSlotSelection }? = nil
	if raceType == "TIME_TRIAL" and type(src.ghostSlots) == "table" then
		local outSlots: { GhostSlotSelection } = {}
		local seenSlots: { [string]: boolean } = {}
		for _, item in src.ghostSlots do
			if
				type(item) == "table"
				and (item.kind == "pb" or item.kind == "global")
				and type(item.userId) == "number"
			then
				local uid = math.floor(item.userId)
				local dedupKey = item.kind .. "_" .. tostring(uid)
				if not seenSlots[dedupKey] then
					seenSlots[dedupKey] = true
					table.insert(outSlots, {
						kind = item.kind,
						userId = uid,
						displayName = if type(item.displayName) == "string"
							then string.sub(item.displayName, 1, 48)
							else nil,
						kartId = if type(item.kartId) == "string" then string.sub(item.kartId, 1, 32) else nil,
						totalTimeMs = if type(item.totalTimeMs) == "number"
							then math.max(1, math.round(item.totalTimeMs))
							else nil,
					})
					if #outSlots >= 2 then
						break
					end
				end
			end
		end
		if #outSlots > 0 then
			ghostSlots = outSlots
		end
	end

	return {
		playMode = playMode,
		raceType = raceType,
		trackId = trackId,
		kartId = kartId,
		difficulty = difficulty,
		laps = laps,
		aiCount = aiCount,
		reverse = reverse,
		gpId = gpId,
		arena = arena,
		ghostSlots = ghostSlots,
	}
end

function MenuFlow.create(initialConfig: { [string]: any }?): MenuState
	return {
		screen = "MENU",
		previousScreen = "MENU",
		config = MenuFlow.sanitizeSessionConfig(initialConfig, true),
		onlineSelection = false,
	}
end

function MenuFlow.selectPlayMode(state: MenuState, playMode: PlayMode): ()
	if not VALID_PLAY_MODES[playMode] then
		return
	end
	state.config.playMode = playMode
	-- Time trial, Follow the Leader (leader + AI field) and Easter Egg Hunt are single-seat modes here.
	if playMode == "LOCAL_2P" and state.config.raceType ~= "NORMAL_RACE" then
		state.config.raceType = "NORMAL_RACE"
	end
	state.config.gpId = nil
	state.previousScreen = "MENU"
	state.screen = "KART"
end

-- "Setup New Race" after a race: the kart is chosen, so start at the difficulty and game mode.
function MenuFlow.openRaceSetup(state: MenuState): ()
	state.config.gpId = nil
	state.previousScreen = "KART"
	state.screen = "MODE"
end

local function optNumber(v: any, lo: number, hi: number): number?
	if type(v) ~= "number" or v ~= v then
		return nil
	end
	return math.clamp(math.floor(v + 0.5), lo, hi)
end

-- Clamp the arena options of a race type. Soccer: a goal target OR a time limit (soccer_world.cpp:L713-L735);
-- FFA: hit limit and/or time; CTF: capture limit and/or time (one of them is always set).
function MenuFlow.sanitizeArenaConfig(raw: any, raceType: string, aiCount: number): ArenaConfig
	local src: { [string]: any } = if type(raw) == "table" then raw else {}
	local cfg: ArenaConfig = {}
	local team = optNumber(src.team, 0, 1)
	cfg.team = team
	if raceType == "SOCCER" then
		cfg.timeLimit = optNumber(src.timeLimit, 30, 1800)
		if cfg.timeLimit == nil then
			cfg.goalTarget = optNumber(src.goalTarget, 1, 20) or ArenaModeTuning.SOCCER_GOALS_TO_WIN
		end
		cfg.redAi = optNumber(src.redAi, 0, aiCount) or math.floor(aiCount / 2)
	elseif raceType == "FREE_FOR_ALL" then
		cfg.timeLimit = optNumber(src.timeLimit, 30, 1800) or ArenaModeTuning.FFA_TIME_LIMIT_OFFLINE
		cfg.hitLimit = optNumber(src.hitLimit, 0, 100)
	elseif raceType == "CAPTURE_THE_FLAG" then
		cfg.captureLimit = optNumber(src.captureLimit, 0, 20)
		cfg.timeLimit = optNumber(src.timeLimit, 30, 1800)
		if (cfg.captureLimit == nil or cfg.captureLimit == 0) and cfg.timeLimit == nil then
			cfg.captureLimit = ArenaModeTuning.CTF_CAPTURE_LIMIT
		end
		cfg.redAi = optNumber(src.redAi, 0, aiCount) or math.floor(aiCount / 2)
	end
	return cfg
end

-- Limit presets the config button cycles (track_info_screen.cpp: soccer goals / time spinners, FFA time / hit limit).
type LimitPreset = { goals: number?, time: number?, hits: number?, captures: number? }
local LIMIT_PRESETS: { [string]: { LimitPreset } } = {
	SOCCER = {
		{ goals = 3 },
		{ goals = 5 },
		{ goals = 10 },
		{ time = 180 },
		{ time = 300 },
		{ time = 600 },
	},
	FREE_FOR_ALL = {
		{ time = 180 },
		{ time = 300 },
		{ time = 600 },
		{ time = 600, hits = 10 },
		{ time = 600, hits = 20 },
	},
	CAPTURE_THE_FLAG = {
		{ captures = 3 },
		{ captures = 5 },
		{ captures = 10 },
		{ time = 300 },
		{ time = 600 },
	},
}

local function presetMatches(a: ArenaConfig, p: LimitPreset): boolean
	return (p.goals or 0) == (a.goalTarget or 0)
		and (p.time or 0) == (a.timeLimit or 0)
		and (p.hits or 0) == (a.hitLimit or 0)
		and (p.captures or 0) == (a.captureLimit or 0)
end

local function formatMinutes(sec: number): string
	return string.format("%d:%02d", sec // 60, sec % 60)
end

function MenuFlow.arenaLimitLabel(cfg: SessionConfig): string
	local a = cfg.arena
	if a == nil then
		return ""
	end
	if cfg.raceType == "SOCCER" then
		if a.timeLimit ~= nil then
			return "Time: " .. formatMinutes(a.timeLimit)
		end
		return string.format("Goals: %d", a.goalTarget or ArenaModeTuning.SOCCER_GOALS_TO_WIN)
	elseif cfg.raceType == "FREE_FOR_ALL" then
		if (a.hitLimit or 0) > 0 then
			return string.format("First to %d hits", a.hitLimit :: number)
		end
		return "Time: " .. formatMinutes(a.timeLimit or ArenaModeTuning.FFA_TIME_LIMIT_OFFLINE)
	elseif cfg.raceType == "CAPTURE_THE_FLAG" then
		if (a.captureLimit or 0) > 0 then
			return string.format("Captures: %d", a.captureLimit :: number)
		end
		return "Time: " .. formatMinutes(a.timeLimit or ArenaModeTuning.CTF_TIME_LIMIT)
	end
	return ""
end

-- Step through the limit presets (wraps). No-op for modes without one (3-Strikes).
function MenuFlow.cycleArenaLimit(state: MenuState, step: number?): ()
	local presets = LIMIT_PRESETS[state.config.raceType]
	local a = state.config.arena
	if presets == nil or a == nil then
		return
	end
	local idx = 0
	for i, p in presets do
		if presetMatches(a, p) then
			idx = i
		end
	end
	local nextPreset = presets[if step == -1 and idx == 0 then #presets else (idx - 1 + (step or 1)) % #presets + 1]
	a.goalTarget = nextPreset.goals
	a.timeLimit = nextPreset.time
	a.hitLimit = nextPreset.hits
	a.captureLimit = nextPreset.captures
	if state.config.raceType == "CAPTURE_THE_FLAG" and nextPreset.captures == nil then
		a.captureLimit = 0
	end
	state.config.arena = MenuFlow.sanitizeArenaConfig(a, state.config.raceType, state.config.aiCount)
end

-- Human team for soccer / CTF: auto-balance -> red -> blue -> auto-balance.
function MenuFlow.cycleArenaTeam(state: MenuState, step: number?): ()
	local a = state.config.arena
	if a == nil then
		return
	end
	local place = ((if a.team == nil then 0 else a.team + 1) + (step or 1)) % 3
	a.team = if place == 0 then nil else place - 1
	state.config.arena = MenuFlow.sanitizeArenaConfig(a, state.config.raceType, state.config.aiCount)
end

function MenuFlow.arenaTeamLabel(cfg: SessionConfig): string
	local team = if cfg.arena ~= nil then cfg.arena.team else nil
	return if team == 0 then "Team: Red" elseif team == 1 then "Team: Blue" else "Team: Auto"
end

-- Battle sub-mode (race_setup_screen.cpp: the battle card has a 3-Strikes / Free For All spinner).
function MenuFlow.toggleBattleType(state: MenuState): ()
	local rt = state.config.raceType
	if rt ~= "THREE_STRIKES" and rt ~= "FREE_FOR_ALL" then
		return
	end
	local nextType: RaceType = if rt == "THREE_STRIKES" then "FREE_FOR_ALL" else "THREE_STRIKES"
	state.config.raceType = nextType
	state.config.arena = MenuFlow.sanitizeArenaConfig(state.config.arena, nextType, state.config.aiCount)
end

function MenuFlow.selectRaceType(state: MenuState, raceType: RaceType): ()
	if not VALID_RACE_TYPES[raceType] then
		return
	end
	local blockedFor2P = state.config.playMode == "LOCAL_2P" and raceType ~= "NORMAL_RACE"
	if blockedFor2P then
		return
	end
	state.config.raceType = raceType
	state.config.gpId = nil
	state.config.ghostSlots = nil
	if raceType == "TIME_TRIAL" or raceType == "EASTER_EGG_HUNT" then
		state.config.aiCount = 0
	elseif raceType == "FOLLOW_THE_LEADER" then
		state.config.aiCount = math.max(state.config.aiCount, RaceModeTuning.FTL_MIN_KARTS + 2)
	elseif state.config.aiCount == 0 and state.config.playMode == "SINGLEPLAYER" then
		state.config.aiCount = 3
	end
	if MenuFlow.isArenaRaceType(raceType) then
		state.config.aiCount = math.max(state.config.aiCount, 1)
		state.config.arena = MenuFlow.sanitizeArenaConfig(state.config.arena, raceType, state.config.aiCount)
	else
		state.config.arena = nil
	end
	-- the track list changes with the mode: keep the pick only if the new mode can play it
	if state.config.trackId ~= MenuFlow.RANDOM_TRACK_ID and not isPlayableTrack(state.config.trackId, raceType) then
		state.config.trackId = defaultTrackId(raceType)
	end
	state.previousScreen = "MODE"
	state.screen = "TRACK"
end

-- Grand Prix (race_manager.hpp MAJOR_MODE_GRAND_PRIX): a normal race run over a cup. The TRACK screen lists cups
-- while gpId == "" and the player confirms one with selectGrandPrixCup.
function MenuFlow.selectGrandPrixMode(state: MenuState): ()
	state.config.raceType = "NORMAL_RACE"
	if state.config.aiCount == 0 then
		state.config.aiCount = 3
	end
	state.config.gpId = ""
	state.previousScreen = "MODE"
	state.screen = "TRACK"
end

function MenuFlow.selectGrandPrixCup(state: MenuState, gpId: string): boolean
	local cup = MenuFlow.getGrandPrix(gpId)
	if cup == nil or cup.tracks[1] == nil then
		return false
	end
	state.config.gpId = gpId
	state.config.trackId = cup.tracks[1].trackId
	state.config.laps = math.clamp(cup.tracks[1].laps, 1, 20)
	state.config.reverse = cup.tracks[1].reverse
	state.previousScreen = "TRACK"
	state.screen = "CONFIG"
	return true
end

function MenuFlow.selectTrack(state: MenuState, trackId: string): boolean
	if trackId ~= MenuFlow.RANDOM_TRACK_ID and not isPlayableTrack(trackId, state.config.raceType) then
		return false
	end
	if state.config.trackId ~= trackId then
		state.config.ghostSlots = nil
	end
	state.config.trackId = trackId
	-- Picking a track loads its default lap count (tracks/<id>/track.xml default-number-of-laps).
	local entry = trackEntry(trackId)
	if entry ~= nil then
		state.config.laps = math.clamp(entry.defaultLaps, 1, 20)
	end
	state.previousScreen = "TRACK"
	state.screen = "CONFIG"
	return true
end

function MenuFlow.selectKart(state: MenuState, kartId: string): boolean
	if not isPlayableKart(kartId) then
		return false
	end
	state.config.kartId = kartId
	state.previousScreen = "KART"
	state.screen = "MODE"
	return true
end

function MenuFlow.setConfig(state: MenuState, patch: { [string]: any }): ()
	local nextLaps = if patch.laps ~= nil then patch.laps else state.config.laps
	local nextReverse = if patch.reverse ~= nil then patch.reverse else state.config.reverse
	local configChanged = (nextLaps ~= state.config.laps) or (nextReverse ~= state.config.reverse)
	local nextGhostSlots = if patch.ghostSlots ~= nil
		then patch.ghostSlots
		elseif configChanged then nil
		else state.config.ghostSlots
	local merged = {
		playMode = state.config.playMode,
		raceType = state.config.raceType,
		trackId = state.config.trackId,
		kartId = state.config.kartId,
		difficulty = if patch.difficulty ~= nil then patch.difficulty else state.config.difficulty,
		laps = nextLaps,
		aiCount = if patch.aiCount ~= nil then patch.aiCount else state.config.aiCount,
		reverse = nextReverse,
		gpId = state.config.gpId,
		arena = if patch.arena ~= nil then patch.arena else state.config.arena,
		ghostSlots = nextGhostSlots,
	}
	state.config = MenuFlow.sanitizeSessionConfig(merged, true)
end

function MenuFlow.startRace(state: MenuState): ()
	state.config = MenuFlow.sanitizeSessionConfig(state.config :: any, true)
	state.previousScreen = "CONFIG"
	state.screen = "LOADING"
end

function MenuFlow.onRaceLoaded(state: MenuState): ()
	state.onlineSelection = false
	state.previousScreen = "LOADING"
	state.screen = "RACING"
end

function MenuFlow.returnToMenu(state: MenuState): ()
	state.onlineSelection = false
	state.previousScreen = state.screen
	state.screen = "MENU"
end

function MenuFlow.openOptions(state: MenuState): ()
	if state.screen ~= "OPTIONS" then
		state.previousScreen = state.screen
	end
	state.screen = "OPTIONS"
end

function MenuFlow.openAbout(state: MenuState): ()
	if state.screen ~= "ABOUT" then
		state.previousScreen = state.screen
	end
	state.screen = "ABOUT"
end

function MenuFlow.openRankings(state: MenuState): ()
	if state.screen ~= "RANKINGS" then
		state.previousScreen = state.screen
	end
	state.screen = "RANKINGS"
end

-- The player's own best times (high_score_selection.cpp); Rankings is the separate online leaderboard.
function MenuFlow.openHighscores(state: MenuState): ()
	if state.screen ~= "HIGHSCORES" then
		state.previousScreen = state.screen
	end
	state.screen = "HIGHSCORES"
end

function MenuFlow.openAchievements(state: MenuState): ()
	if state.screen ~= "ACHIEVEMENTS" then
		state.previousScreen = state.screen
	end
	state.screen = "ACHIEVEMENTS"
end

function MenuFlow.openHelp(state: MenuState): ()
	if state.screen ~= "HELP" then
		state.previousScreen = state.screen
	end
	state.screen = "HELP"
end

-- Help -> "Start the tutorial". The returned config goes to the server; the menu keeps its own choices, so the
-- next race is set up as before.
function MenuFlow.startTutorial(state: MenuState): SessionConfig
	state.previousScreen = "HELP"
	state.screen = "LOADING"
	return (TutorialState.sessionConfig() :: any) :: SessionConfig
end

function MenuFlow.openAddons(state: MenuState): ()
	if state.screen ~= "ADDONS" then
		state.previousScreen = state.screen
	end
	state.screen = "ADDONS"
end

function MenuFlow.openLobby(state: MenuState): ()
	state.config.playMode = "ONLINE"
	if state.screen ~= "LOBBY" then
		state.previousScreen = state.screen
	end
	state.screen = "LOBBY"
end

-- Online networking hub (lan.stkgui: Find Server / Create Server).
function MenuFlow.openOnlineHub(state: MenuState): ()
	state.config.playMode = "ONLINE"
	state.onlineSelection = false
	if state.screen ~= "ONLINE_HUB" then
		state.previousScreen = state.screen
	end
	state.screen = "ONLINE_HUB"
end

function MenuFlow.openServerList(state: MenuState): ()
	state.previousScreen = "ONLINE_HUB"
	state.screen = "SERVER_LIST"
end

function MenuFlow.openCreateServer(state: MenuState): ()
	state.previousScreen = "ONLINE_HUB"
	state.screen = "CREATE_SERVER"
end

-- Online -> Your profile: achievements, friends and player rankings (online/profile_*.stkgui).
function MenuFlow.openProfile(state: MenuState): ()
	state.previousScreen = "ONLINE_HUB"
	state.screen = "PROFILE"
end

-- The lobby entered its voting window: kart select first, then the track vote.
function MenuFlow.beginOnlineSelection(state: MenuState): ()
	state.config.playMode = "ONLINE"
	state.onlineSelection = true
	if state.screen ~= "KART" then
		state.previousScreen = state.screen
	end
	state.screen = "KART"
end

function MenuFlow.openOnlineTracks(state: MenuState): ()
	state.previousScreen = "KART"
	state.screen = "ONLINE_TRACKS"
end

-- Voting ended without a race (or the player left): back to the lobby room.
function MenuFlow.endOnlineSelection(state: MenuState): ()
	state.onlineSelection = false
	if state.screen == "KART" or state.screen == "ONLINE_TRACKS" then
		state.previousScreen = state.screen
		state.screen = "LOBBY"
	end
end

function MenuFlow.back(state: MenuState): ()
	if
		state.screen == "OPTIONS"
		or state.screen == "ABOUT"
		or state.screen == "RANKINGS"
		or state.screen == "HIGHSCORES"
		or state.screen == "ACHIEVEMENTS"
		or state.screen == "ADDONS"
		or state.screen == "HELP"
	then
		state.screen = if state.previousScreen == "OPTIONS"
				or state.previousScreen == "HELP"
				or state.previousScreen == "ABOUT"
				or state.previousScreen == "RANKINGS"
				or state.previousScreen == "HIGHSCORES"
				or state.previousScreen == "ACHIEVEMENTS"
				or state.previousScreen == "ADDONS"
			then "MENU"
			else state.previousScreen
	elseif state.screen == "ONLINE_HUB" then
		state.screen = "MENU"
	elseif
		state.screen == "SERVER_LIST"
		or state.screen == "CREATE_SERVER"
		or state.screen == "LOBBY"
		or state.screen == "PROFILE"
	then
		state.onlineSelection = false
		state.screen = "ONLINE_HUB"
	-- Singleplayer: kart -> difficulty and game mode -> track -> race setup, and back the same way.
	elseif state.screen == "CONFIG" then
		-- Back from a chosen cup returns to the cup list
		if state.config.gpId ~= nil then
			state.config.gpId = ""
		end
		state.screen = "TRACK"
	elseif state.screen == "TRACK" then
		state.config.gpId = nil
		state.screen = "MODE"
	elseif state.screen == "MODE" or state.screen == "ONLINE_TRACKS" then
		state.screen = "KART"
	elseif state.screen == "KART" then
		if state.onlineSelection then
			state.onlineSelection = false
			state.screen = "LOBBY"
		else
			state.screen = "MENU"
		end
	end
end

return MenuFlow
