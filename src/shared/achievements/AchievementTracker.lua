--!strict
-- src/shared/achievements/AchievementTracker.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/achievements/achievements_status.cpp:L442-L635 (progress update, onRaceEnd/onLapEnd, trackEvent,
-- kart hits) and src/modes/world.cpp:L372-L420, L1705-L1797 (what counts as started/finished/won) (STK 1.5 rev 18627).
-- Pure, server-side bookkeeping; no Roblox services. Persistence is the caller's job (see Profile).

local AchievementDefs = require("./AchievementDefs")

export type Profile = {
	v: number,
	counters: { [string]: number }, -- cumulative counters and "<name>#max" bests of the per-race counters
	tracks: { [string]: { [string]: number } }, -- trackId -> per-track counters (TrackData)
	gp: { [string]: string }, -- cupId -> best cup tier
	unlocked: { [string]: number }, -- achievement id -> unix time
}

export type RaceContext = {
	raceType: string, -- NORMAL_RACE | TIME_TRIAL | FOLLOW_THE_LEADER | EASTER_EGG_HUNT | THREE_STRIKES | ...
	difficulty: string, -- novice | intermediate | expert | best
	trackId: string,
	ghost: boolean?, -- racing against a ghost replay
	numKarts: number?,
	numAIs: number?,
}

export type RaceEnd = {
	finished: boolean,
	position: number,
	laps: number?,
	defaultLaps: number?,
	reverse: boolean?,
	numAIs: number?,
	numNonGhostKarts: number?,
	beatGhost: boolean?,
	won: boolean?, -- arena modes: the player's side won
	timeSec: number?, -- time trial: the server's race time
	lapLengthM: number?, -- time trial: main driveline length
	implausibleTime: boolean?, -- set by AchievementService (TimeTrialSanity): no time-trial win from this run
}

export type Config = {
	officialTracks: { string }?,
	cupCount: number?,
	now: (() -> number)?,
	onUnlock: ((id: string) -> ())?,
}

export type Tracker = {
	profile: Profile,
	dirty: boolean,
	_race: RaceRuntime?,
	_cfg: Config,
	[string]: any,
}

type RaceRuntime = {
	ctx: RaceContext,
	kartHits: { [string]: number },
}

local Tracker = {}
Tracker.__index = Tracker

local PROFILE_VERSION = 1
local LINEAR = { NORMAL_RACE = true, TIME_TRIAL = true, FOLLOW_THE_LEADER = true }
local TRACK_COUNTER_TYPES = {
	["race-started"] = true,
	["race-finished"] = true,
	["race-won"] = true,
	["race-finished-reverse"] = true,
	["race-finished-alone"] = true,
	["less-laps"] = true,
	["more-laps"] = true,
	["twice-laps"] = true,
	["egg-hunt-started"] = true,
	["egg-hunt-finished"] = true,
}
local MODE_COUNTER = {
	NORMAL_RACE = "normal",
	TIME_TRIAL = "tt",
	FOLLOW_THE_LEADER = "ftl",
	THREE_STRIKES = "three-strikes",
	SOCCER = "soccer",
	EASTER_EGG_HUNT = "egg-hunt",
	CAPTURE_THE_FLAG = "ctf",
	FREE_FOR_ALL = "ffa",
}

function Tracker.newProfile(): Profile
	return { v = PROFILE_VERSION, counters = {}, tracks = {}, gp = {}, unlocked = {} }
end

-- Accept whatever DataStore returned; anything malformed falls back to a clean profile.
function Tracker.sanitizeProfile(raw: any): Profile
	local p = Tracker.newProfile()
	if type(raw) ~= "table" then
		return p
	end
	if type(raw.counters) == "table" then
		for k, v in raw.counters do
			if type(k) == "string" and type(v) == "number" then
				p.counters[k] = v
			end
		end
	end
	if type(raw.tracks) == "table" then
		for tid, t in raw.tracks do
			if type(tid) == "string" and type(t) == "table" then
				local row: { [string]: number } = {}
				for k, v in t do
					if type(k) == "string" and type(v) == "number" then
						row[k] = v
					end
				end
				p.tracks[tid] = row
			end
		end
	end
	if type(raw.gp) == "table" then
		for cup, tier in raw.gp do
			if type(cup) == "string" and AchievementDefs.TIER_RANK[tier] ~= nil then
				p.gp[cup] = tier
			end
		end
	end
	if type(raw.unlocked) == "table" then
		for id, at in raw.unlocked do
			if type(id) == "string" and AchievementDefs.byId[id] ~= nil then
				p.unlocked[id] = if type(at) == "number" then at else 0
			end
		end
	end
	return p
