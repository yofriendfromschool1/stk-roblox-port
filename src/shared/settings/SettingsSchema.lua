--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported from data/gui/screens/options/options_{video,audio,ui,input}.stkgui & src/config/user_config.hpp (STK 1.5).

local KartTuning = require("../KartTuning")
local VRSettingsModel = require("../vr/VRSettingsModel")

export type CameraPreset = "Standard" | "Drone" -- user_config.hpp:L1085-L1164
export type SkinName = "Classic" | "Cartoon"
export type SkinVariantName = "Peach" | "Coal" | "Desert" | "Forest" | "Ocean" | "Ruby"

export type KeyboardBindings = {
	accelerate: string,
	brake: string,
	steerLeft: string,
	steerRight: string,
	drift: string,
	fire: string,
	nitro: string,
	lookBack: string,
	rescue: string,
	ballCam: string, -- soccer ball camera toggle
	horn: string, -- honks even while an item is held
}

export type GamepadBindings = {
	accelerate: string,
	brake: string,
	drift: string,
	fire: string,
	nitro: string,
	lookBack: string,
	rescue: string,
	ballCam: string, -- soccer ball camera toggle
	horn: string, -- honks even while an item is held
}

-- user_config.hpp:L557-L560. "buttons" is an OpenKart layout (docs/divergences.md).
export type TouchControlsMode = "steering_wheel" | "accelerometer" | "gyroscope" | "buttons"

export type TouchSettings = {
	controls: TouchControlsMode,
}

-- STK video settings that Roblox can honour (options_screen_video.cpp:L45-L99,
-- custom_video_settings.cpp:L180-L260). Omitted upstream fields: docs/divergences.md.
export type GraphicsSettings = {
	gfxLevel: number, -- 1..7, 0 = "Custom" (derived by matchGfxLevel)
	dynamicLights: boolean, -- "Advanced pipeline (lights, etc.)"; gates every effect below
	shadows: number, -- 0..4 Disabled / Low / Medium / High / Very High
	bloom: boolean,
	lightShaft: boolean,
	lightScatter: boolean,
	glow: boolean, -- item outlines (item.cpp:L410)
	ibl: boolean, -- inverse of STK m_degraded_IBL
	depthOfField: boolean, -- STK blur level 2; not part of the effects presets
	particles: number, -- 0 Disabled / 1 Important only / 2 Enabled
	geometryDetail: number, -- 0..5 Very Low .. Ultra
	kartHighlight: boolean, -- OpenKart-only kart rim outline; not part of the effects presets
	kartAnimations: boolean, -- OpenKart-only: driver / steering Bone animation; independent of the effects presets
	seasonalHats: boolean, -- STK 1.5 seasonal holiday hats (Santa hat Dec 17-Jan 5, Easter ears Easter +-5d)
}

export type GfxPreset = {
	dynamicLights: boolean,
	shadows: number,
	bloom: boolean,
	lightShaft: boolean,
	lightScatter: boolean,
	glow: boolean,
	ibl: boolean,
	particles: number,
	geometryDetail: number,
}

-- VR options, with stk-vr-1.5's parameter names, ranges and defaults (VRSettingsModel).
export type VrSettings = VRSettingsModel.VrSettings

-- STK's artist debug mode (user_config.hpp:L1407) and its two command-line debug flags, which main.cpp:L1126-L1132 only
-- honours while artist debug mode is on. `checkDebug` / `trackDebug` are the STORED choices; read them only through
-- SettingsSchema.artistDebugEffective, which forces them off while `enabled` is false.
export type ArtistDebugSettings = {
	enabled: boolean,
	checkDebug: boolean, -- --check-debug (main.cpp:L1130)
	trackDebug: boolean, -- --track-debug (main.cpp:L1069)
}

