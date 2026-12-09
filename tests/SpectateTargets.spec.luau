--!strict
-- tests/SpectateTargets.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Spectator camera target selection (client_lobby.cpp:L1596-L1619, L350-L355): order by drawing position, wrap in
-- both directions, skip eliminated karts, survive the watched kart leaving, never produce nil / NaN camera input.

local CameraNormal = require("../src/shared/camera/CameraNormal")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SpectateTargets = require("../src/shared/net/SpectateTargets")

type TestCase = { name: string, fn: () -> () }

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function karts(...: string): { SpectateTargets.Kart }
	local out: { SpectateTargets.Kart } = {}
	for i, id in { ... } do
		table.insert(out, { id = id, rank = i })
	end
	return out
end

local function finite(n: number): boolean
	return n == n and n ~= math.huge and n ~= -math.huge
end

local tests: { TestCase } = {
	{
		name = "order follows the drawing position, eliminated karts are skipped, unranked karts go last",
		fn = function()
			local list: { SpectateTargets.Kart } = {
				{ id = "c", rank = 3 },
				{ id = "a", rank = 1 },
				{ id = "z", rank = nil },
				{ id = "b", rank = 2 },
			}
			local order = SpectateTargets.order(list, function(id: string): boolean
				return id == "b"
			end)
			check(table.concat(order, ",") == "a,c,z", table.concat(order, ","))
		end,
	},
	{
		name = "cycling wraps forwards and backwards across the active karts",
		fn = function()
			local order = SpectateTargets.order(karts("a", "b", "c"), nil)
			check(SpectateTargets.cycle(order, "a", 1) == "b")
			check(SpectateTargets.cycle(order, "c", 1) == "a", "wraps past the last kart")
			check(SpectateTargets.cycle(order, "a", -1) == "c", "wraps before the first kart")
			check(SpectateTargets.cycle(order, nil, 1) == "a", "no target yet starts on the first kart")
			check(SpectateTargets.cycle(order, "gone", -1) == "a", "an unknown target falls back to the first kart")
			check(SpectateTargets.cycle({}, "a", 1) == nil, "nobody to watch")
			check(SpectateTargets.cycle({ "only" }, "only", 1) == "only", "a single kart cycles onto itself")
		end,
	},
	{
		name = "the watched kart disconnects mid-match: the camera moves to the kart that followed it, never to nil",
		fn = function()
			local before = SpectateTargets.order(karts("a", "b", "c", "d"), nil)
			local after = SpectateTargets.order(karts("a", "c", "d"), nil)
			check(SpectateTargets.resolve(after, "b", before) == "c", "the next kart in the old order")
			check(SpectateTargets.resolve(after, "d", before) == "d", "a present target is kept")
			local lastGone = SpectateTargets.order(karts("a", "b", "c"), nil)
			check(SpectateTargets.resolve(lastGone, "d", before) == "a", "wraps when the last kart left")
			check(SpectateTargets.resolve({}, "b", before) == nil, "an empty match has no target")
			check(SpectateTargets.resolve(after, "b", nil) == "a", "without history the first kart")
		end,
	},
	{
		name = "camera input stays finite across a target switch and a kart that vanished (reset on switch)",
		fn = function()
			local cfg = KartTuning.camera
			local preset = cfg.presets.Standard
			local state = CameraNormal.createState()
			local function frame(x: number, z: number): CameraNormal.Input
				return {
					kartPos = { x = x, y = 0.3, z = z },
					kartRot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, 0.7),
					speedMps = 18,
					engineMaxSpeed = 25,
					visualSkidRotation = 0,
					lookBack = false,
					exploding = false,
					raycast = nil,
				}
			end
			local out = CameraNormal.step(state, frame(0, 0), 1 / 60, cfg, preset)
			for step = 1, 120 do
				out = CameraNormal.step(state, frame(step * 0.3, step * 0.1), 1 / 60, cfg, preset)
			end
			-- switch to a kart 400 studs away
			CameraNormal.reset(state)
			out = CameraNormal.step(state, frame(400, -250), 1 / 60, cfg, preset)
			for _ = 1, 60 do
				out = CameraNormal.step(state, frame(400, -250), 1 / 60, cfg, preset)
			end
			for _, v in { out.position.x, out.position.y, out.position.z, out.target.x, out.target.y, out.target.z } do
				check(finite(v), "camera output is finite")
			end
			-- the camera works in the Roblox-mirrored frame (z flipped), so measure against its own look-at target
			local dx, dz = out.position.x - out.target.x, out.position.z - out.target.z
			check(
				math.abs(out.target.x - 400) < 1 and math.abs(math.abs(out.target.z) - 250) < 1,
				"looks at the new kart"
			)
			check(math.sqrt(dx * dx + dz * dz) < 30, "settled close behind the new target")
		end,
	},
}

return tests
