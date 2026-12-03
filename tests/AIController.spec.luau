--!strict
-- tests/AIController.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local AIController = require("../src/shared/ai/AIController")
local AIWorld = require("./support/AIWorld")
local GreyboxArenaData = require("../src/shared/track/GreyboxArenaData")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local Skidding = require("../src/shared/kart/Skidding")
local SandtrackData = require("../src/shared/track/SandtrackData")

local EAST = math.pi * 0.5 -- yaw heading +X

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

type DriveStats = {
	reverseTicks: number, -- brake held at or below zero forward speed (reverse thrust)
	wrongWayTicks: number,
	alignedAtTick: number, -- first tick with the nose within 40 degrees of the track, or -1
	progress: number,
}

local function drive(r: AIWorld.Racer, ticks: number): DriveStats
	local stats: DriveStats = { reverseTicks = 0, wrongWayTicks = 0, alignedAtTick = -1, progress = 0.0 }
	local start = r.ai.totalDistance
	for i = 1, ticks do
		local speedBefore = r.kart.speed
		local input = AIWorld.step(r)
		if input.brake and speedBefore <= 0.0 then
			stats.reverseTicks += 1
		end
		if AIWorld.isWrongWay(r) then
			stats.wrongWayTicks += 1
		end
		if stats.alignedAtTick < 0 and AIWorld.headingError(r) < math.rad(40) then
			stats.alignedAtTick = i
		end
	end
	stats.progress = r.ai.totalDistance - start
	return stats
end

