--!strict
-- src/shared/race/CheckManager.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/check_manager.cpp, src/tracks/check_structure.cpp:L45-L75, L220-L247,
-- src/tracks/check_line.cpp:L86-L230, and src/modes/linear_world.cpp:L376-L526 (STK 1.5).
-- Pure-Luau ordered checkpoint & lap validator (zero Roblox API).

local KartTuning = require("../KartTuning")
local Math3D = require("../sim/Math3D")
local RaceState = require("../sim/RaceState")
local SurfaceMaterials = require("../track/SurfaceMaterials")
local TrackRegistry = require("../track/TrackRegistry")

export type KartCheckProgress = {
	lap: number,
	nextCheckpoint: number,
	raceFinished: boolean,
	finishTick: number,
	lapStartTick: number?,
	bestLapTicks: number?,
}

export type CheckpointGraph = {
	byGroup: { [number]: { TrackRegistry.CheckpointSpec } },
	maxActivateGroup: number,
	lapGroupId: number,
}

local UNDER_MIN_HEIGHT_M = 1.0 -- check_line.cpp:L86
local OVER_MIN_HEIGHT_M = 4.0 -- check_line.cpp:L90
local ENDPOINT_EPS = 1e-4

local CheckManager = {}

local function cross2d(ax: number, az: number, bx: number, bz: number, cx: number, cz: number): number
	return (bx - ax) * (cz - az) - (bz - az) * (cx - ax)
end

local function onSegment2d(ax: number, az: number, bx: number, bz: number, px: number, pz: number): boolean
	return px >= math.min(ax, bx) - ENDPOINT_EPS
		and px <= math.max(ax, bx) + ENDPOINT_EPS
		and pz >= math.min(az, bz) - ENDPOINT_EPS
		and pz <= math.max(az, bz) + ENDPOINT_EPS
end

-- 2D XZ segment intersection between (pOld -> pNew) and check-line (c1 -> c2),
-- with STK CheckLine vertical tolerance [-1.0 m, +4.0 m] (check_line.cpp:L86-L90).
function CheckManager.crossesCheckLine(
	oldX: number,
	oldY: number,
	oldZ: number,
	newX: number,
	newY: number,
	newZ: number,
	chk: TrackRegistry.CheckpointSpec
): boolean
	local minY = math.min(chk.p1.y, chk.p2.y) - UNDER_MIN_HEIGHT_M
	local maxY = math.max(chk.p1.y, chk.p2.y) + (chk.overHeight or OVER_MIN_HEIGHT_M)
	if (oldY < minY and newY < minY) or (oldY > maxY and newY > maxY) then
		return false
	end

	local c1x, c1z = chk.p1.x, chk.p1.z
	local c2x, c2z = chk.p2.x, chk.p2.z

	local d1 = cross2d(c1x, c1z, c2x, c2z, oldX, oldZ)
	local d2 = cross2d(c1x, c1z, c2x, c2z, newX, newZ)
	local d3 = cross2d(oldX, oldZ, newX, newZ, c1x, c1z)
	local d4 = cross2d(oldX, oldZ, newX, newZ, c2x, c2z)

	if ((d1 > 0 and d2 < 0) or (d1 < 0 and d2 > 0)) and ((d3 > 0 and d4 < 0) or (d3 < 0 and d4 > 0)) then
		return true
	end
	if math.abs(d1) <= ENDPOINT_EPS and onSegment2d(c1x, c1z, c2x, c2z, oldX, oldZ) then
		return true
	end
	if math.abs(d2) <= ENDPOINT_EPS and onSegment2d(c1x, c1z, c2x, c2z, newX, newZ) then
		return true
	end
	if math.abs(d3) <= ENDPOINT_EPS and onSegment2d(oldX, oldZ, newX, newZ, c1x, c1z) then
		return true
	end
	if math.abs(d4) <= ENDPOINT_EPS and onSegment2d(oldX, oldZ, newX, newZ, c2x, c2z) then
		return true
	end
	return false
end

-- STK activates EVERY check structure in `other-ids` and deactivates the whole `same-group` on a crossing
-- (check_structure.cpp:L63-L70, L228-L246). Parallel branches therefore share one group, keyed by the smallest
-- id in the structure's same-group list. Keying by raw id left only the first branch armed (fortmagma: line 4
-- was never active on the main route, so laps never counted).
local function groupKey(chk: TrackRegistry.CheckpointSpec): number
	if chk.kind == "lap" then
		return 0
	end
	local key = chk.id
	for _, id in chk.sameGroup do
		if id > 0 and id < key then
			key = id
		end
	end
	return key
end

-- The activation group of a check line (read by the Artist Debug check-line view, CheckDebug).
CheckManager.groupKey = groupKey

function CheckManager.buildGraph(checkpoints: { TrackRegistry.CheckpointSpec }): CheckpointGraph
	local byGroup: { [number]: { TrackRegistry.CheckpointSpec } } = {}
	local maxActivateGroup = 0
	for _, chk in checkpoints do
		local groupId = groupKey(chk)
		local list = byGroup[groupId]
		if list == nil then
			list = {}
			byGroup[groupId] = list
		end
		table.insert(list, chk)
		if chk.kind ~= "lap" and groupId > maxActivateGroup then
			maxActivateGroup = groupId
		end
	end
	return {
		byGroup = byGroup,
		maxActivateGroup = maxActivateGroup,
		lapGroupId = 0,
	}
end

local function resolveNextGroup(
	chk: TrackRegistry.CheckpointSpec,
	checkpoints: { TrackRegistry.CheckpointSpec }
): number
	for _, targetId in chk.otherIds do
		for _, candidate in checkpoints do
			if candidate.id == targetId then
				return groupKey(candidate)
			end
		end
	end
	return 0
end

-- Groups whose crossing arms `groupId` (their `other-ids` point into it). Group keys are the smallest check id of a
-- same-group list, so they are NOT consecutive: waphin's are 0, 1, 4, 7, 10 and "the group before 4" is 1, not 3.
local function predecessorGroups(checkpoints: { TrackRegistry.CheckpointSpec }, groupId: number): { number }
	local found: { number } = {}
	for _, chk in checkpoints do
		local from = groupKey(chk)
		if resolveNextGroup(chk, checkpoints) == groupId and not table.find(found, from) then
			table.insert(found, from)
		end
	end
	table.sort(found)
	return found
