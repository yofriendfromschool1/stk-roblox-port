--!strict
-- src/shared/race/modes/GrandPrix.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/config/stk_config.cpp:L711-L736 (getAllScores), src/race/race_manager.cpp:L547-L598,
-- L829-L911, L1055-L1081 (STK 1.5 rev 18627)
-- Pure Grand Prix bookkeeping: cumulative score/time per kart, GP ranks, next-race grid order.

local RaceModeTuning = require("./RaceModeTuning")

export type TrackEntry = {
	trackId: string,
	laps: number,
	reverse: boolean,
}

export type CupDef = {
	id: string,
	name: string,
	tracks: { TrackEntry },
}

export type KartStatus = {
	id: string,
	score: number,
	lastScore: number,
	overallTime: number,
	lastTime: number,
	gpRank: number,
}

export type RaceResult = {
	id: string,
	position: number, -- final race position, 1-based (FTL: leader is 1 and scores 0)
	time: number,
}

export type State = {
	cup: CupDef,
	trackIndex: number, -- 1-based index of the race being run / next to run
	isFtl: boolean,
	karts: { KartStatus }, -- in grid order (FTL leader stays at index 1)
	racesFinished: number,
}

local GrandPrix = {}

-- ported from STKConfig::getAllScores (stk_config.cpp:L711-L736). Returns scores per position (1-based,
-- position 1 first). The extra zero element mirrors `sorted_score_increase.resize(num_karts+1)`.
function GrandPrix.getAllScores(numKarts: number): { number }
	local scores: { number } = {}
	if numKarts <= 0 then
		return scores
	end
	assert(numKarts <= RaceModeTuning.MAX_KARTS, "numKarts exceeds m_max_karts")
	local sorted: { number } = table.create(numKarts + 1, 0)
	for i = 1, numKarts do
		sorted[i] = RaceModeTuning.GP_POINTS[i]
	end
	sorted[numKarts + 1] = 0
	table.sort(sorted)
	-- Everything here is 1-based, so C++ sorted[k] is sorted[k + 1] and C++ all[i] is scores[i + 1].
	scores[numKarts] = sorted[1]
	for j = numKarts - 1, 1, -1 do
		-- C++ (0-based i = j - 1): all[i] = all[i+1] + sorted[num_karts - i]
		scores[j] = scores[j + 1] + sorted[numKarts - j + 2]
	end
	return scores
end

-- Points for a race position. FTL: the leader (position 1) gets 0 and positions 2.. use scores for N-1 karts
-- (src/modes/follow_the_leader.cpp:L63, L100-L108). Other modes: src/modes/world_with_rank.cpp:L220-L225.
function GrandPrix.scoreForPosition(numKarts: number, position: number, isFtl: boolean): number
	if isFtl then
		if position == 1 then
			return 0
		end
		return GrandPrix.getAllScores(numKarts - 1)[position - 1] or 0
	end
	return GrandPrix.getAllScores(numKarts)[position] or 0
end

function GrandPrix.create(cup: CupDef, kartIds: { string }, isFtl: boolean): State
	local karts: { KartStatus } = {}
	for _, id in kartIds do
		table.insert(karts, { id = id, score = 0, lastScore = 0, overallTime = 0, lastTime = 0, gpRank = 0 })
	end
	return {
		cup = cup,
		trackIndex = 1,
		isFtl = isFtl,
		karts = karts,
		racesFinished = 0,
	}
end

function GrandPrix.currentTrack(state: State): TrackEntry?
	return state.cup.tracks[state.trackIndex]
end

function GrandPrix.isFinished(state: State): boolean
	return state.racesFinished >= #state.cup.tracks
end

local function findKart(state: State, id: string): KartStatus?
	for _, k in state.karts do
		if k.id == id then
			return k
		end
	end
	return nil
end

-- RaceManager::kartFinishedRace (race_manager.cpp:L1055-L1081): score += points(position), time accumulates.
function GrandPrix.recordRace(state: State, results: { RaceResult })
	local n = #state.karts
	for _, r in results do
		local k = findKart(state, r.id)
		if k then
			k.lastScore = k.score
			k.score += GrandPrix.scoreForPosition(n, r.position, state.isFtl)
			k.overallTime += r.time
			k.lastTime = r.time
		end
	end
	state.racesFinished += 1
	state.trackIndex = math.min(state.racesFinished + 1, #state.cup.tracks + 1)
	GrandPrix.computeRanks(state)
end

-- computeGPRanksData::SortData::operator< (race_manager.cpp:L837-L846): score descending, then time ascending
-- (FTL: time descending). Insertion order breaks remaining ties. FTL leader (index 1) is excluded (rank -1).
function GrandPrix.computeRanks(state: State): { KartStatus }
	local start = if state.isFtl then 2 else 1
	if state.isFtl and state.karts[1] then
		state.karts[1].gpRank = -1
	end
	local entries: { { kart: KartStatus, order: number } } = {}
	for i = start, #state.karts do
		table.insert(entries, { kart = state.karts[i], order = i })
	end
	local isFtl = state.isFtl
	table.sort(entries, function(a, b)
		if a.kart.score ~= b.kart.score then
			return a.kart.score > b.kart.score
		end
		if a.kart.overallTime ~= b.kart.overallTime then
			if isFtl then
				return a.kart.overallTime > b.kart.overallTime
			end
			return a.kart.overallTime < b.kart.overallTime
		end
		return a.order < b.order
	end)
	local ranked: { KartStatus } = {}
	for i, e in entries do
		e.kart.gpRank = i - 1 -- 0-based like m_gp_rank
		table.insert(ranked, e.kart)
	end
	return ranked
end

-- RaceManager::startNextRace sort (race_manager.cpp:L571-L598): ascending by KartStatus::operator<
-- (race_manager.hpp:L357-L361): lower score first, ties -> larger overall time first. The FTL leader keeps slot 1.
-- Returns kart ids in the new grid order and applies it to state.karts.
function GrandPrix.nextGridOrder(state: State): { string }
	local offset = if state.isFtl then 1 else 0
	local head: { KartStatus } = {}
	local tail: { { kart: KartStatus, order: number } } = {}
	for i, k in state.karts do
		if i <= offset then
			table.insert(head, k)
		else
			table.insert(tail, { kart = k, order = i })
		end
	end
	table.sort(tail, function(a, b)
		if a.kart.score ~= b.kart.score then
			return a.kart.score < b.kart.score
		end
		if a.kart.overallTime ~= b.kart.overallTime then
			return a.kart.overallTime > b.kart.overallTime
		end
		return a.order < b.order
	end)
	local out: { KartStatus } = {}
	local ids: { string } = {}
	for _, k in head do
		table.insert(out, k)
		table.insert(ids, k.id)
	end
	for _, e in tail do
		table.insert(out, e.kart)
		table.insert(ids, e.kart.id)
	end
	state.karts = out
	return ids
end

-- Final podium: top three by GP rank (FTL leader excluded).
function GrandPrix.podium(state: State): { KartStatus }
	local ranked = GrandPrix.computeRanks(state)
	local top: { KartStatus } = {}
	for i = 1, math.min(3, #ranked) do
		table.insert(top, ranked[i])
	end
	return top
end

return table.freeze(GrandPrix)
