--!strict
-- tests/Achievements.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local AchievementDefs = require("../src/shared/achievements/AchievementDefs")
local AchievementTracker = require("../src/shared/achievements/AchievementTracker")
local AchievementViewModel = require("../src/shared/achievements/AchievementViewModel")
local BadgeBridge = require("../src/shared/achievements/BadgeBridge")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local TrackIndex = require("../src/shared/track/TrackIndex")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function newTracker(): (AchievementTracker.Tracker, { string })
	local log: { string } = {}
	local tr = AchievementTracker.new(AchievementTracker.newProfile(), {
		cupCount = 4,
		now = function()
			return 1000
		end,
		onUnlock = function(id: string)
			table.insert(log, id)
		end,
	})
	return tr, log
end

local function startRace(tr: AchievementTracker.Tracker, trackId: string?, raceType: string?, difficulty: string?)
	tr:raceStart({
		raceType = raceType or "NORMAL_RACE",
		difficulty = difficulty or "intermediate",
		trackId = trackId or "sandtrack",
		numKarts = 5,
		numAIs = 4,
	})
end

local function finish(tr: AchievementTracker.Tracker, position: number, extra: { [string]: any }?)
	local e: AchievementTracker.RaceEnd = {
		finished = true,
		position = position,
		numAIs = 4,
		laps = 3,
		defaultLaps = 3,
	}
	if extra ~= nil then
		for k, v in extra do
			(e :: any)[k] = v
		end
	end
	tr:raceEnd(e)
end

local function has(log: { string }, id: string): boolean
	return table.find(log, id) ~= nil
end

local tests: { TestCase } = {}

table.insert(tests, {
	name = "all 12 official STK achievements ported with exact names",
	fn = function()
		local names = {
			"Christoffel Columbus",
			"Strike!",
			"Arch Enemy",
			"Marathoner",
			"Skid-row",
			"Gold driver",
			"Powerup Love",
			"Unstoppable",
			"Banana Lover",
			"It's secret",
			"Mosquito Hunter",
			"Beyond Luck",
		}
		for i, name in names do
			local def = AchievementDefs.byId[tostring(i)]
			check(def ~= nil and def.name == name, "achievement " .. i .. " mismatch")
			check(def.source == "stk", "source")
		end
		check(AchievementDefs.byId["10"].secret and AchievementDefs.byId["10"].goal == nil, "secret has no goals")
	end,
})

