--!strict
-- tests/BadgeTriggers.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Every configured Roblox Badge, earned through the real AchievementService hooks that GreyboxKartServer calls, with
-- BadgeService / DataStoreService / Players mocked. Also the throttle, duplicate-call and end-of-match paths.

local fs = require("@lune/fs")
local luau = require("@lune/luau")

local AchievementDefs = require("../src/shared/achievements/AchievementDefs")
local AchievementTracker = require("../src/shared/achievements/AchievementTracker")
local BadgeBridge = require("../src/shared/achievements/BadgeBridge")
local BadgeConfig = require("../src/shared/achievements/BadgeConfig")
local TimeTrialSanity = require("../src/shared/achievements/TimeTrialSanity")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local FollowTheLeader = require("../src/shared/race/modes/FollowTheLeader")
local GrandPrixData = require("../src/shared/race/modes/GrandPrixData")

local MODULES: { [string]: any } = {
	["ReplicatedStorage/Shared/achievements/AchievementDefs"] = AchievementDefs,
	["ReplicatedStorage/Shared/achievements/AchievementTracker"] = AchievementTracker,
	["ReplicatedStorage/Shared/achievements/BadgeBridge"] = BadgeBridge,
	["ReplicatedStorage/Shared/achievements/BadgeConfig"] = BadgeConfig,
	["ReplicatedStorage/Shared/race/modes/GrandPrixData"] = GrandPrixData,
	["ReplicatedStorage/Shared/achievements/TimeTrialSanity"] = TimeTrialSanity,
}

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

-- ---------------------------------------------------------------- harness

local function node(path: string): any
	return setmetatable({ path = path }, {
		__index = function(_, key: string): any
			if key == "WaitForChild" then
				return function(_: any, name: string)
					return node(path .. "/" .. name)
				end
			end
			return node(path .. "/" .. key)
		end,
	})
end

type World = {
	service: any, -- the loaded AchievementService module
	awards: { { number } }, -- { userId, badgeId } per AwardBadgeAsync call
	owned: { [string]: boolean }, -- "userId:badgeId"
	throttleAward: boolean,
	legacyCalls: number,
	warnings: { string },
	stored: { [string]: any },
	saves: number,
	blockSaves: boolean,
	join: (userId: number) -> any,
	leave: (player: any) -> (),
}

