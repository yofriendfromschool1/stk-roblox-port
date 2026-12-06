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
		name = "isCTF and isNotCTF follow CAPTURE_THE_FLAG",
		fn = function()
			assert(TrackObjectWorld.evalCondition("isCTF", false, "CAPTURE_THE_FLAG"), "isCTF in CTF")
			assert(not TrackObjectWorld.evalCondition("isNotCTF", false, "CAPTURE_THE_FLAG"), "isNotCTF in CTF")
			for _, raceType in { "NORMAL_RACE", "THREE_STRIKES", "FREE_FOR_ALL", "EASTER_EGG_HUNT" } do
				assert(not TrackObjectWorld.evalCondition("isCTF", false, raceType), "isCTF outside CTF: " .. raceType)
				assert(
					TrackObjectWorld.evalCondition("isNotCTF", false, raceType),
					"isNotCTF outside CTF: " .. raceType
				)
			end
		end,
	},
	{
		name = "other predicates are unchanged by the race type",
		fn = function()
			for _, raceType in { "NORMAL_RACE", "EASTER_EGG_HUNT", "CAPTURE_THE_FLAG" } do
				assert(not TrackObjectWorld.evalCondition("isNotNetworking", false, raceType), "notNetworking false")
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
