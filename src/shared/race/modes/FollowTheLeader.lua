--!strict
-- src/shared/race/modes/FollowTheLeader.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/follow_the_leader.cpp:L36-L283, follow_the_leader.hpp:L21 (STK 1.5 rev 18627)
-- Pure FTL elimination state machine. The server feeds it the live ranking each fixed step.

local GrandPrix = require("./GrandPrix")
local RaceModeTuning = require("./RaceModeTuning")

export type State = {
	leaderId: string,
	intervals: { number }, -- remaining intervals; the last repeats (follow_the_leader.cpp:L129-L130)
	timeLeft: number, -- countdown clock (CLOCK_COUNTDOWN, follow_the_leader.cpp:L48)
	lastEliminatedTime: number, -- m_last_eliminated_time (L59, L127)
	leaderHitCount: number,
	alive: { [string]: boolean },
	aliveCount: number,
	humans: { [string]: boolean },
	eliminated: { string }, -- chronological elimination order
	overDelay: number,
	raceOver: boolean,
	fastMusic: boolean,
}

export type Event = {
	kind: "eliminate" | "fastMusic" | "raceOver",
	id: string?,
}

-- Tolerance so accumulated float dt (e.g. 300 x 0.1) still fires on the intended step.
local CLOCK_EPSILON = 1e-6

local FollowTheLeader = {}

-- kartIds[1] is the leader (world kart 0, follow_the_leader.cpp:L64; race_manager.cpp:L478-L487).
function FollowTheLeader.create(kartIds: { string }, humanIds: { string }?): State
	assert(#kartIds >= RaceModeTuning.FTL_MIN_KARTS, "FTL needs at least 3 karts")
	local intervals: { number } = {}
	for _, v in RaceModeTuning.FTL_INTERVALS do
		-- follow_the_leader.cpp:L44-L46: interval += time-per-kart * number of karts
		table.insert(intervals, v + RaceModeTuning.FTL_TIME_PER_KART * #kartIds)
	end
	local alive: { [string]: boolean } = {}
	for _, id in kartIds do
		alive[id] = true
	end
	local humans: { [string]: boolean } = {}
	local humanList: { string } = if humanIds ~= nil then humanIds else {}
	for _, id in humanList do
		humans[id] = true
	end
	return {
		leaderId = kartIds[1],
		intervals = intervals,
		timeLeft = intervals[1],
		lastEliminatedTime = 0,
		leaderHitCount = 0,
		alive = alive,
		aliveCount = #kartIds,
		humans = humans,
		eliminated = {},
		overDelay = RaceModeTuning.FTL_END_DELAY,
		raceOver = false,
		fastMusic = false,
	}
end

-- follow_the_leader.cpp:L230-L236: leader explosion/rescue delays the next elimination.
function FollowTheLeader.leaderHit(state: State)
	state.timeLeft += RaceModeTuning.LEADER_HIT_TIME
	state.leaderHitCount += 1
end

local function aliveHumans(state: State): number
	local n = 0
	for id in state.humans do
		if state.alive[id] then
			n += 1
		end
	end
	return n
end

-- follow_the_leader.cpp:L207-L210: over when only the leader plus one kart remain, or no human is left.
function FollowTheLeader.isOverCondition(state: State): boolean
	-- "<=": a removed kart can take the field past STK's two without an elimination.
	return state.aliveCount <= 2 or (next(state.humans) ~= nil and aliveHumans(state) == 0)
end

-- A human taken out of the race (online AFK check): no rank and no elimination time, unlike an eliminated kart.
function FollowTheLeader.removeKart(state: State, id: string)
	if state.alive[id] then
		state.alive[id] = false
		state.aliveCount -= 1
	end
	state.humans[id] = nil
end

-- follow_the_leader.cpp:L125-L201 countdownReachedZero. `ranking` lists the alive karts best-first
-- (leader included). Returns the eliminated kart id, if any.
local function countdownReachedZero(state: State, ranking: { string }, events: { Event })
	state.lastEliminatedTime += state.intervals[1] + state.leaderHitCount * RaceModeTuning.LEADER_HIT_TIME
	state.leaderHitCount = 0
	if #state.intervals > 1 then
		table.remove(state.intervals, 1)
	end
	state.timeLeft = state.intervals[1]

	-- Leader in 1st -> remove the last kart; otherwise remove 1st (the kart that passed the leader). L135-L136
	local victim: string?
	if ranking[1] == state.leaderId then
		victim = ranking[#ranking]
	else
		victim = ranking[1]
	end
	if victim ~= nil and victim ~= state.leaderId and state.alive[victim] then
		state.alive[victim] = false
		state.aliveCount -= 1
		table.insert(state.eliminated, victim)
		table.insert(events, { kind = "eliminate", id = victim })
	end
	if state.aliveCount == RaceModeTuning.FTL_FAST_MUSIC_KARTS and not state.fastMusic then
		state.fastMusic = true
		table.insert(events, { kind = "fastMusic" })
	end
end

-- Advance by dt seconds. Returns events produced this step.
function FollowTheLeader.step(state: State, dt: number, ranking: { string }): { Event }
	local events: { Event } = {}
	if state.raceOver then
		return events
	end
	state.timeLeft -= dt
	if state.timeLeft <= CLOCK_EPSILON and not FollowTheLeader.isOverCondition(state) then
		countdownReachedZero(state, ranking, events)
	end
	if FollowTheLeader.isOverCondition(state) then
		-- isRaceOver (L207-L226): true once the end delay has run out
		if state.overDelay < 0 then
			state.raceOver = true
			table.insert(events, { kind = "raceOver" })
		else
			state.overDelay -= dt
		end
	end
	return events
end

-- terminateRace (L244-L283): the leader is forced to position 1, surviving karts follow in current order,
-- eliminated karts come last with the latest-eliminated kart best (larger finish time).
function FollowTheLeader.finalOrder(state: State, ranking: { string }): { string }
	local order: { string } = { state.leaderId }
	for _, id in ranking do
		if id ~= state.leaderId and state.alive[id] then
			table.insert(order, id)
		end
	end
	for i = #state.eliminated, 1, -1 do
		table.insert(order, state.eliminated[i])
	end
	return order
end

-- Finish times for GP bookkeeping: eliminated karts get m_last_eliminated_time at their elimination (L177);
-- still-racing karts finish in reverse position order, each adding the next interval (L270-L279).
function FollowTheLeader.finishTimes(
	state: State,
	order: { string },
	eliminatedTimes: { [string]: number }
): { [string]: number }
	local times: { [string]: number } = {}
	local t = state.lastEliminatedTime
	local intervals = table.clone(state.intervals)
	for i = #order, 1, -1 do
		local id = order[i]
		local et = eliminatedTimes[id]
		if et ~= nil then
			times[id] = et
		elseif state.alive[id] then
			t += intervals[1]
			if #intervals > 1 then
				table.remove(intervals, 1)
			end
			times[id] = t
		end
	end
	return times
end

-- follow_the_leader.cpp:L100-L108
function FollowTheLeader.scoreForPosition(numKarts: number, position: number): number
	return GrandPrix.scoreForPosition(numKarts, position, true)
end

-- follow_the_leader.cpp:L111-L120: leader uses slot 0; everyone else uses the rear slots of the 20-slot grid.
-- Slots are 0-based as in STK; indices are 0-based too.
function FollowTheLeader.startSlotFor(index: number, numKarts: number): number
	if index == 0 then
		return 0
	end
	return RaceModeTuning.MAX_KARTS - numKarts + index
end

return table.freeze(FollowTheLeader)
