--!strict
-- tests/KartGfx.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local KartBoundsData = require("../src/shared/kart/KartBoundsData")
local KartGfxConfig = require("../src/shared/kart/KartGfxConfig")
local KartGfxMath = require("../src/shared/kart/KartGfxMath")

local DT = 1 / 60

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local function assertVec(v: { x: number, y: number, z: number }, x: number, y: number, z: number, msg: string)
	assertNear(v.x, x, 1e-6, msg .. " x")
	assertNear(v.y, y, 1e-6, msg .. " y")
	assertNear(v.z, z, 1e-6, msg .. " z")
end

-- Holds one skid state for `seconds` and returns the last output.
local function hold(latch: KartGfxMath.SkidLatch, state: string, tier: number, seconds: number): KartGfxMath.SkidGfx
	local out = KartGfxMath.skidGfxStep(latch, state, tier, DT)
	for _ = 2, math.max(1, math.floor(seconds / DT + 0.5)) do
		out = KartGfxMath.skidGfxStep(latch, state, tier, DT)
	end
	return out
end

local function runDrift(side: string): { string }
	local latch = KartGfxMath.newSkidLatch()
	local trace: { string } = {}
	local script = {
		{ "SKID_ACCUMULATE_" .. side, 0, 1.0 },
		{ "SKID_ACCUMULATE_" .. side, 1, 2.0 },
		{ "SKID_ACCUMULATE_" .. side, 2, 0.5 },
		{ "SKID_SHOW_GFX_" .. side, 2, DT }, -- release tick still carries the tier
		{ "SKID_SHOW_GFX_" .. side, 0, 0.7 },
		{ "SKID_NONE", 0, 0.5 },
	}
	for _, step in script do
		for _ = 1, math.max(1, math.floor((step[3] :: number) / DT + 0.5)) do
			local out = KartGfxMath.skidGfxStep(latch, step[1] :: string, step[2] :: number, DT)
			table.insert(trace, string.format("%s:%d:%d", tostring(out.emitting), out.level, out.lightLevel))
		end
	end
	return trace
end