export type UserSettings = {
	version: number,
	graphics: GraphicsSettings,
	audio: {
		masterMuted: boolean,
		musicVolume: number,
		sfxVolume: number,
		engineVolume: number,
		uiVolume: number,
	},
	ui: {
		skin: SkinName,
		skinVariant: SkinVariantName,
		minimapDisplay: number,
		fontSize: number,
		showFps: boolean,
		showOtherPowerups: boolean,
		showBoostStats: boolean, -- OpenKart: skid / nitro / zipper bars (BoostBars.lua)
		cameraPreset: CameraPreset,
		fov: number, -- vertical degrees, FOV_MIN..FOV_MAX in FOV_STEP
	},
	favorites: {
		tracks: { string }, -- favorite_tracks (user_config.hpp), the Favorites tab of the track screen
		karts: { string },
	},
	input: {
		keyboard: KeyboardBindings,
		gamepad: GamepadBindings,
		touch: TouchSettings,
	},
	vr: VrSettings,
	artistDebug: ArtistDebugSettings,
}

local VALID_CAMERA_PRESETS: { [string]: boolean } = {
	Standard = true,
	Drone = true,
}

-- Saved settings from before the STK presets
local LEGACY_CAMERA_PRESETS: { [string]: string } = {
	Normal = "Standard",
	Close = "Standard",
	Far = "Drone",
}

local VALID_SKINS: { [string]: boolean } = {
	Classic = true,
	Cartoon = true,
}

local VALID_SKIN_VARIANTS: { [string]: boolean } = {
	Peach = true,
	Coal = true,
	Desert = true,
	Forest = true,
	Ocean = true,
	Ruby = true,
}

local VALID_TOUCH_CONTROLS: { [string]: boolean } = {
	steering_wheel = true,
	accelerometer = true,
	gyroscope = true,
	buttons = true,
}

local TOUCH_CONTROLS_LABELS: { [string]: string } = {
	steering_wheel = "Steering wheel",
	accelerometer = "Accelerometer",
	gyroscope = "Gyroscope",
	buttons = "Buttons",
}

local VALID_KEYBOARD_NAMES: { [string]: boolean } = {
	W = true,
	A = true,
	S = true,
	D = true,
	Q = true,
	E = true,
	R = true,
	F = true,
	H = true,
	B = true,
	C = true,
	X = true,
	Z = true,
	Up = true,
	Down = true,
	Left = true,
	Right = true,
	Space = true,
	LeftShift = true,
	RightShift = true,
	LeftControl = true,
	RightControl = true,
	Return = true,
}

local VALID_GAMEPAD_NAMES: { [string]: boolean } = {
	ButtonA = true,
	ButtonB = true,
	ButtonX = true,
	ButtonY = true,
	ButtonL1 = true,
	ButtonR1 = true,
	ButtonL2 = true,
	ButtonR2 = true,
	ButtonL3 = true,
	ButtonR3 = true,
	DPadUp = true,
	DPadDown = true,
	DPadLeft = true,
	DPadRight = true,
}

local SettingsSchema = {}

SettingsSchema.SKIN_ORDER = { "Classic", "Cartoon" } :: { SkinName }
SettingsSchema.SKIN_VARIANT_ORDER = { "Peach", "Coal", "Desert", "Forest", "Ocean", "Ruby" } :: { SkinVariantName }
SettingsSchema.TOUCH_CONTROLS_ORDER =
	{ "steering_wheel", "accelerometer", "gyroscope", "buttons" } :: { TouchControlsMode }

local function gfxPreset(
	dynamicLights: boolean,
	shadows: number,
	bloom: boolean,
	lightShaft: boolean,
	glow: boolean,
	lightScatter: boolean,
	particles: number,
	ibl: boolean,
	geometryDetail: number
): GfxPreset
	return table.freeze({
		dynamicLights = dynamicLights,
		shadows = shadows,
		bloom = bloom,
		lightShaft = lightShaft,
		lightScatter = lightScatter,
		glow = glow,
		ibl = ibl,
		particles = particles,
		geometryDetail = geometryDetail,
	})
end

