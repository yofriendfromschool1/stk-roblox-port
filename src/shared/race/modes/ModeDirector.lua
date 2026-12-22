--!strict
-- src/shared/race/modes/ModeDirector.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Glue between the pure mode modules (FollowTheLeader, EasterEggHunt, GrandPrix) and the server race loop.
-- Pure Luau: the server feeds it ranks/positions each fixed step and applies the events it returns.
-- Mode rules and constants live in the mode modules (STK 1.5 rev 18627 citations there).

local ArenaSession = require("./ArenaSession")
local EasterEggHunt = require("./EasterEggHunt")
local FollowTheLeader = require("./FollowTheLeader")
local GrandPrix = require("./GrandPrix")
local RaceModeTuning = require("./RaceModeTuning")

export type Vec3 = { number }

export type Event = {
	kind: "eliminate" | "fastMusic" | "egg" | "finishAll",
	id: string?,
	eggIndex: number?,
	order: { string }?,
	times: { [string]: number }?,
}

export type GpRow = {
	id: string,
	name: string,
	score: number,
	delta: number,
	rank: number,
}

export type Director = {
	raceType: string,
	arena: ArenaSession.Session?, -- battle / soccer match (THREE_STRIKES, FREE_FOR_ALL, CAPTURE_THE_FLAG, SOCCER)
	ftl: FollowTheLeader.State?,
	egg: EasterEggHunt.State?,
	eggSet: string?,
	gp: GrandPrix.State?,
	gpPhase: string, -- "RACING" | "STANDINGS" | "FINAL"
	gridOrder: { string }?,
	humans: { string },
	names: { [string]: string },
	kartIds: { [string]: string },
	elimTimes: { [string]: number },
	ended: boolean,
	raceRecorded: boolean,
	dirty: boolean,
	running: boolean, -- true while the race clock is active (countdown clocks only run after GO)
}

local ModeDirector = {}

function ModeDirector.new(): Director
	return {
		raceType = "NORMAL_RACE",
		arena = nil,
		ftl = nil,
		egg = nil,
		eggSet = nil,
		gp = nil,
		gpPhase = "RACING",
		gridOrder = nil,
		humans = {},
		names = {},
		kartIds = {},
		elimTimes = {},
		ended = false,
		raceRecorded = false,
		dirty = true,
		running = false,
	}
end

export type BeginOptions = {
	raceType: string,
	gpId: string?,
	cup: GrandPrix.CupDef?,
	gpContinue: boolean?,
	racers: { string }, -- world order: AI first (leader = racers[1] in FTL), humans last
	humans: { string },
	names: { [string]: string }?,
	kartIds: { [string]: string }?,
	eggPositions: { Vec3 }?, -- STK meters (kart-space), already difficulty-selected
	eggSet: string?,
}

-- RaceManager::startNew / startNextRace (race_manager.cpp:L547-L598): first race creates the cup state, later races
-- keep it and re-sort the grid.
function ModeDirector.begin(d: Director, opts: BeginOptions)
	d.raceType = opts.raceType
	d.arena = nil -- the server attaches the match after building it (ModeDirector.attachArena)
	d.humans = opts.humans
	d.names = opts.names or {}
	d.kartIds = opts.kartIds or {}
	d.elimTimes = {}
	d.ended = false
	d.raceRecorded = false
	d.dirty = true
	d.running = false
	d.ftl = nil
	d.egg = nil
	d.eggSet = nil
	d.gridOrder = nil
	d.gpPhase = "RACING"

	local isFtl = opts.raceType == "FOLLOW_THE_LEADER"
	if opts.cup ~= nil then
		local sameCup = d.gp ~= nil and d.gp.cup.id == opts.cup.id
		if opts.gpContinue == true and sameCup and d.gp ~= nil and not GrandPrix.isFinished(d.gp) then
			d.gridOrder = GrandPrix.nextGridOrder(d.gp)
		else
			d.gp = GrandPrix.create(opts.cup, opts.racers, isFtl)
		end
	else
		d.gp = nil
	end

	if isFtl then
		d.ftl = FollowTheLeader.create(d.gridOrder or opts.racers, opts.humans)
	elseif opts.raceType == "EASTER_EGG_HUNT" then
		d.egg = EasterEggHunt.create(opts.eggPositions or {})
		d.eggSet = opts.eggSet
	end
