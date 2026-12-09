--!strict
-- src/shared/net/VoteResolver.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/network/protocols/server_lobby.cpp:L3276-L3440 (STK 1.5 rev 18627):
-- ServerLobby::handleAllVotes and ServerLobby::findMajorityValue.
-- Pure Luau (zero Roblox API) so the track-voting rules are unit-testable under lune.
--
-- OpenKart-original addition (docs/divergences.md "Unanimous 5 s fast-start"): `unanimous` is used
-- by LobbyState.evaluateVoting to clamp the countdown; upstream has no such rule.

export type VoteChoice = {
	trackId: string,
	laps: number,
	reverse: boolean,
}

export type Outcome = "MAJORITY" | "TIMEOUT" | "DEFAULT"

local VoteResolver = {}

-- server_config.hpp:L169-L170 (voting-timeout, default 30.0 s).
VoteResolver.VOTING_TIMEOUT_SEC = 30.0
-- server_lobby.cpp:L3281 (majority is only evaluated in the last 35 % of the voting window).
VoteResolver.MAJORITY_WINDOW_RATIO = 0.35
-- server_lobby.cpp:L3358 (every one of track/laps/reverse needs a rate strictly above 0.5).
VoteResolver.MAJORITY_RATE = 0.5
-- OpenKart-original (not in STK): countdown a unanimous vote is clamped to.
VoteResolver.UNANIMOUS_FAST_START_SEC = 5.0
-- server_lobby.cpp:L3212-L3215 (a laps value of 0 or above 20 is reset to 3).
VoteResolver.RESET_LAPS = 3
VoteResolver.MAX_LAPS = 20

-- std::map iteration order: strings lexicographic, numbers ascending, false before true.
local function keyLess(a: any, b: any): boolean
	if type(a) == "boolean" and type(b) == "boolean" then
		return (not a) and b
	end
	return a < b
end

-- Port of findMajorityValue (:L3408-L3440). Among the choices with the highest count, one is picked
-- uniformly using reservoir sampling; `rng(n)` returns an integer in [0, n-1] (STK RandomGenerator::get).
-- Returns the winning key and its rate (count / curPlayers), or (nil, 0) for an empty table.
function VoteResolver.findMajorityValue(
	counts: { [any]: number },
	curPlayers: number,
	rng: (number) -> number
): (any?, number)
	local keys: { any } = {}
	for k in pairs(counts) do
		table.insert(keys, k)
	end
	if #keys == 0 then
		return nil, 0
	end
	table.sort(keys, keyLess)

	local maxVotes = 0
	local best: any = keys[1]
	local bestCount = 1
	for _, k in ipairs(keys) do
		local c = counts[k]
		if c > maxVotes then
			maxVotes = c
			best = k
			bestCount = 1
		elseif c == maxVotes then
			bestCount += 1
			if rng(bestCount) == 0 then
				maxVotes = c
				best = k
			end
		end
	end
	return best, counts[best] / math.max(curPlayers, 1)
end

-- STK handlePlayerVote (:L3212-L3215): laps of 0 or above 20 become 3. OpenKart also rounds.
function VoteResolver.sanitizeLaps(raw: any, fallback: number): number
	local laps = if type(raw) == "number" then math.floor(raw + 0.5) else fallback
	if laps < 1 or laps > VoteResolver.MAX_LAPS then
		return VoteResolver.RESET_LAPS
	end
	return laps
end

-- The single shared choice when `admittedCount` players have all voted and every triple is equal.
function VoteResolver.unanimous(votes: { VoteChoice }, admittedCount: number): VoteChoice?
	if admittedCount < 1 or #votes ~= admittedCount then
		return nil
	end
	local first = votes[1]
	for i = 2, #votes do
		local v = votes[i]
		if v.trackId ~= first.trackId or v.laps ~= first.laps or v.reverse ~= first.reverse then
			return nil
		end
	end
	return { trackId = first.trackId, laps = first.laps, reverse = first.reverse }
