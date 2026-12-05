--!strict
-- tests/EasterEggHunt.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local EasterEggHunt = require("../src/shared/race/modes/EasterEggHunt")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local sets: EasterEggHunt.EggSets = {
	easy = { { 0, 0, 0 } },
	medium = { { 0, 0, 0 }, { 10, 0, 0 } },
	hard = { { 0, 0, 0 }, { 10, 0, 0 }, { 20, 0, 0 } },
}

local tests: { TestCase } = {
	{
		name = "selectSet maps difficulty to the matching set",
		fn = function()
			assert(#(EasterEggHunt.selectSet(sets, "novice") :: any) == 1, "novice -> easy")
			assert(#(EasterEggHunt.selectSet(sets, "intermediate") :: any) == 2, "intermediate -> medium")
			assert(#(EasterEggHunt.selectSet(sets, "expert") :: any) == 3, "expert -> hard")
		end,
	},
	{
		name = "selectSet falls back to the hardest defined set when none is hard enough",
		fn = function()
			assert(#(EasterEggHunt.selectSet(sets, "best") :: any) == 3, "best with no best set -> hard")
			local onlyEasy: EasterEggHunt.EggSets = { easy = { { 1, 2, 3 } } }
			assert(#(EasterEggHunt.selectSet(onlyEasy, "expert") :: any) == 1, "only easy defined -> easy")
			assert(EasterEggHunt.selectSet({}, "novice") == nil, "no sets -> nil")
		end,
	},
	{
		name = "hasEggs is false when every set is empty",
		fn = function()
			assert(not EasterEggHunt.hasEggs({ easy = {}, medium = {}, hard = {} }), "empty file")
			assert(not EasterEggHunt.hasEggs(nil), "no file")
			assert(EasterEggHunt.hasEggs(sets), "populated file")
		end,
	},
	{
		name = "pickup radius: d^2 < 1.2 with the vertical delta halved",
		fn = function()
			assert(EasterEggHunt.isHit({ 0, 0, 0 }, 1.09, 0, 0), "1.09^2 = 1.188 < 1.2")
			assert(not EasterEggHunt.isHit({ 0, 0, 0 }, 1.1, 0, 0), "1.1^2 = 1.21 >= 1.2")
			assert(EasterEggHunt.isHit({ 0, 0, 0 }, 0, 2.0, 0), "dy 2.0 halved = 1.0 -> 1.0 < 1.2")
			assert(not EasterEggHunt.isHit({ 0, 0, 0 }, 0, 2.3, 0), "dy 2.3 halved = 1.15 -> 1.3225 >= 1.2")
		end,
	},
	{
		name = "collection counts once, completion records the chrono time",
		fn = function()
			local s = EasterEggHunt.create(sets.hard :: any)
			EasterEggHunt.step(s, 5)
			local hits = EasterEggHunt.checkCollect(s, "p1", 0, 0, 0)
			assert(#hits == 1 and hits[1] == 1, "first egg collected")
			assert(#EasterEggHunt.checkCollect(s, "p1", 0, 0, 0) == 0, "an egg is never collected twice")
			assert(EasterEggHunt.counterText(s, "p1") == "Eggs: 1 / 3", EasterEggHunt.counterText(s, "p1"))
			assert(not EasterEggHunt.isComplete(s), "not complete yet")
			EasterEggHunt.checkCollect(s, "p1", 10, 0, 0)
			EasterEggHunt.step(s, 7)
			EasterEggHunt.checkCollect(s, "p1", 20, 0, 0)
			assert(EasterEggHunt.isComplete(s), "complete when all eggs found")
			assert(s.finishTime == 12, `finish time {s.finishTime}`)
			EasterEggHunt.step(s, 50)
			assert(s.time == 12 and s.finishTime == 12, "clock stops at completion")
			assert(EasterEggHunt.counterText(s, "p1") == "Eggs: 3 / 3", "final counter")
		end,
	},
	{
		name = "one pass can collect several overlapping eggs",
		fn = function()
			local s = EasterEggHunt.create({ { 0, 0, 0 }, { 0.5, 0, 0 }, { 50, 0, 0 } })
			local hits = EasterEggHunt.checkCollect(s, "p1", 0.2, 0, 0)
			assert(#hits == 2, "both nearby eggs collected")
			assert(not s.complete, "far egg remains")
		end,
	},
}

return tests
