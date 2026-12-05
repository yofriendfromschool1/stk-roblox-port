--!strict
-- tests/ModeDirector.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local GrandPrixData = require("../src/shared/race/modes/GrandPrixData")
local ModeDirector = require("../src/shared/race/modes/ModeDirector")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function runSteps(
	d: ModeDirector.Director,
	seconds: number,
	ranking: { string },
	positions: { [string]: { number } }
): { ModeDirector.Event }
	local all: { ModeDirector.Event } = {}
	for _ = 1, math.floor(seconds * 10 + 0.5) do
		for _, e in ModeDirector.step(d, 0.1, true, ranking, positions) do
			table.insert(all, e)
		end
	end
	return all
end

local tests: { TestCase } = {
	{
		name = "FTL: director eliminates on the 30 s expiry and snapshot lists the eliminated kart",
		fn = function()
			local d = ModeDirector.new()
			local racers = { "leader", "a", "b", "c", "p1" }
			ModeDirector.begin(d, { raceType = "FOLLOW_THE_LEADER", racers = racers, humans = { "p1" } })
			local ev = runSteps(d, 30.5, racers, {})
			assert(ev[1] ~= nil and ev[1].kind == "eliminate" and ev[1].id == "p1", "last kart out")
			assert(ModeDirector.isEliminated(d, "p1"), "p1 eliminated")
			assert(not ModeDirector.isEliminated(d, "leader"), "leader never eliminated")
			local snap = ModeDirector.snapshot(d, 12.5)
			assert(snap.ftl.aliveCount == 4 and snap.ftl.eliminated[1] == "p1", "snapshot mirrors state")
			assert(snap.ftl.leaderId == "leader", "leader id")
		end,
	},
	{
		name = "FTL: the whole race to the end gives leader-first order and finishAll",
		fn = function()
			local d = ModeDirector.new()
			local racers = { "leader", "a", "b" }
			ModeDirector.begin(d, { raceType = "FOLLOW_THE_LEADER", racers = racers, humans = {} })
			local ranking = { "leader", "a", "b" }
			local ev = runSteps(d, 30.5, ranking, {})
			assert(ev[1].kind == "eliminate" and ev[1].id == "b", "b out first")
			ev = runSteps(d, 3.5, { "leader", "a" }, {})
			local fin: ModeDirector.Event? = nil
			for _, e in ev do
				if e.kind == "finishAll" then
					fin = e
				end
			end
			assert(fin ~= nil, "finishAll after the end delay")
			local order = (fin :: ModeDirector.Event).order :: { string }
			assert(table.concat(order, ",") == "leader,a,b", table.concat(order, ","))
			assert(ModeDirector.step(d, 0.1, true, ranking, {})[1] == nil, "no events after the mode ended")
		end,
	},
	{
		name = "FTL: leaderHit through the director delays the elimination",
		fn = function()
			local d = ModeDirector.new()
			local racers = { "leader", "a", "b", "c" }
			ModeDirector.begin(d, { raceType = "FOLLOW_THE_LEADER", racers = racers, humans = {} })
			runSteps(d, 25, racers, {})
			ModeDirector.leaderHit(d)
			local ev = runSteps(d, 8, racers, {})
			assert(#ev == 0, "still no elimination 33 s in after a hit")
			ev = runSteps(d, 3, racers, {})
			assert(ev[1] ~= nil and ev[1].kind == "eliminate", "eliminated by 36 s")
		end,
	},
	{
		name = "egg hunt: collection events, snapshot bitmask and completion",
		fn = function()
			local d = ModeDirector.new()
			ModeDirector.begin(d, {
				raceType = "EASTER_EGG_HUNT",
				racers = { "p1" },
				humans = { "p1" },
				eggPositions = { { 0, 0, 0 }, { 30, 0, 0 } },
				eggSet = "medium",
			})
			local ev = runSteps(d, 2, {}, { p1 = { 0.2, 0, 0 } })
			assert(#ev == 1 and ev[1].kind == "egg" and ev[1].eggIndex == 1, "first egg")
			local snap = ModeDirector.snapshot(d, 1)
			assert(snap.egg.found == 1 and snap.egg.total == 2 and snap.egg.collected[1] == 1, "snapshot counter")
			assert(snap.egg.set == "medium", "set name forwarded")
			ev = runSteps(d, 1, {}, { p1 = { 30, 0, 0 } })
			local fin = false
			for _, e in ev do
				if e.kind == "finishAll" then
					fin = true
					assert((e.times :: any).p1 >= 2.0 and (e.times :: any).p1 < 2.5, "chrono time recorded (2.1 s)")
				end
			end
			assert(fin and d.ended, "hunt completes on the last egg")
		end,
	},
	{
		name = "Grand Prix: Race 1 -> standings -> Race 2 with a re-sorted grid, final podium after the last race",
		fn = function()
			local cup = GrandPrixData[1]
			local d = ModeDirector.new()
			local racers = { "a", "b", "c", "d" }
			ModeDirector.begin(
				d,
				{ raceType = "NORMAL_RACE", cup = cup, racers = racers, humans = { "a" }, names = { a = "Alice" } }
			)
			assert(d.gp ~= nil and d.gp.trackIndex == 1, "cup starts at race 1")
			local more = ModeDirector.recordRace(d, { "b", "c", "a", "d" }, { b = 100, c = 101, a = 102, d = 103 })
			assert(more and d.gpPhase == "STANDINGS", "standings between races")
			local snap = ModeDirector.snapshot(d, 0)
			assert(
				snap.gp.phase == "STANDINGS" and snap.gp.rows[1].id == "b" and snap.gp.rows[1].score == 4,
				"b leads with 4 (4-kart table 4/2/1/0)"
			)
			assert(snap.gp.raceIndex == 1 and snap.gp.raceCount == 5, "race 1 of 5 finished")
			assert(snap.gp.nextTrackId == cup.tracks[2].trackId, "next track from the cup")
			assert(ModeDirector.recordRace(d, { "a", "b", "c", "d" }, {}) == false, "one record per race")
			ModeDirector.begin(
				d,
				{ raceType = "NORMAL_RACE", cup = cup, gpContinue = true, racers = racers, humans = { "a" } }
			)
			assert(d.gridOrder ~= nil and d.gridOrder[1] == "d", "worst-scoring kart starts first in race 2")
			assert(ModeDirector.gridIndex(d, "b") == 3, "best-scoring kart starts last")
			for i = 2, 5 do
				ModeDirector.recordRace(d, { "b", "c", "a", "d" }, {})
				if i < 5 then
					ModeDirector.begin(
						d,
						{ raceType = "NORMAL_RACE", cup = cup, gpContinue = true, racers = racers, humans = { "a" } }
					)
				end
			end
			assert(d.gp ~= nil and d.gp.racesFinished == 5, "five races recorded")
			assert(d.gpPhase == "FINAL", "final standings after race 5")
		end,
	},
	{
		name = "Grand Prix: final phase after the last race lists the podium rows",
		fn = function()
			local cup = GrandPrixData[4]
			local d = ModeDirector.new()
			local racers = { "a", "b", "c" }
			ModeDirector.begin(d, { raceType = "NORMAL_RACE", cup = cup, racers = racers, humans = { "a" } })
			local last = false
			for i = 1, #cup.tracks do
				last = ModeDirector.recordRace(d, { "a", "b", "c" }, { a = 1, b = 2, c = 3 })
				if i < #cup.tracks then
					assert(last, "more races remain")
					ModeDirector.begin(
						d,
						{ raceType = "NORMAL_RACE", cup = cup, gpContinue = true, racers = racers, humans = { "a" } }
					)
				end
			end
			assert(not last and d.gpPhase == "FINAL", "cup finished")
			local snap = ModeDirector.snapshot(d, 0)
			assert(snap.gp.rows[1].id == "a" and snap.gp.rows[1].score == 10, "a: 5 wins x 2 points")
			assert(snap.gp.rows[3].id == "c" and snap.gp.rows[3].score == 0, "c last with 0")
		end,
	},
	{
		name = "timer colour thresholds",
		fn = function()
			assert(ModeDirector.timerColourClass(2.9) == "orange", "orange")
			assert(ModeDirector.timerColourClass(8) == "yellow", "yellow")
			assert(ModeDirector.timerColourClass(8.1) == "normal", "normal")
		end,
	},
}

return tests