end

-- Port of handleAllVotes (:L3276-L3404).
--   votes          ordered votes of players still present (STK: map ordered by host id)
--   curPlayers     number of non-AI players that count towards the rate (:L3309-L3318)
--   remainingRatio remaining voting time / max voting time
--   votingOver     remaining voting time <= 0
--   defaultVote    used with no votes at timeout (:L3299-L3306)
--   allowMajority  false suppresses the early majority end (used while a unanimous fast-start runs)
-- Returns (winner, outcome), or (nil, nil) while voting must continue.
function VoteResolver.pickWinner(
	votes: { VoteChoice },
	curPlayers: number,
	remainingRatio: number,
	votingOver: boolean,
	defaultVote: VoteChoice,
	rng: (number) -> number,
	allowMajority: boolean?
): (VoteChoice?, Outcome?)
	-- :L3281-L3284 nothing resolves before the last 35 % of the window.
	if remainingRatio > VoteResolver.MAJORITY_WINDOW_RATIO then
		return nil, nil
	end

	-- :L3299-L3307
	if #votes == 0 then
		if votingOver then
			return defaultVote, "DEFAULT"
		end
		return nil, nil
	end

	local trackCounts: { [any]: number } = {}
	local lapCounts: { [any]: number } = {}
	local reverseCounts: { [any]: number } = {}
	for _, v in ipairs(votes) do
		trackCounts[v.trackId] = (trackCounts[v.trackId] or 0) + 1
		lapCounts[v.laps] = (lapCounts[v.laps] or 0) + 1
		reverseCounts[v.reverse] = (reverseCounts[v.reverse] or 0) + 1
	end

	local topTrackRaw, tracksRate = VoteResolver.findMajorityValue(trackCounts, curPlayers, rng)
	local topLapsRaw, lapsRate = VoteResolver.findMajorityValue(lapCounts, curPlayers, rng)
	local topReverseRaw, reversesRate = VoteResolver.findMajorityValue(reverseCounts, curPlayers, rng)
	local topTrack = topTrackRaw :: string
	local topLaps = topLapsRaw :: number
	local topReverse = topReverseRaw :: boolean

	-- :L3356-L3381 early end when all three rates are a strict majority.
	if
		allowMajority ~= false
		and tracksRate > VoteResolver.MAJORITY_RATE
		and lapsRate > VoteResolver.MAJORITY_RATE
		and reversesRate > VoteResolver.MAJORITY_RATE
	then
		for _, v in ipairs(votes) do
			if v.trackId == topTrack and v.laps == topLaps and v.reverse == topReverse then
				return v, "MAJORITY"
			end
		end
		-- No vote matches every majority choice: keep waiting unless time is up (:L3369-L3377).
		if not votingOver then
			return nil, nil
		end
		return votes[1], "MAJORITY"
	end

	-- :L3382-L3401 timeout: closest lap count among votes for the top track.
	if votingOver then
		local diff = math.huge
		local closest = votes[1]
		for _, v in ipairs(votes) do
			local d = math.abs(v.laps - topLaps)
			if v.trackId == topTrack and d < diff then
				closest = v
				diff = d
			end
		end
		return closest, "TIMEOUT"
	end
	return nil, nil
end

-- ported from tracks_screen.cpp:L69-L96 (STK 1.5 rev 18627): clicking another player's row in the
-- vote list copies their { trackId, laps, reverse }. Clicking your own row or an unvoted row is a no-op.
function VoteResolver.copyVote(votes: { [number]: VoteChoice }, localUserId: number, targetUserId: number): VoteChoice?
	if targetUserId == localUserId then
		return nil
	end
	local target = votes[targetUserId]
	if target == nil then
		return nil
	end
	return {
		trackId = target.trackId,
		laps = VoteResolver.sanitizeLaps(target.laps, VoteResolver.RESET_LAPS),
		reverse = target.reverse == true,
	}
end

return table.freeze(VoteResolver)
