--!strict
-- tests/RaceGrid.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Race-start grid seating: every kart rests on the road on frame 1 (no burial, no spawn rescue), also on a sloped road
-- like Gran Paradiso Island's start straight and with an overhead deck above the grid.

local FixedStep = require("../src/shared/sim/FixedStep")
local GranParadisoIslandData = require("../src/shared/track/GranParadisoIslandData")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local RaceGrid = require("../src/shared/race/RaceGrid")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

local DT = FixedStep.FIXED_DT

type Vec3 = { x: number, y: number, z: number }

-- Road plane y = h0 + k * z (rises towards +z) with an optional overhead deck `deckAbove` metres over it.
local function makeRoad(h0: number, k: number, deckAbove: number?): KartSolver.WorldQuery
	local nLen = math.sqrt(1 + k * k)
	local normal = { x = 0, y = 1 / nLen, z = -k / nLen }
	local function plane(o: Vec3, d: Vec3, len: number, lift: number, n: Vec3, mat: string): KartSolver.RayHit?
		local denom = d.y - k * d.z
		if math.abs(denom) < 1e-9 then
			return nil
		end
		local t = (h0 + lift + k * o.z - o.y) / denom
		if t < 0 or t > len then
			return nil
		end
		if d.x * n.x + d.y * n.y + d.z * n.z > 0 then
			return nil -- back face
		end
		return {
			distance = t,
			point = { x = o.x + d.x * t, y = o.y + d.y * t, z = o.z + d.z * t },
			normal = n,
			materialName = mat,
		}
	end
	return {
		raycast = function(o: Vec3, d: Vec3, len: number): KartSolver.RayHit?
			local road = plane(o, d, len, 0, normal, "road.jpg")
			if deckAbove == nil then
				return road
			end
			-- Deck top is a floor, its underside faces down; both are solid planes `deckAbove` over the road.
			local deckTop = plane(o, d, len, deckAbove, normal, "road.jpg")
			local underside = if d.y < 0 or o.y < h0 + deckAbove + k * o.z
				then nil
				else plane(o, d, len, deckAbove, { x = 0, y = -normal.y, z = -normal.z }, "road.jpg")
			local best = road
			for _, c in { deckTop, underside } do
				if c ~= nil and (best == nil or c.distance < best.distance) then
					best = c
				end
			end
			return best
		end,
	}
end

local function groundY(h0: number, k: number, z: number): number
	return h0 + k * z
end

local function coast(
	state: KartSolver.KartState,
	query: KartSolver.WorldQuery,
	ticks: number
): (number, number, boolean)
	local minAboveRoad = math.huge
	local rescued = 0
	for _ = 1, ticks do
		KartSolver.step(state, {
			accel = 0,
			brake = false,
			steer = 0,
			drift = false,
			nitro = false,
			fire = false,
			lookBack = false,
		}, query, DT)
		if state.rescueTicks > 0 or state.resetTriggered then
			rescued += 1
		end
		minAboveRoad = math.min(minAboveRoad, state.pos.y)
	end
	return minAboveRoad, rescued, state.isOnGround
end

-- Same offset maths as GreyboxKartServer.gridOffsetPos (heading +Z, yaw 0).
local function gridPos(base: Vec3, gradient: number?, side: number, back: number): Vec3
	return { x = base.x + side, y = RaceGrid.estimateY(base.y, gradient, back), z = base.z - back }
end