-- Track-direction component of (lookahead point - kart), using the AI's current node.
local function aimAhead(r: AIWorld.Racer): number
	AIController.updateProgress(r.ai, r.kart.pos, r.pts, nil, "best", r.kart)
	local aim = AIController.selectLookaheadPoint(r.ai, r.kart, r.pts, nil, nil)
	local p0 = r.pts[r.ai.trackNodeIdx]
	local p1 = r.pts[(r.ai.trackNodeIdx % #r.pts) + 1]
	local len = math.sqrt((p1.x - p0.x) ^ 2 + (p1.z - p0.z) ^ 2)
	return ((aim.x - r.kart.pos.x) * (p1.x - p0.x) + (aim.z - r.kart.pos.z) * (p1.z - p0.z)) / len
end

return {
	{
		name = "AI overshooting a sharp corner wide off the driveline recovers forward",
		fn = function()
			local pts = AIWorld.squareTrack()
			local r = AIWorld.racer(pts, 54.0, 0.0, EAST, 20.0)
			AIWorld.place(r.kart, 80.0, 0.0, EAST, 20.0, 0.0) -- 8 m past the corner at (72, 0)
			assertTrue(aimAhead(r) > 0.0, "aim point must be ahead along the track after overshooting")
			assertTrue(r.ai.trackNodeIdx == 13, "expected the corner node, got " .. r.ai.trackNodeIdx)
			local stats = drive(r, 720)
			assertTrue(stats.reverseTicks == 0, "AI must never brake into reverse: " .. stats.reverseTicks)
			assertTrue(stats.wrongWayTicks < 240, "wrong-way ticks: " .. stats.wrongWayTicks)
			assertTrue(stats.progress > 20.0, "progress in 6 s: " .. stats.progress)
		end,
	},
	{
		name = "AI spun 150 to 180 degrees at speed recovers forward without reversing down the track",
		fn = function()
			for _, spinDeg in { 150, 160, 180, -160 } do
				local pts = AIWorld.squareTrack()
				local r = AIWorld.racer(pts, 18.0, 0.0, EAST, 12.0)
				AIWorld.place(r.kart, 18.0, 0.0, EAST + math.rad(spinDeg), 12.0, 0.0)
				assertTrue(r.kart.speed < -5.0, "spun kart starts with negative forward speed")
				local first = AIController.computeInput(r.ai, r.kart, pts, AIWorld.DT, nil, { applySpeedCap = false })
				assertTrue(first.brake == false, "a kart sliding backwards must not brake (that is reverse thrust)")
				local stats = drive(r, 960)
				local tag = string.format("spin %d: ", spinDeg)
				assertTrue(stats.reverseTicks == 0, tag .. "reverse ticks " .. stats.reverseTicks)
				assertTrue(
					stats.alignedAtTick > 0 and stats.alignedAtTick <= 480,
					tag .. "realigned at tick " .. stats.alignedAtTick
				)
				assertTrue(stats.wrongWayTicks < 360, tag .. "wrong-way ticks " .. stats.wrongWayTicks)
				assertTrue(stats.progress > 20.0, tag .. "progress " .. stats.progress)
				local after = drive(r, 360)
				assertTrue(after.wrongWayTicks == 0, tag .. "still wrong-way after recovery")
				assertTrue(after.progress > 20.0, tag .. "stopped progressing " .. after.progress)
			end
		end,
	},
	{
		name = "AI bumped back past a quad targets forward from the quad it is on",
		fn = function()
			local pts = AIWorld.squareTrack()
			local r = AIWorld.racer(pts, 42.0, 0.0, EAST, 15.0)
			AIWorld.place(r.kart, 24.0, 1.0, EAST, 8.0, 0.0)
			assertTrue(aimAhead(r) > 0.0, "aim point must stay ahead")
			assertTrue(r.ai.trackNodeIdx == 5, "expected node 5, got " .. r.ai.trackNodeIdx)
			local stats = drive(r, 600)
			assertTrue(stats.reverseTicks == 0 and stats.wrongWayTicks == 0, "drove backwards")
			assertTrue(stats.progress > 20.0, "progress " .. stats.progress)
		end,
	},
	{
		name = "AI lookahead near the road edge never falls back to a point behind the kart",
		fn = function()
			-- Widely spaced nodes: the chord to the very next node can already fail the road-width check.
			local pts = {}
			for _, c in { { 0, 0, 1, 0 }, { 96, 0, 0, 1 }, { 96, 96, -1, 0 }, { 0, 96, 0, -1 } } do
				for i = 0, 3 do
					table.insert(pts, { x = c[1] + c[3] * i * 24.0, y = 0.0, z = c[2] + c[4] * i * 24.0 })
				end
			end
			local r = AIWorld.racer(pts, 27.0, 5.98, EAST, 40.0)
			local ahead = aimAhead(r)
			assertTrue(ahead > 0.0, string.format("aim is %.2f m along the track", ahead))
		end,
	},
	{
		name = "AI wedged nose-first into a wall is rescued without reversing, then drives on",
		fn = function()
			local pts = AIWorld.squareTrack()
			-- Facing +Z into a wall just ahead of the nose, on the +X straight.
			local walls = { { point = { x = 0, y = 0, z = 3.0 }, normal = { x = 0, y = 0, z = -1 } } }
			local r = AIWorld.racer(pts, 24.0, 1.8, 0.0, 0.0, walls)
			local rescuedAt = -1
			local bounceTicks = 0 -- the wall's restitution may push the kart back briefly
			for tick = 1, 600 do
				if AIController.stepStuckWatchdog(r.ai, r.kart, true, false, tick) then
					rescuedAt = tick
					break
				end
				local speedBefore = r.kart.speed
				local input = AIWorld.step(r)
				assertTrue(not (input.brake and speedBefore <= 0.0), "wedged AI must not select reverse")
				bounceTicks = if r.kart.speed < -0.5 then bounceTicks + 1 else 0
				assertTrue(bounceTicks < 30, "wedged AI must not keep moving backwards")
			end
			assertTrue(rescuedAt > 240 and rescuedAt <= 360, "rescue tick " .. rescuedAt)
			-- What the rescue does: back on the driveline, stationary, facing forward.
			AIWorld.place(r.kart, 24.0, 0.0, EAST, 0.0, 0.0)
			local stats = drive(r, 480)
			assertTrue(stats.reverseTicks == 0 and stats.wrongWayTicks == 0, "drove backwards after rescue")
			assertTrue(stats.progress > 20.0, "progress after rescue " .. stats.progress)
		end,
	},
	{
		name = "solver reports wall hits for the crash rule and ignores flat ground",
		fn = function()
			local pts = AIWorld.squareTrack()
			local walls = { { point = { x = 40.0, y = 0, z = 0 }, normal = { x = -1, y = 0, z = 0 } } }
			local free = AIWorld.racer(pts, 24.0, 0.0, EAST, 10.0)
			for _ = 1, 120 do
				AIWorld.step(free)
				assertTrue(not free.kart.wallCrashed, "flat ground is not a terrain crash")
			end
			local blocked = AIWorld.racer(pts, 34.0, 0.0, EAST, 10.0, walls)
			local sawCrash = false
			for _ = 1, 120 do
				AIWorld.step(blocked)
				sawCrash = sawCrash or blocked.kart.wallCrashed
			end
			assertTrue(sawCrash, "driving into a wall must set wallCrashed")
		end,
	},
	{
		name = "AI crash rule rescues after repeated wall hits over more than 3 s, with 0.2 s debounce",
		fn = function()
			local pts = AIWorld.squareTrack()
			local function firstRescue(crashEvery: number, ticks: number): (number, number)
				local r = AIWorld.racer(pts, 24.0, 0.0, EAST, 6.0)
				local most = 0
				for tick = 1, ticks do
					r.kart.wallCrashed = (tick - 1) % crashEvery == 0
					local fired = AIController.stepStuckWatchdog(r.ai, r.kart, true, false, tick)
					most = math.max(most, #r.ai.crashTicks)
					if fired then
						return tick, most
					end
				end
				return -1, most
			end
			local bouncing = firstRescue(60, 600)
			assertTrue(bouncing == 421, "0.5 s bounces rescue at the first hit past 3 s, got " .. bouncing)
			local continuous, entries = firstRescue(1, 600)
			assertTrue(continuous == 385, "continuous contact rescue tick " .. continuous)
			assertTrue(entries <= 17, "0.2 s debounce must drop duplicate reports, held " .. entries)
			local sparse = firstRescue(600, 2400)
			assertTrue(sparse == -1, "hits 5 s apart are purged and never rescue")
		end,
	},
	{
		name = "AI watchdog counts reversing as stuck and ignores a kart cruising forward",
		fn = function()
			local pts = AIWorld.squareTrack()
			local r = AIWorld.racer(pts, 24.0, 0.0, EAST, -6.0)
			local firedAt = -1
			for tick = 1, 600 do
				r.ai.totalDistance -= 0.05 -- travelling backwards still changes progress
				if AIController.stepStuckWatchdog(r.ai, r.kart, true, false, tick) then
					firedAt = tick
					break
				end
			end
			assertTrue(firedAt == 241, "reversing kart rescue tick " .. firedAt)
			r.kart.speed = 6.0
			for tick = 1, 600 do
				assertTrue(not AIController.stepStuckWatchdog(r.ai, r.kart, true, false, tick), "cruising kart rescued")
			end
		end,
	},
	{
		name = "AI brakes to re-align only while driving forwards (signed speed, velocity vs track)",
		fn = function()
			local pts = AIWorld.squareTrack()
			local function brakes(yaw: number, vx: number, vz: number): boolean
				local r = AIWorld.racer(pts, 24.0, 0.0, EAST, 0.0)
				AIWorld.place(r.kart, 24.0, 0.0, yaw, vx, vz)
				return AIController.computeInput(r.ai, r.kart, pts, AIWorld.DT, nil, { applySpeedCap = false }).brake
			end
			assertTrue(brakes(0.0, 0.0, 12.0), "driving across the track must brake")
			assertTrue(not brakes(0.0, 0.0, -12.0), "sliding backwards must not brake")
			assertTrue(not brakes(0.0, 0.0, 4.0), "below MIN_SPEED must not brake")
			assertTrue(not brakes(0.0, 12.0, 0.0), "velocity along the track is aligned whatever the heading")
		end,
	},
	{
		name = "AI steering holds one direction for a target straight behind",
		fn = function()
			local pts = AIWorld.squareTrack()
			local r = AIWorld.racer(pts, 24.0, 0.0, EAST, 0.0)
			for _, prev in { 0.8, -0.8 } do
				for _, jitter in { 0.01, -0.01, 0.2, -0.2 } do
					local aim = { x = 14.0, y = 0.3, z = jitter }
					local steer = AIController.steerToPoint(r.kart, aim, 2.0, prev)
					assertTrue(math.sign(steer) == math.sign(prev), "steer flipped for a target behind")
				end
			end
		end,
	},
	{
		name = "AI pushed onto the unplanned route drives on instead of turning back to the fork",
		fn = function()
			local pts = SandtrackData.drivelineQuadCenters
			local branches = SandtrackData.drivelineBranches :: any
			local br = SandtrackData.drivelineBranches[1]
			local fork = br.fromQuad + 1
			local prof = KartTuning.buildProfile("medium", "best")

			local function adopt(planShortcut: boolean, node: any, nxt: any)
				local ai: AIController.AIState? = nil
				for seed = 1, 200 do
					local candidate = AIController.createState(pts, pts[fork], seed * 7919, branches, "intermediate")
					if candidate.plannedShortcut == planShortcut then
						ai = candidate
						break
					end
				end
				local state = ai :: AIController.AIState
				state.trackNodeIdx = fork
				local yaw = math.atan2(nxt.x - node.x, nxt.z - node.z)
				local ks = KartSolver.createState(prof, { x = node.x, y = node.y + 0.5, z = node.z }, yaw)
				AIController.updateProgress(state, ks.pos, pts, branches, "intermediate", ks)
				assertTrue(state.plannedShortcut ~= planShortcut, "route choice must follow the kart")
				local aim = AIController.selectLookaheadPoint(state, ks, pts, branches, nil)
				local ahead = (aim.x - ks.pos.x) * (nxt.x - node.x) + (aim.z - ks.pos.z) * (nxt.z - node.z)
				assertTrue(ahead > 0.0, "aim point must be ahead on the road the kart is on")
			end

			-- Planned the temple shortcut but carried on down the main road.
			local mainMid = math.floor((br.fromQuad + br.toQuad) * 0.5) + 1
			adopt(true, pts[mainMid], pts[mainMid + 1])
			-- Planned the main road but ended up inside the shortcut.
			local brMid = math.floor(#br.points * 0.5)
			adopt(false, br.points[brMid], br.points[brMid + 1])
		end,
	},
	{
		name = "AI triggers real Skidding via skidControl on sustained curves at high difficulty",
		fn = function()
			local pts = GreyboxArenaData.drivelineQuadCenters
			local prof = KartTuning.buildProfile("medium", "best")
			local ks = KartSolver.createState(prof, { x = pts[1].x, y = 0.4, z = pts[1].z }, math.pi * 0.5)
			ks.speed = 22.0
			ks.isOnGround = true
			local ai = AIController.createState(pts, ks.pos, 42)
			local sawSkid = false
			for _ = 1, 240 do
				local inp = AIController.computeInput(ai, ks, pts, 1 / 120, nil, {
					difficulty = "best",
					distToPlayer = 0.0,
					aiPos = 1,
					numAi = 1,
				})
				if inp.skidControl == "LEFT" or inp.skidControl == "RIGHT" then
					sawSkid = true
					assertTrue(inp.drift == true, "drift must match skidControl")
					break
				end
				-- Advance node along curve
				ai.trackNodeIdx = (ai.trackNodeIdx % #pts) + 1
				local p = pts[ai.trackNodeIdx]
				local pNext = pts[(ai.trackNodeIdx % #pts) + 1]
				ks.pos = { x = p.x, y = 0.4, z = p.z }
				local yaw = math.atan2(pNext.x - p.x, pNext.z - p.z)
				ks.rot = { w = math.cos(yaw * 0.5), x = 0, y = math.sin(yaw * 0.5), z = 0 }
			end
			assertTrue(sawSkid, "expected best AI to trigger skidControl on curve")
		end,
	},
	{
		name = "AI applies MS_DECREASE_AI speed cap and fires items / uses nitro per skill",
		fn = function()
			local pts = GreyboxArenaData.drivelineQuadCenters
			local profEasy = KartTuning.buildProfile("medium", "novice")
			local ksEasy = KartSolver.createState(profEasy, { x = pts[1].x, y = 0.4, z = pts[1].z }, math.pi * 0.5)
			local aiEasy = AIController.createState(pts, ksEasy.pos, 7)
			AIController.computeInput(aiEasy, ksEasy, pts, 1 / 120, nil, {
				difficulty = "novice",
				distToPlayer = 100.0,
				aiPos = 1,
				numAi = 1,
			})
			MaxSpeed.update(ksEasy.maxSpeedState, 1, true)
			assertTrue(MaxSpeed.isSpeedDecreaseActive(ksEasy.maxSpeedState, "AI"), "AI slowdown active")
			assertTrue(
				ksEasy.maxSpeedState.currentMaxSpeed < profEasy.maxSpeed,
				"novice AI ahead of player is speed-capped"
			)

			local profBest = KartTuning.buildProfile("medium", "best")
			local ksBest = KartSolver.createState(profBest, { x = pts[1].x, y = 0.4, z = pts[1].z }, math.pi * 0.5)
			ksBest.isOnGround = true
			ksBest.speed = 24.0
			ksBest.nitro.energy = 12.0
			ksBest.heldPowerup = ItemTuning.POWERUP_BOWLING
			ksBest.heldPowerupCount = 1
			local aiBest = AIController.createState(pts, ksBest.pos, 9)
			aiBest.timeSinceLastShot = 10.0
			local inpBest = AIController.computeInput(aiBest, ksBest, pts, 1 / 120, nil, {
				difficulty = "best",
				distToPlayer = 0.0,
				nearestAheadDist = 7.0,
				aheadAngleAbs = 0.05,
			})
			assertTrue(inpBest.nitro == true, "best AI uses nitro when grounded with reserve > 8")
			assertTrue(inpBest.fire == true, "best AI fires bowling ball at close aligned opponent")
		end,
	},
	{
		name = "AI seeks nearby nitro containers and gates nitro usage by difficulty",
		fn = function()
			local pts = GreyboxArenaData.drivelineQuadCenters
			local p0 = pts[1]
			local p1 = pts[2]
			local yaw = math.atan2(p1.x - p0.x, p1.z - p0.z)
			local fwdX = math.sin(yaw)
			local fwdZ = math.cos(yaw)
			local rightX = math.cos(yaw)
			local rightZ = -math.sin(yaw)
			local itemPos = { x = p0.x + fwdX * 14.0 + rightX * 2.5, y = 0.4, z = p0.z + fwdZ * 14.0 + rightZ * 2.5 }
			local fakeWorld = {
				items = {
					{ id = 1, itemType = "big-nitro", pos = itemPos, ticksTillReturn = 0, deactiveTicks = 0 },
				},
			}

			local prof = KartTuning.buildProfile("medium", "best")
			local ks = KartSolver.createState(prof, { x = p0.x, y = 0.4, z = p0.z }, yaw)
			ks.isOnGround = true
			ks.speed = 20.0
			local ai = AIController.createState(pts, ks.pos, 11)
			local aim = AIController.selectLookaheadPoint(ai, ks, pts, nil, {
				difficulty = "best",
				itemWorld = fakeWorld,
			})
			assertTrue(
				math.abs(aim.x - itemPos.x) < 0.01 and math.abs(aim.z - itemPos.z) < 0.01,
				"AI aims at nearby active big-nitro container"
			)

			-- Easy AI never uses nitro even with full tank
			local profEasy = KartTuning.buildProfile("medium", "novice")
			local ksEasy = KartSolver.createState(profEasy, { x = p0.x, y = 0.4, z = p0.z }, yaw)
			ksEasy.isOnGround = true
			ksEasy.nitro.energy = 15.0
			local aiEasy = AIController.createState(pts, ksEasy.pos, 13)
			local inpEasy = AIController.computeInput(aiEasy, ksEasy, pts, 1 / 120, nil, { difficulty = "novice" })
			assertTrue(inpEasy.nitro == false, "novice AI must not activate nitro")
		end,
	},
	{
		name = "AI brakes for a tight curve only when above 1.5x its speed limit at full lock (skidding_ai.cpp:L2005-L2121)",
		fn = function()
			-- Straight along +Z, a 180 degree right-hand hairpin (radius 7 m), then straight back along -Z
			local pts: { AIController.DrivelinePoint } = {}
			for i = 0, 15 do
				table.insert(pts, { x = 0, y = 0, z = i * 4 })
			end
			local radius, steps = 7.0, 14
			for k = 1, steps do
				local a = math.pi * k / steps
				table.insert(pts, { x = radius - radius * math.cos(a), y = 0, z = 60 + radius * math.sin(a) })
			end
			for i = 1, 15 do
				table.insert(pts, { x = 2 * radius, y = 0, z = 60 - i * 4 })
			end
			local r = AIWorld.racer(pts, 0.0, 20.0, 0.0, 25.0)
			local curveBrakes, firstCurveBrake = 0, -1
			for i = 1, 400 do
				local speedBefore = r.kart.speed
				local input = AIWorld.step(r)
				if input.brake and r.ai.curveDir ~= 0 then
					-- A brake inside a recognised curve must satisfy the STK condition exactly
					local limit = KartSolver.getSpeedForTurnRadius(r.kart.profile, r.ai.curveRadius)
						* KartTuning.ai.maxTurnSpeedFactor
					assertTrue(speedBefore > KartTuning.ai.brakeMinSpeedMps, "curve brake needs speed above MIN_SPEED")
					assertTrue(
						math.abs(input.steer) > KartTuning.ai.curveBrakeSteerThreshold,
						"curve brake needs full lock"
					)
					assertTrue(speedBefore > limit, "curve brake needs speed above 1.5x the curve speed limit")
					curveBrakes += 1
					if firstCurveBrake < 0 then
						firstCurveBrake = i
					end
				end
				if i <= 100 then
					assertTrue(not input.brake, "no braking on the straight approach (tick " .. i .. ")")
				end
			end
			assertTrue(curveBrakes > 0, "AI must brake for the hairpin")
			assertTrue(firstCurveBrake > 100, "curve braking starts in the curve, not on the straight")
		end,
	},
	{
		name = "getSteeringWhenSkidding is unclamped so the AI can detect unreachable steering (skidding.cpp:L233-L256)",
		fn = function()
			local s = Skidding.new()
			s.state = "SKID_ACCUMULATE_RIGHT"
			-- (1 - 0.2) / 0.6 * 2 - 1 = 1.667; (-1 - 0.2) / 0.6 * 2 - 1 = -5
			assertTrue(math.abs(Skidding.getSteeringWhenSkidding(s, 1.0) - (0.8 / 0.6 * 2.0 - 1.0)) < 1e-9, "right, +1")
			assertTrue(
				math.abs(Skidding.getSteeringWhenSkidding(s, -1.0) - (-1.2 / 0.6 * 2.0 - 1.0)) < 1e-9,
				"right, -1"
			)
			s.state = "SKID_ACCUMULATE_LEFT"
			assertTrue(
				math.abs(Skidding.getSteeringWhenSkidding(s, -1.0) - (-0.8 / 0.6 * 2.0 + 1.0)) < 1e-9,
				"left, -1"
			)
			assertTrue(
				math.abs(Skidding.getSteeringWhenSkidding(s, -0.2) - 1.0) < 1e-9,
				"left, -0.2 (reduce-turn-min) maps to +1"
			)
			assertTrue(
				math.abs(Skidding.getSteeringWhenSkidding(s, -0.8) + 1.0) < 1e-9,
				"left, -0.8 (reduce-turn-max) maps to -1"
			)
			s.state = "SKID_NONE"
			assertTrue(Skidding.getSteeringWhenSkidding(s, 0.7) == 0.7, "not skidding: unchanged")
		end,
	},
}
