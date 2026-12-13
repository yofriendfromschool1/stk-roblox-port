--!strict
-- src/shared/track/WeatherMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/local_player_controller.cpp:L112-L130 and
-- src/graphics/stk_particle.cpp:L144-L149, L219 (STK 1.5): the camera-attached falling weather particles.
-- Pure math: turns a track's `environment.weather` (tools/stk2rbx/track_environment.py parse_weather) into the
-- settings of one Roblox ParticleEmitter and places its box.

local WeatherMath = {}

export type WeatherDef = {
	kind: string, -- "snow" | "rain" | "ambient"
	texture: string, -- STK texture name of the particle material
	shape: string?,
	color: { number }?,
	sizeMin: number,
	sizeMax: number,
	fallSpeed: number, -- studs/s, downwards
	driftX: number?, -- studs/s
	driftZ: number?,
	spreadDeg: number?,
	rate: number, -- STK particles per second over its 150 x 150 box
	lifetime: number, -- seconds, STK maximum
	lightning: boolean?,
}

export type Plan = {
	textureName: string, -- VfxAssets key
	color: { number },
	size: number,
	sizeEnvelope: number,
	speed: number,
	spreadDeg: number,
	rate: number,
	lifetime: number,
	accelX: number,
	accelZ: number,
	driftX: number,
	driftZ: number,
	spins: boolean,
}

export type Vec = { x: number, y: number, z: number }

-- STK only creates the sky emitter above "Important only" (local_player_controller.cpp:L119).
WeatherMath.MIN_PARTICLES_LEVEL = 2

-- STK pool: rate x lifetime particles (stk_particle.cpp:L219) over a 150 x 150 box (local_player_controller.cpp:L123)
-- that starts 30 m above the kart (L127) with heights randomised over 50 m (stk_particle.cpp:L148).
local STK_BOX_M = 150
local STK_COLUMN_M = 30 + 50 / 2

-- Port choices (docs/divergences.md "Weather particles"): a smaller box that keeps STK's particles per cubic metre.
WeatherMath.BOX_STUDS = 80
WeatherMath.HEIGHT_STUDS = 20 -- box above the camera; particles live until as far below it
local LOOK_AHEAD_STUDS = 20
local MAX_LEAD_STUDS = 60

-- rain.png and stktex_fireCloud_a.png carry no license grant at rev 18627, so substitutes stand in.
local TEXTURES: { [string]: { name: string, tint: { number }? } } = {
	["snowflake.png"] = { name = "snowflake.png" },
	["rain.png"] = { name = "rain_streak_cc0.png" },
	["stktex_firecloud_a.png"] = { name = "smoke_nitro_cc0.png", tint = { 255, 190, 140 } },
}
local FALLBACK_TEXTURE = "snowflake.png"

local function positive(value: any): boolean
	return type(value) == "number" and value > 0 and value < math.huge
end

local function numberOr(value: any, fallback: number): number
	return if type(value) == "number" then value else fallback
end

-- nil when the definition cannot make falling particles.
function WeatherMath.plan(def: WeatherDef?): Plan?
	if def == nil or not (positive(def.fallSpeed) and positive(def.rate) and positive(def.lifetime)) then
		return nil
	end
	if not (positive(def.sizeMin) and positive(def.sizeMax)) then
		return nil
	end
	local density = def.rate * def.lifetime / (STK_BOX_M * STK_BOX_M * STK_COLUMN_M)
	local lifetime = 2 * WeatherMath.HEIGHT_STUDS / def.fallSpeed
	local driftX, driftZ = numberOr(def.driftX, 0), numberOr(def.driftZ, 0)
	local texture = TEXTURES[def.texture]
	return {
		textureName = if texture then texture.name else FALLBACK_TEXTURE,
		color = if texture and texture.tint then texture.tint else def.color or { 255, 255, 255 },
		size = (def.sizeMin + def.sizeMax) / 2,
		sizeEnvelope = math.abs(def.sizeMax - def.sizeMin) / 2,
		speed = def.fallSpeed,
		spreadDeg = numberOr(def.spreadDeg, 0) / 2, -- STK adds 0..angle, Roblox spreads +-SpreadAngle
		rate = density * WeatherMath.BOX_STUDS * WeatherMath.BOX_STUDS * def.fallSpeed,
		lifetime = lifetime,
		-- A level emitter box cannot launch sideways, so the drift builds up as a constant wind whose mean
		-- speed over one lifetime is STK's.
		accelX = 2 * driftX / lifetime,
		accelZ = 2 * driftZ / lifetime,
		driftX = driftX,
		driftZ = driftZ,
		spins = def.kind ~= "rain",
	}
end

function WeatherMath.isActive(def: WeatherDef?, particlesLevel: number): boolean
	return particlesLevel >= WeatherMath.MIN_PARTICLES_LEVEL and WeatherMath.plan(def) ~= nil
end

-- Centre of the emitter box: above the camera, led by its motion so particles arrive around it at speed, pushed
-- towards where it looks and back against the wind.
function WeatherMath.emitterCenter(camera: Vec, velocity: Vec, look: Vec, plan: Plan): Vec
	local fallTime = plan.lifetime / 2 -- time from the box down to eye level
	local leadX, leadZ = velocity.x * fallTime, velocity.z * fallTime
	local lead = math.sqrt(leadX * leadX + leadZ * leadZ)
	if lead > MAX_LEAD_STUDS then
		leadX, leadZ = leadX * MAX_LEAD_STUDS / lead, leadZ * MAX_LEAD_STUDS / lead
	end
	local flat = math.sqrt(look.x * look.x + look.z * look.z)
	local aheadX, aheadZ = 0, 0
	if flat > 1e-3 then
		aheadX, aheadZ = look.x / flat * LOOK_AHEAD_STUDS, look.z / flat * LOOK_AHEAD_STUDS
	end
	-- the wind's displacement by eye level: a t^2 / 2 = drift * lifetime / 4
	return {
		x = camera.x + leadX + aheadX - plan.driftX * plan.lifetime / 4,
		y = camera.y + WeatherMath.HEIGHT_STUDS,
		z = camera.z + leadZ + aheadZ - plan.driftZ * plan.lifetime / 4,
	}
end

return table.freeze(WeatherMath)
