--!strict
-- src/shared/race/modes/CaptureTheFlag.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/capture_the_flag.cpp:L40-L48 (constants), L226-L364 (update, checkScoring), L427-L535
-- (getDroppedFlagTrans, loseFlagForKart, kartHit, isRaceOver) and src/modes/ctf_flag.cpp:L60-L150,
-- ctf_flag.hpp:L102-L145 (flag state machine) (STK 1.5 rev 18627)
--
-- Two flags, one per team. A flag is IN_BASE, OFF_BASE (dropped) or held by a kart. Rules, in update order:
--   1. flags follow their holder; a deactivation timer counts down; a dropped flag returns to base after 20 s.
--   2. checkScoring: a held flag that is within 2 m of the OTHER flag's base while that flag is IN_BASE scores
--      +1 for the carrier's team and +10 kart points for the carrier, and the carried flag returns to base
--      (deactivated 3 s).
--   3. touching (< 2 m, 3-D): the own team returns its dropped flag to base (deactivated 3 s); the enemy picks
--      a flag up, from its base or from the ground. A deactivated or held flag cannot be taken.
-- A hit on the carrier (kartHit) is a Free For All hit (+1 / -1 kart points) and drops the flag where the kart
-- is, or returns it to base when there is no ground below.

local ArenaModeTuning = require("./ArenaModeTuning")
local FreeForAll = require("./FreeForAll")
local Math3D = require("../../sim/Math3D")

type Vec3 = Math3D.Vec3

export type Config = {
	timeLimit: number?, -- seconds (counts down)
	captureLimit: number?, -- team captures needed (0 / nil: time only)
}

export type Flag = {
	color: string, -- "red" | "blue"
	base: Vec3,
	pos: Vec3,
	holder: string?,
	status: string, -- "base" | "dropped" | "held"
	deactivatedTicks: number,
	ticksSinceOffBase: number,
}

export type KartInfo = {
	pos: Vec3,
	carryPos: Vec3?, -- where a carried flag is drawn (kart origin + g_kart_flag_offset); defaults to pos
	eliminated: boolean?,
	busy: boolean?, -- in a kart animation or squashed: cannot pick flags up (capture_the_flag.cpp:L268-L270)
}

export type State = {
	config: Config,
	ids: { string },
	teams: { [string]: number },
	scores: { [string]: number }, -- kart points (FFA hits + captures)
	red: Flag,
	blue: Flag,
	redScore: number,
	blueScore: number,
	captures: { [string]: number },
	returns: { [string]: number },
	tags: { [string]: number },
	tick: number,
	raceOver: boolean,
	winner: number?,
	lastCaptureTick: number,
}

export type Event = {
	kind: "flag" | "score" | "capture" | "raceOver",
	color: string?,
	action: string?, -- pickup | drop | return | timeout | reset
	id: string?,
	team: number?,
	score: number?,
	redScore: number?,
	blueScore: number?,
	winner: number?,
	order: { string }?,
}

local CaptureTheFlag = {}

local TPS = ArenaModeTuning.TICKS_PER_SECOND

local function newFlag(color: string, base: Vec3): Flag
	return {
		color = color,
		base = { x = base.x, y = base.y, z = base.z },
		pos = { x = base.x, y = base.y, z = base.z },
		holder = nil,
		status = "base",
		deactivatedTicks = 0,
		ticksSinceOffBase = 0,
	}
end

function CaptureTheFlag.create(
	ids: { string },
	teams: { [string]: number },
	redBase: Vec3,
	blueBase: Vec3,
	config: Config
): State
	assert(
		(config.captureLimit ~= nil and config.captureLimit > 0) or config.timeLimit ~= nil,
		"CTF needs a capture limit or a time limit (capture_the_flag.cpp:L466-L470 prevents an infinite game)"
	)
	local scores: { [string]: number } = {}
	local captures: { [string]: number } = {}
	local returns: { [string]: number } = {}
	local tags: { [string]: number } = {}
	for _, id in ids do
		scores[id] = 0
		captures[id] = 0
		returns[id] = 0
		tags[id] = 0
	end
	return {
		config = config,
		ids = table.clone(ids),
		teams = teams,
		scores = scores,
		red = newFlag("red", redBase),
		blue = newFlag("blue", blueBase),
		redScore = 0,
		blueScore = 0,
		captures = captures,
		returns = returns,
		tags = tags,
		tick = 0,
		raceOver = false,
		winner = nil,
		lastCaptureTick = -1,
	}