return {
	{
		name = "gradientFromSlots reads Gran Paradiso's rising grid (slots rise ~0.075 m per metre behind slot 0)",
		fn = function()
			local g = RaceGrid.gradientFromSlots(GranParadisoIslandData.startTransforms :: any)
			assert(g ~= nil and g > 0.06 and g < 0.09, "gradient " .. tostring(g))
			assert(
				RaceGrid.gradientFromSlots({ { pos = { x = 0, y = 0, z = 0 }, yawRad = 0 } }) == nil,
				"too few slots"
			)
		end,
	},
	{
		name = "reversed orientation: start moves 4 m along the original heading and its height follows the slope",
		fn = function()
			local fwd = TrackRegistry.getOriented("gran_paradiso_island", false)
			local rev = TrackRegistry.getOriented("gran_paradiso_island", true)
			assert(fwd.startGradient ~= nil and rev.startGradient ~= nil, "gradient present")
			assert(math.abs((rev.startGradient :: number) + (fwd.startGradient :: number)) < 1e-9, "gradient flips")
			local expected = fwd.startPos.y - (fwd.startGradient :: number) * 4.0
			assert(math.abs(rev.startPos.y - expected) < 1e-9, "reversed start height follows the slope")
		end,
	},
	{
		name = "seat: every row of a sloped 12-kart grid ends up resting on the road with no rescue; the flat grid does not",
		fn = function()
			local h0, k = 7.43, -0.0745 -- road falls towards +z, so rows behind slot 0 (lower z) sit higher
			local query = makeRoad(h0, k)
			local base = { x = 0, y = groundY(h0, k, 0) + KartTuning.suspension.rest, z = 0 }
			local flatFailures = 0
			for slot = 0, 11 do
				local row = math.floor(slot / 2)
				local side = if slot % 2 == 0 then -2.4 else 2.4
				local flat = gridPos(base, nil, side, row * 3.5)
				local est = gridPos(base, 0.0745, side, row * 3.5)
				local seated, found = RaceGrid.seat(query, est)
				assert(found, "floor found for slot " .. slot)
				local want = groundY(h0, k, seated.z) + KartTuning.suspension.rest
				assert(
					math.abs(seated.y - want) < 1e-6,
					string.format("slot %d seated %.3f want %.3f", slot, seated.y, want)
				)

				local prof = KartTuning.buildProfile("medium", "best")
				local good = KartSolver.createState(prof, seated, 0)
				local _, rescued, grounded = coast(good, query, 240)
				assert(rescued == 0, "slot " .. slot .. " triggered a rescue/reset")
				assert(grounded, "slot " .. slot .. " resting on the road")
				assert(
					good.pos.y > groundY(h0, k, good.pos.z) + 0.1,
					string.format("slot %d sunk: y %.3f road %.3f", slot, good.pos.y, groundY(h0, k, good.pos.z))
				)

				local bad = KartSolver.createState(prof, flat, 0)
				local _, _, badGrounded = coast(bad, query, 240)
				if not badGrounded or bad.pos.y < groundY(h0, k, bad.pos.z) - 0.2 then
					flatFailures += 1
				end
			end
			assert(flatFailures > 0, "the old flat-y grid must have failed on this slope (test would not discriminate)")
		end,
	},
	{
		name = "seat: a row buried 0.9 m deep is lifted, an overhead deck is not mistaken for the road",
		fn = function()
			local h0, k = 3.0, 0.0
			local query = makeRoad(h0, k, 1.6)
			local buried = { x = 1, y = h0 - 0.9, z = 4 }
			local seated, found = RaceGrid.seat(query, buried)
			assert(
				found and math.abs(seated.y - (h0 + KartTuning.suspension.rest)) < 1e-6,
				"lifted onto the road, not the deck"
			)
			local onRoad = { x = 1, y = h0 + KartTuning.suspension.rest, z = 4 }
			local again = RaceGrid.seat(query, onRoad)
			assert(math.abs(again.y - onRoad.y) < 1e-6, "an already seated kart does not move")
		end,
	},
	{
		name = "seat: no floor leaves the position untouched, nil query is safe",
		fn = function()
			local empty: KartSolver.WorldQuery = {
				raycast = function(): KartSolver.RayHit?
					return nil
				end,
			}
			local p = { x = 1, y = 2, z = 3 }
			local out, found = RaceGrid.seat(empty, p)
			assert(not found and out.y == 2, "unchanged")
			local out2, found2 = RaceGrid.seat(nil, p)
			assert(not found2 and out2.y == 2, "nil query")
		end,
	},
}
