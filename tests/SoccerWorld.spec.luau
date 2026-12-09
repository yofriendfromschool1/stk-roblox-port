--!strict
-- tests/SoccerWorld.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Soccer rules driven by the real ball solver: kick -> goal line -> score -> 3 s goal phase -> center-drop reset.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local BallWorld = require("./support/BallWorld")
local CheckGoal = require("../src/shared/race/modes/CheckGoal")
local ContactWorld = require("./support/ContactWorld")
local HoleDropData = require("../src/shared/track/HoleDropData")
local KartSolver = require("../src/shared/sim/KartSolver")
local SoccerBall = require("../src/shared/sim/SoccerBall")
local SoccerWorld = require("../src/shared/race/modes/SoccerWorld")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local TPS = ArenaModeTuning.TICKS_PER_SECOND
local DT = 1 / TPS
local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE
local WORLD = BallWorld.pitch(60, 90, 8)

-- icy_soccer_field goals (STK frame): first_goal at z = +64.5 scores for RED, the other at z = -64.5 for BLUE
local GOALS: { SoccerWorld.Goal } = {
	{ p1 = { x = 10.46, y = 0.07, z = 64.5 }, p2 = { x = -10.51, y = 0.07, z = 64.5 }, firstGoal = true },
	{ p1 = { x = -10.45, y = 0.07, z = -64.5 }, p2 = { x = 10.45, y = 0.07, z = -64.5 }, firstGoal = false },
}

local function sphere(): SoccerBall.Ball
	return SoccerBall.create({
		id = "soccer_ball",
		shape = "sphere",
		mass = 20,
		friction = 0.5,
		restitution = 0.6,
		linearDamping = 0,
		angularDamping = 0.5,
		linearFactor = { x = 1, y = 1, z = 1 },
		angularFactor = { x = 1, y = 1, z = 1 },
		pos = { x = 0, y = 0.919, z = 0 },
		halfExtents = { x = 0.919, y = 0.919, z = 0.919 },
	})
end

local function newMatch(config: SoccerWorld.Config)
	return SoccerWorld.create(config, GOALS, { red1 = RED, blue1 = BLUE })
end

-- Drive the ball and the soccer world one tick and apply the server's reactions to the events.
type Sim = {
	world: SoccerWorld.State,
	ball: SoccerBall.Ball,
	events: { SoccerWorld.Event },
}

local function newSim(config: SoccerWorld.Config): Sim
	local ball = sphere()
	SoccerBall.setEnabled(ball, true)
	return { world = newMatch(config), ball = ball, events = {} }
end

local function tickSim(sim: Sim, onNavmesh: boolean?)
	SoccerBall.step(sim.ball, WORLD, DT)
	for _, e in SoccerWorld.step(sim.world, sim.ball.prevPos, sim.ball.pos, onNavmesh ~= false) do
		table.insert(sim.events, e)
		if e.kind == "ballReset" then
			SoccerBall.reset(sim.ball)
			SoccerBall.setEnabled(sim.ball, false)
			SoccerWorld.clearHitter(sim.world)
		elseif e.kind == "kartsReset" then
			SoccerBall.reset(sim.ball)
			SoccerBall.setEnabled(sim.ball, true)
		end
	end
end

local function count(sim: Sim, kind: string): number
	local n = 0
	for _, e in sim.events do
		if e.kind == kind then
			n += 1
		end
	end
	return n
end

-- A kart of `kartId` drives into the ball along +z (toward the first_goal line) or -z.
local function kick(sim: Sim, kartId: string, toward: number)
	local z0 = sim.ball.pos.z - toward * 3.2
	local kart = ContactWorld.makeKart(0, z0, if toward > 0 then 0 else math.pi, 16)
	kart.pos.y = 0.3
	for _ = 1, 30 do
		kart.pos.z += toward * 16 * DT
		kart.linVel.z = toward * 16
		SoccerBall.step(sim.ball, WORLD, DT)
		if SoccerBall.collideKart(sim.ball, 1, kart) then
			SoccerWorld.setBallHitter(sim.world, kartId)
		end
		for _, e in SoccerWorld.step(sim.world, sim.ball.prevPos, sim.ball.pos, true) do
			table.insert(sim.events, e)
		end
	end
end

local function runUntilGoal(sim: Sim, maxSeconds: number)
	for _ = 1, maxSeconds * TPS do
		tickSim(sim)
		if count(sim, "goal") > 0 then
			return
		end
	end
end

