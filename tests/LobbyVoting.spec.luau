--!strict
-- tests/LobbyVoting.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Deterministic tests of the lobby voting state machine: STK majority/timeout picker
-- (server_lobby.cpp:L3276-L3440) plus OpenKart's unanimous 5 s fast-start.

local AddonCatalog = require("../src/shared/addons/AddonCatalog")
local AddonRegistry = require("../src/shared/addons/AddonRegistry")
local CatalogData = require("../src/shared/menu/CatalogData")
local LobbyState = require("../src/shared/net/LobbyState")
local MenuFlow = require("../src/shared/menu/MenuFlow")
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

local function assertNear(actual: number, expected: number, msg: string)
	if math.abs(actual - expected) > 1e-6 then
		error(string.format("%s (expected %s, got %s)", msg, tostring(expected), tostring(actual)), 2)
	end
end

-- rng(n) -> integer in [0, n-1]. `keepFirst` never replaces the first tie candidate (rng(n>=2) ~= 0);
-- `takeLast` always replaces it, so the last tied key (in std::map order) wins.
local function keepFirst(_: number): number
	return 1
end
local function takeLast(_: number): number
	return 0
end

local playable: { string } = {}
for _, entry in ipairs(CatalogData.tracks) do
	if entry.playable then
		table.insert(playable, entry.id)
	end
