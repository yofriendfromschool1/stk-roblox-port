--!strict
-- tests/BoostStats.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Nitro / skid / zipper usage counters, their row text, the panel layout and its Options toggle.

local BoostStats = require("../src/shared/hud/BoostStats")
local RaceHudMath = require("../src/shared/hud/RaceHudMath")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")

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

local function input(overrides: { [string]: any }?): BoostStats.StepInput
	local s: any = {
		running = true,
		nitroActive = false,
		skidState = "SKID_NONE",
		skidTier = 0,
		zipperActive = false,
	}
	for k, v in overrides or {} do
		s[k] = v
	end
	return s
end

local function run(state: BoostStats.State, seconds: number, overrides: { [string]: any }?)
	local steps = math.floor(seconds * 60 + 0.5)
	for _ = 1, steps do
		BoostStats.step(state, 1 / 60, input(overrides))
	end
end

local tests = {}

table.insert(tests, {
	name = "nitro usage accumulates, 'last' is the most recent use and each new use counts",
	fn = function()
		local s = BoostStats.new()
		run(s, 1.0, { nitroActive = true })
		assertNear(s.nitro.totalSec, 1.0, 0.02, "first use total")
		assertNear(s.nitro.lastSec, 1.0, 0.02, "last follows the live use")
		assertEqual(s.nitro.uses, 1, "one use")
		assertEqual(s.nitro.active, true, "active")
		run(s, 0.5, {})
		assertEqual(s.nitro.active, false, "idle")
		assertNear(s.nitro.lastSec, 1.0, 0.02, "last kept after release")
		run(s, 2.0, { nitroActive = true })
		assertEqual(s.nitro.uses, 2, "second use counted")
		assertNear(s.nitro.totalSec, 3.0, 0.04, "total spans uses")
		assertNear(s.nitro.lastSec, 2.0, 0.04, "last is the second use")
		local rows = BoostStats.rows(s)
		assertEqual(rows[1].key, "nitro", "row order")
		assertEqual(rows[1].totalText, "3.0s x2", "total text")
		assertEqual(rows[1].lastText, "2.0s", "last text")
		assertEqual(rows[1].active, true, "active flag")
	end,
})

table.insert(tests, {
	name = "skid counts only accumulating drift states and remembers the highest tier of the last skid",
	fn = function()
		local s = BoostStats.new()
		run(s, 0.5, { skidState = "SKID_ACCUMULATE_LEFT", skidTier = 0 })
		run(s, 0.5, { skidState = "SKID_ACCUMULATE_LEFT", skidTier = 2 })
		run(s, 0.25, { skidState = "SKID_SHOW_GFX_LEFT", skidTier = 2 }) -- the release effect is not drift time
		assertNear(s.skid.totalSec, 1.0, 0.03, "only the accumulate states count")
		assertEqual(s.skid.lastTier, 2, "tier reached")
		assertEqual(s.skid.uses, 1, "one skid")
		-- a new skid starts at tier 0 again and keeps its own 'last'
		run(s, 0.3, { skidState = "SKID_ACCUMULATE_RIGHT", skidTier = 1 })
		assertEqual(s.skid.uses, 2, "second skid")
		assertEqual(s.skid.lastTier, 1, "tier of the new skid")
		assertNear(s.skid.lastSec, 0.3, 0.03, "last is the new skid")
		local rows = BoostStats.rows(s)
		assertEqual(rows[2].lastText, "0.3s T1", "skid last text carries the tier")
		assertEqual(BoostStats.isSkidding("SKID_BREAK"), false, "break is not drifting")
	end,
})