end

-- Determines whether a kart spawns behind the lap line (lap = -1, nextCheckpoint = 0)
-- or already past it along start forward (lap = 0, nextCheckpoint = 1).
function CheckManager.initKartProgress(
	checkpoints: { TrackRegistry.CheckpointSpec },
	startPos: { x: number, y: number, z: number },
	startYawRad: number?
): KartCheckProgress
	local lapChk: TrackRegistry.CheckpointSpec? = nil
	for _, chk in checkpoints do
		if chk.kind == "lap" then
			lapChk = chk
			break
		end
	end
	local initialLap = -1
	local initialNext = 0
	if lapChk ~= nil then
		local yaw = startYawRad or 0.0
		local fwdX = math.sin(yaw)
		local fwdZ = math.cos(yaw)
		local midX = 0.5 * (lapChk.p1.x + lapChk.p2.x)
		local midZ = 0.5 * (lapChk.p1.z + lapChk.p2.z)
		local relDot = (startPos.x - midX) * fwdX + (startPos.z - midZ) * fwdZ
		if relDot >= 0.0 then
			initialLap = 0
			initialNext = if #checkpoints > 1 then 1 else 0
		end
	else
		initialLap = 0
		initialNext = 0
	end
	return {
		lap = initialLap,
		nextCheckpoint = initialNext,
		raceFinished = false,
		finishTick = -1,
		lapStartTick = RaceState.GO_TICK,
		bestLapTicks = 0,
	}
end

-- Evaluates movement from prevPos -> currPos against the kart's currently active checkpoint group.
-- Returns (changed: boolean, lapIncremented: boolean, justFinished: boolean, completedLapTicks: number?).
function CheckManager.stepKart(
	progress: KartCheckProgress,
	checkpoints: { TrackRegistry.CheckpointSpec },
	prevPos: { x: number, y: number, z: number },
	currPos: { x: number, y: number, z: number },
	raceTick: number,
	totalLaps: number
): (boolean, boolean, boolean, number?)
	if #checkpoints == 0 then
		return false, false, false, nil
	end
	local graph = CheckManager.buildGraph(checkpoints)
	local activeList = graph.byGroup[progress.nextCheckpoint]
	if activeList == nil then
		return false, false, false, nil
	end

	for _, chk in activeList do
		if CheckManager.crossesCheckLine(prevPos.x, prevPos.y, prevPos.z, currPos.x, currPos.y, currPos.z, chk) then
			local nextGroup = resolveNextGroup(chk, checkpoints)
			if progress.nextCheckpoint == 0 then
				local lapIncremented = false
				local justFinished = false
				local completedLapTicks: number? = nil
				if not progress.raceFinished then
					local prevLap = progress.lap
					progress.lap += 1
					lapIncremented = true
					if prevLap >= 0 then
						local lapStart = progress.lapStartTick or RaceState.GO_TICK
						local elapsedTicks = math.max(1, raceTick - lapStart)
						completedLapTicks = elapsedTicks
						if
							progress.bestLapTicks == nil
							or progress.bestLapTicks == 0
							or elapsedTicks < progress.bestLapTicks
						then
							progress.bestLapTicks = elapsedTicks
						end
					end
					progress.lapStartTick = raceTick
					if progress.lap >= totalLaps then
						progress.raceFinished = true
						progress.finishTick = raceTick
						justFinished = true
					end
				end
				progress.nextCheckpoint = if graph.maxActivateGroup > 0 then nextGroup else 0
				return true, lapIncremented, justFinished, completedLapTicks
			else
				progress.nextCheckpoint = nextGroup
				return true, false, false, nil
			end
		end
	end

	return false, false, false, nil
end

-- Why a pass over the start line did not count, or nil when this step is not such a pass. Read-only diagnostics for
-- the server log (call after stepKart, only when it reported no change): it separates "a check line was skipped"
-- from "the kart went beside or above the lap line". The line is extended by its own length on both ends so a
-- near miss is still noticed.
function CheckManager.describeRejectedLapPass(
	progress: KartCheckProgress,
	checkpoints: { TrackRegistry.CheckpointSpec },
	prevPos: { x: number, y: number, z: number },
	currPos: { x: number, y: number, z: number }
): string?
	local lapChk: TrackRegistry.CheckpointSpec? = nil
	for _, chk in checkpoints do
		if chk.kind == "lap" then
			lapChk = chk
			break
		end
	end
	if lapChk == nil or progress.raceFinished then
		return nil
	end
	local p1, p2 = lapChk.p1, lapChk.p2
	if
		progress.nextCheckpoint == 0
		and CheckManager.crossesCheckLine(prevPos.x, prevPos.y, prevPos.z, currPos.x, currPos.y, currPos.z, lapChk)
	then
		return nil -- a real crossing: stepKart counts it
	end
	local dx, dz = p2.x - p1.x, p2.z - p1.z
	-- Flattened to the line's own height so only the XZ pass is judged here.
	local widened = table.clone(lapChk :: any) :: TrackRegistry.CheckpointSpec
	widened.p1 = { x = p1.x - dx, y = p1.y, z = p1.z - dz }
	widened.p2 = { x = p2.x + dx, y = p1.y, z = p2.z + dz }
	if not CheckManager.crossesCheckLine(prevPos.x, p1.y, prevPos.z, currPos.x, p1.y, currPos.z, widened) then
		return nil
	end
	if progress.nextCheckpoint ~= 0 then
		local waiting = CheckManager.buildGraph(checkpoints).byGroup[progress.nextCheckpoint]
		local first = if waiting ~= nil then waiting[1] else nil
		return string.format(
			"start line passed at (%.1f, %.1f, %.1f) but check group %d is still waiting%s",
			currPos.x,
			currPos.y,
			currPos.z,
			progress.nextCheckpoint,
			if first ~= nil
				then string.format(" (line x %.1f..%.1f, z %.1f..%.1f)", first.p1.x, first.p2.x, first.p1.z, first.p2.z)
				else ""
		)
	end
	return string.format(
		"start line missed: kart at (%.1f, %.1f, %.1f) passed beside or above it (x %.1f..%.1f, y %.1f, z %.1f)",
		currPos.x,
		currPos.y,
		currPos.z,
		p1.x,
		p2.x,
		p1.y,
		p1.z
	)
