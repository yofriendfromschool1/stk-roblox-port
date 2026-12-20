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

local function input(overrides: { [string]: any }?): BoostBars.StepInput
	local s: any = {
		skidState = "SKID_NONE",
		skidTimeSec = 0,
		skidTier = 0,
		skidBoostTicksLeft = -1,
		redSkidBoostTicksLeft = -1,
		nitroEnergy = 0,
		nitroMaxEnergy = 20,
		nitroActive = false,
		nitroBoostActive = false,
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

table.insert(tests, {
	name = "nitro bar follows the tank (drains while burning) and brightens while the boost is running",
	fn = function()
		local s = BoostBars.new()
		BoostBars.step(s, TICK, input({ nitroEnergy = 20, nitroMaxEnergy = 20 }))
		assertEqual(s.nitro.fraction, 1.0, "full tank")
		assertEqual(s.nitro.active, false, "idle")
		assertColor(BoostBars.rows(s)[2].color, BoostBars.NITRO_COLOR_IDLE, "idle colour")
		BoostBars.step(s, TICK, input({ nitroEnergy = 15, nitroMaxEnergy = 20, nitroActive = true }))
		assertNear(s.nitro.fraction, 0.75, 1e-9, "burning drains the bar")
		assertColor(BoostBars.rows(s)[2].color, BoostBars.NITRO_COLOR_ACTIVE, "burning colour")
		BoostBars.step(s, TICK, input({ nitroEnergy = 15, nitroMaxEnergy = 20, nitroBoostActive = true }))
		assertEqual(s.nitro.active, true, "still bright through the speed-increase fade-out")
		BoostBars.step(s, TICK, input({ nitroEnergy = 18, nitroMaxEnergy = 20 }))
		assertNear(s.nitro.fraction, 0.9, 1e-9, "a bottle refills the bar")
		BoostBars.step(s, TICK, input({ nitroEnergy = 3, nitroMaxEnergy = 0 }))
		assertEqual(s.nitro.fraction, 0, "no tank is empty, not NaN")
	end,
})

table.insert(tests, {
	name = "reset empties every bar and the rows keep a fixed order",
	fn = function()
		local s = BoostBars.new()
		charge(s, 2.0)
		BoostBars.step(s, TICK, input({ nitroEnergy = 10, zipperTicksLeft = 100 }))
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
