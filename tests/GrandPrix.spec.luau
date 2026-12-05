--!strict
-- tests/GrandPrix.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local GrandPrix = require("../src/shared/race/modes/GrandPrix")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local cup: GrandPrix.CupDef = {
	id = "test",
	name = "Test Cup",
	tracks = {
		{ trackId = "a", laps = 3, reverse = false },
		{ trackId = "b", laps = 2, reverse = false },
	},
}

local function results(order: { string }, times: { number }?): { GrandPrix.RaceResult }
	local out: { GrandPrix.RaceResult } = {}
	for i, id in order do
		table.insert(out, { id = id, position = i, time = if times then times[i] else 100 + i })
	end
	return out
end

local function scoreOf(state: GrandPrix.State, id: string): number
	for _, k in state.karts do
		if k.id == id then
			return k.score
		end
	end
	return -1
end

local tests: { TestCase } = {
	{
		name = "getAllScores matches STK for 8 and 3 karts",
		fn = function()
			assert(
				table.concat(GrandPrix.getAllScores(8), ",") == "11,8,6,4,3,2,1,0",
				table.concat(GrandPrix.getAllScores(8), ",")
			)
			assert(
				table.concat(GrandPrix.getAllScores(3), ",") == "2,1,0",
				table.concat(GrandPrix.getAllScores(3), ",")
			)
			assert(
				table.concat(GrandPrix.getAllScores(7), ",") == "10,7,5,3,2,1,0",
				table.concat(GrandPrix.getAllScores(7), ",")
			)
			assert(#GrandPrix.getAllScores(0) == 0, "zero karts")
			assert(GrandPrix.getAllScores(1)[1] == 0, "one kart scores 0")
		end,
	},
	{
		name = "points accumulate across two races",
		fn = function()
			local s = GrandPrix.create(cup, { "a", "b", "c" }, false)
			GrandPrix.recordRace(s, results({ "a", "b", "c" }))
			assert(scoreOf(s, "a") == 2 and scoreOf(s, "b") == 1 and scoreOf(s, "c") == 0, "race 1 points")
			GrandPrix.recordRace(s, results({ "c", "a", "b" }))
			assert(scoreOf(s, "a") == 3 and scoreOf(s, "b") == 1 and scoreOf(s, "c") == 2, "cumulative after race 2")
			assert(GrandPrix.isFinished(s), "two-race cup is finished")
		end,
	},
	{
		name = "trackIndex advances and the cup finishes after the last race",
		fn = function()
			local s = GrandPrix.create(cup, { "a", "b", "c" }, false)
			assert((GrandPrix.currentTrack(s) :: any).trackId == "a", "starts on track a")
			GrandPrix.recordRace(s, results({ "a", "b", "c" }))
			assert((GrandPrix.currentTrack(s) :: any).trackId == "b", "then track b")
			assert(not GrandPrix.isFinished(s), "not finished after 1/2")
			GrandPrix.recordRace(s, results({ "a", "b", "c" }))
			assert(GrandPrix.isFinished(s), "finished after 2/2")
			assert(GrandPrix.currentTrack(s) == nil, "no further track")
		end,
	},
	{
		name = "tie on score is broken by shorter overall time",
		fn = function()
			local s = GrandPrix.create(cup, { "a", "b", "c" }, false)
			GrandPrix.recordRace(s, results({ "a", "b", "c" }, { 100, 90, 80 }))
			GrandPrix.recordRace(s, results({ "b", "a", "c" }, { 100, 90, 80 }))
			-- a: 2+1 = 3 (190 s), b: 1+2 = 3 (190 s) -> identical time -> grid order keeps a first
			local ranked = GrandPrix.computeRanks(s)
			assert(ranked[1].id == "a" and ranked[2].id == "b" and ranked[3].id == "c", "a before b on full tie")
			s.karts[1].overallTime = 500
			ranked = GrandPrix.computeRanks(s)
			assert(ranked[1].id == "b", "b wins the tie on shorter time")
		end,
	},
	{
		name = "FTL: leader excluded from ranks, ties go to the longer time",
		fn = function()
			local s = GrandPrix.create(cup, { "leader", "a", "b", "c" }, true)
			GrandPrix.recordRace(s, results({ "leader", "a", "b", "c" }, { 1, 50, 40, 30 }))
			-- 4 karts -> FTL uses getAllScores(3) = 2,1,0 for positions 2,3,4
			assert(
				scoreOf(s, "leader") == 0 and scoreOf(s, "a") == 2 and scoreOf(s, "b") == 1 and scoreOf(s, "c") == 0,
				"FTL race points"
			)
			assert(s.karts[1].gpRank == -1, "leader has no GP rank")
			s.karts[2].score = 1
			s.karts[3].score = 1
			s.karts[2].overallTime = 10
			s.karts[3].overallTime = 20
			local ranked = GrandPrix.computeRanks(s)
			assert(ranked[1].id == "b", "FTL: equal score -> longer (later elimination) time ranks higher")
		end,
	},
	{
		name = "next grid sorts lowest score first and keeps the FTL leader at slot 1",
		fn = function()
			local s = GrandPrix.create(cup, { "a", "b", "c" }, false)
			GrandPrix.recordRace(s, results({ "a", "b", "c" }))
			local grid = GrandPrix.nextGridOrder(s)
			assert(
				table.concat(grid, ",") == "c,b,a",
				"worst-scoring kart starts in front: " .. table.concat(grid, ",")
			)

			local f = GrandPrix.create(cup, { "leader", "a", "b", "c" }, true)
			GrandPrix.recordRace(f, results({ "leader", "a", "b", "c" }))
			local fgrid = GrandPrix.nextGridOrder(f)
			assert(fgrid[1] == "leader", "leader keeps slot 1")
			assert(table.concat(fgrid, ",") == "leader,c,b,a", table.concat(fgrid, ","))
		end,
	},
	{
		name = "podium lists the top three by GP rank",
		fn = function()
			local s = GrandPrix.create(cup, { "a", "b", "c", "d" }, false)
			GrandPrix.recordRace(s, results({ "d", "c", "b", "a" }))
			local p = GrandPrix.podium(s)
			assert(#p == 3 and p[1].id == "d" and p[2].id == "c" and p[3].id == "b", "podium d,c,b")
		end,
	},
}

return tests