table.insert(tests, {
	name = "official track list matches TrackIndex racing tracks",
	fn = function()
		check(#AchievementDefs.OFFICIAL_RACE_TRACKS == 21, "21 tracks")
		for i, id in AchievementDefs.OFFICIAL_RACE_TRACKS do
			check(TrackIndex.order[i] == id, "track " .. i)
		end
	end,
})

table.insert(tests, {
	name = "single-race counters reset on a new race; cumulative counters persist",
	fn = function()
		local tr, log = newTracker()
		startRace(tr)
		for _ = 1, 6 do
			tr:powerupUsed()
		end
		for _ = 1, 4 do
			tr:bananaHit()
		end
		check(tr.profile.counters["powerup-used-1race"] == 6, "6 powerups this race")
		tr:hit("bowling", "ai1")
		tr:hit("bowling", "ai1")
		finish(tr, 3)
		-- next race: per-race counters are cleared, the cumulative ones are not
		startRace(tr)
		check(tr.profile.counters["powerup-used-1race"] == 0, "powerups reset")
		check(tr.profile.counters["banana-1race"] == 0, "bananas reset")
		check(tr.profile.counters["bowling-hit-1race"] == 0, "bowling hits reset")
		check(tr.profile.counters["bowling-hit"] == 2, "cumulative bowling hits persist")
		check(tr.profile.counters["powerup-used"] == 6, "cumulative powerups persist")
		-- 4 more powerups: 10 total across races but only 4 in this one -> Powerup Love stays locked
		for _ = 1, 4 do
			tr:powerupUsed()
		end
		check(not has(log, "7"), "Powerup Love must not accumulate across races")
		-- banana-1race best (4) survives but still needs 5 in one race
		for _ = 1, 5 do
			tr:bananaHit()
		end
		check(has(log, "9"), "Banana Lover unlocks mid-race at 5")
	end,
})

table.insert(tests, {
	name = "single-race achievement unlocks mid-race (Powerup Love, Arch Enemy, Skid-row)",
	fn = function()
		local tr, log = newTracker()
		startRace(tr)
		for _ = 1, 10 do
			tr:powerupUsed()
		end
		check(has(log, "7"), "Powerup Love at 10")
		for _ = 1, 5 do
			tr:hit("cake", "rival")
		end
		check(has(log, "3"), "Arch Enemy after 5 hits on one kart")
		for _ = 1, 5 do
			tr:skid()
		end
		check(has(log, "5"), "Skid-row after 5 skids in a lap")
	end,
})

table.insert(tests, {
	name = "skid lap counter resets at lap end",
	fn = function()
		local tr, log = newTracker()
		startRace(tr)
		for _ = 1, 4 do
			tr:skid()
		end
		tr:lapEnd()
		for _ = 1, 4 do
			tr:skid()
		end
		check(not has(log, "5"), "4 + 4 skids over two laps is not 5 in one lap")
	end,
})

table.insert(tests, {
	name = "consecutive wins: lost race and aborted race reset the streak",
	fn = function()
		local tr, log = newTracker()
		for _ = 1, 3 do
			startRace(tr)
			finish(tr, 1)
		end
		startRace(tr)
		finish(tr, 2) -- lost
		check(tr.profile.counters["cons-won-races"] == 0, "loss resets")
		for _ = 1, 4 do
			startRace(tr)
			finish(tr, 1)
		end
		startRace(tr) -- restart without finishing: aborted
		startRace(tr)
		check(tr.profile.counters["cons-won-races"] == 0, "restart resets streak")
		finish(tr, 1)
		check(not has(log, "8"), "Unstoppable not reached")
		for _ = 1, 4 do
			startRace(tr)
			finish(tr, 1)
		end
		check(has(log, "8"), "Unstoppable after 5 in a row")
	end,
})

table.insert(tests, {
	name = "won races need 3 AIs; Gold driver needs normal + time trial + FTL wins",
	fn = function()
		local tr, log = newTracker()
		startRace(tr)
		tr:raceEnd({ finished = true, position = 1, numAIs = 2, laps = 3, defaultLaps = 3 })
		check((tr.profile.counters["won-races"] or 0) == 0, "2 AIs is not a win")
		startRace(tr)
		finish(tr, 1)
		startRace(tr, "sandtrack", "TIME_TRIAL")
		finish(tr, 1)
		check(not has(log, "6"), "needs FTL too")
		startRace(tr, "sandtrack", "FOLLOW_THE_LEADER")
		finish(tr, 2) -- FTL winner position is 2 (world.cpp:L1749)
		check(has(log, "6"), "Gold driver")
		check(has(log, "first_win"), "First Win milestone")
	end,
})

table.insert(tests, {
	name = "Beyond Luck needs 5+ AIs on Expert/SuperTux",
	fn = function()
		local tr, log = newTracker()
		for _ = 1, 10 do
			startRace(tr, "sandtrack", "NORMAL_RACE", "intermediate")
			finish(tr, 1, { numAIs = 7 })
		end
		check(not has(log, "12"), "Intermediate does not count")
		for _ = 1, 10 do
			startRace(tr, "sandtrack", "NORMAL_RACE", "best")
			finish(tr, 1, { numAIs = 7 })
		end
		check(has(log, "12"), "Beyond Luck")
	end,
})

table.insert(tests, {
	name = "all-tracks goal persists across races and reports N / 21 progress",
	fn = function()
		local tr, log = newTracker()
		for i = 1, 20 do
			startRace(tr, AchievementDefs.OFFICIAL_RACE_TRACKS[i])
			finish(tr, 5)
		end
		local cur, target, unit = tr:progress(AchievementDefs.byId["1"])
		check(cur == 20 and target == 21 and unit == "tracks", "20 / 21 tracks")
		check(not has(log, "1"), "not yet")
		startRace(tr, AchievementDefs.OFFICIAL_RACE_TRACKS[21])
		finish(tr, 5)
		check(has(log, "1"), "Christoffel Columbus")
		-- add-on tracks are ignored
		startRace(tr, "addon_something")
		finish(tr, 1)
	end,
})

table.insert(tests, {
	name = "Marathoner needs twice the default laps",
	fn = function()
		local tr, log = newTracker()
		startRace(tr)
		finish(tr, 4, { laps = 5, defaultLaps = 3 })
		check(not has(log, "4"), "5 < 6 laps")
		startRace(tr)
		finish(tr, 4, { laps = 6, defaultLaps = 3 })
		check(has(log, "4"), "6 laps")
	end,
})

table.insert(tests, {
	name = "grand prix cup tier only upgrades Bronze -> Silver -> Gold -> Platinum",
	fn = function()
		local tr, log = newTracker()
		local tier = tr:gpFinished("cupA", "novice")
		check(tier == "bronze" and tr:cupTier("cupA") == "bronze", "bronze")
		tier = tr:gpFinished("cupA", "intermediate")
		check(tier == "silver", "silver")
		tier = tr:gpFinished("cupA", "expert")
		check(tier == "gold", "gold")
		tier = tr:gpFinished("cupA", "best")
		check(tier == "platinum", "platinum")
		-- never downgrade
		tier = tr:gpFinished("cupA", "novice")
		check(tier == nil and tr:cupTier("cupA") == "platinum", "no downgrade")
		tier = tr:gpFinished("cupA", "expert")
		check(tier == nil and tr:cupTier("cupA") == "platinum", "still platinum")
		check(not has(log, "trophy_bronze"), "needs every cup")
	end,
})

table.insert(tests, {
	name = "trophies need every cup; Platinum Master needs all STK achievements + platinum",
	fn = function()
		local tr, log = newTracker()
		for _, cup in { "c1", "c2", "c3", "c4" } do
			tr:gpFinished(cup, "novice")
		end
		check(has(log, "trophy_bronze") and not has(log, "trophy_silver"), "bronze trophy only")
		for _, cup in { "c1", "c2", "c3", "c4" } do
			tr:gpFinished(cup, "best")
		end
		check(has(log, "trophy_silver") and has(log, "trophy_gold") and has(log, "trophy_platinum"), "all trophies")
		check(not has(log, "platinum_master"), "still needs STK achievements")
		-- unlock every non-secret STK achievement
		for _, def in AchievementDefs.list do
			if def.source == "stk" and not def.secret then
				tr.profile.unlocked[def.id] = 1
			end
		end
		tr:evaluate()
		check(tr.profile.unlocked["platinum_master"] ~= nil, "Platinum Master")
		check(tr.profile.unlocked["10"] == nil, "secret stays locked")
	end,
})

table.insert(tests, {
	name = "ghost, soccer, ctf and ranked milestones",
	fn = function()
		local tr, log = newTracker()
		tr:raceStart({
			raceType = "TIME_TRIAL",
			difficulty = "best",
			trackId = "sandtrack",
			ghost = true,
			numKarts = 1,
			numAIs = 1,
		})
		tr:raceEnd({ finished = true, position = 1, numAIs = 1, laps = 3, defaultLaps = 3, beatGhost = true })
		check(has(log, "ghost_beater"), "Ghost Beater")
		tr:raceStart({ raceType = "SOCCER", difficulty = "best", trackId = "soccer_field", numKarts = 4 })
		for _ = 1, 3 do
			tr:soccerGoal()
		end
		check(has(log, "soccer_hat_trick"), "hat trick within one match")
		tr:raceEnd({ finished = true, position = 1 })
		tr:raceStart({ raceType = "SOCCER", difficulty = "best", trackId = "soccer_field", numKarts = 4 })
		check(tr.profile.counters["soccer-goals-1race"] == 0, "goals reset per match")
		tr:ctfCapture()
		tr:rankedFinished()
		check(has(log, "ctf_capture") and has(log, "ranked_debut"), "ctf + ranked")
	end,
})

table.insert(tests, {
	name = "profile sanitizer drops malformed data",
	fn = function()
		local p = AchievementTracker.sanitizeProfile({
			counters = { a = 1, b = "x" },
			gp = { cup = "gold", bad = "diamond" },
			unlocked = { ["1"] = 5, nope = 3 },
		})
		check(p.counters.a == 1 and p.counters.b == nil, "counters")
		check(p.gp.cup == "gold" and p.gp.bad == nil, "gp")
		check(p.unlocked["1"] == 5 and p.unlocked.nope == nil, "unlocked")
		check(AchievementTracker.sanitizeProfile(nil).v == 1, "nil -> clean")
	end,
})

-- ---------------------------------------------------------------- BadgeService mock

type MockService = {
	awarded: { { number } },
	owned: { [number]: boolean },
	failAward: boolean,
	checkCalls: number,
	AwardBadgeAsync: (self: MockService, userId: number, badgeId: number) -> boolean,
	CheckUserBadgesAsync: (self: MockService, userId: number, badgeIds: { number }) -> { number },
}

local function mockService(): MockService
	local svc: MockService
	svc = {
		awarded = {},
		owned = {},
		failAward = false,
		checkCalls = 0,
		AwardBadgeAsync = function(self: MockService, userId: number, badgeId: number)
			if self.failAward then
				error("HTTP 429")
			end
			table.insert(self.awarded, { userId, badgeId })
			self.owned[badgeId] = true
			return true
		end,
		CheckUserBadgesAsync = function(self: MockService, _userId: number, badgeIds: { number })
			self.checkCalls += 1
			assert(#badgeIds <= 10, "batch too large")
			local out: { number } = {}
			for _, b in badgeIds do
				if self.owned[b] then
					table.insert(out, b)
				end
			end
			return out
		end,
	} :: any
	return svc
end

table.insert(tests, {
	name = "badges: award once, nil badge ids are ignored",
	fn = function()
		local svc = mockService()
		local map: { [string]: number } = { ["2"] = 222 }
		local bridge = BadgeBridge.new({
			service = svc :: any,
			getBadgeId = function(id)
				return map[id]
			end,
		})
		check(bridge:award(7, "1") == false, "no badge configured for 1")
		check(#svc.awarded == 0, "BadgeService untouched for nil id")
		check(bridge:award(7, "2") == true, "awarded")
		check(bridge:award(7, "2") == false, "awarded only once")
		check(#svc.awarded == 1, "single call")
	end,
})

table.insert(tests, {
	name = "badges: BadgeService errors are contained",
	fn = function()
		local svc = mockService()
		svc.failAward = true
		local warnings = 0
		local bridge = BadgeBridge.new({
			service = svc :: any,
			getBadgeId = function()
				return 5
			end,
			warn = function()
				warnings += 1
			end,
		})
		check(bridge:award(7, "2") == false and warnings == 1, "pcall swallowed the error")
		svc.failAward = false
		check(bridge:award(7, "2") == true, "retry succeeds because failure was not remembered")
	end,
})

table.insert(tests, {
	name = "badges: retroactive sync awards only newly configured, unowned badges",
	fn = function()
		local svc = mockService()
		svc.owned[111] = true -- already holds the badge for achievement "1"
		local map: { [string]: number } = { ["1"] = 111 }
		local waits = 0
		local bridge = BadgeBridge.new({
			service = svc :: any,
			getBadgeId = function(id)
				return map[id]
			end,
			wait = function()
				waits += 1
			end,
		})
		local unlocked = { "1", "2", "3" }
		check(bridge:syncPlayer(9, unlocked) == 0, "nothing new yet")
		check(#svc.awarded == 0, "owned badge not re-awarded")
		-- the creator configures badges for achievements 2 and 3 later
		map["2"] = 222
		map["3"] = 333
		local fresh = BadgeBridge.new({
			service = svc :: any,
			getBadgeId = function(id)
				return map[id]
			end,
			wait = function()
				waits += 1
			end,
		})
		check(fresh:syncPlayer(9, unlocked) == 2, "two new badges awarded on join")
		check(svc.owned[222] and svc.owned[333], "both owned now")
		check(fresh:syncPlayer(9, unlocked) == 0, "second join awards nothing")
		check(waits > 0, "rate-limit spacing applied")
	end,
})

table.insert(tests, {
	name = "badges: sync batches checks by 10",
	fn = function()
		local svc = mockService()
		local bridge = BadgeBridge.new({
			service = svc :: any,
			getBadgeId = function(id)
				return tonumber(id) :: number
			end,
		})
		local ids: { string } = {}
		for i = 1, 25 do
			table.insert(ids, tostring(100 + i))
		end
		check(bridge:syncPlayer(3, ids) == 25, "all awarded")
		check(svc.checkCalls == 3, "3 batches")
	end,
})

table.insert(tests, {
	name = "view model: tabs, locked/unlocked cards, progress text and secret masking",
	fn = function()
		local snap: AchievementViewModel.Snapshot = {
			unlocked = { ["7"] = 1 },
			progress = { ["1"] = { 14, 21 }, ["7"] = { 10, 10 } },
			badges = { ["7"] = true },
			count = 1,
			total = #AchievementDefs.list,
			tierCounts = { bronze = 2, gold = 1 },
		}
		local all = AchievementViewModel.cards(snap, "all")
		check(#all == #AchievementDefs.list, "all tab lists everything")
		local columbus, powerup, secret
		for _, c in all do
			if c.id == "1" then
				columbus = c
			elseif c.id == "7" then
				powerup = c
			elseif c.id == "10" then
				secret = c
			end
		end
		check(AchievementViewModel.progressText(columbus) == "14 / 21 tracks", "tracks progress")
		check(
			powerup.unlocked and powerup.hasBadge and AchievementViewModel.progressText(powerup) == "Unlocked",
			"unlocked"
		)
		check(secret.name == "???", "locked secret is masked")
		local trophies = AchievementViewModel.cards(snap, "trophies")
		for _, c in trophies do
			check(c.category == "trophies", "trophies tab filter")
		end
		check(#trophies >= 5, "four cup trophies + Platinum Master")
		local sum = AchievementViewModel.summary(snap)
		check(sum.count == 1 and sum.tiers.bronze == 2 and sum.tiers.silver == 0, "summary tier counts")
	end,
})

table.insert(tests, {
	name = "menu flow: Achievements screen opens and returns to the main menu",
	fn = function()
		local st = MenuFlow.create()
		MenuFlow.openAchievements(st)
		check(st.screen == "ACHIEVEMENTS", "opened")
		MenuFlow.back(st)
		check(st.screen == "MENU", "back to menu")
	end,
})

return tests
