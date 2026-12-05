--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported from src/states_screens/main_menu_screen.cpp, race_setup_screen.cpp, and track_info_screen.cpp (STK 1.5).

local CatalogData = require("./CatalogData")
local RaceModeTuning = require("../race/modes/RaceModeTuning")
local EasterEggData = require("../track/EasterEggData")
local GrandPrix = require("../race/modes/GrandPrix")
local GrandPrixData = require("../race/modes/GrandPrixData")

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

export type PlayMode = "SINGLEPLAYER" | "LOCAL_2P" | "ONLINE"
export type RaceType = "NORMAL_RACE" | "TIME_TRIAL" | "FOLLOW_THE_LEADER" | "EASTER_EGG_HUNT"
export type Difficulty = "novice" | "intermediate" | "expert" | "best"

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

local function isPlayableTrack(trackId: string): boolean
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.id == trackId and entry.playable then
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
function MenuFlow.pickRandomTrackId(pick: ((number) -> number)?): string
	local playable: { string } = {}
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.playable then
			table.insert(playable, entry.id)
		end
	end
	if #playable == 0 then
		return "sandtrack"
	end
	local index = if pick ~= nil then pick(#playable) else math.random(1, #playable)
	return playable[math.clamp(index, 1, #playable)]
end

-- Track::hasEasterEggs (track.cpp:L634-L648): Easter Egg Hunt is only offered on tracks with at least one egg.
function MenuFlow.trackHasEasterEggs(trackId: string): boolean
	local sets = (EasterEggData :: any)[trackId]
	if sets == nil then
		return false
	end
	for _, set in sets do
		if #set > 0 then
			return true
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

local function defaultTrackId(): string
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.playable then
			return entry.id
		end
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
	local playMode: PlayMode = if type(src.playMode) == "string" and VALID_PLAY_MODES[src.playMode]
		then src.playMode :: PlayMode
		else "SINGLEPLAYER"
	local raceType: RaceType = if type(src.raceType) == "string" and VALID_RACE_TYPES[src.raceType]
		then src.raceType :: RaceType
		else "NORMAL_RACE"
	local trackId = if type(src.trackId) == "string" and isPlayableTrack(src.trackId)
		then src.trackId
		elseif src.trackId == MenuFlow.RANDOM_TRACK_ID then (if keepRandom == true
			then MenuFlow.RANDOM_TRACK_ID
			else MenuFlow.pickRandomTrackId(pick))
		else defaultTrackId()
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
		else math.clamp(aiRaw, 0, 11)
	local reverse = src.reverse == true
	local gpId: string? = nil
	if raceType ~= "EASTER_EGG_HUNT" and playMode ~= "ONLINE" and type(src.gpId) == "string" then
		if src.gpId == "" and keepRandom == true then
			gpId = ""
		elseif MenuFlow.getGrandPrix(src.gpId) ~= nil then
			gpId = src.gpId
		end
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
	state.screen = "MODE"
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
	if raceType == "TIME_TRIAL" or raceType == "EASTER_EGG_HUNT" then
		state.config.aiCount = 0
	elseif raceType == "FOLLOW_THE_LEADER" then
		state.config.aiCount = math.max(state.config.aiCount, RaceModeTuning.FTL_MIN_KARTS + 2)
	elseif state.config.aiCount == 0 and state.config.playMode == "SINGLEPLAYER" then
		state.config.aiCount = 3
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
	state.screen = "KART"
	return true
end

function MenuFlow.selectTrack(state: MenuState, trackId: string): boolean
	if trackId ~= MenuFlow.RANDOM_TRACK_ID and not isPlayableTrack(trackId) then
		return false
	end
	state.config.trackId = trackId
	-- Picking a track loads its default lap count (tracks/<id>/track.xml default-number-of-laps).
	local entry = trackEntry(trackId)
	if entry ~= nil then
		state.config.laps = math.clamp(entry.defaultLaps, 1, 20)
	end
	state.previousScreen = "TRACK"
	state.screen = "KART"
	return true
end

function MenuFlow.selectKart(state: MenuState, kartId: string): boolean
	if not isPlayableKart(kartId) then
		return false
	end
	state.config.kartId = kartId
	state.previousScreen = "KART"
	state.screen = "CONFIG"
	return true
end

function MenuFlow.setConfig(state: MenuState, patch: { [string]: any }): ()
	local merged = {
		playMode = state.config.playMode,
		raceType = state.config.raceType,
		trackId = state.config.trackId,
		kartId = state.config.kartId,
		difficulty = if patch.difficulty ~= nil then patch.difficulty else state.config.difficulty,
		laps = if patch.laps ~= nil then patch.laps else state.config.laps,
		aiCount = if patch.aiCount ~= nil then patch.aiCount else state.config.aiCount,
		reverse = if patch.reverse ~= nil then patch.reverse else state.config.reverse,
		gpId = state.config.gpId,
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
	if state.screen == "OPTIONS" or state.screen == "ABOUT" then
		state.screen = if state.previousScreen == "OPTIONS" or state.previousScreen == "ABOUT"
			then "MENU"
			else state.previousScreen
	elseif state.screen == "ONLINE_HUB" or state.screen == "MODE" then
		state.screen = "MENU"
	elseif state.screen == "SERVER_LIST" or state.screen == "CREATE_SERVER" or state.screen == "LOBBY" then
		state.onlineSelection = false
		state.screen = "ONLINE_HUB"
	elseif state.screen == "TRACK" then
		state.config.gpId = nil
		state.screen = "MODE"
	elseif state.screen == "KART" then
		-- Back from a chosen cup returns to the cup list
		if state.config.gpId ~= nil then
			state.config.gpId = ""
		end
		state.screen = "TRACK"
	elseif state.screen == "CONFIG" or state.screen == "ONLINE_TRACKS" then
		state.screen = "KART"
	end
end

return MenuFlow
