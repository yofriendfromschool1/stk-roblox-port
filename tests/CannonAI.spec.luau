--!strict
-- tests/CannonAI.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- skidding_ai.cpp:L243-L245: the AI does nothing while a kart animation runs, so its last controls stay in force.

local AIController = require("../src/shared/ai/AIController")
local AIWorld = require("./support/AIWorld")
local CheckCannon = require("../src/shared/race/CheckCannon")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local KartSolver = require("../src/shared/sim/KartSolver")

local function assertTrue(cond: boolean, label: string)
	if not cond then
		error(label)
	end
end

-- Along the first straight (z = 0, +x): start line at x = 24, target line at x = 48; a low arc between them.
local function straightCannon(): CheckCannon.Cannon
	return CheckCannon.build({
		id = 5,
		p1 = { 24, 0, -5 },
		p2 = { 24, 0, 5 },
		target1 = { 48, 0, -5 },
		target2 = { 48, 0, 5 },
		normal = { 0, 1, 0 },
		targetNormal = { 0, 1, 0 },
		curve = {
			channel = "LocXYZ",
			interpolation = "bezier",
			extend = "const",
			speed = 20,
			points = {
				{ 24, 0, 0, 24, 0, 0, 28, 3, 0 },
				{ 36, 4, 0, 32, 4, 0, 40, 4, 0 },
				{ 48, 0, 0, 44, 3, 0, 48, 0, 0 },
			},
		},
	}, false) :: CheckCannon.Cannon
end

return {
	{
		name = "AI controls stay frozen during a cannon flight; nitro, look-back and fire are cleared",
		fn = function()
			local pts = AIWorld.squareTrack()
			local r = AIWorld.racer(pts, 10, 0, math.pi * 0.5, 15)
			for _ = 1, 60 do
				AIWorld.step(r)
			end
			assertTrue(r.ai.heldInput ~= nil, "controls were recorded")
			local held = r.ai.heldInput :: KartSolver.KartInput
			held.nitro = true
			held.lookBack = true
			held.fire = true
			assertTrue(KartSolver.triggerCannon(r.kart, straightCannon()), "flight started")
			local input = AIController.computeInput(r.ai, r.kart, pts, AIWorld.DT, nil, {
				difficulty = "best",
				applySpeedCap = false,
			})
			assertTrue(input.steer == held.steer, "steer unchanged")
			assertTrue(input.accel == held.accel and input.brake == held.brake, "throttle and brake unchanged")
			assertTrue(
				input.nitro == false and input.lookBack == false and input.fire == false,
				"one-shot controls cleared"
			)
			local nodeBefore = r.ai.trackNodeIdx
			for _ = 1, 20 do
				AIController.computeInput(
					r.ai,
					r.kart,
					pts,
					AIWorld.DT,
					nil,
					{ difficulty = "best", applySpeedCap = false }
				)
			end
			assertTrue(r.ai.trackNodeIdx == nodeBefore, "track progress is not updated mid-flight")
		end,
	},
	{
		name = "an AI kart flies a cannon over part of the circuit, lands, keeps racing and is never rescued or flagged stuck",
		fn = function()
			local pts = AIWorld.squareTrack()
			local cannons = { straightCannon() }
			ItemEffectState.setActiveCannons(cannons)
			local r = AIWorld.racer(pts, 6, 0, math.pi * 0.5, 14)
			local flights = 0
			local wasFlying = false
			local landedNode = 0
			local lastFlightTick = 0
			local maxNode = 0
			for tick = 1, 120 * 40 do
				AIWorld.step(r)
				local flying = ItemEffectState.isCannon(r.kart.itemEffect)
				if KartSolver.stepCannons(r.kart, cannons) then
					flights += 1
				end
				if wasFlying and not flying then
					lastFlightTick = tick
				end
				-- Progress is frozen during the flight and resyncs on the first ticks after landing.
				if lastFlightTick > 0 and tick == lastFlightTick + 30 then
					landedNode = r.ai.trackNodeIdx
				end
				wasFlying = flying
				maxNode = math.max(maxNode, r.ai.trackNodeIdx)
				local stuck = AIController.stepStuckWatchdog(r.ai, r.kart, true, KartSolver.isRescuing(r.kart), tick)
				assertTrue(not stuck, "AI flagged stuck at tick " .. tick)
				assertTrue(not r.kart.resetTriggered, "AI kart asked for a rescue at tick " .. tick)
			end
			ItemEffectState.setActiveCannons({})
			assertTrue(flights >= 1, "cannon triggered")
			assertTrue(lastFlightTick > 0, "flight ended")
			-- The first target line is at x = 48 (node 9); the AI must have driven on well past it.
			assertTrue(maxNode >= 20, "AI kept racing after landing: furthest node " .. maxNode)
			assertTrue(landedNode >= 8, "AI progress advanced across the jump: landed on node " .. landedNode)
			assertTrue(not AIWorld.isWrongWay(r), "not driving the wrong way")
		end,
	},
}
