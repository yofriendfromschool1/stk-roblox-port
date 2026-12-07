--!strict
-- tests/TeamModeParity.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Deterministic unit tests for CTF & Soccer parity:
--   A) Teammate hit & homing protection (Bowling, Cake, Plunger, Swatter, Bubblegum)
--   B) TeamColorState Red/Blue assignment & clean reset on Menu/Lobby/NormalRace
--   C) CTF flag ground snap via WorldQuery & ArenaMinimap live/carried/dropped tracking
--   D) Generalized TrackObjectWorld.evalCondition mode predicates & boolean expressions

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaMinimap = require("../src/shared/hud/ArenaMinimap")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local ItemTuning = require("../src/shared/ItemTuning")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local RaceHudMath = require("../src/shared/hud/RaceHudMath")
local TeamColorState = require("../src/shared/kart/TeamColorState")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function makeProxy(
	id: number,
	x: number,
	z: number,
	team: number?
): (Flyable.KartProxy, { hits: number, plungers: number })
	local rec = { hits = 0, plungers = 0 }
	local proxy: Flyable.KartProxy = {
		id = id,
		team = team,
		pos = { x = x, y = 0, z = z },
		prevPos = { x = x, y = 0, z = z },
		rot = { w = 1, x = 0, y = 0, z = 0 },
		linVel = { x = 0, y = 0, z = 0 },
		speed = 0,
		width = 1.0,
		height = 0.8,
		length = 1.6,
		rank = id,
		baseMaxSpeed = 22.5,
		isInvulnerable = false,
		isInAnimation = false,
		isShielded = false,
		hasBomb = false,
		onExplode = function()
			rec.hits += 1
		end,
		onShieldHit = function()
			rec.hits += 1
		end,
		onSquash = function()
			rec.hits += 1
		end,
		onPlungerFace = function()
			rec.plungers += 1
		end,
		onRubberBandPull = function()
			rec.hits += 1
		end,
	}
	return proxy, rec
end

