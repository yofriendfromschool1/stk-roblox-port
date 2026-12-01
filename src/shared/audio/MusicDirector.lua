--!strict
-- src/shared/audio/MusicDirector.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/guiengine/screen.hpp:L286, src/modes/world_status.cpp:L57, L105-L106, L219-L226, L367-L400,
-- src/modes/linear_world.cpp:L303-L312, L415-L453, src/audio/music_information.cpp:L268-L290, L340-L373,
-- src/audio/music_ogg.cpp:L243-L250, src/states_screens/race_result_gui.cpp:L103-L168, L1091-L1100,
-- and src/karts/kart.cpp:L1086-L1091 (STK 1.5).
-- Pure music state machine: decides which track(s) play, at what factor, and which sequencing
-- sound to fire. src/client/MusicPlayer.lua owns the Sound instances. No Roblox API.

local MusicCatalog = require("./MusicCatalog")
local RaceState = require("../sim/RaceState")

export type MusicState = "MENU" | "RACE_WAIT" | "RACE" | "RESULTS_SFX" | "RESULTS_MUSIC"

export type RaceInput = {
	racePhase: string,
	leaderLap: number, -- highest lap index of any kart; starts at -1, final lap = totalLaps - 1
	totalLaps: number,
	localRanks: { number }, -- finishing positions of the players on this client, player 1 first
	numKarts: number,
}

export type Input = {
	sessionPhase: string,
	raceSessionId: number, -- bumped for every new race, including rematches
	trackMusicId: string?,
	race: RaceInput?, -- nil while a race is still being built
	sfxEnabled: boolean,
	musicEnabled: boolean,
	fanfarePlaying: boolean,
	finishSfxPlaying: boolean,
	dt: number,
}

export type Output = {
	state: MusicState,
	normalId: string?,
	normalVolume: number, -- track factor, before the player's music volume
	fastId: string?,
	fastVolume: number,
	playSfx: string?, -- SfxCatalog id to fire on this step only
	stopSfx: string?, -- SfxCatalog id to cut off on this step only (applied before playSfx)
	-- .music loop points of the two streams, in seconds (music_ogg.cpp:L276-L280)
	normalLoopStart: number,
	normalLoopEnd: number,
	fastLoopStart: number,
	fastLoopEnd: number,
}

export type Director = {
	lookup: (id: string?) -> MusicCatalog.MusicEntry?,
	state: MusicState,
	raceSessionId: number,
	finalLapSeen: boolean,
	ducked: boolean,
	duckElapsed: number,
	fastElapsed: number?,
	resultsMusicId: string?,
	finishElapsed: number,
	introPlayed: boolean, -- latched by the first intro step, or by joining a race past it
}

local MusicDirector = {}

-- Upper bound on waiting for a fanfare or finish sound, so a sound that never reports as ended
-- cannot hold the music ducked or silent (the longest of them is under 10 s).
MusicDirector.SFX_WAIT_CAP_SEC = 15.0

local PHASE: { [string]: number } = RaceState.PHASE_TO_ID :: any

-- world_status.cpp:L51, L225
MusicDirector.TRACK_INTRO_SFX_ID = "track_intro"

local function resetRace(director: Director)
	director.finalLapSeen = false
	director.ducked = false
	director.duckElapsed = 0.0
	director.fastElapsed = nil
	director.resultsMusicId = nil
	director.finishElapsed = 0.0
	director.introPlayed = false
end

function MusicDirector.create(lookup: ((id: string?) -> MusicCatalog.MusicEntry?)?): Director
	return {
		lookup = lookup or MusicCatalog.get,
		state = "MENU",
		raceSessionId = 0,
		finalLapSeen = false,
		ducked = false,
		duckElapsed = 0.0,
		fastElapsed = nil,
		resultsMusicId = nil,
		finishElapsed = 0.0,
		introPlayed = false,
	}
end

-- Kart::setRaceResult (kart.cpp:L1086-L1091)
function MusicDirector.isWinningPosition(rank: number, numKarts: number): boolean
	return rank <= 0.5 * numKarts or rank == 1
end

-- race_result_gui.cpp:L106-L158. Every local player must have won; as upstream, "first place" is
-- overwritten per player, so the last local player decides it.
function MusicDirector.chooseResults(localRanks: { number }, numKarts: number): (string, string)
	local humanWin = true
	local inFirstPlace = false
	for _, rank in localRanks do
		humanWin = humanWin and MusicDirector.isWinningPosition(rank, numKarts)
		inFirstPlace = rank == 1
	end
	local sfxId = if humanWin then "race_finish_victory" else "race_finish"
	if #localRanks == 0 then
		return sfxId, MusicCatalog.RACE_NEUTRAL_ID
	elseif not humanWin then
		return sfxId, MusicCatalog.RACE_LOSE_ID
	end
	return sfxId, if inFirstPlace then MusicCatalog.RACE_WIN_ID else MusicCatalog.RACE_NEUTRAL_ID
end

-- Player's music volume applied on top of the track factor (music_ogg.cpp:L243-L250)
function MusicDirector.groupVolume(masterMuted: boolean, musicVolume: number): number
	return if masterMuted then 0.0 else math.clamp(musicVolume, 0.0, 1.0)
end

-- Upstream skips the fanfare (and so the duck) when sound effects are off (linear_world.cpp:L424-L444).
-- The fanfare and finish sounds play in the UI group, so either slider at zero counts as off.
function MusicDirector.isSfxEnabled(masterMuted: boolean, sfxVolume: number, uiVolume: number): boolean
	return not masterMuted and sfxVolume > 0.0 and uiVolume > 0.0
end

