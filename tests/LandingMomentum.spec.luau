--!strict
-- tests/LandingMomentum.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Studio forensics (gran_paradiso_island, AI karts landing from the zipper deck, 2026-12-04): a hard landing whose chassis
-- box overlaps the road by a few mm, with no probe contact found, hit the stuck guard and lost ALL velocity in one tick
-- (12.4 m/s forward + -9.2 m/s down -> 0; also 31 m/s -> 0 on flat road). Bullet applies only a normal contact impulse
-- (Kart::crashed zeroes the terrain impulse, kart.cpp:L2376), so tangential landing speed must survive.

local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")

local DT = FixedStep.FIXED_DT
local INPUT = { accel = 1, brake = false, steer = 0, drift = false }

-- Lowest / highest world-space extent of the oriented chassis box along an axis.
local function boxExtent(rot: Math3D.Quat, half: Math3D.Vec3, axis: "y" | "z"): number
	local right, up, fwd = Math3D.quatBasis(rot)
	return math.abs(right[axis]) * half.x + math.abs(up[axis]) * half.y + math.abs(fwd[axis]) * half.z
end

-- Ground plane (raycast + exact overlap test, deliberately no `sweepChassis`: the live failure found no probe contact).
local function makeWorld(groundY: number, wallZ: number?, withOverlap: boolean): KartSolver.WorldQuery
	local world: any = {
		raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): KartSolver.RayHit?
			if dir.y < -0.5 and origin.y >= groundY then
				local t = (origin.y - groundY) / -dir.y
				if t <= length then
					return {
						distance = t,
						point = { x = origin.x + dir.x * t, y = groundY, z = origin.z + dir.z * t },
						normal = { x = 0, y = 1, z = 0 },
						materialName = "road.jpg",
					}
				end
			end
			return nil
		end,
	}
	if withOverlap then
		world.checkChassisOverlap = function(center: Math3D.Vec3, rot: Math3D.Quat, half: Math3D.Vec3): boolean
			if center.y - boxExtent(rot, half, "y") < groundY - 1e-4 then
				return true
			end
			return wallZ ~= nil and center.z + boxExtent(rot, half, "z") > wallZ
		end
	end
	return world :: KartSolver.WorldQuery
end

local function makeKart(vx: number, vy: number, vz: number, y: number): KartSolver.KartState
	local profile = KartTuning.buildProfileForKart("tux", "best")
	local kart = KartSolver.createState(profile, { x = 0, y = y, z = 0 }, 0)
	kart.race.phase = "RACE_PHASE"
	kart.linVel = { x = vx, y = vy, z = vz }
	kart.speed = vz
	return kart
end

local function horizontalSpeed(kart: KartSolver.KartState): number
	return math.sqrt(kart.linVel.x ^ 2 + kart.linVel.z ^ 2)
end

-- Drops a kart onto the ground and returns (pre-landing horizontal speed, horizontal speed 0.5 s after touchdown,
-- largest single-tick horizontal speed loss).
local function land(world: KartSolver.WorldQuery, vz: number, vy: number): (number, number, number)
	local kart = makeKart(0, vy, vz, 2.0)
	local pre = horizontalSpeed(kart)
	local touched: number? = nil
	local maxLoss = 0.0
	local after = pre
	for tick = 1, 120 * 3 do
		local before = horizontalSpeed(kart)
		KartSolver.step(kart, INPUT, world, DT)
		maxLoss = math.max(maxLoss, before - horizontalSpeed(kart))
		if touched == nil and KartSolver.countGroundedWheels(kart) > 0 then
			touched = tick
		end
		if touched ~= nil and tick == touched + 60 then
			after = horizontalSpeed(kart)
		end
	end
	assert(touched ~= nil, "the kart landed")
	return pre, after, maxLoss
end

return {
	{
		name = "hard landing (vy -30, 18 m/s forward) keeps its horizontal speed with the exact-overlap guard active",
		fn = function()
			local pre, after, maxLoss = land(makeWorld(0.0, nil, true), 18.0, -30.0)
			local _, baseline = land(makeWorld(0.0, nil, false), 18.0, -30.0)
			assert(after > 0.85 * baseline, string.format("kept %.2f of %.2f m/s (no-guard baseline)", after, baseline))
			assert(after > 0.85 * pre, string.format("landing speed %.2f vs %.2f before", after, pre))
			assert(maxLoss < 8.0, string.format("no single-tick stop (largest loss %.2f m/s)", maxLoss))
		end,
	},
	{
		name = "nose-down landing (vy -26, 12 m/s forward) is not treated as a frontal crash",
		fn = function()
			local world = makeWorld(0.0, nil, true)
			local kart = makeKart(0, -26.0, 12.0, 2.0)
			kart.rot =
				Math3D.quatNormalize(Math3D.quatMul(kart.rot, Math3D.quatFromAxisAngle({ x = 1, y = 0, z = 0 }, 0.12)))
			local maxLoss = 0.0
			for _ = 1, 120 * 2 do
				local before = horizontalSpeed(kart)
				KartSolver.step(kart, INPUT, world, DT)
				maxLoss = math.max(maxLoss, before - horizontalSpeed(kart))
			end
			assert(maxLoss < 8.0, string.format("no single-tick stop (largest loss %.2f m/s)", maxLoss))
			assert(horizontalSpeed(kart) > 10.2, "still moving at 85% of its speed: " .. horizontalSpeed(kart))
		end,
	},
	{
		name = "a real head-on wall crash still stops the kart (lifting cannot clear a wall overlap)",
		fn = function()
			local world = makeWorld(0.0, 12.0, true)
			local kart = makeKart(0, 0, 25.0, 0.4)
			for _ = 1, 120 * 2 do
				KartSolver.step(kart, INPUT, world, DT)
			end
			assert(horizontalSpeed(kart) < 6.0, "crashed into the wall: " .. horizontalSpeed(kart))
			assert(kart.pos.z < 12.0, "never ended inside the wall: " .. kart.pos.z)
		end,
	},
}