end

function Tracker.new(profile: Profile, cfg: Config?): Tracker
	local c: Config = cfg or {}
	local self = setmetatable({
		profile = profile,
		dirty = false,
		_race = nil,
		_cfg = c,
	}, Tracker)
	return (self :: any) :: Tracker
end

local function officialTracks(self: Tracker): { string }
	return self._cfg.officialTracks or AchievementDefs.OFFICIAL_RACE_TRACKS
end

local function cupCount(self: Tracker): number
	return self._cfg.cupCount or 4
end

-- ---------------------------------------------------------------- counters

local function setMax(self: Tracker, name: string, value: number)
	local key = name .. "#max"
	if value > (self.profile.counters[key] or 0) then
		self.profile.counters[key] = value
	end
end

local function bump(self: Tracker, name: string, by: number?)
	local c = self.profile.counters
	c[name] = (c[name] or 0) + (by or 1)
	self.dirty = true
end

-- Per-race counters: current value + live max (STK checks them mid-race via LOGC, achievements_status.cpp:L453-L505).
local function bumpRace(self: Tracker, name: string, by: number?)
	bump(self, name, by)
	setMax(self, name, self.profile.counters[name] or 0)
end

local function trackBump(self: Tracker, trackId: string, event: string)
	local t = self.profile.tracks[trackId]
	if t == nil then
		t = {}
		self.profile.tracks[trackId] = t
	end
	t[event] = (t[event] or 0) + 1
	self.dirty = true
end

-- Current value of one goal counter. One-track goals use the best track, "-all" goals the worst official track.
function Tracker.counterValue(self: Tracker, name: string): number
	local c = self.profile.counters
	if string.sub(name, -4) == "-all" then
		local base = string.sub(name, 1, -5)
		local lo = math.huge
		for _, tid in officialTracks(self) do
			local v = (self.profile.tracks[tid] or {})[base] or 0
			lo = math.min(lo, v)
		end
		return if lo == math.huge then 0 else lo
	end
	if TRACK_COUNTER_TYPES[name] then
		local hi = 0
		for _, tid in officialTracks(self) do
			hi = math.max(hi, (self.profile.tracks[tid] or {})[name] or 0)
		end
		return hi
	end
	local tier = string.match(name, "^gp%-cups%-(%a+)$")
	if tier ~= nil then
		local need = AchievementDefs.TIER_RANK[tier] or 1
		local n = 0
		for _, got in self.profile.gp do
			if (AchievementDefs.TIER_RANK[got] or 0) >= need then
				n += 1
			end
		end
		return n
	end
	return math.max(c[name] or 0, c[name .. "#max"] or 0)
end

-- ---------------------------------------------------------------- goal tree

local function goalTarget(self: Tracker, g: AchievementDefs.Goal): number
	local name = g.type
	if string.sub(name, -4) == "-all" then
		return #officialTracks(self)
	end
	if string.match(name, "^gp%-cups%-") ~= nil then
		return cupCount(self)
	end
	return g.value or 1
end

-- Number of tracks that reached the goal value, for the "14 / 21 tracks" display.
local function allTracksReached(self: Tracker, g: AchievementDefs.Goal): number
	local base = string.sub(g.type, 1, -5)
	local n = 0
	for _, tid in officialTracks(self) do
		if ((self.profile.tracks[tid] or {})[base] or 0) >= (g.value or 1) then
			n += 1
		end
	end
	return n
end

local function evalGoal(self: Tracker, g: AchievementDefs.Goal): boolean
	if g.type == "AND" then
		for _, ch in (g.children or {}) :: { AchievementDefs.Goal } do
			if not evalGoal(self, ch) then
				return false
			end
		end
		return true
	elseif g.type == "OR" then
		for _, ch in (g.children or {}) :: { AchievementDefs.Goal } do
			if evalGoal(self, ch) then
				return true
			end
		end
		return false
	elseif g.type == "unlocked" then
		return g.id ~= nil and self.profile.unlocked[g.id] ~= nil
	end
	if string.sub(g.type, -4) == "-all" then
		return allTracksReached(self, g) >= #officialTracks(self)
	end
	return Tracker.counterValue(self, g.type) >= goalTarget(self, g)
