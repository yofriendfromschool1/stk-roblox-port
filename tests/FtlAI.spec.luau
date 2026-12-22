--!strict
-- tests/FtlAI.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Follow the Leader AI: signed race distances, follower pacing, and whole headless matches on real drivelines.

local AIController = require("../src/shared/ai/AIController")
local AIWorld = require("./support/AIWorld")
local FtlPace = require("../src/shared/ai/FtlPace")
local FtlSim = require("./support/FtlSim")
local RaceModeTuning = require("../src/shared/race/modes/RaceModeTuning")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function racer(sid: string, x: number, lapDistance: number, rank: number?, human: boolean): FtlPace.Racer
	local r = AIWorld.racer(AIWorld.squareTrack(), x, 0, math.pi * 0.5, 10)
	return { sid = sid, state = r.kart, lapDistance = lapDistance, rank = rank, isHuman = human }
end

local tests: { TestCase } = {
	{
		name = "a kart on the rear grid is behind the line, not a lap ahead of the leader",
		fn = function()
			local t = FtlPace.create(1000)
			check(FtlPace.track(t, "leader", 5) == 5)
			check(FtlPace.track(t, "rear", 970) == -30, "back half of the loop = behind the start line")
			check(FtlPace.track(t, "rear", 995) == -5)
			check(FtlPace.track(t, "rear", 8) == 8, "crossing the line adds, it does not drop a lap")
			check(FtlPace.track(t, "leader", 990) == -10, "and going back over it subtracts")
		end,
	},
	{
		name = "followers restrain near the leader and never brake into reverse",
		fn = function()
			check(FtlPace.pace(40, 25, 20) == "race", "far behind: full throttle")
			check(FtlPace.pace(6, 20, 20) == "race", "at the hold gap and matched speed")
			check(FtlPace.pace(4, 20, 18) ~= "race", "closing too fast")
			check(FtlPace.pace(1, 20, 18) == "brake", "about to rear-end")
			check(FtlPace.pace(-3, 20, 18) == "brake", "past the leader")
			for _, speed in { 0, 1, 3, 5 } do
				check(FtlPace.pace(-3, speed, 0) ~= "brake", "braking at " .. speed .. " m/s would reverse")
			end
			check(FtlPace.pace(3, 3, 0) == "race", "behind a stopped leader a follower keeps rolling")
		end,
	},
	{
		name = "ahead / behind karts follow race positions and skip eliminated karts",
		fn = function()
			local racers = {
				racer("leader", 30, 130, 1, false),
				racer("out", 24, 124, nil, false),
				racer("me", 12, 112, 2, false),
				racer("human", 6, 106, 3, true),
			}
			local tracker = FtlPace.create(1000)
			FtlPace.trackAll(tracker, racers)
			local ctx: AIController.AIContext = {}
			FtlPace.applyContext(ctx, tracker, "me", "leader", racers)
			check(ctx.nearestAheadDist == 18, "the eliminated kart between is not the target")
			check(ctx.nearestBehindDist == 6)
			check(ctx.ftlDistanceLeader == 18)
			check(ctx.distToPlayer == 6, "paces against the player")
			check(ctx.aiPos == 2 and ctx.ftlLeader == false)
			local lead: AIController.AIContext = {}
			FtlPace.applyContext(lead, tracker, "leader", "leader", racers)
			check(lead.distToPlayer == -RaceModeTuning.FTL_LEADER_TARGET_DISTANCE, "leader reads far behind: uncapped")
			check(lead.nearestAheadDist == 999.0 and lead.aiPos == 1)
		end,
	},
	{
		name = "a whole match: the leader keeps pace, followers race forward and are removed from the back",
		fn = function()
			local m = FtlSim.run("sandtrack", 6, "hard", 75)
			local summary = FtlSim.describe(m)
			check(m.leaderMeanSpeed > 20, summary)
			check(m.leaderStoppedSeconds < 5, summary)
			check(m.followerReverseSeconds < 0.5, summary)
			check(m.followerStoppedSeconds < 20, summary) -- five karts, hits included (was 150+ s)
			check(m.rescues == 0, summary)
			check(m.followerMeanGap > 0 and m.followerMeanGap < 150, summary)
			check(#m.eliminations >= 3, summary)
			for _, e in m.eliminations do
				check(not e.wasAhead, "eliminated for passing the leader: " .. summary)
			end
		end,
	},
	{
		name = "behind a slow leader the followers queue instead of passing, stopping or reversing",
		fn = function()
			local m = FtlSim.run("scotland", 6, "best", 65, { leaderTargetSpeed = 11 })
			local summary = FtlSim.describe(m)
			check(m.followerAheadFraction < 0.05, summary)
			check(m.followerMeanGap > 0 and m.followerMeanGap < 20, summary)
			check(m.followerReverseSeconds < 0.5, summary)
			check(m.followerStoppedSeconds < 6, summary)
			check(m.rescues == 0, summary)
		end,
	},
}

return tests
