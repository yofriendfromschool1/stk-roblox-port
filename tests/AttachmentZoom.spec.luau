--!strict
-- tests/AttachmentZoom.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Attachment zoom-in curves ported from src/items/attachment.cpp:L612-L653 (STK 1.5 rev 18627).

local AttachmentZoomMath = require("../src/shared/items/AttachmentZoomMath")
local ItemTuning = require("../src/shared/ItemTuning")

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local function isFinite(v: number): boolean
	return v == v and v > -math.huge and v < math.huge
end

local SHIELD = ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
local SWATTER = ItemTuning.ATTACHMENT_SWATTER
local PARACHUTE = ItemTuning.ATTACHMENT_PARACHUTE
local BOMB = ItemTuning.ATTACHMENT_BOMB
local NONE = ItemTuning.ATTACHMENT_NONE

return {
	{
		name = "shield zoom follows the easeInElastic curve (0.3 -> overshoot -> 1.0 over 0.7 s)",
		fn = function()
			-- Values computed from attachment.cpp:L637-L646 with wanted scale 1.
			local cases = {
				{ 0.00, 0.30 },
				{ 0.05, 0.83 },
				{ 0.10, 1.23 },
				{ 0.15, 1.19 },
				{ 0.20, 0.99 },
				{ 0.25, 0.91 },
				{ 0.40, 1.03 },
				{ 0.70, 1.00 },
			}
			for _, c in cases do
				local s = AttachmentZoomMath.scaleAt(SHIELD, c[1], 1.0)
				assertNear(s.x, c[2], 0.006, string.format("shield scale at %.2fs", c[1]))
				assertNear(s.y, s.x, 1e-12, "uniform y")
				assertNear(s.z, s.x, 1e-12, "uniform z")
			end
		end,
	},
	{
		name = "shield zoom scales to the wanted kart-sized shield and overshoots it",
		fn = function()
			local wanted = AttachmentZoomMath.wantedScale(SHIELD, 1.5)
			assertNear(wanted, 1.65, 1e-9, "max(1, 1.5 * 1.1)")
			assertNear(AttachmentZoomMath.wantedScale(SHIELD, 0.5), 1.0, 1e-9, "never below 1")
			assertNear(AttachmentZoomMath.wantedScale(SWATTER, 5.0), 1.0, 1e-9, "only the shield is enlarged")
			assertNear(AttachmentZoomMath.scaleAt(SHIELD, 0.0, wanted).x, 0.3, 1e-9, "starts at 0.3")
			assertNear(AttachmentZoomMath.scaleAt(SHIELD, 0.7, wanted).x, wanted, 1e-9, "ends at wanted")
			assertNear(AttachmentZoomMath.scaleAt(SHIELD, 5.0, wanted).x, wanted, 1e-9, "stays at wanted")
			local peak = 0.0
			for i = 0, 70 do
				peak = math.max(peak, AttachmentZoomMath.scaleAt(SHIELD, i / 100, wanted).x)
			end
			assert(peak > wanted * 1.1, "elastic overshoot above the final size")
		end,
	},
	{
		name = "swatter and bomb zoom is a linear blend from 0.3 to 1.0",
		fn = function()
			for _, atype in { SWATTER, BOMB, ItemTuning.ATTACHMENT_ANVIL } do
				assertNear(AttachmentZoomMath.scaleAt(atype, 0.0, 1.0).x, 0.3, 1e-9, "start")
				assertNear(AttachmentZoomMath.scaleAt(atype, 0.35, 1.0).x, 0.65, 1e-9, "midpoint")
				assertNear(AttachmentZoomMath.scaleAt(atype, 0.7, 1.0).x, 1.0, 1e-9, "end")
				local prev = 0.0
				for i = 0, 70 do
					local s = AttachmentZoomMath.scaleAt(atype, i / 100, 1.0).x
					assert(s >= prev - 1e-12, "linear zoom never shrinks")
					prev = s
				end
			end
		end,
	},
	{
		name = "parachute zoom uses the x/y atan curve and the z exponential",
		fn = function()
			local s0 = AttachmentZoomMath.scaleAt(PARACHUTE, 0.0, 1.0)
			assertNear(s0.x, 0.2 * math.atan(-5) + 0.7, 1e-9, "x at progress 0")
			assertNear(s0.y, s0.x, 1e-12, "y equals x")
			assertNear(s0.z, 0.0, 1e-9, "z at progress 0")
			local mid = AttachmentZoomMath.scaleAt(PARACHUTE, 0.35, 1.0)
			assertNear(mid.x, 0.2 * math.atan(20 * 0.5 - 5) + 0.7, 1e-9, "x at progress 0.5")
			assertNear(mid.z, 1.0 - 2.0 ^ (-15 * 0.5), 1e-9, "z at progress 0.5")
			local done = AttachmentZoomMath.scaleAt(PARACHUTE, 0.7, 1.0)
			assertNear(done.x, 1.0, 1e-9, "x at the end")
			assertNear(done.z, 1.0, 1e-9, "z at the end")
		end,
	},
	{
		name = "latch restarts on a new attachment or a renewal and clears on NONE",
		fn = function()
			local latch = AttachmentZoomMath.newLatch()
			assert(AttachmentZoomMath.step(latch, 1.0, NONE, 0) == nil, "no attachment")
			assertNear(AttachmentZoomMath.step(latch, 2.0, SHIELD, 1200) :: number, 0.0, 1e-9, "starts at 0")
			assertNear(
				AttachmentZoomMath.step(latch, 2.3, SHIELD, 1164) :: number,
				0.3,
				1e-9,
				"counts the render clock"
			)
			assertNear(
				AttachmentZoomMath.step(latch, 3.0, SHIELD, 1080) :: number,
				1.0,
				1e-9,
				"keeps counting after 0.7 s"
			)
			-- Ticks rise (shield renewed by a second powerup): the zoom plays again (powerup.cpp:L366-L367).
			assertNear(AttachmentZoomMath.step(latch, 3.1, SHIELD, 2268) :: number, 0.0, 1e-9, "renewal restarts")
			-- Ticks only count down afterwards; a one-tick jitter does not restart it.
			assertNear(AttachmentZoomMath.step(latch, 3.2, SHIELD, 2256) :: number, 0.1, 1e-9, "decreasing ticks")
			assertNear(AttachmentZoomMath.step(latch, 3.3, SHIELD, 2257) :: number, 0.2, 1e-9, "one tick of jitter")
			-- Another type replaces it.
			assertNear(AttachmentZoomMath.step(latch, 4.0, SWATTER, 1200) :: number, 0.0, 1e-9, "type change restarts")
			assert(AttachmentZoomMath.step(latch, 4.5, NONE, 0) == nil, "cleared")
			assertNear(AttachmentZoomMath.step(latch, 5.0, SWATTER, 1200) :: number, 0.0, 1e-9, "re-attach restarts")
		end,
	},
	{
		name = "zoom is frame-rate independent (60 FPS and 540 FPS give the same scales)",
		fn = function()
			local wanted = 1.65
			for _, atype in { SHIELD, SWATTER, PARACHUTE, BOMB } do
				local w = AttachmentZoomMath.wantedScale(atype, 1.5)
				w = if atype == SHIELD then wanted else w
				local function run(fps: number): { [number]: number }
					local latch = AttachmentZoomMath.newLatch()
					local out: { [number]: number } = {}
					local frames = math.floor(1.2 * fps + 0.5)
					for i = 0, frames do
						local now = 10.0 + i / fps
						local elapsed = AttachmentZoomMath.step(latch, now, atype, 3000 - i) :: number
						local s = AttachmentZoomMath.scaleAt(atype, elapsed, w)
						assert(isFinite(s.x) and isFinite(s.y) and isFinite(s.z), "scale is finite")
						assert(s.x > 0 and s.y > 0 and s.z >= 0, "scale is never negative")
						-- Index by the centisecond the sample lies on (60 FPS * 5 = 300 = 540 * 5 / 9).
						if i * 60 % fps == 0 then
							out[math.floor(i * 60 / fps + 0.5)] = s.x
						end
					end
					return out
				end
				local a = run(60)
				local b = run(540)
				local compared = 0
				for k, v in a do
					local other = b[k]
					assert(other ~= nil, "540 FPS sampled the same instant")
					assertNear(other, v, 1e-6, string.format("atype %d, 60Hz frame %d", atype, k))
					compared += 1
				end
				assert(compared >= 60, "compared a full second of 60 FPS frames")
				assertNear(a[60], w, 1e-9, "settled at the wanted scale after 1 s")
				assertNear(b[60], w, 1e-9, "settled at the wanted scale after 1 s (540 FPS)")
			end
		end,
	},
}
