--!strict
-- tests/BattleModes.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- 3-Strikes elimination, Free For All scoring, Capture the Flag pickup / drop / return / capture, teams,
-- battle respawn and spare tires.

local ArenaFixtures = require("./support/ArenaFixtures")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local BattleSpawn = require("../src/shared/race/modes/BattleSpawn")
local CaptureTheFlag = require("../src/shared/race/modes/CaptureTheFlag")
local FreeForAll = require("../src/shared/race/modes/FreeForAll")
local SpareTire = require("../src/shared/race/modes/SpareTire")
local TeamAssign = require("../src/shared/race/modes/TeamAssign")
local ThreeStrikes = require("../src/shared/race/modes/ThreeStrikes")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local TPS = ArenaModeTuning.TICKS_PER_SECOND
local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE

local function kinds(events: { { kind: string } }): { string }
	local out: { string } = {}
	for _, e in events do
		table.insert(out, e.kind)
	end
	return out
end

local function has(events: { { kind: string } }, kind: string): boolean
	for _, e in events do
		if e.kind == kind then
			return true
		end
	end
	return false
end

local tests: { TestCase } = {
	-- ===== 3-Strikes =====
	{
		name = "3-Strikes: three hits eliminate a kart, rank order is survival time then lives",
		fn = function()
			local s = ThreeStrikes.create({ "a", "b", "c", "d" }, { "a" })
			check(s.lives.a == 3 and s.lives.d == 3)
			local ev = ThreeStrikes.kartHit(s, "b")
			check(ev[1].kind == "strike" and ev[1].lives == 2)
			ThreeStrikes.step(s)
			ThreeStrikes.kartHit(s, "b")
			local third = ThreeStrikes.kartHit(s, "b")
			check(has(third, "eliminate") and s.eliminated.b)
			ThreeStrikes.kartHit(s, "c")
			local rank = ThreeStrikes.ranking(s)
			check(rank[1] == "a" and rank[2] == "d", "two untouched karts lead (3 lives)")
			check(rank[3] == "c" and rank[4] == "b", "alive beats eliminated")
			-- hits on an eliminated kart are ignored
			check(#ThreeStrikes.kartHit(s, "b") == 0 and s.lives.b == 0)
		end,
	},
	{
		name = "3-Strikes: last kart standing ends the match; so does the last human",
		fn = function()
			local s = ThreeStrikes.create({ "a", "b", "c" }, { "a" })
			for _ = 1, 3 do
				ThreeStrikes.kartHit(s, "b")
			end
			check(not s.raceOver)
			local over: { ThreeStrikes.Event } = {}
			for _ = 1, 3 do
				for _, e in ThreeStrikes.kartHit(s, "c") do
					table.insert(over, e)
				end
			end
			check(s.raceOver and has(over, "raceOver"))
			check(ThreeStrikes.ranking(s)[1] == "a")
			-- the only human is eliminated while two AIs are alive: over (getCurrentNumPlayers() == 0)
			local s2 = ThreeStrikes.create({ "ai1", "ai2", "me" }, { "me" })
			for _ = 1, 3 do
				ThreeStrikes.kartHit(s2, "me")
			end
			check(s2.raceOver)
		end,
	},
	{
		name = "3-Strikes: fast music once at most one kart has more than one life",
		fn = function()
			local s = ThreeStrikes.create({ "a", "b", "c" }, nil)
			local fast = false
			for _, id in { "a", "a", "b", "b" } do
				fast = fast or has(ThreeStrikes.kartHit(s, id), "fastMusic")
			end
			check(fast, "after a:1, b:1 only c has > 1 life")
		end,
	},
	{
		name = "3-Strikes: spare tires exist only with > 4 karts on a > 500 node arena, pool = floor(karts * 0.8)",
		fn = function()
			local ids = { "1", "2", "3", "4", "5", "6" }
			check(ThreeStrikes.create(ids, nil, { navNodeCount = 800 }).sta.poolSize == 4)
			check(not ThreeStrikes.create(ids, nil, { navNodeCount = 400 }).sta.enabled)
			check(not ThreeStrikes.create({ "1", "2", "3", "4" }, nil, { navNodeCount = 800 }).sta.enabled)
		end,
	},
	{
		name = "3-Strikes: a spare-tire wave spawns only when enough karts are hurt, first at 25 s on medium",
		fn = function()
			local ids = { "1", "2", "3", "4", "5", "6", "7", "8" }
			local s = ThreeStrikes.create(ids, nil, { navNodeCount = 900, difficulty = "medium" })
			check(s.sta.nextSpawnTick == 25 * TPS)
			for _, id in ids do
				ThreeStrikes.kartHit(s, id)
			end
			-- ratio = 8 / (0.55 * 2) = 7.27 >= 1.5 -> min(7, pool 6)
			local count, lifespan = 0, 0
			for _ = 1, 25 * TPS do
				local _, c, l = ThreeStrikes.step(s)
				if c > 0 then
					count, lifespan = c, l
					break
				end
			end
			check(count == 6 and lifespan == math.floor(27.5 * TPS))
			check(s.sta.nextSpawnTick > s.tick + lifespan, "next wave is later (spawn period grows)")
			-- nobody hurt: ratio below 1.5 -> no wave
			local healthy = ThreeStrikes.create(ids, nil, { navNodeCount = 900 })
			local total = 0
			for _ = 1, 26 * TPS do
				local _, c = ThreeStrikes.step(healthy)
				total += c
			end
			check(total == 0)
		end,
	},
	{
		name = "3-Strikes: crashing into a spare tire gives +1 life up to 3 (spare_tire_ai.cpp:L140-L161)",
		fn = function()
			local s = ThreeStrikes.create({ "a", "b" }, nil)
			ThreeStrikes.kartHit(s, "a")
			ThreeStrikes.kartHit(s, "a")
			check(s.lives.a == 1)
			local ok = ThreeStrikes.addLife(s, "a")
			check(ok and s.lives.a == 2)
			ThreeStrikes.addLife(s, "a")
			local again = ThreeStrikes.addLife(s, "a")
			check(not again and s.lives.a == 3, "at most 3 lives")
		end,
	},
	{
		name = "SpareTire: follows the navmesh between the four bounding-box nodes, expires, and a kart contact is detected",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(8, 8, 4, nil))
			local t = SpareTire.new(g, 0)
			SpareTire.spawn(t, g, 0, 20 * TPS, 1)
			check(t.active)
			local visited: { [number]: boolean } = {}
			for tick = 1, 18 * TPS do
				SpareTire.step(t, g, tick, 1 / TPS, 6)
				visited[t.node] = true
			end
			check(visited[t.targets[1]] and visited[t.targets[2]], "walked to more than one corner")
			SpareTire.step(t, g, 25 * TPS, 1 / TPS, 6)
			check(not t.active, "unspawns when its lifespan ends")
			SpareTire.spawn(t, g, 0, 100, 1)
			check(SpareTire.touches(t, { x = t.pos.x + 1, y = t.pos.y, z = t.pos.z }))
			check(not SpareTire.touches(t, { x = t.pos.x + 9, y = t.pos.y, z = t.pos.z }))
			-- odd world ids walk the corners in reverse (spare_tire_ai.cpp:L48-L52)
			local odd = SpareTire.new(g, 1)
			check(odd.targets[1] == g.bbNodes[4] and odd.targets[4] == g.bbNodes[1])
		end,
	},
	-- ===== Free For All =====
	{
		name = "FFA: hitter +1, victim unchanged; self-hit and unknown hitter -1",
		fn = function()
			local s = FreeForAll.create({ "a", "b", "c" }, nil, { timeLimit = 360, hitLimit = 20 })
			FreeForAll.kartHit(s, "b", "a")
			check(s.scores.a == 1 and s.scores.b == 0)
			FreeForAll.kartHit(s, "b", "b")
			check(s.scores.b == -1)
			FreeForAll.kartHit(s, "c", nil)
			check(s.scores.c == -1 and s.scores.a == 1)
			check(FreeForAll.ranking(s)[1] == "a")
		end,
	},
	{
		name = "FFA: ends on the hit limit (20) or when the clock reaches zero; ties keep kart order",
		fn = function()
			local s = FreeForAll.create({ "a", "b" }, nil, { timeLimit = 360, hitLimit = 3 })
			FreeForAll.kartHit(s, "b", "a")
			FreeForAll.kartHit(s, "b", "a")
			check(not s.raceOver)
			local ev = FreeForAll.kartHit(s, "b", "a")
			check(s.raceOver and has(ev, "raceOver"))
			local t = FreeForAll.create({ "a", "b" }, nil, { timeLimit = 2, hitLimit = 0 })
			for _ = 1, 2 * TPS - 1 do
				FreeForAll.step(t)
			end
			check(not t.raceOver)
			FreeForAll.step(t)
			check(t.raceOver, "time up")
			FreeForAll.kartHit(t, "a", "b")
			check(t.scores.b == 0, "no scoring after the match ended")
			local tie = FreeForAll.create({ "x", "y" }, nil, { timeLimit = 10 })
			check(FreeForAll.ranking(tie)[1] == "x")
		end,
	},
	-- ===== Capture the Flag =====
	{
		name = "CTF: enemy touches the flag base -> pickup; carrying it home while the own flag is home captures (+1 team, +10 kart)",
		fn = function()
			local teams = { r1 = RED, b1 = BLUE }
			local s = CaptureTheFlag.create(
				{ "r1", "b1" },
				teams,
				{ x = 0, y = 0, z = 50 },
				{ x = 0, y = 0, z = -50 },
				{ captureLimit = 5 }
			)
			-- blue kart reaches the red flag
			local ev = CaptureTheFlag.step(
				s,
				{ r1 = { pos = { x = 30, y = 0, z = 0 } }, b1 = { pos = { x = 0, y = 0, z = 49 } } }
			)
			check(has(ev, "flag") and s.red.holder == "b1" and s.red.status == "held")
			-- the carrier drives to the blue base (blue flag IN_BASE): capture
			local capture: CaptureTheFlag.Event?
			local deactivatedAtCapture = -1
			for i = 1, 10 do
				for _, e in
					CaptureTheFlag.step(
						s,
						{ r1 = { pos = { x = 30, y = 0, z = 0 } }, b1 = { pos = { x = 0, y = 0, z = 49 - i * 10 } } }
					)
				do
					if e.kind == "capture" then
						capture = e
						deactivatedAtCapture = s.red.deactivatedTicks
					end
				end
				if capture ~= nil then
					break
				end
			end
			check(capture ~= nil and capture.team == BLUE)
			check(s.blueScore == 1 and s.redScore == 0 and s.scores.b1 == 10)
			check(s.red.status == "base" and s.red.holder == nil)
			check(deactivatedAtCapture == 3 * TPS, "the returned flag is deactivated for 3 s")
		end,
	},
	{
		name = "CTF: no capture while the carrier's own flag is not at home",
		fn = function()
			local teams = { r1 = RED, b1 = BLUE }
			local s = CaptureTheFlag.create(
				{ "r1", "b1" },
				teams,
				{ x = 0, y = 0, z = 50 },
				{ x = 0, y = 0, z = -50 },
				{ captureLimit = 5 }
			)
			-- red kart steals the blue flag first, so blue's flag is away from base
			CaptureTheFlag.step(
				s,
				{ r1 = { pos = { x = 0, y = 0, z = -49 } }, b1 = { pos = { x = 20, y = 0, z = 0 } } }
			)
			check(s.blue.holder == "r1")
			-- blue kart takes the red flag to the blue base while the blue flag is held away: nothing scores
			CaptureTheFlag.step(s, {
				r1 = { pos = { x = 0, y = 0, z = -30 }, carryPos = { x = 0, y = 0, z = -30 } },
				b1 = { pos = { x = 0, y = 0, z = 49 } },
			})
			check(s.red.holder == "b1")
			CaptureTheFlag.step(
				s,
				{ r1 = { pos = { x = 0, y = 0, z = -30 } }, b1 = { pos = { x = 0, y = 0, z = -49 } } }
			)
			check(s.blueScore == 0 and s.redScore == 0, "blue flag not in base -> no capture")
		end,
	},
	{
		name = "CTF: a hit carrier drops the flag where it is; own team touching it returns it, enemy picks it up",
		fn = function()
			local teams = { r1 = RED, b1 = BLUE, b2 = BLUE }
			local s = CaptureTheFlag.create(
				{ "r1", "b1", "b2" },
				teams,
				{ x = 0, y = 0, z = 50 },
				{ x = 0, y = 0, z = -50 },
				{ captureLimit = 5 }
			)
			CaptureTheFlag.step(s, {
				r1 = { pos = { x = 30, y = 0, z = 0 } },
				b1 = { pos = { x = 0, y = 0, z = 49 } },
				b2 = { pos = { x = 40, y = 0, z = 40 } },
			})
			check(s.red.holder == "b1")
			local ev = CaptureTheFlag.kartHit(s, "b1", "r1", { x = 5, y = 0, z = 20 })
			check(s.red.status == "dropped" and s.red.pos.z == 20 and s.red.holder == nil)
			check(s.scores.r1 == 1, "the hitter scored a FFA point")
			check(has(ev, "flag") and has(ev, "score"))
			-- the red team touching the dropped red flag returns it to base, deactivated 3 s
			local back = CaptureTheFlag.step(s, {
				r1 = { pos = { x = 5, y = 0, z = 21 } },
				b1 = { pos = { x = 40, y = 0, z = 0 } },
				b2 = { pos = { x = 40, y = 0, z = 40 } },
			})
			check(has(back, "flag") and s.red.status == "base")
			check(s.red.deactivatedTicks > 0, "deactivated for 3 s after a return")
			-- while deactivated an enemy standing on the base cannot take it
			CaptureTheFlag.step(s, {
				r1 = { pos = { x = 40, y = 0, z = 0 } },
				b1 = { pos = { x = 0, y = 0, z = 49 } },
				b2 = { pos = { x = 40, y = 0, z = 40 } },
			})
			check(s.red.status == "base")
			for _ = 1, 3 * TPS do
				CaptureTheFlag.step(s, {
					r1 = { pos = { x = 40, y = 0, z = 0 } },
					b1 = { pos = { x = 0, y = 0, z = 49 } },
					b2 = { pos = { x = 40, y = 0, z = 40 } },
				})
			end
			check(s.red.status == "held" and s.red.holder == "b1", "picked up as soon as the 3 s deactivation ends")
		end,
	},
	{
		name = "CTF: a dropped flag returns to base after 20 s; a hit with no ground below returns it at once",
		fn = function()
			local teams = { r1 = RED, b1 = BLUE }
			local s = CaptureTheFlag.create(
				{ "r1", "b1" },
				teams,
				{ x = 0, y = 0, z = 50 },
				{ x = 0, y = 0, z = -50 },
				{ captureLimit = 5 }
			)
			local far = { r1 = { pos = { x = 90, y = 0, z = 0 } }, b1 = { pos = { x = 0, y = 0, z = 49 } } }
			CaptureTheFlag.step(s, far)
			check(s.red.holder == "b1")
			CaptureTheFlag.kartHit(s, "b1", "r1", { x = 70, y = 0, z = 0 })
			far.b1.pos = { x = -90, y = 0, z = 0 }
			local timedOut = false
			for _ = 1, 20 * TPS + 5 do
				for _, e in CaptureTheFlag.step(s, far) do
					timedOut = timedOut or (e.kind == "flag" and e.action == "timeout")
				end
			end
			check(timedOut and s.red.status == "base")
			-- hit over the void: no ground ray hit -> flag back to base
			far.b1.pos = { x = 0, y = 0, z = 49 }
			for _ = 1, 3 * TPS + 2 do
				CaptureTheFlag.step(s, far)
			end
			check(s.red.holder == "b1")
			CaptureTheFlag.kartHit(s, "b1", nil, nil)
			check(s.red.status == "base" and s.red.holder == nil)
		end,
	},
	{
		name = "CTF: first team to the capture limit wins; time-up goes to the leader, tie = no winner",
		fn = function()
			local teams = { r1 = RED, b1 = BLUE }
			local s = CaptureTheFlag.create(
				{ "r1", "b1" },
				teams,
				{ x = 0, y = 0, z = 50 },
				{ x = 0, y = 0, z = -50 },
				{ captureLimit = 1 }
			)
			CaptureTheFlag.step(
				s,
				{ r1 = { pos = { x = 0, y = 0, z = -49 } }, b1 = { pos = { x = 40, y = 0, z = 0 } } }
			)
			check(s.blue.holder == "r1")
			local over = false
			for _, e in
				CaptureTheFlag.step(
					s,
					{ r1 = { pos = { x = 0, y = 0, z = 49 } }, b1 = { pos = { x = 40, y = 0, z = 0 } } }
				)
			do
				over = over or e.kind == "raceOver"
			end
			check(over and s.winner == RED and s.redScore == 1)
			local t = CaptureTheFlag.create(
				{ "r1", "b1" },
				teams,
				{ x = 0, y = 0, z = 50 },
				{ x = 0, y = 0, z = -50 },
				{ timeLimit = 1 }
			)
			for _ = 1, TPS do
				CaptureTheFlag.step(
					t,
					{ r1 = { pos = { x = 90, y = 0, z = 0 } }, b1 = { pos = { x = -90, y = 0, z = 0 } } }
				)
			end
			check(t.raceOver and t.winner == nil)
			check(not pcall(function()
				CaptureTheFlag.create(
					{ "r1" },
					teams,
					{ x = 0, y = 0, z = 50 },
					{ x = 0, y = 0, z = -50 },
					{ captureLimit = 0 }
				)
			end), "no limit at all would be an infinite game")
		end,
	},
	{
		name = "CTF: eliminated or animated karts cannot pick up a flag",
		fn = function()
			local teams = { r1 = RED, b1 = BLUE }
			local s = CaptureTheFlag.create(
				{ "r1", "b1" },
				teams,
				{ x = 0, y = 0, z = 50 },
				{ x = 0, y = 0, z = -50 },
				{ captureLimit = 5 }
			)
			CaptureTheFlag.step(
				s,
				{ r1 = { pos = { x = 90, y = 0, z = 0 } }, b1 = { pos = { x = 0, y = 0, z = 49 }, busy = true } }
			)
			check(s.red.status == "base")
			CaptureTheFlag.step(
				s,
				{ r1 = { pos = { x = 90, y = 0, z = 0 } }, b1 = { pos = { x = 0, y = 0, z = 49 }, eliminated = true } }
			)
			check(s.red.status == "base")
		end,
	},
	-- ===== Teams and respawn =====
	{
		name = "TeamAssign: AI index < redAi is red; slots are blue 0,2,4... and red 1,3,5... (world.cpp:L1585-L1596)",
		fn = function()
			local entries = TeamAssign.build(
				{ "ai1", "ai2", "ai3", "ai4" },
				2,
				{ { id = "p1", team = BLUE }, { id = "p2", team = RED } }
			)
			local byId: { [string]: TeamAssign.Entry } = {}
			for _, e in entries do
				byId[e.id] = e
			end
			check(byId.ai1.team == RED and byId.ai2.team == RED and byId.ai3.team == BLUE and byId.ai4.team == BLUE)
			check(byId.ai1.slot == 1 and byId.ai2.slot == 3, "red takes the even 1-based slots (0-based 1, 3)")
			check(byId.ai3.slot == 0 and byId.ai4.slot == 2, "blue takes the odd 1-based slots (0-based 0, 2)")
			check(byId.p1.team == BLUE and byId.p1.slot == 4)
			check(byId.p2.team == RED and byId.p2.slot == 5)
			local seen: { [number]: boolean } = {}
			for _, e in entries do
				check(not seen[e.slot], "slots are unique")
				seen[e.slot] = true
			end
		end,
	},
	{
		name = "TeamAssign: balanced AI split fills 8 slots evenly around the humans (track_info_screen.cpp:L405-L421)",
		fn = function()
			local r, b = TeamAssign.balancedAi(8, { { id = "p", team = BLUE } })
			check(r + b == 7 and r == 4 and b == 3, "one blue human: red gets the extra AI")
			r, b = TeamAssign.balancedAi(8, { { id = "p", team = RED } })
			check(r + b == 7 and b == 4 and r == 3)
			r, b = TeamAssign.balancedAi(8, { { id = "p", team = BLUE }, { id = "q", team = RED } })
			check(r == 3 and b == 3)
			r, b = TeamAssign.balancedAi(8, {})
			check(r == 4 and b == 4)
		end,
	},
	{
		name = "TeamAssign: players without a team join the smaller team",
		fn = function()
			local out = TeamAssign.autoBalance({ { id = "a", team = RED }, { id = "b" }, { id = "c" }, { id = "d" } })
			local red, blue = 0, 0
			for _, h in out do
				if h.team == RED then
					red += 1
				else
					blue += 1
				end
			end
			check(red == 2 and blue == 2)
			check(out[1].team == RED, "explicit choices are kept")
		end,
	},
	{
		name = "BattleSpawn: the start with the largest summed distance to the other karts wins; starts within 5 m are skipped",
		fn = function()
			local starts = { { x = 0, y = 0, z = 0 }, { x = 50, y = 0, z = 0 }, { x = 100, y = 0, z = 0 } }
			local others = { { x = 2, y = 0, z = 0 }, { x = 4, y = 0, z = 1 } }
			check(BattleSpawn.farthestStart(starts, others) == 3, "start 1 is occupied, 3 is farthest")
			check(BattleSpawn.farthestStart(starts, { { x = 100, y = 0, z = 2 } }) == 1)
			-- fully crowded: falls back to the least crowded start instead of failing
			local crowded = { { x = 1, y = 0, z = 0 }, { x = 51, y = 0, z = 0 }, { x = 99, y = 0, z = 0 } }
			local pick = BattleSpawn.farthestStart(starts, crowded)
			check(pick >= 1 and pick <= 3)
		end,
	},
	{
		name = "events are plain tagged tables (serialisable over the ModeState remote)",
		fn = function()
			local s = ThreeStrikes.create({ "a", "b" }, nil)
			local ev = ThreeStrikes.kartHit(s, "a")
			check(#kinds(ev) == 1 and ev[1].id == "a")
		end,
	},
}

return tests
