--!strict
-- src/shared/net/LobbyState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from src/network/protocols/server_lobby.cpp &
-- data/gui/screens/online/{create_server,networking_lobby}.stkgui (STK 1.5).
-- Pure-Luau server-authoritative in-server lobby state machine (zero Roblox API).
-- Track-vote rules (majority / timeout picker) live in VoteResolver.

local ArenaModeTuning = require("../race/modes/ArenaModeTuning")
local CatalogData = require("../menu/CatalogData")
local MenuFlow = require("../menu/MenuFlow")
local RaceModeTuning = require("../race/modes/RaceModeTuning")
local RankingEngine = require("../ranking/RankingEngine")
local VoteResolver = require("./VoteResolver")

export type LobbyPhase = "LOBBY" | "VOTING" | "RACING"
export type VotingStatus = "IDLE" | "SELECTING" | "UNANIMOUS" | "RESOLVED"

export type LobbySettings = {
	serverName: string,
	trackId: string,
	laps: number,
	difficulty: MenuFlow.Difficulty,
	raceType: MenuFlow.RaceType,
	maxPlayers: number,
	aiCount: number,
	reverse: boolean,
	hasPassword: boolean,
	ranked: boolean,
}

export type VoteChoice = VoteResolver.VoteChoice

export type LogEntry = {
	seq: number,
	text: string,
}

export type VotingSnapshot = {
	active: boolean,
	status: VotingStatus,
	endsAtSec: number,
	remainingSec: number,
	durationSec: number,
	fastStart: boolean,
	candidates: { string },
	votes: { [number]: VoteChoice },
	voteOrder: { number },
	resolved: VoteChoice?,
}

export type LobbyPlayer = {
	userId: number,
	name: string,
	kartId: string,
	ready: boolean,
	admitted: boolean,
	waitingInLobby: boolean?,
	spectating: boolean?, -- watching the running match without a kart (server_lobby.cpp:L1453-L1458)
	team: number?, -- ArenaModeTuning.TEAM_RED (0) or TEAM_BLUE (1) for SOCCER / CAPTURE_THE_FLAG
	rank: number?,
	points: number?,
}

export type PublicLobbySnapshot = {
	phase: LobbyPhase,
	hostUserId: number?,
	settingsLocked: boolean,
	settings: LobbySettings,
	players: { LobbyPlayer },
	voting: VotingSnapshot,
	log: { LogEntry },
}

export type Lobby = {
	phase: LobbyPhase,
	hostUserId: number?,
	preferredHostUserId: number?,
	settingsLocked: boolean,
	settings: LobbySettings,
	_password: string,
	players: { LobbyPlayer },
	voting: {
		active: boolean,
		status: VotingStatus,
		endsAtSec: number,
		startedAtSec: number,
		durationSec: number,
		fastStart: { resumeEndsAtSec: number }?,
		candidates: { string },
		votes: { [number]: VoteChoice },
		resolved: VoteChoice?,
	},
	log: { LogEntry },
	logSeq: number,
}

local MAX_LOG_ENTRIES = 40

local VALID_RACE_TYPES: { [string]: boolean } = {
	NORMAL_RACE = true,
	TIME_TRIAL = true,
	FOLLOW_THE_LEADER = true, -- Egg Hunt and Grand Prix are offline-only (easter_egg_hunt.cpp:L53-L57)
	-- Battle and soccer modes, incl. Capture the Flag (online only upstream, race_setup_screen.cpp)
	THREE_STRIKES = true,
	FREE_FOR_ALL = true,
	CAPTURE_THE_FLAG = true,
	SOCCER = true,
}

local VALID_DIFFICULTIES: { [string]: boolean } = {
	novice = true,
	intermediate = true,
	expert = true,
	best = true,
}

-- Racing modes list racing tracks, arena modes their arena kind (MenuFlow.tracksFor).
local function isPlayableTrack(trackId: string, raceType: string?): boolean
	for _, entry in ipairs(MenuFlow.tracksFor(raceType)) do
		if entry.id == trackId then
			return true
		end
	end
	return false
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

local function defaultKartId(): string
	for _, entry in ipairs(CatalogData.karts) do
		if entry.playable then
			return entry.id
		end
	end
	return "tux"
end

local function trackEntryFor(trackId: string): CatalogData.TrackEntry?
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.id == trackId then
			return entry
		end
	end
	return nil
end

local function sanitizeServerName(raw: any): string
	if type(raw) ~= "string" then
		return "OpenKart Lobby"
	end
	local trimmed = string.gsub(raw, "^%s*(.-)%s*$", "%1")
	if #trimmed == 0 then
		return "OpenKart Lobby"
	end
	return string.sub(trimmed, 1, 30)
end

local function sanitizePassword(raw: any): string
	if type(raw) ~= "string" then
		return ""
	end
	return string.sub(raw, 1, 255)
end

local function findPlayerIndex(state: Lobby, userId: number): number?
	for i, p in ipairs(state.players) do
		if p.userId == userId then
			return i
		end
	end
	return nil
end

local function countAdmitted(state: Lobby): number
	local count = 0
	for _, p in ipairs(state.players) do
		if p.admitted then
			count += 1
		end
	end
	return count
end