end

-- Converts active nextCheckpoint into a monotonic integer within a lap for Standings.compute:
-- pre-start (lap < 0) -> 0; post-last-activate (nextCheckpoint == 0, lap >= 0) -> maxActivateGroup + 1;
-- otherwise BFS hop distance from lap group 0 along otherIds (supports both forward & reverse).
function CheckManager.getMonotonicCheckpoint(
	lap: number,
	nextCheckpoint: number,
	checkpoints: { TrackRegistry.CheckpointSpec }
): number
	if lap < 0 then
		return 0
	end
	local graph = CheckManager.buildGraph(checkpoints)
	if nextCheckpoint == 0 then
		return graph.maxActivateGroup + 1
	end
	local distByGroup: { [number]: number } = { [0] = 0 }
	local queue: { number } = { 0 }
	local head = 1
	while head <= #queue do
		local g = queue[head]
		head += 1
		local d = distByGroup[g]
		local list = graph.byGroup[g]
		if list ~= nil then
			for _, chk in list do
				for _, targetId in chk.otherIds do
					local targetGroup = 0
					for _, c in checkpoints do
						if c.id == targetId then
							targetGroup = groupKey(c)
							break
						end
					end
					if targetGroup ~= 0 and distByGroup[targetGroup] == nil then
						distByGroup[targetGroup] = d + 1
						table.insert(queue, targetGroup)
					end
				end
			end
		end
	end
	return distByGroup[nextCheckpoint] or nextCheckpoint
end

export type RescueWorldQuery = {
	raycast: (origin: any, dir: any, length: number) -> any?,
}

local function segmentIntersect2D(
	ax: number,
	az: number,
	bx: number,
	bz: number,
	cx: number,
	cz: number,
	dx: number,
	dz: number
): (boolean, number, number)
	local rx = bx - ax
	local rz = bz - az
	local sx = dx - cx
	local sz = dz - cz
	local denom = rx * sz - rz * sx
	if math.abs(denom) <= 1e-8 then
		return false, 0, 0
	end
	local qpx = cx - ax
	local qpz = cz - az
	local t = (qpx * sz - qpz * sx) / denom
	local u = (qpx * rz - qpz * rx) / denom
	if t >= -1e-4 and t <= 1.0 + 1e-4 and u >= -1e-4 and u <= 1.0 + 1e-4 then
		return true, ax + t * rx, az + t * rz
	end
	return false, 0, 0
end

-- Computes rescue placement at the last crossed checkline (nextCheckpoint - 1),
-- oriented along the driveline tangent at that checkline.
function CheckManager.getRescuePose(
	checkpoints: { TrackRegistry.CheckpointSpec },
	lap: number,
	nextCheckpoint: number,
	drivelinePoints: { { x: number, y: number?, z: number } },
	startPos: { x: number, y: number, z: number },
	startYawRad: number?,
	worldQuery: RescueWorldQuery?,
	kartHeightMeters: number?
): ({ x: number, y: number, z: number }, number, number)
	local fallbackYaw = startYawRad or 0.0
	if #checkpoints == 0 or (lap < 0 and nextCheckpoint == 0) then
		return { x = startPos.x, y = startPos.y, z = startPos.z }, fallbackYaw, -1
	end

	local graph = CheckManager.buildGraph(checkpoints)
	local lastCrossedGroup = predecessorGroups(checkpoints, nextCheckpoint)[1] or -1
	local candidates = graph.byGroup[lastCrossedGroup]
	if candidates == nil or #candidates == 0 then
		return { x = startPos.x, y = startPos.y, z = startPos.z }, fallbackYaw, -1
	end

	-- Pick primary checkline in group (lowest id so group 0 selects main lap line id=0).
	local chk = candidates[1]
	for i = 2, #candidates do
		if candidates[i].id < chk.id then
			chk = candidates[i]
		end
	end

	local ix = 0.5 * (chk.p1.x + chk.p2.x)
	local iz = 0.5 * (chk.p1.z + chk.p2.z)
	local yawRad = fallbackYaw
	local nDriveline = #drivelinePoints
	local foundIntersection = false

	if nDriveline >= 2 then
		for i = 1, nDriveline do
			local nextI = if i == nDriveline then 1 else i + 1
			local a = drivelinePoints[i]
			local b = drivelinePoints[nextI]
			local hit, hx, hz = segmentIntersect2D(a.x, a.z, b.x, b.z, chk.p1.x, chk.p1.z, chk.p2.x, chk.p2.z)
			if hit then
				ix = hx
				iz = hz
				local dx = b.x - a.x
				local dz = b.z - a.z
				if dx * dx + dz * dz > 1e-8 then
					yawRad = math.atan2(dx, dz)
				end
				foundIntersection = true
				break
			end
		end

		if not foundIntersection then
			local bestDistSq = math.huge
			local bestIdx = 1
			for i = 1, nDriveline do
				local pt = drivelinePoints[i]
				local dx = pt.x - ix
				local dz = pt.z - iz
				local d2 = dx * dx + dz * dz
				if d2 < bestDistSq then
					bestDistSq = d2
					bestIdx = i
				end
			end
			local prevIdx = if bestIdx == 1 then nDriveline else bestIdx - 1
			local nextIdx = if bestIdx == nDriveline then 1 else bestIdx + 1
			local dx = drivelinePoints[nextIdx].x - drivelinePoints[prevIdx].x
			local dz = drivelinePoints[nextIdx].z - drivelinePoints[prevIdx].z
			if dx * dx + dz * dz > 1e-8 then
				yawRad = math.atan2(dx, dz)
			end
		end
	end

	-- Interpolate checkline endpoint height at (ix, iz).
	local segDx = chk.p2.x - chk.p1.x
	local segDz = chk.p2.z - chk.p1.z
	local segLenSq = segDx * segDx + segDz * segDz
	local tSeg = if segLenSq > 1e-8
		then math.clamp(((ix - chk.p1.x) * segDx + (iz - chk.p1.z) * segDz) / segLenSq, 0, 1)
		else 0.5
	local baseY = chk.p1.y + (chk.p2.y - chk.p1.y) * tSeg
	local halfH = 0.5 * (kartHeightMeters or 0.7)
	local targetY = baseY + halfH

	if worldQuery ~= nil then
		local hit = worldQuery.raycast({ x = ix, y = baseY + 6.0, z = iz }, { x = 0, y = -1, z = 0 }, 16.0)
		if hit ~= nil then
			targetY = hit.point.y + halfH
		end
	end

	return { x = ix, y = targetY, z = iz }, yawRad, lastCrossedGroup
