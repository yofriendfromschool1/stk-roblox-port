--!strict
-- tests/RescueStepBack.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track_sector.cpp:L144-L159 (STK 1.5 rev 18627): TrackSector::rescue() sends the kart to the
-- predecessor of the last valid graph node, "so it makes it less likely to fall in a rescue loop since the kart moves
-- back on each attempt". color-road's slanted zipper brick rescued the kart 1.3 m before the lip at standstill.

local CheckManager = require("../src/shared/race/CheckManager")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg)
	end
end

local POINTS = {}
for i = 1, 6 do
	table.insert(POINTS, { x = 0, y = 2, z = i * 10 })
end

local BRANCH = { { points = { { x = 5, y = 3, z = 0 }, { x = 5, y = 3, z = 10 }, { x = 5, y = 3, z = 20 } } } }

return {
	{
		name = "a rescue on the main loop moves one driveline point back",
		fn = function()
			local pos, _, quad, branch = CheckManager.stepRescueBack(
				{ x = 0, y = 2.35, z = 40 },
				0,
				4,
				0,
				0,
				0,
				{},
				POINTS,
				nil,
				0.7
			)
			assertTrue(quad == 3 and branch == 0, "quad " .. quad)
			assertTrue(pos.z == 30 and math.abs(pos.y - 2.35) < 1e-6, "pos.z " .. pos.z)
		end,
	},
	{
		name = "a rescue on a branch stays on the branch",
		fn = function()
			local pos, _, quad, branch = CheckManager.stepRescueBack(
				{ x = 5, y = 3.35, z = 20 },
				0,
				3,
				1,
				0,
				0,
				{},
				POINTS,
				BRANCH,
				0.7
			)
			assertTrue(quad == 2 and branch == 1, "quad " .. quad .. " branch " .. branch)
			assertTrue(pos.x == 5 and pos.z == 10, "pos " .. pos.x .. "," .. pos.z)
		end,
	},
	{
		name = "the first point has nothing behind it and is kept",
		fn = function()
			local pos, _, quad = CheckManager.stepRescueBack(
				{ x = 0, y = 2.35, z = 10 },
				0,
				1,
				0,
				0,
				0,
				{},
				POINTS,
				nil,
				0.7
			)
			assertTrue(quad == 1 and pos.z == 10, "moved")
		end,
	},
}
