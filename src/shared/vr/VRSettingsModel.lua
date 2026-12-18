--!strict
-- src/shared/vr/VRSettingsModel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/config/user_config.hpp:L558-L702 (names, defaults),
-- src/vr/vr_settings_screen.cpp:L114-L177 (rows, ranges, value labels) and
-- data/gui/screens/vr_settings.stkgui (columns and row titles).
--
-- The persisted keys are the reference's config parameter names, so `settings.vr.vr_wheel_lock` here is
-- `<VR vr_wheel_lock=...>` there. Enumerations are stored as the same 0-based integers. Pure, so Lune tests it.

local VRSettingsModel = {}

export type VrSettings = {
	vr_config_version: number,
	-- Driving
	vr_steering_mode: number, -- 0 virtual wheel, 1 joystick
	vr_wheel_sensitivity: number,
	vr_wheel_deadzone: number, -- degrees
	vr_wheel_lock: number, -- degrees from centre = full steering
	vr_haptics: number, -- 0..1.5
	vr_lookback_yaw: number, -- degrees of head yaw that arm rear firing
	vr_seat_height: number, -- metres
	vr_seat_forward: number, -- metres (positive = forward toward wheel/dash)
	vr_world_scale: number, -- above 1: the world looks bigger
	vr_recenter_button: number, -- 0 hold left stick, 1 hold right stick, 2 menu button only
	vr_wind_volume: number, -- 0..1
	-- Comfort (all off by default)
	vr_vignette: number, -- 0..3
	vr_horizon_lock: number, -- 0..2
	vr_pitch_stabilization: number, -- 0..2
	vr_vertical_damping: number, -- 0..3
	vr_crash_fade: boolean,
	vr_spin_limit: boolean,
	vr_reduce_effects: boolean,
	vr_reference_marks: boolean,
	vr_bumps: number, -- 0..3
	-- Mirror and HUD
	vr_mirrors: number, -- 0 off, 1 centre, 2 centre + side
	vr_mirror_quality: number, -- 0..2
	vr_mirror_update: number, -- 0 every frame, 1 half rate, 2 alternating
	vr_mirror_height: number, -- metres
	vr_mirror_tilt: number, -- degrees
	vr_hud_mode: number, -- 0 dash, 1 floating, 2 off
	vr_hud_scale: number,
	vr_hud_height: number, -- metres
	vr_hud_distance: number, -- metres
	vr_hud_opacity: number, -- 0..1
	-- OpenKart only: Roblox already draws a pointer, so the STK beam can be switched off.
	vr_laser_pointer: number, -- 0 STK beam, 1 Roblox default
}

export type Row = {
	key: string,
	column: number, -- 1 Driving, 2 Comfort, 3 Mirror and HUD
	title: string,
	kind: "enum" | "bool" | "float",
	labels: { string }?, -- enum / bool
	min: number?, -- float: displayed units
	max: number?,
	step: number?,
	suffix: string?,
	scale: number?, -- stored = displayed * scale
	decimals: number?,
}

VRSettingsModel.CONFIG_VERSION = 4
VRSettingsModel.COLUMN_TITLES = table.freeze({ "Driving", "Comfort", "Mirror and HUD" })

local OFF_ON = { "Off", "On" }

local function enum(key: string, column: number, title: string, labels: { string }): Row
	return { key = key, column = column, title = title, kind = "enum", labels = labels }
end

local function bool(key: string, column: number, title: string): Row
	return { key = key, column = column, title = title, kind = "bool", labels = OFF_ON }
end

local function float(
	key: string,
	column: number,
	title: string,
	min: number,
	max: number,
	step: number,
	suffix: string,
	scale: number?,
	decimals: number?
): Row
	return {
		key = key,
		column = column,
		title = title,
		kind = "float",
		min = min,
		max = max,
		step = step,
		suffix = suffix,
		scale = scale or 1,
		decimals = decimals or 0,
	}
end

