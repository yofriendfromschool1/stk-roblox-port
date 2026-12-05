--!strict
-- src/server/AiDebugStats.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Studio-only AI driving telemetry and shove/spin perturbations, served through OpenKartDebugHarness.
-- Observation only: nothing here feeds back into the simulation except an explicit `perturb` call.

local Shared = game:GetService("ReplicatedStorage"):WaitForChild("Shared")

local AIController = require(Shared.ai.AIController)
local KartSolver = require(Shared.sim.KartSolver)
local KartTuning = require(Shared.KartTuning)
local Math3D = require(Shared.sim.Math3D)
local RaceState = require(Shared.sim.RaceState)
local TrackRegistry = require(Shared.track.TrackRegistry)

export type Racer = { sid: string, state: KartSolver.KartState, ai: AIController.AIState }

export type Counters = {
	ticks: number,
	reverseTicks: number, -- brake held while moving backwards (reverse thrust selected)
	backwardTicks: number, -- forward speed below -0.5 m/s for any reason, bounces and spins included
	maxBackwardRun: number,
	wrongWayTicks: number, -- over 2 m/s and more than 90 degrees from the driveline direction
	maxWrongWayRun: number,
	stuckRescues: number, -- fired by the AI watchdog
	otherRescues: number, -- void, reset surface or off-mesh
	backwardRun: number,
	wrongWayRun: number,
	accel: number,
	brake: boolean,
	speed: number, -- forward speed at the last recorded input
	rescueLog: { string },
	trail: { string }, -- recent samples, 4 per second, attached to each watchdog rescue
}

export type Stats = { [string]: Counters }

local AiDebugStats = {}

local function counters(stats: Stats, sid: string): Counters
	local c = stats[sid]
	if c == nil then
		c = {
			ticks = 0,
			reverseTicks = 0,
			backwardTicks = 0,
			maxBackwardRun = 0,
			wrongWayTicks = 0,
			maxWrongWayRun = 0,
			stuckRescues = 0,
			otherRescues = 0,
			backwardRun = 0,
			wrongWayRun = 0,
			accel = 0.0,
			brake = false,
			speed = 0.0,
			rescueLog = {},
			trail = {},
		}
		stats[sid] = c
	end
	return c :: Counters
end