-- The seven "Graphical Effects Level" rows, options_screen_video.cpp:L45-L99, projected onto the
-- fields above. Argument order: light, shadow gauge, bloom, lightshaft, glow, light scatter,
-- particles, IBL (= not degraded), geometry. Shadow resolutions 512 / 1024 / 2048+PCSS become
-- gauge values 1 / 2 / 4 (custom_video_settings.cpp:L96-L104).
SettingsSchema.GFX_PRESETS = table.freeze({
	gfxPreset(false, 0, false, false, false, false, 1, false, 0), -- L45-L51
	gfxPreset(false, 0, false, false, false, false, 2, false, 1), -- L53-L59
	gfxPreset(true, 0, false, false, false, false, 2, false, 2), -- L61-L67
	gfxPreset(true, 0, false, false, true, true, 2, false, 2), -- L69-L75
	gfxPreset(true, 1, true, true, true, true, 2, true, 3), -- L77-L83
	gfxPreset(true, 2, true, true, true, true, 2, true, 4), -- L85-L91
	gfxPreset(true, 4, true, true, true, true, 2, true, 5), -- L93-L99
}) :: { GfxPreset }

SettingsSchema.GFX_LEVEL_COUNT = 7 -- options_screen_video.cpp:L235-L241
SettingsSchema.GFX_LEVEL_CUSTOM = 0
SettingsSchema.DEFAULT_GFX_LEVEL = 6

-- Roblox stand-in for STK level-of-detail distances: decorative props whose largest part
-- diagonal is below this many studs are hidden at that geometry level (docs/divergences.md).
local PROP_CULL_STUDS: { [number]: number } = {
	[0] = math.huge,
	[1] = 30,
	[2] = 22,
	[3] = 15,
	[4] = 6,
	[5] = 0,
}

-- custom_video_settings.cpp:L96-L104, L201-L206 (4 = 2048 with PCSS)
local SHADOW_RESOLUTIONS: { [number]: number } = { [0] = 0, [1] = 512, [2] = 1024, [3] = 2048, [4] = 2048 }

local SHADOW_LABELS: { [number]: string } = {
	[0] = "Disabled",
	[1] = "Low",
	[2] = "Medium",
	[3] = "High",
	[4] = "Very High",
}

local PARTICLES_LABELS: { [number]: string } = {
	[0] = "Disabled",
	[1] = "Important only",
	[2] = "Enabled",
}

local GEOMETRY_LABELS: { [number]: string } = {
	[0] = "Very Low",
	[1] = "Low",
	[2] = "Medium",
	[3] = "High",
	[4] = "Very High",
	[5] = "Ultra",
}

local LEGACY_GEOMETRY: { [string]: number } = { Low = 0, Medium = 2, High = 5 }

-- Upstream STK 1.5 font size labels for normal UI range 1..5 (options_screen_ui.cpp:L89-L109)
local FONT_SIZE_LABELS: { [number]: string } = {
	[1] = "Very small",
	[2] = "Small",
	[3] = "Medium",
	[4] = "Large",
	[5] = "Very large",
}

local FONT_SIZE_SCALES: { [number]: number } = {
	[1] = 0.80,
	[2] = 0.90,
	[3] = 1.00,
	[4] = 1.12,
	[5] = 1.25,
}

-- Upstream STK 1.5 minimap display options 0..3 (options_screen_ui.cpp:L64-L80, user_config.hpp:L1278-L1279)
local MINIMAP_LABELS: { [number]: string } = {
	[0] = "In the bottom-left",
	[1] = "On the right side",
	[2] = "Hidden",
	[3] = "Centered",
}

-- 4: the default look became STK's Ruby variant
SettingsSchema.VERSION = 4
SettingsSchema.MAX_FAVORITES = 100 -- of each kind; bounds the saved settings

-- OpenKart field-of-view option (docs/divergences.md "Field of view setting"); STK fixes it per camera preset.
SettingsSchema.FOV_MIN = 60
SettingsSchema.FOV_MAX = 110
SettingsSchema.FOV_STEP = 5
SettingsSchema.FOV_DEFAULT = 70
local ROBLOX_MAX_FOV = 120

-- Clamps to the slider's range and snaps to its step
function SettingsSchema.sanitizeFov(value: any): number
	if type(value) ~= "number" or value ~= value then
		return SettingsSchema.FOV_DEFAULT
	end
	local step = SettingsSchema.FOV_STEP
	return math.clamp(math.floor(value / step + 0.5) * step, SettingsSchema.FOV_MIN, SettingsSchema.FOV_MAX)
end

