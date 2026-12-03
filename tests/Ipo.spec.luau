--!strict
-- tests/Ipo.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ipo.cpp / three_d_animation.cpp ports: IPO evaluation, extend modes, LocXYZ polyline, object pose per tick.

local Ipo = require("../src/shared/track/Ipo")
local Math3D = require("../src/shared/sim/Math3D")
local ThreeDAnimation = require("../src/shared/track/ThreeDAnimation")

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f +/- %.6f, got %.6f", label, expected, tol, actual))
	end
end

local function scalar(points: { { number } }, interp: string, extend: string?): Ipo.Ipo
	local ipo =
		Ipo.new({ channel = "LocX", interpolation = interp, extend = extend or "const", points = points }, 25, false)
	assert(ipo ~= nil, "ipo built")
	return ipo :: Ipo.Ipo
end

return {
	{
		name = "Blender frame 1 is t = 0 and linear interpolation runs at 25 fps (ipo.cpp:L113)",
		fn = function()
			local ipo = scalar({ { 1, 0 }, { 26, 10 } }, "linear")
			assertNear(ipo.endTime, 1.0, 1e-9, "end time")
			assertNear(Ipo.get(ipo, 0.0), 0, 1e-9, "t=0")
			assertNear(Ipo.get(ipo, 0.5), 5, 1e-9, "t=0.5")
			assertNear(Ipo.get(ipo, 1.0), 10, 1e-9, "t=1")
		end,
	},
	{
		name = "const interpolation holds the segment's first value (ipo.cpp:L318-L319)",
		fn = function()
			local ipo = scalar({ { 1, 0 }, { 13, 4 }, { 26, 9 } }, "const")
			assertNear(Ipo.get(ipo, 0.2), 0, 1e-9, "first segment")
			assertNear(Ipo.get(ipo, 0.6), 4, 1e-9, "second segment")
		end,
	},
	{
		name = "scalar bezier uses only handle values with linearly timed parameter (ipo.cpp:L338-L364)",
		fn = function()
			-- p0 = 0, h2 = 0, h1 = 10, p1 = 10 -> smoothstep-like cubic
			local ipo = scalar({ { 1, 0, 0, 0 }, { 26, 10, 10, 10 } }, "bezier")
			assertNear(Ipo.get(ipo, 0.5), 5, 1e-9, "midpoint")
			assertNear(Ipo.get(ipo, 0.25), 1.5625, 1e-9, "quarter")
			assertNear(Ipo.getScalarDerivative(ipo, 0.5), 15, 1e-9, "slope at midpoint")
		end,
	},
	{
		name = "extend const clamps, extend cyclic wraps (ipo.cpp:L283-L312)",
		fn = function()
			local pts = { { 1, 0 }, { 26, 10 } }
			assertNear(Ipo.get(scalar(pts, "linear", "const"), 1.5), 10, 1e-9, "const past end")
			assertNear(Ipo.get(scalar(pts, "linear", "const"), -3), 0, 1e-9, "const before start")
			assertNear(Ipo.get(scalar(pts, "linear", "cyclic"), 1.5), 5, 1e-9, "cyclic wrap")
		end,
	},
	{
		name = "cyclic wrap is start + fmod(t, span), not fmod(t - start, span) (ipo.cpp:L296, L310)",
		fn = function()
			-- keys at t = 0.2 .. 1.0 (span 0.8); at t = 1.3 upstream gives 0.2 + fmod(1.3, 0.8) = 0.7
			local ipo = scalar({ { 6, 0 }, { 26, 8 } }, "linear", "cyclic")
			assertNear(Ipo.adjustTime(ipo, 1.3), 0.7, 1e-9, "wrapped time")
			assertNear(Ipo.get(ipo, 1.3), 5, 1e-9, "value at wrapped time")
		end,
	},
	{
		name = "unknown channel is rejected; extrap extend falls back to const (ipo.cpp:L47-L58, L74-L84)",
		fn = function()
			assert(Ipo.new({ channel = "Bogus", points = { { 1, 0 } } }, 25, false) == nil, "unknown channel")
			local ipo = scalar({ { 1, 0 }, { 26, 10 } }, "linear", "cyclic_extrapolation")
			assertNear(Ipo.get(ipo, 3.0), 10, 1e-9, "const fallback")
		end,
	},
	{
		name = "LocXYZ bezier is flattened to a polyline timed by speed (ipo.cpp:L147-L214)",
		fn = function()
			local curve: Ipo.CurveSpec = {
				channel = "LocXYZ",
				interpolation = "bezier",
				extend = "const",
				speed = 20,
				points = {
					{ 0, 0, 0, 0, 0, -5, 0, 2.5, 10 },
					{ 0, 10, 40, 0, 7.5, 30, 0, 10, 45 },
				},
			}
			local ipo = Ipo.new(curve, 25, false) :: Ipo.Ipo
			assert(ipo.interpolation == "linear", "bezier replaced by linear")
			assert(#ipo.times > 2, "midpoints were inserted")
			local chord = math.sqrt(10 * 10 + 40 * 40)
			assertNear(ipo.endTime, chord / 20, 1e-9, "duration = length / speed")
			local mid = Ipo.getVec3(ipo, ipo.endTime * 0.5)
			assert(mid.z > 0 and mid.z < 40, "mid point is between the ends")
			local d = Ipo.getDerivative(ipo, 0.3)
			assertNear(d.x, 0, 1e-9, "derivative x")
			assert(d.z > 0, "moves along +z")
		end,
	},
	{
		name = "reverse mode reads LocXYZ backwards with swapped handles (ipo.cpp:L156-L166)",
		fn = function()
			local curve: Ipo.CurveSpec = {
				channel = "LocXYZ",
				interpolation = "linear",
				speed = 10,
				points = { { 0, 0, 0 }, { 0, 0, 10 }, { 5, 0, 10 } },
			}
			local fwd = Ipo.new(curve, 25, false) :: Ipo.Ipo
			local rev = Ipo.new(curve, 25, true) :: Ipo.Ipo
			local s = Ipo.getVec3(rev, 0)
			assertNear(s.x, 5, 1e-9, "reverse starts at last point")
			assertNear(s.z, 10, 1e-9, "reverse start z")
			local e = Ipo.getVec3(rev, rev.endTime)
			assertNear(e.x, 0, 1e-9, "reverse ends at first point")
			assertNear(rev.endTime, fwd.endTime, 1e-9, "same duration")
		end,
	},
	{
		name = "animated object pose is a pure function of the race tick, frozen before GO (three_d_animation.cpp:L86-L92)",
		fn = function()
			local anim = ThreeDAnimation.new(
				{ { channel = "LocX", interpolation = "linear", extend = "cyclic", points = { { 1, 0 }, { 26, 12 } } } },
				25,
				{ x = 0, y = 3, z = -7 },
				{ x = 0, y = 0, z = 0 },
				{ x = 1, y = 1, z = 1 }
			) :: ThreeDAnimation.Animation
			local before = ThreeDAnimation.poseAtTick(anim, -50)
			local atGo = ThreeDAnimation.poseAtTick(anim, 0)
			assertNear(before.pos.x, atGo.pos.x, 1e-12, "frozen before GO")
			local half = ThreeDAnimation.poseAtTick(anim, 60)
			assertNear(half.pos.x, 6, 1e-9, "x after 0.5 s")
			assertNear(half.pos.y, 3, 1e-12, "un-animated channels keep base value")
			assertNear(half.pos.z, -7, 1e-12, "un-animated z")
			local wrapped = ThreeDAnimation.poseAtTick(anim, 180)
			assertNear(wrapped.pos.x, 6, 1e-9, "cyclic after 1.5 s")
		end,
	},
	{
		name = "animated rotation is Ry*Rz*Rx while a static hpr is Rz*Ry*Rx",
		fn = function()
			local anim = ThreeDAnimation.new({
				{ channel = "RotZ", interpolation = "const", points = { { 1, 90 } } },
				{ channel = "RotY", interpolation = "const", points = { { 1, 90 } } },
			}, 25, { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 0 }, { x = 1, y = 1, z = 1 }) :: ThreeDAnimation.Animation
			local animated = Math3D.quatRotateVec(ThreeDAnimation.poseAtTick(anim, 0).rot, { x = 1, y = 0, z = 0 })
			assertNear(animated.x, 0, 1e-9, "animated x")
			assertNear(animated.y, 1, 1e-9, "animated y")
			assertNear(animated.z, 0, 1e-9, "animated z")
			local static = Math3D.quatRotateVec(ThreeDAnimation.quatFromHprDegrees(0, 90, 90), { x = 1, y = 0, z = 0 })
			assertNear(static.x, 0, 1e-9, "static x")
			assertNear(static.y, 0, 1e-9, "static y")
			assertNear(static.z, -1, 1e-9, "static z")
		end,
	},
	{
		name = "object without a known curve channel stays static (animation_base.cpp:L45-L48)",
		fn = function()
			local anim = ThreeDAnimation.new(
				{ { channel = "Nope", points = { { 1, 0 } } } },
				25,
				{ x = 0, y = 0, z = 0 },
				{ x = 0, y = 0, z = 0 },
				{ x = 1, y = 1, z = 1 }
			)
			assert(anim == nil, "no animation built")
		end,
	},
	{
		name = "zero-dt step keyframes return finite values without NaN (mines signal step)",
		fn = function()
			local ipo = scalar({
				{ 1, 11.01, 11.01, 11.01 },
				{ 40.5, 11.01, 11.01, 11.01 },
				{ 40.5, 16.01, 16.01, 16.01 },
				{ 99.5, 16.01, 16.01, 16.01 },
				{ 155, 11.01, 11.01, 11.01 },
			}, "linear", "cyclic")
			local vBefore = Ipo.get(ipo, (30 - 1) / 25)
			local vStep = Ipo.get(ipo, (40.5 - 1) / 25)
			local vAfter = Ipo.get(ipo, (60 - 1) / 25)
			local dStep = Ipo.getScalarDerivative(ipo, (40.5 - 1) / 25)
			assert(vBefore == vBefore and vStep == vStep and vAfter == vAfter and dStep == dStep, "no NaN")
			assertNear(vBefore, 11.01, 1e-6, "before step")
			assertNear(vStep, 16.01, 1e-6, "at step")
			assertNear(vAfter, 16.01, 1e-6, "after step")
			assertNear(dStep, 0, 1e-6, "zero-dt derivative")
		end,
	},
}