end

local function deactivatedTicks(): number
	return ArenaModeTuning.CTF_FLAG_DEACTIVATED_SECONDS * TPS
end

-- ctf_flag.hpp:L118-L127
local function resetToBase(f: Flag, deactivated: number)
	f.deactivatedTicks = deactivated
	f.status = "base"
	f.holder = nil
	f.ticksSinceOffBase = 0
	f.pos = { x = f.base.x, y = f.base.y, z = f.base.z }
end

-- ctf_flag.hpp:L142-L143: not held and activated
local function canBeCaptured(f: Flag): boolean
	return f.status ~= "held" and f.deactivatedTicks <= 0
end

local function dist3(a: Vec3, b: Vec3): number
	local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
	return math.sqrt(dx * dx + dy * dy + dz * dz)
end

function CaptureTheFlag.flagOf(state: State, color: string): Flag
	return if color == "red" then state.red else state.blue
end

-- team that scores by returning `color`'s flag: the other one
local function teamAgainst(color: string): number
	return if color == "red" then ArenaModeTuning.TEAM_BLUE else ArenaModeTuning.TEAM_RED
end

-- :L457-L480 + free_for_all: the match ends on the capture limit or when the clock reaches zero
local function finish(state: State, events: { Event })
	if state.raceOver then
		return
	end
	state.raceOver = true
	state.winner = if state.redScore > state.blueScore
		then ArenaModeTuning.TEAM_RED
		elseif state.blueScore > state.redScore then ArenaModeTuning.TEAM_BLUE
		else nil
	table.insert(events, {
		kind = "raceOver",
		winner = state.winner,
		redScore = state.redScore,
		blueScore = state.blueScore,
		order = FreeForAll.ranking({
			config = {},
			ids = state.ids,
			scores = state.scores,
			eliminated = {},
			humans = {},
			tick = state.tick,
			raceOver = true,
		}),
	})
end

-- capture_the_flag.cpp:L309-L364 checkScoring(color): the held `color` flag scores for the other team.
local function checkScoring(state: State, color: string, _karts: { [string]: KartInfo }, events: { Event })
	local active = CaptureTheFlag.flagOf(state, color)
	local other = CaptureTheFlag.flagOf(state, if color == "red" then "blue" else "red")
	local holder = active.holder
	if holder == nil or other.status ~= "base" then
		return
	end
	if dist3(other.base, active.pos) >= ArenaModeTuning.CTF_CAPTURE_LENGTH then
		return
	end
	state.scores[holder] = (state.scores[holder] or 0) + ArenaModeTuning.CTF_CAPTURED_SCORE
	state.captures[holder] = (state.captures[holder] or 0) + 1
	if color == "red" then
		state.blueScore += 1
	else
		state.redScore += 1
	end
	state.lastCaptureTick = state.tick
	table.insert(events, {
		kind = "capture",
		color = color,
		id = holder,
		team = teamAgainst(color),
		score = state.scores[holder],
		redScore = state.redScore,
		blueScore = state.blueScore,
	})
	resetToBase(active, deactivatedTicks())
end

