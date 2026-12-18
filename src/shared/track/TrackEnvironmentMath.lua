--!strict
-- src/shared/track/TrackEnvironmentMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track.cpp:L2419-L2550 (scene.xml <sun> / fog attributes, STK 1.5)
-- Pure mapping from STK lighting / fog values to Roblox Lighting values (zero Roblox API dependencies).

local TrackEnvironmentMath = {}

export type Rgb = { number }

-- Roblox ambient light is added flat to every surface, so a bright STK ambient floods the sun's shadows. While real-time
-- shadows are on, the ambient is scaled so its brightest channel is at most this (0-255); STK's own ambient is applied
-- unchanged when shadows are off (docs/divergences.md).
TrackEnvironmentMath.SHADOW_AMBIENT_PEAK = 120

function TrackEnvironmentMath.shadowAmbient(ambient: Rgb, shadowsOn: boolean): Rgb
	local peak = math.max(ambient[1], ambient[2], ambient[3])
	if not shadowsOn or peak <= TrackEnvironmentMath.SHADOW_AMBIENT_PEAK then
		return ambient
	end
	local k = TrackEnvironmentMath.SHADOW_AMBIENT_PEAK / peak
	return { ambient[1] * k, ambient[2] * k, ambient[3] * k }
end

-- STK fog ramps linearly from `start` to `end` and is clamped at `fog-max` (fraction of full fog).
-- Roblox fog has no clamp, so FogEnd is placed where full fog would be reached if the ramp continued past
-- `end`: the fog fraction at the STK `end` distance is then exactly `fog-max` (docs/divergences.md).
function TrackEnvironmentMath.fogEndStuds(startM: number, endM: number, maxFraction: number): number
	local f = math.clamp(maxFraction, 0.01, 1.0)
	return startM + (endM - startM) / f
end

-- Unit-length direction towards the sun, from STK `<sun xyz>` (already flipped to Roblox axes by stk2rbx).
function TrackEnvironmentMath.sunDirection(pos: { number }): (number, number, number)
	local x, y, z = pos[1], pos[2], pos[3]
	local len = math.sqrt(x * x + y * y + z * z)
	if len < 1e-6 then
		return 0, 1, 0
	end
	return x / len, y / len, z / len
end

-- Roblox Lighting.Brightness from the brightest STK sun-diffuse channel (0..255 -> 0..3, the place default is 3).
function TrackEnvironmentMath.brightnessFromDiffuse(diffuse: Rgb): number
	local peak = math.max(diffuse[1], diffuse[2], diffuse[3])
	return math.clamp(peak / 255 * 3, 0.2, 3)
end

-- Colour of the sun tint: the diffuse colour normalised so its brightest channel is full. `strength` (default 1)
-- blends it toward white: Roblox PBR over-saturates strongly coloured STK suns (docs/divergences.md).
function TrackEnvironmentMath.normalisedTint(diffuse: Rgb, strength: number?): Rgb
	local peak = math.max(diffuse[1], diffuse[2], diffuse[3], 1)
	local k = math.clamp(strength or 1, 0, 1)
	local function channel(c: number): number
		return 255 + (c / peak * 255 - 255) * k
	end
	return { channel(diffuse[1]), channel(diffuse[2]), channel(diffuse[3]) }
end

-- The one colour of a track's sky when it has no image sky box (STK clears to <sky-color>, track.cpp:L2246): either
-- no box at all, or the converter's stand-in with the same image on all six faces. nil for a real sky box.
function TrackEnvironmentMath.flatSkyColor(skyColor: Rgb?, skyBox: { [string]: string }?): Rgb?
	if skyColor == nil then
		return nil
	end
	if skyBox ~= nil then
		for _, face in { "bottom", "left", "right", "front", "back" } do
			if skyBox[face] ~= skyBox.top then
				return nil
			end
		end
	end
	return skyColor
end

TrackEnvironmentMath.MAX_ACTIVE_LIGHTS = 28

export type LightSpecLike = {
	pos: { number },
	[string]: any,
}

-- Selects up to `maxActive` (default 28) nearest lights to `focusPos` by squared distance so Quest 2 / mobile
-- stays fast on light-heavy maps. Returns a boolean lookup table keyed by 1-based light index.
function TrackEnvironmentMath.selectActiveLightIndices(
	lights: { LightSpecLike },
	focusPos: { number },
	maxActive: number?
): { [number]: boolean }
	local cap = maxActive or TrackEnvironmentMath.MAX_ACTIVE_LIGHTS
	local active: { [number]: boolean } = {}
	if #lights <= cap then
		for i = 1, #lights do
			active[i] = true
		end
		return active
	end
	local fx, fy, fz = focusPos[1] or 0, focusPos[2] or 0, focusPos[3] or 0
	local scored: { { idx: number, d2: number } } = table.create(#lights)
	for i, pl in ipairs(lights) do
		local p = pl.pos
		local dx = (p[1] or 0) - fx
		local dy = (p[2] or 0) - fy
		local dz = (p[3] or 0) - fz
		table.insert(scored, { idx = i, d2 = dx * dx + dy * dy + dz * dz })
	end
	table.sort(scored, function(a, b)
		return a.d2 < b.d2
	end)
	for i = 1, math.min(cap, #scored) do
		active[scored[i].idx] = true
	end
	return active
end

-- Returns (isEmissive, rgbColor?) for lava/fire/torch/magma/ember material or texture names.
function TrackEnvironmentMath.isEmissiveMaterialName(name: string?): (boolean, Rgb?)
	if type(name) ~= "string" or name == "" then
		return false, nil
	end
	local lower = string.lower(name)
	if string.find(lower, "lava", 1, true) ~= nil or string.find(lower, "magma", 1, true) ~= nil then
		return true, { 255, 115, 35 }
	elseif
		string.find(lower, "fire", 1, true) ~= nil
		or string.find(lower, "flame", 1, true) ~= nil
		or string.find(lower, "torch", 1, true) ~= nil
		or string.find(lower, "ember", 1, true) ~= nil
	then
		return true, { 255, 165, 70 }
	elseif string.find(lower, "lantern", 1, true) ~= nil then
		return true, { 255, 200, 120 }
	end
	return false, nil
end

return table.freeze(TrackEnvironmentMath)
