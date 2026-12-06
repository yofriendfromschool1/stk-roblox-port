--!strict
-- tests/ModeGatedObjects.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- `if="isEasterEgg"` objects (olivermath scripting.as: getMinorRaceMode() == EASTER_EGG) follow the race type
-- (track_object.cpp:L142-L145, L387-L443); other predicates keep their fixed OpenKart meaning.

local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local tests: { TestCase } = {
	{
		name = "isEasterEgg is true only for EASTER_EGG_HUNT",
		fn = function()
			assert(TrackObjectWorld.evalCondition("isEasterEgg", false, "EASTER_EGG_HUNT"), "egg hunt")
			assert(not TrackObjectWorld.evalCondition("isEasterEgg", false, "NORMAL_RACE"), "normal race")
			assert(not TrackObjectWorld.evalCondition("isEasterEgg", false, "TIME_TRIAL"), "time trial")
			assert(not TrackObjectWorld.evalCondition("isEasterEgg", false, "FOLLOW_THE_LEADER"), "FTL")
			assert(not TrackObjectWorld.evalCondition("isEasterEgg", false, nil), "no race type")
		end,
	},
	{
		name = "isEasterEgg is case-insensitive and independent of track direction",
		fn = function()
			assert(TrackObjectWorld.evalCondition("ISEASTEREGG", true, "EASTER_EGG_HUNT"), "reverse egg hunt")
			assert(not TrackObjectWorld.evalCondition("iseasteregg", true, "NORMAL_RACE"), "reverse normal race")
		end,
	},
	{
		name = "other predicates are unchanged by the race type",
		fn = function()
			for _, raceType in { "NORMAL_RACE", "EASTER_EGG_HUNT" } do
				assert(not TrackObjectWorld.evalCondition("isCTF", false, raceType), "CTF stays false")
				assert(TrackObjectWorld.evalCondition("isNotCTF", false, raceType), "notCTF stays true")
				assert(not TrackObjectWorld.evalCondition("false", false, raceType), "literal false")
				assert(TrackObjectWorld.evalCondition("isTrackReverse", true, raceType), "reverse follows orientation")
				assert(not TrackObjectWorld.evalCondition("isTrackReverse", false, raceType), "forward race")
			end
		end,
	},
	{
		name = "a gated body is enabled and collides only in Easter Egg Hunt",
		fn = function()
			local spec: any = {
				id = "ramp",
				kind = "mover",
				shape = "box",
				half = { 1, 1, 1 },
				center = { 0, 0, 0 },
				pos = { 0, 0, 0 },
				hpr = { 0, 0, 0 },
				scale = { 1, 1, 1 },
				ifCond = "isEasterEgg",
			}
			local normal = TrackObjectWorld.create({ spec }, false, "NORMAL_RACE")
			local egg = TrackObjectWorld.create({ spec }, false, "EASTER_EGG_HUNT")
			assert(not normal.bodies[1].enabled, "hidden in a normal race")
			assert(egg.bodies[1].enabled, "present in Easter Egg Hunt")
		end,
	},
}

return tests
