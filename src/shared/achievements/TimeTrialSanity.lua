--!strict
-- src/shared/achievements/TimeTrialSanity.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart anti-exploit check (no STK source: upstream trusts the local race). A time-trial result faster than the
-- whole driveline driven flat out at the highest speed a kart can reach earns no ghost achievement. The floor is far
-- below any real run, so shortcuts and slopes stay legitimate (docs/divergences.md "Achievements").

local ItemTuning = require("../ItemTuning")
local KartTuning = require("../KartTuning")

type Point = { x: number, y: number?, z: number }

local TimeTrialSanity = {}

local function highest(presets: { [string]: any }, field: string): number
	local best = 0
	for _, preset in presets do
		best = math.max(best, preset[field])
	end
	return best
end

local function fastest(field: string): number
	return highest(KartTuning.kartClasses, field) * highest(KartTuning.difficulties, field)
end

-- Top base speed of any class and difficulty, plus every speed increase stacked at once (they add,
-- src/karts/max_speed.cpp:L400-L455).
TimeTrialSanity.MAX_BOOST_SPEED_MPS = KartTuning.engine.maxSpeed * fastest("maxSpeedMult")
	+ KartTuning.zipper.maxSpeedIncrease
	+ KartTuning.nitro.maxSpeedIncrease * fastest("nitroMaxSpeedIncreaseMult")
	+ KartTuning.slipstream.maxSpeedIncrease
	+ ItemTuning.plunger.BAND_SPEED_INCREASE
	+ KartTuning.skid.bonusSpeed[1]
	+ KartTuning.skid.bonusSpeed[2]

-- Floor per lap for a track with no usable driveline, as GhostRecorder.finish uses.
TimeTrialSanity.FALLBACK_LAP_SEC = 2.0

-- Length of the closed main driveline loop (quad centre to quad centre).
function TimeTrialSanity.drivelineLengthM(points: { Point }): number
	local total = 0.0
	if #points < 2 then
		return total
	end
	for i, a in points do
		local b = points[(i % #points) + 1]
		local dx, dy, dz = b.x - a.x, (b.y or 0) - (a.y or 0), b.z - a.z
		total += math.sqrt(dx * dx + dy * dy + dz * dz)
	end
	return total
end

function TimeTrialSanity.minRaceTimeSec(lapLengthM: number?, laps: number?): number
	local count = math.max(1, laps or 1)
	if lapLengthM == nil or lapLengthM <= 0 then
		return count * TimeTrialSanity.FALLBACK_LAP_SEC
	end
	return lapLengthM * count / TimeTrialSanity.MAX_BOOST_SPEED_MPS
end

-- A result without a time is not plausible: the server always has one.
function TimeTrialSanity.isPlausible(timeSec: number?, lapLengthM: number?, laps: number?): boolean
	return timeSec ~= nil and timeSec >= TimeTrialSanity.minRaceTimeSec(lapLengthM, laps)
end

return table.freeze(TimeTrialSanity)