end

-- Progress for UI: (current, target, unit). A single leaf shows its counter; a compound goal counts satisfied leaves
-- (achievement_info.cpp:L187-L255 goalString / progressString).
function Tracker.progress(self: Tracker, def: AchievementDefs.Def): (number, number, string?)
	local g = def.goal
	if g == nil then
		return 0, 1, nil
	end
	local cur, target, unit = Tracker.progressOf(self, g)
	if self.profile.unlocked[def.id] ~= nil then
		return target, target, unit
	end
	return cur, target, unit
end

function Tracker.progressOf(self: Tracker, g: AchievementDefs.Goal): (number, number, string?)
	local node = g
	if node.type == "AND" and node.children ~= nil and #node.children == 1 then
		node = node.children[1]
	end
	if node.type == "AND" or node.type == "OR" then
		local kids: { AchievementDefs.Goal } = node.children or {}
		local met = 0
		for _, ch in kids do
			if evalGoal(self, ch) then
				met += 1
			end
		end
		return met, #kids, nil
	end
	if string.sub(node.type, -4) == "-all" then
		return allTracksReached(self, node), #officialTracks(self), "tracks"
	end
	if node.type == "unlocked" then
		return if evalGoal(self, node) then 1 else 0, 1, nil
	end
	local target = goalTarget(self, node)
	local unit = if string.match(node.type, "^gp%-cups%-") ~= nil then "cups" else nil
	return math.min(Tracker.counterValue(self, node.type), target), target, unit
end

-- Unlock every newly satisfied achievement (cascading: Platinum Master depends on other unlocks).
function Tracker.evaluate(self: Tracker): { string }
	local newly: { string } = {}
	local changed = true
	while changed do
		changed = false
		for _, def in AchievementDefs.list do
			if self.profile.unlocked[def.id] == nil and def.goal ~= nil and evalGoal(self, def.goal) then
				self.profile.unlocked[def.id] = if self._cfg.now ~= nil then self._cfg.now() else os.time()
				self.dirty = true
				table.insert(newly, def.id)
				changed = true
				if self._cfg.onUnlock ~= nil then
					self._cfg.onUnlock(def.id)
				end
			end
		end
	end
	return newly
end

-- ---------------------------------------------------------------- race lifecycle

local PER_RACE_RESET = {
	"powerup-used-1race",
	"bowling-hit-1race",
	"swatter-hit-1race",
	"all-hits-1race",
	"banana-1race",
	"skidding-1race",
	"soccer-goals-1race",
}

-- onLapEnd (achievements_status.cpp:L588-L595): best lap skid count kept, lap counter cleared.
function Tracker.lapEnd(self: Tracker): { string }
	setMax(self, "skidding-1lap", self.profile.counters["skidding-1lap"] or 0)
	self.profile.counters["skidding-1lap"] = 0
	self.dirty = true
	return Tracker.evaluate(self)
end

-- onRaceEnd (achievements_status.cpp:L542-L585): bank the per-race bests, clear them, and on an aborted race drop the
-- consecutive-win streaks so restarting cannot be abused.
local function closeRace(self: Tracker, aborted: boolean)
	local c = self.profile.counters
	setMax(self, "skidding-1lap", c["skidding-1lap"] or 0)
	c["skidding-1lap"] = 0
	for _, name in PER_RACE_RESET do
		setMax(self, name, c[name] or 0)
		c[name] = 0
	end
	setMax(self, "hit-same-kart-1race", self._race and Tracker._maxKartHits(self) or 0)
	setMax(self, "cons-won-races", c["cons-won-races"] or 0)
	setMax(self, "cons-won-races-hard", c["cons-won-races-hard"] or 0)
	if aborted then
		c["cons-won-races"] = 0
		c["cons-won-races-hard"] = 0
	end
	self._race = nil
	self.dirty = true
end

function Tracker._maxKartHits(self: Tracker): number
	local hi = 0
	if self._race ~= nil then
		for _, n in self._race.kartHits do
			hi = math.max(hi, n)
		end
	end
	return hi
