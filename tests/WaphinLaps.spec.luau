--!strict
-- tests/WaphinLaps.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- A player reported that laps do not count on the waphin add-on. The exported data was not reproducibly at fault
-- (Studio races on 2026-12-12 counted them), so these tests pin what a driven lap depends on: the exported check
-- chain off the racing line, the ramp zippers the climb jump needs, and the server's "why not" log line.
-- Fixture: waphin revision 5 (skindoormimiz, CC-BY-4.0) as exported by tools/stk2rbx/addon_sync.py.

local CheckManager = require("../src/shared/race/CheckManager")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")
local fs = require("@lune/fs")
local serde = require("@lune/serde")

local STEP_M = 20.0 / 120.0 -- one 120 Hz tick at 20 m/s

type Vec = { x: number, y: number, z: number }

local fixture: any = serde.decode("json", fs.readFile("tests/fixtures/WaphinLaps.json"))
local checkpoints = fixture.checkpoints

-- Driveline point `i`, moved `offsetM` sideways from the racing line.
local function routePoint(i: number, offsetM: number): Vec
	local pts = fixture.drivelineQuadCenters
	local n = #pts
	local c = pts[(i - 1) % n + 1]
	local before, after = pts[(i - 2) % n + 1], pts[i % n + 1]
	local dx, dz = after.x - before.x, after.z - before.z
	local len = math.max(1e-6, math.sqrt(dx * dx + dz * dz))
	return { x = c.x + dz / len * offsetM, y = c.y, z = c.z - dx / len * offsetM }
end

local function startProgress()
	local start = fixture.startTransforms[1]
	return CheckManager.initKartProgress(checkpoints, start.pos, start.yawRad)
end

local function driveLaps(loops: number, offsetM: number)
	local progress = startProgress()
	local prev: Vec = fixture.startTransforms[1].pos
	local laps: { number } = {}
	local tick = 0
	for loop = 1, loops + 1 do
		local last = if loop > loops then 1 else #fixture.drivelineQuadCenters
		for i = 1, last do
			local goal = routePoint(i, offsetM)
			local from = prev
			local len = math.sqrt((goal.x - from.x) ^ 2 + (goal.z - from.z) ^ 2)
			local steps = math.max(1, math.ceil(len / STEP_M))
			for s = 1, steps do
				local t = s / steps
				local cur = {
					x = from.x + (goal.x - from.x) * t,
					y = from.y + (goal.y - from.y) * t,
					z = from.z + (goal.z - from.z) * t,
				}
				tick += 1
				local _, lapInc = CheckManager.stepKart(progress, checkpoints, prev, cur, tick, 3)
				if lapInc then
					table.insert(laps, progress.lap)
				end
				prev = cur
			end
		end
	end
	return progress, laps
end

local function lapLine(): any
	return checkpoints[1]
end

return {
	{
		name = "waphin: a kart up to 4 m off the racing line counts Lap 1 -> 2 -> 3",
		fn = function()
			for _, offset in { -4.0, 0.0, 4.0 } do
				local progress, laps = driveLaps(2, offset)
				assert(progress.lap == 2, string.format("lap %d at offset %.1f", progress.lap, offset))
				assert(#laps == 3, string.format("%d lap crossings at offset %.1f", #laps, offset))
			end
		end,
	},
	{
		name = "waphin: the climb ramps are zippers (without them the jump falls short)",
		fn = function()
			assert(fixture.materials["cannon.png"].isZipper == true, "cannon.png exports as a zipper")
			local previous = SurfaceMaterials.getActiveTrackId()
			SurfaceMaterials.register("waphin_material_test", fixture.materials)
			SurfaceMaterials.setActive("waphin_material_test")
			local mat = SurfaceMaterials.get("cannon.png")
			SurfaceMaterials.setActive(previous)
			assert(mat.isZipper == true, "the runtime material table keeps the zipper")
		end,
	},
	{
		name = "lap diagnostics: passing the start line with a gate still armed names that gate",
		fn = function()
			local progress = startProgress()
			progress.lap = 0
			progress.nextCheckpoint = 7
			local line = lapLine()
			local mid = (line.p1.x + line.p2.x) * 0.5
			local prev = { x = mid, y = line.p1.y + 0.3, z = line.p1.z - 0.1 }
			local cur = { x = mid, y = line.p1.y + 0.3, z = line.p1.z + 0.1 }
			local changed = CheckManager.stepKart(progress, checkpoints, prev, cur, 10, 3)
			assert(not changed, "the lap line is not armed")
			local why = CheckManager.describeRejectedLapPass(progress, checkpoints, prev, cur)
			assert(why ~= nil and string.find(why, "check group 7 is still waiting", 1, true), tostring(why))
		end,
	},
	{
		name = "lap diagnostics: a pass beside the armed line is reported, a counted or unrelated step is not",
		fn = function()
			local progress = startProgress()
			local line = lapLine()
			local beside = line.p2.x + 2.0
			local prev = { x = beside, y = line.p1.y + 0.3, z = line.p1.z - 0.1 }
			local cur = { x = beside, y = line.p1.y + 0.3, z = line.p1.z + 0.1 }
			local why = CheckManager.describeRejectedLapPass(progress, checkpoints, prev, cur)
			assert(why ~= nil and string.find(why, "start line missed", 1, true), tostring(why))

			local mid = (line.p1.x + line.p2.x) * 0.5
			local a = { x = mid, y = line.p1.y + 0.3, z = line.p1.z - 0.1 }
			local b = { x = mid, y = line.p1.y + 0.3, z = line.p1.z + 0.1 }
			assert(CheckManager.describeRejectedLapPass(progress, checkpoints, a, b) == nil, "a real crossing")
			local far = { x = mid, y = a.y, z = line.p1.z + 50.0 }
			local farther = { x = mid, y = a.y, z = line.p1.z + 50.2 }
			assert(CheckManager.describeRejectedLapPass(progress, checkpoints, far, farther) == nil, "not at the line")
		end,
	},
}
