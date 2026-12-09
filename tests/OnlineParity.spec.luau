--!strict
-- tests/OnlineParity.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Deterministic Lune tests for STK 1.5 (rev 18627) online parity:
--   a) Click-to-copy vote copies { trackId, laps, reverse } and triggers 5s unanimous autostart
--   b) Back-arrow navigation (TrackVote -> KartSelect -> LobbyRoom -> Hub) never kicks the player
--   c) Ranked / Unranked server flag propagation, mode/password enforcement, and points updates

local LobbyState = require("../src/shared/net/LobbyState")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local RankingEngine = require("../src/shared/ranking/RankingEngine")
local RankingStoreCore = require("../src/shared/ranking/RankingStoreCore")
local VoteResolver = require("../src/shared/net/VoteResolver")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s (expected %s, got %s)", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function makeSessionFallbackBackend()
	local clk = 100.0
	local backend: RankingStoreCore.Backend = {
		getDataStore = function(_name: string)
			error("Studio access to APIs is not allowed")
		end,
		getOrderedDataStore = function(_name: string)
			error("Studio access to APIs is not allowed")
		end,
		clock = function()
			return clk
		end,
		epochTime = function()
			return 1700000000
		end,
		wait = function(_sec: number)
			error("should not wait on permanent Studio API error")
		end,
		warnOnce = function(_msg: string) end,
	}
	return backend
end

local tests = {}

table.insert(tests, {
	name = "Click-to-copy vote copies { trackId, laps, reverse } and triggers 5s unanimous autostart",
	fn = function()
		local lobby = LobbyState.create({ raceType = "NORMAL_RACE" })
		LobbyState.addPlayer(lobby, 101, "Host")
		LobbyState.addPlayer(lobby, 202, "Guest")
		LobbyState.setPlayerReady(lobby, 202, true)
		local okBegin = LobbyState.beginVoting(lobby, 101, 0.0, 30.0)
		assertTrue(okBegin, "voting begins")

		local targetTrack = lobby.voting.candidates[2]
		assertTrue(targetTrack ~= nil, "second candidate exists")
		local okVote = LobbyState.submitVote(lobby, 202, {
			trackId = targetTrack,
			laps = 5,
			reverse = true,
		})
		assertTrue(okVote, "guest submits vote")
		assertTrue(LobbyState.evaluateVoting(lobby, 2.0) == nil, "cannot start with 1 of 2 votes")

		-- Clicking own row or unvoted row is a no-op
		assertTrue(VoteResolver.copyVote(lobby.voting.votes, 101, 101) == nil, "clicking own row is nil")
		assertTrue(VoteResolver.copyVote(lobby.voting.votes, 101, 999) == nil, "clicking unvoted row is nil")

		-- Host clicks Guest's row in live votes panel
		local copied = VoteResolver.copyVote(lobby.voting.votes, 101, 202)
		assertTrue(copied ~= nil, "copied vote returned")
		assertEqual((copied :: any).trackId, targetTrack, "copied trackId matches")
		assertEqual((copied :: any).laps, 5, "copied laps matches")
		assertEqual((copied :: any).reverse, true, "copied reverse matches")

		assertTrue(LobbyState.submitVote(lobby, 101, copied :: any), "host submits copied vote")
		assertTrue(LobbyState.evaluateVoting(lobby, 2.0) == nil, "unanimous fast-start waits 5s")
		assertEqual(lobby.voting.status, "UNANIMOUS", "status becomes UNANIMOUS")
		assertTrue(math.abs(lobby.voting.endsAtSec - 7.0) < 1e-6, "countdown clamped to now + 5.0")

		local cfg = LobbyState.evaluateVoting(lobby, 7.0)
		assertTrue(cfg ~= nil, "race launches at 7.0")
		assertEqual((cfg :: any).trackId, targetTrack, "winning track matches copied vote")
		assertEqual((cfg :: any).laps, 5, "winning laps matches copied vote")
		assertEqual((cfg :: any).reverse, true, "winning reverse matches copied vote")
	end,
})

