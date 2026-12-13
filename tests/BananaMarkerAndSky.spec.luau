--!strict
-- tests/BananaMarkerAndSky.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The banana peel respawn marker, and add-on tracks with vertex-painted meshes under a one-colour sky (the exporter
-- half: tools/stk2rbx/test_addon_sync.py).

local AddonAppearance = require("../src/shared/addons/AddonAppearance")
local AddonVisualPlan = require("../src/shared/addons/AddonVisualPlan")
local ItemWorld = require("../src/shared/items/ItemWorld")
local PickupHologramMath = require("../src/shared/items/PickupHologramMath")
local TrackEnvironmentMath = require("../src/shared/track/TrackEnvironmentMath")

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local tests = {}

table.insert(tests, {
	name = "banana marker: up for the whole 2 s respawn, growing, then one burst as the peel returns",
	fn = function()
		local world = ItemWorld.createEmpty("NORMAL_RACE")
		local peel = assert(ItemWorld.addTrackItem(world, 1, "banana", { x = 0, y = 0, z = 0 }))
		local total = ItemWorld.returnTicks("banana", world.isBattle)
		check(PickupHologramMath.kindFor(peel.itemType) == "banana", "a peel leaves a marker")
		check(PickupHologramMath.IMAGES.banana ~= PickupHologramMath.IMAGES["item"], "its own ring and emblem")
		check(PickupHologramMath.pose(peel.ticksTillReturn, total, 0) == nil, "no marker on a peel that is there")
		check(#ItemWorld.checkHits(world, { x = 0, y = 0, z = 0 }, 1) == 1, "collected")
		check(peel.ticksTillReturn == total, "hidden for its return time")
		local first = assert(PickupHologramMath.pose(peel.ticksTillReturn, total, 0), "marker after the hit")
		local shown, bursts, previous, last = 0, 0, peel.ticksTillReturn, first
		for _ = 1, total + 10 do
			ItemWorld.tick(world)
			local pose = PickupHologramMath.pose(peel.ticksTillReturn, total, 0)
			if pose ~= nil then
				shown += 1
				last = pose
			end
			if PickupHologramMath.finishedRespawn(previous, peel.ticksTillReturn) then
				bursts += 1
			end
			previous = peel.ticksTillReturn
		end
		check(shown == total - 1, "marker on every tick away, got " .. shown)
		check(last.diameterM > first.diameterM, "grows towards the return")
		check(bursts == 1, "one burst, got " .. bursts)
	end,
})

table.insert(tests, {
	name = "flat sky: a sky colour with no box or one image on all faces; a real sky box is left alone",
	fn = function()
		local red = { 255, 36, 23 }
		local function box(back: string): { [string]: string }
			return { top = "a", bottom = "a", left = "a", right = "a", front = "a", back = back }
		end
		check(TrackEnvironmentMath.flatSkyColor(red, nil) == red, "no box")
		check(TrackEnvironmentMath.flatSkyColor(red, box("a")) == red, "one-colour box")
		check(TrackEnvironmentMath.flatSkyColor(red, box("b")) == nil, "image sky box wins")
		check(TrackEnvironmentMath.flatSkyColor(nil, nil) == nil, "no sky colour")
	end,
})

table.insert(tests, {
	name = "vertex-painted add-on mesh: white tint and the smooth flag, so the mesh colours show as painted",
	fn = function()
		local resolver: any = {}
		local plan = AddonVisualPlan.build({ VertexColors = true, FlatR = 255, FlatG = 255, FlatB = 255 }, resolver)
		check(plan.vertexColors and plan.imageUrl == "", "painted, no texture")
		local flat = assert(plan.flat, "tint")
		check(flat.r == 255 and flat.g == 255 and flat.b == 255, "white keeps the vertex colours")
		check(not AddonVisualPlan.build({}, resolver).vertexColors, "ordinary surface")
		check(AddonAppearance.apply ~= nil, "applied by AddonService")
	end,
})

return tests