end

-- 0-based grid slot (index in the GP order) for a kart, or nil when the default placement applies.
function ModeDirector.gridIndex(d: Director, id: string): number?
	if d.gridOrder == nil then
		return nil
	end
	for i, v in d.gridOrder do
		if v == id then
			return i - 1
		end
	end
	return nil
end

function ModeDirector.isEliminated(d: Director, id: string): boolean
	local ftl = d.ftl
	if ftl ~= nil and ftl.alive[id] == false then
		return true
	end
	local arena = d.arena
	return arena ~= nil and ArenaSession.isEliminated(arena, id)
end

function ModeDirector.attachArena(d: Director, session: ArenaSession.Session?)
	d.arena = session
	d.dirty = true
end

-- The name and kart an id is listed with on the HUD and the results screens. An arena's AI ids are only known once its
-- match is built, after `begin`; without a kart here their rows fall back to Tux.
function ModeDirector.labelRacer(d: Director, id: string, name: string?, kartId: string?)
	if name ~= nil then
		d.names[id] = name
	end
	if kartId ~= nil then
		d.kartIds[id] = kartId
	end
	d.dirty = true
end

-- A player joined a running match (live join): list them with the other human racers.
function ModeDirector.addRacer(d: Director, id: string, name: string?, kartId: string?)
	for _, h in d.humans do
		if h == id then
			return
		end
	end
	table.insert(d.humans, id)
	ModeDirector.labelRacer(d, id, name, kartId)
end

-- A player was taken out of a running match (online AFK check): drop them from the racer list and FTL.
function ModeDirector.removeRacer(d: Director, id: string)
	local at = table.find(d.humans, id)
	if at ~= nil then
		table.remove(d.humans, at)
	end
	-- Their name and kart stay (until the next `begin`): goals they scored are still listed on the results screen.
	if d.ftl ~= nil then
		FollowTheLeader.removeKart(d.ftl, id)
	end
	d.dirty = true
end

function ModeDirector.leaderHit(d: Director)
	if d.ftl ~= nil and not d.ftl.raceOver then
		FollowTheLeader.leaderHit(d.ftl)
		d.dirty = true
	end
end

-- Advance the active mode by one fixed step.
--  ranking:   alive karts best-first (FTL)
--  positions: kart id -> {x, y, z} in STK meters for human karts (egg hunt)
function ModeDirector.step(
	d: Director,
	dt: number,
	active: boolean,
	ranking: { string },
	positions: { [string]: Vec3 }
): { Event }
	local events: { Event } = {}
	if d.running ~= (active and not d.ended) then
		d.running = active and not d.ended
		d.dirty = true
	end
	if d.ended or not active then
		return events
	end
	local ftl = d.ftl
	if ftl ~= nil then
		for _, e in FollowTheLeader.step(ftl, dt, ranking) do
			if e.kind == "eliminate" and e.id ~= nil then
				d.elimTimes[e.id] = ftl.lastEliminatedTime
				table.insert(events, { kind = "eliminate", id = e.id })
				d.dirty = true
			elseif e.kind == "fastMusic" then
				table.insert(events, { kind = "fastMusic" })
			elseif e.kind == "raceOver" then
				local order = FollowTheLeader.finalOrder(ftl, ranking)
				local times = FollowTheLeader.finishTimes(ftl, order, d.elimTimes)
				d.ended = true
				d.dirty = true
				table.insert(events, { kind = "finishAll", order = order, times = times })
			end
		end
	end
	local egg = d.egg
	if egg ~= nil then
		EasterEggHunt.step(egg, dt)
		for id, p in positions do
			for _, idx in EasterEggHunt.checkCollect(egg, id, p[1], p[2], p[3]) do
				table.insert(events, { kind = "egg", id = id, eggIndex = idx })
				d.dirty = true
			end
		end
		if EasterEggHunt.isComplete(egg) then
			d.ended = true
			d.dirty = true
			local order: { string } = table.clone(d.humans)
			local times: { [string]: number } = {}
			for _, id in order do
				times[id] = egg.finishTime
			end
			table.insert(events, { kind = "finishAll", order = order, times = times })
		end
	end
	return events
