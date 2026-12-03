--!strict
-- tests/FortmagmaLaps.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Fort Magma has parallel check lines 3 and 4 (other-ids="3 4", same-group="3 4", scene.xml:L543-L553). STK arms every
-- other-id (check_structure.cpp:L228-L246), so both branches must count laps.

local CheckManager = require("../src/shared/race/CheckManager")
local FortmagmaData = require("../src/shared/track/FortmagmaData")

type Vec = { x: number, y: number, z: number }

local STEP_M = 0.25 -- one 120 Hz tick at 30 m/s

local function buildRoute(useBranch: boolean): { Vec }
	local centers = FortmagmaData.drivelineQuadCenters
	local branch = FortmagmaData.drivelineBranches[1]
	local seq: { Vec } = {}
	if useBranch then
		for i = 1, branch.fromQuad + 1 do
			table.insert(seq, centers[i])
		end
		for _, p in branch.points do
			table.insert(seq, p)
		end
		for i = branch.toQuad + 1, #centers do
			table.insert(seq, centers[i])
		end
	else
		for i = 1, #centers do
			table.insert(seq, centers[i])
		end
	end
	table.insert(seq, seq[1])
	return seq
end

local function driveLaps(useBranch: boolean, heightAboveRoad: number, laps: number): (number, { number })
	local route = buildRoute(useBranch)
	local progress = CheckManager.initKartProgress(FortmagmaData.checkpoints, { x = -72.082, y = 1.3, z = 52.0 }, 0)
	local prev: Vec? = nil
	local tick = 0
	local lapTicks: { number } = {}
	for _ = 1, laps do
		for i = 1, #route - 1 do
			local a, b = route[i], route[i + 1]
			local len = math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
			local steps = math.max(1, math.ceil(len / STEP_M))
			for s = 0, steps do
				local t = s / steps
				local p = {
					x = a.x + (b.x - a.x) * t,
					y = a.y + (b.y - a.y) * t + heightAboveRoad,
					z = a.z + (b.z - a.z) * t,
				}
				if prev ~= nil then
					tick += 1
					local _, lapInc = CheckManager.stepKart(progress, FortmagmaData.checkpoints, prev, p, tick, 99)
					if lapInc then
						table.insert(lapTicks, tick)
					end
				end
				prev = p
			end
		end
	end
	return progress.lap, lapTicks
end

return {
	{
		name = "fortmagma: main route (check line 4) counts laps 1 -> 2 -> 3",
		fn = function()
			for _, h in { 0.3, 1.0 } do
				local lap, ticks = driveLaps(false, h, 3)
				assert(lap == 3, string.format("main route lap=%d (h=%.1f)", lap, h))
				assert(#ticks == 3, "three lap increments on the main route")
			end
		end,
	},
	{
		name = "fortmagma: shortcut branch (check line 3) counts laps 1 -> 2 -> 3",
		fn = function()
			for _, h in { 0.3, 1.0 } do
				local lap, ticks = driveLaps(true, h, 3)
				assert(lap == 3, string.format("branch route lap=%d (h=%.1f)", lap, h))
				assert(#ticks == 3, "three lap increments on the branch")
			end
		end,
	},
	{
		name = "fortmagma: parallel check lines 3 and 4 share one group; monotonic progress agrees",
		fn = function()
			local graph = CheckManager.buildGraph(FortmagmaData.checkpoints)
			assert(#graph.byGroup[3] == 2, "group 3 holds both parallel lines")
			assert(graph.byGroup[4] == nil, "no separate group 4")
			assert(graph.maxActivateGroup == 3, "three activate groups")
			assert(CheckManager.getMonotonicCheckpoint(0, 3, FortmagmaData.checkpoints) == 3, "group 3 is hop 3")
		end,
	},
}
