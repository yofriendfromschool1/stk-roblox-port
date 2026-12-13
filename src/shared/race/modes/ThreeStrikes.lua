--!strict
-- src/shared/race/modes/ThreeStrikes.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/three_strikes_battle.cpp:L96-L136 (reset: 3 lives), L216-L343 (kartHit),
-- L445-L491 (ranking, isRaceOver), L607-L676 (addKartLife, spawnSpareTireKarts) and
-- src/karts/rescue_animation.cpp:L79-L82 (a manual rescue is a hit) (STK 1.5 rev 18627)
-- Every kart has 3 lives. Any hit (explosion, squash, flyable, swatter, bomb, manual rescue) removes one; at 0 the
-- kart is eliminated. The last kart standing, or the last human, ends the match. There is no time limit.
-- The invulnerability after an explosion (7 s, kart_characteristics.xml:L302) is a kart effect handled by
-- KartSolver, not by this module.

local ArenaModeTuning = require("./ArenaModeTuning")

export type SpareSchedule = {
	enabled: boolean,
	poolSize: number, -- spare tire karts that exist (floor(karts * 0.8) on arenas with > 500 nodes)
	nextSpawnTick: number,
	difficulty: string, -- "easy" | "medium" | "hard" | "best"
}

export type State = {
	ids: { string },
	lives: { [string]: number },
	eliminated: { [string]: boolean },
	elimTick: { [string]: number },
	humans: { [string]: boolean },
	tick: number,
	raceOver: boolean,
	sta: SpareSchedule,
	fastMusic: boolean,
}

export type Event = {
	kind: "strike" | "eliminate" | "lifeGain" | "spareSpawn" | "fastMusic" | "raceOver",
	id: string?,
	lives: number?,
	count: number?,
	order: { string }?,
}

export type Options = {
	difficulty: string?,
	navNodeCount: number?, -- ArenaGraph node count (0 / nil: no navmesh, no spare tires)
}

local ThreeStrikes = {}

local TPS = ArenaModeTuning.TICKS_PER_SECOND

local function difficultyKey(d: string?): string
	if d == "best" or d == "hard" or d == "easy" then
		return d
	end
	return "medium"
end

