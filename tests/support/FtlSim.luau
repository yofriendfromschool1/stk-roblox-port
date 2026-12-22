--!strict
-- tests/support/FtlSim.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Headless Follow the Leader match: the server's FTL loop (standings, mode clock, AI context, items, projectiles,
-- kart contacts, rescues) on a real track's driveline, flattened onto open ground. Deterministic.

local AIController = require("../../src/shared/ai/AIController")
local AIWorld = require("./AIWorld")
local CheckManager = require("../../src/shared/race/CheckManager")
local Flyable = require("../../src/shared/sim/Flyable")
local FtlPace = require("../../src/shared/ai/FtlPace")
local FollowTheLeader = require("../../src/shared/race/modes/FollowTheLeader")
local ItemEffectState = require("../../src/shared/sim/ItemEffectState")
local ItemTuning = require("../../src/shared/ItemTuning")
local ItemWorld = require("../../src/shared/items/ItemWorld")
local KartSolver = require("../../src/shared/sim/KartSolver")
local KartTuning = require("../../src/shared/KartTuning")
local Math3D = require("../../src/shared/sim/Math3D")
local PowerupManager = require("../../src/shared/items/PowerupManager")
local RaceGrid = require("../../src/shared/race/RaceGrid")
local RaceState = require("../../src/shared/sim/RaceState")
local Standings = require("../../src/shared/race/Standings")
local TestDummyKart = require("../../src/shared/race/TestDummyKart")
local TrackRegistry = require("../../src/shared/track/TrackRegistry")

type Vec3 = Math3D.Vec3

local DT = 1 / 120

export type Kart = {
	id: number,
	sid: string,
	state: KartSolver.KartState,
	ai: AIController.AIState,
	trueDistance: number, -- unwrapped metres along the driveline, negative behind the start line
	lastArc: number,
	aheadTicks: number, -- ticks a follower spent past the leader
	aliveTicks: number,
	gapSum: number,
	stoppedTicks: number, -- under 2 m/s
	reverseTicks: number, -- moving backwards
	rescues: number,
	leaderBumps: number,
}

export type Metrics = {
	seconds: number,
	eliminations: { { sid: string, time: number, wasAhead: boolean } },
	leaderMeanSpeed: number,
	leaderStoppedSeconds: number,
	leaderDistance: number,
	followerMeanGap: number, -- metres behind the leader while alive
	followerAheadFraction: number, -- share of follower time spent past the leader
	followerStoppedSeconds: number,
	followerReverseSeconds: number,
	rescues: number,
	leaderBumps: number,
	leaderHits: number,
	itemsFired: number,
}

local FtlSim = {}

local function flatten(track: any): (any, any, any)
	local pts: { AIController.DrivelinePoint } = {}
	for i, p in track.drivelineQuadCenters do
		pts[i] = { x = p.x, y = 0, z = p.z }
	end
	local checks: { any } = {}
	for i, c in track.checkpoints do
		local copy = table.clone(c)
		copy.p1 = { x = c.p1.x, y = 0, z = c.p1.z }
		copy.p2 = { x = c.p2.x, y = 0, z = c.p2.z }
		checks[i] = copy
	end
	local items: { any } = {}
	for i, it in track.items or {} do
		local copy = table.clone(it)
		copy.pos = { it.pos[1], 0.9, it.pos[3] }
		items[i] = copy
	end
	return pts, checks, items
end

