--!strict
-- src/shared/hud/BoostBars.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart addition, not an STK port (docs/divergences.md "Boost bars"): STK 1.5 race_gui.cpp draws only the
-- speedometer, nitro gauge and rank digit, so there is no upstream skid / zipper meter to cite. Every number the
-- bars show is read from the ported physics state instead of being invented here:
--   * skid charge  : KartTelemetry.skidTimeSec while skidding.cpp is in SKID_ACCUMULATE_*; tier thresholds are
--                    KartTuning.skid.timeTillBonus = {1.0 s, 3.0 s} (data/kart_characteristics.xml:L171);
--   * skid boost   : MaxSpeed "SKIDDING" (tier 1) / "RED_SKIDDING" (tier 2) increase, duration bonusTime
--                    {3.0 s, 4.0 s} (kart_characteristics.xml:L172, skidding.cpp:L556-L559);
--   * nitro        : Nitro tank energy / max (kart.cpp:L2244-L2302) and the NITRO MaxSpeed increase;
--   * zipper       : MaxSpeed "ZIPPER" increase duration (floor zippers, zipper powerup).
-- Pure Luau, display only: the server never reads it.

local KartTuning = require("../KartTuning")
local KartGfxConfig = require("../kart/KartGfxConfig")

export type Rgb = { number }

export type SkidBar = {
	fraction: number, -- 0..1 displayed fill
	tier: number, -- 0..2 colour tier (kept through the post-release drain)
	phase: string, -- "idle" | "charge" | "boost"
	peakTicks: number, -- boost length (physics ticks) the drain is measured against
	lastTicks: number,
}

export type ZipperBar = {
	fraction: number,
	peakTicks: number,
	lastTicks: number,
}

export type NitroBar = {
	fraction: number,
	active: boolean, -- burning, or the NITRO speed increase is still running (incl. its fade-out)
}

export type State = {
	skid: SkidBar,
	nitro: NitroBar,
	zipper: ZipperBar,
}

export type StepInput = {
	skidState: string,
	skidTimeSec: number,
	skidTier: number,
	skidBoostTicksLeft: number, -- MaxSpeed.getSpeedIncreaseTicksLeft(.., "SKIDDING"); -1 when inactive
	redSkidBoostTicksLeft: number, -- ... "RED_SKIDDING"
	nitroEnergy: number,
	nitroMaxEnergy: number,
	nitroActive: boolean,
	nitroBoostActive: boolean,
	zipperTicksLeft: number, -- ... "ZIPPER"
}

export type Row = {
	key: string,
	label: string,
	fraction: number,
	color: Rgb,
	active: boolean,
}

local BoostBars = {}

BoostBars.ROW_KEYS = { "skid", "nitro", "zipper" }
BoostBars.ROW_LABELS = { skid = "SKID", nitro = "NITRO", zipper = "ZIPPER" } :: { [string]: string }

-- Skid fill colours (sRGB 0..255): white while below tier 1, then the STK skid-light colours
-- (KartGfxConfig.lights.skid1 = 1.0, 0.6, 0.0 -> orange; skid2 = 1.0, 0.1, 0.0 -> red; kart_gfx.cpp skid lights).
local function lightRgb(c: { number }): Rgb
	return { math.floor(c[1] * 255 + 0.5), math.floor(c[2] * 255 + 0.5), math.floor(c[3] * 255 + 0.5) }
end
BoostBars.SKID_COLORS = {
	[0] = { 255, 255, 255 },
	[1] = lightRgb(KartGfxConfig.lights.skid1.color),
	[2] = lightRgb(KartGfxConfig.lights.skid2.color),
} :: { [number]: Rgb }
BoostBars.NITRO_COLOR_ACTIVE = { 70, 190, 255 }
BoostBars.NITRO_COLOR_IDLE = { 45, 120, 190 }
BoostBars.ZIPPER_COLOR = { 70, 230, 170 }

-- Charge fills to the tier 2 threshold; the tier 1 threshold is a marker at this fraction of the track.
BoostBars.TIER1_SEC = KartTuning.skid.timeTillBonus[1]
BoostBars.TIER2_SEC = KartTuning.skid.timeTillBonus[2]
BoostBars.TIER1_MARK = BoostBars.TIER1_SEC / BoostBars.TIER2_SEC
-- A drift released below tier 1 has no boost; its charge drains to empty at this rate (fraction per second).
BoostBars.RELEASE_DRAIN_PER_SEC = 4.0