end

-- World::reset (world.cpp:L372-L400): a still-open previous race counts as aborted.
function Tracker.raceStart(self: Tracker, ctx: RaceContext): { string }
	if self._race ~= nil then
		closeRace(self, true)
	end
	self._race = { ctx = ctx, kartHits = {} }
	local mode = MODE_COUNTER[ctx.raceType]
	if mode ~= nil then
		bump(self, mode .. "-started")
	end
	if ctx.ghost == true then
		bump(self, "with-ghost-started")
	end
	if LINEAR[ctx.raceType] then
		trackBump(self, ctx.trackId, "race-started")
		local diff = AchievementDefs.DIFFICULTY_COUNTER[ctx.difficulty]
		if diff ~= nil then
			bump(self, diff .. "-started")
		end
	elseif ctx.raceType == "EASTER_EGG_HUNT" then
		trackBump(self, ctx.trackId, "egg-hunt-started")
	end
	return Tracker.evaluate(self)
end

-- The open race's mode, nil between races.
function Tracker.raceType(self: Tracker): string?
	local race = self._race
	return if race ~= nil then race.ctx.raceType else nil
end

function Tracker.raceActive(self: Tracker): boolean
	return self._race ~= nil
end

-- World::updateAchievementDataEndRace (world.cpp:L1705-L1797).
function Tracker.raceEnd(self: Tracker, e: RaceEnd): { string }
	local race = self._race
	if race == nil then
		return {}
	end
	local ctx = race.ctx
	local aborted = not e.finished
	if e.finished then
		local mode = MODE_COUNTER[ctx.raceType]
		if mode ~= nil then
			bump(self, mode .. "-finished")
		end
		if ctx.ghost == true then
			bump(self, "with-ghost-finished")
			if e.beatGhost == true then
				bump(self, "ghost-beaten")
			end
		end
		if LINEAR[ctx.raceType] then
			local diff = AchievementDefs.DIFFICULTY_COUNTER[ctx.difficulty]
			if diff ~= nil then
				bump(self, diff .. "-finished")
			end
			local tid = ctx.trackId
			trackBump(self, tid, "race-finished")
			if e.reverse == true then
				trackBump(self, tid, "race-finished-reverse")
			end
			local laps, default = e.laps, e.defaultLaps
			if laps ~= nil and default ~= nil then
				if laps < default then
					trackBump(self, tid, "less-laps")
				elseif laps > default then
					trackBump(self, tid, "more-laps")
					if laps >= 2 * default then
						trackBump(self, tid, "twice-laps")
					end
				end
			end
			local winnerPosition = if ctx.raceType == "FOLLOW_THE_LEADER" then 2 else 1
			local ais = e.numAIs or ctx.numAIs or 0
			if e.position == winnerPosition then
				if (e.numNonGhostKarts or ctx.numKarts or 2) >= 2 then
					trackBump(self, tid, "race-won")
				else
					trackBump(self, tid, "race-finished-alone")
				end
				-- In a time trial `ais` is the number of ghosts raced.
				if
					ctx.raceType == "TIME_TRIAL"
					and e.implausibleTime ~= true
					and ais >= AchievementDefs.TT_WIN_MIN_GHOSTS
				then
					bump(self, "won-tt-races")
				end
				if ais >= AchievementDefs.WIN_MIN_AIS then
					bump(self, "won-races")
					bumpRace(self, "cons-won-races")
					if ctx.raceType == "FOLLOW_THE_LEADER" then
						bump(self, "won-ftl-races")
					elseif ctx.raceType == "NORMAL_RACE" then
						bump(self, "won-normal-races")
					end
				end
				if ais >= 5 and (ctx.difficulty == "expert" or ctx.difficulty == "best") then
					bumpRace(self, "cons-won-races-hard")
				end
			elseif e.position > winnerPosition then
				-- Race lost: reset the consecutive wins counters (world.cpp:L1773-L1778).
				setMax(self, "cons-won-races", self.profile.counters["cons-won-races"] or 0)
				setMax(self, "cons-won-races-hard", self.profile.counters["cons-won-races-hard"] or 0)
				self.profile.counters["cons-won-races"] = 0
				self.profile.counters["cons-won-races-hard"] = 0
			end
		elseif ctx.raceType == "EASTER_EGG_HUNT" then
			trackBump(self, ctx.trackId, "egg-hunt-finished")
		elseif ctx.raceType == "THREE_STRIKES" and e.won == true then
			bump(self, "three-strikes-won")
		end
	end
	closeRace(self, aborted and LINEAR[ctx.raceType] == true)
	return Tracker.evaluate(self)