end

-- Maps a checkline group id to the driveline quad index where the driveline crosses it
-- (or nearest driveline node if no segment intersects).
function CheckManager.getCheckpointQuadIndex(
	checkpoints: { TrackRegistry.CheckpointSpec },
	groupId: number,
	drivelinePoints: { { x: number, y: number?, z: number } }
): number?
	local nDriveline = #drivelinePoints
	if nDriveline == 0 or #checkpoints == 0 then
		return nil
	end
	local graph = CheckManager.buildGraph(checkpoints)
	local candidates = graph.byGroup[groupId]
	if candidates == nil or #candidates == 0 then
		return nil
	end
	local chk = candidates[1]
	for i = 2, #candidates do
		if candidates[i].id < chk.id then
			chk = candidates[i]
		end
	end
	if nDriveline >= 2 then
		for i = 1, nDriveline do
			local nextI = if i == nDriveline then 1 else i + 1
			local a = drivelinePoints[i]
			local b = drivelinePoints[nextI]
			local hit = segmentIntersect2D(a.x, a.z, b.x, b.z, chk.p1.x, chk.p1.z, chk.p2.x, chk.p2.z)
			if hit then
				return i
			end
		end
	end
	local mx = 0.5 * (chk.p1.x + chk.p2.x)
	local mz = 0.5 * (chk.p1.z + chk.p2.z)
	local bestIdx = 1
	local bestDistSq = math.huge
	for i = 1, nDriveline do
		local pt = drivelinePoints[i]
		local dx = pt.x - mx
		local dz = pt.z - mz
		local d2 = dx * dx + dz * dz
		if d2 < bestDistSq then
			bestDistSq = d2
			bestIdx = i
		end
	end
	return bestIdx
end

-- Computes driveline quad center pose & tangent heading (src/modes/linear_world.cpp:L854-L868,
-- src/tracks/drive_node.cpp:L81-L83, src/modes/world.cpp:L938-L939).
-- Target Y comes directly from the driveline quad center (never current state Y or a fresh downward raycast).
function CheckManager.computeDrivelineQuadPose(
	drivelinePoints: { { x: number, y: number?, z: number } },
	quadIdx: number,
	fallbackY: number?,
	_worldQuery: RescueWorldQuery?,
	kartHeightMeters: number?,
	branches: { TrackRegistry.DrivelineBranch }?,
	branchIdx: number?
): ({ x: number, y: number, z: number }, number, boolean)
	local pts = drivelinePoints
	local isBranch = false
	if branchIdx ~= nil and branchIdx > 0 and branches ~= nil and branches[branchIdx] ~= nil then
		local brPts = branches[branchIdx].points
		if #brPts >= 2 then
			pts = brPts
			isBranch = true
		end
	end
	local n = #pts
	if n == 0 then
		return { x = 0, y = fallbackY or 0.0, z = 0 }, 0.0, false
	end
	local idx = if isBranch then math.clamp(quadIdx, 1, n) else (((quadIdx - 1) % n) + 1)
	local center = pts[idx]
	local nextIdx = if isBranch then math.min(n, idx + 1) else ((idx % n) + 1)
	local prevIdx = if isBranch and idx == n then math.max(1, idx - 1) else idx
	local aPt = pts[prevIdx]
	local bPt = pts[nextIdx]
	local dx = bPt.x - aPt.x
	local dz = bPt.z - aPt.z
	local yawRad = if (dx * dx + dz * dz) > 1e-8 then math.atan2(dx, dz) else 0.0
	local halfH = 0.5 * (kartHeightMeters or 0.7)
	local quadY = if type(center.y) == "number" then center.y :: number else (fallbackY or 0.0)
	local targetY = quadY + halfH

	return { x = center.x, y = targetY, z = center.z }, yawRad, true
end

