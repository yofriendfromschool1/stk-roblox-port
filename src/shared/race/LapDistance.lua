--!strict
-- src/shared/race/LapDistance.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/linear_world.cpp:L293-L295 (overall distance = finished laps * track length + distance down
-- the track) with src/modes/linear_world.hpp:L113 (finished laps start at -1) (STK 1.5 rev 18627).
--
-- Distance round the driveline is 0 at node 1 and nearly a whole lap just behind it, where the start grid is. Left
-- like that, a kart waiting on the grid reads as a lap ahead of one that has crossed the line.

local LapDistance = {}

-- A kart that has not been through the middle of the lap and reads this far round it is behind the line.
local BEHIND_LINE_FRACTION = 0.75
-- No start grid reaches further back than this (20 karts in rows 3.5 m apart take 35 m).
local GRID_MAX_METERS = 100.0

-- Metres from node 1, negative behind the line. `passedMidpoint`: the kart has been round the middle of this lap.
function LapDistance.signed(distance: number, lapLength: number, passedMidpoint: boolean): number
	if not passedMidpoint and distance > lapLength * BEHIND_LINE_FRACTION then
		return distance - lapLength
	end
	return distance
end

-- For a kart first seen at `distance`: true when it is too far round to be waiting on a start grid, so it has driven
-- there (a mid-race join or a resync).
function LapDistance.midRace(distance: number, lapLength: number): boolean
	return distance > lapLength * 0.5 and lapLength - distance > GRID_MAX_METERS
end

return table.freeze(LapDistance)
