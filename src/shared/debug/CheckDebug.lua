--!strict
-- src/shared/debug/CheckDebug.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/check_line.cpp:L122-L140 (debug quad: active red, inactive grey),
-- src/tracks/check_structure.cpp:L45-L75, L108-L156 (a structure triggers only while active; the debug log line) and
-- L142-L200 (activating / deactivating logs, changeDebugColor), src/tracks/check_manager.cpp (STK 1.5).
-- Pure rules for the --check-debug view: which check lines are active for a kart, their debug colour, and the line
-- printed when a kart crosses one. OpenKart colours inactive lines white (STK uses translucent grey).
--
-- Model: STK keeps `m_is_active[kart]` per structure and flips it on each crossing (same-group off, other-ids on).
-- OpenKart's CheckManager keeps one `nextCheckpoint` group per kart instead (CheckManager.stepKart), so a line is
-- active exactly when its group is the kart's next group. Both give the same set for a linear track.

local CheckManager = require("../race/CheckManager")
local TrackRegistry = require("../track/TrackRegistry")

local CheckDebug = {}

export type Color = { r: number, g: number, b: number }
export type Progress = { lap: number, nextCheckpoint: number, raceFinished: boolean? }

-- check_line.cpp:L134-L136: SColor(128, 255, 0, 0) active; here 8-bit RGB with a shared translucency.
CheckDebug.COLOR_ACTIVE = { r = 255, g = 0, b = 0 } :: Color
CheckDebug.COLOR_INACTIVE = { r = 255, g = 255, b = 255 } :: Color
CheckDebug.TRANSPARENCY = 0.5 -- alpha 128 / 255

--- True when `chk` is currently armed for a kart with this progress.
function CheckDebug.isActive(chk: TrackRegistry.CheckpointSpec, progress: Progress): boolean
	return CheckManager.groupKey(chk) == progress.nextCheckpoint
end

function CheckDebug.colorFor(active: boolean): Color
	return if active then CheckDebug.COLOR_ACTIVE else CheckDebug.COLOR_INACTIVE
end

export type LineView = { id: number, group: number, active: boolean, color: Color }

--- One entry per check line, in checkpoint order, with its active state and colour for this kart.
function CheckDebug.describe(checkpoints: { TrackRegistry.CheckpointSpec }, progress: Progress): { LineView }
	local out: { LineView } = table.create(#checkpoints)
	for _, chk in checkpoints do
		local active = CheckDebug.isActive(chk, progress)
		table.insert(
			out,
			{ id = chk.id, group = CheckManager.groupKey(chk), active = active, color = CheckDebug.colorFor(active) }
		)
	end
	return out
end

--- The line of `groupBefore` that the step prevPos -> currPos crossed, or nil.
function CheckDebug.crossedLine(
	checkpoints: { TrackRegistry.CheckpointSpec },
	groupBefore: number,
	prevPos: { x: number, y: number, z: number },
	currPos: { x: number, y: number, z: number }
): TrackRegistry.CheckpointSpec?
	for _, chk in checkpoints do
		if
			CheckManager.groupKey(chk) == groupBefore
			and CheckManager.crossesCheckLine(prevPos.x, prevPos.y, prevPos.z, currPos.x, currPos.y, currPos.z, chk)
		then
			return chk
		end
	end
	return nil
end

--- The log line for a crossing (check_structure.cpp:L122-L124 "Check structure %d triggered for kart %s"): racer, the
--- line's index and group, the group it armed, and the lap state.
function CheckDebug.formatCrossing(
	racer: string,
	chk: TrackRegistry.CheckpointSpec,
	progressAfter: Progress,
	totalLaps: number,
	lapIncremented: boolean
): string
	local lapText = string.format("lap %d/%d", math.max(0, progressAfter.lap), totalLaps)
	if lapIncremented then
		lapText ..= " (lap counted)"
	end
	if progressAfter.raceFinished == true then
		lapText ..= " (race finished)"
	end
	return string.format(
		"[OpenKart][CheckDebug] racer=%s crossed checkline %d (%s, group %d) -> armed group %d, %s",
		racer,
		chk.id,
		chk.kind,
		CheckManager.groupKey(chk),
		progressAfter.nextCheckpoint,
		lapText
	)
end

return CheckDebug
