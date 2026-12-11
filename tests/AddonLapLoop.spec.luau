--!strict
-- tests/AddonLapLoop.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- altura-geohatia counted no laps on the live server: its `<check-lap>` has no p1/p2, so the exporter builds the lap line
-- from the first driveline quad's start edge (y=102.08), but the road a kart drives on is at y~99.9. CheckManager keeps
-- STK's CheckLine height window [-1 m, +4 m] (check_line.cpp:L86-L90), so a kart at y~100.1 never crossed the lap line
-- and every later check line stayed disarmed. The fixture is the add-on as exported by tools/stk2rbx/addon_sync.py
-- (lap line snapped to the road) plus the road height under each driveline quad.

local CheckManager = require("../src/shared/race/CheckManager")
local TrackRegistry = require("../src/shared/track/TrackRegistry")
local fs = require("@lune/fs")
local serde = require("@lune/serde")

local TRACK_ID = "addon_altura_geohatia_laptest"
local STEP_M = 22.0 / 120.0 -- one 120 Hz tick at 22 m/s

type Vec = { x: number, y: number, z: number }

local fixture: any = serde.decode("json", fs.readFile("tests/fixtures/AlturaGeohatiaLaps.json"))

local function registerTrack(lapLineY: number?): TrackRegistry.TrackConfig
	local data = table.clone(fixture)
	data.trackId = TRACK_ID
	data.name = "Altura Geohatia (lap test)"
	data.startTransforms = { fixture.startTransforms[1], fixture.startTransforms[1] }
	data.minimapBounds = { minX = -500, maxX = 500, minZ = -500, maxZ = 500, range = 1000 }
	data.items = {}
	data.voidResetYMeters = -100
	if lapLineY ~= nil then
		local cps = table.clone(fixture.checkpoints)
		local lap = table.clone(cps[1])
		lap.p1 = { x = lap.p1.x, y = lapLineY, z = lap.p1.z }
		lap.p2 = { x = lap.p2.x, y = lapLineY, z = lap.p2.z }
		cps[1] = lap
		data.checkpoints = cps
	end
	assert(TrackRegistry.registerDynamic(data), "registerDynamic accepts the exported track data")
	return TrackRegistry.getOriented(TRACK_ID, false)
end

local function routePoint(i: number, rideM: number): Vec
	local c = fixture.drivelineQuadCenters[i]
	local g = fixture.drivelineGroundY[i]
	return { x = c.x, y = (if g ~= nil then g else c.y) + rideM, z = c.z }
end

-- Drives the exported loop `loops` times, one 120 Hz tick per step, through the same CheckManager.stepKart the server
-- calls every tick. Returns the progress, the ticks on which a lap was counted and the tick the race finished.
local function drive(track: TrackRegistry.TrackConfig, loops: number, rideM: number)
	local start = fixture.startTransforms[1]
	local progress = CheckManager.initKartProgress(track.checkpoints, start.pos, start.yawRad)
	local totalLaps: number = fixture.defaultLaps
	local route: { Vec } = { { x = start.pos.x, y = routePoint(1, rideM).y, z = start.pos.z } }
	local n = #fixture.drivelineQuadCenters
	for _ = 1, loops do
		for i = 1, n do
			table.insert(route, routePoint(i, rideM))
		end
		table.insert(route, routePoint(1, rideM))
	end
	local lapTicks: { number } = {}
	local finishedTicks: { number } = {}
	local tick = 0
	local prev = route[1]
	for i = 1, #route - 1 do
		local a, b = route[i], route[i + 1]
		local len = math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
		local steps = math.max(1, math.ceil(len / STEP_M))
		for s = 1, steps do
			local t = s / steps
			local cur = { x = a.x + (b.x - a.x) * t, y = a.y + (b.y - a.y) * t, z = a.z + (b.z - a.z) * t }
			tick += 1
			local _, lapInc, finished = CheckManager.stepKart(progress, track.checkpoints, prev, cur, tick, totalLaps)
			if lapInc then
				table.insert(lapTicks, tick)
			end
			if finished then
				table.insert(finishedTicks, tick)
			end
			prev = cur
		end
	end
	return progress, lapTicks, finishedTicks
end

return {
	{
		name = "altura-geohatia: the exported lap line sits on the road a kart drives on",
		fn = function()
			local lap = fixture.checkpoints[1]
			assert(lap.kind == "lap", "check 0 is the lap line")
			local road = fixture.drivelineGroundY[1]
			assert(math.abs(lap.p1.y - lap.p2.y) < 1e-6, "a synthesized lap line is level")
			assert(math.abs(lap.p1.y - road) < 1.0, string.format("lap line y %.2f vs road y %.2f", lap.p1.y, road))
		end,
	},
	{
		name = "altura-geohatia: a kart looping the exported driveline counts Lap 1 -> 2 and finishes on lap 2",
		fn = function()
			local track = registerTrack(nil)
			for _, rideM in { 0.25, 1.5 } do
				local progress, lapTicks, finishedTicks = drive(track, fixture.defaultLaps, rideM)
				-- start line (-1 -> 0), then one increment per full loop; the second loop's line finishes the race
				assert(
					#lapTicks == fixture.defaultLaps + 1,
					string.format("lap increments %d (ride %.2f)", #lapTicks, rideM)
				)
				assert(progress.lap == fixture.defaultLaps, string.format("lap %d (ride %.2f)", progress.lap, rideM))
				assert(progress.raceFinished, "race finished after the last lap")
				assert(#finishedTicks == 1, "finish fires exactly once")
				assert(finishedTicks[1] == lapTicks[#lapTicks], "finish happens on the last lap-line crossing")
			end
			TrackRegistry.unregisterDynamic(TRACK_ID)
		end,
	},
	{
		name = "altura-geohatia: after one full loop the kart is on lap 1 (HUD 'Lap 2 / 2') and not finished",
		fn = function()
			local track = registerTrack(nil)
			local progress, lapTicks, finishedTicks = drive(track, 1, 0.25)
			assert(progress.lap == 1, "one loop counts Lap 1 -> Lap 2, got lap " .. progress.lap)
			assert(#lapTicks == 2 and #finishedTicks == 0, "start crossing plus one loop, race not finished")
			TrackRegistry.unregisterDynamic(TRACK_ID)
		end,
	},
	{
		name = "altura-geohatia: the pre-fix lap line (quad edge y=102.08) never counted a lap",
		fn = function()
			local track = registerTrack(102.076)
			local progress, lapTicks = drive(track, 2, 0.25)
			assert(progress.lap == -1 and #lapTicks == 0, "kart rides 2 m under the quad-edge lap line's height window")
			TrackRegistry.unregisterDynamic(TRACK_ID)
		end,
	},
}
