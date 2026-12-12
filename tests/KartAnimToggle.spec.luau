--!strict
-- tests/KartAnimToggle.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Options > Graphics > Kart animations (reset to the rest pose), mode-only kart props, and Thunderbird rescue playback.

local FixedStep = require("../src/shared/sim/FixedStep")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local KartAnimToggle = require("../src/shared/kart/KartAnimToggle")
local RefereeAnimData = require("../src/shared/items/RefereeAnimData")
local RefereeVisualMath = require("../src/shared/race/RefereeVisualMath")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")

local IDENTITY = { rest = true } -- stands in for CFrame.identity

local function assertNear(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

return {
	{
		name = "Kart animations defaults to on and is independent of the effects level",
		fn = function()
			local def = SettingsSchema.defaults().graphics
			assert(def.kartAnimations == true, "default on (High level)")
			local off = table.clone(def)
			off.kartAnimations = false
			for level = 1, SettingsSchema.GFX_LEVEL_COUNT do
				assert(
					SettingsSchema.applyGfxLevel(off, level).kartAnimations == false,
					"level " .. level .. " keeps the choice"
				)
				assert(SettingsSchema.applyGfxLevel(def, level).kartAnimations == true, "and keeps it on")
			end
		end,
	},
	{
		name = "Kart animations survives a sanitize round trip and ignores junk",
		fn = function()
			local saved = SettingsSchema.sanitize({ graphics = { kartAnimations = false } })
			assert(saved.graphics.kartAnimations == false, "explicit false is kept")
			assert(SettingsSchema.sanitize(saved).graphics.kartAnimations == false, "stable on the next load")
			assert(SettingsSchema.sanitize({}).graphics.kartAnimations == true, "missing -> default")
			assert(
				SettingsSchema.sanitize({ graphics = { kartAnimations = "no" } }).graphics.kartAnimations == true,
				"junk -> default"
			)
		end,
	},
	{
		name = "disabling resets every posed bone to CFrame.identity",
		fn = function()
			local bones: { KartAnimToggle.BoneLike } = {}
			for i = 1, 26 do
				bones[i] = { Transform = { posed = i } }
			end
			local written = KartAnimToggle.resetBones(bones, IDENTITY)
			assert(written == 26, "every bone written")
			for i, b in bones do
				assert(b.Transform == IDENTITY, "bone " .. i .. " at rest")
			end
			assert(KartAnimToggle.resetBones({}, IDENTITY) == 0, "no bones, nothing to do")
		end,
	},
	{
		name = "mode-only props (Kiki's pen tablet) show only in their modes",
		fn = function()
			local modes = KartAnimToggle.parseModes("win,lose")
			assert(KartAnimToggle.visibleIn(modes, "win"), "win clip")
			assert(KartAnimToggle.visibleIn(modes, "lose"), "lose clip")
			assert(not KartAnimToggle.visibleIn(modes, "drive"), "hidden while driving")
			assert(not KartAnimToggle.visibleIn(modes, "jump"), "hidden while jumping")
			local spaced = KartAnimToggle.parseModes(" win , bogus ,lose ")
			assert(spaced.win and spaced.lose and spaced.bogus == nil, "tolerant parse")
			assert(next(KartAnimToggle.parseModes(nil)) == nil, "no attribute -> never shown")
			assert(next(KartAnimToggle.parseModes("")) == nil, "empty -> never shown")
		end,
	},
	{
		name = "Thunderbird rescue: hidden with no rescue, loop from the first tick, flaps through the whole rescue",
		fn = function()
			local total = FixedStep.timeToTicks(ItemEffectState.RESCUE_DURATION_SEC)
			assert(RefereeVisualMath.rescueFrameForTicks(0, total) == nil, "no rescue, bird hidden")
			assert(RefereeVisualMath.rescueFrameForTicks(-3, total) == nil, "finished rescue, bird hidden")
			local c = RefereeAnimData.config
			local first = RefereeVisualMath.rescueFrameForTicks(total, total)
			assert(first ~= nil, "first rescue tick plays")
			assertNear(first :: number, c.firstRescueFrame, 1e-9, "starts on the first rescue frame")
			local rig = RefereeVisualMath.newRig()
			local left = table.find(rig.boneNames, "wing1_l")
			assert(left ~= nil, "left wing bone")
			local previous: { number }? = nil
			local moved = false
			for left_ticks = total, 1, -1 do
				local frame = RefereeVisualMath.rescueFrameForTicks(left_ticks, total)
				assert(frame ~= nil, "plays on tick " .. left_ticks)
				local f = frame :: number
				assert(f >= c.firstRescueFrame and f <= c.lastRescueFrame, "frame stays inside the rescue loop")
				local t = RefereeVisualMath.boneTransforms(rig, "rescue", f)[left :: number]
				for k = 1, 12 do
					assert(t[k] == t[k] and math.abs(t[k]) < 1e6, "finite bone transform")
				end
				if previous ~= nil then
					for k = 1, 12 do
						if math.abs(t[k] - previous[k]) > 1e-6 then
							moved = true
						end
					end
				end
				previous = t
			end
			assert(moved, "the wing bone moves while the rescue plays")
			-- frame advances at 25 fps along the rescue: ticks -> seconds -> frames
			local half = RefereeVisualMath.rescueFrameForTicks(total - math.floor(total / 2), total) :: number
			local seconds = FixedStep.ticksToTime(math.floor(total / 2))
			assertNear(
				half,
				(seconds * 25) % (c.lastRescueFrame - c.firstRescueFrame) + c.firstRescueFrame,
				1e-6,
				"25 fps"
			)
		end,
	},
}
