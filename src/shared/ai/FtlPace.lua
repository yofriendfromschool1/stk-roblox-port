--!strict
-- src/shared/ai/FtlPace.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/skidding_ai.cpp:L1869-L1986 (computeNearestKarts: kart ahead / behind by race
-- position, distance to the leader and to the player) and L2069-L2090 (handleBraking's follow-the-leader rule)
-- (STK 1.5 rev 18627).
--
-- Follow the Leader inputs of the race AI. Pure: the server and the headless tests feed it the same racer list.
-- Distances are signed metres along the driveline, negative behind the start line, as STK's getOverallDistance is
-- (race/LapDistance). This tracker keeps them without a lap counter: Follow the Leader has no laps to finish.

local ItemTuning = require("../ItemTuning")
local LapDistance = require("../race/LapDistance")
local KartSolver = require("../sim/KartSolver")
local Math3D = require("../sim/Math3D")
local RaceModeTuning = require("../race/modes/RaceModeTuning")

export type Racer = {
	sid: string,
	state: KartSolver.KartState,
	lapDistance: number, -- metres from driveline node 1 (AIController.AIState.lapDistance)
	rank: number?, -- race position among the karts still in; nil once eliminated
	isHuman: boolean,
}

export type Tracker = {
	lapLength: number,
	last: { [string]: number },
	distance: { [string]: number },
}

-- "race": no restraint; "coast": lift off; "brake": brake.
export type Pace = "race" | "coast" | "brake"

local FtlPace = {}

function FtlPace.create(lapLength: number): Tracker
	return { lapLength = lapLength, last = {}, distance = {} }
end

-- Unwrapped distance of one kart. A first sample from the far end of the loop is behind the line.
function FtlPace.track(tracker: Tracker, sid: string, lapDistance: number): number
	local length = tracker.lapLength
	local last = tracker.last[sid]
	local total: number
	if last == nil then
		total = LapDistance.signed(lapDistance, length, false)
	else
		local step = (lapDistance - last + length * 0.5) % length - length * 0.5
		total = tracker.distance[sid] + step
	end
	tracker.last[sid] = lapDistance
	tracker.distance[sid] = total
	return total
end

function FtlPace.trackAll(tracker: Tracker, racers: { Racer })
	for _, r in racers do
		FtlPace.track(tracker, r.sid, r.lapDistance)
	end
end

-- Fill the Follow the Leader fields of one AI's context (an AIController.AIContext). Call trackAll first.
function FtlPace.applyContext(ctx: any, tracker: Tracker, selfSid: string, leaderSid: string, racers: { Racer })
	local me: Racer? = nil
	local leader: Racer? = nil
	for _, r in racers do
		if r.sid == selfSid then
			me = r
		end
		if r.sid == leaderSid then
			leader = r
		end
	end
	if me == nil or leader == nil or me.rank == nil then
		return
	end
	local myDistance = tracker.distance[selfSid] or 0
	local myRank = me.rank :: number
	local invRot = Math3D.quatConjugate(me.state.rot)

	-- kart_ahead / kart_behind are the neighbours by position, eliminated karts excluded (L1873-L1892)
	ctx.nearestAheadDist, ctx.aheadAngleAbs = 999.0, 3.14
	ctx.nearestBehindDist, ctx.behindAngleAbs = 999.0, 3.14
	ctx.aheadInvuln, ctx.behindInvuln, ctx.aheadHasShield = false, false, false
	local humansAhead = 0
	local playerDistance: number? = nil
	for _, r in racers do
		if r.rank == nil then
			continue
		end
		local d = tracker.distance[r.sid] or 0
		if r.isHuman then
			-- the player the others pace themselves against: overall_distance[n-1], the last human (L1961)
			playerDistance = if playerDistance == nil then d else math.min(playerDistance, d)
			if r.sid ~= selfSid and d > myDistance then
				humansAhead += 1
			end
		end
		if r.sid == selfSid then
			continue
		end
		local ahead = r.rank == myRank - 1
		if not ahead and r.rank ~= myRank + 1 then
			continue
		end
		local lc = Math3D.quatRotateVec(invRot, Math3D.sub(r.state.pos, me.state.pos))
		local angle = math.atan2(math.abs(lc.x), math.abs(lc.z))
		if ahead then
			ctx.nearestAheadDist = math.max(0, d - myDistance)
			ctx.aheadAngleAbs = angle
			ctx.aheadInvuln = r.state.itemEffect.invulnerableTicks > 0
			ctx.aheadHasShield = r.state.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
		else
			ctx.nearestBehindDist = math.max(0, myDistance - d)
			ctx.behindAngleAbs = angle
			ctx.behindInvuln = r.state.itemEffect.invulnerableTicks > 0
		end
	end

	local isLeader = selfSid == leaderSid
	ctx.ftlMode = true
	ctx.ftlLeader = isLeader
	ctx.ftlDistanceLeader = (tracker.distance[leaderSid] or 0) - myDistance
	ctx.ftlLeaderSpeed = leader.state.speed
	ctx.ftlInitialPosition = if isLeader then 1 else 2
	-- position_among_ai, from the live race position (L1954)
	ctx.aiPos = math.max(1, myRank - humansAhead)
	if isLeader then
		-- "Force best driving when ... FTL leaders": own - 999999.9 (L1945-L1948)
		ctx.distToPlayer = -RaceModeTuning.FTL_LEADER_TARGET_DISTANCE
		ctx.aiPos = 1
	else
		local toPlayer = if playerDistance ~= nil then myDistance - playerDistance else 0
		local gap = ctx.ftlDistanceLeader
		ctx.distToPlayer = if gap > RaceModeTuning.FTL_FOLLOW.catchUpGapMeters
			then math.min(toPlayer, -gap)
			else toPlayer
	end
end

-- How a follower restrains itself, `gap` metres behind the leader (negative: it has passed).
-- Upstream brakes, and so reverses, whenever gap < 2 (L2077-L2083). OpenKart closes on the leader at a speed that
-- shrinks with the gap, and never brakes slowly enough to select reverse (docs/divergences.md).
function FtlPace.pace(gap: number, speed: number, leaderSpeed: number): Pace
	local tuning = RaceModeTuning.FTL_FOLLOW
	local wanted = math.max(0, leaderSpeed) + (gap - tuning.holdGapMeters) * tuning.closingPerMeter
	wanted = math.max(wanted, if gap < 0 then 0 else tuning.minSpeedMps)
	if speed <= wanted + tuning.coastMarginMps then
		return "race"
	end
	local tooClose = gap < RaceModeTuning.FTL_BRAKE_LEADER_DISTANCE
	if speed > tuning.brakeMinSpeedMps and (tooClose or speed > wanted + tuning.brakeMarginMps) then
		return "brake"
	end
	return "coast"
end

-- A follower this close behind holds back speed items.
function FtlPace.isNearLeader(gap: number): boolean
	return gap < RaceModeTuning.FTL_FOLLOW.noBoostGapMeters
end

return table.freeze(FtlPace)
