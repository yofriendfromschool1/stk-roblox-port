--!strict
-- tests/QuietBreezeLap.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- quiet-breeze: the elevated shortcut runs 10.6 m over the last stretch and drops off a cliff at x = 2.5, so a kart on it
-- crosses the lap line (x = 15.4, y = 0.0089) 5 to 10 m up. STK counts that lap from the kart's distance down the track
-- (check_lap.cpp:L61-L79); our line only reaches STK's +4 m (check_line.cpp:L90), so the lap was lost. tools/stk2rbx
-- gives that one lap line `overHeight = 14` (addon_sync.ADDON_LAP_OVER_HEIGHT_M). Fixture: the line as exported.

local CheckManager = require("../src/shared/race/CheckManager")

local function lapLine(overHeight: number?): any
	return {
		id = 0,
		kind = "lap",
		otherIds = { 1, 2, 3 },
		sameGroup = { 0 },
		p1 = { x = 15.405, y = 0.0089, z = 7.039 },
		p2 = { x = 15.405, y = 0.0089, z = -7.791 },
		overHeight = overHeight,
	}
end

local tests = {}

table.insert(tests, {
	name = "quiet-breeze: a kart coming off the elevated shortcut crosses the lap line only with overHeight",
	fn = function()
		-- Launch at the cliff edge (x = 2.5, y = 10.6) and land past the line: it is still 7 m up at x = 15.4.
		local function crosses(line: any, y: number): boolean
			return CheckManager.crossesCheckLine(14.9, y, 0, 15.9, y, 0, line)
		end
		assert(not crosses(lapLine(nil), 7.0), "STK's +4 m window misses the airborne kart")
		assert(crosses(lapLine(14), 7.0), "the quiet-breeze window counts it (11.5 m measured in Studio)")
		assert(crosses(lapLine(14), 10.8), "even at the launch height of the shortcut")
	end,
})

table.insert(tests, {
	name = "quiet-breeze: ground-level laps still count, and nothing far above or beside the line does",
	fn = function()
		local line = lapLine(14)
		assert(CheckManager.crossesCheckLine(14.9, 0.5, 0, 15.9, 0.5, 0, line), "ground pass")
		assert(
			CheckManager.crossesCheckLine(14.9, -0.5, 3, 15.9, -0.5, 3, line),
			"ground pass, off-centre, 0.5 m under"
		)
		assert(not CheckManager.crossesCheckLine(14.9, 15.5, 0, 15.9, 15.5, 0, line), "above the 14 m reach")
		assert(not CheckManager.crossesCheckLine(14.9, 0.5, 9, 15.9, 0.5, 9, line), "beside the line")
		assert(not CheckManager.crossesCheckLine(15.9, 0.5, 0, 16.9, 0.5, 0, line), "past the line, no crossing")
		assert(not CheckManager.crossesCheckLine(14.9, -2.5, 0, 15.9, -2.5, 0, line), "more than 1 m under")
	end,
})

table.insert(tests, {
	name = "quiet-breeze: the elevated road itself (x < 2.5) never reaches the lap line",
	fn = function()
		local line = lapLine(14)
		-- A kart driving along the elevated road at y = 10.2 stays west of the cliff edge: no segment of it crosses x = 15.4.
		assert(not CheckManager.crossesCheckLine(-20, 7.8, 0, 0, 10.2, 0, line), "elevated approach")
		assert(not CheckManager.crossesCheckLine(0, 10.2, 0, 2.4, 10.6, 0, line), "up to the cliff edge")
	end,
})

return tests
