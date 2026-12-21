--!strict
-- src/shared/debug/TrackDebug.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/world.cpp:L825-L849 and src/tracks/arena_graph.cpp:L78 (`m_track_debug`), src/tracks/
-- drive_graph.cpp (the quads.xml / graph.xml driveline: the main loop plus the additional branches) (STK 1.5).
-- Pure geometry for the --track-debug view: the main driveline loop and every additional branch as polylines, tagged
-- so the client can colour them apart. Positions stay in STK metres (the view flips Z into Roblox space).

local TrackRegistry = require("../track/TrackRegistry")

local TrackDebug = {}

export type Point = { x: number, y: number, z: number }
export type Kind = "main" | "additional"
export type Polyline = { kind: Kind, points: { Point }, fromQuad: number?, toQuad: number? }

-- Main driveline green, additional branches orange, links between a branch and the main loop magenta.
TrackDebug.COLOR_MAIN = { r = 40, g = 220, b = 80 }
TrackDebug.COLOR_ADDITIONAL = { r = 255, g = 150, b = 0 }
TrackDebug.COLOR_LINK = { r = 220, g = 60, b = 220 }
TrackDebug.LIFT_M = 0.4 -- drawn above the road so it does not z-fight

local function point(p: { x: number, y: number?, z: number }): Point
	return { x = p.x, y = p.y or 0, z = p.z }
end

--- The track's driveline as polylines. The main quad centres form a closed loop; each additional branch is its own
--- open polyline.
function TrackDebug.polylines(track: TrackRegistry.TrackConfig): { Polyline }
	local out: { Polyline } = {}
	local main: { Point } = {}
	for _, c in track.drivelineQuadCenters do
		table.insert(main, point(c))
	end
	if #main >= 2 then
		table.insert(main, main[1]) -- the loop closes on quad 1
		table.insert(out, { kind = "main", points = main })
	end
	local branches = track.drivelineBranches
	if branches ~= nil then
		for _, branch in branches do
			local pts: { Point } = {}
			for _, p in branch.points do
				table.insert(pts, point(p))
			end
			if #pts >= 2 then
				table.insert(
					out,
					{ kind = "additional", points = pts, fromQuad = branch.fromQuad, toQuad = branch.toQuad }
				)
			end
		end
	end
	return out
end

--- Straight links from a branch's ends to the main-loop quads it joins (graph.xml edges), as 2-point polylines.
function TrackDebug.links(track: TrackRegistry.TrackConfig): { Polyline }
	local out: { Polyline } = {}
	local branches = track.drivelineBranches
	local centers = track.drivelineQuadCenters
	if branches == nil then
		return out
	end
	for _, branch in branches do
		local first = branch.points[1]
		local last = branch.points[#branch.points]
		local from = centers[branch.fromQuad + 1] -- branch quad indices are 0-based
		local to = centers[branch.toQuad + 1]
		if first ~= nil and from ~= nil then
			table.insert(
				out,
				{ kind = "additional", points = { point(from), point(first) }, fromQuad = branch.fromQuad }
			)
		end
		if last ~= nil and to ~= nil then
			table.insert(out, { kind = "additional", points = { point(last), point(to) }, toQuad = branch.toQuad })
		end
	end
	return out
end

--- Counts for the debug menu / log line.
function TrackDebug.summary(track: TrackRegistry.TrackConfig): string
	local branchCount = if track.drivelineBranches ~= nil then #track.drivelineBranches else 0
	return string.format("%d main quads, %d additional branches", #track.drivelineQuadCenters, branchCount)
end

return TrackDebug