local function newWorld(): World
	local world = {
		awards = {},
		owned = {},
		throttleAward = false,
		legacyCalls = 0,
		warnings = {},
		stored = {},
		saves = 0,
		blockSaves = false,
	} :: any
	local function key(userId: number, badgeId: number): string
		return string.format("%d:%.0f", userId, badgeId)
	end
	local function legacy()
		world.legacyCalls += 1
		return nil
	end
	local badgeService = {
		AwardBadgeAsync = function(_: any, userId: number, badgeId: number): boolean
			table.insert(world.awards, { userId, badgeId })
			if world.throttleAward then
				error("HTTP 429 (Too Many Requests)")
			end
			world.owned[key(userId, badgeId)] = true
			return true
		end,
		CheckUserBadgesAsync = function(_: any, userId: number, badgeIds: { number }): { number }
			assert(#badgeIds <= 10, "batch too large")
			local out: { number } = {}
			for _, id in badgeIds do
				if world.owned[key(userId, id)] then
					table.insert(out, id)
				end
			end
			return out
		end,
		-- Not used by OpenKart (the Async calls above replace them); counted so a switch back is noticed.
		AwardBadge = legacy,
		UserHasBadgeAsync = legacy,
		GetBadgeInfoAsync = legacy,
	}
	local store = {
		GetAsync = function(_: any, k: string): any
			return world.stored[k]
		end,
		UpdateAsync = function(_: any, k: string, transform: (any) -> any)
			if world.blockSaves then
				coroutine.yield()
			end
			world.stored[k] = transform(world.stored[k])
			world.saves += 1
		end,
	}
	local players: { any } = {}
	local onAdded: ((any) -> ())? = nil
	local onRemoving: ((any) -> ())? = nil
	local services: { [string]: any } = {
		BadgeService = badgeService,
		DataStoreService = {
			GetDataStore = function()
				return store
			end,
		},
		Players = {
			PlayerAdded = {
				Connect = function(_: any, f: (any) -> ())
					onAdded = f
				end,
			},
			PlayerRemoving = {
				Connect = function(_: any, f: (any) -> ())
					onRemoving = f
				end,
			},
			GetPlayers = function()
				return players
			end,
		},
		ReplicatedStorage = node("ReplicatedStorage"),
		RunService = {
			IsStudio = function()
				return false
			end,
		},
	}
	local environment = {
		game = {
			GetService = function(_: any, name: string)
				return assert(services[name], name)
			end,
			BindToClose = function() end,
		},
		require = function(target: any)
			return assert(MODULES[rawget(target, "path")], rawget(target, "path"))
		end,
		task = {
			spawn = function(f: (...any) -> (), ...: any)
				local co = coroutine.create(f)
				local ok, err = coroutine.resume(co, ...)
				if not ok then
					error(err, 0)
				end
				return co
			end,
			wait = function(seconds: number?)
				if seconds ~= nil and seconds >= 60 then
					coroutine.yield() -- the autosave loop: park it
				end
			end,
		},
		warn = function(...: any)
			table.insert(world.warnings, tostring((...)))
		end,
		Instance = {
			new = function()
				return { FireClient = function() end } -- the unlock toast
			end,
		},
	}
	local chunk = luau.load(fs.readFile("src/server/AchievementService.lua"), {
		debugName = "AchievementService",
		environment = environment,
		injectGlobals = true,
	})
	world.service = chunk()
	local started = false
	world.join = function(userId: number): any
		local player = { UserId = userId, Parent = true }
		table.insert(players, player)
		if not started then
			started = true
			world.service.start({})
		else
			assert(onAdded, "not started")(player)
		end
		return player
	end
	world.leave = function(player: any)
		assert(onRemoving, "not started")(player)
		table.remove(players, assert(table.find(players, player), "not joined"))
	end
	return world
end

local function awardsOf(world: World, userId: number, achievementId: string): number
	local badgeId = BadgeConfig.get(achievementId)
	local n = 0
	for _, a in world.awards do
		if a[1] == userId and a[2] == badgeId then
			n += 1
		end
	end
	return n
end

-- ---------------------------------------------------------------- gameplay, as GreyboxKartServer reports it

local UID = 90001
local ME = tostring(UID)

type Race = { raceType: string?, trackId: string?, difficulty: string?, ais: number?, ghost: boolean? }

-- The server's ghost store as AchievementService sees it: every record asked for holds `storedMs`.
local function ghostLookup(count: number, storedMs: number): any
	local slots = {}
	for i = 1, count do
		table.insert(slots, { kind = "global", userId = 100 + i })
	end
	return {
		configKey = "sandtrack_3l_fwd",
		slots = slots,
		fetch = function()
			return { meta = { totalTimeMs = storedMs } }
		end,
	}
end

local function start(s: any, race: Race?)
	local r: Race = race or {}
	local ais = r.ais or 4
	s.onRaceStart(UID, {
		raceType = r.raceType or "NORMAL_RACE",
		difficulty = r.difficulty or "intermediate",
		trackId = r.trackId or "sandtrack",
		ghost = r.ghost,
		numKarts = ais + 1,
		numAIs = ais,
	}, if r.ghost then ghostLookup(ais, 200000) else nil)
end

local function finish(s: any, position: number, extra: { [string]: any }?)
	local e: { [string]: any } = { finished = true, position = position, laps = 3, defaultLaps = 3, numAIs = 4 }
	for k, v in extra or {} do
		e[k] = v
	end
	s.onRaceEnd(UID, e)
end

local function win(s: any, race: Race?)
	start(s, race)
	finish(s, 1, { numAIs = (race and race.ais) or 4 })
end

-- A 1000 m lap: three laps cannot be driven in under about 44 s.
local LAP_M = 1000

local function finishTimeTrial(s: any, ghosts: number, timeSec: number)
	finish(s, 1, { numAIs = ghosts, timeSec = timeSec, lapLengthM = LAP_M })
end

local function winTimeTrial(s: any, ghosts: number, timeSec: number?)
	start(s, { raceType = "TIME_TRIAL", ghost = true, ais = ghosts })
	finishTimeTrial(s, ghosts, timeSec or 120)
end

-- Follow the leader ends through ModeDirector's finishing order: the leader first, then the winner.
local function endFollowTheLeader(s: any, ranking: { string })
	local alive: { [string]: boolean } = {}
	for _, id in ranking do
		alive[id] = true
	end
	s.onModeFinished(FollowTheLeader.finalOrder({ leaderId = "ai_1", alive = alive, eliminated = {} } :: any, ranking))
end

local function times(n: number, f: (i: number) -> ())
	for i = 1, n do
		f(i)
	end
end

type Scenario = { prepare: (s: any) -> (), trigger: (s: any) -> () }

local function counted(prepare: (any) -> (), one: (any, number) -> (), n: number): Scenario
	return {
		prepare = function(s)
			prepare(s)
			times(n - 1, function(i)
				one(s, i)
			end)
		end,
		trigger = function(s)
			one(s, n)
		end,
	}
end

local function cups(difficulty: string): Scenario
	return counted(function() end, function(s, i)
		s.onGpFinished(UID, GrandPrixData[i].id, difficulty)
	end, #GrandPrixData)
end

local tracks = AchievementDefs.OFFICIAL_RACE_TRACKS

local scenarios: { [string]: Scenario } = {
	["1"] = counted(function() end, function(s, i)
		start(s, { trackId = tracks[i] })
		finish(s, 4)
	end, #tracks),
	["2"] = counted(start, function(s, i)
		s.onKartHit(UID, "bowling", "victim" .. i)
	end, 10),
	["3"] = counted(start, function(s)
		s.onKartHit(UID, "cake", "same")
	end, 5),
	["4"] = {
		prepare = start,
		trigger = function(s)
			finish(s, 3, { laps = 6, defaultLaps = 3 })
		end,
	},
	["5"] = counted(start, function(s)
		s.onSkid(UID)
	end, 5),
	["6"] = {
		prepare = function(s)
			win(s)
			winTimeTrial(s, 2)
			start(s, { raceType = "FOLLOW_THE_LEADER" })
		end,
		trigger = function(s)
			endFollowTheLeader(s, { "ai_1", ME, "ai_2" })
		end,
	},
	["7"] = counted(start, function(s)
		s.onPowerupUsed(UID)
	end, 10),
	["8"] = counted(function() end, function(s)
		win(s)
	end, 5),
	["9"] = counted(start, function(s)
		s.onBananaHit(UID)
	end, 5),
	["11"] = counted(start, function(s)
		s.onKartHit(UID, "swatter", "victim")
	end, 5),
	["12"] = counted(function() end, function(s)
		win(s, { difficulty = "expert", ais = 5 })
	end, 10),
	trophy_bronze = cups("novice"),
	trophy_silver = cups("intermediate"),
	trophy_gold = cups("expert"),
	trophy_platinum = cups("best"),
	first_win = {
		prepare = function(s)
			start(s, { ais = 3 })
		end,
		trigger = function(s)
			finish(s, 1, { numAIs = 3 })
		end,
	},
	ranked_debut = {
		prepare = function() end,
		trigger = function(s)
			s.onRankedFinished(UID)
		end,
	},
	soccer_hat_trick = counted(function(s)
		start(s, { raceType = "SOCCER" })
	end, function(s)
		s.onSoccerGoal(UID)
	end, 3),
	ctf_capture = {
		prepare = function(s)
			start(s, { raceType = "CAPTURE_THE_FLAG" })
		end,
		trigger = function(s)
			s.onCtfCapture(UID)
		end,
	},
	ghost_beater = {
		prepare = function(s)
			start(s, { raceType = "TIME_TRIAL", ghost = true, ais = 1 })
		end,
		trigger = function(s)
			finishTimeTrial(s, 1, 120)
		end,
	},
	battle_victor = {
		prepare = function(s)
			start(s, { raceType = "THREE_STRIKES" })
		end,
		trigger = function(s)
			s.onModeFinished({ ME, "ai_1" })
		end,
	},
}

local MASTER_NEEDS = { "1", "2", "3", "4", "5", "6", "7", "8", "9", "11", "12" }

scenarios.platinum_master = {
	prepare = function(s)
		for _, id in MASTER_NEEDS do
			scenarios[id].prepare(s)
			scenarios[id].trigger(s)
		end
		times(#GrandPrixData - 1, function(i)
			s.onGpFinished(UID, GrandPrixData[i].id, "best")
		end)
	end,
	trigger = function(s)
		s.onGpFinished(UID, GrandPrixData[#GrandPrixData].id, "best")
	end,
}

local tests: { TestCase } = {}

table.insert(tests, {
	name = "config: 22 badges, each a distinct positive integer id with a definition and a trigger scenario",
	fn = function()
		check(#BadgeConfig.BADGEABLE == 22, "22 badgeable achievements")
		local seen: { [number]: string } = {}
		for _, id in BadgeConfig.BADGEABLE do
			local badgeId = BadgeConfig.get(id)
			check(badgeId ~= nil, "no badge id for " .. id)
			local n = badgeId :: number
			check(n > 0 and n % 1 == 0 and n <= 2 ^ 53, "bad badge id for " .. id)
			check(seen[n] == nil, "duplicate badge id: " .. id .. " and " .. tostring(seen[n]))
			seen[n] = id
			check(AchievementDefs.byId[id] ~= nil, "no definition for " .. id)
			check(scenarios[id] ~= nil, "no trigger scenario for " .. id)
		end
	end,
})

for _, id in BadgeConfig.BADGEABLE do
	table.insert(tests, {
		name = "trigger: " .. id .. " (" .. AchievementDefs.byId[id].name .. ") is awarded by its gameplay event",
		fn = function()
			local world = newWorld()
			world.service.attachForAudit(UID)
			local scenario = scenarios[id]
			scenario.prepare(world.service)
			check(awardsOf(world, UID, id) == 0, "awarded before the final event")
			scenario.trigger(world.service)
			check(awardsOf(world, UID, id) == 1, "badge not awarded exactly once")
			check(world.legacyCalls == 0, "legacy BadgeService API used")
		end,
	})
end

table.insert(tests, {
	name = "time trial: 2 beaten ghosts count towards Gold driver, 1 does not, and neither is an AI win",
	fn = function()
		local cfg = MenuFlow.sanitizeSessionConfig({
			raceType = "TIME_TRIAL",
			ghostSlots = {
				{ kind = "pb", userId = 1 },
				{ kind = "global", userId = 2 },
				{ kind = "global", userId = 3 },
			},
		})
		check(#(cfg.ghostSlots :: any) == AchievementDefs.TT_WIN_MIN_GHOSTS, "the menu's ghost limit changed")
		local world = newWorld()
		local tr = world.service.attachForAudit(UID)
		winTimeTrial(world.service, 1)
		check(tr.profile.counters["won-tt-races"] == nil, "one ghost is not enough")
		times(5, function()
			winTimeTrial(world.service, 2)
		end)
		check(tr.profile.counters["won-tt-races"] == 5, "two ghosts count")
		check(tr.profile.unlocked.first_win == nil and tr.profile.unlocked["8"] == nil, "not wins against 3 AIs")
	end,
})

table.insert(tests, {
	name = "time trial floor: driveline length x laps at the top boost speed",
	fn = function()
		local square = { { x = 0, z = 0 }, { x = 100, z = 0 }, { x = 100, z = 100 }, { x = 0, z = 100 } }
		check(TimeTrialSanity.drivelineLengthM(square) == 400, "closed loop length")
		check(TimeTrialSanity.drivelineLengthM({}) == 0, "no driveline")
		-- 26.25 base (heavy, SuperTux) + zipper 15 + nitro 5.5 + slipstream 3 + rubber band 7 + skids 4.5 + 6.5
		check(math.abs(TimeTrialSanity.MAX_BOOST_SPEED_MPS - 67.75) < 1e-9, "top speed from the tuning tables")
		local floor = TimeTrialSanity.minRaceTimeSec(LAP_M, 3)
		check(math.abs(floor - 3000 / 67.75) < 1e-9, "floor")
		check(TimeTrialSanity.isPlausible(floor, LAP_M, 3), "the floor itself passes")
		check(not TimeTrialSanity.isPlausible(floor - 0.01, LAP_M, 3), "faster is rejected")
		check(not TimeTrialSanity.isPlausible(nil, LAP_M, 3), "no time is rejected")
		check(TimeTrialSanity.minRaceTimeSec(nil, 3) == 6, "2 s a lap without a driveline")
		check(not TimeTrialSanity.isPlausible(5, 0, 3), "still a floor without a driveline")
	end,
})

table.insert(tests, {
	name = "spoofed time trial: an impossibly fast run earns no ghost badge and no Gold driver",
	fn = function()
		local world = newWorld()
		local tr = world.service.attachForAudit(UID)
		win(world.service)
		start(world.service, { raceType = "FOLLOW_THE_LEADER" })
		endFollowTheLeader(world.service, { "ai_1", ME, "ai_2" })
		for _, spoofed in { 0, 0.01, 1, 44.2 } do
			winTimeTrial(world.service, 2, spoofed)
		end
		-- a run that reports no time at all
		start(world.service, { raceType = "TIME_TRIAL", ghost = true, ais = 2 })
		finish(world.service, 1, { numAIs = 2, beatGhost = true })
		check(tr.profile.counters["ghost-beaten"] == nil, "no ghost counted as beaten")
		check(tr.profile.counters["won-tt-races"] == nil, "no time-trial win")
		check(awardsOf(world, UID, "ghost_beater") == 0, "no Ghost Beater")
		check(awardsOf(world, UID, "6") == 0, "no Gold driver")
		check(#world.warnings == 5, "each rejected run is logged")

		winTimeTrial(world.service, 2, 44.3) -- just over the floor
		check(awardsOf(world, UID, "ghost_beater") == 1, "a legitimate ghost win is awarded")
		check(awardsOf(world, UID, "6") == 1, "and completes Gold driver")
	end,
})

-- One time trial against `records` (slot -> stored ms; false = no record), finished in `timeSec`, with a caller that
-- claims a ghost win whatever the store says. Returns the profile counters.
local function spoofedRun(records: { any }, timeSec: number): any
	local world = newWorld()
	local tr = world.service.attachForAudit(UID)
	local slots = {}
	for i = 1, #records do
		table.insert(slots, { kind = "global", userId = i })
	end
	world.service.onRaceStart(UID, {
		raceType = "TIME_TRIAL",
		difficulty = "intermediate",
		trackId = "sandtrack",
		ghost = true,
		numKarts = 1,
		numAIs = #records,
	}, {
		configKey = "sandtrack_3l_fwd",
		slots = slots,
		fetch = function(configKey: string, _kind: string, userId: number): any
			check(configKey == "sandtrack_3l_fwd", "looked up the raced track and laps")
			local ms = records[userId]
			return if ms then { meta = { totalTimeMs = ms } } else nil
		end,
	})
	finish(world.service, 1, { numAIs = 2, beatGhost = true, timeSec = timeSec, lapLengthM = LAP_M })
	check(tr.profile.counters["with-ghost-finished"] == 1, "the finish itself still counts")
	return tr.profile.counters
end

local function uncredited(c: any, why: string)
	check(c["ghost-beaten"] == nil, why .. ": no ghost beaten")
	check(c["won-tt-races"] == nil, why .. ": no time-trial win")
end

table.insert(tests, {
	name = "ghost anti-spoofing: only the stored times decide a time trial, not the caller's claim",
	fn = function()
		uncredited(spoofedRun({ 90000, 90000 }, 120), "both stored ghosts are faster")
		uncredited(spoofedRun({ 200000, 90000 }, 120), "one stored ghost is faster")
		uncredited(spoofedRun({ 200000, false }, 120), "one ghost has no stored record")
		uncredited(spoofedRun({ false, false }, 120), "no stored record at all")
		uncredited(spoofedRun({ 200000, 120000 }, 120), "a tie is not a win")
		local won = spoofedRun({ 200000, 120001 }, 120)
		check(won["ghost-beaten"] == 1 and won["won-tt-races"] == 1, "beating every stored ghost counts")
	end,
})

table.insert(tests, {
	name = "ghost anti-spoofing: the times are read at race start, and a personal best is the racer's own",
	fn = function()
		local world = newWorld()
		local tr = world.service.attachForAudit(UID)
		local stored = 100000
		local asked: { number } = {}
		local ctx = {
			raceType = "TIME_TRIAL",
			difficulty = "intermediate",
			trackId = "sandtrack",
			ghost = true,
			numKarts = 1,
			numAIs = 1,
		}
		world.service.onRaceStart(UID, ctx, {
			configKey = "sandtrack_3l_fwd",
			slots = { { kind = "pb", userId = 1 } },
			fetch = function(_key: string, _kind: string, userId: number): any
				table.insert(asked, userId)
				return { meta = { totalTimeMs = stored } }
			end,
		})
		check(asked[1] == UID and #asked == 1, "the client's user id is ignored for a personal best")
		stored = 500000 -- anything saved during the race (this run's own new best) is not what it is compared with
		finish(world.service, 1, { timeSec = 120, lapLengthM = LAP_M })
		uncredited(tr.profile.counters, "slower than the best held at the start")

		-- a store that errors, or has not answered by the finish
		for _, fetch in
			{
				function(): any
					error("DataStore down")
				end,
				function(): any
					coroutine.yield()
					return { meta = { totalTimeMs = 500000 } }
				end,
			} :: { () -> any }
		do
			world.service.onRaceStart(UID, ctx, {
				configKey = "sandtrack_3l_fwd",
				slots = { { kind = "global", userId = 2 } },
				fetch = fetch,
			})
			finish(world.service, 1, { beatGhost = true, timeSec = 120, lapLengthM = LAP_M })
		end
		uncredited(tr.profile.counters, "no stored time available")
	end,
})

-- One beaten time trial against the given ghost slots; returns the profile counters.
local function beatenRun(slots: { any }): any
	local world = newWorld()
	local tr = world.service.attachForAudit(UID)
	world.service.onRaceStart(UID, {
		raceType = "TIME_TRIAL",
		difficulty = "intermediate",
		trackId = "sandtrack",
		ghost = true,
		numKarts = 1,
		numAIs = #slots,
	}, {
		configKey = "sandtrack_3l_fwd",
		slots = slots,
		fetch = function(): any
			return { meta = { totalTimeMs = 200000 } }
		end,
	})
	finish(world.service, 1, { numAIs = #slots, timeSec = 120, lapLengthM = LAP_M })
	return tr.profile.counters
end

table.insert(tests, {
	name = "Gold driver: your own global ghost beside your personal best is one opponent, not two",
	fn = function()
		local selfTwice = beatenRun({ { kind = "pb", userId = UID }, { kind = "global", userId = UID } })
		check(selfTwice["ghost-beaten"] == 1, "beating your own ghosts still beats a ghost")
		check(selfTwice["won-tt-races"] == nil, "but is not a win against two")
		-- the client's user id on a personal best is ignored, so it cannot disguise the duplicate
		local disguised = beatenRun({ { kind = "pb", userId = 999 }, { kind = "global", userId = UID } })
		check(disguised["won-tt-races"] == nil, "a disguised self ghost is still one opponent")

		local oneAndMe = beatenRun({ { kind = "pb", userId = UID }, { kind = "global", userId = 101 } })
		check(oneAndMe["won-tt-races"] == 1, "one other driver plus your personal best counts")
		local twoOthers = beatenRun({ { kind = "global", userId = 101 }, { kind = "global", userId = 102 } })
		check(twoOthers["won-tt-races"] == 1, "two other drivers count")
		local oneOther = beatenRun({ { kind = "global", userId = 101 } })
		check(oneOther["won-tt-races"] == nil, "one other driver alone does not")
	end,
})

table.insert(tests, {
	name = "mode finish: follow the leader third place loses, an egg hunt keeps the win streak",
	fn = function()
		local world = newWorld()
		local tr = world.service.attachForAudit(UID)
		start(world.service, { raceType = "FOLLOW_THE_LEADER" })
		endFollowTheLeader(world.service, { "ai_1", "ai_2", ME })
		check(tr.profile.counters["won-ftl-races"] == nil, "third is not a win")
		check(not tr:raceActive(), "the race is closed")

		times(4, function()
			win(world.service)
		end)
		start(world.service, { raceType = "EASTER_EGG_HUNT", ais = 0 })
		world.service.onModeFinished({ ME })
		win(world.service)
		check(awardsOf(world, UID, "8") == 1, "5 wins around an egg hunt are consecutive")
	end,
})

table.insert(tests, {
	name = "throttled AwardBadgeAsync: no error, one call per unlock, retried on the next join",
	fn = function()
		local world = newWorld()
		world.throttleAward = true
		local player = world.join(UID)
		times(3, function()
			world.service.onRankedFinished(UID)
		end)
		check(awardsOf(world, UID, "ranked_debut") == 1, "later events do not call again")
		check(#world.warnings == 1, "the failure is logged")
		world.throttleAward = false
		world.leave(player)
		world.join(UID)
		check(awardsOf(world, UID, "ranked_debut") == 2, "retried once from the saved profile")
		check(world.owned[string.format("%d:%.0f", UID, BadgeConfig.get("ranked_debut") :: number)], "now owned")
	end,
})

table.insert(tests, {
	name = "join: every saved achievement is awarded once, owned badges are never sent again",
	fn = function()
		local world = newWorld()
		local unlocked: { [string]: number } = {}
		for _, id in BadgeConfig.BADGEABLE do
			unlocked[id] = 1
		end
		world.stored["Achievements_" .. UID] = { v = 1, unlocked = unlocked }
		local player = world.join(UID)
		check(#world.awards == #BadgeConfig.BADGEABLE, "all badges awarded")
		for _, id in BadgeConfig.BADGEABLE do
			check(awardsOf(world, UID, id) == 1, "once each: " .. id)
		end
		world.leave(player)
		world.join(UID)
		check(#world.awards == #BadgeConfig.BADGEABLE, "nothing sent again")
		check(world.legacyCalls == 0, "legacy BadgeService API used")
	end,
})

table.insert(tests, {
	name = "a slow DataStore does not hold up the end of a race",
	fn = function()
		local world = newWorld()
		world.join(UID)
		win(world.service)
		local before = world.saves
		world.blockSaves = true
		local returned = false
		local co = coroutine.create(function()
			win(world.service)
			returned = true
		end)
		local ok, err = coroutine.resume(co)
		check(ok, tostring(err))
		check(returned and world.saves == before, "onRaceEnd returned while the save was still waiting")
	end,
})

table.insert(tests, {
	name = "bridge: a second call during a yielding award is not sent; a failed check waits before the next batch",
	fn = function()
		local calls = 0
		local waits = 0
		local bridge = BadgeBridge.new({
			service = {
				AwardBadgeAsync = function()
					calls += 1
					coroutine.yield()
					return true
				end,
				CheckUserBadgesAsync = function(): { number }
					error("HTTP 429")
				end,
			} :: any,
			getBadgeId = function(id)
				return tonumber(id) or 7
			end,
			wait = function()
				waits += 1
			end,
		})
		local first = coroutine.create(function()
			bridge:award(5, "7")
		end)
		local ok, err = coroutine.resume(first)
		check(ok, tostring(err))
		check(bridge:award(5, "7") == false and calls == 1, "in flight")
		local ids: { string } = {}
		for i = 1, 25 do
			table.insert(ids, tostring(100 + i))
		end
		check(bridge:syncPlayer(5, ids) == 0 and calls == 1, "nothing awarded blind")
		check(waits == 3, "paused after each failed batch")
	end,
})

table.insert(tests, {
	name = "server wiring: GreyboxKartServer calls every achievement hook, and both finishing-order handlers",
	fn = function()
		local source = fs.readFile("src/server/GreyboxKartServer.lua")
		for _, hook in
			{
				"onRaceStart",
				"onRaceEnd",
				"onLapEnd",
				"onPowerupUsed",
				"onSkid",
				"onBananaHit",
				"onKartHit",
				"onSoccerGoal",
				"onCtfCapture",
				"onRankedFinished",
				"onGpFinished",
			}
		do
			check(string.find(source, "AchievementService." .. hook .. "(", 1, true) ~= nil, "not called: " .. hook)
		end
		local _, finishes = string.gsub(source, "AchievementService%.onModeFinished%(ev%.order%)", "")
		check(finishes == 2, "arena and follow-the-leader / egg-hunt finishes")
		for _, field in
			{
				"timeSec = RaceState.getRaceElapsedSec(entry.state.race.finishTick)",
				"fetch = GhostStore.fetchBlob",
				"lapLengthM = TimeTrialSanity.drivelineLengthM(",
			}
		do
			check(string.find(source, field, 1, true) ~= nil, "lap finish must report " .. field)
		end
	end,
})

return tests