local function copyPresetInto(gfx: GraphicsSettings, level: number): ()
	local row = SettingsSchema.GFX_PRESETS[level]
	gfx.gfxLevel = level
	gfx.dynamicLights = row.dynamicLights
	gfx.shadows = row.shadows
	gfx.bloom = row.bloom
	gfx.lightShaft = row.lightShaft
	gfx.lightScatter = row.lightScatter
	gfx.glow = row.glow
	gfx.ibl = row.ibl
	gfx.particles = row.particles
	gfx.geometryDetail = row.geometryDetail
end

-- Returns the effects level whose row equals every preset field, or 0 for "Custom"
-- (options_screen_video.cpp:L362-L396). Blur (depth of field) is not compared, as upstream.
function SettingsSchema.matchGfxLevel(gfx: GraphicsSettings): number
	for level, row in SettingsSchema.GFX_PRESETS do
		if
			row.dynamicLights == gfx.dynamicLights
			and row.shadows == gfx.shadows
			and row.bloom == gfx.bloom
			and row.lightShaft == gfx.lightShaft
			and row.lightScatter == gfx.lightScatter
			and row.glow == gfx.glow
			and row.ibl == gfx.ibl
			and row.particles == gfx.particles
			and row.geometryDetail == gfx.geometryDetail
		then
			return level
		end
	end
	return SettingsSchema.GFX_LEVEL_CUSTOM
end

-- Without the advanced pipeline every advanced effect is off
-- (custom_video_settings.cpp:L193-L238). Particles and geometry are independent of it.
local function normalizeGraphics(gfx: GraphicsSettings): ()
	if not gfx.dynamicLights then
		gfx.shadows = 0
		gfx.bloom = false
		gfx.lightShaft = false
		gfx.lightScatter = false
		gfx.glow = false
		gfx.ibl = false
		gfx.depthOfField = false
	end
	gfx.gfxLevel = SettingsSchema.matchGfxLevel(gfx)
end

function SettingsSchema.defaultGraphics(): GraphicsSettings
	local gfx: GraphicsSettings = {
		gfxLevel = 0,
		dynamicLights = false,
		shadows = 0,
		bloom = false,
		lightShaft = false,
		lightScatter = false,
		glow = false,
		ibl = false,
		depthOfField = true,
		particles = 2,
		geometryDetail = 0,
		kartHighlight = false,
		kartAnimations = true, -- on at the default (High) level; low-end devices can switch it off independently
		seasonalHats = true,
	}
	copyPresetInto(gfx, SettingsSchema.DEFAULT_GFX_LEVEL)
	return gfx
end

-- Selecting a level overwrites only the preset fields (options_screen_video.cpp:L606-L637).
function SettingsSchema.applyGfxLevel(current: GraphicsSettings, level: number): GraphicsSettings
	local out = table.clone(current)
	copyPresetInto(out, math.clamp(math.floor(level + 0.5), 1, SettingsSchema.GFX_LEVEL_COUNT))
	normalizeGraphics(out)
	return out
end

function SettingsSchema.defaults(): UserSettings
	return {
		version = SettingsSchema.VERSION,
		graphics = SettingsSchema.defaultGraphics(),
		audio = {
			masterMuted = false,
			musicVolume = 0.85, -- equal to SFX, as upstream's defaults are (user_config.hpp:L410-L419)
			sfxVolume = 0.85,
			engineVolume = 0.85,
			uiVolume = 0.85,
		},
		ui = {
			skin = "Classic", -- user_config.hpp:L1269
			skinVariant = "Ruby", -- data/skins/classic-ruby/stkskin.xml:L11 (docs/divergences.md "Default skin variant")
			minimapDisplay = 0, -- user_config.hpp:L1278 (0 bottom-left)
			fontSize = 3, -- user_config.hpp:L715 (3 Medium)
			showFps = false, -- user_config.hpp:L652
			showOtherPowerups = false, -- user_config.hpp:L491
			showBoostStats = true, -- OpenKart addition (docs/divergences.md "Boost bars")
			cameraPreset = "Standard",
			fov = SettingsSchema.FOV_DEFAULT,
		},
		favorites = { tracks = {}, karts = {} },
		input = {
			keyboard = {
				accelerate = "W",
				brake = "S",
				steerLeft = "A",
				steerRight = "D",
				drift = "Space",
				fire = "F",
				nitro = "LeftShift",
				lookBack = "B",
				rescue = "R",
				ballCam = "C",
				horn = "H",
			},
			gamepad = {
				accelerate = "ButtonR2",
				brake = "ButtonL2",
				drift = "ButtonR1",
				fire = "ButtonA",
				nitro = "ButtonB",
				lookBack = "ButtonX",
				rescue = "ButtonY",
				ballCam = "ButtonL1",
				horn = "DPadDown",
			},
			touch = {
				-- init_android_dialog.cpp:L192-L198 resolves "undefined" to the steering wheel
				controls = "steering_wheel",
			},
		},
		vr = VRSettingsModel.defaults(),
		artistDebug = {
			enabled = false, -- user_config.hpp:L1407 (default false)
			checkDebug = false, -- user_config.hpp:L801
			trackDebug = false, -- user_config.hpp:L798
		},
	}
