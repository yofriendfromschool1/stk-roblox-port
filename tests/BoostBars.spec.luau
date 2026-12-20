--!strict
-- tests/BoostBars.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Skid / nitro / zipper bars: fill fractions, tier colours (white -> orange -> red), drain-to-empty after release or
-- activation, the panel rect and the Options toggle.

local BoostBars = require("../src/shared/hud/BoostBars")
local FixedStep = require("../src/shared/sim/FixedStep")
local KartTuning = require("../src/shared/KartTuning")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local RaceHudMath = require("../src/shared/hud/RaceHudMath")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local Nitro = require("../src/shared/kart/Nitro")
local Skidding = require("../src/shared/kart/Skidding")

local function assertEqual(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end

local function assertNear(actual: number, expected: number, eps: number, label: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.4f +/- %.4f, got %.4f", label, expected, eps, actual), 2)
	end
end

local function assertColor(actual: BoostBars.Rgb, expected: BoostBars.Rgb, label: string)
	for i = 1, 3 do
		assertEqual(actual[i], expected[i], label .. " channel " .. tostring(i))
	end
end

local TICK = FixedStep.FIXED_DT
local NITRO_REF_SEC = KartTuning.nitro.duration + KartTuning.nitro.fadeOutTime

local function input(overrides: { [string]: any }?): BoostBars.StepInput
	local s: any = {
		skidState = "SKID_NONE",
		skidTimeSec = 0,
		skidTier = 0,
		skidBoostTicksLeft = -1,
		redSkidBoostTicksLeft = -1,
		nitroActive = false,
		nitroBoostTicksLeft = 0,
		nitroRefSec = NITRO_REF_SEC,
		zipperTicksLeft = -1,
	}
	for k, v in overrides or {} do
		s[k] = v
	end
	return s
end

-- A charging frame the way the solver reports it: tier comes from Skidding.getSkidBonus on the tick count.
local function charge(state: BoostBars.State, seconds: number)
	local ticks = FixedStep.timeToTicks(seconds)
	local tier = Skidding.getSkidBonus(ticks)
	BoostBars.step(
		state,
		TICK,
		input({ skidState = "SKID_ACCUMULATE_LEFT", skidTimeSec = FixedStep.ticksToTime(ticks), skidTier = tier })
	)
end

local tests = {}

table.insert(tests, {
	name = "skid tier thresholds and colours come from the ported tuning: white, then orange at 1 s, red at 3 s",
	fn = function()
		assertEqual(BoostBars.TIER1_SEC, KartTuning.skid.timeTillBonus[1], "tier 1 threshold")
		assertEqual(BoostBars.TIER2_SEC, KartTuning.skid.timeTillBonus[2], "tier 2 threshold")
		assertEqual(BoostBars.TIER1_SEC, 1.0, "tier 1 is 1.0 s")
		assertEqual(BoostBars.TIER2_SEC, 3.0, "tier 2 is 3.0 s")
		assertColor(BoostBars.SKID_COLORS[0], { 255, 255, 255 }, "below tier 1")
		assertColor(BoostBars.SKID_COLORS[1], { 255, 153, 0 }, "tier 1 (skid1 light)")
		assertColor(BoostBars.SKID_COLORS[2], { 255, 26, 0 }, "tier 2 (skid2 light)")

		local s = BoostBars.new()
		charge(s, 0.5)
		assertNear(s.skid.fraction, 0.5 / 3.0, 0.005, "0.5 s fill")
		assertColor(BoostBars.skidColor(s), { 255, 255, 255 }, "0.5 s is white")
		charge(s, 1.0)
		assertColor(BoostBars.skidColor(s), { 255, 255, 255 }, "exactly 1.0 s is still tier 0 upstream")
		charge(s, 1.5)
		assertNear(s.skid.fraction, 0.5, 0.005, "1.5 s fill")
		assertColor(BoostBars.skidColor(s), { 255, 153, 0 }, "1.5 s is orange")
		charge(s, 3.0)
		assertColor(BoostBars.skidColor(s), { 255, 153, 0 }, "exactly 3.0 s is still tier 1 upstream")
		charge(s, 3.5)
		assertEqual(s.skid.fraction, 1.0, "past tier 2 the bar is full")
		assertColor(BoostBars.skidColor(s), { 255, 26, 0 }, "3.5 s is red")
		assertEqual(s.skid.phase, "charge", "charging phase")
		assertNear(BoostBars.TIER1_MARK, 1 / 3, 1e-9, "tier 1 marker position")
	end,
})

table.insert(tests, {
	name = "a released tier 1 / tier 2 drift drains from full to empty over its exact boost time, keeping its colour",
	fn = function()
		for tierIndex = 1, 2 do
			local bonusTicks = FixedStep.timeToTicks(KartTuning.skid.bonusTime[tierIndex])
			local cat: MaxSpeed.SpeedIncreaseCategory = if tierIndex == 1 then "SKIDDING" else "RED_SKIDDING"
			local ms = MaxSpeed.new(20)
			local s = BoostBars.new()
			charge(s, if tierIndex == 1 then 2.0 else 3.5)
			MaxSpeed.increaseMaxSpeed(ms, cat, 4.5, 250, bonusTicks, FixedStep.timeToTicks(1.0))
			local previous = 2.0
			local sawHalf = false
			for tick = 1, bonusTicks + 10 do
				MaxSpeed.update(ms, 1, true)
				BoostBars.step(
					s,
					TICK,
					input({
						skidBoostTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(ms, "SKIDDING"),
						redSkidBoostTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(ms, "RED_SKIDDING"),
					})
				)
				assertEqual(s.skid.fraction <= previous, true, "never refills during the drain, tick " .. tick)
				previous = s.skid.fraction
				if s.skid.fraction > 0 then
					assertColor(
						BoostBars.skidColor(s),
						BoostBars.SKID_COLORS[tierIndex],
						"tier colour kept, tick " .. tick
					)
					assertEqual(s.skid.phase, "boost", "boost phase")
				end
				if tick == bonusTicks // 2 then
					assertNear(s.skid.fraction, 0.5, 0.02, "halfway through the boost")
					sawHalf = true
				end
			end
			assertEqual(sawHalf, true, "halfway sampled")
			assertEqual(s.skid.fraction, 0, "empty when the boost ends (tier " .. tierIndex .. ")")
			assertEqual(s.skid.tier, 0, "colour resets with the empty bar")
			assertEqual(s.skid.phase, "idle", "idle after the boost")
		end
	end,
})

table.insert(tests, {
	name = "a drift released below tier 1 drains its charge smoothly to empty without a boost",
	fn = function()
		local s = BoostBars.new()
		charge(s, 0.9)
		local start = s.skid.fraction
		assertEqual(start > 0.2, true, "charged")
		local previous = start
		local ticks = 0
		while s.skid.fraction > 0 and ticks < 600 do
			BoostBars.step(s, TICK, input())
			assertEqual(s.skid.fraction <= previous, true, "monotonic drain")
			previous = s.skid.fraction
			ticks += 1
		end
		assertEqual(s.skid.fraction, 0, "empty")
		assertEqual(ticks > 5, true, "drains over several frames, not a snap")
		assertEqual(ticks * TICK <= start / BoostBars.RELEASE_DRAIN_PER_SEC + 0.05, true, "bounded drain time")
	end,
})

table.insert(tests, {
	name = "zipper bar jumps to full on each activation and drains to empty over the boost duration",
	fn = function()
		local ms = MaxSpeed.new(20)
		local s = BoostBars.new()
		BoostBars.step(s, TICK, input())
		assertEqual(s.zipper.fraction, 0, "idle is empty")
		local zipTicks = FixedStep.timeToTicks(KartTuning.zipper.duration)
		MaxSpeed.increaseMaxSpeed(ms, "ZIPPER", 15, 250, zipTicks, FixedStep.timeToTicks(KartTuning.zipper.fadeOutTime))
		local function frame()
			MaxSpeed.update(ms, 1, true)
			BoostBars.step(s, TICK, input({ zipperTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(ms, "ZIPPER") }))
		end
		frame()
		assertNear(s.zipper.fraction, 1.0, 0.01, "jumps to full on activation")
		for _ = 1, zipTicks // 2 do
			frame()
		end
		assertNear(s.zipper.fraction, 0.5, 0.02, "half drained after half the duration")
		-- A second zipper while draining (longer than what is left): back to full, measured against the new duration.
		local rehitTicks = zipTicks * 3 // 4
		MaxSpeed.increaseMaxSpeed(ms, "ZIPPER", 15, 250, rehitTicks, FixedStep.timeToTicks(1.0))
		frame()
		assertNear(s.zipper.fraction, 1.0, 0.01, "re-hit refills")
		for _ = 1, rehitTicks // 2 do
			frame()
		end
		assertNear(s.zipper.fraction, 0.5, 0.03, "drains against the new duration")
		for _ = 1, zipTicks do
			frame()
		end
		assertEqual(s.zipper.fraction, 0, "empty at the end, through the fade-out too")
		assertEqual(s.zipper.peakTicks, 0, "reference cleared")
		assertColor(BoostBars.rows(s)[3].color, BoostBars.ZIPPER_COLOR, "zipper has its own colour")
	end,
})

local NITRO_CFG: any = {
	engineForce = KartTuning.nitro.engineForce,
	engineMult = KartTuning.nitro.engineMult,
	consumptionPerTick = KartTuning.nitro.consumption * TICK,
	smallContainer = KartTuning.nitro.smallContainer,
	bigContainer = KartTuning.nitro.bigContainer,
	maxSpeedIncrease = KartTuning.nitro.maxSpeedIncrease,
	duration = KartTuning.nitro.duration,
	fadeOutTime = KartTuning.nitro.fadeOutTime,
	max = KartTuning.nitro.max,
	minConsumptionTicks = KartTuning.nitro.minConsumptionTicks,
}

-- One physics tick of the real nitro + MaxSpeed port, then one HUD frame (the way GreyboxKartClient feeds it).
type NitroRig = { nitro: Nitro.NitroState, ms: MaxSpeed.MaxSpeedState, bars: BoostBars.State }
local function newNitroRig(energy: number): NitroRig
	local nitro = Nitro.new(KartTuning.nitro.max)
	Nitro.collect(nitro, energy)
	return { nitro = nitro, ms = MaxSpeed.new(20), bars = BoostBars.new() }
end
local function nitroTick(rig: NitroRig, held: boolean)
	Nitro.update(rig.nitro, NITRO_CFG, rig.ms, 1, held, true)
	MaxSpeed.update(rig.ms, 1, true)
	BoostBars.step(
		rig.bars,
		TICK,
		input({
			nitroActive = rig.nitro.active,
			nitroBoostTicksLeft = MaxSpeed.getSpeedIncreaseRemainingTicks(rig.ms, "NITRO"),
		})
	)
end

table.insert(tests, {
	name = "nitro bar is empty while idle with a full tank, then fills only while the nitro is burning",
	fn = function()
		local rig = newNitroRig(KartTuning.nitro.max)
		for _ = 1, 60 do
			nitroTick(rig, false)
		end
		assertEqual(rig.nitro.energy, KartTuning.nitro.max, "tank untouched")
		assertEqual(rig.bars.nitro.fraction, 0, "full tank is NOT shown")
		assertEqual(rig.bars.nitro.active, false, "idle")
		local previous = 0
		local fullAt = -1
		for tick = 1, FixedStep.timeToTicks(1.0) do
			nitroTick(rig, true)
			assertEqual(rig.bars.nitro.fraction >= previous, true, "fills monotonically, tick " .. tick)
			previous = rig.bars.nitro.fraction
			if fullAt < 0 and previous >= 1.0 then
				fullAt = tick
			end
		end
		assertEqual(rig.bars.nitro.active, true, "burning")
		assertEqual(rig.bars.nitro.fraction, 1.0, "capped at 1.0")
		assertEqual(math.abs(fullAt - KartTuning.nitro.minConsumptionTicks) <= 1, true, "full after the minimum burn")
		assertColor(BoostBars.rows(rig.bars)[2].color, BoostBars.NITRO_COLOR_ACTIVE, "bright active colour")
		assertNear(BoostBars.NITRO_BURN_FILL_SEC, 64 / 120, 1e-9, "burn fill scale is the 64 tick minimum burn")
	end,
})

table.insert(tests, {
	name = "nitro bar drains over the exact remaining speed boost (duration + fade-out) after the burn stops",
	fn = function()
		local rig = newNitroRig(KartTuning.nitro.max)
		for _ = 1, FixedStep.timeToTicks(1.0) do
			nitroTick(rig, true)
		end
		-- Release: the committed minimum burn is long over, so the next tick stops burning.
		nitroTick(rig, false)
		assertEqual(rig.nitro.active, false, "burn stopped")
		local previous = rig.bars.nitro.fraction
		assertNear(previous, 1.0, 0.01, "tail starts from full")
		local tailTicks = 0
		local sawHalf = false
		while rig.bars.nitro.fraction > 0 and tailTicks < 2000 do
			nitroTick(rig, false)
			tailTicks += 1
			local f = rig.bars.nitro.fraction
			assertEqual(f <= previous, true, "monotonic drain, tail tick " .. tailTicks)
			local remaining = MaxSpeed.getSpeedIncreaseRemainingTicks(rig.ms, "NITRO")
			assertNear(
				f,
				math.clamp(FixedStep.ticksToTime(remaining) / NITRO_REF_SEC, 0, 1),
				1e-9,
				"exact remaining boost"
			)
			previous = f
			if not sawHalf and f <= 0.5 then
				sawHalf = true
				assertNear(tailTicks * TICK, NITRO_REF_SEC / 2, 0.05, "half drained after half the fixed reference")
			end
		end
		assertEqual(sawHalf, true, "passed halfway")
		assertNear((tailTicks + 1) * TICK, NITRO_REF_SEC, 0.05, "empty when the boost ends (1.0 s + 2.4 s fade-out)")
		assertEqual(MaxSpeed.isSpeedIncreaseActive(rig.ms, "NITRO"), false, "the speed boost really ended")
		for _ = 1, 120 do
			nitroTick(rig, false)
		end
		assertEqual(rig.bars.nitro.fraction, 0, "stays empty afterwards")
		assertEqual(rig.bars.nitro.active, false, "inactive")
	end,
})

table.insert(tests, {
	name = "an emptied tank drains the nitro tail at the same fixed rate; re-burning mid-tail never speeds it up",
	fn = function()
		-- Only 0.2 s worth of fuel: the burn ends by itself, the speed boost tail keeps running.
		local rig = newNitroRig(0.2)
		local guard = 0
		repeat
			nitroTick(rig, true)
			guard += 1
		until not rig.nitro.active or guard > 600
		assertEqual(rig.nitro.active, false, "tank emptied")
		assertEqual(rig.bars.nitro.fraction > 0, true, "tail still showing after the tank emptied")
		local startTail = rig.bars.nitro.fraction
		for _ = 1, 120 do
			nitroTick(rig, false)
		end
		assertNear(startTail - rig.bars.nitro.fraction, 1.0 / NITRO_REF_SEC, 0.01, "1 s of tail = 1/3.4 of the bar")

		-- Fresh rig: burn, release, drain 1 s, burn again, release, drain 1 s -> same per-second slope both times.
		local r2 = newNitroRig(KartTuning.nitro.max)
		local function slopeAfterRelease(): number
			for _ = 1, FixedStep.timeToTicks(1.0) do
				nitroTick(r2, true)
			end
			nitroTick(r2, false)
			local before = r2.bars.nitro.fraction
			for _ = 1, 120 do
				nitroTick(r2, false)
			end
			return before - r2.bars.nitro.fraction
		end
		local first = slopeAfterRelease()
		local second = slopeAfterRelease()
		assertNear(first, 1.0 / NITRO_REF_SEC, 0.01, "first drain slope")
		assertNear(second, first, 0.005, "re-burn mid-tail drains at the same rate, not faster")
		assertNear(
			r2.bars.nitro.fraction,
			1 - 1.0 / NITRO_REF_SEC,
			0.01,
			"tail restarted from full, not from a partial fill"
		)
	end,
})

-- Skid rig: the real Skidding state machine + MaxSpeed, with the KartSolver release wiring (KartSolver.lua L2266-L2292).
type SkidRig = {
	skid: Skidding.SkidState,
	ms: MaxSpeed.MaxSpeedState,
	bars: BoostBars.State,
	releases: number,
}
local function newSkidRig(): SkidRig
	return { skid = Skidding.new(), ms = MaxSpeed.new(20), bars = BoostBars.new(), releases = 0 }
end
local function skidTick(rig: SkidRig, held: boolean)
	local control: Skidding.SkidControl = if held then "LEFT" else "NONE"
	local bonus = Skidding.update(rig.skid, 1, true, 20, 1.0, control, 9.8)
	if bonus ~= nil then
		rig.releases += 1
		if bonus.tier >= 1 and bonus.bonusTicks > 0 then
			MaxSpeed.instantSpeedIncrease(
				rig.ms,
				if bonus.tier == 1 then "SKIDDING" else "RED_SKIDDING",
				bonus.bonusSpeed,
				bonus.instantGain,
				bonus.bonusForce,
				bonus.bonusTicks,
				bonus.fadeOutTicks,
				20,
				true
			)
		end
	end
	MaxSpeed.update(rig.ms, 1, true)
	BoostBars.step(
		rig.bars,
		TICK,
		input({
			skidState = rig.skid.state,
			skidTimeSec = FixedStep.ticksToTime(rig.skid.skidTimeTicks),
			skidTier = rig.skid.currentTier,
			skidBoostTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(rig.ms, "SKIDDING"),
			redSkidBoostTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(rig.ms, "RED_SKIDDING"),
		})
	)
end
local function skidRun(rig: SkidRig, held: boolean, seconds: number)
	for _ = 1, FixedStep.timeToTicks(seconds) do
		skidTick(rig, held)
	end
end

table.insert(tests, {
	name = "skid boost drain uses the fixed 3.0 s / 4.0 s tier durations",
	fn = function()
		assertEqual(BoostBars.SKID_BOOST_TICKS[1], FixedStep.timeToTicks(3.0), "tier 1 = 3.0 s")
		assertEqual(BoostBars.SKID_BOOST_TICKS[2], FixedStep.timeToTicks(4.0), "tier 2 = 4.0 s")
		for tierIndex = 1, 2 do
			local rig = newSkidRig()
			skidRun(rig, true, if tierIndex == 1 then 1.5 else 3.5)
			skidRun(rig, false, 0.05)
			local ticks = 0
			while rig.bars.skid.boost > 0 and ticks < 2000 do
				skidTick(rig, false)
				ticks += 1
			end
			assertNear(ticks * TICK, KartTuning.skid.bonusTime[tierIndex], 0.1, "tier " .. tierIndex .. " drain length")
		end
	end,
})

table.insert(tests, {
	name = "spamming drift taps below tier 1 mid-boost never resets, cancels or speeds up the boost bar",
	fn = function()
		local boostTicksSeen = 0
		local maxJump = 0
		-- 4 s of frantic tapping (0.1 s down, 0.5 s up) over a running tier 1 boost; the bar must track the real
		-- remaining ticks over the fixed 3.0 s.
		local rig2 = newSkidRig()
		skidRun(rig2, true, 1.5)
		skidTick(rig2, false)
		assertEqual(rig2.bars.skid.boostTier, 1, "tier 1 boost")
		local previousBoost = rig2.bars.skid.boost
		local previousFraction = rig2.bars.skid.fraction
		for step = 1, 8 * 72 do
			local held = (step % 72) < 12
			skidTick(rig2, held)
			local ticksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(rig2.ms, "SKIDDING")
			if ticksLeft > 0 then
				boostTicksSeen += 1
				assertEqual(rig2.ms.increases.SKIDDING.maxAddSpeed, KartTuning.skid.bonusSpeed[1], "no stacked speed")
				assertNear(
					rig2.bars.skid.boost,
					ticksLeft / 360,
					1e-9,
					"boost = remaining / fixed 3.0 s, step " .. step
				)
				assertEqual(rig2.bars.skid.boost <= previousBoost + 1e-12, true, "boost never refills, step " .. step)
				previousBoost = rig2.bars.skid.boost
				assertEqual(rig2.bars.skid.fraction >= rig2.bars.skid.boost, true, "never shows less than the boost")
			end
			maxJump = math.max(maxJump, math.abs(rig2.bars.skid.fraction - previousFraction))
			previousFraction = rig2.bars.skid.fraction
		end
		assertEqual(rig2.releases >= 3, true, "several tap releases actually happened")
		assertNear(boostTicksSeen * TICK, 3.0, 0.1, "boost shown for exactly its fixed 3.0 s despite the taps")
		assertEqual(maxJump < 0.05, true, "no snapping, largest per-tick change " .. tostring(maxJump))
	end,
})

table.insert(tests, {
	name = "a second tier 1 release mid-boost re-arms the boost to its full fixed 3.0 s (STK parity, no stacking)",
	fn = function()
		local rig = newSkidRig()
		skidRun(rig, true, 1.5)
		skidRun(rig, false, 1.5) -- 1.5 s into the 3.0 s boost
		local left = MaxSpeed.getSpeedIncreaseTicksLeft(rig.ms, "SKIDDING")
		assertNear(left * TICK, 1.5, 0.1, "half drained")
		assertNear(rig.bars.skid.boost, 0.5, 0.02, "bar half")
		skidRun(rig, true, 1.5) -- a new tier 1 drift while still boosting
		-- Charging with a running boost: the bigger of the two is shown, no reset below the draining boost.
		skidRun(rig, false, 0.05)
		assertEqual(rig.releases, 2, "second release")
		local after = MaxSpeed.getSpeedIncreaseTicksLeft(rig.ms, "SKIDDING")
		assertNear(after * TICK, 3.0, 0.1, "re-armed to the full bonusTime, not longer")
		assertNear(rig.bars.skid.boost, 1.0, 0.02, "bar full again over the same 3.0 s scale")
		assertEqual(rig.ms.increases.SKIDDING.maxAddSpeed, KartTuning.skid.bonusSpeed[1], "same speed, not stacked")
		-- And it drains at the same rate as the first one did.
		skidRun(rig, false, 1.5)
		assertNear(rig.bars.skid.boost, 0.5, 0.02, "second drain also halves in 1.5 s")
	end,
})

table.insert(tests, {
	name = "starting a new charge during a boost keeps the boost drain visible until the charge passes it",
	fn = function()
		local rig = newSkidRig()
		skidRun(rig, true, 1.5)
		skidRun(rig, false, 1.2) -- boost at ~0.6
		assertEqual(rig.bars.skid.phase, "boost", "boost phase")
		local boostBefore = rig.bars.skid.fraction
		local previous = boostBefore
		local sawCharge = false
		local maxJump = 0
		for _ = 1, FixedStep.timeToTicks(2.0) do
			skidTick(rig, true)
			local f = rig.bars.skid.fraction
			maxJump = math.max(maxJump, math.abs(f - previous))
			previous = f
			assertEqual(f >= rig.bars.skid.boost, true, "never below the running boost")
			if rig.bars.skid.phase == "charge" then
				sawCharge = true
			else
				assertEqual(rig.bars.skid.phase, "boost", "boost until overtaken")
				assertEqual(f > 0.25, true, "bar does not collapse to the fresh charge")
			end
		end
		assertEqual(sawCharge, true, "charge takes over once it is larger")
		assertEqual(maxJump < 0.02, true, "no flicker or snap, largest per-tick change " .. tostring(maxJump))
		assertEqual(rig.bars.skid.charge > 0.5, true, "charge continued from zero normally")
	end,
})

table.insert(tests, {
	name = "a sub tier 1 tap with no boost decays at the fixed constant rate, however often it is repeated",
	fn = function()
		local s = BoostBars.new()
		for _ = 1, 5 do
			charge(s, 0.6)
			local start = s.skid.fraction
			for _ = 1, 3 do
				BoostBars.step(s, TICK, input())
			end
			assertNear(start - s.skid.fraction, 3 * TICK * BoostBars.RELEASE_DRAIN_PER_SEC, 1e-9, "fixed decay rate")
			assertEqual(s.skid.phase, "idle", "no boost, idle phase")
		end
	end,
})

table.insert(tests, {
	name = "zipper spam: every overlapping hit refills to full and drains over the full duration, never faster",
	fn = function()
		local ms = MaxSpeed.new(20)
		local s = BoostBars.new()
		local zipTicks = FixedStep.timeToTicks(KartTuning.zipper.duration)
		local fade = FixedStep.timeToTicks(KartTuning.zipper.fadeOutTime)
		local function frame()
			MaxSpeed.update(ms, 1, true)
			BoostBars.step(s, TICK, input({ zipperTicksLeft = MaxSpeed.getSpeedIncreaseTicksLeft(ms, "ZIPPER") }))
		end
		for hit = 1, 5 do
			MaxSpeed.increaseMaxSpeed(ms, "ZIPPER", 15, 250, zipTicks, fade)
			frame()
			assertNear(s.zipper.fraction, 1.0, 0.01, "hit " .. hit .. " refills to full")
			for _ = 1, zipTicks // 4 do
				frame()
			end
			assertNear(s.zipper.fraction, 0.75, 0.02, "hit " .. hit .. " drained a quarter of the full duration")
		end
		for _ = 1, zipTicks // 4 do
			frame()
		end
		assertNear(s.zipper.fraction, 0.5, 0.02, "undisturbed drain continues at the full-duration rate")
	end,
})

table.insert(tests, {
	name = "reset empties every bar and the rows keep a fixed order",
	fn = function()
		local s = BoostBars.new()
		charge(s, 2.0)
		BoostBars.step(s, TICK, input({ nitroActive = true, zipperTicksLeft = 100 }))
		BoostBars.reset(s)
		for _, row in BoostBars.rows(s) do
			assertEqual(row.fraction, 0, row.key .. " empty")
		end
		local keys = {}
		for _, row in BoostBars.rows(s) do
			table.insert(keys, row.key)
		end
		assertEqual(table.concat(keys, ","), "skid,nitro,zipper", "row order")
		assertEqual(BoostBars.isSkidding("SKID_ACCUMULATE_RIGHT"), true, "right drift charges")
		assertEqual(BoostBars.isSkidding("SKID_SHOW_GFX_LEFT"), false, "show-gfx does not charge")
	end,
})

table.insert(tests, {
	name = "boost bars rect stays on screen: left of the speedometer on desktop, under the lap counter on touch",
	fn = function()
		for _, size in { { 1920, 1080 }, { 1366, 768 }, { 1280, 720 }, { 844, 390 }, { 640, 360 } } do
			local vw, vh = size[1], size[2]
			for _, touch in { false, true } do
				local r = RaceHudMath.computeBoostBarsRect(vw, vh, touch)
				assertEqual(r.width > 0 and r.height > 0, true, "positive size")
				assertEqual(
					r.x >= 0 and r.y >= 0 and r.x + r.width <= vw and r.y + r.height <= vh,
					true,
					string.format("fits %dx%d touch=%s", vw, vh, tostring(touch))
				)
			end
			local desktop = RaceHudMath.computeBoostBarsRect(vw, vh, false)
			local speed = RaceHudMath.computeSpeedometerRect(vw, vh)
			if desktop.y + desktop.height == speed.y + speed.height then
				assertEqual(desktop.x + desktop.width <= speed.x, true, "left of the speedometer")
			end
		end
		local desktop = RaceHudMath.computeBoostBarsRect(1920, 1080, false)
		local speed = RaceHudMath.computeSpeedometerRect(1920, 1080)
		assertEqual(desktop.y + desktop.height, speed.y + speed.height, "bottom-aligned with the speedometer")
		assertEqual(desktop.height * 3 < speed.height, true, "compact: a third of the speedometer height at most")
		local touch = RaceHudMath.computeBoostBarsRect(1920, 1080, true)
		local lap = RaceHudMath.computeLapRect(1920, 1080)
		assertEqual(touch.y >= lap.y + lap.height, true, "below the lap counter")
		assertEqual(touch.x + touch.width, lap.x + lap.width, "right-aligned with the lap counter")
	end,
})

table.insert(tests, {
	name = "the boost bars Options toggle defaults on and is sanitized",
	fn = function()
		assertEqual(SettingsSchema.defaults().ui.showBoostStats, true, "default on")
		local off = SettingsSchema.sanitize({ ui = { showBoostStats = false } })
		assertEqual(off.ui.showBoostStats, false, "false preserved")
		local bad = SettingsSchema.sanitize({ ui = { showBoostStats = "yes" } })
		assertEqual(bad.ui.showBoostStats, true, "non-boolean ignored")
		assertEqual(SettingsSchema.sanitize({}).ui.showBoostStats, true, "missing falls back to default")
	end,
})

return tests