local function defaultRng(n: number): number
	return math.random(0, n - 1)
end

local function addLog(state: Lobby, text: string)
	state.logSeq += 1
	table.insert(state.log, { seq = state.logSeq, text = text })
	while #state.log > MAX_LOG_ENTRIES do
		table.remove(state.log, 1)
	end
end

-- STK caps AI karts at maxPlayers - 2 (create_server_screen.cpp:L201-L211).
local function maxAiFor(maxPlayers: number): number
	return math.clamp(maxPlayers - 2, 0, 11)
end

local LobbyState = {}

-- server_lobby.cpp:L2355: ranked servers only score lap-based public races (Normal Race / Time Trial).
function LobbyState.canBeRanked(raceType: string, hasPassword: boolean): boolean
	return (not hasPassword) and (raceType == "NORMAL_RACE" or raceType == "TIME_TRIAL")
end

function LobbyState.create(initial: { [string]: any }?): Lobby
	local src: { [string]: any } = if type(initial) == "table" then initial else {}
	local pw = sanitizePassword(src.password)
	local raceType: MenuFlow.RaceType = if type(src.raceType) == "string" and VALID_RACE_TYPES[src.raceType]
		then src.raceType :: MenuFlow.RaceType
		else "NORMAL_RACE"
	local diff: MenuFlow.Difficulty = if type(src.difficulty) == "string" and VALID_DIFFICULTIES[src.difficulty]
		then src.difficulty :: MenuFlow.Difficulty
		else "intermediate"
	local trackId = if type(src.trackId) == "string" and isPlayableTrack(src.trackId, raceType)
		then src.trackId
		else defaultTrackId(raceType)
	local laps = math.clamp(if type(src.laps) == "number" then math.floor(src.laps + 0.5) else 5, 1, 20)
	local maxPlayers =
		math.clamp(if type(src.maxPlayers) == "number" then math.floor(src.maxPlayers + 0.5) else 8, 2, 20)
	local aiRaw = if type(src.aiCount) == "number" then math.floor(src.aiCount + 0.5) else 3
	local aiCount = if raceType == "TIME_TRIAL"
		then 0
		elseif raceType == "FOLLOW_THE_LEADER" then math.clamp(aiRaw, RaceModeTuning.FTL_MIN_KARTS - 1, 11)
		else math.clamp(aiRaw, 0, 11)
	local hasPassword = #pw > 0
	local canRank = LobbyState.canBeRanked(raceType, hasPassword)
	local ranked = if canRank then (src.ranked ~= false) else false

	return {
		phase = "LOBBY",
		hostUserId = nil,
		preferredHostUserId = nil,
		settingsLocked = false,
		settings = {
			serverName = sanitizeServerName(src.serverName),
			trackId = trackId,
			laps = laps,
			difficulty = diff,
			raceType = raceType,
			maxPlayers = maxPlayers,
			aiCount = aiCount,
			reverse = src.reverse == true,
			hasPassword = hasPassword,
			ranked = ranked,
		},
		_password = pw,
		players = {},
		voting = {
			active = false,
			status = "IDLE",
			endsAtSec = 0,
			startedAtSec = 0,
			durationSec = VoteResolver.VOTING_TIMEOUT_SEC,
			fastStart = nil,
			candidates = {},
			votes = {},
			resolved = nil,
		},
		log = {},
		logSeq = 0,
	}
end

function LobbyState.addLog(state: Lobby, text: string)
	addLog(state, text)
end