end

-- The Artist Debug flags that are actually in force. STK reads --check-debug only inside `if (m_artist_debug_mode)`
-- (main.cpp:L1126-L1132); OpenKart gates --track-debug the same way. Both are forced inactive while the mode is off.
function SettingsSchema.artistDebugEffective(settings: any): ArtistDebugSettings
	local raw = if type(settings) == "table" then settings.artistDebug else nil
	if type(raw) ~= "table" or raw.enabled ~= true then
		return { enabled = false, checkDebug = false, trackDebug = false }
	end
	return {
		enabled = true,
		checkDebug = raw.checkDebug == true,
		trackDebug = raw.trackDebug == true,
	}
end

local function clamp01(value: any, fallback: number): number
	if type(value) ~= "number" or value ~= value then
		return fallback
	end
	return math.clamp(value, 0, 1)
end

local function clampInt(value: any, minVal: number, maxVal: number, fallback: number): number
	if type(value) ~= "number" or value ~= value then
		return fallback
	end
	return math.clamp(math.floor(value + 0.5), minVal, maxVal)
end

local function readBool(value: any, fallback: boolean): boolean
	if type(value) == "boolean" then
		return value
	end
	return fallback
end

-- Keys written only by the pre-v3 Low / Medium / High graphics page
local function isLegacyGraphics(gfx: any): boolean
	return type(gfx.shadows) == "boolean"
		or gfx.preset ~= nil
		or gfx.trackDetail ~= nil
		or gfx.postEffects ~= nil
		or gfx.sunRays ~= nil
		or gfx.colorCorrection ~= nil
end

local function migrateLegacyGraphics(gfx: any): GraphicsSettings
	local out = SettingsSchema.defaultGraphics()
	local post = readBool(gfx.postEffects, true)
	local bloom = readBool(gfx.bloom, post)
	local dof = readBool(gfx.depthOfField, post)
	local sunRays = readBool(gfx.sunRays, post)
	local colorCorrection = readBool(gfx.colorCorrection, post)
	local shadows = readBool(gfx.shadows, true)
	local particles = clampInt(gfx.particles, 0, 2, 2)
	local detail: number = LEGACY_GEOMETRY[tostring(gfx.trackDetail)] or 5
	out.kartHighlight = readBool(gfx.kartHighlight, false)
	out.depthOfField = dof

	-- An untouched old "High" page becomes the new default level instead of "Custom"
	if bloom and dof and sunRays and colorCorrection and shadows and particles == 2 and detail == 5 then
		return out
	end

	local advanced = bloom or dof or sunRays or colorCorrection or shadows
	out.dynamicLights = advanced
	out.shadows = if shadows then 2 else 0
	out.bloom = bloom
	out.lightShaft = sunRays
	-- Atmosphere and environment lighting were always on before v3
	out.lightScatter = advanced
	out.ibl = advanced
	out.glow = false
	out.particles = particles
	out.geometryDetail = detail
	normalizeGraphics(out)
	return out
end