local tests: { TestCase } = {
	{
		name = "CheckGoal: ball segment crossing the finite goal line triggers once, misses outside the posts",
		fn = function()
			local g = GOALS[1]
			check(CheckGoal.crossed({ x = 0, y = 1, z = 64 }, { x = 0, y = 1, z = 65 }, g.p1, g.p2))
			check(not CheckGoal.crossed({ x = 0, y = 1, z = 63 }, { x = 0, y = 1, z = 64 }, g.p1, g.p2))
			check(
				not CheckGoal.crossed({ x = 12, y = 1, z = 64 }, { x = 12, y = 1, z = 65 }, g.p1, g.p2),
				"wide of the post"
			)
			check(
				CheckGoal.crossed({ x = 5, y = 9, z = 65 }, { x = 5, y = 0, z = 64 }, g.p1, g.p2),
				"height is ignored"
			)
		end,
	},
	{
		name = "a red kart kicks the ball into the first_goal line: red +1, ball reset and frozen, 3 s goal phase",
		fn = function()
			local sim = newSim({ goalTarget = 3 })
			sim.ball.pos.z = 50
			sim.ball.prevPos.z = 50
			kick(sim, "red1", 1)
			runUntilGoal(sim, 6)
			check(count(sim, "goal") == 1, "exactly one goal event")
			check(SoccerWorld.score(sim.world, RED) == 1 and SoccerWorld.score(sim.world, BLUE) == 0)
			local goal: SoccerWorld.Event
			for _, e in sim.events do
				if e.kind == "goal" then
					goal = e
				end
			end
			check(goal.team == RED and goal.scorerId == "red1" and goal.correct == true)
			check(SoccerWorld.isGoalPhase(sim.world))
			check(sim.ball.enabled == false and sim.ball.pos.x == 0 and sim.ball.pos.z == 0, "center drop, frozen")
		end,
	},
	{
		name = "goal phase lasts 3 s, then karts reset one tick before it ends and the ball is live again at the center",
		fn = function()
			local sim = newSim({ goalTarget = 3 })
			sim.ball.pos.z = 50
			sim.ball.prevPos.z = 50
			kick(sim, "red1", 1)
			runUntilGoal(sim, 6)
			local goalTick = sim.world.tick
			check(sim.world.ticksBackToOwnGoal == goalTick + 3 * TPS)
			-- a second crossing during the phase is ignored
			SoccerWorld.setBallHitter(sim.world, "red1")
			local ev = SoccerWorld.step(sim.world, { x = 0, y = 1, z = 64 }, { x = 0, y = 1, z = 65 }, true)
			for _, e in ev do
				check(e.kind ~= "goal", "no goal inside the goal phase")
			end
			sim.events = {}
			for _ = 1, 3 * TPS + 5 do
				tickSim(sim)
			end
			check(count(sim, "kartsReset") == 1)
			check(sim.ball.enabled and sim.ball.pos.x == 0 and sim.ball.pos.z == 0 and sim.ball.hitter == nil)
			check(not SoccerWorld.isGoalPhase(sim.world))
		end,
	},
	{
		name = "own goal: a blue kart kicking into the first_goal line still scores for RED, flagged incorrect",
		fn = function()
			local sim = newSim({ goalTarget = 3 })
			sim.ball.pos.z = 50
			sim.ball.prevPos.z = 50
			kick(sim, "blue1", 1)
			runUntilGoal(sim, 6)
			check(SoccerWorld.score(sim.world, RED) == 1 and SoccerWorld.score(sim.world, BLUE) == 0)
			local goal: SoccerWorld.Event
			for _, e in sim.events do
				if e.kind == "goal" then
					goal = e
				end
			end
			check(goal.correct == false and goal.scorerId == "blue1")
		end,
	},
	{
		name = "a ball that no kart touched only resets: no scorer, no point (soccer_world.cpp:L503)",
		fn = function()
			local sim = newSim({ goalTarget = 3 })
			sim.ball.pos.z = 62
			sim.ball.prevPos.z = 62
			sim.ball.linVel.z = 12
			for _ = 1, 2 * TPS do
				tickSim(sim)
			end
			check(count(sim, "ballReset") == 1 and count(sim, "goal") == 0)
			check(SoccerWorld.score(sim.world, RED) == 0)
		end,
	},
	{
		name = "the wall bounce keeps a ball that is not on target inside; the second goal line scores for BLUE",
		fn = function()
			local sim = newSim({ goalTarget = 3 })
			sim.ball.pos.z = -50
			sim.ball.prevPos.z = -50
			kick(sim, "blue1", -1)
			runUntilGoal(sim, 6)
			check(SoccerWorld.score(sim.world, BLUE) == 1 and SoccerWorld.score(sim.world, RED) == 0)
			-- the pitch wall at x = 60 returns a ball kicked sideways
			local ball = sphere()
			SoccerBall.setEnabled(ball, true)
			ball.pos.x = 50
			ball.linVel.x = 30
			local maxX = 0.0
			for _ = 1, 3 * TPS do
				SoccerBall.step(ball, WORLD, DT)
				maxX = math.max(maxX, ball.pos.x)
			end
			check(maxX <= 60 - 0.919 + 0.05, "never passes through the wall")
			check(ball.pos.x < 45 and ball.linVel.x < 0, "returned by the wall at 0.48 restitution")
		end,
	},
	{
		name = "goal mode: first team to 3 goals wins and the match ends",
		fn = function()
			local sim = newSim({ goalTarget = 3 })
			for _ = 1, 3 do
				SoccerBall.reset(sim.ball)
				SoccerBall.setEnabled(sim.ball, true)
				SoccerWorld.setBallHitter(sim.world, "red1")
				-- wait out any previous goal phase
				while SoccerWorld.isGoalPhase(sim.world) do
					tickSim(sim)
				end
				sim.ball.pos.z = 50
				sim.ball.prevPos.z = 50
				sim.ball.linVel.z = 25
				SoccerWorld.setBallHitter(sim.world, "red1")
				for _ = 1, 4 * TPS do
					SoccerBall.step(sim.ball, WORLD, DT)
					for _, e in SoccerWorld.step(sim.world, sim.ball.prevPos, sim.ball.pos, true) do
						table.insert(sim.events, e)
						if e.kind == "ballReset" then
							SoccerBall.reset(sim.ball)
							SoccerBall.setEnabled(sim.ball, false)
						end
					end
					if SoccerWorld.isGoalPhase(sim.world) or sim.world.raceOver then
						break
					end
				end
			end
			check(SoccerWorld.score(sim.world, RED) == 3)
			check(sim.world.raceOver and sim.world.winner == RED)
			check(count(sim, "raceOver") == 1)
		end,
	},
	{
		name = "time mode: the clock counts down and a tied match is a DRAW for both teams (no overtime in STK)",
		fn = function()
			local sim = newSim({ timeLimit = 10 })
			check(math.abs(SoccerWorld.clock(sim.world) - 10) < 1e-9)
			for _ = 1, 10 * TPS - 1 do
				tickSim(sim)
			end
			check(not sim.world.raceOver)
			tickSim(sim)
			check(sim.world.raceOver and sim.world.winner == nil)
			check(SoccerWorld.kartWon(sim.world, "red1") and SoccerWorld.kartWon(sim.world, "blue1"))
			local over: SoccerWorld.Event
			for _, e in sim.events do
				if e.kind == "raceOver" then
					over = e
				end
			end
			check(over ~= nil and over.winner == nil and over.redScore == 0 and over.blueScore == 0)
		end,
	},
	{
		name = "time mode: the leading team wins when time runs out",
		fn = function()
			local sim = newSim({ timeLimit = 12 })
			sim.ball.pos.z = 50
			sim.ball.prevPos.z = 50
			kick(sim, "red1", 1)
			runUntilGoal(sim, 6)
			while not sim.world.raceOver do
				tickSim(sim)
			end
			check(sim.world.winner == RED)
			check(SoccerWorld.kartWon(sim.world, "red1") and not SoccerWorld.kartWon(sim.world, "blue1"))
		end,
	},
	{
		name = "ball off the navmesh for 2 s resets the ball and the karts (offline branch, :L812-L838)",
		fn = function()
			local sim = newSim({ goalTarget = 3 })
			for _ = 1, 2 * TPS - 1 do
				tickSim(sim, false)
			end
			check(count(sim, "kartsReset") == 0)
			tickSim(sim, false)
			check(count(sim, "ballReset") == 1 and count(sim, "kartsReset") == 1)
			check(sim.events[#sim.events].reason == "offNavmesh")
			-- coming back on the navmesh clears the timer
			local sim2 = newSim({ goalTarget = 3 })
			for _ = 1, TPS * 1.5 do
				tickSim(sim2, false)
			end
			tickSim(sim2, true)
			for _ = 1, TPS * 1.5 do
				tickSim(sim2, false)
			end
			check(count(sim2, "kartsReset") == 0)
		end,
	},
	{
		name = "hole_drop: dropping puck into Red pit scores Blue+1 and Blue pit scores Red+1, resetting cleanly",
		fn = function()
			local arena = ArenaData.get("hole_drop") :: ArenaData.SimArena
			check(arena ~= nil and arena.ball ~= nil, "hole_drop arena data missing")
			local holeQuery: KartSolver.WorldQuery = {
				raycast = function(origin: any, dir: any, length: number): any
					if dir.y >= -1e-9 then
						return nil
					end
					local function tryPlane(yPlane: number, mat: string, cutHoles: boolean): any
						local t = (yPlane - origin.y) / dir.y
						if t < 0 or t > length then
							return nil
						end
						local hx = origin.x + dir.x * t
						local hz = origin.z + dir.z * t
						if cutHoles then
							if math.abs(hz) > 64.5 then
								return nil
							end
							for _, cx in { -11.33, 11.33 } do
								for _, cz in { -47.73, 47.73 } do
									local dx, dz = hx - cx, hz - cz
									if dx * dx + dz * dz < 5.65 * 5.65 then
										return nil
									end
								end
							end
						end
						return {
							distance = t,
							point = { x = hx, y = yPlane, z = hz },
							normal = { x = 0, y = 1, z = 0 },
							materialName = mat,
						}
					end
					return tryPlane(-0.01, "stk_genericMetal_a_light.png", true)
						or tryPlane(-5.0, "stk_lightGrayMetal_a_reset.png", false)
				end,
			}
			local goals: { SoccerWorld.Goal } = {}
			for _, g in arena.goals do
				table.insert(goals, { p1 = g.p1, p2 = g.p2, firstGoal = g.firstGoal })
			end
			local world = SoccerWorld.create({ goalTarget = 3 }, goals, { red1 = RED, blue1 = BLUE })
			local ball = SoccerBall.create(arena.ball :: any)
			SoccerBall.setEnabled(ball, true)
			local tow = TrackObjectWorld.create(HoleDropData.trackObjects :: any, false, "SOCCER")

			local function stepHoleDrop(tickIdx: number): { SoccerWorld.Event }
				TrackObjectWorld.setMoverTick(tow, tickIdx)
				SoccerBall.step(ball, holeQuery, DT)
				for _, body in tow.collidable do
					if body.kind == "mover" then
						SoccerBall.collideMover(ball, body.pos, body.half, body.linVel)
					end
				end
				local evs = SoccerWorld.step(world, ball.prevPos, ball.pos, true)
				for _, e in evs do
					if e.kind == "ballReset" then
						SoccerBall.reset(ball)
						SoccerBall.setEnabled(ball, false)
						SoccerWorld.clearHitter(world)
					elseif e.kind == "kartsReset" then
						SoccerBall.reset(ball)
						SoccerBall.setEnabled(ball, true)
					end
				end
				return evs
			end

			-- 1. Drop into Red pit (STK +11.33, -47.73): pusher_red sweeps to Z=-65 -> Blue scores 1
			ball.pos = { x = 11.33, y = 0.37, z = -40.5 }
			ball.prevPos = { x = 11.33, y = 0.37, z = -40.5 }
			ball.linVel = { x = 0, y = 0, z = -14.0 }
			SoccerWorld.setBallHitter(world, "blue1")
			local minYRed = math.huge
			local scoredBlue = false
			local tickIdx = 0
			for _ = 1, 5 * TPS do
				tickIdx += 1
				local evs = stepHoleDrop(tickIdx)
				if ball.enabled then
					minYRed = math.min(minYRed, ball.pos.y)
				end
				for _, e in evs do
					if e.kind == "goal" and e.team == BLUE then
						scoredBlue = true
					end
				end
				if scoredBlue then
					break
				end
			end
			check(minYRed < -4.0, "puck should drop into Red trench, minY=" .. tostring(minYRed))
			check(scoredBlue, "Red pit should score for Blue")
			check(SoccerWorld.score(world, BLUE) == 1 and SoccerWorld.score(world, RED) == 0)
			check(ball.pos.x == 0 and ball.pos.y == 3 and ball.pos.z == 0 and not ball.enabled, "puck reset to center")

			-- Advance past 3 s goal phase
			while SoccerWorld.isGoalPhase(world) do
				tickIdx += 1
				stepHoleDrop(tickIdx)
			end
			check(ball.enabled, "puck re-enabled after goal phase")

			-- 2. Drop into Blue pit (STK +11.33, +47.73): pusher_blue sweeps to Z=+65 -> Red scores 1
			ball.pos = { x = 11.33, y = 0.37, z = 40.5 }
			ball.prevPos = { x = 11.33, y = 0.37, z = 40.5 }
			ball.linVel = { x = 0, y = 0, z = 14.0 }
			SoccerWorld.setBallHitter(world, "red1")
			local minYBlue = math.huge
			local scoredRed = false
			for _ = 1, 5 * TPS do
				tickIdx += 1
				local evs = stepHoleDrop(tickIdx)
				if ball.enabled then
					minYBlue = math.min(minYBlue, ball.pos.y)
				end
				for _, e in evs do
					if e.kind == "goal" and e.team == RED then
						scoredRed = true
					end
				end
				if scoredRed then
					break
				end
			end
			check(minYBlue < -2.0, "puck should drop into Blue trench below deck, minY=" .. tostring(minYBlue))
			check(scoredRed, "Blue pit should score for Red")
			check(SoccerWorld.score(world, RED) == 1 and SoccerWorld.score(world, BLUE) == 1)
			check(ball.pos.x == 0 and ball.pos.y == 3 and ball.pos.z == 0 and not ball.enabled, "puck reset to center")
		end,
	},
}

return tests