function ThreeStrikes.create(ids: { string }, humanIds: { string }?, opts: Options?): State
	local o: Options = opts or {}
	local diff = difficultyKey(o.difficulty)
	local lives: { [string]: number } = {}
	for _, id in ids do
		lives[id] = ArenaModeTuning.LIVES
	end
	local humans: { [string]: boolean } = {}
	local humanList: { string } = humanIds or {}
	for _, id in humanList do
		humans[id] = true
	end
	-- three_strikes_battle.cpp:L683-L690 loadCustomModels
	local nodes = o.navNodeCount or 0
	local enabled = #ids > ArenaModeTuning.STA_MIN_KARTS_EXCLUSIVE and nodes > ArenaModeTuning.STA_MIN_NODES_EXCLUSIVE
	return {
		ids = table.clone(ids),
		lives = lives,
		eliminated = {},
		elimTick = {},
		humans = humans,
		tick = 0,
		raceOver = false,
		sta = {
			enabled = enabled,
			poolSize = if enabled then math.floor(#ids * ArenaModeTuning.STA_KART_FRACTION) else 0,
			nextSpawnTick = ArenaModeTuning.STA_FIRST_SPAWN_SECONDS[diff] * TPS,
			difficulty = diff,
		},
		fastMusic = false,
	}
end

local function aliveIds(state: State): { string }
	local out: { string } = {}
	for _, id in state.ids do
		if not state.eliminated[id] then
			table.insert(out, id)
		end
	end
	return out
end

local function aliveHumans(state: State): number
	local n = 0
	for id in state.humans do
		if not state.eliminated[id] then
			n += 1
		end
	end
	return n
end

-- Best first (:L445-L470): alive karts by lives, then eliminated karts by how late they were eliminated.
function ThreeStrikes.ranking(state: State): { string }
	local order = table.clone(state.ids)
	local index: { [string]: number } = {}
	for i, id in state.ids do
		index[id] = i
	end
	table.sort(order, function(a: string, b: string): boolean
		local ea, eb = state.eliminated[a] == true, state.eliminated[b] == true
		if ea ~= eb then
			return not ea
		end
		if ea then
			if state.elimTick[a] ~= state.elimTick[b] then
				return state.elimTick[a] > state.elimTick[b]
			end
		elseif state.lives[a] ~= state.lives[b] then
			return state.lives[a] > state.lives[b]
		end
		return index[a] < index[b]
	end)
	return order
end

-- :L477-L491: over when one kart is left, or no human is left (with humans in the match)
function ThreeStrikes.isOver(state: State): boolean
	local alive = aliveIds(state)
	if #alive <= 1 then
		return true
	end
	return next(state.humans) ~= nil and aliveHumans(state) == 0
end

local function manyLivesCount(state: State): number
	local n = 0
	for _, id in state.ids do
		if not state.eliminated[id] and state.lives[id] > 1 then
			n += 1
		end
	end
	return n
end

local function finish(state: State, events: { Event })
	if state.raceOver then
		return
	end
	state.raceOver = true
	table.insert(events, { kind = "raceOver", order = ThreeStrikes.ranking(state) })
end

-- three_strikes_battle.cpp:L216-L343. The hitter is irrelevant in this mode (no score).
function ThreeStrikes.kartHit(state: State, victimId: string): { Event }
	local events: { Event } = {}
	if state.raceOver or state.lives[victimId] == nil or state.eliminated[victimId] then
		return events
	end
	state.lives[victimId] -= 1
	table.insert(events, { kind = "strike", id = victimId, lives = state.lives[victimId] })
	if state.lives[victimId] < ArenaModeTuning.ELIMINATED_BELOW_LIVES then
		state.eliminated[victimId] = true
		state.elimTick[victimId] = state.tick
		table.insert(events, { kind = "eliminate", id = victimId })
	end
	-- fast music once at most one kart still has more than one life (:L290-L300)
	if not state.fastMusic and manyLivesCount(state) <= 1 then
		state.fastMusic = true
		table.insert(events, { kind = "fastMusic" })
	end
	if ThreeStrikes.isOver(state) then
		finish(state, events)
	end
	return events
end

-- World::removeKart on an idle player (server_lobby.cpp:L1504-L1560): the kart leaves the roster, which may leave
-- one kart (or no human) and end the battle.
function ThreeStrikes.removeKart(state: State, id: string): { Event }
	local events: { Event } = {}
	local at = table.find(state.ids, id)
	if at == nil or state.raceOver then
		return events
	end
	table.remove(state.ids, at)
	state.humans[id] = nil
	state.lives[id] = nil
	state.eliminated[id] = nil
	state.elimTick[id] = nil
	if ThreeStrikes.isOver(state) then
		finish(state, events)
	end
	return events
end

-- spare_tire_ai.cpp:L140-L161: a kart crashing into a spare tire gains a life unless it already has 3.
-- Returns true when a life was added.
function ThreeStrikes.addLife(state: State, id: string): (boolean, { Event })
	local events: { Event } = {}
	if state.raceOver or state.eliminated[id] or state.lives[id] == nil then
		return false, events
	end
	if state.lives[id] >= ArenaModeTuning.MAX_LIVES then
		return false, events
	end
	state.lives[id] += 1
	table.insert(events, { kind = "lifeGain", id = id, lives = state.lives[id] })
	return true, events
end

-- spawnSpareTireKarts (:L629-L676): returns how many spare tires should appear now and their lifespan in ticks.
local function spawnWave(state: State, events: { Event }): (number, number)
	local sta = state.sta
	if not sta.enabled or sta.poolSize == 0 or state.tick < sta.nextSpawnTick then
		return 0, 0
	end
	local diff = sta.difficulty
	local incFactor = ArenaModeTuning.STA_INC_FACTOR[diff]
	local lifespanTicks = math.floor(ArenaModeTuning.STA_LIFESPAN_SECONDS[diff] * TPS)
	sta.nextSpawnTick = math.floor(lifespanTicks + state.tick * incFactor + state.tick)
	local fewLives = 0
	for _, id in state.ids do
		local l = state.lives[id]
		if l > 0 and l < ArenaModeTuning.MAX_LIVES then
			fewLives += 1
		end
	end
	local ratio = fewLives / (incFactor * 2)
	if ratio < ArenaModeTuning.STA_MIN_RATIO then
		return 0, 0
	end
	local count = math.min(math.floor(ratio), sta.poolSize)
	table.insert(events, { kind = "spareSpawn", count = count })
	return count, lifespanTicks
end

-- One fixed step. Returns the events and, when a spare-tire wave is due, (count, lifespanTicks) so the server can
-- activate that many SpareTire entities.
function ThreeStrikes.step(state: State): ({ Event }, number, number)
	local events: { Event } = {}
	if state.raceOver then
		return events, 0, 0
	end
	state.tick += 1
	local count, lifespan = spawnWave(state, events)
	return events, count, lifespan
end

return table.freeze(ThreeStrikes)