-- In the order of the reference screen's three columns (vr_settings.stkgui).
local ROWS: { Row } = {
	enum("vr_steering_mode", 1, "Steering", { "Virtual wheel", "Joystick" }),
	float("vr_wheel_sensitivity", 1, "Sensitivity", 0.5, 2.0, 0.1, "x", 1, 1),
	float("vr_wheel_deadzone", 1, "Deadzone", 0, 15, 1, " deg"),
	float("vr_wheel_lock", 1, "Full lock", 45, 270, 5, " deg"),
	float("vr_haptics", 1, "Haptics", 0, 150, 10, "%", 0.01),
	float("vr_lookback_yaw", 1, "Rear fire angle", 90, 170, 5, " deg"),
	float("vr_seat_height", 1, "Seat height", -20, 30, 2, " cm", 0.01),
	float("vr_seat_forward", 1, "Seat forward", -20, 20, 2, " cm", 0.01),
	float("vr_world_scale", 1, "World scale", 0.5, 2.0, 0.05, "x", 1, 2),
	enum("vr_recenter_button", 1, "Recenter", { "Hold left stick", "Hold right stick", "Menu button only" }),
	float("vr_wind_volume", 1, "Wind sound", 0, 100, 5, "%", 0.01),
	enum("vr_vignette", 2, "Vignette", { "Off", "Low", "Medium", "High" }),
	enum("vr_horizon_lock", 2, "Horizon lock", { "Off", "Half", "Full" }),
	enum("vr_pitch_stabilization", 2, "Slope leveling", { "Off", "50%", "100%" }),
	enum("vr_vertical_damping", 2, "Bump damping", { "Off", "Low", "Medium", "High" }),
	bool("vr_crash_fade", 2, "Crash blink"),
	bool("vr_spin_limit", 2, "Calm spinouts"),
	bool("vr_reduce_effects", 2, "No boost blur"),
	bool("vr_reference_marks", 2, "Horizon marks"),
	enum("vr_bumps", 2, "Cabin jolt", { "Off", "Low", "Medium", "Full" }),
	enum("vr_mirrors", 3, "Mirrors", { "Off", "Center only", "Center + side" }),
	enum("vr_mirror_quality", 3, "Mirror quality", { "Low", "Medium", "High" }),
	enum("vr_mirror_update", 3, "Mirror rate", { "Every frame", "Half rate", "Alternating" }),
	float("vr_mirror_height", 3, "Mirror height", -10, 10, 1, " cm", 0.01),
	float("vr_mirror_tilt", 3, "Mirror tilt", -20, 20, 2, " deg"),
	enum("vr_hud_mode", 3, "Race HUD", { "Dash", "Floating", "Off" }),
	float("vr_hud_scale", 3, "HUD scale", 50, 200, 10, "%", 0.01),
	float("vr_hud_height", 3, "HUD height", -20, 20, 2, " cm", 0.01),
	float("vr_hud_distance", 3, "HUD distance", -30, 30, 3, " cm", 0.01),
	float("vr_hud_opacity", 3, "HUD opacity", 0, 100, 10, "%", 0.01),
	enum("vr_laser_pointer", 3, "Laser pointer", { "STK beam", "Roblox" }),
}
VRSettingsModel.ROWS = table.freeze(ROWS)

function VRSettingsModel.defaults(): VrSettings
	return {
		vr_config_version = VRSettingsModel.CONFIG_VERSION,
		vr_steering_mode = 0,
		vr_wheel_sensitivity = 1.0,
		vr_wheel_deadzone = 3.0,
		vr_wheel_lock = 125.0,
		vr_haptics = 1.0,
		vr_lookback_yaw = 115.0,
		vr_seat_height = 0.0,
		vr_seat_forward = 0.0,
		vr_world_scale = 1.0,
		vr_recenter_button = 0,
		vr_wind_volume = 0.6,
		vr_vignette = 0,
		vr_horizon_lock = 0,
		vr_pitch_stabilization = 0,
		vr_vertical_damping = 0,
		vr_crash_fade = false,
		vr_spin_limit = false,
		vr_reduce_effects = false,
		vr_reference_marks = false,
		vr_bumps = 0,
		vr_mirrors = 2,
		-- The reference's mobile defaults (STK_VR_MOBILE): OpenKart's headset is mostly a standalone Quest.
		vr_mirror_quality = 0,
		vr_mirror_update = 2,
		vr_mirror_height = 0.0,
		vr_mirror_tilt = 0.0,
		vr_hud_mode = 0,
		vr_hud_scale = 1.0,
		vr_hud_height = 0.0,
		vr_hud_distance = 0.0,
		vr_hud_opacity = 0.35,
		vr_laser_pointer = 0,
	}
end