-- One driveline point back along the same loop or branch (TrackSector::rescue, src/tracks/track_sector.cpp:L144-L159:
-- the rescue goes to the predecessor of the last valid node, which "makes it less likely to fall in a rescue loop since
-- the kart moves back on each attempt"). Returns the pose unchanged when there is no allowed point behind it.
function CheckManager.stepRescueBack(
	pos: { x: number, y: number, z: number },
	yawRad: number,
	quadIdx: number,
	branchIdx: number,
	lap: number,
	nextCheckpoint: number,
	checkpoints: { TrackRegistry.CheckpointSpec },
	drivelinePoints: { { x: number, y: number?, z: number } },
	branches: { TrackRegistry.DrivelineBranch }?,
	kartHeightMeters: number?
): ({ x: number, y: number, z: number }, number, number, number)
	local prevIdx = quadIdx - 1
	if
		quadIdx <= 1
		or not CheckManager.isQuadAllowedForProgress(
			prevIdx,
			lap,
			nextCheckpoint,
			checkpoints,
			drivelinePoints,
			branchIdx,
			branches
		)
	then
		return pos, yawRad, quadIdx, branchIdx
	end
	local prevPos, prevYaw, valid = CheckManager.computeDrivelineQuadPose(
		drivelinePoints,
		prevIdx,
		pos.y,
		nil,
		kartHeightMeters,
		branches,
		branchIdx
	)
	if not valid then
		return pos, yawRad, quadIdx, branchIdx
	end
	return prevPos, prevYaw, prevIdx, branchIdx
end

-- Road-plane normal of a rescue quad (Quad::getNormal, src/tracks/drive_node.cpp:L81), as resolveClampedRescuePose
-- reports its quad index and branch index (main loop when branchIdx is 0/nil, else that branch). World up when the
-- track data predates `drivelineQuadNormals`.
function CheckManager.getRescueNormal(
	quadNormals: { TrackRegistry.QuadNormal }?,
	quadIdx: number,
	branches: { TrackRegistry.DrivelineBranch }?,
	branchIdx: number?
): TrackRegistry.QuadNormal
	if quadIdx <= 0 then
		return { x = 0, y = 1, z = 0 } -- start-position fallback: no quad
	end
	local list = quadNormals
	local useIdx = quadIdx
	if branchIdx ~= nil and branchIdx > 0 and branches ~= nil and branches[branchIdx] ~= nil then
		local br = branches[branchIdx]
		list = br.normals
		useIdx = math.clamp(quadIdx, 1, math.max(1, #br.points))
	elseif list ~= nil and #list > 0 then
		useIdx = ((quadIdx - 1) % #list) + 1
	end
	local n = if list ~= nil then list[useIdx] else nil
	if n ~= nil then
		return n
	end
	return { x = 0, y = 1, z = 0 }
end

-- Checkline-requirement clamp matching TrackSector::update (src/tracks/track_sector.cpp:L91-L118):
-- returns true iff quadIdx (or branch's entry/anchor quad) is within the active sector [prevChecklineQuad, nextChecklineQuad).
function CheckManager.isQuadAllowedForProgress(
	quadIdx: number,
	lap: number,
	nextCheckpoint: number,
	checkpoints: { TrackRegistry.CheckpointSpec },
	drivelinePoints: { { x: number, y: number?, z: number } },
	branchIdx: number?,
	branches: { TrackRegistry.DrivelineBranch }?
): boolean
	if #drivelinePoints == 0 or #checkpoints == 0 then
		return true
	end
	if lap < 0 and nextCheckpoint == 0 then
		return false
	end
	local checkQuad = quadIdx
	if branchIdx ~= nil and branchIdx > 0 and branches ~= nil and branches[branchIdx] ~= nil then
		-- Interpolate branch progress proportionally from fromQuad to toQuad (matches AIController.lua:L248-L253)
		local br = branches[branchIdx]
		local mainN = #drivelinePoints
		local fromQ = math.clamp(br.fromQuad + 1, 1, mainN)
		local toQ = math.clamp(br.toQuad + 1, 1, mainN)
		local span = (toQ - fromQ) % mainN
		local frac = math.clamp(quadIdx / math.max(1, #br.points + 1), 0.0, 1.0)
		checkQuad = ((fromQ - 1 + math.floor(span * frac + 0.5)) % mainN) + 1
	end
	local nextQ = CheckManager.getCheckpointQuadIndex(checkpoints, nextCheckpoint, drivelinePoints)
	if nextQ == nil then
		return true
	end
	local bounded = false
	for _, prevGroup in predecessorGroups(checkpoints, nextCheckpoint) do
		local prevQ = CheckManager.getCheckpointQuadIndex(checkpoints, prevGroup, drivelinePoints)
		if prevQ ~= nil then
			bounded = true
			local inside = if prevQ < nextQ
				then checkQuad >= prevQ and checkQuad < nextQ
				else checkQuad >= prevQ or checkQuad < nextQ
			if inside then
				return true
			end
		end
	end
	return not bounded
end

function CheckManager.findNearestQuadIndex(
	drivelinePoints: { { x: number, y: number?, z: number } },
	x: number,
	z: number,
	hintQuadIdx: number?,
	y: number?,
	maxVerticalDeltaM: number?
): (number, number)
	local n = #drivelinePoints
	if n == 0 then
		return 0, math.huge
	end
	local maxDY = maxVerticalDeltaM or 6.0
	local function search(enforceY: boolean): (number, number)
		local bestIdx = 0
		local bestDistSq = math.huge
		local bestHintDist = math.huge
		for i = 1, n do
			local pt = drivelinePoints[i]
			local dy = if y ~= nil and type(pt.y) == "number" then math.abs((pt.y :: number) - y) else 0.0
			if not enforceY or dy <= maxDY then
				local dx = pt.x - x
				local dz = pt.z - z
				local d2 = dx * dx + dz * dz + dy * dy
				if d2 < bestDistSq - 1e-6 then
					bestDistSq = d2
					bestIdx = i
					bestHintDist = if hintQuadIdx ~= nil then math.abs(i - hintQuadIdx) else 0
				elseif hintQuadIdx ~= nil and math.abs(d2 - bestDistSq) <= 1e-6 then
					local hd = math.abs(i - hintQuadIdx)
					if hd < bestHintDist then
						bestIdx = i
						bestHintDist = hd
					end
				end
			end
		end
		return bestIdx, bestDistSq
	end
	if y ~= nil then
		local idxY, d2Y = search(true)
		if idxY > 0 and d2Y <= 625.0 then
			return idxY, d2Y
		end
	end
	return search(false)
end

-- Branch-aware nearest-quad lookup with vertical proximity matching.
-- Returns (quadIdx, branchIdx) where branchIdx == 0 for main driveline and 1..N for drivelineBranches.
function CheckManager.findNearestQuadOnGraph(
	drivelinePoints: { { x: number, y: number?, z: number } },
	branches: { TrackRegistry.DrivelineBranch }?,
	pos: { x: number, y: number, z: number },
	currentBranchIdx: number?,
	hintQuadIdx: number?,
	maxVerticalDeltaM: number?
): (number, number)
	local maxDY = maxVerticalDeltaM or 6.0
	local activeBranch = currentBranchIdx or 0
	local mainIdx, mainD2 = CheckManager.findNearestQuadIndex(
		drivelinePoints,
		pos.x,
		pos.z,
		if activeBranch == 0 then hintQuadIdx else nil,
		pos.y,
		maxDY
	)
	local bestIdx = mainIdx
	local bestBranch = 0
	local bestD2 = mainD2

	if branches ~= nil then
		for bIdx, br in ipairs(branches) do
			if #br.points >= 2 then
				local bQuad, bD2 = CheckManager.findNearestQuadIndex(
					br.points,
					pos.x,
					pos.z,
					if activeBranch == bIdx then hintQuadIdx else nil,
					pos.y,
					maxDY
				)
				-- Stay on active branch if within road width, or enter branch when closer than main loop
				if bQuad > 0 and (bD2 < bestD2 or (activeBranch == bIdx and bD2 <= 144.0 and bQuad < #br.points)) then
					bestIdx = bQuad
					bestBranch = bIdx
					bestD2 = bD2
				end
			end
		end
	end
	if bestIdx <= 0 then
		bestIdx, bestD2 = CheckManager.findNearestQuadIndex(
			drivelinePoints,
			pos.x,
			pos.z,
			if activeBranch == 0 then hintQuadIdx else nil
		)
		bestBranch = 0
		if branches ~= nil then
			for bIdx, br in ipairs(branches) do
				if #br.points >= 2 then
					local bQuad, bD2 = CheckManager.findNearestQuadIndex(
						br.points,
						pos.x,
						pos.z,
						if activeBranch == bIdx then hintQuadIdx else nil
					)
					if
						bQuad > 0 and (bD2 < bestD2 or (activeBranch == bIdx and bD2 <= 144.0 and bQuad < #br.points))
					then
						bestIdx = bQuad
						bestBranch = bIdx
						bestD2 = bD2
					end
				end
			end
		end
	end
	return bestIdx, bestBranch
end

-- Resolves the safe predecessor checkline quad behind `nextCheckpoint` (never forward to `nextQ - 1`).
-- For a single-checkpoint track (lap line only, prevGroup == 0 and nextCheckpoint == 0), steps one quad
-- past the lap line so rescuing never places a kart directly behind an armed lap line.
local function resolvePreviousCheckpointQuad(
	checkpoints: { TrackRegistry.CheckpointSpec },
	nextCheckpoint: number,
	drivelinePoints: { { x: number, y: number?, z: number } },
	refQuadIdx: number
): number?
	local n = #drivelinePoints
	if n == 0 then
		return nil
	end
	local preds = predecessorGroups(checkpoints, nextCheckpoint)
	local bestQ: number? = nil
	local bestDist = math.huge
	local bestGroup = -1
	for _, prevGroup in preds do
		local pq = CheckManager.getCheckpointQuadIndex(checkpoints, prevGroup, drivelinePoints)
		if pq ~= nil then
			local dist = if refQuadIdx > 0
				then math.min(math.abs(pq - refQuadIdx), n - math.abs(pq - refQuadIdx))
				else 0
			if bestQ == nil or dist < bestDist then
				bestQ = pq
				bestDist = dist
				bestGroup = prevGroup
			end
		end
	end
	if bestQ == nil then
		return nil
	end
	if bestGroup == 0 and nextCheckpoint == 0 then
		return (bestQ % n) + 1
	end
	return bestQ
end

-- Resolves rescue placement from recorded lastRescuePose, clamped so placement is never ahead of nextCheckpoint
-- and NEVER warped forward to `nextQ - 1` (which caused the bridge-on-the-sea free-lap glitch when crossing a
-- checkline airborne before `lastRescueQuadIdx` advanced).
-- Branch-aware: preserves branch identity when allowed; otherwise clamps to the last crossed checkline quad.
-- When lastRescuePose is unrecorded (lastRescueQuadIdx <= 0), falls back to the nearest allowed driveline quad
-- (or the last crossed checkline quad when lap >= 0).
function CheckManager.resolveClampedRescuePose(
	lastRescueQuadIdx: number,
	lastRescuePos: { x: number, y: number, z: number },
	lastRescueYawRad: number,
	checkpoints: { TrackRegistry.CheckpointSpec },
	lap: number,
	nextCheckpoint: number,
	drivelinePoints: { { x: number, y: number?, z: number } },
	startPos: { x: number, y: number, z: number },
	startYawRad: number?,
	_worldQuery: RescueWorldQuery?,
	kartHeightMeters: number?,
	currentPos: { x: number, y: number, z: number }?,
	lastRescueBranchIdx: number?,
	branches: { TrackRegistry.DrivelineBranch }?
): ({ x: number, y: number, z: number }, number, number, number)
	local branchIdx = lastRescueBranchIdx or 0
	if
		lastRescueQuadIdx > 0
		and CheckManager.isQuadAllowedForProgress(
			lastRescueQuadIdx,
			lap,
			nextCheckpoint,
			checkpoints,
			drivelinePoints,
			branchIdx,
			branches
		)
	then
		return { x = lastRescuePos.x, y = lastRescuePos.y, z = lastRescuePos.z },
			lastRescueYawRad,
			lastRescueQuadIdx,
			branchIdx
	end
	local n = #drivelinePoints
	local isPreStart = lap < 0 and nextCheckpoint == 0
	if not isPreStart and lastRescueQuadIdx > 0 and n > 0 then
		if branchIdx > 0 and branches ~= nil and branches[branchIdx] ~= nil and #branches[branchIdx].points >= 2 then
			-- Branch-aware clamp: keep within current branch only if allowed.
			local br = branches[branchIdx]
			local clampedBrQ = math.clamp(lastRescueQuadIdx, 1, #br.points)
			if
				CheckManager.isQuadAllowedForProgress(
					clampedBrQ,
					lap,
					nextCheckpoint,
					checkpoints,
					drivelinePoints,
					branchIdx,
					branches
				)
			then
				local qPos, qYaw, valid = CheckManager.computeDrivelineQuadPose(
					drivelinePoints,
					clampedBrQ,
					lastRescuePos.y,
					nil,
					kartHeightMeters,
					branches,
					branchIdx
				)
				if valid then
					return qPos, qYaw, clampedBrQ, branchIdx
				end
			end
		end
		-- Clamp back to the last crossed checkline quad (matches TrackSector::rescue), NEVER forward to nextQ - 1.
		local prevQ = resolvePreviousCheckpointQuad(checkpoints, nextCheckpoint, drivelinePoints, lastRescueQuadIdx)
		if prevQ ~= nil then
			local qPos, qYaw, valid =
				CheckManager.computeDrivelineQuadPose(drivelinePoints, prevQ, lastRescuePos.y, nil, kartHeightMeters)
			if valid then
				return qPos, qYaw, prevQ, 0
			end
		end
	end
	if n > 0 then
		local refPos = currentPos or startPos
		local nearestQ, nearestBr =
			CheckManager.findNearestQuadOnGraph(drivelinePoints, branches, refPos, branchIdx, nil)
		if nearestQ > 0 then
			if
				not isPreStart
				and not CheckManager.isQuadAllowedForProgress(
					nearestQ,
					lap,
					nextCheckpoint,
					checkpoints,
					drivelinePoints,
					nearestBr,
					branches
				)
			then
				local prevQ = resolvePreviousCheckpointQuad(checkpoints, nextCheckpoint, drivelinePoints, nearestQ)
				if prevQ ~= nil then
					local qPos, qYaw, valid =
						CheckManager.computeDrivelineQuadPose(drivelinePoints, prevQ, startPos.y, nil, kartHeightMeters)
					if valid then
						return qPos, qYaw, prevQ, 0
					end
				end
			else
				local qPos, qYaw, valid = CheckManager.computeDrivelineQuadPose(
					drivelinePoints,
					nearestQ,
					startPos.y,
					nil,
					kartHeightMeters,
					branches,
					nearestBr
				)
				if valid then
					return qPos, qYaw, nearestQ, nearestBr
				end
			end
		end
	end
	return { x = startPos.x, y = startPos.y, z = startPos.z }, startYawRad or 0.0, 0, 0
end

-- Projects a rescue target onto the real surface (Track::findGround, src/tracks/track.cpp:L2958-L2979, called from
-- World::moveKartTo, src/modes/world.cpp:L952-L954): origin = hit + normal * suspension rest. Rejects reset/ignore
-- materials (track.cpp:L2924-L2933) and hits more than maxDrop below the target (track.cpp:L2937).
-- The probe starts KartTuning.rescuePlacement.probeUpM above the target so a floor above the driveline quad (covered
-- hut) is found instead of the terrain beneath it (divergence logged in docs/divergences.md).
-- Returns the snapped position, or nil when there is no valid surface.
function CheckManager.findRescueGround(
	pos: { x: number, y: number, z: number },
	worldQuery: RescueWorldQuery,
	maxDropMeters: number?,
	up: { x: number, y: number, z: number }?
): { x: number, y: number, z: number }?
	local cfg = KartTuning.rescuePlacement
	local maxDrop = maxDropMeters or cfg.maxDropM
	-- Track::findGround casts along the kart's own down (basis * (0, -10000, 0), track.cpp:L2961), i.e. into a
	-- banked or slanted quad rather than straight down.
	local upDir = up or { x = 0, y = 1, z = 0 }
	local origin = {
		x = pos.x + upDir.x * cfg.probeUpM,
		y = pos.y + upDir.y * cfg.probeUpM,
		z = pos.z + upDir.z * cfg.probeUpM,
	}
	local hit = worldQuery.raycast(origin, { x = -upDir.x, y = -upDir.y, z = -upDir.z }, cfg.probeUpM + maxDrop)
	if hit == nil then
		return nil
	end
	local mat = SurfaceMaterials.get((hit :: any).materialName)
	if mat.ignore or mat.reset or mat.collisionReaction == "reset" then
		return nil
	end
	-- t.setOrigin(hit_point + normal * offset) (track.cpp:L2974); a surface facing away from the quad plane (a wall
	-- beside the probe) falls back to the quad normal.
	local n = upDir
	if hit.normal ~= nil then
		local hn = hit.normal
		if hn.x * upDir.x + hn.y * upDir.y + hn.z * upDir.z > 0.5 then
			n = hn
		end
	end
	local rest = KartTuning.suspension.rest
	return { x = hit.point.x + n.x * rest, y = hit.point.y + n.y * rest, z = hit.point.z + n.z * rest }
end

-- A wall or ceiling quad (smash-dark's upside-down road). STK puts the kart at the quad centre, turns it onto the quad
-- plane and only then applies the heading to the next node, measured in that plane (getRescueTransform,
-- linear_world.cpp:L853-L866; angle to next, drive_node.cpp:L81-L83). The recorded target sits kart-half-height above
-- the centre in world Y, so move that offset onto the normal and return the heading in the quad's frame.
function CheckManager.orientSteepRescue(
	pos: { x: number, y: number, z: number },
	yawRad: number,
	points: { { x: number, y: number?, z: number } },
	kartHeightMeters: number?,
	up: { x: number, y: number, z: number }
): ({ x: number, y: number, z: number }, number)
	if up.y >= KartTuning.rescuePlacement.steepNormalY then
		return pos, yawRad
	end
	local halfH = 0.5 * (kartHeightMeters or 0.7)
	local center = { x = pos.x, y = pos.y - halfH, z = pos.z }
	local moved = { x = center.x + up.x * halfH, y = center.y + up.y * halfH, z = center.z + up.z * halfH }
	local n = #points
	local nearest, nearestSq = 0, math.huge
	for i, p in points do
		local dx, dy, dz = p.x - center.x, (p.y or center.y) - center.y, p.z - center.z
		local sq = dx * dx + dy * dy + dz * dz
		if sq < nearestSq then
			nearest, nearestSq = i, sq
		end
	end
	if n < 2 or nearest == 0 then
		return moved, yawRad
	end
	local a, b = points[nearest], points[(nearest % n) + 1]
	local ahead = { x = b.x - a.x, y = (b.y or center.y) - (a.y or center.y), z = b.z - a.z }
	local tilt = Math3D.quatShortestArc({ x = 0, y = 1, z = 0 }, Math3D.normalize(up, { x = 0, y = 1, z = 0 }))
	local localDir = Math3D.quatRotateVec(Math3D.quatConjugate(tilt), ahead)
	if localDir.x * localDir.x + localDir.z * localDir.z < 1e-8 then
		return moved, yawRad
	end
	return moved, math.atan2(localDir.x, localDir.z)
end

-- Post-rescue assertion: snaps the target onto the drivable surface below it (findRescueGround).
-- If ground is missing or reset/ignore, snaps to the nearest driveline quad center and returns ok=false.
function CheckManager.verifyRescuePlacement(
	pos: { x: number, y: number, z: number },
	yawRad: number,
	drivelinePoints: { { x: number, y: number?, z: number } },
	worldQuery: RescueWorldQuery?,
	kartHeightMeters: number?,
	maxGroundDistMeters: number?,
	branches: { TrackRegistry.DrivelineBranch }?,
	branchIdx: number?,
	upNormal: { x: number, y: number, z: number }?,
	quadNormals: { TrackRegistry.QuadNormal }?
): ({ x: number, y: number, z: number }, number, boolean, string?, {
	x: number,
	y: number,
	z: number,
})
	local up = upNormal or { x = 0, y = 1, z = 0 }
	local branch = if branches ~= nil and branchIdx ~= nil then branches[branchIdx] else nil
	pos, yawRad = CheckManager.orientSteepRescue(
		pos,
		yawRad,
		if branch ~= nil then branch.points else drivelinePoints,
		kartHeightMeters,
		up
	)
	if worldQuery == nil then
		return pos, yawRad, true, nil, up
	end
	local maxDist = maxGroundDistMeters or KartTuning.rescuePlacement.maxDropM
	local snapped = CheckManager.findRescueGround(pos, worldQuery :: RescueWorldQuery, maxDist, up)
	if snapped ~= nil then
		return snapped, yawRad, true, nil, up
	end
	local nearestQ, nearestBr = CheckManager.findNearestQuadOnGraph(drivelinePoints, branches, pos, branchIdx or 0, nil)
	if nearestQ > 0 then
		local quadPoints = if nearestBr > 0 and branches ~= nil then branches[nearestBr].points else drivelinePoints
		local nPts = #quadPoints
		-- Step back up to 8 quads along the active branch/main loop to clear ungrounded gaps (e.g. xuniav elevator).
		for back = 0, math.min(8, math.max(0, nPts - 1)) do
			local candQ = if nearestBr > 0 then math.max(1, nearestQ - back) else (((nearestQ - 1 - back) % nPts) + 1)
			local candPos, candYaw = CheckManager.computeDrivelineQuadPose(
				drivelinePoints,
				candQ,
				pos.y,
				nil,
				kartHeightMeters,
				branches,
				nearestBr
			)
			local candUp = CheckManager.getRescueNormal(quadNormals, candQ, branches, nearestBr)
			candPos, candYaw = CheckManager.orientSteepRescue(candPos, candYaw, quadPoints, kartHeightMeters, candUp)
			local candGround = CheckManager.findRescueGround(candPos, worldQuery :: RescueWorldQuery, maxDist, candUp)
			if candGround ~= nil then
				return candGround,
					candYaw,
					true,
					if back > 0
						then string.format(
							"no drivable ground below rescue target; stepped back %d quad(s) to #%d (branch %d)",
							back,
							candQ,
							nearestBr
						)
						else nil,
					candUp
			end
		end
		local snapPos, snapYaw = CheckManager.computeDrivelineQuadPose(
			drivelinePoints,
			nearestQ,
			pos.y,
			nil,
			kartHeightMeters,
			branches,
			nearestBr
		)
		local snapUp = CheckManager.getRescueNormal(quadNormals, nearestQ, branches, nearestBr)
		snapPos, snapYaw = CheckManager.orientSteepRescue(snapPos, snapYaw, quadPoints, kartHeightMeters, snapUp)
		return snapPos,
			snapYaw,
			false,
			string.format(
				"no drivable ground within %.2fm below (%.2f, %.2f, %.2f); snapped to quad #%d (branch %d)",
				maxDist,
				pos.x,
				pos.y,
				pos.z,
				nearestQ,
				nearestBr
			),
			snapUp
	end
	return pos, yawRad, false, "no drivable ground below rescue placement and no driveline quads", up
end

-- Computes the 3D forward tangent vector along the driveline (or active branch) and whether
-- the quad is a fork node with multiple successors (src/modes/linear_world.cpp:L1058-L1063,
-- src/tracks/drive_node.cpp:L47-L57, STK 1.5).
function CheckManager.getDrivelineQuadDirection(
	drivelinePoints: { { x: number, y: number?, z: number } },
	quadIdx: number,
	branches: { TrackRegistry.DrivelineBranch }?,
	branchIdx: number?
): ({ x: number, y: number, z: number }, boolean)
	local aPt: { x: number, y: number?, z: number }
	local bPt: { x: number, y: number?, z: number }
	local isFork = false

	if
		branchIdx ~= nil
		and branchIdx > 0
		and branches ~= nil
		and branches[branchIdx] ~= nil
		and #branches[branchIdx].points >= 2
	then
		local br = branches[branchIdx]
		local pts = br.points
		local n = #pts
		local idx = math.clamp(quadIdx, 1, n)
		if idx < n then
			aPt = pts[idx]
			bPt = pts[idx + 1]
		else
			local mergePt = drivelinePoints[br.toQuad]
			if mergePt ~= nil then
				local lastPt = pts[n]
				local dx = mergePt.x - lastPt.x
				local dz = mergePt.z - lastPt.z
				if dx * dx + dz * dz > 1e-8 then
					aPt = lastPt
					bPt = mergePt
				else
					aPt = pts[n - 1]
					bPt = lastPt
				end
			else
				aPt = pts[n - 1]
				bPt = pts[n]
			end
		end
	else
		local n = #drivelinePoints
		if n < 2 then
			return { x = 0, y = 0, z = 0 }, false
		end
		local idx = ((quadIdx - 1) % n) + 1
		local nextIdx = (idx % n) + 1
		aPt = drivelinePoints[idx]
		bPt = drivelinePoints[nextIdx]
		if branches ~= nil then
			for _, br in branches do
				if br.fromQuad == idx and #br.points >= 2 then
					isFork = true
					break
				end
			end
		end
	end

	local ay = if type(aPt.y) == "number" then aPt.y :: number else 0.0
	local by = if type(bPt.y) == "number" then bPt.y :: number else 0.0
	return { x = bPt.x - aPt.x, y = by - ay, z = bPt.z - aPt.z }, isFork
end

return table.freeze(CheckManager)
