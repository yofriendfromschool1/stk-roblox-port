-- tests/RaceDistance.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Distance round the lap for karts behind the start line: the AI's rubber band, standings and lap counting.

local AIController = require("../src/shared/ai/AIController")
local CheckManager = require("../src/shared/race/CheckManager")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local LapDistance = require("../src/shared/race/LapDistance")
local RaceSim = require("./support/RaceSim")
local Standings = require("../src/shared/race/Standings")
local TestDummyKart = require("../src/shared/race/TestDummyKart")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

-- A point `back` metres behind the start position of a track.
local function behind(track: any, back: number): { x: number, y: number, z: number }
	local yaw = track.startYawRad
	return {
		x = track.startPos.x - math.sin(yaw) * back,
		y = track.startPos.y,
		z = track.startPos.z - math.cos(yaw) * back,
	}
end

local tests: { TestCase } = {
	{
		name = "distance reads negative behind the line, and only there",
		fn = function()
			check(LapDistance.signed(990, 1000, false) == -10, "on the grid")
			check(LapDistance.signed(990, 1000, true) == 990, "at the end of a lap")
			check(LapDistance.signed(10, 1000, false) == 10, "just over the line")
			check(not LapDistance.midRace(970, 1000), "a grid slot")
			check(LapDistance.midRace(800, 1000), "too far back for a grid: it drove there")
		end,
	},
	{
		name = "a kart waiting on the rear grid is behind, not a lap ahead, and crossing the line does not jump",
		fn = function()
			for _, id in { "sandtrack", "scotland", "hacienda" } do
				local track = TrackRegistry.get(id) :: any
				local pts = track.drivelineQuadCenters
				local lap = AIController.computeTotalLapLength(pts)
				local ai = AIController.createState(pts, behind(track, 30))
				check(ai.totalDistance < 0 and ai.totalDistance > -60, `{id}: grid {ai.totalDistance} of {lap}`)
				local last = ai.totalDistance
				for back = 29, -40, -1 do
					AIController.updateProgress(ai, behind(track, back), pts)
					check(math.abs(ai.totalDistance - last) < 15, `{id}: jumped {last} -> {ai.totalDistance}`)
					last = ai.totalDistance
				end
				check(last > 0 and ai.lap == 0, `{id}: across the line at {last}, lap {ai.lap}`)
				-- reversing back over it goes negative again instead of adding a lap
				AIController.updateProgress(ai, behind(track, 20), pts)
				check(ai.totalDistance < 0 and ai.totalDistance > -50, `{id}: reversed to {ai.totalDistance}`)
			end
		end,
	},
	{
		name = "standings on the grid put the front kart first, also where node 1 sits on its slot",
		fn = function()
			for _, id in { "hacienda", "stk_enterprise", "sandtrack" } do
				local track = TrackRegistry.get(id) :: any
				local pts = track.drivelineQuadCenters
				local racers: { TestDummyKart.RacerProgress } = {}
				for i, back in { 0, 7, 21 } do
					local pos = behind(track, back)
					local state =
						KartSolver.createState(KartTuning.buildProfileForKart("tux", "hard"), pos, track.startYawRad, i)
					state.race.lap = CheckManager.initKartProgress(track.checkpoints, pos, track.startYawRad).lap
					table.insert(racers, {
						id = "k" .. i,
						state = state,
						initialPosition = i,
						aiState = AIController.createState(pts, pos),
					})
				end
				local ranked = Standings.compute(TestDummyKart.buildStandingsEntries(racers, pts, track.checkpoints))
				check(
					ranked[1].id == "k1" and ranked[3].id == "k3",
					`{id}: {ranked[1].id} {ranked[2].id} {ranked[3].id}`
				)
			end
		end,
	},
	{
		name = "race bots are not rubber-banded as a lap ahead off the start line",
		fn = function()
			for _, id in { "sandtrack", "hacienda" } do
				local m = RaceSim.run(id, 5, "hard", 25)
				local what = `{id}: {RaceSim.describe(m)}`
				check(m.maxErrorM < 40, what)
				check(m.bogusSeconds == 0, what)
				check(m.minCapFirst20 > 0.9, what)
			end
		end,
	},
}

return tests
