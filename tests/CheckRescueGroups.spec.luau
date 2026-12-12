--!strict
-- tests/CheckRescueGroups.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Add-on tracks stack several check lines per gate (waphin: ids 1-3, 4-6, 7-9, 10-12), so activation groups are keyed
-- 0, 1, 4, 7, 10. The rescue clamp took "group before N" as N - 1, found no such group and allowed every quad: a kart
-- that fell past a line it had not crossed was rescued beyond it, and that lap could never count. STK only moves the
-- rescue node once the required check line has been triggered (track_sector.cpp:L91-L118).

local CheckManager = require("../src/shared/race/CheckManager")

local QUAD_M = 10.0
local QUADS = 40

-- A straight driveline along +z, quad i at z = 10 * (i - 1).
local function driveline()
	local points = {}
	for i = 1, QUADS do
		table.insert(points, { x = 0.0, y = 0.0, z = QUAD_M * (i - 1) })
	end
	return points
end

local function line(id: number, z: number, otherIds: { number }, sameGroup: { number }, kind: string?)
	return {
		id = id,
		kind = kind or "activate",
		otherIds = otherIds,
		sameGroup = sameGroup,
		p1 = { x = -8.0, y = 0.0, z = z },
		p2 = { x = 8.0, y = 0.0, z = z },
	}
end

-- lap line in quad 1, gate 1 (ids 1-3) in quad 11, gate 4 (ids 4-6) in quad 21, gate 7 (ids 7-9) in quad 31
local CHECKS = {
	line(0, 5.0, { 1, 2, 3 }, { 0 }, "lap"),
	line(1, 105.0, { 4, 5, 6 }, { 1, 2, 3 }),
	line(2, 105.0, { 4, 5, 6 }, { 1, 2, 3 }),
	line(3, 105.0, { 4, 5, 6 }, { 1, 2, 3 }),
	line(4, 205.0, { 7, 8, 9 }, { 4, 5, 6 }),
	line(5, 205.0, { 7, 8, 9 }, { 4, 5, 6 }),
	line(6, 205.0, { 7, 8, 9 }, { 4, 5, 6 }),
	line(7, 305.0, { 0 }, { 7, 8, 9 }),
	line(8, 305.0, { 0 }, { 7, 8, 9 }),
	line(9, 305.0, { 0 }, { 7, 8, 9 }),
}

local function allowedQuads(nextCheckpoint: number): (number, number, number)
	local points = driveline()
	local first, last, count = 0, 0, 0
	for quad = 1, QUADS do
		if CheckManager.isQuadAllowedForProgress(quad, 0, nextCheckpoint, CHECKS :: any, points) then
			if first == 0 then
				first = quad
			end
			last = quad
			count += 1
		end
	end
	return first, last, count
end

return {
	{
		name = "sparse check groups: rescue is bounded by the previous and the next armed line",
		fn = function()
			for nextCheckpoint, window in { [1] = { 1, 10 }, [4] = { 11, 20 }, [7] = { 21, 30 } } do
				local first, last, count = allowedQuads(nextCheckpoint)
				assert(
					first == window[1] and last == window[2] and count == window[2] - window[1] + 1,
					string.format("next=%d allowed %d..%d (%d quads)", nextCheckpoint, first, last, count)
				)
			end
			local first, last, count = allowedQuads(0)
			assert(first == 31 and last == QUADS and count == QUADS - 30, "after the last gate: up to the lap line")
		end,
	},
	{
		name = "sparse check groups: a kart past an uncrossed gate is rescued behind it and can still finish the lap",
		fn = function()
			local points = driveline()
			-- armed: gate 4 (crossed gate 1); the kart is now at quad 25, beyond gate 4 without having crossed it
			assert(not CheckManager.isQuadAllowedForProgress(25, 0, 4, CHECKS :: any, points), "quad past gate 4")
			local pos = CheckManager.getRescuePose(CHECKS :: any, 0, 4, points, { x = 0.0, y = 0.0, z = 0.0 }, 0.0)
			assert(math.abs(pos.z - 105.0) < 1e-6, "getRescuePose returns to gate 1, not the start: z " .. pos.z)
		end,
	},
}