end

-- ---------------------------------------------------------------- in-race events

-- Powerup activation (PowerupManager / kart use of a powerup).
function Tracker.powerupUsed(self: Tracker): { string }
	if self._race == nil then
		return {}
	end
	bump(self, "powerup-used")
	bumpRace(self, "powerup-used-1race")
	return Tracker.evaluate(self)
end

-- This kart hit another kart with a "bowling" (bowling ball), "cake", "swatter" or "plunger". "all-hits" covers
-- bowling ball, cake and swatter (achievements.xml:L67-L69). victimId feeds hit-same-kart-1race.
function Tracker.hit(self: Tracker, kind: string, victimId: string?): { string }
	if self._race == nil then
		return {}
	end
	if kind == "bowling" then
		bump(self, "bowling-hit")
		bumpRace(self, "bowling-hit-1race")
	elseif kind == "swatter" then
		bump(self, "swatter-hit")
		bumpRace(self, "swatter-hit-1race")
	end
	if kind == "bowling" or kind == "cake" or kind == "swatter" then
		bump(self, "all-hits")
		bumpRace(self, "all-hits-1race")
	end
	if victimId ~= nil and self._race ~= nil then
		local n = (self._race.kartHits[victimId] or 0) + 1
		self._race.kartHits[victimId] = n
		setMax(self, "hit-same-kart-1race", n)
		self.profile.counters["hit-same-kart-1race"] = Tracker._maxKartHits(self)
	end
	return Tracker.evaluate(self)
end

function Tracker.bananaHit(self: Tracker): { string }
	if self._race == nil then
		return {}
	end
	bump(self, "banana")
	bumpRace(self, "banana-1race")
	return Tracker.evaluate(self)
end

function Tracker.skid(self: Tracker): { string }
	if self._race == nil then
		return {}
	end
	bump(self, "skidding")
	bumpRace(self, "skidding-1race")
	bumpRace(self, "skidding-1lap")
	return Tracker.evaluate(self)
end

function Tracker.soccerGoal(self: Tracker): { string }
	if self._race == nil then
		return {}
	end
	bump(self, "soccer-goals")
	bumpRace(self, "soccer-goals-1race")
	return Tracker.evaluate(self)
end

function Tracker.ctfCapture(self: Tracker): { string }
	bump(self, "ctf-captures")
	return Tracker.evaluate(self)
end

function Tracker.rankedFinished(self: Tracker): { string }
	bump(self, "ranked-finished")
	return Tracker.evaluate(self)
end

-- Grand Prix finished at a difficulty. The cup keeps its best tier, so it can only ever go up
-- (Bronze -> Silver -> Gold -> Platinum).
function Tracker.gpFinished(self: Tracker, cupId: string, difficulty: string): (string?, { string })
	local tier = AchievementDefs.DIFFICULTY_TIER[difficulty]
	if tier == nil then
		return nil, {}
	end
	local have = self.profile.gp[cupId]
	if have == nil or AchievementDefs.TIER_RANK[tier] > (AchievementDefs.TIER_RANK[have] or 0) then
		self.profile.gp[cupId] = tier
		self.dirty = true
		bump(self, "gp-finished")
		return tier, Tracker.evaluate(self)
	end
	bump(self, "gp-finished")
	return nil, Tracker.evaluate(self)
end

function Tracker.cupTier(self: Tracker, cupId: string): string?
	return self.profile.gp[cupId]
end

function Tracker.unlockedCount(self: Tracker): (number, number)
	local n = 0
	for _ in self.profile.unlocked do
		n += 1
	end
	return n, #AchievementDefs.list
end

function Tracker.tierCounts(self: Tracker): { [string]: number }
	local out = { bronze = 0, silver = 0, gold = 0, platinum = 0 }
	for _, tier in self.profile.gp do
		-- a Platinum cup also counts as Gold/Silver/Bronze for the summary only by its own tier
		out[tier] = (out[tier] or 0) + 1
	end
	return out
end

return Tracker