function BoostBars.new(): State
	return {
		skid = { fraction = 0, tier = 0, phase = "idle", peakTicks = 0, lastTicks = 0 },
		nitro = { fraction = 0, active = false },
		zipper = { fraction = 0, peakTicks = 0, lastTicks = 0 },
	}
end

function BoostBars.reset(state: State)
	local fresh = BoostBars.new()
	state.skid, state.nitro, state.zipper = fresh.skid, fresh.nitro, fresh.zipper
end

-- The accumulating states of the drift: this is when the skid charge (and so the release boost) builds.
function BoostBars.isSkidding(skidState: string): boolean
	return skidState == "SKID_ACCUMULATE_LEFT" or skidState == "SKID_ACCUMULATE_RIGHT"
end

-- Boost drain tracking: a rise in the remaining ticks is a new activation (a fresh zipper, a new release), so the
-- bar jumps to full and the new length becomes the reference; otherwise remaining / reference drains linearly.
local function drain(peak: number, last: number, ticksLeft: number): (number, number, number)
	if ticksLeft <= 0 then
		return 0, 0, 0
	end
	if peak <= 0 or ticksLeft > last then
		peak = ticksLeft
	end
	return math.clamp(ticksLeft / peak, 0, 1), peak, ticksLeft
end

function BoostBars.step(state: State, dt: number, input: StepInput)
	-- Skid: charge -> release boost -> empty.
	local skid = state.skid
	if BoostBars.isSkidding(input.skidState) then
		skid.phase = "charge"
		skid.tier = math.clamp(input.skidTier, 0, 2)
		skid.fraction = math.clamp(input.skidTimeSec / BoostBars.TIER2_SEC, 0, 1)
		skid.peakTicks, skid.lastTicks = 0, 0
	else
		local ticksLeft, tier = input.skidBoostTicksLeft, 1
		if input.redSkidBoostTicksLeft > 0 and input.redSkidBoostTicksLeft >= ticksLeft then
			ticksLeft, tier = input.redSkidBoostTicksLeft, 2
		end
		if ticksLeft > 0 then
			skid.phase = "boost"
			skid.tier = tier
			skid.fraction, skid.peakTicks, skid.lastTicks = drain(skid.peakTicks, skid.lastTicks, ticksLeft)
		else
			skid.phase = "idle"
			skid.peakTicks, skid.lastTicks = 0, 0
			skid.fraction = math.max(0, skid.fraction - BoostBars.RELEASE_DRAIN_PER_SEC * math.max(dt, 0))
			if skid.fraction <= 0 then
				skid.tier = 0
			end
		end
	end

	-- Nitro: the tank (fills on bottle pickup, drains while burning); brighter while the boost is running.
	local nitro = state.nitro
	nitro.fraction = if input.nitroMaxEnergy > 0 then math.clamp(input.nitroEnergy / input.nitroMaxEnergy, 0, 1) else 0
	nitro.active = input.nitroActive or input.nitroBoostActive

	-- Zipper: full on activation, then the remaining boost duration.
	local zipper = state.zipper
	zipper.fraction, zipper.peakTicks, zipper.lastTicks =
		drain(zipper.peakTicks, zipper.lastTicks, input.zipperTicksLeft)
end

function BoostBars.skidColor(state: State): Rgb
	return BoostBars.SKID_COLORS[state.skid.tier] or BoostBars.SKID_COLORS[0]
end

function BoostBars.rows(state: State): { Row }
	return {
		{
			key = "skid",
			label = BoostBars.ROW_LABELS.skid,
			fraction = state.skid.fraction,
			color = BoostBars.skidColor(state),
			active = state.skid.fraction > 0,
		},
		{
			key = "nitro",
			label = BoostBars.ROW_LABELS.nitro,
			fraction = state.nitro.fraction,
			color = if state.nitro.active then BoostBars.NITRO_COLOR_ACTIVE else BoostBars.NITRO_COLOR_IDLE,
			active = state.nitro.active,
		},
		{
			key = "zipper",
			label = BoostBars.ROW_LABELS.zipper,
			fraction = state.zipper.fraction,
			color = BoostBars.ZIPPER_COLOR,
			active = state.zipper.fraction > 0,
		},
	}
end

return BoostBars