-- Closest point of the closed driveline to `pos`, as arc length from node 1.
local function arcOf(pts: { AIController.DrivelinePoint }, cum: { number }, pos: Vec3): number
	local best, bestD = 0.0, math.huge
	for i = 1, #pts do
		local a, b = pts[i], pts[(i % #pts) + 1]
		local sx, sz = b.x - a.x, b.z - a.z
		local len2 = sx * sx + sz * sz
		local t = if len2 > 1e-8 then math.clamp(((pos.x - a.x) * sx + (pos.z - a.z) * sz) / len2, 0, 1) else 0
		local d = (pos.x - a.x - sx * t) ^ 2 + (pos.z - a.z - sz * t) ^ 2
		if d < bestD then
			best, bestD = cum[i] + t * math.sqrt(len2), d
		end
	end
	return best
end

export type Options = {
	leaderTargetSpeed: number?, -- the leader lifts off above this (m/s): a slowed leader the followers must not pass
}

function FtlSim.run(trackId: string, numKarts: number, difficulty: string, seconds: number, opts: Options?): Metrics
	local options: Options = opts or {}
	local track = TrackRegistry.get(trackId) :: any
	local pts, checks, items = flatten(track)
	local cum: { number } = {}
	local total = 0.0
	for i = 1, #pts do
		cum[i] = total
		local a, b = pts[i], pts[(i % #pts) + 1]
		total += math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
	end
	local world = AIWorld.world(nil)
	local clock = RaceState.create(99999)
	local itemWorld = ItemWorld.fromArenaSpec({ items = items }, "FOLLOW_THE_LEADER")
	local flyableWorld = Flyable.createWorld()
	local powerupMgr = PowerupManager.new("FOLLOW_THE_LEADER", numKarts, ItemTuning.IMPLEMENTED_POWERUPS, difficulty)
	local startPos = { x = track.startPos.x, y = 0.3, z = track.startPos.z }
	local yaw = track.startYawRad
	local fwdX, fwdZ = math.sin(yaw), math.cos(yaw)

	local ids: { string } = {}
	local karts: { Kart } = {}
	local bySid: { [string]: Kart } = {}
	local startArc = arcOf(pts, cum, startPos)
	for i = 1, numKarts do
		local sid = if i == 1 then "leader" else "ai_" .. i
		local slot = FollowTheLeader.startSlotFor(i - 1, numKarts)
		local row = math.floor(slot / 2)
		local side = if slot % 2 == 0 then -2.4 else 2.4
		local back = row * 3.5
		local pos = RaceGrid.seat(world, {
			x = startPos.x + math.cos(yaw) * side - fwdX * back,
			y = 0.3,
			z = startPos.z - math.sin(yaw) * side - fwdZ * back,
		})
		local seed = 10007 + i * 7919
		local prof = KartTuning.buildProfileForKart("tux", difficulty)
		local state = KartSolver.createState(prof, pos, yaw, seed)
		local prog = CheckManager.initKartProgress(checks, pos, yaw)
		state.race.lap = prog.lap
		state.race.nextCheckpoint = prog.nextCheckpoint
		local arc = arcOf(pts, cum, pos)
		local rel = (arc - startArc + total * 0.5) % total - total * 0.5
		local k: Kart = {
			id = -100 - i,
			sid = sid,
			state = state,
			ai = AIController.createState(pts, state.pos, seed, nil, difficulty),
			trueDistance = rel,
			lastArc = arc,
			aheadTicks = 0,
			aliveTicks = 0,
			gapSum = 0,
			stoppedTicks = 0,
			reverseTicks = 0,
			rescues = 0,
			leaderBumps = 0,
		}
		karts[i] = k
		ids[i] = sid
		bySid[sid] = k
	end

	local ftl = FollowTheLeader.create(ids, {})
	local leader = karts[1]
	-- The human of a real match drives as a follower; the last kart stands in for them in the rubber banding.
	local player = karts[numKarts]
	local eliminations: { { sid: string, time: number, wasAhead: boolean } } = {}
	local leaderHits, leaderLatched = 0, false
	local leaderSpeedSum, leaderStopped, drivingTicks = 0.0, 0, 0
	local itemsFired = 0
	local rollCounter = 0
	local raceTicks = 0

	local function alive(k: Kart): boolean
		return ftl.alive[k.sid] ~= false
	end

	local tracker = FtlPace.create(total)
	local function ftlRacers(rankById: { [string]: number }): { FtlPace.Racer }
		local out: { FtlPace.Racer } = {}
		for _, k in karts do
			table.insert(out, {
				sid = k.sid,
				state = k.state,
				lapDistance = k.ai.lapDistance,
				rank = if alive(k) then rankById[k.sid] else nil,
				isHuman = k == player,
			})
		end
		return out
	end
	local function context(k: Kart, racers: { FtlPace.Racer }): AIController.AIContext
		local ctx: AIController.AIContext = {
			difficulty = difficulty,
			numAi = numKarts,
			itemWorld = itemWorld,
			lapsRemaining = 99999,
		}
		FtlPace.applyContext(ctx, tracker, k.sid, leader.sid, racers)
		-- a real player carries no AI speed cap
		ctx.applySpeedCap = k ~= player
		return ctx
	end

	while raceTicks < seconds * 120 and not ftl.raceOver do
		local phase = RaceState.step(clock)
		local raceTick = clock.raceTick
		local active = RaceState.isActiveRacePhase(phase)
		ItemWorld.tick(itemWorld)

		local racers: { TestDummyKart.RacerProgress } = {}
		for i, k in karts do
			if alive(k) then
				table.insert(racers, { id = k.sid, state = k.state, initialPosition = i, aiState = k.ai })
			end
		end
		local ranked = Standings.compute(TestDummyKart.buildStandingsEntries(racers, pts, checks))
		local rankById: { [string]: number } = {}
		local ranking: { string } = {}
		for _, r in ranked do
			rankById[r.id] = r.rank
			table.insert(ranking, r.id)
		end
		local proxies: { Flyable.KartProxy } = {}
		for _, k in karts do
			if alive(k) then
				table.insert(proxies, KartSolver.makeFlyableProxy(k.id, k.state, rankById[k.sid] or 1, difficulty))
			end
		end

		local paceRacers = ftlRacers(rankById)
		FtlPace.trackAll(tracker, paceRacers)

		if active then
			local hitNow = leader.state.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION
				or KartSolver.isRescuing(leader.state)
			if hitNow and not leaderLatched then
				FollowTheLeader.leaderHit(ftl)
				leaderHits += 1
			end
			leaderLatched = hitNow
			for _, e in FollowTheLeader.step(ftl, DT, ranking) do
				if e.kind == "eliminate" and e.id ~= nil then
					local victim = bySid[e.id]
					victim.state.race.raceFinished = true
					victim.state.race.finishTick = raceTick
					table.insert(eliminations, {
						sid = e.id,
						time = raceTicks / 120,
						wasAhead = victim.trueDistance > leader.trueDistance,
					})
				end
			end
		end

		for _, k in karts do
			if not alive(k) then
				continue
			end
			local suppressed = ItemEffectState.isDriverInputSuppressed(k.state.itemEffect)
			if AIController.stepStuckWatchdog(k.ai, k.state, active, suppressed, raceTick) then
				local node = k.ai.trackNodeIdx
				local a, b = pts[node], pts[(node % #pts) + 1]
				if
					KartSolver.triggerRescue(k.state, { x = a.x, y = 0.3, z = a.z }, math.atan2(b.x - a.x, b.z - a.z))
				then
					k.rescues += 1
				end
			end
			local input = AIController.computeInput(
				k.ai,
				k.state,
				pts,
				DT,
				if k == leader then options.leaderTargetSpeed else nil,
				context(k, paceRacers),
				nil
			)
			input = KartSolver.stepRaceInput(k.state, input, raceTick, phase)
			if input.fire and k.state.heldPowerupCount > 0 and not k.state.fireWasDown then
				itemsFired += 1
			end
			local rank = rankById[k.sid] or 1
			KartSolver.stepWithItems(k.state, input, world, DT, itemWorld, {
				isServer = true,
				advanceItemWorld = false,
				kartId = k.id,
				flyableWorld = flyableWorld,
				allKartProxies = proxies,
				drivelineCenters = pts,
				rank = rank,
				difficulty = difficulty,
				rollPowerup = function(_s, ev)
					rollCounter += 1
					local seed = rollCounter * 7919 + ev.id * 101 + itemWorld.elapsedTicks * 31
					return powerupMgr:getRandomPowerup(rank, seed, itemWorld.elapsedTicks * DT)
				end,
			})
			if not KartSolver.isRescuing(k.state) and not k.state.rescueJustFinished then
				CheckManager.stepKart(
					k.state.race,
					checks,
					KartSolver.getCheckPrevPos(k.state),
					k.state.pos,
					raceTick,
					99999
				)
				KartSolver.updateLastRescuePose(k.state, checks, pts, world, nil, 0, k.ai.trackNodeIdx)
			end
		end

		local participants: { KartSolver.CollisionParticipant } = {}
		for _, k in karts do
			if alive(k) then
				table.insert(participants, { id = k.id, state = k.state })
			end
		end
		local before: { [number]: number } = {}
		for _, k in karts do
			before[k.id] = k.state.speed
		end
		KartSolver.resolveKartKartCollisions(participants, { numKarts = #participants, applyAttachments = true })
		for _, k in karts do
			if k ~= leader and alive(k) and alive(leader) then
				local d = Math3D.sub(k.state.pos, leader.state.pos)
				local near = d.x * d.x + d.z * d.z < 2.5 * 2.5
				if near and math.abs(k.state.speed - before[k.id]) > 1.0 then
					k.leaderBumps += 1
				end
			end
		end

		local after: { Flyable.KartProxy } = {}
		for _, k in karts do
			if alive(k) then
				table.insert(after, KartSolver.makeFlyableProxy(k.id, k.state, rankById[k.sid] or 1, difficulty))
			end
		end
		Flyable.step(flyableWorld, after, world, DT, pts, itemWorld.elapsedTicks)

		for _, k in karts do
			local arc = arcOf(pts, cum, k.state.pos)
			local step = (arc - k.lastArc + total * 0.5) % total - total * 0.5
			k.lastArc = arc
			if math.abs(step) < 20 then
				k.trueDistance += step
			end
		end

		if active then
			raceTicks += 1
			drivingTicks += 1
			leaderSpeedSum += leader.state.speed
			if leader.state.speed < 2 and raceTicks > 240 then
				leaderStopped += 1
			end
			for _, k in karts do
				if k ~= leader and alive(k) then
					k.aliveTicks += 1
					local gap = leader.trueDistance - k.trueDistance
					k.gapSum += gap
					if gap < 0 then
						k.aheadTicks += 1
					end
					if k.state.speed < 2 and raceTicks > 240 then
						k.stoppedTicks += 1
					end
					if k.state.speed < -0.5 then
						k.reverseTicks += 1
					end
				end
			end
		end
	end

	local gapSum, aliveTicks, aheadTicks, stopped, reversing, rescues, bumps = 0.0, 0, 0, 0, 0, leader.rescues, 0
	for i = 2, numKarts do
		local k = karts[i]
		gapSum += k.gapSum
		aliveTicks += k.aliveTicks
		aheadTicks += k.aheadTicks
		stopped += k.stoppedTicks
		reversing += k.reverseTicks
		rescues += k.rescues
		bumps += k.leaderBumps
	end
	return {
		seconds = raceTicks / 120,
		eliminations = eliminations,
		leaderMeanSpeed = leaderSpeedSum / math.max(1, drivingTicks),
		leaderStoppedSeconds = leaderStopped / 120,
		leaderDistance = leader.trueDistance,
		followerMeanGap = gapSum / math.max(1, aliveTicks),
		followerAheadFraction = aheadTicks / math.max(1, aliveTicks),
		followerStoppedSeconds = stopped / 120,
		followerReverseSeconds = reversing / 120,
		rescues = rescues,
		leaderBumps = bumps,
		leaderHits = leaderHits,
		itemsFired = itemsFired,
	}
end

function FtlSim.describe(m: Metrics): string
	local elims: { string } = {}
	for _, e in m.eliminations do
		table.insert(elims, string.format("%s@%.0f%s", e.sid, e.time, if e.wasAhead then "(ahead)" else ""))
	end
	return string.format(
		"t=%.0fs leader %.1f m/s stopped %.1fs dist %.0fm hits %d | followers gap %.1fm ahead %.0f%% stopped %.1fs "
			.. "reverse %.1fs | rescues %d bumps %d fired %d | out %s",
		m.seconds,
		m.leaderMeanSpeed,
		m.leaderStoppedSeconds,
		m.leaderDistance,
		m.leaderHits,
		m.followerMeanGap,
		m.followerAheadFraction * 100,
		m.followerStoppedSeconds,
		m.followerReverseSeconds,
		m.rescues,
		m.leaderBumps,
		m.itemsFired,
		table.concat(elims, " ")
	)
end

return table.freeze(FtlSim)
