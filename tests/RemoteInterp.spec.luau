--!strict
-- tests/RemoteInterp.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local RemoteInterp = require("../src/shared/net/RemoteInterp")

local function assertNear(actual: number, expected: number, eps: number, label: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f +/- %.6f, got %.6f", label, expected, eps, actual))
	end
end

local tests = {}

table.insert(tests, {
	name = "interpolation is exact at bracket endpoints and monotonic between them",
	fn = function()
		local buf = RemoteInterp.createBuffer(16)
		RemoteInterp.push(buf, {
			serverTime = 10.0,
			pos = { x = 0, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10.0,
			steer = -0.5,
		})
		RemoteInterp.push(buf, {
			serverTime = 10.1,
			pos = { x = 10, y = 0, z = 20 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 20.0,
			steer = 0.5,
		})

		local s0 = RemoteInterp.sample(buf, 10.0) :: RemoteInterp.SampledPose
		assertNear(s0.pos.x, 0.0, 1e-6, "t0 x")
		assertNear(s0.speed, 10.0, 1e-6, "t0 speed")

		local sMid = RemoteInterp.sample(buf, 10.05) :: RemoteInterp.SampledPose
		assertNear(sMid.pos.x, 5.0, 1e-6, "mid x")
		assertNear(sMid.pos.z, 10.0, 1e-6, "mid z")
		assertNear(sMid.speed, 15.0, 1e-6, "mid speed")
		assertNear(sMid.steer, 0.0, 1e-6, "mid steer")

		local s1 = RemoteInterp.sample(buf, 10.1) :: RemoteInterp.SampledPose
		assertNear(s1.pos.x, 10.0, 1e-6, "t1 x")
		assertNear(s1.pos.z, 20.0, 1e-6, "t1 z")
	end,
})

table.insert(tests, {
	name = "out-of-order insert sorts cleanly, stale snapshots drop, extrapolation caps at 60ms",
	fn = function()
		local buf1 = RemoteInterp.createBuffer(3)
		RemoteInterp.push(buf1, {
			serverTime = 2.0,
			pos = { x = 20, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10,
			steer = 0,
		})
		RemoteInterp.push(buf1, {
			serverTime = 1.0,
			pos = { x = 10, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10,
			steer = 0,
		})
		RemoteInterp.push(buf1, {
			serverTime = 3.0,
			pos = { x = 30, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10,
			steer = 0,
		})

		-- Stale snapshot older than oldest retained (1.0) when buffer is full
		local accepted = RemoteInterp.push(buf1, {
			serverTime = 0.5,
			pos = { x = 999, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10,
			steer = 0,
		})
		if accepted then
			error("expected stale snapshot to be dropped")
		end

		-- Extrapolation at +0.04s and capped at +0.06s (vs +0.50s)
		local e04 = RemoteInterp.sample(buf1, 3.04) :: RemoteInterp.SampledPose
		assertNear(e04.pos.x, 30.4, 1e-5, "extrap 40ms")

		local e06 = RemoteInterp.sample(buf1, 3.06) :: RemoteInterp.SampledPose
		assertNear(e06.pos.x, 30.6, 1e-5, "extrap 60ms cap")

		local e50 = RemoteInterp.sample(buf1, 3.50) :: RemoteInterp.SampledPose
		assertNear(e50.pos.x, 30.6, 1e-5, "extrap holds at 60ms")

		-- Identical output for identical buffers
		local buf2 = RemoteInterp.createBuffer(3)
		RemoteInterp.push(buf2, {
			serverTime = 1.0,
			pos = { x = 10, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10,
			steer = 0,
		})
		RemoteInterp.push(buf2, {
			serverTime = 2.0,
			pos = { x = 20, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10,
			steer = 0,
		})
		RemoteInterp.push(buf2, {
			serverTime = 3.0,
			pos = { x = 30, y = 0, z = 0 },
			rot = { w = 1, x = 0, y = 0, z = 0 },
			speed = 10,
			steer = 0,
		})
		local a = RemoteInterp.sample(buf1, 2.35) :: RemoteInterp.SampledPose
		local b = RemoteInterp.sample(buf2, 2.35) :: RemoteInterp.SampledPose
		assertNear(a.pos.x, b.pos.x, 1e-6, "identical buffers produce identical output")
	end,
})

local function sample(t: number, x: number, vx: number)
	return {
		serverTime = t,
		pos = { x = x, y = 0, z = 0 },
		rot = { w = 1, x = 0, y = 0, z = 0 },
		vel = { x = vx, y = 0, z = 0 },
		speed = vx,
		steer = 0,
	}
end

table.insert(tests, {
	name = "replicated velocity makes the curve follow acceleration between snapshots",
	fn = function()
		-- x(t) = 15 t^2: a Hermite segment reproduces a parabola exactly, a lerp does not
		local buf = RemoteInterp.createBuffer(4)
		RemoteInterp.push(buf, sample(0.0, 0.0, 0.0))
		RemoteInterp.push(buf, sample(0.2, 0.6, 6.0))
		local mid = RemoteInterp.sample(buf, 0.1) :: RemoteInterp.SampledPose
		assertNear(mid.pos.x, 0.15, 1e-9, "parabola midpoint")
	end,
})

table.insert(tests, {
	name = "a teleport holds the old pose instead of sliding across the map",
	fn = function()
		local buf = RemoteInterp.createBuffer(4)
		RemoteInterp.push(buf, sample(1.0, 0.0, 10.0))
		RemoteInterp.push(buf, sample(1.0 + 1 / 30, 80.0, 0.0))
		local mid = RemoteInterp.sample(buf, 1.0 + 1 / 60) :: RemoteInterp.SampledPose
		assertNear(mid.pos.x, 0.0, 1e-9, "held")
	end,
})

return tests
