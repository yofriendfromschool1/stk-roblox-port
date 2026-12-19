--!strict
-- src/shared/hud/BoostStats.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart addition, not an STK port (docs/divergences.md "Boost stats panel"): upstream STK 1.5 has no per-use
-- nitro / skid / zipper statistics HUD (race_gui.cpp draws only the speedometer, nitro gauge and rank digit).
-- Inputs mirror what the HUD already shows: the nitro gauge flag (kart.cpp Nitro::isActive, KartTelemetry.nitroActive),
-- the skidding state machine (skidding.cpp SKID_ACCUMULATE_*, KartTelemetry.skidState / skidTier) and the ZIPPER
-- max-speed increase (max_speed.cpp, MaxSpeed.isSpeedIncreaseActive "ZIPPER").
-- Pure Luau, display only: the server never reads it.

export type Counter = {
	totalSec: number, -- time spent in this boost since the race began
	lastSec: number, -- duration of the most recent use (still growing while it is active)
	currentSec: number, -- length of the use in progress (0 when idle)
	uses: number, -- how many separate uses began
	active: boolean,
}

export type SkidCounter = Counter & {
	lastTier: number, -- highest drift tier (0..3) reached in the most recent skid
	currentTier: number,
}

export type State = {
	nitro: Counter,
	skid: SkidCounter,
	zipper: Counter,
}

export type StepInput = {
	running: boolean, -- false while paused, finished or otherwise not driving: nothing accumulates
	nitroActive: boolean,
	skidState: string,
	skidTier: number,
	zipperActive: boolean,
}

export type Row = {
	key: string,
	label: string,
	totalText: string,
	lastText: string,
	active: boolean,
}

local BoostStats = {}

-- Row colours (sRGB 0..255): nitro blue, skid orange, zipper green.
BoostStats.COLORS = {
	nitro = { 90, 170, 255 },
	skid = { 255, 170, 50 },
	zipper = { 110, 230, 120 },
} :: { [string]: { number } }

BoostStats.ROW_KEYS = { "nitro", "skid", "zipper" }
BoostStats.ROW_LABELS = { nitro = "NITRO", skid = "SKID", zipper = "ZIPPER" } :: { [string]: string }

local function newCounter(): Counter
	return { totalSec = 0.0, lastSec = 0.0, currentSec = 0.0, uses = 0, active = false }
end

function BoostStats.new(): State
	local skid = newCounter() :: any
	skid.lastTier = 0
	skid.currentTier = 0
	return { nitro = newCounter(), skid = skid :: SkidCounter, zipper = newCounter() }
end

-- A new race (or a kart reset) starts every counter from zero.
function BoostStats.reset(state: State)
	local fresh = BoostStats.new()
	state.nitro, state.skid, state.zipper = fresh.nitro, fresh.skid, fresh.zipper
end

-- Time in the accumulating states of the drift: this is when the skid charge (and so the release boost) builds.
function BoostStats.isSkidding(skidState: string): boolean
	return skidState == "SKID_ACCUMULATE_LEFT" or skidState == "SKID_ACCUMULATE_RIGHT"
end

local function advance(c: Counter, active: boolean, dt: number): boolean
	local began = false
	if active then
		if not c.active then
			c.active = true
			c.currentSec = 0.0
			c.uses += 1
			began = true
		end
		c.currentSec += dt
		c.totalSec += dt
		c.lastSec = c.currentSec
	elseif c.active then
		c.active = false
		c.currentSec = 0.0
	end
	return began
end

function BoostStats.step(state: State, dt: number, input: StepInput)
	if not input.running or dt <= 0 then
		return
	end
	advance(state.nitro, input.nitroActive, dt)
	local skidding = BoostStats.isSkidding(input.skidState)
	local skid = state.skid
	if advance(skid, skidding, dt) then
		skid.currentTier = 0
		skid.lastTier = 0
	end
	if skidding then
		skid.currentTier = math.max(skid.currentTier, input.skidTier)
		skid.lastTier = skid.currentTier
	end
	advance(state.zipper, input.zipperActive, dt)
end

local function seconds(value: number): string
	if value >= 100 then
		return string.format("%.0fs", value)
	end
	return string.format("%.1fs", value)
end

-- Text for the three panel rows, e.g. { NITRO  12.4s  last 1.8s x3 }.
function BoostStats.rows(state: State): { Row }
	local rows: { Row } = {}
	for _, key in BoostStats.ROW_KEYS do
		local c: Counter = (state :: any)[key]
		local last = if c.uses > 0 then seconds(c.lastSec) else "-"
		if key == "skid" and c.uses > 0 and (c :: SkidCounter).lastTier > 0 then
			last ..= " T" .. tostring((c :: SkidCounter).lastTier)
		end
		table.insert(rows, {
			key = key,
			label = BoostStats.ROW_LABELS[key],
			totalText = seconds(c.totalSec) .. (if c.uses > 0 then " x" .. tostring(c.uses) else ""),
			lastText = last,
			active = c.active,
		})
	end
	return rows
end

return BoostStats