local function readGraphics(out: GraphicsSettings, gfx: any): ()
	-- A bare level (no per-effect fields) selects that preset
	if type(gfx.gfxLevel) == "number" and gfx.dynamicLights == nil and gfx.gfxLevel >= 1 then
		copyPresetInto(out, clampInt(gfx.gfxLevel, 1, SettingsSchema.GFX_LEVEL_COUNT, out.gfxLevel))
	end
	out.dynamicLights = readBool(gfx.dynamicLights, out.dynamicLights)
	out.shadows = clampInt(gfx.shadows, 0, 4, out.shadows)
	out.bloom = readBool(gfx.bloom, out.bloom)
	out.lightShaft = readBool(gfx.lightShaft, out.lightShaft)
	out.lightScatter = readBool(gfx.lightScatter, out.lightScatter)
	out.glow = readBool(gfx.glow, out.glow)
	out.ibl = readBool(gfx.ibl, out.ibl)
	out.depthOfField = readBool(gfx.depthOfField, out.depthOfField)
	out.particles = clampInt(gfx.particles, 0, 2, out.particles)
	out.geometryDetail = clampInt(gfx.geometryDetail, 0, 5, out.geometryDetail)
	out.kartHighlight = readBool(gfx.kartHighlight, out.kartHighlight)
	out.kartAnimations = readBool(gfx.kartAnimations, out.kartAnimations)
	out.seasonalHats = readBool(gfx.seasonalHats, out.seasonalHats)
	normalizeGraphics(out)
end

-- A list of track or kart ids as stored or received.
local function readIdList(raw: any): { string }
	local out: { string } = {}
	if type(raw) == "table" then
		for _, id in ipairs(raw :: { any }) do
			if type(id) == "string" and #id > 0 and #id <= 80 and #out < SettingsSchema.MAX_FAVORITES then
				if table.find(out, id) == nil then
					table.insert(out, id)
				end
			end
		end
	end
	return out
end

function SettingsSchema.sanitize(raw: any): UserSettings
	local out = SettingsSchema.defaults()
	if type(raw) ~= "table" then
		return out
	end
	if type(raw.favorites) == "table" then
		out.favorites.tracks = readIdList(raw.favorites.tracks)
		out.favorites.karts = readIdList(raw.favorites.karts)
	end

	local gfx = raw.graphics
	if type(gfx) == "table" then
		if isLegacyGraphics(gfx) then
			out.graphics = migrateLegacyGraphics(gfx)
		else
			readGraphics(out.graphics, gfx)
		end
	end

	local audio = raw.audio
	if type(audio) == "table" then
		if type(audio.masterMuted) == "boolean" then
			out.audio.masterMuted = audio.masterMuted
		end
		out.audio.musicVolume = clamp01(audio.musicVolume, out.audio.musicVolume)
		out.audio.sfxVolume = clamp01(audio.sfxVolume, out.audio.sfxVolume)
		out.audio.engineVolume = clamp01(audio.engineVolume, out.audio.engineVolume)
		out.audio.uiVolume = clamp01(audio.uiVolume, out.audio.uiVolume)
	end

	local ui = raw.ui
	if type(ui) == "table" then
		if type(ui.skin) == "string" and VALID_SKINS[ui.skin] then
			out.ui.skin = ui.skin :: SkinName
		end
		if type(ui.skinVariant) == "string" and VALID_SKIN_VARIANTS[ui.skinVariant] then
			out.ui.skinVariant = ui.skinVariant :: SkinVariantName
			-- Settings saved before version 4 carry the old default. Whoever wants Peach back picks it again, once.
			if ui.skinVariant == "Peach" and (type(raw.version) ~= "number" or raw.version < 4) then
				out.ui.skinVariant = "Ruby"
			end
		end
		out.ui.minimapDisplay = clampInt(ui.minimapDisplay, 0, 3, out.ui.minimapDisplay)
		out.ui.fontSize = clampInt(ui.fontSize, 1, 5, out.ui.fontSize)
		if type(ui.showFps) == "boolean" then
			out.ui.showFps = ui.showFps
		end
		if type(ui.showOtherPowerups) == "boolean" then
			out.ui.showOtherPowerups = ui.showOtherPowerups
		end
		if type(ui.showBoostStats) == "boolean" then
			out.ui.showBoostStats = ui.showBoostStats
		end
		out.ui.fov = SettingsSchema.sanitizeFov(ui.fov)
		if type(ui.cameraPreset) == "string" then
			local preset: string = LEGACY_CAMERA_PRESETS[ui.cameraPreset] or ui.cameraPreset
			if VALID_CAMERA_PRESETS[preset] then
				out.ui.cameraPreset = preset :: CameraPreset
			end
		end
	end

	local input = raw.input
	if type(input) == "table" then
		if type(input.keyboard) == "table" then
			for key, defaultVal in pairs(out.input.keyboard :: { [string]: string }) do
				local candidate = input.keyboard[key]
				if type(candidate) == "string" and VALID_KEYBOARD_NAMES[candidate] then
					(out.input.keyboard :: { [string]: string })[key] = candidate
				else
					(out.input.keyboard :: { [string]: string })[key] = defaultVal
				end
			end
		end
		if type(input.gamepad) == "table" then
			for key, defaultVal in pairs(out.input.gamepad :: { [string]: string }) do
				local candidate = input.gamepad[key]
				if type(candidate) == "string" and VALID_GAMEPAD_NAMES[candidate] then
					(out.input.gamepad :: { [string]: string })[key] = candidate
				else
					(out.input.gamepad :: { [string]: string })[key] = defaultVal
				end
			end
		end
		if type(input.touch) == "table" then
			local controls = input.touch.controls
			if type(controls) == "string" and VALID_TOUCH_CONTROLS[controls] then
				out.input.touch.controls = controls :: TouchControlsMode
			end
		end
	end

	out.vr = VRSettingsModel.sanitize(raw.vr)
	if type(raw.artistDebug) == "table" then
		-- The sub-choices are stored as given; artistDebugEffective applies the Artist Debug gate on read.
		out.artistDebug.enabled = readBool(raw.artistDebug.enabled, false)
		out.artistDebug.checkDebug = readBool(raw.artistDebug.checkDebug, false)
		out.artistDebug.trackDebug = readBool(raw.artistDebug.trackDebug, false)
	end
	-- The single mirror's "Off" (a graphics option before the VR settings mirrored stk-vr-1.5) means no mirrors.
	local graphics = raw.graphics
	if type(graphics) == "table" and graphics.rearViewMirror == "off" then
		if type(raw.vr) ~= "table" or raw.vr.vr_config_version == nil then
			out.vr.vr_mirrors = 0
		end
	end

	return out