table.insert(tests, {
	name = "Back-arrow navigation (TrackVote -> KartSelect -> LobbyRoom -> Hub) keeps player connected",
	fn = function()
		-- 1) Client MenuFlow transitions
		local menu = MenuFlow.create()
		MenuFlow.openOnlineHub(menu)
		MenuFlow.openLobby(menu)
		MenuFlow.beginOnlineSelection(menu)
		assertEqual(menu.screen, "KART", "voting opens KART")
		assertTrue(menu.onlineSelection, "onlineSelection active")

		MenuFlow.openOnlineTracks(menu)
		assertEqual(menu.screen, "ONLINE_TRACKS", "confirmKart opens ONLINE_TRACKS")

		MenuFlow.back(menu)
		assertEqual(menu.screen, "KART", "back from TrackVote returns to KartSelect")
		assertTrue(menu.onlineSelection, "still in onlineSelection on KartSelect")

		MenuFlow.back(menu)
		assertEqual(menu.screen, "LOBBY", "back from KartSelect returns to LobbyRoom")
		assertTrue(not menu.onlineSelection, "onlineSelection cleared on LobbyRoom")

		MenuFlow.back(menu)
		assertEqual(menu.screen, "ONLINE_HUB", "back from LobbyRoom returns to OnlineHub")

		-- 2) Server-side retractVote + non-host clientBackToLobby without disconnecting or stalling
		local lobby = LobbyState.create({ raceType = "NORMAL_RACE" })
		LobbyState.addPlayer(lobby, 101, "Host")
		LobbyState.addPlayer(lobby, 202, "GuestA")
		LobbyState.addPlayer(lobby, 303, "GuestB")
		LobbyState.setPlayerReady(lobby, 202, true)
		LobbyState.setPlayerReady(lobby, 303, true)
		assertTrue(LobbyState.beginVoting(lobby, 101, 0.0, 30.0), "voting started")

		local cand = lobby.voting.candidates[1]
		LobbyState.submitVote(lobby, 101, { trackId = cand, laps = 3, reverse = false })
		LobbyState.submitVote(lobby, 202, { trackId = cand, laps = 3, reverse = false })
		LobbyState.submitVote(lobby, 303, { trackId = cand, laps = 3, reverse = false })
		assertTrue(LobbyState.evaluateVoting(lobby, 1.0) == nil, "all 3 unanimous")
		assertEqual(lobby.voting.status, "UNANIMOUS", "UNANIMOUS active")

		-- GuestB backs out from TrackVote -> KartSelect (RETRACT_VOTE)
		assertTrue(LobbyState.retractVote(lobby, 303), "retractVote removes GuestB vote")
		assertTrue(LobbyState.evaluateVoting(lobby, 2.0) == nil, "fast-start cancelled")
		assertEqual(lobby.voting.status, "SELECTING", "back to SELECTING")
		assertEqual(#lobby.players, 3, "all 3 players still in server")

		-- GuestB backs out from KartSelect -> LobbyRoom (BACK_TO_LOBBY)
		local okBack, backReason = LobbyState.clientBackToLobby(lobby, 303)
		assertTrue(okBack and backReason == "PLAYER_RETURNED", "non-host returned to lobby")
		assertEqual(#lobby.players, 3, "GuestB is still in server roster (not kicked)")
		assertEqual(lobby.phase, "VOTING", "remaining players keep voting")
		assertTrue(LobbyState.evaluateVoting(lobby, 3.0) == nil, "remaining 2 players now unanimous")
		assertEqual(lobby.voting.status, "UNANIMOUS", "GuestB waiting in lobby does not stall remaining voters")

		-- Host backs out from KartSelect -> LobbyRoom (cancels voting cleanly, keeps all 3 players)
		local okHostBack, hostReason = LobbyState.clientBackToLobby(lobby, 101)
		assertTrue(okHostBack and hostReason == "HOST_RETURNED", "host returned to lobby")
		assertEqual(lobby.phase, "LOBBY", "voting cancelled cleanly")
		assertEqual(#lobby.players, 3, "all 3 players still connected")
	end,
})

table.insert(tests, {
	name = "Ranked flag enforces public race modes, short-circuits Studio API errors, and skips Unranked updates",
	fn = function()
		-- Public Normal Race defaults to Ranked, passworded or non-race modes force Unranked
		local pub = LobbyState.create({ serverName = "Ranked Hub", raceType = "NORMAL_RACE" })
		assertTrue(pub.settings.ranked == true, "public Normal Race defaults to ranked")
		LobbyState.addPlayer(pub, 101, "Host")

		assertTrue(LobbyState.updateSettings(pub, 101, { ranked = false }), "host can toggle Unranked")
		assertTrue(pub.settings.ranked == false, "ranked toggled false")
		assertTrue(LobbyState.updateSettings(pub, 101, { ranked = true }), "host can toggle Ranked back on")
		assertTrue(pub.settings.ranked == true, "ranked toggled true")

		assertTrue(LobbyState.updateSettings(pub, 101, { raceType = "CAPTURE_THE_FLAG" }), "switch to CTF")
		assertTrue(pub.settings.ranked == false, "CTF forces ranked = false")

		local priv =
			LobbyState.create({ serverName = "Priv Hub", raceType = "NORMAL_RACE", password = "pw123", ranked = true })
		assertTrue(priv.settings.ranked == false, "passworded server forces ranked = false")

		-- End-to-end RankingEngine + RankingStoreCore (instant Studio fallback, no retry wait)
		local store = RankingStoreCore.new(makeSessionFallbackBackend())
		local participants: { RankingEngine.RaceParticipant } = {
			{ userId = 101, displayName = "Host", isAI = false, isEliminated = false, timeSec = 72.0 },
			{ userId = 202, displayName = "Guest", isAI = false, isEliminated = false, timeSec = 78.0 },
		}

		local okRanked, _, humans = RankingEngine.isMatchEligible({
			isOnline = true,
			isRanked = true,
			hasPassword = false,
			raceType = "NORMAL_RACE",
			participants = participants,
		})
		assertTrue(okRanked and #humans == 2, "Ranked >=2-human public race is eligible")

		local res = store:commitRace(humans, false, 1700000100)
		assertEqual(res.storageMode, "session", "Studio API-disabled falls back immediately to session")
		assertEqual(#res.deltas, 2, "both humans received deltas")
		assertTrue(res.deltas[1].newPoints > res.deltas[1].oldPoints, "winner gained points")
		assertTrue(res.deltas[2].newPoints < res.deltas[2].oldPoints, "loser lost points")

		local lb = store:getLeaderboard(101, "Host", false)
		assertEqual(#lb.entries, 2, "leaderboard populated")
		assertEqual(lb.entries[1].userId, 101, "winner is #1 on leaderboard")

		-- Unranked match never alters ratings
		local okUnranked, unrankedReason = RankingEngine.isMatchEligible({
			isOnline = true,
			isRanked = false,
			hasPassword = false,
			raceType = "NORMAL_RACE",
			participants = participants,
		})
		assertTrue(not okUnranked and unrankedReason == "UNRANKED_SERVER", "Unranked race rejected")
		local lbAfter = store:getLeaderboard(101, "Host", false)
		assertEqual(lbAfter.entries[1].points, lb.entries[1].points, "Unranked race does not alter points")
	end,
})

return tests
