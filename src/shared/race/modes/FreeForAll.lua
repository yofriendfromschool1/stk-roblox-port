--!strict
-- src/shared/race/modes/FreeForAll.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/free_for_all.cpp:L34-L121 (clock, kartHit, handleScoreInServer, ranking) (STK 1.5 rev 18627)
-- Timed / hit-limited arena deathmatch. Scoring (handleScoreInServer, :L115-L121): the hitter gains +1; a
-- self-hit or a hit with no known hitter costs the victim 1 point. The victim of another kart's hit loses nothing.

local ArenaModeTuning = require("./ArenaModeTuning")

export type Config = {
	timeLimit: number?, -- seconds (counts down); nil = no time target
	hitLimit: number?, -- 0 / nil disables the hit limit (server_config.hpp:L293-L296)
}

export type State = {
	config: Config,
	ids: { string },
	scores: { [string]: number },
	eliminated: { [string]: boolean },
	humans: { [string]: boolean },
	tick: number,
	raceOver: boolean,
}

export type Event = {
	kind: "score" | "raceOver",
	id: string?,
	score: number?,
	order: { string }?,
}

local FreeForAll = {}

local TPS = ArenaModeTuning.TICKS_PER_SECOND

function FreeForAll.create(ids: { string }, humanIds: { string }?, config: Config): State
	local scores: { [string]: number } = {}
	for _, id in ids do
		scores[id] = 0
	end
	local humans: { [string]: boolean } = {}
	local humanList: { string } = humanIds or {}
	for _, id in humanList do
		humans[id] = true
	end
	return {
		config = config,
		ids = table.clone(ids),
		scores = scores,
		eliminated = {},
		humans = humans,
		tick = 0,
		raceOver = false,
	}
end

-- free_for_all.cpp:L115-L121. Returns the changed kart id and its new score.
function FreeForAll.applyHit(scores: { [string]: number }, victimId: string, hitterId: string?): (string, number)
	if hitterId == nil or hitterId == victimId then
		scores[victimId] = (scores[victimId] or 0) + ArenaModeTuning.FFA_SCORE_SELF_HIT
		return victimId, scores[victimId]
	end
	scores[hitterId] = (scores[hitterId] or 0) + ArenaModeTuning.FFA_SCORE_HIT
	return hitterId, scores[hitterId]
end

local function topScore(state: State): number
	local best = -math.huge
	for _, id in state.ids do
		if not state.eliminated[id] then
			best = math.max(best, state.scores[id])
		end
	end
	return best
end

-- Best first; eliminated karts are forced to the bottom (free_for_all.cpp update: score = INT_MIN). Ties keep
-- the world kart order.
function FreeForAll.ranking(state: State): { string }
	local order = table.clone(state.ids)
	local index: { [string]: number } = {}
	for i, id in state.ids do
		index[id] = i
	end
	table.sort(order, function(a: string, b: string): boolean
		local sa = if state.eliminated[a] then ArenaModeTuning.ELIMINATED_SCORE else state.scores[a]
		local sb = if state.eliminated[b] then ArenaModeTuning.ELIMINATED_SCORE else state.scores[b]
		if sa ~= sb then
			return sa > sb
		end
		return index[a] < index[b]
	end)
	return order
end

-- time left in seconds when a time target exists, else elapsed seconds
function FreeForAll.clock(state: State): number
	local elapsed = state.tick / TPS
	if state.config.timeLimit ~= nil then
		return math.max(0, state.config.timeLimit - elapsed)
	end
	return elapsed
end

local function finish(state: State, events: { Event })
	if state.raceOver then
		return
	end
	state.raceOver = true
	table.insert(events, { kind = "raceOver", order = FreeForAll.ranking(state) })
end

-- free_for_all.cpp:L97-L108 kartHit
function FreeForAll.kartHit(state: State, victimId: string, hitterId: string?): { Event }
	local events: { Event } = {}
	if state.raceOver or state.scores[victimId] == nil then
		return events
	end
	local changedId, score = FreeForAll.applyHit(state.scores, victimId, hitterId)
	table.insert(events, { kind = "score", id = changedId, score = score })
	local limit = state.config.hitLimit
	if limit ~= nil and limit > 0 and topScore(state) >= limit then
		finish(state, events)
	end
	return events
end

-- One fixed step: the countdown reaching zero ends the match (free_for_all.cpp countdownReachedZero).
function FreeForAll.step(state: State): { Event }
	local events: { Event } = {}
	if state.raceOver then
		return events
	end
	state.tick += 1
	local limit = state.config.timeLimit
	if limit ~= nil and state.tick >= limit * TPS then
		finish(state, events)
	end
	return events
end

return table.freeze(FreeForAll)
