--!strict
-- tests/Settings.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local InputMapper = require("../src/client/InputMapper")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

return {
	{
		name = "defaults and sanitize clamp invalid values",
		fn = function()
			local def = SettingsSchema.defaults()
			assertEqual(def.version, 5, "schema version")
			assertEqual(def.graphics.gfxLevel, 6, "default effects level")
			assertEqual(def.graphics.depthOfField, true, "default dof")
			assertEqual(def.graphics.kartHighlight, false, "default kart outline off")
			assertEqual(SettingsSchema.matchGfxLevel(def.graphics), 6, "defaults are exactly level 6")
			assertEqual(def.ui.skin, "Classic", "default skin")
			assertEqual(def.ui.skinVariant, "Peach", "default skinVariant")
			assertEqual(def.ui.minimapDisplay, 0, "default minimap bottom-left (0)")
			assertEqual(def.ui.fontSize, 3, "default fontSize Medium (3)")
			assertEqual(def.ui.showFps, false, "default showFps false")
			assertEqual(def.ui.showOtherPowerups, false, "default showOtherPowerups false")
			assertEqual(def.input.keyboard.accelerate, "W", "default accel key")

			local s = SettingsSchema.sanitize({
				graphics = {
					preset = "Ultra",
					shadows = "yes",
					particles = 9,
					postEffects = false,
					trackDetail = "Extreme",
				},
				audio = { masterMuted = true, engineVolume = -2, sfxVolume = 4, uiVolume = 0.5 },
				ui = {
					skin = "Neon",
					skinVariant = "Purple",
					minimapDisplay = 5,
					fontSize = 99,
					showFps = true,
					showOtherPowerups = true,
					cameraPreset = "Orbital",
				},
				input = {
					keyboard = { accelerate = "E", brake = "InvalidKeyName" },
					gamepad = { fire = "ButtonX", nitro = "InvalidBtn" },
				},
			})
			assertEqual(s.graphics.particles, 2, "particles clamped")
			assertEqual(s.graphics.bloom, false, "legacy postEffects=false seeds bloom")
			assertEqual(s.graphics.depthOfField, false, "legacy postEffects=false seeds dof")
			assertEqual(s.graphics.lightShaft, false, "legacy postEffects=false seeds light shaft")
			assertEqual(s.graphics.geometryDetail, 5, "invalid trackDetail falls back to everything")
			assertEqual(s.audio.engineVolume, 0, "engineVol clamped min")
			assertEqual(s.audio.sfxVolume, 1, "sfxVol clamped max")
			assertEqual(s.audio.uiVolume, 0.5, "uiVol preserved")
			assertEqual(s.audio.musicVolume, 0.85, "missing musicVol takes the default")
			assertEqual(s.ui.skin, "Classic", "invalid skin falls back")
			assertEqual(s.ui.skinVariant, "Peach", "invalid variant falls back")
			assertEqual(s.ui.minimapDisplay, 3, "minimap clamped to 0..3")
			assertEqual(s.ui.fontSize, 5, "fontSize clamped to 1..5")
			assertEqual(s.ui.showFps, true, "showFps preserved")
			assertEqual(s.ui.showOtherPowerups, true, "showOtherPowerups preserved")
			assertEqual(s.ui.cameraPreset, "Standard", "invalid cameraPreset fallback")
			assertEqual(s.input.keyboard.accelerate, "E", "valid rebound key kept")
			assertEqual(s.input.keyboard.brake, "S", "invalid key rejected")
			assertEqual(s.input.gamepad.fire, "ButtonX", "valid gamepad bind kept")
			assertEqual(s.input.gamepad.nitro, "ButtonB", "invalid gamepad bind rejected")
		end,
	},
	{
		name = "particle multipliers, font scales, and camera scales",
		fn = function()
			assertEqual(SettingsSchema.getParticleRateMultiplier(0), 0, "mult 0")
			assertEqual(SettingsSchema.getParticleRateMultiplier(1), 0.4, "mult 1")
			assertEqual(SettingsSchema.getParticleRateMultiplier(2), 1.0, "mult 2")

			assertEqual(SettingsSchema.getFontSizeLabel(1), "Very small", "font label 1")
			assertEqual(SettingsSchema.getFontSizeLabel(3), "Medium", "font label 3")
			assertTrue(SettingsSchema.getFontSizeScale(1) < SettingsSchema.getFontSizeScale(3), "font scale monotonic")
			assertTrue(SettingsSchema.getFontSizeScale(3) < SettingsSchema.getFontSizeScale(5), "font scale monotonic")
			assertEqual(SettingsSchema.getMinimapLabel(0), "In the bottom-left", "minimap 0")
			assertEqual(SettingsSchema.getMinimapLabel(1), "On the right side", "minimap 1")
			assertEqual(SettingsSchema.getMinimapLabel(2), "Hidden", "minimap 2")
			assertEqual(SettingsSchema.getMinimapLabel(3), "Centered", "minimap 3")

			local standardCam = SettingsSchema.getCameraPreset("Standard")
			local droneCam = SettingsSchema.getCameraPreset("Drone")
			assertTrue(standardCam.distance == 1.0 and droneCam.distance == 2.6, "STK preset distances")
			assertEqual(SettingsSchema.getCameraPresetLabel("Drone"), "Drone chase", "drone label")
			for saved, migrated in { Normal = "Standard", Close = "Standard", Far = "Drone", Drone = "Drone" } do
				local loaded = SettingsSchema.sanitize({ ui = { cameraPreset = saved } })
				assertEqual(loaded.ui.cameraPreset, migrated, "migrates " .. saved)
			end
		end,
	},
	{
		name = "seven effects levels match options_screen_video.cpp:L45-L99",
		fn = function()
			-- light, shadow gauge, bloom, lightshaft, glow, scatter, particles, ibl, geometry
			local expected = {
				{ false, 0, false, false, false, false, 1, false, 0 },
				{ false, 0, false, false, false, false, 2, false, 1 },
				{ true, 0, false, false, false, false, 2, false, 2 },
				{ true, 0, false, false, true, true, 2, false, 2 },
				{ true, 1, true, true, true, true, 2, true, 3 },
				{ true, 2, true, true, true, true, 2, true, 4 },
				{ true, 4, true, true, true, true, 2, true, 5 },
			}
			assertEqual(#SettingsSchema.GFX_PRESETS, 7, "seven presets")
			assertEqual(SettingsSchema.GFX_LEVEL_COUNT, 7, "level count")
			local base = SettingsSchema.defaultGraphics()
			for level, row in expected do
				local g = SettingsSchema.applyGfxLevel(base, level)
				local actual = {
					g.dynamicLights,
					g.shadows,
					g.bloom,
					g.lightShaft,
					g.glow,
					g.lightScatter,
					g.particles,
					g.ibl,
					g.geometryDetail,
				}
				for i, value in row do
					assertEqual(actual[i], value, string.format("level %d field %d", level, i))
				end
				assertEqual(g.gfxLevel, level, "level stored")
				assertEqual(SettingsSchema.matchGfxLevel(g), level, "level round-trips")
				local reloaded = SettingsSchema.sanitize({ graphics = g })
				assertEqual(reloaded.graphics.gfxLevel, level, "level survives save/load")
			end
			assertEqual(SettingsSchema.applyGfxLevel(base, 0).gfxLevel, 1, "clamps low")
			assertEqual(SettingsSchema.applyGfxLevel(base, 99).gfxLevel, 7, "clamps high")
		end,
	},
	{
		name = "custom settings, blur independence and advanced pipeline gating",
		fn = function()
			local base = SettingsSchema.applyGfxLevel(SettingsSchema.defaultGraphics(), 7)
			for _, field in { "bloom", "lightShaft", "lightScatter", "glow", "ibl" } do
				local g = table.clone(base) :: any
				g[field] = false
				local s = SettingsSchema.sanitize({ graphics = g })
				assertEqual(s.graphics.gfxLevel, 0, field .. " off is Custom")
				assertEqual((s.graphics :: any)[field], false, field .. " persisted")
			end
			local shadows = table.clone(base)
			shadows.shadows = 3
			assertEqual(
				SettingsSchema.sanitize({ graphics = shadows }).graphics.gfxLevel,
				0,
				"2048 without PCSS is Custom"
			)

			-- Blur effects and the OpenKart kart outline are not part of the presets
			local blur = table.clone(base)
			blur.depthOfField = false
			blur.kartHighlight = true
			assertEqual(SettingsSchema.sanitize({ graphics = blur }).graphics.gfxLevel, 7, "still level 7")
			local switched = SettingsSchema.applyGfxLevel(blur, 5)
			assertEqual(switched.depthOfField, false, "level change keeps blur choice")
			assertEqual(switched.kartHighlight, true, "level change keeps kart outline")

			-- custom_video_settings.cpp:L193-L238
			local off = table.clone(base)
			off.dynamicLights = false
			local gated = SettingsSchema.sanitize({ graphics = off }).graphics
			assertEqual(gated.shadows, 0, "shadows gated")
			for _, field in { "bloom", "lightShaft", "lightScatter", "glow", "ibl", "depthOfField" } do
				assertEqual((gated :: any)[field], false, field .. " gated")
			end
			assertEqual(gated.particles, 2, "particles independent")
			assertEqual(gated.geometryDetail, 5, "geometry independent")

			local bare = SettingsSchema.sanitize({ graphics = { gfxLevel = 1 } })
			assertEqual(bare.graphics.gfxLevel, 1, "bare level applies the preset")
			assertEqual(bare.graphics.dynamicLights, false, "bare level 1 has no advanced pipeline")

			local garbage = SettingsSchema.sanitize({
				graphics = { shadows = 99, particles = -3, geometryDetail = 0 / 0, bloom = "yes" },
			})
			assertEqual(garbage.graphics.shadows, 4, "shadows clamped")
			assertEqual(garbage.graphics.particles, 0, "particles clamped")
			assertEqual(garbage.graphics.geometryDetail, 4, "NaN geometry keeps default")
			assertEqual(garbage.graphics.bloom, true, "non-boolean keeps default")
		end,
	},
	{
		name = "pre-v3 saved graphics migrate without losing the player's choices",
		fn = function()
			local function legacy(overrides: { [string]: any }): { [string]: any }
				local g: { [string]: any } = {
					preset = "High",
					bloom = true,
					depthOfField = true,
					sunRays = true,
					colorCorrection = true,
					particles = 2,
					shadows = true,
					kartHighlight = false,
					trackDetail = "High",
				}
				for k, v in overrides do
					g[k] = v
				end
				return { version = 2, graphics = g }
			end
			assertEqual(SettingsSchema.sanitize(legacy({})).graphics.gfxLevel, 6, "untouched High becomes level 6")

			local low = SettingsSchema.sanitize(legacy({
				preset = "Low",
				bloom = false,
				depthOfField = false,
				sunRays = false,
				colorCorrection = false,
				particles = 0,
				shadows = false,
				trackDetail = "Low",
			})).graphics
			assertEqual(low.dynamicLights, false, "low: no advanced pipeline")
			assertEqual(low.shadows, 0, "low: no shadows")
			assertEqual(low.particles, 0, "low: no particles")
			assertEqual(low.geometryDetail, 0, "low: very low geometry")
			assertEqual(low.lightScatter, false, "low: no atmosphere")

			local custom = SettingsSchema.sanitize(legacy({
				bloom = false,
				colorCorrection = false,
				shadows = false,
				kartHighlight = true,
				trackDetail = "Medium",
				particles = 1,
			})).graphics
			assertEqual(custom.dynamicLights, true, "remaining effects keep the pipeline on")
			assertEqual(custom.bloom, false, "bloom choice kept")
			assertEqual(custom.lightShaft, true, "sunRays becomes light shaft")
			assertEqual(custom.depthOfField, true, "dof kept")
			assertEqual(custom.shadows, 0, "shadow choice kept")
			assertEqual(custom.geometryDetail, 2, "Medium decoration becomes geometry 2")
			assertEqual(custom.particles, 1, "particles kept")
			assertEqual(custom.kartHighlight, true, "kart outline kept")
			assertEqual(custom.gfxLevel, 0, "shows as Custom")

			-- A migrated save is stable on the next load
			local once = SettingsSchema.sanitize(legacy({ bloom = false }))
			local twice = SettingsSchema.sanitize(once)
			for k, v in once.graphics :: any do
				assertEqual((twice.graphics :: any)[k], v, "stable " .. k)
			end
		end,
	},
	{
		name = "graphics labels, tooltip lines and decoration culling",
		fn = function()
			assertEqual(SettingsSchema.getShadowLabel(0), "Disabled", "shadow 0")
			assertEqual(SettingsSchema.getShadowLabel(4), "Very High", "shadow 4")
			assertEqual(SettingsSchema.getParticlesLabel(1), "Important only", "particles 1")
			assertEqual(SettingsSchema.getGeometryLabel(0), "Very Low", "geometry 0")
			assertEqual(SettingsSchema.getGeometryLabel(5), "Ultra", "geometry 5")
			local lines =
				SettingsSchema.getGfxTooltip(SettingsSchema.applyGfxLevel(SettingsSchema.defaultGraphics(), 5))
			assertEqual(lines[1], "Dynamic lights: Enabled", "tooltip lights")
			assertEqual(lines[2], "Shadows: 512", "tooltip shadow resolution")
			assertEqual(lines[#lines], "Geometry detail: High", "tooltip geometry")
			assertEqual(#lines, 8, "tooltip line count")
			assertEqual(SettingsSchema.getPropCullThresholdStuds(0), math.huge, "Very Low hides every prop")
			local previous: number = math.huge
			for level = 1, 5 do
				local threshold = SettingsSchema.getPropCullThresholdStuds(level)
				assertTrue(threshold < previous, "thresholds strictly fall at level " .. level)
				previous = threshold
			end
			assertEqual(previous, 0, "Ultra shows every prop")
			assertEqual(SettingsSchema.getPropGroupKey("Prop_017_stklib_palmTree_a_2"), "Prop_017", "group key")
			assertEqual(SettingsSchema.getPropGroupKey("Rock"), "Rock", "unnamed part is its own group")
		end,
	},
	{
		name = "InputMapper honors rebound keyboard and gamepad bindings",
		fn = function()
			local binds = SettingsSchema.defaults().input
			binds.keyboard.accelerate = "E"
			binds.keyboard.fire = "Q"
			local mappedW = InputMapper.fromKeyboard({ W = true }, false, false, binds.keyboard)
			assertEqual(mappedW.kartInput.accel, 0, "old W ignored when rebound to E")
			local mappedE = InputMapper.fromKeyboard({ E = true, Q = true }, false, false, binds.keyboard)
			assertEqual(mappedE.kartInput.accel, 1.0, "rebound E accelerates")
			assertEqual(mappedE.kartInput.fire, true, "rebound Q fires")

			binds.gamepad.fire = "ButtonX"
			local gpMapped = InputMapper.fromGamepad(
				{ thumbstick1X = 0, triggerR2 = 0, triggerL2 = 0 },
				{ ButtonX = true },
				false,
				binds.gamepad
			)
			assertEqual(gpMapped.kartInput.fire, true, "rebound gamepad ButtonX fires")
		end,
	},
	{
		name = "ball cam defaults to C / ButtonL1, clashes with nothing and fills old saves",
		fn = function()
			local defaults = SettingsSchema.defaults().input
			assertEqual(defaults.keyboard.ballCam, "C", "keyboard default")
			assertEqual(defaults.gamepad.ballCam, "ButtonL1", "gamepad default")
			for _, map in { defaults.keyboard :: any, defaults.gamepad :: any } do
				local used: { [string]: string } = {}
				for action, name in map :: { [string]: string } do
					assertEqual(used[name], nil, name .. " bound twice (" .. action .. ")")
					used[name] = action
				end
			end
			-- a save from before the binding existed, with look-back rebound
			local old = SettingsSchema.sanitize({ input = { keyboard = { lookBack = "Right" }, gamepad = {} } })
			assertEqual(old.input.keyboard.ballCam, "C", "filled in")
			assertEqual(old.input.keyboard.lookBack, "Right", "kept")
		end,
	},
	{
		name = "rebinding a used key swaps the two actions and rejects unknown names",
		fn = function()
			local map = SettingsSchema.defaults().input.keyboard :: any
			assertTrue(SettingsSchema.assignBinding(map, "keyboard", "ballCam", "B"), "bound")
			assertEqual(map.ballCam, "B", "ball cam takes B")
			assertEqual(map.lookBack, "C", "look back takes the old key")
			assertTrue(not SettingsSchema.assignBinding(map, "keyboard", "ballCam", "NotAKey"), "rejected")
			assertEqual(map.ballCam, "B", "unchanged")
		end,
	},
	{
		name = "Peach is the default; a Ruby that version 4 set by itself goes back, a chosen one stays",
		fn = function()
			assertEqual(SettingsSchema.defaults().ui.skinVariant, "Peach", "default")
			local function variant(version: number, saved: string): string
				return SettingsSchema.sanitize({ version = version, ui = { skinVariant = saved } }).ui.skinVariant
			end
			assertEqual(variant(4, "Ruby"), "Peach", "set by version 4")
			assertEqual(variant(3, "Ruby"), "Ruby", "chosen before version 4")
			assertEqual(variant(5, "Ruby"), "Ruby", "chosen afterwards")
			assertEqual(variant(4, "Ocean"), "Ocean", "another look is left alone")
			assertEqual(variant(3, "Peach"), "Peach", "Peach stays Peach")
		end,
	},
	{
		name = "favourite tracks and karts survive a save, without duplicates or junk",
		fn = function()
			local s = SettingsSchema.sanitize({
				favorites = { tracks = { "abyss", "abyss", 5, "", "addon_x" }, karts = "no" },
			})
			assertEqual(table.concat(s.favorites.tracks, ","), "abyss,addon_x", "tracks")
			assertEqual(#s.favorites.karts, 0, "karts")
			local many = {}
			for i = 1, 300 do
				many[i] = "t" .. i
			end
			assertEqual(#SettingsSchema.sanitize({ favorites = { tracks = many } }).favorites.tracks, 100, "bounded")
		end,
	},
}
