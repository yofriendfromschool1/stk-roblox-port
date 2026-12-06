--!strict
-- src/shared/race/modes/BattleSpawn.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/world_with_rank.cpp:L175-L215 WorldWithRank::getRescuePositionIndex (STK 1.5 rev 18627)
-- Battle respawn: of all start positions, the one with the largest summed distance to the other karts, skipping
-- any start with another kart closer than 5 m.

local ArenaModeTuning = require("./ArenaModeTuning")
local Math3D = require("../../sim/Math3D")

type Vec3 = Math3D.Vec3

local BattleSpawn = {}

-- `starts` are the track start positions, `others` the positions of every kart except the one being rescued.
-- Returns the 1-based start index. When no start is clear (a crowded arena) the one with the largest
-- clearance is used instead of upstream's assert.
function BattleSpawn.farthestStart(starts: { Vec3 }, others: { Vec3 }): number
	local best, bestSum = 0, -1.0
	local fallback, fallbackClear = 1, -1.0
	for n, s in starts do
		local sum = 0.0
		local clear = true
		local nearest = math.huge
		for _, k in others do
			local dx, dy, dz = k.x - s.x, k.y - s.y, k.z - s.z
			local d2 = dx * dx + dy * dy + dz * dz
			nearest = math.min(nearest, d2)
			if d2 < ArenaModeTuning.CLEAR_SPAWN_RANGE2 then
				clear = false
			end
			sum += math.sqrt(d2)
		end
		if clear and sum > bestSum then
			best, bestSum = n, sum
		end
		if nearest > fallbackClear then
			fallback, fallbackClear = n, nearest
		end
	end
	if best == 0 then
		return fallback
	end
	return best
end

return table.freeze(BattleSpawn)