-- Driveline point of the AI's current node and the one after it, on the main road or on a branch.
local function currentSegment(
	ai: AIController.AIState,
	track: TrackRegistry.TrackConfig
): (AIController.DrivelinePoint, AIController.DrivelinePoint)
	local main = track.drivelineQuadCenters
	local branches = track.drivelineBranches :: any
	local branchIdx, quad = AIController.getCurrentBranchAndNode(ai, main, branches)
	if branchIdx == 0 then
		return main[quad], main[(quad % #main) + 1]
	end
	local branch = branches[branchIdx]
	-- wrap past the last main-loop quad: a branch ending on the final quad has no `toQuad + 1`
	return branch.points[quad], branch.points[quad + 1] or main[(branch.toQuad % #main) + 1]
end

local function velocityAngle(racer: Racer, track: TrackRegistry.TrackConfig): (number, number)
	local p0, p1 = currentSegment(racer.ai, track)
	local v = racer.state.linVel
	local speed = math.sqrt(v.x * v.x + v.z * v.z)
	if p0 == nil or p1 == nil then
		return 0.0, speed
	end
	local tx, tz = p1.x - p0.x, p1.z - p0.z
	local len = math.sqrt(tx * tx + tz * tz)
	if speed < 1e-3 or len < 1e-6 then
		return 0.0, speed
	end
	return math.acos(math.clamp((v.x * tx + v.z * tz) / (speed * len), -1.0, 1.0)), speed
end

function AiDebugStats.record(stats: Stats, racer: Racer, input: KartSolver.KartInput, track: TrackRegistry.TrackConfig)
	local c = counters(stats, racer.sid)
	local state = racer.state
	c.accel = input.accel
	c.brake = input.brake == true
	c.speed = state.speed
	if not RaceState.isActiveRacePhase(state.race.phase) or state.race.raceFinished or KartSolver.isRescuing(state) then
		c.backwardRun = 0
		c.wrongWayRun = 0
		return
	end
	c.ticks += 1
	if c.ticks % 30 == 0 then
		local _, _, fwd = Math3D.quatBasis(state.rot)
		table.insert(
			c.trail,
			string.format(
				"[v=%.1f n=%d (%.1f,%.1f,%.1f) yaw=%.0f steer=%.2f a=%.0f b=%s wall=%s item=%d]",
				state.speed,
				racer.ai.trackNodeIdx,
				state.pos.x,
				state.pos.y,
				state.pos.z,
				math.deg(math.atan2(fwd.x, fwd.z)),
				input.steer,
				input.accel,
				tostring(input.brake),
				tostring(state.wallCrashed),
				state.itemEffect.effectType
			)
		)
		if #c.trail > 24 then
			table.remove(c.trail, 1)
		end
	end
	local backward = state.speed < -0.5
	c.backwardRun = if backward then c.backwardRun + 1 else 0
	c.maxBackwardRun = math.max(c.maxBackwardRun, c.backwardRun)
	if backward then
		c.backwardTicks += 1
		if input.brake then
			c.reverseTicks += 1
		end
	end
	local angle, speed = velocityAngle(racer, track)
	local wrongWay = speed > 2.0 and angle > math.pi * 0.5
	c.wrongWayRun = if wrongWay then c.wrongWayRun + 1 else 0
	c.maxWrongWayRun = math.max(c.maxWrongWayRun, c.wrongWayRun)
	if wrongWay then
		c.wrongWayTicks += 1
	end
end

function AiDebugStats.noteRescue(stats: Stats, racer: Racer, fromWatchdog: boolean)
	local c = counters(stats, racer.sid)
	local pos = racer.state.pos
	local reason = if not fromWatchdog
		then "void/reset/edge"
		elseif c.speed < KartTuning.ai.rescueStuckSpeedMps then "slow"
		else "wall-crashes"
	table.insert(
		c.rescueLog,
		string.format(
			"%s tick=%d v=%.1f node=%d pos=(%.1f,%.1f,%.1f)",
			reason,
			racer.state.race.raceTick,
			c.speed,
			racer.ai.trackNodeIdx,
			pos.x,
			pos.y,
			pos.z
		) .. (if fromWatchdog then " trail " .. table.concat(c.trail, " ") else "")
	)
	table.clear(c.trail)
	if fromWatchdog then
		c.stuckRescues += 1
	else
		c.otherRescues += 1
	end
end

function AiDebugStats.report(stats: Stats, racers: { Racer }, track: TrackRegistry.TrackConfig): { any }
	local out = {}
	for _, racer in racers do
		local c = counters(stats, racer.sid)
		local state, ai = racer.state, racer.ai
		local angle = velocityAngle(racer, track)
		local row: { [string]: any } = table.clone(c :: any)
		row.sid = racer.sid
		row.pos = { state.pos.x, state.pos.y, state.pos.z }
		row.speed = state.speed
		row.node = ai.trackNodeIdx
		row.lap = ai.lap
		row.totalDistance = ai.totalDistance
		row.curveDir = ai.curveDir
		row.velocityAngleDeg = math.deg(angle)
		row.rescuing = KartSolver.isRescuing(state)
		row.phase = state.race.phase
		table.insert(out, row)
	end
	return out
end

-- "nudge": 8 m sideways, to the outside of the coming turn. "spin": yaw by 160 degrees. Velocity is kept.
function AiDebugStats.perturb(racer: Racer, mode: string, track: TrackRegistry.TrackConfig): boolean
	local state = racer.state
	if mode == "nudge" then
		local p0, p1 = currentSegment(racer.ai, track)
		local main = track.drivelineQuadCenters
		local ahead = main[((racer.ai.trackNodeIdx + 3) % #main) + 1]
		local len = math.max(1e-6, math.sqrt((p1.x - p0.x) ^ 2 + (p1.z - p0.z) ^ 2))
		local rx, rz = (p1.z - p0.z) / len, -(p1.x - p0.x) / len
		local side = if (ahead.x - state.pos.x) * rx + (ahead.z - state.pos.z) * rz > 0 then -1.0 else 1.0
		state.pos = { x = state.pos.x + rx * side * 8.0, y = state.pos.y + 0.5, z = state.pos.z + rz * side * 8.0 }
	elseif mode == "spin" then
		local turn = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, math.rad(160))
		state.rot = Math3D.quatNormalize(Math3D.quatMul(turn, state.rot))
		local _, _, fwd = Math3D.quatBasis(state.rot)
		state.speed = Math3D.dot(state.linVel, fwd)
	else
		return false
	end
	state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
	state.lastSafeRot = { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z }
	return true
end

return table.freeze(AiDebugStats)
