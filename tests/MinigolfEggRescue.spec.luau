--!strict
-- tests/MinigolfEggRescue.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- An egg lying on a reset floor (minigolf's pit: seabed.jpg `reset="Y"`) must be collectable. Upstream rescues on
-- reset-material contact only (`isDriveReset() && isOnGround()`, kart.cpp:L1711) and tests item hits in the same
-- Kart::update (kart.cpp:L1740); OpenKart's early mid-air edge rescue is deferred in Easter Egg Hunt.

local EasterEggHunt = require("../src/shared/race/modes/EasterEggHunt")
local EdgeRescue = require("../src/shared/sim/EdgeRescue")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local PIT_EGG = { -40.1, -14.19, 26.2 }
local FLOOR_Y = -14.19

local seabedBelow = {
	raycast = function()
		return { materialName = "seabed.jpg" }
	end,
}
local roadBelow = {
	raycast = function()
		return { materialName = "road.jpg" }
	end,
}

-- Falls from `startY` at 10 m/s on the 120 Hz fixed step; returns the first tick an edge rescue would fire (or nil).
local function fallUntilEdgeRescue(query: any, defer: boolean, startY: number): (number?, number)
	local y = startY
	local descent = 0
	for tick = 1, 1200 do
		y -= 10.0 / 120.0
		local rescue, nextDescent = EdgeRescue.evaluate({
			numWheelsGrounded = 0,
			pos = { x = PIT_EGG[1], y = y, z = PIT_EGG[3] },
			linVelY = -10.0,
			airborneDescentTicks = descent,
			racePhase = "RACE_PHASE",
			isRescuing = false,
			hasItemAnimation = false,
			worldQuery = query,
			deferToResetContact = defer,
		})
		descent = nextDescent
		if rescue then
			return tick, y
		end
		if y <= FLOOR_Y + 0.4 then
			break
		end
	end
	return nil, y
end

local tests: { TestCase } = {
	{
		name = "default behaviour: the early edge rescue fires mid-air above a reset floor outside the corridor",
		fn = function()
			local tick, y = fallUntilEdgeRescue(seabedBelow, false, -8.0)
			assert(tick ~= nil, "control: the documented early edge rescue still fires in ordinary races")
			assert(y > FLOOR_Y + 1.0, "it fires well above the floor (this is what hid the pit egg)")
		end,
	},
	{
		name = "Easter Egg Hunt: no edge rescue while falling to a reset floor, the kart reaches the egg",
		fn = function()
			local tick, y = fallUntilEdgeRescue(seabedBelow, true, -8.0)
			assert(tick == nil, "deferToResetContact must not rescue before the kart touches the reset floor")
			assert(y <= FLOOR_Y + 0.4, "the kart reached the pit floor")
		end,
	},
	{
		name = "the egg is collected on the touchdown tick, before the contact rescue completes",
		fn = function()
			local egg = EasterEggHunt.create({ PIT_EGG })
			-- Wheels touch seabed at kart centre ~0.45 m above the floor (kart.cpp:L1711 starts the rescue on this tick).
			local hits = EasterEggHunt.checkCollect(egg, "p1", PIT_EGG[1], FLOOR_Y + 0.45, PIT_EGG[3])
			assert(#hits == 1 and hits[1] == 1, "egg collected at touchdown")
			assert(egg.found == 1 and egg.complete, "counter updated")
			-- A rescue lifts the kart away afterwards; the egg stays collected.
			assert(
				#EasterEggHunt.checkCollect(egg, "p1", PIT_EGG[1], FLOOR_Y + 8.0, PIT_EGG[3]) == 0,
				"no double count"
			)
		end,
	},
	{
		name = "mid-air at the old rescue height the egg is out of reach (why the early rescue lost it)",
		fn = function()
			local egg = EasterEggHunt.create({ PIT_EGG })
			local hits = EasterEggHunt.checkCollect(egg, "p1", PIT_EGG[1], -10.8, PIT_EGG[3])
			assert(#hits == 0, "3.4 m above the egg is outside the pickup radius")
		end,
	},
	{
		name = "a non-reset surface below never edge-rescues, with or without the Easter Egg Hunt flag",
		fn = function()
			assert(select(1, fallUntilEdgeRescue(roadBelow, false, -8.0)) == nil, "road below, normal")
			assert(select(1, fallUntilEdgeRescue(roadBelow, true, -8.0)) == nil, "road below, egg hunt")
		end,
	},
}

return tests
