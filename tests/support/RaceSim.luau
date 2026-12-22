-- tests/support/RaceSim.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Headless normal race: the server's grid and AI context (distance to the player, nearest karts) on a real track's
-- driveline, flattened onto open ground. No items. Deterministic.

local AIController = require("../../src/shared/ai/AIController")
local AIWorld = require("./AIWorld")
local CheckManager = require("../../src/shared/race/CheckManager")
local KartSolver = require("../../src/shared/sim/KartSolver")
local KartTuning = require("../../src/shared/KartTuning")
local Math3D = require("../../src/shared/sim/Math3D")
local RaceGrid = require("../../src/shared/race/RaceGrid")
local RaceState = require("../../src/shared/sim/RaceState")
local TrackRegistry = require("../../src/shared/track/TrackRegistry")

type Vec3 = Math3D.Vec3

local DT = 1 / 120
local LAPS = 3

export type Kart = {
	id: number,
	state: KartSolver.KartState,
	ai: AIController.AIState,
	trueDistance: number, -- unwrapped metres along the driveline, negative behind the start line
	lastArc: number,
}

export type Metrics = {
	seconds: number,
	lapLength: number,
	maxErrorM: number, -- largest |distance to player the AI was told - the real gap|
	bogusSeconds: number, -- bot-seconds with that error over 50 m
	bogusThrottleSeconds: number, -- bot-seconds capped harder than the real gap calls for
	bogusFreeSeconds: number, -- bot-seconds capped less than the real gap calls for
	minCapFirst20: number, -- lowest speed cap a bot got in the first 20 s
	botMeanSpeedFirst20: number,
	playerLaps: number,
	startDistances: { number }, -- AIState.totalDistance on the grid, player first
}

local RaceSim = {}

local function flatten(track: any): ({ AIController.DrivelinePoint }, { any })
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
	return pts, checks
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

