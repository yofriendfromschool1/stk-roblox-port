--!strict
-- tests/CorrectionSpring.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Local kart correction smoothing and STK skid-visual smoothing (src/karts/skidding.cpp:L123-L139).

local CorrectionSpring = require("../src/shared/net/CorrectionSpring")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SkidVisualSmoothing = require("../src/shared/net/SkidVisualSmoothing")

type Vec3 = Math3D.Vec3

local IDENTITY = Math3D.quatIdentity()
local ZERO: Vec3 = { x = 0, y = 0, z = 0 }

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f, got %.6f (tol %g)", label, expected, actual, tol), 2)
	end
end

local function along(x: number): Vec3
	return { x = x, y = 0, z = 0 }
end

local tests = {
	{
		name = "a correction leaves both drawn position and drawn velocity continuous",
		fn = function()
			local spring = CorrectionSpring.new()
			-- Old prediction: at x = 10 doing 25 m/s. New prediction: x = 11.2 doing 22 m/s.
			CorrectionSpring.recordCorrection(spring, along(10), IDENTITY, along(11.2), IDENTITY, along(25), along(22))
			local drawn = CorrectionSpring.apply(spring, along(11.2), IDENTITY)
			assertNear(drawn.x, 10, 1e-9, "position")
			local dt = 1e-5
			CorrectionSpring.step(spring, dt)
			local nextDrawn = CorrectionSpring.apply(spring, along(11.2 + 22 * dt), IDENTITY)
			assertNear((nextDrawn.x - drawn.x) / dt, 25, 0.01, "velocity")
		end,
	},
	{
		name = "a position error decays monotonically to zero without overshoot",
		fn = function()
			local spring = CorrectionSpring.new()
			CorrectionSpring.recordCorrection(spring, along(1.5), IDENTITY, ZERO, IDENTITY, ZERO, ZERO)
			local previous = 1.5
			local peakSpeed = 0.0
			for _ = 1, 540 do
				CorrectionSpring.step(spring, 1 / 540)
				local current = spring.errPos.x
				assert(current >= 0 and current <= previous, "error must shrink without crossing zero")
				peakSpeed = math.max(peakSpeed, (previous - current) * 540)
				previous = current
			end
			assert(previous < 1e-4, "error not gone after 1 s")
			assert(peakSpeed < 1.5 * CorrectionSpring.DEFAULT_OMEGA / math.exp(1) + 0.05, "peak correction speed")
		end,
	},
	{
		name = "one 60 FPS step equals nine 540 FPS steps",
		fn = function()
			local function build()
				local spring = CorrectionSpring.new()
				local rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, 0.2)
				CorrectionSpring.recordCorrection(spring, along(0.8), rot, ZERO, IDENTITY, along(3), ZERO)
				return spring
			end
			local slow, fast = build(), build()
			CorrectionSpring.step(slow, 1 / 60)
			for _ = 1, 9 do
				CorrectionSpring.step(fast, 1 / 540)
			end
			assertNear(slow.errPos.x, fast.errPos.x, 1e-12, "position")
			assertNear(slow.errVel.x, fast.errVel.x, 1e-10, "velocity")
			assertNear(slow.errRot.y, fast.errRot.y, 1e-12, "rotation")
		end,
	},
	{
		name = "velocity carry is capped and a large desync snaps",
		fn = function()
			local spring = CorrectionSpring.new()
			CorrectionSpring.recordCorrection(spring, along(0.1), IDENTITY, ZERO, IDENTITY, along(30), ZERO)
			assertNear(spring.errVel.x, CorrectionSpring.DEFAULT_MAX_VELOCITY_CARRY, 1e-9, "carry cap")
			local snapped =
				CorrectionSpring.recordCorrection(spring, along(20), IDENTITY, ZERO, IDENTITY, along(25), along(25))
			assert(snapped, "beyond the threshold must snap")
			assert(spring.errPos.x == 0 and spring.errVel.x == 0 and spring.errRot.y == 0, "snap clears state")
		end,
	},
	{
		name = "rotation error takes the short way round a quaternion sign flip",
		fn = function()
			local spring = CorrectionSpring.new()
			local q = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, 0.1)
			local flipped = { w = -q.w, x = -q.x, y = -q.y, z = -q.z }
			CorrectionSpring.recordCorrection(spring, ZERO, flipped, ZERO, IDENTITY, ZERO, ZERO)
			assertNear(spring.errRot.y, 0.1, 1e-9, "rotation vector")
			local _, rot = CorrectionSpring.apply(spring, ZERO, IDENTITY)
			assertNear(math.abs(rot.y), math.sin(0.05), 1e-9, "drawn rotation")
		end,
	},
	{
		name = "skid visual snaps below 0.1 rad and blends over time-full-steer above it",
		fn = function()
			local steer = KartTuning.turn.timeFullSteer
			local skid = SkidVisualSmoothing.new()
			SkidVisualSmoothing.prepare(skid, 0.40)
			SkidVisualSmoothing.check(skid, 0.31, steer)
			assertNear(SkidVisualSmoothing.get(skid, 0.31), 0.31, 1e-12, "small change snaps")

			SkidVisualSmoothing.prepare(skid, 0.0)
			SkidVisualSmoothing.check(skid, 0.3, steer) -- time-full-steer(0.3) = 0.17 s
			assertNear(SkidVisualSmoothing.get(skid, 0.3), 0.0, 1e-12, "starts at the old value")
			SkidVisualSmoothing.advance(skid, 0.085)
			assertNear(SkidVisualSmoothing.get(skid, 0.3), 0.15, 1e-9, "halfway")
			SkidVisualSmoothing.prepare(skid, 0.3)
			assertNear(skid.previous, 0.15, 1e-9, "a second correction starts from the drawn value")
			SkidVisualSmoothing.advance(skid, 0.2)
			assertNear(SkidVisualSmoothing.get(skid, 0.3), 0.3, 1e-12, "finished")
		end,
	},
}

return tests