end

function SettingsSchema.getShadowLabel(level: number): string
	return SHADOW_LABELS[level] or SHADOW_LABELS[0]
end

function SettingsSchema.getParticlesLabel(level: number): string
	return PARTICLES_LABELS[level] or PARTICLES_LABELS[2]
end

function SettingsSchema.getGeometryLabel(level: number): string
	return GEOMETRY_LABELS[level] or GEOMETRY_LABELS[2]
end

function SettingsSchema.getPropCullThresholdStuds(geometryDetail: number): number
	return PROP_CULL_STUDS[geometryDetail] or 0
end

-- tools/stk2rbx/track_emit.py names every submesh of one prop instance "Prop_<index>_<lib>_<sub>"
function SettingsSchema.getPropGroupKey(partName: string): string
	return string.match(partName, "^(Prop_%d+)_") or partName
end

-- Level tooltip lines, options_screen_video.cpp:L505-L556 (Roblox-honoured fields only)
function SettingsSchema.getGfxTooltip(gfx: GraphicsSettings): { string }
	local function onOff(v: boolean): string
		return if v then "Enabled" else "Disabled"
	end
	local resolution = SHADOW_RESOLUTIONS[gfx.shadows] or 0
	return {
		"Dynamic lights: " .. onOff(gfx.dynamicLights),
		"Shadows: " .. (if resolution == 0 then "Disabled" else tostring(resolution)),
		"Light scattering: " .. onOff(gfx.lightScatter),
		"Glow (outlines): " .. onOff(gfx.glow),
		"Light shaft (God rays): " .. onOff(gfx.lightShaft),
		"Bloom: " .. onOff(gfx.bloom),
		"Particles Effects: " .. SettingsSchema.getParticlesLabel(gfx.particles),
		"Geometry detail: " .. SettingsSchema.getGeometryLabel(gfx.geometryDetail),
	}
