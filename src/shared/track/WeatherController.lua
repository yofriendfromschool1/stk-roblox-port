--!strict
-- src/shared/track/WeatherController.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- When the weather emitter exists: only while the loaded track has falling particles and Options -> Graphics ->
-- Particle effects allows them. The engine side is injected so this runs headless.

local WeatherMath = require("./WeatherMath")

export type Backend = {
	create: (plan: WeatherMath.Plan) -> () -> (), -- returns the destroy function
}

export type Controller = {
	setWeather: (def: WeatherMath.WeatherDef?) -> (),
	setParticlesLevel: (level: number) -> (),
	isRunning: () -> boolean,
}

local WeatherController = {}

function WeatherController.new(backend: Backend, particlesLevel: number): Controller
	local weather: WeatherMath.WeatherDef? = nil
	local level = particlesLevel
	local destroy: (() -> ())? = nil
	local running: WeatherMath.WeatherDef? = nil

	local function refresh()
		local wanted = if WeatherMath.isActive(weather, level) then weather else nil
		if wanted == running then
			return
		end
		if destroy ~= nil then
			destroy()
			destroy = nil
		end
		running = wanted
		if wanted ~= nil then
			destroy = backend.create(assert(WeatherMath.plan(wanted)))
		end
	end

	return {
		setWeather = function(def: WeatherMath.WeatherDef?)
			weather = def
			refresh()
		end,
		setParticlesLevel = function(newLevel: number)
			level = newLevel
			refresh()
		end,
		isRunning = function(): boolean
			return destroy ~= nil
		end,
	}
end

return WeatherController
