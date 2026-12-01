--!strict
-- src/shared/net/SkidVisualSmoothing.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/skidding.cpp:L123-L139, L314-L319 and src/karts/skidding.hpp:L120-L128
-- (STK 1.5): after a server correction changes the visual skid rotation, blend to the new value
-- over the kart's time-full-steer instead of snapping. Pure Luau (zero Roblox API).

local Math3D = require("../sim/Math3D")

export type State = {
	previous: number, -- m_prev_visual_rotation
	duration: number, -- m_smoothing_time, s
	progress: number, -- m_smoothing_dt, negative when idle
}

local SkidVisualSmoothing = {}

SkidVisualSmoothing.MIN_DIFFERENCE = 0.1 -- skidding.cpp:L132 (radians)

function SkidVisualSmoothing.new(): State
	return { previous = 0.0, duration = 0.0, progress = -1.0 }
end

function SkidVisualSmoothing.reset(state: State): ()
	state.previous = 0.0
	state.duration = 0.0
	state.progress = -1.0
end

-- Drawn skid rotation for the simulated value `visual`.
function SkidVisualSmoothing.get(state: State, visual: number): number
	if state.progress >= 0.0 then
		return state.progress * visual + (1.0 - state.progress) * state.previous
	end
	return visual
end

-- Call before a correction, with the old simulated value.
function SkidVisualSmoothing.prepare(state: State, visual: number): ()
	state.previous = SkidVisualSmoothing.get(state, visual)
end

-- Call after a correction, with the corrected value.
function SkidVisualSmoothing.check(state: State, visual: number, timeFullSteer: { { number } }): ()
	local difference = math.abs(state.previous - visual)
	if difference > SkidVisualSmoothing.MIN_DIFFERENCE then
		state.duration = Math3D.evalPiecewiseLinear(timeFullSteer, difference)
		state.progress = 0.0
	else
		state.progress = -1.0
	end
end

-- STK advances this on physics ticks; render dt is the same in continuous time.
function SkidVisualSmoothing.advance(state: State, dt: number): ()
	if state.progress >= 0.0 then
		state.progress += dt / state.duration
		if state.progress > 1.0 then
			state.progress = -1.0
		end
	end
end

return table.freeze(SkidVisualSmoothing)