-- `preAdmitted` admits a player who already passed the reserved-server registry check
-- (join token + password) before teleporting in; it still respects capacity and the vote lock.
function LobbyState.addPlayer(
	state: Lobby,
	userId: number,
	name: string,
	preAdmitted: boolean?,
	rank: number?,
	points: number?
): (LobbyPlayer, boolean)
	local existingIdx = findPlayerIndex(state, userId)
	if existingIdx ~= nil then
		local existing = state.players[existingIdx]
		existing.name = name
		if rank ~= nil then
			existing.rank = rank
		end
		if points ~= nil then
			existing.points = points
		end
		return existing, existing.admitted
	end

	local isFirst = (#state.players == 0 or state.hostUserId == nil)
	local hasSlot = countAdmitted(state) < state.settings.maxPlayers
	local hasRoom = hasSlot and not state.settingsLocked
	-- A teleport arrival already passed password & capacity checks in the registry; admit them
	-- as waiting for the next round if they arrive during voting/racing instead of locking them
	-- behind a stale password prompt.
	local preAdmittedDuringLock = preAdmitted == true and hasSlot and state.settingsLocked
	local canAdmitWithoutPw = isFirst
		or (not state.settings.hasPassword and hasRoom)
		or (preAdmitted == true and hasRoom)
		or preAdmittedDuringLock
	local player: LobbyPlayer = {
		userId = userId,
		name = name,
		kartId = defaultKartId(),
		ready = false,
		admitted = canAdmitWithoutPw,
		waitingInLobby = preAdmittedDuringLock,
		rank = rank,
		points = points,
	}
	table.insert(state.players, player)
	if isFirst then
		state.hostUserId = userId
	end
	-- The creator of a reserved server takes over hosting as soon as they arrive.
	if state.preferredHostUserId == userId and player.admitted then
		state.hostUserId = userId
	end
	if LobbyState.isTeamRaceType(state.settings.raceType) then
		local redCount, blueCount = 0, 0
		for _, p in ipairs(state.players) do
			if p.team == ArenaModeTuning.TEAM_RED then
				redCount += 1
			elseif p.team == ArenaModeTuning.TEAM_BLUE then
				blueCount += 1
			end
		end
		player.team = if redCount <= blueCount then ArenaModeTuning.TEAM_RED else ArenaModeTuning.TEAM_BLUE
	end
	if points ~= nil then
		addLog(state, string.format("%s (%s) joined the server.", name, RankingEngine.formatRankBadge(rank, points)))
	else
		addLog(state, string.format("%s joined the server.", name))
	end
	return player, player.admitted
end

-- A player who arrives while a match runs can only watch. Settings are locked then, which keeps addPlayer from
-- admitting anybody, so this admits them when the server has room and no password stands in the way (a
-- password server admits only teleport arrivals the registry already vetted, `preAdmitted`).
function LobbyState.admitSpectator(state: Lobby, userId: number, preAdmitted: boolean?): boolean
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false
	end
	local player = state.players[idx]
	if player.admitted then
		return true
	end
	if state.settings.hasPassword and preAdmitted ~= true then
		return false
	end
	if countAdmitted(state) >= state.settings.maxPlayers then
		return false
	end
	player.admitted = true
	return true
end

function LobbyState.setPlayerRanking(state: Lobby, userId: number, rank: number?, points: number?): boolean
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false
	end
	state.players[idx].rank = rank
	state.players[idx].points = points
	return true
end

local function electNextHost(state: Lobby): LobbyPlayer?
	-- Prefer an active (non-waiting, non-spectating) admitted player, then any active admitted
	-- player, then any admitted player, and finally the earliest remaining member.
	for _, p in ipairs(state.players) do
		if p.admitted and p.waitingInLobby ~= true and p.spectating ~= true then
			return p
		end
	end
	for _, p in ipairs(state.players) do
		if p.admitted and p.waitingInLobby ~= true then
			return p
		end
	end
	for _, p in ipairs(state.players) do
		if p.admitted then
			return p
		end
	end
	if #state.players > 0 then
		state.players[1].admitted = true
		return state.players[1]
	end
	return nil
end

function LobbyState.removePlayer(state: Lobby, userId: number): number?
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return state.hostUserId
	end
	local leaving = state.players[idx]
	table.remove(state.players, idx)
	state.voting.votes[userId] = nil
	if state.preferredHostUserId == userId then
		-- Once the creator leaves, do not let them hijack host back on rejoin.
		state.preferredHostUserId = nil
	end
	addLog(state, string.format("%s left the server.", leaving.name))
	if state.hostUserId == userId then
		state.hostUserId = nil
		local nextHost = electNextHost(state)
		if nextHost ~= nil then
			state.hostUserId = nextHost.userId
			if state.phase == "LOBBY" then
				nextHost.waitingInLobby = false
			end
			addLog(state, string.format("%s is now the host.", nextHost.name))
		end
	end
	-- Nobody left to select/vote: drop back to the lobby instead of launching an empty race.
	if state.phase == "VOTING" then
		local activeSelectors = 0
		for _, p in ipairs(state.players) do
			if p.admitted and p.waitingInLobby ~= true then
				activeSelectors += 1
			end
		end
		if activeSelectors == 0 then
			LobbyState.returnToLobby(state)
		end
	end
	return state.hostUserId
end

function LobbyState.kickPlayer(state: Lobby, actorUserId: number, targetUserId: number): (boolean, string?)
	if actorUserId ~= state.hostUserId then
		return false, "NOT_HOST"
	end
	if targetUserId == actorUserId then
		return false, "CANNOT_KICK_SELF"
	end
	local idx = findPlayerIndex(state, targetUserId)
	if idx == nil then
		return false, "NOT_IN_LOBBY"
	end
	local targetName = state.players[idx].name
	LobbyState.removePlayer(state, targetUserId)
	addLog(state, string.format("%s was kicked by the host.", targetName))
	return true, nil
end

function LobbyState.submitPassword(state: Lobby, userId: number, candidate: any): (boolean, string?)
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false, "NOT_IN_LOBBY"
	end
	local p = state.players[idx]
	if p.admitted then
		return true, nil
	end
	if state.settingsLocked or state.phase ~= "LOBBY" then
		return false, "LOCKED"
	end
	if countAdmitted(state) >= state.settings.maxPlayers then
		return false, "LOBBY_FULL"
	end
	-- A registry-applied lobby has no plaintext to compare against: never admit on an empty match.
	if state.settings.hasPassword and #state._password == 0 then
		return false, "WRONG_PASSWORD"
	end
	local candStr = if type(candidate) == "string" then candidate else ""
	if candStr ~= state._password then
		return false, "WRONG_PASSWORD"
	end
	p.admitted = true
	addLog(state, string.format("%s joined the room.", p.name))
	return true, nil
end

-- Applies a sanitized settings patch. Returns (anyChanged, raceSettingsChanged).
local function applyPatch(state: Lobby, patch: { [string]: any }): (boolean, boolean)
	local changed = false
	local raceSettingsChanged = false
	if patch.serverName ~= nil then
		local name = sanitizeServerName(patch.serverName)
		if name ~= state.settings.serverName then
			state.settings.serverName = name
			changed = true
		end
	end
	local patchRaceType: string = if type(patch.raceType) == "string" and VALID_RACE_TYPES[patch.raceType]
		then patch.raceType
		else state.settings.raceType
	if patch.trackId ~= nil and type(patch.trackId) == "string" and isPlayableTrack(patch.trackId, patchRaceType) then
		if state.settings.trackId ~= patch.trackId then
			state.settings.trackId = patch.trackId
			raceSettingsChanged = true
		end
	end
	if patch.laps ~= nil and type(patch.laps) == "number" then
		local laps = math.clamp(math.floor(patch.laps + 0.5), 1, 20)
		if state.settings.laps ~= laps then
			state.settings.laps = laps
			raceSettingsChanged = true
		end
	end
	if patch.difficulty ~= nil and type(patch.difficulty) == "string" and VALID_DIFFICULTIES[patch.difficulty] then
		if state.settings.difficulty ~= patch.difficulty then
			state.settings.difficulty = patch.difficulty :: MenuFlow.Difficulty
			raceSettingsChanged = true
		end
	end
	if patch.raceType ~= nil and type(patch.raceType) == "string" and VALID_RACE_TYPES[patch.raceType] then
		if state.settings.raceType ~= patch.raceType then
			state.settings.raceType = patch.raceType :: MenuFlow.RaceType
			raceSettingsChanged = true
		end
	end
	if patch.maxPlayers ~= nil and type(patch.maxPlayers) == "number" then
		local maxPlayers = math.clamp(math.floor(patch.maxPlayers + 0.5), 2, 20)
		if state.settings.maxPlayers ~= maxPlayers then
			state.settings.maxPlayers = maxPlayers
			changed = true
		end
	end
	if patch.aiCount ~= nil and type(patch.aiCount) == "number" then
		local ai = math.clamp(math.floor(patch.aiCount + 0.5), 0, 11)
		if state.settings.aiCount ~= ai then
			state.settings.aiCount = ai
			raceSettingsChanged = true
		end
	end
	if patch.reverse ~= nil and type(patch.reverse) == "boolean" then
		if state.settings.reverse ~= patch.reverse then
			state.settings.reverse = patch.reverse
			raceSettingsChanged = true
		end
	end
	-- the track list follows the mode: switching to / from an arena mode swaps in a fitting track
	if not isPlayableTrack(state.settings.trackId, state.settings.raceType) then
		state.settings.trackId = defaultTrackId(state.settings.raceType)
		raceSettingsChanged = true
	end
	if state.settings.raceType == "TIME_TRIAL" then
		state.settings.aiCount = 0
	elseif state.settings.raceType == "FOLLOW_THE_LEADER" then
		-- Leader + at least one more AI so the field is >= 3 karts even with one human (race_setup_screen.cpp:L225-L227)
		local floorAi = RaceModeTuning.FTL_MIN_KARTS - 1
		local ftlCap = math.max(floorAi, maxAiFor(state.settings.maxPlayers))
		local clamped = math.clamp(state.settings.aiCount, floorAi, ftlCap)
		if clamped ~= state.settings.aiCount then
			state.settings.aiCount = clamped
			raceSettingsChanged = true
		end
	else
		local cap = maxAiFor(state.settings.maxPlayers)
		if state.settings.aiCount > cap then
			state.settings.aiCount = cap
			raceSettingsChanged = true
		end
	end
	if patch.password ~= nil then
		local pw = sanitizePassword(patch.password)
		if pw ~= state._password or (#pw > 0) ~= state.settings.hasPassword then
			changed = true
		end
		state._password = pw
		state.settings.hasPassword = (#pw > 0)
	end
	local canRank = LobbyState.canBeRanked(state.settings.raceType, state.settings.hasPassword)
	local nextRanked = if canRank
		then (if type(patch.ranked) == "boolean" then patch.ranked else state.settings.ranked)
		else false
	if nextRanked ~= state.settings.ranked then
		state.settings.ranked = nextRanked
		changed = true
	end
	if LobbyState.isTeamRaceType(state.settings.raceType) then
		local redCount, blueCount = 0, 0
		for _, p in ipairs(state.players) do
			if p.team == ArenaModeTuning.TEAM_RED then
				redCount += 1
			elseif p.team == ArenaModeTuning.TEAM_BLUE then
				blueCount += 1
			end
		end
		for _, p in ipairs(state.players) do
			if p.team ~= ArenaModeTuning.TEAM_RED and p.team ~= ArenaModeTuning.TEAM_BLUE then
				if redCount <= blueCount then
					p.team = ArenaModeTuning.TEAM_RED
					redCount += 1
				else
					p.team = ArenaModeTuning.TEAM_BLUE
					blueCount += 1
				end
			end
		end
	else
		for _, p in ipairs(state.players) do
			p.team = nil
		end
	end
	return changed or raceSettingsChanged, raceSettingsChanged
end

function LobbyState.updateSettings(state: Lobby, actorUserId: number, patch: { [string]: any }): (boolean, string?)
	if actorUserId ~= state.hostUserId then
		return false, "NOT_HOST"
	end
	if state.settingsLocked or state.phase ~= "LOBBY" then
		return false, "LOCKED"
	end
	if type(patch) ~= "table" then
		return false, "INVALID_PATCH"
	end

	local anyChanged, raceSettingsChanged = applyPatch(state, patch)
	if anyChanged then
		addLog(state, "The server configuration was changed.")
	end
	if raceSettingsChanged then
		for _, p in ipairs(state.players) do
			if p.userId ~= state.hostUserId then
				p.ready = false
			end
		end
	end
	return true, nil
end

-- "Create Server" (create_server_screen.cpp): the creator becomes host of an idle lobby and its
-- settings are replaced. Allowed only while nobody else is in the room (or the creator already hosts).
function LobbyState.createServer(state: Lobby, userId: number, settings: { [string]: any }): (boolean, string?)
	if state.phase ~= "LOBBY" or state.settingsLocked then
		return false, "LOCKED"
	end
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false, "NOT_IN_LOBBY"
	end
	if state.hostUserId ~= userId and countAdmitted(state) > 1 then
		return false, "NOT_HOST"
	end
	state.hostUserId = userId
	state.players[idx].admitted = true
	applyPatch(state, settings)
	for _, p in ipairs(state.players) do
		p.ready = false
	end
	addLog(state, string.format("%s created the server.", state.players[idx].name))
	return true, nil
end

-- Applies the registry entry of a reserved server on the first arrival (settings were chosen on the
-- Create Server screen of another Roblox server). The plaintext password never reaches this server:
-- arrivals were already verified against the hash before they teleported.
function LobbyState.applyServerConfig(state: Lobby, cfg: { [string]: any }, hostUserId: number?)
	applyPatch(state, cfg)
	state._password = ""
	state.settings.hasPassword = cfg.hasPassword == true
	state.settings.ranked = if LobbyState.canBeRanked(state.settings.raceType, state.settings.hasPassword)
		then (cfg.ranked ~= false)
		else false
	state.preferredHostUserId = hostUserId
end

function LobbyState.isTeamRaceType(raceType: MenuFlow.RaceType?): boolean
	return raceType == "SOCCER" or raceType == "CAPTURE_THE_FLAG"
end

function LobbyState.setPlayerTeam(state: Lobby, userId: number, team: any): (boolean, string?)
	if not LobbyState.isTeamRaceType(state.settings.raceType) then
		return false, "NOT_TEAM_MODE"
	end
	local selecting = state.phase == "VOTING" and state.voting.active
	if state.phase ~= "LOBBY" and not selecting then
		return false, "LOCKED"
	end
	if state.settingsLocked and not selecting then
		return false, "LOCKED"
	end
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false, "NOT_IN_LOBBY"
	end
	local player = state.players[idx]
	if not player.admitted then
		return false, "NOT_ADMITTED"
	end
	local targetTeam: number
	if team == "TOGGLE" then
		targetTeam = if player.team == ArenaModeTuning.TEAM_RED
			then ArenaModeTuning.TEAM_BLUE
			else ArenaModeTuning.TEAM_RED
	elseif team == ArenaModeTuning.TEAM_RED or team == ArenaModeTuning.TEAM_BLUE then
		targetTeam = team
	else
		return false, "INVALID_TEAM"
	end
	player.team = targetTeam
	return true, nil
end

function LobbyState.setPlayerKart(state: Lobby, userId: number, kartId: any): (boolean, string?)
	local selecting = state.phase == "VOTING" and state.voting.active
	if state.phase ~= "LOBBY" and not selecting then
		return false, "LOCKED"
	end
	if state.settingsLocked and not selecting then
		return false, "LOCKED"
	end
	local idx = findPlayerIndex(state, userId)
	if idx == nil or not state.players[idx].admitted then
		return false, "NOT_ADMITTED"
	end
	if type(kartId) ~= "string" or not isPlayableKart(kartId) then
		return false, "INVALID_KART"
	end
	state.players[idx].kartId = kartId
	return true, nil
end

function LobbyState.setPlayerReady(state: Lobby, userId: number, ready: boolean): (boolean, string?)
	if state.settingsLocked or state.phase ~= "LOBBY" then
		return false, "LOCKED"
	end
	local idx = findPlayerIndex(state, userId)
	if idx == nil or not state.players[idx].admitted then
		return false, "NOT_ADMITTED"
	end
	local newReady = (ready == true)
	if state.players[idx].ready ~= newReady then
		state.players[idx].ready = newReady
		addLog(state, string.format("%s is %s.", state.players[idx].name, if newReady then "ready" else "not ready"))
	end
	return true, nil
end

-- The host starts the race; guests must be ready (the host starting counts as the host being ready).
function LobbyState.canStart(state: Lobby, actorUserId: number): (boolean, string?)
	if actorUserId ~= state.hostUserId then
		return false, "NOT_HOST"
	end
	if state.phase ~= "LOBBY" or state.settingsLocked then
		return false, "ALREADY_STARTED"
	end
	local admittedCount = 0
	for _, p in ipairs(state.players) do
		if p.admitted then
			admittedCount += 1
			if not p.ready and p.userId ~= state.hostUserId then
				return false, "PLAYERS_NOT_READY"
			end
		end
	end
	if admittedCount == 0 then
		return false, "NO_PLAYERS"
	end
	return true, nil
end

function LobbyState.startRace(state: Lobby, actorUserId: number): (boolean, MenuFlow.SessionConfig?, string?)
	local ok, reason = LobbyState.canStart(state, actorUserId)
	if not ok then
		return false, nil, reason
	end
	state.settingsLocked = true
	state.phase = "RACING"
	local cfg = MenuFlow.sanitizeSessionConfig({
		playMode = "ONLINE",
		raceType = state.settings.raceType,
		trackId = state.settings.trackId,
		kartId = defaultKartId(),
		difficulty = state.settings.difficulty,
		laps = state.settings.laps,
		aiCount = state.settings.aiCount,
		reverse = state.settings.reverse,
	})
	return true, cfg, nil
end

local function buildPlayableTrackCandidates(raceType: string?): { string }
	local out: { string } = {}
	for _, entry in ipairs(MenuFlow.tracksFor(raceType)) do
		table.insert(out, entry.id)
	end
	-- Last, so the deterministic tiebreak (earliest candidate) never prefers it over a real track.
	table.insert(out, MenuFlow.RANDOM_TRACK_ID)
	return out
end

-- Kart selection and track voting share one window, like STK (server_lobby.cpp:L2099, L2155).
function LobbyState.beginVoting(
	state: Lobby,
	actorUserId: number,
	nowSec: number,
	durationSec: number?
): (boolean, string?)
	local ok, reason = LobbyState.canStart(state, actorUserId)
	if not ok then
		return false, reason
	end
	local duration = durationSec or VoteResolver.VOTING_TIMEOUT_SEC
	state.settingsLocked = true
	state.phase = "VOTING"
	state.voting.active = true
	state.voting.status = "SELECTING"
	state.voting.startedAtSec = nowSec
	state.voting.durationSec = duration
	state.voting.endsAtSec = nowSec + duration
	state.voting.fastStart = nil
	state.voting.candidates = buildPlayableTrackCandidates(state.settings.raceType)
	table.clear(state.voting.votes)
	state.voting.resolved = nil
	for _, p in ipairs(state.players) do
		p.waitingInLobby = false
	end
	addLog(state, "Voting has started. Pick a kart and vote for a track!")
	return true, nil
end

function LobbyState.retractVote(state: Lobby, userId: number): boolean
	if state.phase ~= "VOTING" or not state.voting.active then
		return false
	end
	if state.voting.votes[userId] ~= nil then
		state.voting.votes[userId] = nil
		return true
	end
	return false
end

-- ported from src/network/protocols/server_lobby.cpp:L4345-L4385 (STK 1.5 rev 18627):
-- Kart Select -> Back returns the player to the Lobby Room without disconnecting them.
function LobbyState.clientBackToLobby(state: Lobby, userId: number): (boolean, string?)
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false, "NOT_IN_LOBBY"
	end
	if state.phase ~= "VOTING" or not state.voting.active then
		return true, nil
	end
	local player = state.players[idx]
	if userId == state.hostUserId then
		LobbyState.returnToLobby(state)
		addLog(state, string.format("%s returned to the lobby.", player.name))
		return true, "HOST_RETURNED"
	end
	player.ready = false
	player.waitingInLobby = true
	state.voting.votes[userId] = nil
	addLog(state, string.format("%s returned to the lobby.", player.name))
	local activeSelectors = 0
	for _, p in ipairs(state.players) do
		if p.admitted and p.waitingInLobby ~= true then
			activeSelectors += 1
		end
	end
	if activeSelectors == 0 then
		LobbyState.returnToLobby(state)
	end
	return true, "PLAYER_RETURNED"
end

-- `isVotable(trackId, raceType)` lets the server accept a track that is not in the candidate list yet (an add-on
-- picked straight from the catalog: AddonService lists it first); an accepted one joins the candidates, before the
-- trailing random entry so the deterministic tiebreak still never prefers it.
function LobbyState.submitVote(
	state: Lobby,
	userId: number,
	rawVote: { [string]: any },
	isVotable: ((trackId: string, raceType: string) -> boolean)?
): (boolean, string?)
	if state.phase ~= "VOTING" or not state.voting.active then
		return false, "NOT_VOTING"
	end
	local idx = findPlayerIndex(state, userId)
	if idx == nil or not state.players[idx].admitted then
		return false, "NOT_ADMITTED"
	end
	if type(rawVote) ~= "table" then
		return false, "INVALID_VOTE"
	end
	if
		type(rawVote.trackId) == "string"
		and table.find(state.voting.candidates, rawVote.trackId) == nil
		and isVotable ~= nil
		and isVotable(rawVote.trackId, state.settings.raceType)
	then
		local randomAt = table.find(state.voting.candidates, MenuFlow.RANDOM_TRACK_ID)
		table.insert(state.voting.candidates, randomAt or (#state.voting.candidates + 1), rawVote.trackId)
	end
	local trackId = if type(rawVote.trackId) == "string"
			and table.find(state.voting.candidates, rawVote.trackId) ~= nil
		then rawVote.trackId
		else state.settings.trackId
	local laps = VoteResolver.sanitizeLaps(rawVote.laps, state.settings.laps)
	local rev = if type(rawVote.reverse) == "boolean" then rawVote.reverse else state.settings.reverse

	state.voting.votes[userId] = {
		trackId = trackId,
		laps = laps,
		reverse = rev,
	}
	return true, nil
end

local function trackDisplayName(trackId: string): string
	local entry = trackEntryFor(trackId)
	return if entry ~= nil then entry.name else trackId
end

local function finishVoting(
	state: Lobby,
	winner: VoteChoice,
	outcome: string,
	rng: (number) -> number
): MenuFlow.SessionConfig
	local trackId = winner.trackId
	if trackId == MenuFlow.RANDOM_TRACK_ID then
		trackId = MenuFlow.pickRandomTrackId(function(n: number): number
			return rng(n) + 1
		end, state.settings.raceType)
	end
	state.settings.trackId = trackId
	state.settings.laps = winner.laps
	state.settings.reverse = winner.reverse
	state.voting.active = false
	state.voting.status = "RESOLVED"
	state.voting.fastStart = nil
	state.voting.resolved = { trackId = trackId, laps = winner.laps, reverse = winner.reverse }
	state.phase = "RACING"
	addLog(
		state,
		string.format(
			"%s wins the vote (%d lap%s%s).",
			trackDisplayName(trackId),
			winner.laps,
			if winner.laps == 1 then "" else "s",
			if winner.reverse then ", reverse" else ""
		)
	)
	if outcome == "UNANIMOUS" then
		addLog(state, "Unanimous vote - starting the race!")
	end
	return MenuFlow.sanitizeSessionConfig({
		playMode = "ONLINE",
		raceType = state.settings.raceType,
		trackId = trackId,
		kartId = defaultKartId(),
		difficulty = state.settings.difficulty,
		laps = winner.laps,
		aiCount = state.settings.aiCount,
		reverse = winner.reverse,
	})
end

-- Re-evaluates the vote. Call after every vote, join, leave and on each server tick. Returns the
-- session config once the vote resolves (and moves the lobby to RACING), otherwise nil.
--   * Votes of players who left (or were never admitted) are dropped first.
--   * When every admitted player voted the identical {trackId, laps, reverse} and more than 5 s are
--     left, the countdown is clamped to 5 s (OpenKart addition, see docs/divergences.md).
--   * If the votes stop being unanimous inside that window, the previous countdown resumes.
--   * Otherwise STK's rules apply (VoteResolver.pickWinner).
function LobbyState.evaluateVoting(state: Lobby, nowSec: number, rng: ((number) -> number)?): MenuFlow.SessionConfig?
	if state.phase ~= "VOTING" or not state.voting.active then
		return nil
	end
	local rngFn = rng or defaultRng
	local voting = state.voting

	local ordered: { VoteChoice } = {}
	local admittedCount = 0
	for _, p in ipairs(state.players) do
		if p.admitted and p.waitingInLobby ~= true then
			admittedCount += 1
			local vote = voting.votes[p.userId]
			if vote ~= nil then
				table.insert(ordered, vote)
			end
		end
	end
	for uid in pairs(voting.votes) do
		local idx = findPlayerIndex(state, uid)
		if idx == nil or not state.players[idx].admitted or state.players[idx].waitingInLobby == true then
			voting.votes[uid] = nil
		end
	end

	local unanimous = VoteResolver.unanimous(ordered, admittedCount)
	local fast = voting.fastStart
	if unanimous ~= nil then
		if fast == nil and voting.endsAtSec - nowSec > VoteResolver.UNANIMOUS_FAST_START_SEC then
			voting.fastStart = { resumeEndsAtSec = voting.endsAtSec }
			voting.endsAtSec = nowSec + VoteResolver.UNANIMOUS_FAST_START_SEC
			voting.status = "UNANIMOUS"
			addLog(state, "Unanimous vote - starting in 5...")
		end
	elseif fast ~= nil then
		voting.endsAtSec = fast.resumeEndsAtSec
		voting.fastStart = nil
		voting.status = "SELECTING"
		addLog(state, "The votes changed. Fast start cancelled.")
	end

	local votingOver = nowSec >= voting.endsAtSec
	local winner: VoteChoice? = nil
	local outcome: string? = nil
	if voting.fastStart ~= nil then
		-- The majority early-end is suppressed so the 5 s countdown is always honoured.
		if votingOver and unanimous ~= nil then
			winner = unanimous
			outcome = "UNANIMOUS"
		end
	else
		local defaultVote: VoteChoice = {
			trackId = state.settings.trackId,
			laps = state.settings.laps,
			reverse = state.settings.reverse,
		}
		if votingOver and #ordered == 0 then
			-- server_lobby.cpp:L2028-L2080 default vote: random track with its default lap count.
			local pickedTrack = MenuFlow.pickRandomTrackId(function(n: number): number
				return rngFn(n) + 1
			end, state.settings.raceType)
			local entry = trackEntryFor(pickedTrack)
			defaultVote = {
				trackId = pickedTrack,
				laps = if entry ~= nil then math.clamp(entry.defaultLaps, 1, 20) else state.settings.laps,
				reverse = false,
			}
		end
		local ratio = (voting.endsAtSec - nowSec) / math.max(voting.durationSec, 0.001)
		winner, outcome = VoteResolver.pickWinner(ordered, admittedCount, ratio, votingOver, defaultVote, rngFn)
	end

	if winner == nil then
		return nil
	end
	return finishVoting(state, winner, outcome or "TIMEOUT", rngFn)
end

function LobbyState.returnToLobby(state: Lobby): ()
	state.phase = "LOBBY"
	state.settingsLocked = false
	state.voting.active = false
	state.voting.status = "IDLE"
	state.voting.fastStart = nil
	state.voting.resolved = nil
	table.clear(state.voting.votes)
	for _, p in ipairs(state.players) do
		p.ready = false
		p.waitingInLobby = false
		p.spectating = false
	end
	if LobbyState.isTeamRaceType(state.settings.raceType) then
		local redCount, blueCount = 0, 0
		for _, p in ipairs(state.players) do
			if p.team == ArenaModeTuning.TEAM_RED then
				redCount += 1
			elseif p.team == ArenaModeTuning.TEAM_BLUE then
				blueCount += 1
			end
		end
		for _, p in ipairs(state.players) do
			if p.team ~= ArenaModeTuning.TEAM_RED and p.team ~= ArenaModeTuning.TEAM_BLUE then
				if redCount <= blueCount then
					p.team = ArenaModeTuning.TEAM_RED
					redCount += 1
				else
					p.team = ArenaModeTuning.TEAM_BLUE
					blueCount += 1
				end
			end
		end
	else
		for _, p in ipairs(state.players) do
			p.team = nil
		end
	end
	if #state.players > 0 and (state.hostUserId == nil or findPlayerIndex(state, state.hostUserId) == nil) then
		local nextHost = electNextHost(state)
		if nextHost ~= nil then
			state.hostUserId = nextHost.userId
			addLog(state, string.format("%s is now the host.", nextHost.name))
		end
	end
end

-- Puts a player back in the lobby room while the match runs on without them (online AFK check). The next vote
-- includes them again (beginVoting / returnToLobby clear waitingInLobby).
function LobbyState.benchPlayer(state: Lobby, userId: number): boolean
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false
	end
	local player = state.players[idx]
	player.ready = false
	player.waitingInLobby = true
	player.spectating = false
	addLog(state, string.format("%s was returned to the lobby for being AFK.", player.name))
	return true
end

-- Marks a player as watching the running match (or back among the racers). Returns false for an unknown player.
function LobbyState.setSpectating(state: Lobby, userId: number, on: boolean): boolean
	local idx = findPlayerIndex(state, userId)
	if idx == nil then
		return false
	end
	state.players[idx].spectating = on
	return true
end

function LobbyState.getPublicSnapshot(state: Lobby, nowSec: number?): PublicLobbySnapshot
	local playersCopy: { LobbyPlayer } = table.create(#state.players)
	local voteOrder: { number } = {}
	for i, p in ipairs(state.players) do
		playersCopy[i] = {
			userId = p.userId,
			name = p.name,
			kartId = p.kartId,
			ready = p.ready,
			admitted = p.admitted,
			waitingInLobby = p.waitingInLobby == true,
			spectating = p.spectating == true,
			team = p.team,
			rank = p.rank,
			points = p.points,
		}
		if p.admitted and state.voting.votes[p.userId] ~= nil then
			table.insert(voteOrder, p.userId)
		end
	end
	local votesCopy: { [number]: VoteChoice } = {}
	for uid, v in pairs(state.voting.votes) do
		votesCopy[uid] = { trackId = v.trackId, laps = v.laps, reverse = v.reverse }
	end
	local rem = if state.voting.active and nowSec ~= nil
		then math.max(0, math.ceil(state.voting.endsAtSec - nowSec))
		else 0
	local logCopy: { LogEntry } = table.create(#state.log)
	for i, entry in ipairs(state.log) do
		logCopy[i] = { seq = entry.seq, text = entry.text }
	end
	return {
		phase = state.phase,
		hostUserId = state.hostUserId,
		settingsLocked = state.settingsLocked,
		settings = {
			serverName = state.settings.serverName,
			trackId = state.settings.trackId,
			laps = state.settings.laps,
			difficulty = state.settings.difficulty,
			raceType = state.settings.raceType,
			maxPlayers = state.settings.maxPlayers,
			aiCount = state.settings.aiCount,
			reverse = state.settings.reverse,
			hasPassword = state.settings.hasPassword,
			ranked = state.settings.ranked,
		},
		players = playersCopy,
		voting = {
			active = state.voting.active,
			status = state.voting.status,
			endsAtSec = state.voting.endsAtSec,
			remainingSec = rem,
			durationSec = state.voting.durationSec,
			fastStart = state.voting.fastStart ~= nil,
			candidates = table.clone(state.voting.candidates),
			votes = votesCopy,
			voteOrder = voteOrder,
			resolved = state.voting.resolved,
		},
		log = logCopy,
	}
end

return table.freeze(LobbyState)
