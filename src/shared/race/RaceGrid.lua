--!strict
-- src/shared/race/RaceGrid.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track.cpp:L2924-L2979 (Track::findGround), src/modes/world.cpp:L952-L954 (STK 1.5 rev 18627)
-- Race-start grid seating. STK places every start slot at its own converter-emitted height; the OpenKart grid is
-- built from slot 0 plus lateral/back offsets, so a row behind the start line on a slope or an elevated (prism) road
-- ends up buried in the road or floating over it. This module estimates each row's height from the track's start
-- gradient and then snaps the kart onto the real collision surface exactly like a rescue does (hit + rest height).
-- Pure Luau: the server hands it the WorldQuery it raycasts with.

local KartTuning = require("../KartTuning")
local SurfaceMaterials = require("../track/SurfaceMaterials")

export type Vec3 = { x: number, y: number, z: number }

export type Query = {
	-- Returns a KartSolver.RayHit (point, normal, distance, materialName, ...) or nil.
	raycast: (origin: Vec3, dir: Vec3, length: number) -> any,
}

local RaceGrid = {}

-- Probe window around the estimated row height. Up: finds a floor the estimate is buried under (a row that sits
-- 0.5 m inside the road still finds it); a floor above the limit (overhead deck / ceiling) is skipped.
RaceGrid.PROBE_UP_M = 2.0
RaceGrid.ACCEPT_ABOVE_M = 1.25 -- highest accepted floor above the estimate (the rescue probe uses 1.0)
RaceGrid.PROBE_DOWN_M = 4.0
RaceGrid.MIN_FLOOR_NORMAL_Y = 0.35 -- same floor test as ArenaSession.resolveSafeSpawnPos
RaceGrid.MAX_HITS = 5

-- dy per metre travelled backwards from slot 0, from the converter's own slot heights (slot 0 vs slot 2 are one row
-- apart). nil when the data carries fewer than three slots.
function RaceGrid.gradientFromSlots(slots: { { pos: Vec3, yawRad: number } }?): number?
	if slots == nil or #slots < 3 then
		return nil
	end
	local a, b = slots[1], slots[3]
	local fx, fz = math.sin(a.yawRad), math.cos(a.yawRad)
	local back = -((b.pos.x - a.pos.x) * fx + (b.pos.z - a.pos.z) * fz)
	if back < 0.5 then
		return nil
	end
	return (b.pos.y - a.pos.y) / back
end

-- Estimated chassis height of a row `backM` behind slot 0.
function RaceGrid.estimateY(baseY: number, gradient: number?, backM: number): number
	return baseY + (gradient or 0.0) * backM
end

-- Snaps `pos` onto the nearest valid road floor around its height. Returns the seated position and whether a floor
-- was found; with no floor the position is returned unchanged (the kart then falls like it always did).
function RaceGrid.seat(query: Query?, pos: Vec3): (Vec3, boolean)
	if query == nil then
		return { x = pos.x, y = pos.y, z = pos.z }, false
	end
	local curY = pos.y + RaceGrid.PROBE_UP_M
	local remaining = RaceGrid.PROBE_UP_M + RaceGrid.PROBE_DOWN_M
	for _ = 1, RaceGrid.MAX_HITS do
		if remaining <= 0.05 then
			break
		end
		local hit = query.raycast({ x = pos.x, y = curY, z = pos.z }, { x = 0, y = -1, z = 0 }, remaining)
		if hit == nil then
			break
		end
		local mat = SurfaceMaterials.get(hit.materialName)
		local usable = not mat.ignore
			and not mat.reset
			and mat.collisionReaction ~= "reset"
			and hit.normal.y >= RaceGrid.MIN_FLOOR_NORMAL_Y
			and hit.point.y <= pos.y + RaceGrid.ACCEPT_ABOVE_M
		if usable then
			return { x = pos.x, y = hit.point.y + KartTuning.suspension.rest, z = pos.z }, true
		end
		local step = math.max(hit.distance, 0.05) + 0.02
		curY -= step
		remaining -= step
	end
	return { x = pos.x, y = pos.y, z = pos.z }, false
end

return table.freeze(RaceGrid)