-- One fixed step (capture_the_flag.cpp:L226-L307 update). `karts` holds every kart that exists.
function CaptureTheFlag.step(state: State, karts: { [string]: KartInfo }): { Event }
	local events: { Event } = {}
	if state.raceOver then
		return events
	end
	state.tick += 1

	-- ctf_flag.cpp:L60-L99 CTFFlag::update for both flags
	for _, f in { state.red, state.blue } do
		if f.status == "held" and f.holder ~= nil then
			local k = karts[f.holder]
			if k ~= nil then
				f.pos = k.carryPos or k.pos
			end
		end
		if f.deactivatedTicks > 0 then
			f.deactivatedTicks -= 1
		end
		if f.status == "dropped" then
			f.ticksSinceOffBase += 1
			if f.ticksSinceOffBase > ArenaModeTuning.CTF_FLAG_RETURN_SECONDS * TPS then
				resetToBase(f, 0)
				table.insert(events, { kind = "flag", color = f.color, action = "timeout" })
			end
		end
	end

	checkScoring(state, "red", karts, events)
	checkScoring(state, "blue", karts, events)

	-- touch tests, in world kart order (capture_the_flag.cpp:L266-L305)
	for _, id in state.ids do
		local k = karts[id]
		if k == nil or k.eliminated == true or k.busy == true then
			continue
		end
		local team = state.teams[id]
		for _, f in { state.red, state.blue } do
			if canBeCaptured(f) and dist3(k.pos, f.pos) < ArenaModeTuning.CTF_CAPTURE_LENGTH then
				local ownFlag = (f.color == "red" and team == ArenaModeTuning.TEAM_RED)
					or (f.color == "blue" and team == ArenaModeTuning.TEAM_BLUE)
				if ownFlag then
					if f.status ~= "base" then
						resetToBase(f, deactivatedTicks())
						state.returns[id] = (state.returns[id] or 0) + 1
						table.insert(events, { kind = "flag", color = f.color, action = "return", id = id })
					end
				else
					f.status = "held"
					f.holder = id
					f.ticksSinceOffBase = 0
					f.pos = k.carryPos or k.pos
					table.insert(events, { kind = "flag", color = f.color, action = "pickup", id = id })
				end
			end
		end
	end

	local limit = state.config.captureLimit
	local timeUp = state.config.timeLimit ~= nil and state.tick >= (state.config.timeLimit :: number) * TPS
	if timeUp or (limit ~= nil and limit > 0 and (state.redScore >= limit or state.blueScore >= limit)) then
		finish(state, events)
	end
	return events
end

-- capture_the_flag.cpp:L483-L516 loseFlagForKart. `dropPos` is the ground point below the kart
-- (getDroppedFlagTrans); nil means no ground was hit and the flag returns to base.
function CaptureTheFlag.loseFlagForKart(state: State, kartId: string, dropPos: Vec3?): { Event }
	local events: { Event } = {}
	for _, f in { state.red, state.blue } do
		if f.holder == kartId then
			if dropPos ~= nil then
				f.status = "dropped"
				f.holder = nil
				f.ticksSinceOffBase = 0
				f.pos = { x = dropPos.x, y = dropPos.y, z = dropPos.z }
				table.insert(events, { kind = "flag", color = f.color, action = "drop", id = kartId })
			else
				resetToBase(f, deactivatedTicks())
				table.insert(events, { kind = "flag", color = f.color, action = "reset", id = kartId })
			end
		end
	end
	return events
end

-- capture_the_flag.cpp:L518-L530: a hit scores like Free For All and makes the victim lose the flag.
function CaptureTheFlag.kartHit(state: State, victimId: string, hitterId: string?, dropPos: Vec3?): { Event }
	local events: { Event } = {}
	if state.raceOver or state.scores[victimId] == nil then
		return events
	end
	local changedId, score = FreeForAll.applyHit(state.scores, victimId, hitterId)
	if hitterId ~= nil and hitterId ~= victimId and state.tags[hitterId] ~= nil then
		state.tags[hitterId] += 1
	end
	table.insert(events, { kind = "score", id = changedId, score = score })
	for _, e in CaptureTheFlag.loseFlagForKart(state, victimId, dropPos) do
		table.insert(events, e)
	end
	return events
end

function CaptureTheFlag.clock(state: State): number
	local elapsed = state.tick / TPS
	if state.config.timeLimit ~= nil then
		return math.max(0, state.config.timeLimit - elapsed)
	end
	return elapsed
end

return table.freeze(CaptureTheFlag)
