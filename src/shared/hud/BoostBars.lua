--!strict
-- src/shared/hud/BoostBars.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart addition, not an STK port (docs/divergences.md "Boost bars"): STK 1.5 race_gui.cpp draws only the
-- speedometer, nitro gauge and rank digit, so there is no upstream skid / zipper meter to cite. Every number the
-- bars show is read from the ported physics state instead of being invented here:
--   * skid charge  : KartTelemetry.skidTimeSec while skidding.cpp is in SKID_ACCUMULATE_*; tier thresholds are
--                    KartTuning.skid.timeTillBonus = {1.0 s, 3.0 s} (data/kart_characteristics.xml:L171);
--   * skid boost   : MaxSpeed "SKIDDING" (tier 1) / "RED_SKIDDING" (tier 2) increase, duration bonusTime
--                    {3.0 s, 4.0 s} (kart_characteristics.xml:L172, skidding.cpp:L556-L559). Each tier drains
--                    against its own FIXED duration, so the drain speed never depends on how the bar got there;
--   * nitro        : NOT the tank. It fills while the nitro is burning (Nitro.state.active, kart.cpp:L2244-L2302) and,
--                    once the burn stops, drains with the exact remaining NITRO MaxSpeed increase (duration + fade-out,
--                    max_speed.cpp:L216-L218) against the fixed profile reference duration + fadeOutTime;
--   * zipper       : MaxSpeed "ZIPPER" increase duration (floor zippers, zipper powerup).
-- Spamming the drift button used to restart the skid drain against its remaining ticks (a shrinking denominator, so
-- it drained faster); the physics already matches skidding.cpp (a release re-arms the category to its full bonusTime),
-- only the HUD scale was wrong.
-- Pure Luau, display only: the server never reads it.

local KartTuning = require("../KartTuning")
local KartGfxConfig = require("../kart/KartGfxConfig")
local FixedStep = require("../sim/FixedStep")

export type Rgb = { number }

export type SkidBar = {
	fraction: number, -- 0..1 displayed fill: the larger of the charge and the boost drain
	tier: number, -- 0..2 colour tier of whichever of the two is displayed
	phase: string, -- "idle" | "charge" | "boost" (what the displayed fill currently is)
	charge: number, -- 0..1 live charge (skidTime / 3 s); decays at RELEASE_DRAIN_PER_SEC once the drift ends
	chargeTier: number,
	boost: number, -- 0..1 remaining boost over its fixed tier duration
	boostTier: number,
}

export type ZipperBar = {
	fraction: number,
	peakTicks: number,
	lastTicks: number,
}

export type NitroBar = {
	fraction: number, -- 0 idle; fills while burning; then the remaining speed-boost tail
	active: boolean, -- fraction > 0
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
	nitroActive: boolean, -- Nitro.state.active: burning this frame
	nitroBoostTicksLeft: number, -- MaxSpeed.getSpeedIncreaseRemainingTicks(.., "NITRO"): duration + fade-out left
	nitroRefSec: number, -- fixed tail reference: profile.nitro.duration + profile.nitro.fadeOutTime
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
BoostBars.ZIPPER_COLOR = { 70, 230, 170 }

-- Charge fills to the tier 2 threshold; the tier 1 threshold is a marker at this fraction of the track.
BoostBars.TIER1_SEC = KartTuning.skid.timeTillBonus[1]
BoostBars.TIER2_SEC = KartTuning.skid.timeTillBonus[2]
BoostBars.TIER1_MARK = BoostBars.TIER1_SEC / BoostBars.TIER2_SEC
-- A drift released below tier 1 has no boost; its charge drains to empty at this rate (fraction per second).
BoostBars.RELEASE_DRAIN_PER_SEC = 4.0
-- Boost drain references (physics ticks): tier 1 = 3.0 s, tier 2 = 4.0 s (skidding.cpp:L558 time2Ticks(bonus_time)).
BoostBars.SKID_BOOST_TICKS = {
	FixedStep.timeToTicks(KartTuning.skid.bonusTime[1]),
	FixedStep.timeToTicks(KartTuning.skid.bonusTime[2]),
} :: { number }
-- Nitro fills at a fixed rate while burning and is full after the committed minimum burn (kart_properties.cpp:L102,
-- 64 ticks), so every burn starts its tail drain from 1.0 and the tail is then exactly the remaining boost.
BoostBars.NITRO_BURN_FILL_SEC = KartTuning.nitro.minConsumptionTicks * FixedStep.FIXED_DT

function BoostBars.new(): State
	return {
		skid = { fraction = 0, tier = 0, phase = "idle", charge = 0, chargeTier = 0, boost = 0, boostTier = 0 },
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

-- Zipper drain tracking (its duration varies per source, so no single fixed length): a rise in the remaining ticks is
-- a new activation (a fresh hit), so the bar jumps to full and the new length becomes the reference; otherwise
-- remaining / reference drains linearly.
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
	local step = math.max(dt, 0)

	-- Skid charge: live while drifting, otherwise a below-tier-1 remnant decays at a fixed rate.
	local skid = state.skid
	local skidding = BoostBars.isSkidding(input.skidState)
	if skidding then
		skid.charge = math.clamp(input.skidTimeSec / BoostBars.TIER2_SEC, 0, 1)
		skid.chargeTier = math.clamp(input.skidTier, 0, 2)
	else
		skid.charge = math.max(0, skid.charge - BoostBars.RELEASE_DRAIN_PER_SEC * step)
		if skid.charge <= 0 then
			skid.chargeTier = 0
		end
	end

	-- Skid boost: remaining ticks over the tier's fixed duration. Independent of the charge, so a new drift (or a
	-- tap below tier 1) neither restarts nor speeds it up.
	local ticksLeft, boostTier = input.skidBoostTicksLeft, 1
	if input.redSkidBoostTicksLeft > 0 and input.redSkidBoostTicksLeft >= ticksLeft then
		ticksLeft, boostTier = input.redSkidBoostTicksLeft, 2
	end
	if ticksLeft > 0 then
		skid.boost = math.clamp(ticksLeft / BoostBars.SKID_BOOST_TICKS[boostTier], 0, 1)
		skid.boostTier = boostTier
	else
		skid.boost, skid.boostTier = 0, 0
	end

	-- The bar shows the larger of the two: an active boost keeps draining until a new charge passes it.
	if skid.boost > 0 and skid.boost >= skid.charge then
		skid.fraction, skid.tier, skid.phase = skid.boost, skid.boostTier, "boost"
	elseif skid.charge > 0 then
		skid.fraction, skid.tier = skid.charge, skid.chargeTier
		skid.phase = if skidding then "charge" else "idle"
	else
		skid.fraction, skid.tier, skid.phase = 0, 0, "idle"
	end

	-- Nitro: empty when idle, fills while burning, then follows the remaining speed boost over a fixed reference.
	local nitro = state.nitro
	if input.nitroActive then
		nitro.fraction = math.min(1, nitro.fraction + step / BoostBars.NITRO_BURN_FILL_SEC)
	else
		-- Not burning: exactly the remaining speed boost (0 when idle) over the fixed reference, never a function of
		-- where the fill stopped, so the drain speed is the same for every burn.
		nitro.fraction = if input.nitroRefSec > 0
			then math.clamp(FixedStep.ticksToTime(input.nitroBoostTicksLeft) / input.nitroRefSec, 0, 1)
			else 0
	end
	nitro.active = nitro.fraction > 0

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
			color = BoostBars.NITRO_COLOR_ACTIVE,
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