table.insert(tests, {
	name = "zipper boosts count separately and idle counters show a dash",
	fn = function()
		local s = BoostStats.new()
		local idle = BoostStats.rows(s)
		assertEqual(idle[3].key, "zipper", "third row")
		assertEqual(idle[3].lastText, "-", "no use yet")
		assertEqual(idle[3].totalText, "0.0s", "no total yet")
		run(s, 0.8, { zipperActive = true })
		run(s, 1.0, {})
		run(s, 0.6, { zipperActive = true })
		assertEqual(s.zipper.uses, 2, "two zipper boosts")
		assertNear(s.zipper.totalSec, 1.4, 0.04, "zipper total")
		assertNear(s.zipper.lastSec, 0.6, 0.04, "zipper last")
		assertEqual(s.nitro.uses, 0, "others untouched")
	end,
})

table.insert(tests, {
	name = "paused or finished time does not accumulate and reset starts every counter from zero",
	fn = function()
		local s = BoostStats.new()
		run(s, 1.0, { nitroActive = true })
		run(s, 3.0, { nitroActive = true, running = false })
		assertNear(s.nitro.totalSec, 1.0, 0.02, "frozen while not running")
		assertEqual(s.nitro.active, true, "an open use stays open across a pause")
		BoostStats.step(s, 0, input({ nitroActive = true })) -- zero dt: nothing
		assertNear(s.nitro.totalSec, 1.0, 0.02, "dt 0 adds nothing")
		BoostStats.reset(s)
		assertEqual(s.nitro.totalSec, 0.0, "nitro cleared")
		assertEqual(s.nitro.uses, 0, "uses cleared")
		assertEqual(s.skid.lastTier, 0, "tier cleared")
		assertEqual(s.zipper.lastSec, 0.0, "zipper cleared")
		assertEqual(BoostStats.rows(s)[1].totalText, "0.0s", "fresh row text")
		-- long totals drop the decimal
		run(s, 120.0, { nitroActive = true })
		assertEqual(BoostStats.rows(s)[1].totalText, "120s x1", "large totals are whole seconds")
	end,
})

table.insert(tests, {
	name = "boost stats panel rect stays on screen: left of the speedometer on desktop, under the lap counter on touch",
	fn = function()
		for _, size in { { 1920, 1080 }, { 1366, 768 }, { 1280, 720 }, { 844, 390 }, { 640, 360 } } do
			local vw, vh = size[1], size[2]
			for _, touch in { false, true } do
				local r = RaceHudMath.computeBoostStatsRect(vw, vh, touch)
				assertEqual(r.width > 0 and r.height > 0, true, "positive size")
				assertEqual(
					r.x >= 0 and r.y >= 0,
					true,
					string.format("on screen origin %dx%d touch=%s", vw, vh, tostring(touch))
				)
				assertEqual(
					r.x + r.width <= vw and r.y + r.height <= vh,
					true,
					string.format("fits %dx%d touch=%s", vw, vh, tostring(touch))
				)
			end
			local desktop = RaceHudMath.computeBoostStatsRect(vw, vh, false)
			local speed = RaceHudMath.computeSpeedometerRect(vw, vh)
			if desktop.y + desktop.height == speed.y + speed.height then
				assertEqual(desktop.x + desktop.width <= speed.x, true, "left of the speedometer")
			end
		end
		local touch = RaceHudMath.computeBoostStatsRect(1920, 1080, true)
		local lap = RaceHudMath.computeLapRect(1920, 1080)
		assertEqual(touch.y >= lap.y + lap.height, true, "below the lap counter")
		assertEqual(touch.x + touch.width, lap.x + lap.width, "right-aligned with the lap counter")
	end,
})

table.insert(tests, {
	name = "the boost stats Options toggle defaults off and is sanitized",
	fn = function()
		assertEqual(SettingsSchema.defaults().ui.showBoostStats, false, "default off")
		local on = SettingsSchema.sanitize({ ui = { showBoostStats = true } })
		assertEqual(on.ui.showBoostStats, true, "true preserved")
		local bad = SettingsSchema.sanitize({ ui = { showBoostStats = "yes" } })
		assertEqual(bad.ui.showBoostStats, false, "non-boolean ignored")
		assertEqual(SettingsSchema.sanitize({}).ui.showBoostStats, false, "missing falls back to default")
	end,
})

return tests