local function stepRace(director: Director, input: Input, race: RaceInput): string?
	local ordinal = PHASE[race.racePhase] or 0
	local state = director.state

	-- Played once on entering the intro, only with music on (world_status.cpp:L57, L219-L226). A
	-- prediction replay cannot repeat it, and joining later in the countdown stays silent.
	if not director.introPlayed and ordinal >= PHASE.TRACK_INTRO_PHASE then
		director.introPlayed = true
		if race.racePhase == "TRACK_INTRO_PHASE" and input.musicEnabled then
			return MusicDirector.TRACK_INTRO_SFX_ID
		end
	end

	if state == "RESULTS_SFX" then
		director.finishElapsed += input.dt
		if not input.finishSfxPlaying or director.finishElapsed >= MusicDirector.SFX_WAIT_CAP_SEC then
			director.state = "RESULTS_MUSIC"
		end
		return nil
	elseif state == "RESULTS_MUSIC" then
		return nil
	end

	-- Results are latched: a later phase rewind cannot bring the track music back.
	if ordinal >= PHASE.RESULT_DISPLAY_PHASE then
		local sfxId, musicId = MusicDirector.chooseResults(race.localRanks, race.numKarts)
		director.resultsMusicId = musicId
		director.finishElapsed = 0.0
		director.ducked = false
		director.fastElapsed = nil
		if input.sfxEnabled then
			director.state = "RESULTS_SFX"
			return sfxId
		end
		director.state = "RESULTS_MUSIC"
		return nil
	end

	-- Track music starts 1.0 s after GO, which is where MUSIC_PHASE begins (world_status.cpp:L367-L400)
	if state == "RACE_WAIT" and ordinal >= PHASE.MUSIC_PHASE then
		director.state = "RACE"
	end

	if director.ducked then
		director.duckElapsed += input.dt
		if not input.fanfarePlaying or director.duckElapsed >= MusicDirector.SFX_WAIT_CAP_SEC then
			director.ducked = false
		end
	end
	if director.fastElapsed ~= nil then
		director.fastElapsed += input.dt
	end

	-- Once per race, when the first kart of any kind starts its last lap (linear_world.cpp:L415-L453)
	if
		not director.finalLapSeen
		and ordinal >= PHASE.GO_PHASE
		and race.totalLaps > 0
		and race.leaderLap >= race.totalLaps - 1
	then
		director.finalLapSeen = true
		local entry = director.lookup(input.trackMusicId)
		if director.state == "RACE" and entry and entry.enableFast and director.lookup(entry.fastId) then
			director.fastElapsed = 0.0
		end
		if race.totalLaps > 1 and input.sfxEnabled then
			director.ducked = true
			director.duckElapsed = 0.0
			return "last_lap_fanfare"
		end
	end

	return nil
end

local function buildOutput(director: Director, trackMusicId: string?, playSfx: string?, stopSfx: string?): Output
	local out: Output = {
		state = director.state,
		normalId = nil,
		normalVolume = 0.0,
		fastId = nil,
		fastVolume = 0.0,
		playSfx = playSfx,
		stopSfx = stopSfx,
		normalLoopStart = 0.0,
		normalLoopEnd = -1.0,
		fastLoopStart = 0.0,
		fastLoopEnd = -1.0,
	}
	local musicId: string? = nil
	if director.state == "MENU" then
		musicId = MusicCatalog.TITLE_ID
	elseif director.state == "RACE" then
		musicId = trackMusicId
	elseif director.state == "RESULTS_MUSIC" then
		musicId = director.resultsMusicId
	end
	local entry = director.lookup(musicId)
	if not entry then
		return out
	end
	out.normalLoopStart = entry.loopStart
	out.normalLoopEnd = entry.loopEnd
	out.fastLoopStart = entry.fastLoopStart
	out.fastLoopEnd = entry.fastLoopEnd

	local base = entry.gain * (if director.ducked then MusicCatalog.LAST_LAP_TEMP_VOLUME else 1.0)
	local fastElapsed = if director.state == "RACE" then director.fastElapsed else nil
	if fastElapsed == nil or entry.fastId == nil then
		out.normalId = entry.id
		out.normalVolume = math.clamp(base, 0.0, 1.0)
		return out
	end

	-- Linear crossfade, then the fast stream alone (music_information.cpp:L268-L290)
	local fraction = math.clamp(fastElapsed / MusicCatalog.FASTER_TIME_SEC, 0.0, 1.0)
	if fraction < 1.0 then
		out.normalId = entry.id
		out.normalVolume = math.clamp(base * (1.0 - fraction), 0.0, 1.0)
	end
	out.fastId = entry.fastId
	out.fastVolume = math.clamp(base * fraction, 0.0, 1.0)
	return out
end

function MusicDirector.step(director: Director, input: Input): Output
	local playSfx: string? = nil
	-- Resetting a race stops its intro sound (world_status.cpp:L105-L106)
	local stopSfx: string? = nil
	if input.sessionPhase == "MENU" or input.sessionPhase == "LOBBY" then
		-- Every menu screen plays the title music (screen.hpp:L286)
		if director.state ~= "MENU" then
			director.state = "MENU"
			resetRace(director)
			stopSfx = MusicDirector.TRACK_INTRO_SFX_ID
		end
	else
		-- Loading a race stops the menu music; the track music waits for MUSIC_PHASE.
		if director.state == "MENU" or director.raceSessionId ~= input.raceSessionId then
			director.state = "RACE_WAIT"
			director.raceSessionId = input.raceSessionId
			resetRace(director)
			stopSfx = MusicDirector.TRACK_INTRO_SFX_ID
		end
		if input.sessionPhase == "RACING" and input.race ~= nil then
			playSfx = stepRace(director, input, input.race)
		end
	end
	return buildOutput(director, input.trackMusicId, playSfx, stopSfx)
end

return table.freeze(MusicDirector)