end

function SettingsSchema.getParticleRateMultiplier(particlesLevel: number): number
	if particlesLevel <= 0 then
		return 0
	elseif particlesLevel == 1 then
		return 0.4
	end
	return 1.0
end

function SettingsSchema.getFontSizeLabel(level: number): string
	local clamped = clampInt(level, 1, 5, 3)
	return FONT_SIZE_LABELS[clamped] or "Medium"
end

function SettingsSchema.getFontSizeScale(level: number): number
	local clamped = clampInt(level, 1, 5, 3)
	return FONT_SIZE_SCALES[clamped] or 1.0
end

function SettingsSchema.getMinimapLabel(mode: number): string
	local clamped = clampInt(mode, 0, 3, 0)
	return MINIMAP_LABELS[clamped] or "In the bottom-left"
end

-- Applied as in src/states_screens/options/options_screen_display.cpp:L451-L472
-- Binds name to action. Whatever already used it takes the action's old binding, so two actions never
-- share a key. Returns false (nothing changed) for a name that would not survive sanitize().
function SettingsSchema.assignBinding(
	bindings: { [string]: string },
	device: "keyboard" | "gamepad",
	action: string,
	name: string
): boolean
	local valid = if device == "keyboard" then VALID_KEYBOARD_NAMES else VALID_GAMEPAD_NAMES
	local previous = bindings[action]
	if previous == nil or not valid[name] then
		return false
	end
	for other, bound in bindings do
		if other ~= action and bound == name then
			bindings[other] = previous
		end
	end
	bindings[action] = name
	return true
end

function SettingsSchema.getCameraPreset(preset: CameraPreset)
	if preset == "Drone" then
		return KartTuning.camera.presets.Drone
	end
	return KartTuning.camera.presets.Standard
end

-- The camera's FieldOfView: the player's base FOV, plus how much wider the preset is than Standard (the Drone
-- camera's +20, user_config.hpp:L1115-L1118 and L1161-L1164), plus any dynamic offset of the frame.
function SettingsSchema.getCameraFov(preset: CameraPreset, baseFov: number, offsetDeg: number?): number
	local presetOffset = SettingsSchema.getCameraPreset(preset).fovDeg - KartTuning.camera.presets.Standard.fovDeg
	local fov = SettingsSchema.sanitizeFov(baseFov) + presetOffset + (offsetDeg or 0)
	return math.clamp(fov, 1, ROBLOX_MAX_FOV)
end

function SettingsSchema.getCameraPresetLabel(preset: CameraPreset): string
	return if preset == "Drone" then "Drone chase" else "Standard"
end

-- Modes that need a missing sensor are unavailable (multitouch_settings_dialog.cpp:L62-L76)
function SettingsSchema.isTouchControlsAvailable(mode: TouchControlsMode, hasAccel: boolean, hasGyro: boolean): boolean
	if mode == "accelerometer" then
		return hasAccel
	elseif mode == "gyroscope" then
		return hasAccel and hasGyro
	end
	return true
end

function SettingsSchema.resolveTouchControls(
	mode: TouchControlsMode,
	hasAccel: boolean,
	hasGyro: boolean
): TouchControlsMode
	if VALID_TOUCH_CONTROLS[mode] and SettingsSchema.isTouchControlsAvailable(mode, hasAccel, hasGyro) then
		return mode
	end
	return "steering_wheel"
end

function SettingsSchema.nextTouchControls(
	current: TouchControlsMode,
	hasAccel: boolean,
	hasGyro: boolean
): TouchControlsMode
	local order = SettingsSchema.TOUCH_CONTROLS_ORDER
	local start = table.find(order, current) or 1
	for offset = 0, #order - 1 do
		-- The analyzer widens singleton unions read out of arrays
		local candidate: any = order[(start + offset) % #order + 1]
		if SettingsSchema.isTouchControlsAvailable(candidate, hasAccel, hasGyro) then
			return candidate
		end
	end
	return "steering_wheel"
end

function SettingsSchema.getTouchControlsLabel(mode: TouchControlsMode): string
	return TOUCH_CONTROLS_LABELS[mode] or "Steering wheel"
end

return SettingsSchema
