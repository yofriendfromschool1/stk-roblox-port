--!strict
-- tests/WeatherParticles.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Falling weather particles: when the emitter exists, and what it is set to (exporter half:
-- tools/stk2rbx/test_addon_sync.py WeatherExport).

local SnowmountainData = require("../src/shared/track/SnowmountainData")
local TempleData = require("../src/shared/track/TempleData")
local VfxAssets = require("../src/shared/vfx/VfxAssets")
local WeatherController = require("../src/shared/track/WeatherController")
local WeatherMath = require("../src/shared/track/WeatherMath")

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local snow: WeatherMath.WeatherDef = (SnowmountainData.environment :: any).weather
local rain: WeatherMath.WeatherDef = (TempleData.environment :: any).weather

local function fakeBackend()
	local log = { created = {} :: { WeatherMath.Plan }, destroyed = 0 }
	return log,
		{
			create = function(plan: WeatherMath.Plan): () -> ()
				table.insert(log.created, plan)
				return function()
					log.destroyed += 1
				end
			end,
		}
end

local tests = {}

table.insert(tests, {
	name = "weather emitter: created for a track with particles, removed when the next track has none",
	fn = function()
		local log, backend = fakeBackend()
		local weather = WeatherController.new(backend, 2)
		check(not weather.isRunning(), "nothing before a track loads")
		weather.setWeather(snow)
		weather.setWeather(snow)
		check(weather.isRunning() and #log.created == 1, "one emitter, not one per apply")
		weather.setWeather(rain)
		check(#log.created == 2 and log.destroyed == 1, "the rain track replaces the snow")
		weather.setWeather(nil)
		check(not weather.isRunning() and log.destroyed == 2, "unloaded with the track")
	end,
})

table.insert(tests, {
	name = "weather emitter: Particle effects Disabled and Important only suppress it, Enabled restores it",
	fn = function()
		local log, backend = fakeBackend()
		local weather = WeatherController.new(backend, 0)
		weather.setWeather(snow)
		check(#log.created == 0, "Disabled")
		weather.setParticlesLevel(1)
		check(#log.created == 0, "STK needs a level above 1 (local_player_controller.cpp:L119)")
		weather.setParticlesLevel(2)
		check(weather.isRunning() and #log.created == 1, "Enabled")
		weather.setParticlesLevel(0)
		check(not weather.isRunning() and log.destroyed == 1, "switched off mid race")
	end,
})

table.insert(tests, {
	name = "weather plan: snow keeps STK's fall speed, size, drift and particles per cubic metre",
	fn = function()
		local plan = assert(WeatherMath.plan(snow))
		check(plan.textureName == "snowflake.png" and VfxAssets.get(plan.textureName) ~= "", "snowflake")
		check(plan.speed == 10 and math.abs(plan.size - 0.2) < 1e-9 and plan.spins, "snow.xml")
		local stk = 1000 * 9.5 / (150 * 150 * 55)
		local box = WeatherMath.BOX_STUDS
		local ours = plan.rate * plan.lifetime / (box * box * plan.speed * plan.lifetime)
		check(math.abs(ours - stk) < 1e-9, "same density")
		check(plan.driftX == -5 and plan.driftZ == 5 and plan.accelX < 0 and plan.accelZ > 0, "wind")
		local wet = assert(WeatherMath.plan(rain))
		check(wet.textureName == "rain_streak_cc0.png" and VfxAssets.get(wet.textureName) ~= "", "rain substitute")
		check(wet.speed == 30 and not wet.spins, "rain.xml")
		check(WeatherMath.plan(nil) == nil, "no weather")
		check(WeatherMath.plan({
			kind = "snow",
			texture = "",
			sizeMin = 1,
			sizeMax = 1,
			fallSpeed = 0,
			rate = 1,
			lifetime = 1,
		}) == nil, "nothing falls")
	end,
})

table.insert(tests, {
	name = "weather box: above the camera, leads a fast kart without running away from it",
	fn = function()
		local plan = assert(WeatherMath.plan(rain))
		local still = WeatherMath.emitterCenter(
			{ x = 0, y = 5, z = 0 },
			{ x = 0, y = 0, z = 0 },
			{ x = 0, y = 0, z = -1 },
			plan
		)
		check(still.y == 5 + WeatherMath.HEIGHT_STUDS and still.x == 0 and still.z == -20, "ahead of the view")
		local fast = WeatherMath.emitterCenter(
			{ x = 0, y = 5, z = 0 },
			{ x = 0, y = 0, z = -30 },
			{ x = 0, y = 0, z = -1 },
			plan
		)
		check(fast.z < still.z and fast.z >= still.z - 60, "lead is capped")
	end,
})

return tests
