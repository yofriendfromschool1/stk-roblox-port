--!strict
-- tests/SkidMarks.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local FixedStep = require("../src/shared/sim/FixedStep")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local ItemTuning = require("../src/shared/ItemTuning")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SkidMarkMath = require("../src/shared/kart/SkidMarkMath")

local function makeFlatPlaneWorld(groundY: number): KartSolver.WorldQuery
	return {
		raycast = function(origin, dir, length)
			if dir.y < 0 and origin.y >= groundY then
				local dist = (origin.y - groundY) / -dir.y
				if dist >= 0 and dist <= length then
					return {
						distance = dist,
						point = { x = origin.x, y = groundY, z = origin.z },
						normal = { x = 0, y = 1, z = 0 },
						highTireAdhesion = false,
						surfaceGrip = 1.0,
						materialName = "sand",
					}
				end
			end
			return nil
		end,
	}
end

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

return {
	{
		name = "strips run only while accumulating, grounded and past the graphical jump",
		fn = function()
			for _, side in { "LEFT", "RIGHT" } do
				local state = "SKID_ACCUMULATE_" .. side
				assert(SkidMarkMath.isSkidding(state, true, false), "drawing " .. side)
				assert(not SkidMarkMath.isSkidding(state, false, false), "airborne breaks " .. side)
				assert(not SkidMarkMath.isSkidding(state, true, true), "jumping " .. side)
				assert(not SkidMarkMath.isSkidding("SKID_SHOW_GFX_" .. side, true, false), "released " .. side)
			end
			assert(not SkidMarkMath.isSkidding("SKID_NONE", true, false), "none")
			assert(not SkidMarkMath.isSkidding("SKID_BREAK", true, false), "break")
		end,
	},
	{
		name = "strip budget is 500 / clamp(karts, 5, 15) per wheel",
		fn = function()
			assert(SkidMarkMath.maxStripsPerWheel(1) == 100, "1 kart")
			assert(SkidMarkMath.maxStripsPerWheel(5) == 100, "5 karts")
			assert(SkidMarkMath.maxStripsPerWheel(12) == 41, "12 karts")
			assert(SkidMarkMath.maxStripsPerWheel(15) == 33, "15 karts")
			assert(SkidMarkMath.maxStripsPerWheel(20) == 33, "20 karts")
		end,
	},
	{
		name = "ribbons are 0.32 wide along the axle and lifted along the normal",
		fn = function()
			local left = Math3D.vec3(-0.355, 0, 0.3)
			local right = Math3D.vec3(0.355, 0, 0.3)
			local edges = assert(SkidMarkMath.ribbonEdges(left, right, Math3D.vec3(0, 1, 0)), "edges")
			for _, pair in { edges.left, edges.right } do
				assertNear(Math3D.len(Math3D.sub(pair[2], pair[1])), 0.32, 1e-9, "width")
				assertNear(pair[1].y, 0.055, 1e-9, "lift")
				assertNear(pair[2].z, 0.3, 1e-9, "width runs along the axle")
			end
			assertNear((edges.left[1].x + edges.left[2].x) / 2, -0.355, 1e-9, "centred on the left contact")
			assertNear((edges.right[1].x + edges.right[2].x) / 2, 0.355, 1e-9, "centred on the right contact")
			assert(SkidMarkMath.ribbonEdges(left, left, Math3D.vec3(0, 1, 0)) == nil, "coincident wheels")
		end,
	},
	{
		name = "fade starts at alpha 200/255 and ends invisible",
		fn = function()
			local keys = SkidMarkMath.fadeKeypoints()
			assert(keys[1][1] == 0 and keys[1][2] == 1, "newest edge is invisible")
			assertNear(1 - keys[2][2], 200 / 255, 0.002, "peak alpha")
			assert(keys[3][1] == 1 and keys[3][2] == 1, "faded out")
			assert(SkidMarkMath.FADE_TIME == 60 and SkidMarkMath.ENGINE_LIFETIME_CAP == 20, "times")
			assert(SkidMarkMath.GREY == 32, "rubber grey")
		end,
	},
	{
		name = "bubblegum forces marks on while grounded, even straight, but never in the air",
		fn = function()
			assert(SkidMarkMath.isSkidding("SKID_NONE", true, false, true), "forced, driving straight")
			assert(SkidMarkMath.isSkidding("SKID_BREAK", true, false, true), "forced, any skid state")
			assert(
				SkidMarkMath.isSkidding("SKID_ACCUMULATE_LEFT", true, true, true),
				"forced marks ignore the graphical jump (skid_marks.cpp:L157-L165)"
			)
			assert(not SkidMarkMath.isSkidding("SKID_NONE", false, false, true), "airborne breaks forced ribbons")
			assert(not SkidMarkMath.isSkidding("SKID_ACCUMULATE_LEFT", false, false, true), "airborne with a drift too")
			assert(not SkidMarkMath.isSkidding("SKID_NONE", true, false, false), "not forced, not drifting")
			assert(not SkidMarkMath.isSkidding("SKID_NONE", true, false), "omitted flag means not forced")
		end,
	},
	{
		name = "mark colour: grey drift, pink gum, green Nolok gum (kart.cpp:L3371-L3386)",
		fn = function()
			local grey = SkidMarkMath.markColor(false, false)
			assert(grey.r == 32 and grey.g == 32 and grey.b == 32, "drift marks stay grey")
			local pink = SkidMarkMath.markColor(true, false)
			assert(pink.r == 255 and pink.g == 133 and pink.b == 253, "pink")
			local green = SkidMarkMath.markColor(true, true)
			assert(green.r == 61 and green.g == 87 and green.b == 23, "Nolok green")
			-- Nolok's origin only matters while the gum is stuck.
			local afterExpiry = SkidMarkMath.markColor(false, true)
			assert(afterExpiry.r == 32 and afterExpiry.g == 32 and afterExpiry.b == 32, "reverts to grey")
		end,
	},
	{
		name = "gum lifecycle: marks for exactly the stuck duration, break in the air, revert to drift marks on expiry",
		fn = function()
			local eff = ItemEffectState.create()
			assert(not ItemEffectState.isBubblegumStuck(eff), "clean tyres")
			assert(ItemEffectState.triggerBubblegumSlow(eff, 0, false), "gum hit")
			local expected = FixedStep.timeToTicks(ItemTuning.bubblegum.DURATION_SEC)
			local drawn, airborneBreaks = 0, 0
			for tick = 1, expected + 60 do
				local stuck = ItemEffectState.isBubblegumStuck(eff)
				local grounded = not (tick >= 30 and tick < 40)
				local forcedMark = SkidMarkMath.isSkidding("SKID_NONE", grounded, false, stuck)
				if forcedMark then
					drawn += 1
					assert(stuck and grounded, "a mark only while stuck and grounded")
					local c = SkidMarkMath.markColor(stuck, eff.bubblegumNolok)
					assert(c.r == 255 and c.b == 253, "pink while stuck")
				elseif stuck and not grounded then
					airborneBreaks += 1
				end
				ItemEffectState.tick(eff)
			end
			assert(airborneBreaks == 10, "the ribbon breaks for the 10 airborne ticks, got " .. airborneBreaks)
			assert(drawn == expected - 10, "marks for the stuck duration minus the jump, got " .. drawn)
			assert(not ItemEffectState.isBubblegumStuck(eff), "gum wore off")
			assert(
				not SkidMarkMath.isSkidding("SKID_NONE", true, false, ItemEffectState.isBubblegumStuck(eff)),
				"no marks"
			)
			assert(
				SkidMarkMath.isSkidding("SKID_ACCUMULATE_RIGHT", true, false, false),
				"normal drift marks work again after expiry"
			)
			local c = SkidMarkMath.markColor(ItemEffectState.isBubblegumStuck(eff), eff.bubblegumNolok)
			assert(c.r == 32, "grey after expiry")
		end,
	},
	{
		name = "gum pickup through stepWithItems records who dropped it: Nolok gum is green, other gum pink, and it survives net sync",
		fn = function()
			local world = makeFlatPlaneWorld(0.0)
			local victimProfile = KartTuning.buildProfile("medium", "best")
			for _, fromNolok in { true, false } do
				local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
				ItemWorld.dropBubblegum(itemWorld, { x = 0, y = 0.2, z = 0 }, 7, nil, fromNolok)
				-- The replicated dynamic item keeps the flag too.
				local replica = ItemWorld.createEmpty("NORMAL_RACE")
				ItemWorld.applySnapshot(replica, ItemWorld.captureSnapshot(itemWorld))
				assert((replica.items[1].fromNolok == true) == fromNolok, "snapshot keeps fromNolok")

				local victim = KartSolver.createState(victimProfile, { x = 0, y = 0.291, z = 0 }, 0)
				KartSolver.stepWithItems(
					victim,
					{ accel = 1, brake = false, steer = 0, drift = false, fire = false },
					world,
					FixedStep.FIXED_DT,
					itemWorld,
					{ isServer = false, kartId = 2 }
				)
				assert(ItemEffectState.isBubblegumStuck(victim.itemEffect), "gum stuck after driving over it")
				assert(victim.itemEffect.bubblegumNolok == fromNolok, "dropper recorded on the effect")
				local color = SkidMarkMath.markColor(true, victim.itemEffect.bubblegumNolok)
				assert((color.g == 87) == fromNolok, "green only for Nolok's gum")

				local restored = KartSolver.createState(victimProfile, { x = 0, y = 0.291, z = 0 }, 0)
				KartSolver.applyNetState(restored, KartSolver.captureNetState(victim))
				assert(restored.itemEffect.bubblegumNolok == fromNolok, "captureNetState / applyNetState round trip")
				assert(ItemEffectState.isBubblegumStuck(restored.itemEffect), "still stuck after the round trip")
			end
		end,
	},
}
