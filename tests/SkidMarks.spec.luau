--!strict
-- tests/SkidMarks.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local Math3D = require("../src/shared/sim/Math3D")
local SkidMarkMath = require("../src/shared/kart/SkidMarkMath")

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
}
