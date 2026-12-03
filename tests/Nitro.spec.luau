--!strict
-- tests/Nitro.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Nitro only starts and continues while accelerating (player_controller.cpp:L183-L214); once started the
-- minimum burn runs out regardless of the controls (kart.cpp:L2244-L2302).

local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local Nitro = require("../src/shared/kart/Nitro")
local World = require("./support/ContactWorld")

local tests = {}

local function newBurn(energy: number)
	local profile = KartTuning.buildProfile("medium", "best")
	local state = Nitro.new(profile.nitro.max)
	Nitro.collect(state, energy)
	return profile, state, MaxSpeed.new(profile.maxSpeed)
end

table.insert(tests, {
	name = "isControlEngaged follows player_controller: throttle required, brake alone blocks",
	fn = function()
		assert(Nitro.isControlEngaged(true, 1.0, false), "held + accel engages")
		assert(Nitro.isControlEngaged(true, 0.5, false), "analogue accel engages")
		assert(not Nitro.isControlEngaged(true, 0.0, false), "no throttle blocks")
		assert(not Nitro.isControlEngaged(true, 0.0, true), "brake without throttle blocks")
		assert(not Nitro.isControlEngaged(false, 1.0, false), "released button blocks")
		assert(Nitro.isControlEngaged(true, 1.0, true), "accel wins over brake, as in the solver")
	end,
})

table.insert(tests, {
	name = "Nitro.update without an engaged control never activates or drains",
	fn = function()
		local profile, state, ms = newBurn(10.0)
		for _ = 1, 240 do
			local active = Nitro.update(state, profile.nitro, ms, 1, false, true)
			assert(not active and not state.active, "no activation without control")
		end
		assert(state.energy == 10.0, "energy untouched")
		assert(state.minNitroTicks == 0, "no burn committed")
		assert(MaxSpeed.getSpeedIncreaseTicksLeft(ms, "NITRO") <= 0, "no NITRO speed increase")
	end,
})

table.insert(tests, {
	name = "engaged control burns, drains and boosts; burn finishes after release",
	fn = function()
		local profile, state, ms = newBurn(10.0)
		assert(Nitro.update(state, profile.nitro, ms, 1, true, true), "tick 1 activates")
		assert(state.active, "state.active set")
		assert(math.abs(state.energy - (10.0 - profile.nitro.consumptionPerTick)) < 1e-9, "one tick drained")
		assert(MaxSpeed.getSpeedIncreaseTicksLeft(ms, "NITRO") > 0, "NITRO speed increase applied")
		-- throttle released: the committed minimum burn keeps going (kart.cpp:L2255-L2265)
		for tick = 2, profile.nitro.minConsumptionTicks - 1 do
			assert(Nitro.update(state, profile.nitro, ms, 1, false, true), "burn continues at tick " .. tick)
		end
		assert(not Nitro.update(state, profile.nitro, ms, 1, false, true), "stops after the minimum burn")
		assert(not state.active, "inactive after the burn")
	end,
})

local function step(state: KartSolver.KartState, accel: number, brake: boolean, nitro: boolean)
	KartSolver.step(state, World.input(accel, brake, nitro), World.query, FixedStep.FIXED_DT)
end

table.insert(tests, {
	name = "solver: nitro held stationary without throttle does nothing",
	fn = function()
		local kart = World.makeKart(0, 0, 0, 0.0)
		KartSolver.addNitro(kart, 10.0)
		for _ = 1, 240 do
			step(kart, 0.0, false, true)
		end
		assert(not kart.nitro.active, "no nitro while stationary without throttle")
		assert(kart.nitro.energy == 10.0, "energy unchanged")
		assert(not KartSolver.getTelemetry(kart).nitroActive, "telemetry inactive")
	end,
})

table.insert(tests, {
	name = "solver: nitro held while braking or reversing does nothing",
	fn = function()
		local kart = World.makeKart(0, 0, 0, 0.0)
		KartSolver.addNitro(kart, 10.0)
		for tick = 1, 360 do
			step(kart, 0.0, true, true)
			assert(not kart.nitro.active, "no nitro while braking, tick " .. tick)
		end
		assert(kart.speed < -1.0, "kart is reversing: " .. tostring(kart.speed))
		assert(kart.nitro.energy == 10.0, "energy unchanged while braking/reversing")
	end,
})

table.insert(tests, {
	name = "solver: nitro with throttle activates, drains and beats the plain-throttle speed",
	fn = function()
		local boosted = World.makeKart(0, 0, 0, 0.0)
		local plain = World.makeKart(0, 0, 0, 0.0)
		KartSolver.addNitro(boosted, 10.0)
		local sawActive = false
		for _ = 1, 240 do
			step(boosted, 1.0, false, true)
			step(plain, 1.0, false, false)
			sawActive = sawActive or boosted.nitro.active
		end
		assert(sawActive, "nitro activated while accelerating")
		assert(boosted.nitro.energy < 10.0, "energy drained")
		assert(boosted.speed > plain.speed + 1.0, "nitro faster than plain throttle")
	end,
})

table.insert(tests, {
	name = "solver: net state round trip keeps the nitro burn identical",
	fn = function()
		local a = World.makeKart(0, 0, 0, 0.0)
		KartSolver.addNitro(a, 10.0)
		for _ = 1, 30 do
			step(a, 1.0, false, true)
		end
		local snap = KartSolver.captureNetState(a)
		local b = World.makeKart(0, 0, 0, 0.0)
		KartSolver.applyNetState(b, snap)
		for _ = 1, 60 do
			step(a, 1.0, false, true)
			step(b, 1.0, false, true)
		end
		assert(math.abs(a.nitro.energy - b.nitro.energy) < 1e-9, "energy matches after round trip")
		assert(a.nitro.minNitroTicks == b.nitro.minNitroTicks, "minNitroTicks matches")
		assert(a.nitro.active == b.nitro.active, "active matches")
	end,
})

table.insert(tests, {
	name = "solver: holding nitro reaches baseMaxSpeed + nitroMaxSpeedIncrease and sustains it without sagging",
	fn = function()
		local kart = World.makeKart(0, 0, 0, 0.0)
		local targetSpeed = kart.profile.maxSpeed + kart.profile.nitro.maxSpeedIncrease
		KartSolver.addNitro(kart, 20.0)
		-- Reach base maxSpeed first
		for _ = 1, 120 * 6 do
			step(kart, 1.0, false, false)
		end
		assert(math.abs(kart.speed - kart.profile.maxSpeed) < 0.05, "reached base maxSpeed: " .. kart.speed)
		-- Hold nitro for 5 seconds: climb to targetSpeed and sustain without sagging
		for tick = 1, 120 * 5 do
			step(kart, 1.0, false, true)
			assert(kart.nitro.active, "nitro remains active at tick " .. tick)
			if tick >= 120 * 2 then
				assert(
					math.abs(kart.speed - targetSpeed) < 0.05,
					string.format("sustains full boosted cap %.2f at tick %d (got %.2f)", targetSpeed, tick, kart.speed)
				)
			end
		end
		-- Release nitro: fade-out begins only after release
		local speedAtRelease = kart.speed
		step(kart, 1.0, false, false)
		assert(speedAtRelease >= targetSpeed - 0.05, "still at boosted cap on release")
	end,
})

return tests
