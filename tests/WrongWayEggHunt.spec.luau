--!strict
-- tests/WrongWayEggHunt.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Wrong Way is disabled in Easter Egg Hunt (EasterEggHunt::checkForWrongDirection is empty,
-- easter_egg_hunt.cpp:L233-L235) and still works in the other modes (linear_world.cpp:L1045-L1103).

local RaceHudMath = require("../src/shared/hud/RaceHudMath")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local DT = 0.05

-- Track runs along +Z; the kart faces -Z and drives forward at 20 m/s, i.e. the wrong way round the track.
local function driveWrongWay(raceMode: string, seconds: number): (boolean, boolean)
	local state = RaceHudMath.createWrongWayState()
	local everActive = false
	local active = false
	for _ = 1, math.floor(seconds / DT) do
		active = RaceHudMath.stepWrongWay(state, {
			dt = DT,
			linVel = { x = 0, y = 0, z = -20 },
			kartForward = { x = 0, y = 0, z = -1 },
			trackDir = { x = 0, y = 0, z = 1 },
			isForkNode = false,
			racePhase = "RACE_PHASE",
			raceFinished = false,
			isInAnimation = false,
			isPaused = false,
			raceMode = raceMode,
		})
		everActive = everActive or active
	end
	return everActive, active
end

local tests: { TestCase } = {
	{
		name = "Wrong Way stays false for the whole drive in Easter Egg Hunt",
		fn = function()
			local everActive, active = driveWrongWay("EASTER_EGG_HUNT", 6.0)
			assert(not everActive, "Wrong Way must never show in Easter Egg Hunt")
			assert(not active, "Wrong Way must be false at the end of the drive")
		end,
	},
	{
		name = "Egg Hunt keeps the timer cleared so switching mode cannot inherit a pending warning",
		fn = function()
			local state = RaceHudMath.createWrongWayState()
			state.timerSec = 1.5
			state.active = true
			local out = RaceHudMath.stepWrongWay(state, {
				dt = DT,
				linVel = { x = 0, y = 0, z = -20 },
				kartForward = { x = 0, y = 0, z = -1 },
				trackDir = { x = 0, y = 0, z = 1 },
				racePhase = "RACE_PHASE",
				raceFinished = false,
				isInAnimation = false,
				raceMode = "EASTER_EGG_HUNT",
			})
			assert(out == false, "returns false")
			assert(state.timerSec == 0 and state.active == false, "timer and flag are cleared")
		end,
	},
	{
		name = "Normal race still shows Wrong Way after driving backwards for more than one second",
		fn = function()
			local everActive, active = driveWrongWay("NORMAL_RACE", 3.0)
			assert(everActive and active, "control: normal race must still trigger Wrong Way")
		end,
	},
	{
		name = "Follow the Leader still shows Wrong Way",
		fn = function()
			local _, active = driveWrongWay("FOLLOW_THE_LEADER", 3.0)
			assert(active, "Wrong Way is only disabled for Easter Egg Hunt")
		end,
	},
	{
		name = "No raceMode (legacy callers) behaves like a normal race",
		fn = function()
			local state = RaceHudMath.createWrongWayState()
			local active = false
			for _ = 1, 60 do
				active = RaceHudMath.stepWrongWay(state, {
					dt = DT,
					linVel = { x = 0, y = 0, z = -20 },
					kartForward = { x = 0, y = 0, z = -1 },
					trackDir = { x = 0, y = 0, z = 1 },
					racePhase = "RACE_PHASE",
					raceFinished = false,
					isInAnimation = false,
				})
			end
			assert(active, "nil raceMode must not disable Wrong Way")
		end,
	},
}

return tests
