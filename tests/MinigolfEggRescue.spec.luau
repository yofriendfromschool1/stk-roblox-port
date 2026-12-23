--!strict
-- tests/MinigolfEggRescue.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- An egg lying on a reset floor (minigolf's pit: seabed.jpg `reset="Y"`) must be collectable. Upstream rescues on
-- reset-material contact only (`isDriveReset() && isOnGround()`, kart.cpp:L1711) and tests item hits in the same
-- Kart::update (kart.cpp:L1740); OpenKart's early mid-air edge rescue is deferred in Easter Egg Hunt.

local TrackRegistry = require("../src/shared/track/TrackRegistry")
local EasterEggSets = require("../src/shared/track/EasterEggSets")
local CatalogData = require("../src/shared/menu/CatalogData")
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
	{
		name = "Easter Egg Hunt: nothing but the void below the map rescues by itself",
		fn = function()
			local function wants(eggHunt: boolean, posY: number, reset: boolean, off: boolean, stuck: boolean): boolean
				return EdgeRescue.wantsAutoRescue({
					eggHunt = eggHunt,
					posY = posY,
					voidY = -300,
					resetTriggered = reset,
					offTrack = off,
					stuck = stuck,
				})
			end
			assert(not wants(true, -15, true, false, false), "reset floor")
			assert(not wants(true, -15, false, true, false), "off the track")
			assert(not wants(true, -15, false, false, true), "no progress")
			assert(not wants(true, -299, true, true, true), "all at once, still above the void")
			assert(wants(true, -301, false, false, false), "falling out of the world")
			for _, case in { { true, false, false }, { false, true, false }, { false, false, true } } do
				assert(wants(false, -15, case[1], case[2], case[3]), "every other mode is unchanged")
			end
			assert(wants(false, -301, false, false, false), "void in every mode")
			assert(not wants(false, 0, false, false, false), "driving normally")
		end,
	},
	{
		name = "Easter Egg Hunt: every egg lies well above the void that still rescues",
		fn = function()
			local checked = 0
			for _, track in CatalogData.tracks do
				local sets = EasterEggSets.get(track.id)
				if sets == nil then
					continue
				end
				local voidY = TrackRegistry.get(track.id).voidResetYMeters
				for _, set in sets :: any do
					for _, egg in set do
						assert(egg[2] > voidY + 20, `{track.id}: an egg at {egg[2]} is near the void at {voidY}`)
						checked += 1
					end
				end
			end
			assert(checked > 100, "eggs were checked")
		end,
	},
}

return tests
