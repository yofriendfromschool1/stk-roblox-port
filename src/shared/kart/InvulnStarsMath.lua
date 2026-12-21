--!strict
-- src/shared/kart/InvulnStarsMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/stars.hpp, src/graphics/stars.cpp:L31-L161 (STK 1.5)
-- Pure-Luau orbiting invulnerability stars math (zero Roblox APIs).
-- All positions are kart-origin space in Roblox axes (-Z forward, metres).

local FixedStep = require("../sim/FixedStep")
local ItemTuning = require("../ItemTuning")

local InvulnStarsMath = {}

InvulnStarsMath.FREQUENCY = 2 -- stars.cpp:L31
InvulnStarsMath.STAR_AMOUNT = 7 -- stars.cpp:L32
InvulnStarsMath.RADIUS = 0.7 -- stars.cpp:L33 (metres)
InvulnStarsMath.STAR_SIZE = 0.4 -- stars.cpp:L34 (metres)
InvulnStarsMath.ROTATION_PERIOD_SEC = 4.0 -- stars.cpp:L141 (one full revolution every 4 s)
InvulnStarsMath.WOBBLE_AMPLITUDE_RATIO = 0.25 -- stars.cpp:L157 (radius * 0.25)
InvulnStarsMath.WOBBLE_FREQ_RAD_PER_SEC = 4.0 -- stars.cpp:L156 (m_remaining_time * 4.0f)
InvulnStarsMath.MIN_FACTOR = 0.001 -- stars.cpp:L131
InvulnStarsMath.DEFAULT_PERIOD_SEC = ItemTuning.bomb.INVULNERABILITY_SEC -- 7.0 s (data/kart_characteristics.xml:L302)

local TWO_PI = 2.0 * math.pi
local FOUR_OVER_PI = 4.0 / math.pi

export type StarPose = {
	x: number,
	y: number,
	z: number,
	size: number,
	angleNorm: number,
}

export type StarsState = {
	enabled: boolean,
	periodSec: number,
	remainingSec: number,
	lastTicks: number,
}

export type StarsFrame = {
	visible: boolean,
	factor: number,
	radius: number,
	size: number,
	stars: { StarPose },
}

function InvulnStarsMath.createState(): StarsState
	return {
		enabled = false,
		periodSec = InvulnStarsMath.DEFAULT_PERIOD_SEC,
		remainingSec = 0.0,
		lastTicks = 0,
	}
end

function InvulnStarsMath.resetState(state: StarsState)
	state.enabled = false
	state.periodSec = InvulnStarsMath.DEFAULT_PERIOD_SEC
	state.remainingSec = 0.0
	state.lastTicks = 0
end

-- Fourier series square-wave envelope squared (stars.cpp:L122-L128):
-- rises cleanly on activation, stays near 1.0 during invulnerability, pulses/shrinks to 0 at end.
function InvulnStarsMath.computeFactor(remainingSec: number, periodSec: number): number
	if remainingSec <= 0.0 or periodSec <= 0.0 then
		return 0.0
	end
	local harmonics = math.max(1, InvulnStarsMath.FREQUENCY * math.floor(periodSec))
	local elapsed = periodSec - remainingSec
	local factor = 0.0
	local baseFreq = math.pi / periodSec
	for n = 1, harmonics do
		local k = 2.0 * n - 1.0
		factor += FOUR_OVER_PI * (math.sin(baseFreq * k * elapsed) / k)
	end
	return factor * factor
end

-- Advances render-clock smoothed invulnerability timer against authoritative fixed-step ticks.
-- Returns (active, remainingSec, periodSec).
function InvulnStarsMath.stepState(state: StarsState, invulnerableTicks: number, dt: number): (boolean, number, number)
	if invulnerableTicks <= 0 then
		InvulnStarsMath.resetState(state)
		return false, 0.0, state.periodSec
	end
	local serverRem = FixedStep.ticksToTime(invulnerableTicks)
	if not state.enabled or invulnerableTicks > state.lastTicks + 2 then
		state.enabled = true
		state.periodSec = math.max(InvulnStarsMath.DEFAULT_PERIOD_SEC, serverRem)
		state.remainingSec = serverRem
	else
		state.remainingSec = math.max(0.0, state.remainingSec - math.max(0.0, dt))
		if math.abs(state.remainingSec - serverRem) > 0.15 then
			state.remainingSec = serverRem
		end
	end
	state.lastTicks = invulnerableTicks
	if state.remainingSec <= 0.0 then
		InvulnStarsMath.resetState(state)
		return false, 0.0, state.periodSec
	end
	return true, state.remainingSec, state.periodSec
end

-- Computes all 7 star poses in Roblox kart-local metres (STK +Z forward negated to Roblox -Z).
function InvulnStarsMath.evaluate(remainingSec: number, periodSec: number, centerY: number): StarsFrame
	local factor = InvulnStarsMath.computeFactor(remainingSec, periodSec)
	if remainingSec <= 0.0 or periodSec <= 0.0 or factor <= InvulnStarsMath.MIN_FACTOR then
		return {
			visible = false,
			factor = factor,
			radius = 0.0,
			size = 0.0,
			stars = {},
		}
	end
	local radius = InvulnStarsMath.RADIUS * factor
	local size = InvulnStarsMath.STAR_SIZE * factor
	local baseAngle = (remainingSec / InvulnStarsMath.ROTATION_PERIOD_SEC)
		- math.floor(remainingSec / InvulnStarsMath.ROTATION_PERIOD_SEC)
	local invCount = 1.0 / InvulnStarsMath.STAR_AMOUNT
	local stars: { StarPose } = table.create(InvulnStarsMath.STAR_AMOUNT)
	for n = 0, InvulnStarsMath.STAR_AMOUNT - 1 do
		local angle = baseAngle + n * invCount
		angle -= math.floor(angle)
		local theta = angle * TWO_PI
		local stkX = math.cos(theta) * radius
		local stkY = math.cos(theta + remainingSec * InvulnStarsMath.WOBBLE_FREQ_RAD_PER_SEC)
			* radius
			* InvulnStarsMath.WOBBLE_AMPLITUDE_RATIO
		local stkZ = math.sin(theta) * radius
		stars[n + 1] = {
			x = stkX,
			y = centerY + stkY,
			z = -stkZ,
			size = size,
			angleNorm = angle,
		}
	end
	return {
		visible = true,
		factor = factor,
		radius = radius,
		size = size,
		stars = stars,
	}
end

return table.freeze(InvulnStarsMath)
