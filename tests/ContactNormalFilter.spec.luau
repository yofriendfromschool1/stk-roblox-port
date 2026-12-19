--!strict
-- tests/ContactNormalFilter.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The wheel-ray normal debounce (src/shared/sim/ContactNormalFilter.lua): a one or two tick snap of a wheel's surface
-- normal is a ray grazing a seam or lip and is held back; a change that stays is a real edge and is taken.

local ContactNormalFilter = require("../src/shared/sim/ContactNormalFilter")
local Math3D = require("../src/shared/sim/Math3D")

type Vec3 = Math3D.Vec3

local function assertTrue(cond: boolean, label: string)
	if not cond then
		error(label, 2)
	end
end

local function tilted(deg: number): Vec3
	local rad = math.rad(deg)
	return { x = 0, y = math.cos(rad), z = -math.sin(rad) }
end

local function sameNormal(a: Vec3, b: Vec3): boolean
	return Math3D.dot(a, b) > 0.999999
end

-- Feeds `raws` one per tick, starting from a settled normal, and returns what the wheel used each tick.
local function run(settled: Vec3, raws: { Vec3 }): { Vec3 }
	local used: { Vec3 } = {}
	local previous: Vec3? = settled
	local held = 0
	for _, raw in raws do
		local normal, nextHeld = ContactNormalFilter.apply(previous, held, raw)
		table.insert(used, normal)
		previous, held = normal, nextHeld
	end
	return used
end

local tests = {
	{
		name = "the first contact after the air takes the raw normal",
		fn = function()
			local normal, held = ContactNormalFilter.apply(nil, 2, tilted(70))
			assertTrue(sameNormal(normal, tilted(70)), "raw normal taken")
			assertTrue(held == 0, "hold count reset")
		end,
	},
	{
		name = "a normal within the tolerance is taken as it is, so a curved ramp is untouched",
		fn = function()
			local used = run(tilted(30), { tilted(33), tilted(36), tilted(39), tilted(42) })
			assertTrue(sameNormal(used[1], tilted(33)), "3 degrees taken")
			assertTrue(sameNormal(used[4], tilted(42)), "a steady curve is followed tick by tick")
		end,
	},
	{
		name = "a one, two or three tick spike far off the surface is held back and the surface comes back",
		fn = function()
			for spikeTicks = 1, ContactNormalFilter.HOLD_TICKS do
				local raws: { Vec3 } = {}
				for _ = 1, spikeTicks do
					table.insert(raws, tilted(80))
				end
				table.insert(raws, tilted(30))
				table.insert(raws, tilted(30))
				local used = run(tilted(30), raws)
				for i, normal in used do
					assertTrue(
						sameNormal(normal, tilted(30)),
						string.format("spike of %d ticks leaked through on tick %d", spikeTicks, i)
					)
				end
			end
		end,
	},
	{
		name = "a change that stays is real and is taken after HOLD_TICKS ticks",
		fn = function()
			local raws: { Vec3 } = {}
			for _ = 1, ContactNormalFilter.HOLD_TICKS + 3 do
				table.insert(raws, tilted(70))
			end
			local used = run(tilted(30), raws)
			for i = 1, ContactNormalFilter.HOLD_TICKS do
				assertTrue(sameNormal(used[i], tilted(30)), string.format("tick %d still held", i))
			end
			assertTrue(sameNormal(used[ContactNormalFilter.HOLD_TICKS + 1], tilted(70)), "taken on the next tick")
			assertTrue(sameNormal(used[#used], tilted(70)), "and kept")
		end,
	},
}

return tests
