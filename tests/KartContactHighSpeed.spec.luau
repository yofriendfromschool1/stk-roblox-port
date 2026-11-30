--!strict
-- tests/KartContactHighSpeed.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Full throttle + nitro held into a stationary or oncoming kart for 240 ticks at medium, max and boost speed.

local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local Math3D = require("../src/shared/sim/Math3D")
local Units = require("../src/shared/Units")
local World = require("./support/ContactWorld")

local TICKS = 240
local MAX_OVERLAP_METERS = Units.studsToMeters(0.05)
local SPEEDS = { 15.0, 25.0, 35.0 }

local tests = {}

-- Keeps the rammer able to reach and hold `target` m/s, the way chained zippers would.
local function holdBoost(state: KartSolver.KartState, target: number)
	local add = math.max(0.0, target - state.profile.maxSpeed)
	MaxSpeed.increaseMaxSpeed(state.maxSpeedState, "ZIPPER", add, KartTuning.zipper.force, TICKS, 0)
end

local function runScenario(speed: number, oncoming: boolean)
	local label = string.format("%s at %d m/s", if oncoming then "oncoming" else "stationary", speed)
	local dt = FixedStep.FIXED_DT
	local gap = 4.0
	local player = World.makeKart(0, 0, 0, speed)
	local other = World.makeKart(0, gap, if oncoming then math.pi else 0, if oncoming then speed else 0.0)
	KartSolver.addNitro(player, player.nitro.maxEnergy)
	local participants = { { id = 1, state = player }, { id = -102, state = other } }

	local contactTicks = 0
	local speedBeforeContact = 0.0
	for tick = 1, TICKS do
		holdBoost(player, speed)
		KartSolver.step(player, World.input(1.0, false, true), World.query, dt)
		if oncoming then
			holdBoost(other, speed)
			KartSolver.step(other, World.input(1.0, false, false), World.query, dt)
		else
			KartSolver.step(other, World.input(0.0, false, false), World.query, dt)
		end
		if contactTicks == 0 then
			speedBeforeContact = math.max(speedBeforeContact, player.speed)
		end
		local count, hitPairs, residual = KartSolver.resolveKartKartPenetration(participants)
		KartSolver.applyKartKartEffects(hitPairs, { numKarts = 2, applyAttachments = true })

		if count > 0 then
			contactTicks += 1
			-- Closing velocity along the contact normal is cancelled, and speed follows linVel
			local pair = hitPairs[1]
			local first = pair.aState
			local second = pair.bState
			local vn = (second.linVel.x - first.linVel.x) * pair.nx + (second.linVel.z - first.linVel.z) * pair.nz
			assert(vn >= -1e-3, string.format("%s tick %d still closing at %.4f m/s", label, tick, -vn))
			for _, s in { first, second } do
				local _, _, fwd = Math3D.quatBasis(s.rot)
				local expected = Math3D.dot(s.linVel, fwd)
				if math.abs(expected) < KartTuning.physics.SPEED_DEADBAND then
					expected = 0.0
				end
				assert(
					math.abs(s.speed - expected) < 1e-9,
					string.format("%s tick %d speed %.4f out of sync with linVel %.4f", label, tick, s.speed, expected)
				)
			end
		end

		assert(residual < MAX_OVERLAP_METERS, string.format("%s tick %d overlap %.4f m", label, tick, residual))
		local along = other.pos.z - player.pos.z
		assert(
			along > 0.0,
			string.format(
				"%s tick %d passed through: along %.3f m, sideways %.3f m",
				label,
				tick,
				along,
				math.abs(other.pos.x - player.pos.x)
			)
		)
	end
	assert(contactTicks > 0, label .. " never made contact")
	assert(
		speedBeforeContact >= 0.9 * speed,
		string.format("%s only reached %.1f m/s before contact", label, speedBeforeContact)
	)
end

for _, speed in SPEEDS do
	for _, oncoming in { false, true } do
		local kind = if oncoming then "oncoming" else "stationary AI"
		table.insert(tests, {
			name = string.format("no pass-through: full throttle + nitro into %s kart at %d m/s", kind, speed),
			fn = function()
				runScenario(speed, oncoming)
			end,
		})
	end
end

table.insert(tests, {
	name = "penetration is resolved while a running side impulse suppresses new effects",
	fn = function()
		local player = World.makeKart(0, 0, 0, 25.0)
		local other = World.makeKart(0, 1.0, 0, 0.0)
		local running = { x = 0.0, y = 0.0, z = 0.0 }
		for _, s in { player, other } do
			s.timedImpulseTicks = 12
			s.timedImpulsePerSec = running
		end
		local participants = { { id = 1, state = player }, { id = -102, state = other } }
		local count, hitPairs, residual = KartSolver.resolveKartKartPenetration(participants)
		assert(count == 1, "overlapping pair was not detected")
		assert(residual < MAX_OVERLAP_METERS, string.format("overlap %.4f m left behind", residual))
		assert(player.linVel.z <= other.linVel.z + 1e-6, "closing velocity survived")
		KartSolver.applyKartKartEffects(hitPairs, { numKarts = 2, applyAttachments = true })
		assert(player.timedImpulsePerSec == running, "a running impulse must not be replaced")
	end,
})

return tests