-- Kart 1 stands in for the human: front of the grid, no AI speed cap. The rest are bots.
function RaceSim.run(trackId: string, numBots: number, difficulty: string, seconds: number): Metrics
	local track = TrackRegistry.get(trackId) :: any
	local pts, checks = flatten(track)
	local cum: { number } = {}
	local total = 0.0
	for i = 1, #pts do
		cum[i] = total
		local a, b = pts[i], pts[(i % #pts) + 1]
		total += math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
	end
	local world = AIWorld.world(nil)
	local clock = RaceState.create(LAPS)
	local yaw = track.startYawRad
	local fwdX, fwdZ = math.sin(yaw), math.cos(yaw)
	local startArc = arcOf(pts, cum, { x = track.startPos.x, y = 0, z = track.startPos.z })

	local karts: { Kart } = {}
	for i = 0, numBots do
		-- GreyboxKartServer: the human at startPos, bot i >= 2 in rows of two behind it, the first bot at dummyStartPos
		local base = track.startPos
		local side, back = 0.0, 0.0
		if i == 1 then
			base = track.dummyStartPos
		elseif i >= 2 then
			side = if (i + 1) % 2 == 0 then -2.4 else 2.4
			back = math.floor(i / 2) * 3.5
		end
		local pos = RaceGrid.seat(world, {
			x = base.x + math.cos(yaw) * side - fwdX * back,
			y = 0.3,
			z = base.z - math.sin(yaw) * side - fwdZ * back,
		})
		local seed = 10007 + (i + 1) * 7919
		local state = KartSolver.createState(KartTuning.buildProfileForKart("tux", difficulty), pos, yaw, seed)
		local prog = CheckManager.initKartProgress(checks, pos, yaw)
		state.race.lap = prog.lap
		state.race.nextCheckpoint = prog.nextCheckpoint
		local arc = arcOf(pts, cum, pos)
		table.insert(karts, {
			id = -100 - i,
			state = state,
			ai = AIController.createState(pts, state.pos, seed, nil, difficulty),
			trueDistance = (arc - startArc + total * 0.5) % total - total * 0.5,
			lastArc = arc,
		})
	end
	-- true distances are from the start line, which startPos sits just behind
	local player = karts[1]
	local startDistances: { number } = {}
	for i, k in karts do
		startDistances[i] = k.ai.totalDistance
	end

	local m: Metrics = {
		seconds = 0,
		lapLength = total,
		maxErrorM = 0,
		bogusSeconds = 0,
		bogusThrottleSeconds = 0,
		bogusFreeSeconds = 0,
		minCapFirst20 = 1,
		botMeanSpeedFirst20 = 0,
		playerLaps = 0,
		startDistances = startDistances,
	}
	local speedSum, speedN = 0.0, 0
	local raceTicks = 0
	while raceTicks < seconds * 120 and player.state.race.lap < 2 do
		local phase = RaceState.step(clock)
		local raceTick = clock.raceTick
		local active = RaceState.isActiveRacePhase(phase)
		for i, k in karts do
			local suppressed = false
			if AIController.stepStuckWatchdog(k.ai, k.state, active, suppressed, raceTick) then
				local node = k.ai.trackNodeIdx
				local a, b = pts[node], pts[(node % #pts) + 1]
				KartSolver.triggerRescue(k.state, { x = a.x, y = 0.3, z = a.z }, math.atan2(b.x - a.x, b.z - a.z))
			end
			local told = k.ai.totalDistance - player.ai.totalDistance
			local real = k.trueDistance - player.trueDistance
			local ctx: AIController.AIContext = {
				difficulty = difficulty,
				numAi = numBots,
				aiPos = math.max(1, i - 1),
				distToPlayer = told,
				lapsRemaining = math.max(1, LAPS - math.max(0, k.state.race.lap)),
				applySpeedCap = k ~= player,
			}
			if active and k ~= player then
				local err = math.abs(told - real)
				m.maxErrorM = math.max(m.maxErrorM, err)
				local cap = AIController.computeSpeedCap(difficulty, told, math.max(1, i - 1), numBots)
				local fair = AIController.computeSpeedCap(difficulty, real, math.max(1, i - 1), numBots)
				if err > 50 then
					m.bogusSeconds += DT
				end
				if cap < fair - 0.02 then
					m.bogusThrottleSeconds += DT
				elseif cap > fair + 0.02 then
					m.bogusFreeSeconds += DT
				end
				if raceTicks < 20 * 120 then
					m.minCapFirst20 = math.min(m.minCapFirst20, cap)
					speedSum += k.state.speed
					speedN += 1
				end
			end
			local input = AIController.computeInput(k.ai, k.state, pts, DT, nil, ctx, nil)
			input = KartSolver.stepRaceInput(k.state, input, raceTick, phase)
			KartSolver.step(k.state, input, world, DT)
			if not KartSolver.isRescuing(k.state) and not k.state.rescueJustFinished then
				CheckManager.stepKart(
					k.state.race,
					checks,
					KartSolver.getCheckPrevPos(k.state),
					k.state.pos,
					raceTick,
					LAPS
				)
				KartSolver.updateLastRescuePose(k.state, checks, pts, world, nil, 0, k.ai.trackNodeIdx)
			end
			local arc = arcOf(pts, cum, k.state.pos)
			local step = (arc - k.lastArc + total * 0.5) % total - total * 0.5
			k.lastArc = arc
			if math.abs(step) < 20 then
				k.trueDistance += step
			end
		end
		local participants: { KartSolver.CollisionParticipant } = {}
		for _, k in karts do
			table.insert(participants, { id = k.id, state = k.state })
		end
		KartSolver.resolveKartKartCollisions(participants, { numKarts = #participants })
		if active then
			raceTicks += 1
		end
	end
	m.seconds = raceTicks / 120
	m.botMeanSpeedFirst20 = speedSum / math.max(1, speedN)
	m.playerLaps = player.state.race.lap
	return m
end

function RaceSim.describe(m: Metrics): string
	local starts: { string } = {}
	for _, d in m.startDistances do
		table.insert(starts, string.format("%.0f", d))
	end
	return string.format(
		"lap %.0fm t=%.0fs playerLap %d | max error %.0fm, bogus %.0f bot-s (throttled %.0f, freed %.0f) | "
			.. "first 20s: min cap %.2f, bot speed %.1f m/s | grid %s",
		m.lapLength,
		m.seconds,
		m.playerLaps,
		m.maxErrorM,
		m.bogusSeconds,
		m.bogusThrottleSeconds,
		m.bogusFreeSeconds,
		m.minCapFirst20,
		m.botMeanSpeedFirst20,
		table.concat(starts, ",")
	)
end

return table.freeze(RaceSim)
