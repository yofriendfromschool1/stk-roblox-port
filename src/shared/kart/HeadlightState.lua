--!strict
-- src/shared/kart/HeadlightState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_model.cpp:L530-L562, L910-L1035, L1061 (STK 1.5 rev 18627)
-- Pure-Luau headlight lamp spec resolver and 100% automatic track-lighting headlight controller.

local KartHeadlightData = require("./KartHeadlightData")

export type LampSpec = {
	pos: { number }, -- { x, y, z } in Roblox kart-origin studs (-Z forward)
	color: { number }, -- { r, g, b } 0..255
	angleDeg: number,
	range: number,
	brightness: number,
}

export type Controller = {
	trackId: string?,
	autoEnabled: boolean,
}

local HeadlightState = {}

-- Forward SpotLight placement & pitch (kart_model.cpp:L595-L619, STK 1.5 rev 18627).
HeadlightState.SPOT_PITCH_DEG = -8
HeadlightState.SPOT_FORWARD_OFFSET = 0.08

-- Dark/cave tracks where STK track.xml has is-during-day="Y" or dim enclosed lighting (divergences.md).
HeadlightState.DARK_TRACK_IDS = table.freeze({
	ancient_colosseum_labyrinth = true,
	arena_candela_city = true,
	candela_city = true,
	mines = true,
	zengarden = true,
	black_forest = true,
	xr591 = true,
	cocoa_temple = true,
	cave = true,
	abyss = true,
	ravenbridge_mansion = true,
	stk_enterprise = true,
	lighthouse = true,
	snowmountain = true,
	fortmagma = true,
})

-- Dim scene.xml <sun>: both the brightest ambient and the brightest diffuse channel at or under these (0..255).
-- Enclosed arenas such as the pipe-arena add-on (ambient 64 98 107, diffuse 165 167 87) are daytime upstream but
-- render dark here, since nothing lights their insides except the ambient (docs/divergences.md).
HeadlightState.DIM_AMBIENT_PEAK = 110
HeadlightState.DIM_DIFFUSE_PEAK = 170

local DEFAULT_COLOR = table.freeze({ 255, 245, 220 })

-- Returns true if headlights should turn on automatically for `trackId` / `env` (kart_model.cpp:L533).
function HeadlightState.shouldAutoEnable(trackId: string?, env: { [string]: any }?): boolean
	if env ~= nil and env.headlights ~= nil then
		return env.headlights == true
	end
	if env ~= nil and env.isNight ~= nil then
		return env.isNight == true
	end
	if env ~= nil and env.isDuringDay == false then
		return true
	end
	if trackId ~= nil and HeadlightState.DARK_TRACK_IDS[trackId] == true then
		return true
	end
	if env ~= nil and type(env.ambient) == "table" and type(env.sunDiffuse) == "table" then
		local ambMax = math.max(env.ambient[1] or 0, env.ambient[2] or 0, env.ambient[3] or 0)
		local diffMax = math.max(env.sunDiffuse[1] or 0, env.sunDiffuse[2] or 0, env.sunDiffuse[3] or 0)
		if ambMax <= HeadlightState.DIM_AMBIENT_PEAK and diffMax <= HeadlightState.DIM_DIFFUSE_PEAK then
			return true
		end
	end
	return false
end

-- Resolves forward headlight specs for `kartId`, falling back to symmetric front-bumper lamps when kart.xml has none.
function HeadlightState.resolveSpecs(kartId: string, widthM: number, heightM: number, lengthM: number): { LampSpec }
	local xmlLamps = KartHeadlightData.karts[kartId]
	if xmlLamps ~= nil and #xmlLamps > 0 then
		local out: { LampSpec } = {}
		local count = #xmlLamps
		local brightness = math.clamp(1.65 / math.max(1, count * 0.65), 1.1, 1.75)
		for _, xl in xmlLamps do
			local angleDeg = math.clamp(xl.outerConeDeg, 55, 72)
			local range = math.clamp(xl.radius * 8.5, 38, 50)
			local c = xl.color
			-- Ensure very dark tinted xml colors stay readable as actual illumination
			local peak = math.max(c[1] or 0, c[2] or 0, c[3] or 0, 1)
			local lift = if peak < 180 then (220 / peak) else 1.0
			table.insert(out, {
				pos = { xl.pos[1], xl.pos[2], xl.pos[3] },
				color = {
					math.clamp(math.round((c[1] or 255) * lift), 0, 255),
					math.clamp(math.round((c[2] or 245) * lift), 0, 255),
					math.clamp(math.round((c[3] or 220) * lift), 0, 255),
				},
				angleDeg = angleDeg,
				range = range,
				brightness = brightness,
			})
		end
		return out
	end

	local xOff = math.max(0.18, widthM * 0.30)
	local yOff = math.max(0.22, heightM * 0.32)
	local zOff = -math.max(0.45, lengthM * 0.46)
	return {
		{
			pos = { -xOff, yOff, zOff },
			color = { DEFAULT_COLOR[1], DEFAULT_COLOR[2], DEFAULT_COLOR[3] },
			angleDeg = 64,
			range = 44,
			brightness = 1.3,
		},
		{
			pos = { xOff, yOff, zOff },
			color = { DEFAULT_COLOR[1], DEFAULT_COLOR[2], DEFAULT_COLOR[3] },
			angleDeg = 64,
			range = 44,
			brightness = 1.3,
		},
	}
end

function HeadlightState.createController(): Controller
	return {
		trackId = nil,
		autoEnabled = false,
	}
end

function HeadlightState.isEnabled(ctrl: Controller): boolean
	return ctrl.autoEnabled
end

function HeadlightState.onTrackChanged(ctrl: Controller, trackId: string?, env: { [string]: any }?): boolean
	ctrl.trackId = trackId
	ctrl.autoEnabled = HeadlightState.shouldAutoEnable(trackId, env)
	return ctrl.autoEnabled
end

return table.freeze(HeadlightState)
