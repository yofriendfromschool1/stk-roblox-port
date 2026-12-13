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

return table.freeze(TrackEnvironmentMath)