return {
	{
		name = "skid GFX: no level-0 sparks during the 0.4 s graphical jump",
		fn = function()
			local latch = KartGfxMath.newSkidLatch()
			local early = hold(latch, "SKID_ACCUMULATE_LEFT", 0, 0.35)
			assert(early.jumping and not early.emitting, "suppressed while jumping")
			local after = hold(latch, "SKID_ACCUMULATE_LEFT", 0, 0.15)
			assert(not after.jumping and after.emitting and after.level == 0 and after.lightLevel == 0, "skid0 sparks")
		end,
	},
	{
		name = "skid GFX: levels 0 -> 1 -> 2, released level holds for exactly 1 s, then off",
		fn = function()
			local latch = KartGfxMath.newSkidLatch()
			hold(latch, "SKID_ACCUMULATE_RIGHT", 0, 1.0)
			local one = hold(latch, "SKID_ACCUMULATE_RIGHT", 1, 1.0)
			assert(one.emitting and one.level == 1 and one.lightLevel == 1, "yellow level")
			local two = hold(latch, "SKID_ACCUMULATE_RIGHT", 2, 1.0)
			assert(two.emitting and two.level == 2 and two.lightLevel == 2, "red level")

			-- The sim zeroes the tier one tick after release
			local tail = hold(latch, "SKID_SHOW_GFX_RIGHT", 0, 0.7)
			assert(tail.emitting and tail.level == 2 and tail.lightLevel == 2, "tail during SHOW_GFX")
			local late = hold(latch, "SKID_NONE", 0, 0.28)
			assert(late.emitting and late.level == 2, "tail outlives SHOW_GFX")
			local done = hold(latch, "SKID_NONE", 0, 0.1)
			assert(not done.emitting and done.lightLevel == 0, "tail ends after 1 s")
		end,
	},
	{
		name = "skid GFX: release without a bonus, skid break and reset leave no tail",
		fn = function()
			local latch = KartGfxMath.newSkidLatch()
			hold(latch, "SKID_ACCUMULATE_LEFT", 0, 0.8)
			local noBonus = hold(latch, "SKID_SHOW_GFX_LEFT", 0, DT)
			assert(not noBonus.emitting and noBonus.lightLevel == 0, "no bonus, particles stop at once")

			latch = KartGfxMath.newSkidLatch()
			hold(latch, "SKID_ACCUMULATE_LEFT", 1, 1.2)
			assert(not hold(latch, "SKID_BREAK", 0, DT).emitting, "skid break")

			latch = KartGfxMath.newSkidLatch()
			hold(latch, "SKID_ACCUMULATE_LEFT", 2, 3.2)
			assert(not hold(latch, "SKID_NONE", 0, DT).emitting, "reset straight to NONE")
		end,
	},
	{
		name = "skid GFX: left and right drifts are identical",
		fn = function()
			local left, right = runDrift("LEFT"), runDrift("RIGHT")
			assert(#left == #right and #left > 100, "same length")
			for i = 1, #left do
				assert(left[i] == right[i], "frame " .. i .. " differs: " .. left[i] .. " vs " .. right[i])
			end
		end,
	},
	{
		name = "skid kinds follow skid0/1/2.xml rates and textures",
		fn = function()
			assert(KartGfxMath.skidKindName(0) == "skid0" and KartGfxMath.skidKindName(1) == "skid1", "names")
			assert(KartGfxMath.skidKindName(2) == "skid2", "level 2")
			assert(KartGfxConfig.kinds.skid0.rateMin == 200, "skid0 rate")
			assert(KartGfxConfig.kinds.skid1.rateMin == 2000, "skid1 rate")
			assert(KartGfxConfig.kinds.skid2.rateMin == 2500, "skid2 rate")
			assert(KartGfxConfig.kinds.skid1.texture == "skid-particle1.png", "yellow star")
			assert(KartGfxConfig.kinds.skid2.texture == "skid-particle2.png", "red star")
		end,
	},
	{
		name = "nitro rates scale with speed fraction and stop at rest",
		fn = function()
			local flame, smoke = KartGfxMath.nitroRates(true, 12.5, 25)
			assertNear(flame, 700, 1e-9, "flame at half speed")
			assertNear(smoke, 650, 1e-9, "smoke at half speed")
			flame, smoke = KartGfxMath.nitroRates(true, -40, 25)
			assertNear(flame, 800, 1e-9, "frac clamps at 1, sign ignored")
			assertNear(smoke, 800, 1e-9, "smoke max")
			flame, smoke = KartGfxMath.nitroRates(true, 0, 25)
			assert(flame == 0 and smoke == 0, "nothing at rest")
			flame, smoke = KartGfxMath.nitroRates(false, 25, 25)
			assert(flame == 0 and smoke == 0, "nothing without nitro")
		end,
	},
	{
		name = "zipper fire decays 800/s from 800 and holds 9/s while slipstream is ready",
		fn = function()
			local rate = KartGfxMath.zipperRate(0, DT, true, false)
			assertNear(rate, 800, 1e-9, "triggered")
			for _ = 1, 30 do
				rate = KartGfxMath.zipperRate(rate, DT, false, false)
			end
			assertNear(rate, 400, 1e-6, "half after 0.5 s")
			for _ = 1, 40 do
				rate = KartGfxMath.zipperRate(rate, DT, false, false)
			end
			assertNear(rate, 0, 1e-9, "gone after 1 s")
			assertNear(KartGfxMath.zipperRate(0, DT, false, true), 9, 1e-9, "slipstream ready floor")
		end,
	},
	{
		name = "particle effects follow STK importance gating",
		fn = function()
			for _, kind in { "skid0", "skid1", "skid2", "nitro", "nitroSmoke", "zipper", "exhaust" } do
				for _, isAI in { false, true } do
					assert(not KartGfxMath.isEffectEnabled(kind, 0, isAI), kind .. " off at 0")
					assert(KartGfxMath.isEffectEnabled(kind, 2, isAI), kind .. " on at 2")
				end
				assert(not KartGfxMath.isEffectEnabled(kind, 1, true), kind .. " AI at 1")
				local important = kind ~= "nitroSmoke" and kind ~= "exhaust"
				assert(KartGfxMath.isEffectEnabled(kind, 1, false) == important, kind .. " player at 1")
			end
		end,
	},
	{
		name = "exhaust idles at full rate and yields to nitro, zipper and charged drift",
		fn = function()
			local idle = KartGfxConfig.kinds.exhaust.rateMax
			assert(KartGfxMath.exhaustRate(0, 0, 0) == idle, "standing or cruising")
			assert(KartGfxMath.exhaustRate(600, 0, 0) == 0, "nitro")
			assert(KartGfxMath.exhaustRate(0, 800, 0) == 0, "zipper")
			assert(KartGfxMath.exhaustRate(0, 0, 1) == 0, "charged drift")
			assert(#KartGfxMath.anchorsFor("tux").exhaust == 2, "tux has two pipes")
		end,
	},
	{
		name = "nitro flame stays white additive (blue comes from the texture); smoke stays alphablend",
		fn = function()
			local flame = KartGfxConfig.kinds.nitro
			assert(flame.additive and flame.important, "nitro flame additive + important (materials.xml)")
			for i = 1, 3 do
				assert(flame.colorMin[i] == 255 and flame.colorMax[i] == 255, "nitro.xml colour is 255 white")
			end
			local smoke = KartGfxConfig.kinds.nitroSmoke
			assert(not smoke.additive and not smoke.important, "smoke_nitro is alphablend and unimportant")
		end,
	},
	{
		name = "anchors reflect kart.xml per kart (dual pipe, coincident pipes, no exhaust)",
		fn = function()
			local tux = KartGfxMath.anchorsFor("tux")
			assertVec(tux.skidLeft, -0.355, 0.05, 0.44, "tux skid left")
			assertVec(tux.skidRight, 0.355, 0.05, 0.44, "tux skid right")
			-- kart.xml a = (0.2, 0.36, -0.58), reflected; box centre 0.025 further back
			assertVec(tux.nitroFlame[1], 0.2, 0.36, 0.605, "tux flame a")
			assertVec(tux.nitroFlame[2], -0.2, 0.36, 0.605, "tux flame b")
			assertVec(tux.nitroSmoke[1], -0.2, 0.36, 0.68, "smoke 1 sits on pipe b")
			assertVec(tux.nitroSmoke[2], 0.2, 0.36, 0.68, "smoke 2 sits on pipe a")
			assertVec(tux.zipper, 0, 0.675 * 0.35, 1.437 * 0.35 + 0.7, "zipper box centre")
			assertVec(tux.nitroLight, 0, 0.5, 1.437 / 2 + 0.05, "nitro light")
			assertVec(tux.skidLight, 0, 0.1, 1.437 / 2 + 0.05, "skid light")

			local gavroche = KartGfxMath.anchorsFor("gavroche")
			assertVec(gavroche.nitroFlame[1], 0, 0.24, 0.605, "gavroche single pipe")
			assertVec(gavroche.nitroFlame[2], 0, 0.24, 0.605, "gavroche coincident")

			local gnu = KartGfxMath.anchorsFor("gnu")
			assert(gnu.wheelless, "gnu has no wheels")
			assert(not KartBoundsData.gfxAnchors["gnu"].hasExhaust, "gnu has no exhaust")
			assertVec(gnu.nitroFlame[1], -0.308955, 0.122335, 0.294535, "gnu still has nitro")

			assert(KartGfxMath.anchorsFor("no_such_kart").skidLeft.x == tux.skidLeft.x, "fallback")
		end,
	},
	{
		name = "all 18 karts export anchors with pipes behind the kart centre",
		fn = function()
			local count = 0
			for kartId, data in KartBoundsData.gfxAnchors do
				count += 1
				local anchors = KartGfxMath.anchorsFor(kartId)
				assert(data.nitroA ~= nil and data.nitroB ~= nil, kartId .. " has both emitters")
				assert(anchors.nitroFlame[1].z > 0 and anchors.nitroFlame[2].z > 0, kartId .. " pipes at the rear")
				assert(anchors.rearLeftWheel.z > 0 and anchors.rearRightWheel.z > 0, kartId .. " rear wheels")
				assert(KartBoundsData.karts[kartId] ~= nil, kartId .. " bounds")
			end
			assert(count == 18, "18 karts, got " .. count)
		end,
	},
	{
		name = "particle curves: velocity, size taper and smoothstep fade match the XML",
		fn = function()
			local skid = KartGfxMath.particleCurves("skid1")
			assertNear(skid.speed, 17, 1e-9, "17 m/s")
			assertVec(skid.direction, 0, 8 / 17, 15 / 17, "up and backwards (+Z)")
			assertNear(skid.spreadDeg, 7.5, 1e-9, "one-sided 15 deg as +-7.5")
			assertNear(skid.size[1][2], 0.13, 1e-9, "start size")
			assertNear(skid.size[2][2], 0, 1e-9, "shrinks to zero")
			assertNear(skid.lifetimeMin, 0.06, 1e-9, "min life")
			assertNear(skid.lifetimeMax, 0.07, 1e-9, "max life")

			local nitro = KartGfxMath.particleCurves("nitro")
			assertNear(nitro.speed, 3, 1e-9, "3 m/s")
			assertNear(nitro.size[1][2], 0.175, 1e-9, "mean start size")
			assertNear(nitro.size[1][3], 0.075, 1e-9, "size envelope")
			assertNear(nitro.size[2][2], 0.21, 1e-9, "grows by 1.2")

			local fade = skid.transparency
			assert(fade[1][1] == 0 and fade[1][2] == 0, "opaque at birth")
			assertNear(fade[2][1], 0.65, 1e-9, "opaque until 65%")
			assertNear(fade[2][2], 0, 1e-9, "still opaque")
			assertNear(fade[4][2], 0.5, 1e-9, "half-way through the fade")
			assert(fade[#fade][1] == 1 and fade[#fade][2] == 1, "gone at death")
			assertNear(KartGfxMath.particleAlpha(0.825), 0.5, 1e-9, "smoothstep midpoint")

			local red = KartGfxMath.particleCurves("skid2").color
			assert(red[1][4] == 50 and red[2][4] == 150, "skid2 tint runs 50 -> 150 blue")
		end,
	},
}