local tests: { TestCase } = {
	{
		name = "Soccer/CTF: Bowling, Cake, and Plunger ignore teammates and still hit/home onto enemies",
		fn = function()
			-- 1 = Red shooter at (0,0,0) facing +Z; 2 = Red teammate at (0,0,6); 3 = Blue enemy at (1,0,12)
			local shooter, _ = makeProxy(1, 0, 0, TeamColorState.TEAM_RED)
			local mate, mateRec = makeProxy(2, 0, 6, TeamColorState.TEAM_RED)
			local enemy, enemyRec = makeProxy(3, 0, 12, TeamColorState.TEAM_BLUE)
			local proxies = { shooter, mate, enemy }

			-- Cake homing must skip teammate at z=6 and lock onto enemy at z=12
			shooter.speed = 20
			local wCake = Flyable.createWorld()
			local cake = Flyable.spawnCake(wCake, shooter, proxies, false)
			check(
				cake.targetKartId == 3,
				"cake must lock onto enemy (3), not teammate: " .. tostring(cake.targetKartId)
			)
			for _ = 1, 120 do
				Flyable.step(wCake, proxies, nil, FixedStep.FIXED_DT)
			end
			check(mateRec.hits == 0, "cake must deal zero hits to teammate")
			check(enemyRec.hits > 0, "cake must hit enemy")

			-- Plunger homing & face hit must skip teammate and lock onto/hit enemy
			mateRec.hits, mateRec.plungers = 0, 0
			enemyRec.hits, enemyRec.plungers = 0, 0
			local wPlunger = Flyable.createWorld()
			local plunger = Flyable.spawnPlunger(wPlunger, shooter, proxies, false, true)
			check(plunger.targetKartId == 3, "plunger must lock onto enemy (3), not teammate")
			for _ = 1, 60 do
				Flyable.step(wPlunger, proxies, nil, FixedStep.FIXED_DT)
			end
			check(mateRec.plungers == 0 and mateRec.hits == 0, "plunger must pass through teammate")
			check(enemyRec.plungers > 0, "plunger must hit enemy")

			-- Bowling ball fired directly through teammate hits enemy only
			mateRec.hits, enemyRec.hits = 0, 0
			local wBowl = Flyable.createWorld()
			Flyable.spawnBowling(wBowl, shooter, false)
			for _ = 1, 60 do
				Flyable.step(wBowl, proxies, nil, FixedStep.FIXED_DT)
			end
			check(mateRec.hits == 0, "bowling ball must deal zero hits to teammate")
			check(enemyRec.hits > 0, "bowling ball must hit enemy")

			-- Non-team mode (team = nil): kart 2 is hit normally
			local sN, _ = makeProxy(1, 0, 0, nil)
			local mN, mNRec = makeProxy(2, 0, 6, nil)
			local wNormal = Flyable.createWorld()
			local cN = Flyable.spawnCake(wNormal, sN, { sN, mN }, false)
			check(cN.targetKartId == 2, "non-team mode cake locks onto kart 2")
			for _ = 1, 40 do
				Flyable.step(wNormal, { sN, mN }, nil, FixedStep.FIXED_DT)
			end
			check(mNRec.hits > 0, "non-team mode hits normally")
		end,
	},
	{
		name = "Soccer/CTF: Swatter and floor Bubblegum ignore teammates and hit enemies",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local attacker = KartSolver.createState(prof, { x = 0, y = 0, z = 0 }, 0)
			attacker.team = TeamColorState.TEAM_RED
			attacker.attachmentType = ItemTuning.ATTACHMENT_SWATTER
			attacker.attachmentTicksLeft = FixedStep.timeToTicks(ItemTuning.swatter.DURATION_SEC - 0.5)
			attacker.swatterPhase = ItemTuning.SWATTER_PHASE_AIMING

			local mate = KartSolver.createState(prof, { x = 0, y = 0, z = 1.5 }, 0)
			mate.team = TeamColorState.TEAM_RED
			local enemy = KartSolver.createState(prof, { x = 0, y = 0, z = 1.8 }, 0)
			enemy.team = TeamColorState.TEAM_BLUE

			-- With only teammate in range: swatter must not target or squash teammate
			local hitsMate = KartSolver.checkSwatterHits(
				attacker,
				{ { id = 1, state = attacker }, { id = 2, state = mate } },
				100,
				true
			)
			check(hitsMate == 0 and attacker.swatterTargetId == 0, "swatter must not target teammate")

			-- With enemy in range: swatter targets enemy and discards after hit in soccer/battle
			local hitsEnemy = KartSolver.checkSwatterHits(
				attacker,
				{ { id = 1, state = attacker }, { id = 2, state = mate }, { id = 3, state = enemy } },
				100,
				true
			)
			check(hitsEnemy == 0 and attacker.swatterTargetId == 3, "swatter targets enemy (3)")
			-- Advance past swing-down to trigger hit
			attacker.attachmentTicksLeft = attacker.swatterAnimTicks - 1
			local swingHits = KartSolver.checkSwatterHits(
				attacker,
				{ { id = 1, state = attacker }, { id = 2, state = mate }, { id = 3, state = enemy } },
				110,
				true
			)
			check(swingHits == 1 and attacker.swatterDiscardNow == true, "swatter hits enemy and discards")

			-- Bubblegum dropped by Red kart ignores Red teammate and hits Blue enemy
			local iw = ItemWorld.createEmpty("SOCCER")
			local gum =
				ItemWorld.dropBubblegum(iw, { x = 5, y = 0, z = 5 }, 1, nil, false, nil, TeamColorState.TEAM_RED)
			gum.deactiveTicks = 0
			local mateEvents =
				ItemWorld.checkHits(iw, { x = 5, y = 0, z = 5 }, 2, nil, nil, false, TeamColorState.TEAM_RED)
			check(#mateEvents == 0, "teammate must not trigger teammate bubblegum")
			local enemyEvents =
				ItemWorld.checkHits(iw, { x = 5, y = 0, z = 5 }, 3, nil, nil, false, TeamColorState.TEAM_BLUE)
			check(#enemyEvents == 1 and enemyEvents[1].isBubblegum, "enemy triggers bubblegum")
		end,
	},
	{
		name = "TeamColorState assigns Red/Blue in CTF and Soccer and resets on Menu/NormalRace",
		fn = function()
			local tracker = TeamColorState.createTracker()
			local ctfSnap = {
				kind = "CAPTURE_THE_FLAG",
				teams = { ["1"] = TeamColorState.TEAM_RED, ["2"] = TeamColorState.TEAM_BLUE },
			}
			local diff1 = TeamColorState.sync(tracker, "RACING", ctfSnap, { "1", "2" })
			check(
				diff1["1"] == TeamColorState.TEAM_RED and diff1["2"] == TeamColorState.TEAM_BLUE,
				"CTF teams assigned"
			)
			check(TeamColorState.getPalette(TeamColorState.TEAM_RED).label == "RED", "Red palette")
			check(TeamColorState.getPalette(TeamColorState.TEAM_BLUE).label == "BLUE", "Blue palette")

			-- Returning to MENU clears all applied teams
			local diffMenu = TeamColorState.sync(tracker, "MENU", ctfSnap, { "1", "2" })
			check(diffMenu["1"] == nil and diffMenu["2"] == nil and next(tracker.applied) == nil, "cleared on MENU")

			-- Soccer assigns teams; Normal Race clears them
			local soccerSnap = {
				kind = "SOCCER",
				teams = { ["1"] = TeamColorState.TEAM_BLUE, ["2"] = TeamColorState.TEAM_RED },
			}
			TeamColorState.sync(tracker, "RACING", soccerSnap, { "1", "2" })
			check(tracker.applied["1"] == TeamColorState.TEAM_BLUE, "Soccer Blue team")
			TeamColorState.sync(tracker, "RACING", { kind = "NORMAL_RACE" }, { "1", "2" })
			check(next(tracker.applied) == nil, "cleared in NORMAL_RACE")
		end,
	},
	{
		name = "ArenaSession snaps olivermath CTF flag bases to floor and ArenaMinimap tracks base/carried/dropped",
		fn = function()
			local oliver = ArenaData.get("olivermath")
			check(oliver ~= nil and oliver.redFlag ~= nil and oliver.blueFlag ~= nil, "olivermath arena data")
			local arena = oliver :: ArenaData.SimArena
			local mockQuery: any = {
				raycast = function(origin: { x: number, y: number, z: number })
					return {
						point = { x = origin.x, y = -0.09, z = origin.z },
						normal = { x = 0, y = 1, z = 0 },
						materialName = "stk_generic_gridA.png",
					}
				end,
			}
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "CAPTURE_THE_FLAG",
				difficulty = "best",
				ids = { "1", "2" },
				humans = { "1" },
				teams = { ["1"] = ArenaModeTuning.TEAM_RED, ["2"] = ArenaModeTuning.TEAM_BLUE },
				slots = { ["1"] = 0, ["2"] = 1 },
				config = { captureLimit = 3 },
				worldQuery = mockQuery,
			})
			local ctf = sess.ctf :: any
			check(math.abs(ctf.red.base.y - -0.09) < 1e-4, "red flag base snapped to floor")
			check(math.abs(ctf.blue.base.y - -0.09) < 1e-4, "blue flag base snapped to floor")

			local bounds = RaceHudMath.computeMinimapBounds({
				{ x = -100, z = -100 },
				{ x = 100, z = 100 },
			})

			-- At base
			local snapBase = {
				kind = "CAPTURE_THE_FLAG",
				red = { status = "base", holder = nil, pos = { 45, 0, 83 }, base = { 45, 0, 83 } },
				blue = { status = "base", holder = nil, pos = { -86, 0, -70 }, base = { -86, 0, -70 } },
			}
			local fBase = ArenaMinimap.computeCtfFlags(snapBase, "1", { x = 0, z = 0 }, {}, bounds, 160, 160, 1.0)
			check(fBase ~= nil and not fBase.red.showBaseGhost and fBase.red.alpha == 1, "at base")

			-- Carried by remote kart "2"
			local snapHeld = {
				kind = "CAPTURE_THE_FLAG",
				red = { status = "held", holder = "2", pos = { 45, 0, 83 }, base = { 45, 0, 83 } },
				blue = { status = "base", holder = nil, pos = { -86, 0, -70 }, base = { -86, 0, -70 } },
			}
			local fHeld = ArenaMinimap.computeCtfFlags(
				snapHeld,
				"1",
				{ x = 0, z = 0 },
				{ { id = "2", x = -12, z = 24 } },
				bounds,
				160,
				160,
				1.0
			)
			check(
				fHeld ~= nil
					and fHeld.red.carried
					and fHeld.red.carrierId == "2"
					and fHeld.red.worldX == -12
					and fHeld.red.worldZ == 24
					and fHeld.red.showBaseGhost,
				"carried flag follows carrier kart"
			)

			-- Dropped on floor (blinking alpha)
			local snapDrop = {
				kind = "CAPTURE_THE_FLAG",
				red = { status = "dropped", holder = nil, pos = { 10, 0, -20 }, base = { 45, 0, 83 } },
				blue = { status = "base", holder = nil, pos = { -86, 0, -70 }, base = { -86, 0, -70 } },
			}
			local fDrop = ArenaMinimap.computeCtfFlags(snapDrop, "1", { x = 0, z = 0 }, {}, bounds, 160, 160, 0.25)
			check(
				fDrop ~= nil and fDrop.red.status == "dropped" and fDrop.red.showBaseGhost and fDrop.red.worldX == 10,
				"dropped flag tracked"
			)
		end,
	},
	{
		name = "TrackObjectWorld.evalCondition supports all STK mode tokens, negations, and compound expressions",
		fn = function()
			check(TrackObjectWorld.evalCondition("battle", false, "THREE_STRIKES"), "battle in 3strikes")
			check(TrackObjectWorld.evalCondition("battle", false, "CAPTURE_THE_FLAG"), "battle in CTF")
			check(not TrackObjectWorld.evalCondition("battle", false, "SOCCER"), "not battle in soccer")
			check(TrackObjectWorld.evalCondition("soccer", false, "SOCCER"), "soccer in soccer")
			check(TrackObjectWorld.evalCondition("3strikes", false, "THREE_STRIKES"), "3strikes")
			check(TrackObjectWorld.evalCondition("ffa", false, "FREE_FOR_ALL"), "ffa")
			check(TrackObjectWorld.evalCondition("egg-hunt", false, "EASTER_EGG_HUNT"), "egg-hunt")
			check(TrackObjectWorld.evalCondition("during-race", false, "NORMAL_RACE"), "during-race")
			check(
				not TrackObjectWorld.evalCondition("during-race", false, "CAPTURE_THE_FLAG"),
				"not during-race in CTF"
			)
			check(TrackObjectWorld.evalCondition("!ctf", false, "SOCCER"), "!ctf in soccer")
			check(not TrackObjectWorld.evalCondition("!ctf", false, "CAPTURE_THE_FLAG"), "!ctf false in CTF")
			check(
				TrackObjectWorld.evalCondition("battle && !ctf", false, "FREE_FOR_ALL"),
				"compound battle && !ctf in FFA"
			)
			check(
				not TrackObjectWorld.evalCondition("battle && !ctf", false, "CAPTURE_THE_FLAG"),
				"compound battle && !ctf false in CTF"
			)
		end,
	},
}

return tests