local function finite(value: any): number?
	if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
		return nil
	end
	return value
end

-- Saves from the previous OpenKart VR page (steeringMode / haptics / headScale) carry their choices across.
local function migrate(raw: { [string]: any }, out: { [string]: any })
	if finite(raw.vr_config_version) ~= nil then
		return
	end
	if raw.steeringMode == "stick" then
		out.vr_steering_mode = 1
	end
	if raw.haptics == false then
		out.vr_haptics = 0
	end
	local headScale = finite(raw.headScale)
	if headScale ~= nil and headScale > 0 then
		out.vr_world_scale = math.clamp(math.floor((0.3 / headScale) * 20 + 0.5) / 20, 0.5, 2.0)
	end
end

-- Clamp a saved table to what the screen can express. Values are clamped, not snapped to the step, so the
-- reference's off-grid default (HUD opacity 0.35) survives.
function VRSettingsModel.sanitize(raw: any): VrSettings
	local out = VRSettingsModel.defaults() :: any
	if type(raw) ~= "table" then
		return out
	end
	migrate(raw, out)
	for _, row in ROWS do
		local value = raw[row.key]
		if row.kind == "bool" then
			if type(value) == "boolean" then
				out[row.key] = value
			end
		elseif row.kind == "enum" then
			local n = finite(value)
			if n ~= nil and n == math.floor(n) and n >= 0 and n < #(row.labels :: { string }) then
				out[row.key] = n
			end
		else
			local n = finite(value)
			if n ~= nil then
				local scale = row.scale :: number
				out[row.key] = math.clamp(n, (row.min :: number) * scale, (row.max :: number) * scale)
			end
		end
	end
	out.vr_config_version = VRSettingsModel.CONFIG_VERSION
	return out
end

function VRSettingsModel.row(key: string): Row?
	for _, row in ROWS do
		if row.key == key then
			return row
		end
	end
	return nil
end

-- 0-based index of the choice shown for `value` (floatRow::nearest, vr_settings_screen.cpp:L65-L70).
function VRSettingsModel.indexOf(row: Row, value: any): number
	if row.kind == "bool" then
		return if value == true then 1 else 0
	elseif row.kind == "enum" then
		return math.clamp(finite(value) or 0, 0, #(row.labels :: { string }) - 1)
	end
	local min, max, step = row.min :: number, row.max :: number, row.step :: number
	local count = math.floor((max - min) / step + 0.01)
	local shown = (finite(value) or 0) / (row.scale :: number)
	return math.clamp(math.floor((shown - min) / step + 0.5), 0, count)
end

function VRSettingsModel.label(row: Row, value: any): string
	if row.kind ~= "float" then
		return (row.labels :: { string })[VRSettingsModel.indexOf(row, value) + 1]
	end
	local shown = (row.min :: number) + VRSettingsModel.indexOf(row, value) * (row.step :: number)
	return string.format("%." .. tostring(row.decimals) .. "f", shown) .. (row.suffix :: string)
end

-- The stored value one spinner step from `value` (direction -1 / +1), stopping at the ends.
function VRSettingsModel.stepped(row: Row, value: any, direction: number): any
	local index = VRSettingsModel.indexOf(row, value) + (if direction > 0 then 1 else -1)
	if row.kind == "bool" then
		return math.clamp(index, 0, 1) == 1
	elseif row.kind == "enum" then
		return math.clamp(index, 0, #(row.labels :: { string }) - 1)
	end
	local min, max, step = row.min :: number, row.max :: number, row.step :: number
	local count = math.floor((max - min) / step + 0.01)
	local shown = min + math.clamp(index, 0, count) * step
	-- Rounded so repeated steps cannot drift off the grid.
	return math.floor(shown * (row.scale :: number) * 10000 + 0.5) / 10000
end

-- 1 / world scale: every tracked distance and every cockpit prop offset is multiplied by this
-- (rigScale(), vr_manager.cpp:L727-L735).
function VRSettingsModel.rigScale(settings: VrSettings): number
	return 1 / math.clamp(settings.vr_world_scale, 0.5, 2.0)
end

-- Camera.HeadScale for that rig scale: at 0.3, one stud of kart is one real metre.
function VRSettingsModel.headScale(settings: VrSettings): number
	return 0.3 * VRSettingsModel.rigScale(settings)
end

return table.freeze(VRSettingsModel)