end

-- Record the finished race for Grand Prix scoring (RaceManager::kartFinishedRace, race_manager.cpp:L1055-L1081).
-- `order` is the final position order (first = winner; FTL: leader first), `times` is seconds per kart.
-- Returns true when the cup has another race.
function ModeDirector.recordRace(d: Director, order: { string }, times: { [string]: number }): boolean
	local gp = d.gp
	if gp == nil or d.raceRecorded then
		return false
	end
	d.raceRecorded = true
	local results: { GrandPrix.RaceResult } = {}
	for i, id in order do
		table.insert(results, { id = id, position = i, time = times[id] or 0 })
	end
	GrandPrix.recordRace(gp, results)
	d.gpPhase = if GrandPrix.isFinished(gp) then "FINAL" else "STANDINGS"
	d.dirty = true
	return not GrandPrix.isFinished(gp)
end

function ModeDirector.gpRows(d: Director): { GpRow }
	local gp = d.gp
	local rows: { GpRow } = {}
	if gp == nil then
		return rows
	end
	local ranked = GrandPrix.computeRanks(gp)
	for i, k in ranked do
		table.insert(rows, {
			id = k.id,
			name = d.names[k.id] or k.id,
			score = k.score,
			delta = k.score - k.lastScore,
			rank = i,
		})
	end
	return rows
end

-- Serializable state for the ModeState remote. `now` is the replicated server clock (Workspace:GetServerTimeNow()).
function ModeDirector.snapshot(d: Director, now: number): { [string]: any }
	local out: { [string]: any } = { raceType = d.raceType, sentAt = now }
	local ftl = d.ftl
	if ftl ~= nil then
		local elim: { string } = table.clone(ftl.eliminated)
		out.ftl = {
			leaderId = ftl.leaderId,
			timeLeft = math.max(0, ftl.timeLeft),
			running = d.running,
			aliveCount = ftl.aliveCount,
			eliminated = elim,
			over = ftl.raceOver,
		}
	end
	local egg = d.egg
	if egg ~= nil then
		local collected: { number } = {}
		for i, e in egg.eggs do
			if e.collectedBy ~= nil then
				table.insert(collected, i)
			end
		end
		out.egg = {
			total = #egg.eggs,
			found = egg.found,
			collected = collected,
			time = egg.time,
			complete = egg.complete,
			finishTime = egg.finishTime,
			running = d.running,
			set = d.eggSet,
		}
	end
	local arena = d.arena
	if arena ~= nil then
		local a = ArenaSession.snapshot(arena)
		a.names = d.names
		a.kartIds = d.kartIds
		a.running = d.running
		out.arena = a
	end
	local gp = d.gp
	if gp ~= nil then
		local nextTrack = GrandPrix.currentTrack(gp)
		out.gp = {
			cupId = gp.cup.id,
			cupName = gp.cup.name,
			raceIndex = math.min(gp.racesFinished + (if d.gpPhase == "RACING" then 1 else 0), #gp.cup.tracks),
			raceCount = #gp.cup.tracks,
			phase = d.gpPhase,
			rows = if d.gpPhase == "RACING" then {} else ModeDirector.gpRows(d),
			nextTrackId = if nextTrack ~= nil then nextTrack.trackId else nil,
			isFtl = gp.isFtl,
		}
	end
	d.dirty = false
	return out
end

-- Exposed for HUD/tests: remaining time colour thresholds (race_gui.cpp:L460-L466)
function ModeDirector.timerColourClass(timeLeft: number): string
	if timeLeft <= RaceModeTuning.FTL_TIMER_ORANGE_SEC then
		return "orange"
	elseif timeLeft <= RaceModeTuning.FTL_TIMER_YELLOW_SEC then
		return "yellow"
	end
	return "normal"
end

return table.freeze(ModeDirector)