end
assert(#playable >= 3, "need three playable tracks for the voting tests")
local trackA, trackB, trackC = playable[1], playable[2], playable[3]

local DURATION = 30.0

-- A lobby with `count` ready players (userIds 1..count, host 1), voting started at t = 0.
local function votingLobby(count: number): LobbyState.Lobby
	local lobby = LobbyState.create()
	for uid = 1, count do
		LobbyState.addPlayer(lobby, uid, "P" .. tostring(uid))
		LobbyState.setPlayerReady(lobby, uid, true)
	end
	local ok = LobbyState.beginVoting(lobby, 1, 0.0, DURATION)
	assert(ok, "beginVoting failed")
	return lobby
end

local function vote(lobby: LobbyState.Lobby, uid: number, trackId: string, laps: number, reverse: boolean)
	local ok, reason = LobbyState.submitVote(lobby, uid, { trackId = trackId, laps = laps, reverse = reverse })
	assert(ok, "submitVote failed: " .. tostring(reason))
end

local tests = {}

table.insert(tests, {
	name = "3 players voting different tracks: no early end, the full timer runs out, valid winner picked",
	fn = function()
		local lobby = votingLobby(3)
		vote(lobby, 1, trackA, 3, false)
		vote(lobby, 2, trackB, 3, false)
		vote(lobby, 3, trackC, 3, false)
		for _, t in { 0.0, 10.0, 19.0, 25.0, 29.9 } do
			assertTrue(LobbyState.evaluateVoting(lobby, t, keepFirst) == nil, "must not resolve at t=" .. tostring(t))
		end
		assertNear(lobby.voting.endsAtSec, DURATION, "no clamp for a split vote")
		assertTrue(lobby.voting.fastStart == nil, "no fast-start for a split vote")
		assertEqual(lobby.phase, "VOTING", "still voting before the timeout")

		local cfg = LobbyState.evaluateVoting(lobby, DURATION, keepFirst)
		assertTrue(cfg ~= nil, "must resolve at the timeout")
		local won = (cfg :: any).trackId
		assertTrue(won == trackA or won == trackB or won == trackC, "winner must be one of the voted tracks")
		-- 1/3 each: keepFirst keeps the first std::map key (lexicographically smallest)
		local smallest = trackA
		for _, id in { trackB, trackC } do
			if id < smallest then
				smallest = id
			end
		end
		assertEqual(won, smallest, "tie among tracks resolves through the injected rng")
		assertEqual(lobby.phase, "RACING", "lobby moves to RACING")
		assertEqual(lobby.voting.status, "RESOLVED", "voting resolved")
	end,
})

table.insert(tests, {
	name = "3 players voting the same track, laps and direction: countdown clamps to 5.0 s and fires at t + 5",
	fn = function()
		local lobby = votingLobby(3)
		vote(lobby, 1, trackA, 4, true)
		vote(lobby, 2, trackA, 4, true)
		assertTrue(LobbyState.evaluateVoting(lobby, 2.0, keepFirst) == nil, "two of three votes are not enough")
		assertNear(lobby.voting.endsAtSec, DURATION, "no clamp until everyone voted")
		vote(lobby, 3, trackA, 4, true)

		assertTrue(LobbyState.evaluateVoting(lobby, 2.0, keepFirst) == nil, "must not start instantly")
		assertNear(lobby.voting.endsAtSec, 7.0, "countdown clamps to now + 5.0")
		assertEqual(lobby.voting.status, "UNANIMOUS", "status announces the unanimous vote")
		local snap = LobbyState.getPublicSnapshot(lobby, 2.0)
		assertTrue(snap.voting.fastStart, "snapshot exposes the fast-start")
		assertEqual(snap.voting.status, "UNANIMOUS", "snapshot status")
		assertEqual(snap.voting.remainingSec, 5, "snapshot remaining time is 5")

		for _, t in { 3.0, 6.0, 6.9 } do
			assertTrue(LobbyState.evaluateVoting(lobby, t, keepFirst) == nil, "no early launch at t=" .. tostring(t))
		end
		local cfg = LobbyState.evaluateVoting(lobby, 7.0, keepFirst)
		assertTrue(cfg ~= nil, "race starts at t + 5")
		assertEqual((cfg :: any).trackId, trackA, "unanimous track")
		assertEqual((cfg :: any).laps, 4, "unanimous laps")
		assertEqual((cfg :: any).reverse, true, "unanimous reverse")
		assertEqual(lobby.phase, "RACING", "lobby moves to RACING")
	end,
})

table.insert(tests, {
	name = "same track but different lap counts: does not trigger the 5 s autostart",
	fn = function()
		local lobby = votingLobby(3)
		vote(lobby, 1, trackA, 3, false)
		vote(lobby, 2, trackA, 3, false)
		vote(lobby, 3, trackA, 5, false)
		assertTrue(LobbyState.evaluateVoting(lobby, 1.0, keepFirst) == nil, "must not resolve")
		assertNear(lobby.voting.endsAtSec, DURATION, "countdown is not clamped")
		assertTrue(lobby.voting.fastStart == nil, "no fast-start")
		assertEqual(lobby.voting.status, "SELECTING", "still selecting")
		assertTrue(LobbyState.evaluateVoting(lobby, 8.0, keepFirst) == nil, "still waiting after 5 s")
		assertEqual(lobby.phase, "VOTING", "phase unchanged")
	end,
})

table.insert(tests, {
	name = "a player changing their vote during the 5 s window cancels the fast-start cleanly",
	fn = function()
		local lobby = votingLobby(3)
		for uid = 1, 3 do
			vote(lobby, uid, trackA, 3, false)
		end
		assertTrue(LobbyState.evaluateVoting(lobby, 1.0, keepFirst) == nil, "fast-start begins")
		assertNear(lobby.voting.endsAtSec, 6.0, "clamped to 1 + 5")

		vote(lobby, 3, trackB, 3, false)
		assertTrue(LobbyState.evaluateVoting(lobby, 3.0, keepFirst) == nil, "cancel must not resolve")
		assertNear(lobby.voting.endsAtSec, DURATION, "original countdown resumes")
		assertTrue(lobby.voting.fastStart == nil, "fast-start cleared")
		assertEqual(lobby.voting.status, "SELECTING", "status back to selecting")
		assertTrue(
			LobbyState.evaluateVoting(lobby, 6.5, keepFirst) == nil,
			"no early launch after the cancelled window"
		)
		assertEqual(lobby.phase, "VOTING", "still voting")

		-- Agreeing again restarts a fresh 5 s window from the original countdown
		vote(lobby, 3, trackA, 3, false)
		assertTrue(LobbyState.evaluateVoting(lobby, 7.0, keepFirst) == nil, "second fast-start begins")
		assertNear(lobby.voting.endsAtSec, 12.0, "second clamp is now + 5")
		assertTrue(LobbyState.evaluateVoting(lobby, 11.9, keepFirst) == nil, "still counting")
		assertTrue(LobbyState.evaluateVoting(lobby, 12.0, keepFirst) ~= nil, "launches at the second window end")
	end,
})

table.insert(tests, {
	name = "dissenting player disconnects leaving the rest unanimous: 5 s autostart triggers immediately",
	fn = function()
		local lobby = votingLobby(3)
		vote(lobby, 1, trackA, 3, false)
		vote(lobby, 2, trackA, 3, false)
		vote(lobby, 3, trackB, 3, true)
		assertTrue(LobbyState.evaluateVoting(lobby, 1.0, keepFirst) == nil, "split vote waits")
		assertNear(lobby.voting.endsAtSec, DURATION, "no clamp while split")

		LobbyState.removePlayer(lobby, 3)
		assertTrue(LobbyState.evaluateVoting(lobby, 2.0, keepFirst) == nil, "leaving does not launch instantly")
		assertNear(lobby.voting.endsAtSec, 7.0, "the remaining unanimous players clamp to now + 5")
		assertEqual(lobby.voting.status, "UNANIMOUS", "status announces the unanimous vote")
		local cfg = LobbyState.evaluateVoting(lobby, 7.0, keepFirst)
		assertTrue(cfg ~= nil, "race starts 5 s after the disconnect")
		assertEqual((cfg :: any).trackId, trackA, "remaining players' track")
	end,
})

table.insert(tests, {
	name = "a solo player fast-starts in 5 s once their vote is locked in",
	fn = function()
		local lobby = votingLobby(1)
		assertTrue(LobbyState.evaluateVoting(lobby, 0.0, keepFirst) == nil, "no vote yet")
		assertNear(lobby.voting.endsAtSec, DURATION, "no clamp without a vote")
		vote(lobby, 1, trackB, 2, false)
		assertTrue(LobbyState.evaluateVoting(lobby, 3.0, keepFirst) == nil, "waits 5 s")
		assertNear(lobby.voting.endsAtSec, 8.0, "clamped to now + 5")
		assertTrue(LobbyState.evaluateVoting(lobby, 8.0, keepFirst) ~= nil, "starts at t + 5")
	end,
})

table.insert(tests, {
	name = "unanimity with 5 s or less left needs no clamp and resolves through STK's majority rule",
	fn = function()
		local lobby = votingLobby(2)
		vote(lobby, 1, trackA, 3, false)
		vote(lobby, 2, trackA, 3, false)
		local cfg = LobbyState.evaluateVoting(lobby, 26.0, keepFirst)
		assertTrue(cfg ~= nil, "resolves immediately when only 4 s remain")
		assertTrue(lobby.voting.fastStart == nil, "no fast-start was needed")
		assertEqual((cfg :: any).trackId, trackA, "voted track")
	end,
})

table.insert(tests, {
	name = "STK majority early-end only happens in the last 35% of the window",
	fn = function()
		local lobby = votingLobby(3)
		vote(lobby, 1, trackA, 3, false)
		vote(lobby, 2, trackA, 3, false)
		vote(lobby, 3, trackB, 3, false)
		assertTrue(LobbyState.evaluateVoting(lobby, 10.0, keepFirst) == nil, "too early (67% left)")
		assertTrue(LobbyState.evaluateVoting(lobby, 19.4, keepFirst) == nil, "still above 35% (35.3% left)")
		local cfg = LobbyState.evaluateVoting(lobby, 19.6, keepFirst)
		assertTrue(cfg ~= nil, "2 of 3 agree on track, laps and direction: ends early")
		assertEqual((cfg :: any).trackId, trackA, "majority track")
		assertTrue(lobby.voting.endsAtSec == DURATION, "majority end does not touch the countdown")
	end,
})

table.insert(tests, {
	name = "timeout picks the vote for the top track whose laps are closest to the lap winner",
	fn = function()
		local lobby = votingLobby(3)
		vote(lobby, 1, trackA, 3, false)
		vote(lobby, 2, trackA, 10, false)
		vote(lobby, 3, trackB, 4, false)
		-- laps 3/4/10 tie 1-1-1; takeLast picks the last tied key (10), so A's 10-lap vote is closest
		assertTrue(LobbyState.evaluateVoting(lobby, 29.0, takeLast) == nil, "no majority on laps")
		local cfg = LobbyState.evaluateVoting(lobby, DURATION, takeLast)
		assertTrue(cfg ~= nil, "resolves at the timeout")
		assertEqual((cfg :: any).trackId, trackA, "top track")
		assertEqual((cfg :: any).laps, 10, "closest lap vote to the lap winner")

		local lobby2 = votingLobby(3)
		vote(lobby2, 1, trackA, 3, false)
		vote(lobby2, 2, trackA, 10, false)
		vote(lobby2, 3, trackB, 4, false)
		local cfg2 = LobbyState.evaluateVoting(lobby2, DURATION, keepFirst)
		assertEqual((cfg2 :: any).laps, 3, "keepFirst makes 3 laps the winner")
	end,
})

table.insert(tests, {
	name = "no votes at the timeout uses the default vote: random track with its default laps",
	fn = function()
		local lobby = votingLobby(2)
		assertTrue(LobbyState.evaluateVoting(lobby, 29.9, keepFirst) == nil, "waits for the timeout")
		local cfg = LobbyState.evaluateVoting(lobby, DURATION, keepFirst)
		assertTrue(cfg ~= nil, "resolves at the timeout")
		assertEqual((cfg :: any).trackId, trackB, "rng index 1 (zero-based) picks the second playable track")
		local defaultLaps = 0
		for _, entry in ipairs(CatalogData.tracks) do
			if entry.id == trackB then
				defaultLaps = entry.defaultLaps
			end
		end
		assertEqual((cfg :: any).laps, defaultLaps, "track default laps")
		assertEqual((cfg :: any).reverse, false, "default direction")
	end,
})

table.insert(tests, {
	name = "players joining mid-vote are not admitted and do not block or break unanimity",
	fn = function()
		local lobby = votingLobby(2)
		local late, admitted = LobbyState.addPlayer(lobby, 99, "Late")
		assertTrue(not admitted and not late.admitted, "joiner waits for the next race")
		vote(lobby, 1, trackA, 3, false)
		vote(lobby, 2, trackA, 3, false)
		local ok, reason = LobbyState.submitVote(lobby, 99, { trackId = trackA, laps = 3, reverse = false })
		assertTrue(not ok and reason == "NOT_ADMITTED", "non-admitted players cannot vote")
		assertTrue(LobbyState.evaluateVoting(lobby, 1.0, keepFirst) == nil, "fast-start begins")
		assertNear(lobby.voting.endsAtSec, 6.0, "unanimity ignores the waiting joiner")
	end,
})

table.insert(tests, {
	name = "kart choice stays changeable during voting and vote laps follow STK's reset rule",
	fn = function()
		local lobby = votingLobby(1)
		local kartId = lobby.players[1].kartId
		local ok = LobbyState.setPlayerKart(lobby, 1, kartId)
		assertTrue(ok, "kart select is allowed while voting")
		local badOk, badReason = LobbyState.setPlayerKart(lobby, 1, "not_a_kart")
		assertTrue(not badOk and badReason == "INVALID_KART", "unknown kart rejected")

		vote(lobby, 1, trackA, 0, false)
		assertEqual(lobby.voting.votes[1].laps, VoteResolver.RESET_LAPS, "0 laps resets to 3")
		vote(lobby, 1, trackA, 25, false)
		assertEqual(lobby.voting.votes[1].laps, VoteResolver.RESET_LAPS, "more than 20 laps resets to 3")
		vote(lobby, 1, trackA, 20, false)
		assertEqual(lobby.voting.votes[1].laps, 20, "20 laps is valid")
	end,
})

table.insert(tests, {
	name = "findMajorityValue ports the reservoir tie-break and std::map key order",
	fn = function()
		local counts = { alpha = 2, beta = 2, gamma = 1 }
		local keep, rate = VoteResolver.findMajorityValue(counts, 4, keepFirst)
		assertEqual(keep, "alpha", "first key in map order kept")
		assertNear(rate, 0.5, "rate = count / players")
		local last = VoteResolver.findMajorityValue(counts, 4, takeLast)
		assertEqual(last, "beta", "rng 0 replaces with the later tied key")
		local boolCounts = { [true] = 1, [false] = 1 }
		assertEqual(VoteResolver.findMajorityValue(boolCounts, 2, keepFirst), false, "false sorts before true")
		local none, noneRate = VoteResolver.findMajorityValue({}, 3, keepFirst)
		assertTrue(none == nil and noneRate == 0, "empty table has no majority")
	end,
})

table.insert(tests, {
	name = "returnToLobby clears the fast-start and a new vote starts from a clean state",
	fn = function()
		local lobby = votingLobby(1)
		vote(lobby, 1, trackA, 3, false)
		LobbyState.evaluateVoting(lobby, 1.0, keepFirst)
		assertTrue(lobby.voting.fastStart ~= nil, "fast-start active")
		LobbyState.returnToLobby(lobby)
		assertEqual(lobby.voting.status, "IDLE", "idle after returning")
		assertTrue(lobby.voting.fastStart == nil, "fast-start cleared")
		assertTrue(LobbyState.setPlayerReady(lobby, 1, true), "ready again")
		assertTrue(LobbyState.beginVoting(lobby, 1, 100.0, DURATION), "can vote again")
		assertNear(lobby.voting.endsAtSec, 100.0 + DURATION, "fresh countdown")
		assertEqual(
			MenuFlow.RANDOM_TRACK_ID,
			lobby.voting.candidates[#lobby.voting.candidates],
			"random is a candidate"
		)
	end,
})

table.insert(tests, {
	name = "an add-on track nobody pre-listed is voted in via the catalog and survives sanitising",
	fn = function()
		local lobby = votingLobby(2)
		local id = "addon_vote_demo"
		local entry = AddonCatalog.normalizeEntry({
			id = id,
			type = "track",
			name = "Vote Demo",
			modelAssetId = "9",
			revision = 1,
		}) :: any
		assertTrue(entry ~= nil, "catalog entry normalises")
		assertTrue(table.find(lobby.voting.candidates, id) == nil, "not a candidate before the vote")

		-- Without the server hook the vote falls back to the lobby's current track (the old behaviour).
		local okPlain = LobbyState.submitVote(lobby, 1, { trackId = id, laps = 3, reverse = false })
		assertTrue(okPlain, "plain vote accepted")
		assertTrue(lobby.voting.votes[1].trackId ~= id, "unlisted add-on is ignored without the hook")

		local calls = 0
		local function isVotable(trackId: string, raceType: string): boolean
			calls += 1
			if trackId ~= id then
				return false
			end
			AddonRegistry.registerTrack(entry, 3) -- what AddonService.listCatalogTrack does server-side
			for _, e in ipairs(MenuFlow.tracksFor(raceType)) do
				if e.id == trackId then
					return true
				end
			end
			return false
		end
		assertTrue(LobbyState.submitVote(lobby, 1, { trackId = id, laps = 3, reverse = false }, isVotable), "vote ok")
		assertTrue(LobbyState.submitVote(lobby, 2, { trackId = id, laps = 3, reverse = false }, isVotable), "vote ok")
		assertEqual(lobby.voting.votes[1].trackId, id, "add-on vote kept")
		assertEqual(calls, 1, "hook consulted once; the second voter finds it already a candidate")
		local count = 0
		for _, c in ipairs(lobby.voting.candidates) do
			if c == id then
				count += 1
			end
		end
		assertEqual(count, 1, "joined the candidates once")
		assertEqual(
			lobby.voting.candidates[#lobby.voting.candidates],
			MenuFlow.RANDOM_TRACK_ID,
			"random stays the last candidate"
		)
		assertTrue(
			LobbyState.submitVote(lobby, 2, { trackId = "addon_bogus", laps = 3, reverse = false }, isVotable),
			"bogus vote still accepted as a fallback vote"
		)
		assertTrue(lobby.voting.votes[2].trackId ~= "addon_bogus", "an id the hook rejects is never a candidate")

		vote(lobby, 2, id, 3, false)
		local cfg = LobbyState.evaluateVoting(lobby, 1.0, keepFirst)
		assertTrue(cfg == nil, "fast-start is a countdown, not instant")
		local resolved = LobbyState.evaluateVoting(lobby, 100.0, keepFirst)
		assertTrue(resolved ~= nil, "resolves")
		assertEqual((resolved :: any).trackId, id, "the add-on wins the unanimous vote")
		assertEqual(
			MenuFlow.sanitizeSessionConfig({ trackId = id, raceType = "NORMAL_RACE" }).trackId,
			id,
			"listed add-on is not replaced by the default track"
		)
		AddonRegistry.unregister(id)
	end,
})

return tests
