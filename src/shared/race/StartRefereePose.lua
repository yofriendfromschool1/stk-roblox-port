--!strict
-- src/shared/race/StartRefereePose.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_gui_base.cpp:L478-L518 (STK 1.5).
-- Where the start referee is and which light it shows, from the race clock (pure Luau).

local FixedStep = require("../sim/FixedStep")
local RaceState = require("../sim/RaceState")

export type Pose = {
	visible: boolean,
	rsg: number, -- 0 ready (red), 1 set (amber), 2 go (green)
	heightOffsetM: number,
}

local StartRefereePose = {}

StartRefereePose.INTRO_START_HEIGHT_M = 10.0 -- race_gui_base.cpp:L480
StartRefereePose.DESCENT_SPEED_MPS = 5.0 -- race_gui_base.cpp:L499
StartRefereePose.ASCENT_SPEED_MPS = 5.0 -- race_gui_base.cpp:L485

function StartRefereePose.compute(phase: RaceState.RacePhase, raceTick: number): Pose
	if phase == "TRACK_INTRO_PHASE" then
		-- Comes down with a red light during the track intro, then waits at the grid (L478-L500)
		local introSec = FixedStep.ticksToTime(math.max(0, raceTick - RaceState.TRACK_INTRO_START_TICK))
		local height = StartRefereePose.INTRO_START_HEIGHT_M - introSec * StartRefereePose.DESCENT_SPEED_MPS
		return { visible = true, rsg = 0, heightOffsetM = math.max(0.0, height) }
	elseif phase == "READY_PHASE" then
		return { visible = true, rsg = 0, heightOffsetM = 0.0 }
	elseif phase == "SET_PHASE" then
		return { visible = true, rsg = 1, heightOffsetM = 0.0 }
	elseif phase == "GO_PHASE" then
		local goSec = FixedStep.ticksToTime(math.max(0, raceTick - RaceState.GO_TICK))
		return { visible = true, rsg = 2, heightOffsetM = goSec * StartRefereePose.ASCENT_SPEED_MPS }
	end
	return { visible = false, rsg = 2, heightOffsetM = 0.0 }
end

return table.freeze(StartRefereePose)
