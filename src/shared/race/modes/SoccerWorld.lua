--!strict
-- src/shared/race/modes/SoccerWorld.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/soccer_world.cpp:L239-L282 (setup, goal target), L482-L580 (onCheckGoalTriggered),
-- L707-L735 (resetKartsToSelfGoals), L744-L783 (isRaceOver, getKartSoccerResult), L792-L838
-- (updateBallPosition: off-navmesh reset) and L860-L871 (isCorrectGoal) (STK 1.5 rev 18627)
-- Pure soccer rules: the server feeds it the ball's previous and current position each fixed step.
--
-- Scoring is by goal LINE, not by who kicked: crossing the `first_goal` line scores for the red team, the other
-- line for blue (soccer_world.cpp:L552-L554, L569-L576), so an own goal credits the opponent. A goal needs a
-- kart to have touched the ball (m_ball_hitter ~= -1), otherwise the ball is only reset (L503). A time-up tie
-- is a draw for both teams: STK has no overtime (getKartSoccerResult, L774-L783).

local ArenaModeTuning = require("./ArenaModeTuning")
local CheckGoal = require("./CheckGoal")
local Math3D = require("../../sim/Math3D")

type Vec3 = Math3D.Vec3

export type Goal = {
	p1: Vec3,
	p2: Vec3,
	firstGoal: boolean,
}

export type Config = {
	goalTarget: number?, -- goal mode: first team to this many goals wins
	timeLimit: number?, -- time mode (seconds, counts down)
}

export type Scorer = {
	id: string,
	correctGoal: boolean,
	time: number, -- seconds left (time mode) or elapsed (goal mode) when the goal went in
}

export type State = {
	config: Config,
	goals: { Goal },
	teams: { [string]: number },
	tick: number,
	ticksBackToOwnGoal: number, -- goals are ignored until this tick (the goal phase)
	redScorers: { Scorer },
	blueScorers: { Scorer },
	ballHitter: string?,
	raceOver: boolean,
	offNavmeshTicks: number,
	winner: number?, -- TEAM_RED / TEAM_BLUE, nil = draw (valid once raceOver)
}

export type Event = {
	kind: "goal" | "ballReset" | "kartsReset" | "raceOver",
	team: number?, -- team that scored (goal)
	scorerId: string?,
	correct: boolean?,
	redScore: number?,
	blueScore: number?,
	winner: number?,
	reason: string?,
}

local SoccerWorld = {}

local TPS = ArenaModeTuning.TICKS_PER_SECOND

function SoccerWorld.create(config: Config, goals: { Goal }, teams: { [string]: number }): State
	assert(config.goalTarget ~= nil or config.timeLimit ~= nil, "soccer needs a goal target or a time limit")
	return {
		config = config,
		goals = goals,
		teams = teams,
		tick = 0,
		ticksBackToOwnGoal = 0,
		redScorers = {},
		blueScorers = {},
		ballHitter = nil,
		raceOver = false,
		offNavmeshTicks = 0,
		winner = nil,
	}
end

-- getScore(team): number of goals scored INTO the other team's net (soccer_world.hpp:L167-L171)
function SoccerWorld.score(state: State, team: number): number
	return if team == ArenaModeTuning.TEAM_RED then #state.redScorers else #state.blueScorers
end

function SoccerWorld.isGoalPhase(state: State): boolean
	return state.tick < state.ticksBackToOwnGoal
end

-- Seconds left in time mode, elapsed seconds in goal mode (clock mode COUNTDOWN / CHRONO, soccer_world.cpp:L239-L249).
function SoccerWorld.clock(state: State): number
	local elapsed = state.tick / TPS
	if state.config.timeLimit ~= nil then
		return math.max(0, state.config.timeLimit - elapsed)
	end
	return elapsed
end

-- soccer_world.cpp:L860-L871
function SoccerWorld.isCorrectGoal(state: State, kartId: string, firstGoal: boolean): boolean
	local team = state.teams[kartId]
	if team == nil then
		return false
	end
	if firstGoal then
		return team == ArenaModeTuning.TEAM_RED
	end
	return team == ArenaModeTuning.TEAM_BLUE
end

-- soccer_world.cpp:L774-L783 getKartSoccerResult: true = the kart's team won (or the match was a draw).
function SoccerWorld.kartWon(state: State, kartId: string): boolean
	if #state.redScorers == #state.blueScorers then
		return true
	end
	local redWin = #state.redScorers > #state.blueScorers
	local team = state.teams[kartId]
	return (redWin and team == ArenaModeTuning.TEAM_RED) or (not redWin and team == ArenaModeTuning.TEAM_BLUE)
end

local function finish(state: State, events: { Event })
	if state.raceOver then
		return
	end
	state.raceOver = true
	local red, blue = #state.redScorers, #state.blueScorers
	state.winner = if red > blue then ArenaModeTuning.TEAM_RED elseif blue > red then ArenaModeTuning.TEAM_BLUE else nil
	table.insert(events, {
		kind = "raceOver",
		winner = state.winner,
		redScore = red,
		blueScore = blue,
	})
end

-- soccer_world.cpp:L482-L580 onCheckGoalTriggered
local function onGoal(state: State, firstGoal: boolean, events: { Event })
	if state.raceOver or state.tick < state.ticksBackToOwnGoal then
		return
	end
	state.ticksBackToOwnGoal = state.tick + ArenaModeTuning.SOCCER_GOAL_PHASE_SECONDS * TPS
	-- the ball is reset to its initial pose and frozen for the goal phase (m_ball->reset(); setEnabled(false))
	table.insert(events, { kind = "ballReset", reason = "goal" })
	local hitter = state.ballHitter
	if hitter ~= nil then
		local scorer: Scorer = {
			id = hitter,
			correctGoal = SoccerWorld.isCorrectGoal(state, hitter, firstGoal),
			time = SoccerWorld.clock(state),
		}
		-- "true first_goal means it's blue goal being shoot, so red team can score" (L569-L572)
		if firstGoal then
			table.insert(state.redScorers, scorer)
		else
			table.insert(state.blueScorers, scorer)
		end
		table.insert(events, {
			kind = "goal",
			team = if firstGoal then ArenaModeTuning.TEAM_RED else ArenaModeTuning.TEAM_BLUE,
			scorerId = hitter,
			correct = scorer.correctGoal,
			redScore = #state.redScorers,
			blueScore = #state.blueScorers,
		})
	end
	local target = state.config.goalTarget
	if state.config.timeLimit == nil and target ~= nil then
		if #state.redScorers >= target or #state.blueScorers >= target then
			finish(state, events)
		end
	end
end

-- Set by the server whenever a kart touches the ball (physics.cpp:L290-L294; flyables set their owner).
function SoccerWorld.setBallHitter(state: State, kartId: string?)
	state.ballHitter = kartId
end

-- The ball went back to its initial pose: nobody has touched it yet (m_ball_hitter is only replaced on contact,
-- but the scorer must not carry over, so the server clears it after a reset).
function SoccerWorld.clearHitter(state: State)
	state.ballHitter = nil
end

-- One fixed step (the race clock is running). `onNavmesh` is false while the ball is outside every navmesh quad;
-- pass true on tracks without a navmesh.
function SoccerWorld.step(state: State, ballPrev: Vec3, ballCur: Vec3, onNavmesh: boolean): { Event }
	local events: { Event } = {}
	if state.raceOver then
		return events
	end
	state.tick += 1

	-- time mode: countdownReachedZero (soccer_world.cpp:L763-L772)
	if state.config.timeLimit ~= nil and state.tick >= state.config.timeLimit * TPS then
		finish(state, events)
		return events
	end

	-- the karts and the ball go back to their start one tick before the goal phase ends (L451-L456)
	if
		SoccerWorld.isGoalPhase(state)
		and state.ticksBackToOwnGoal - state.tick == ArenaModeTuning.SOCCER_RESET_TICKS_BEFORE_END
	then
		table.insert(events, { kind = "kartsReset", reason = "goal" })
		state.ballHitter = nil
	end

	-- ball off the navmesh for 2 s: reset ball and karts (L812-L838, offline branch)
	if not onNavmesh and state.tick > state.ticksBackToOwnGoal then
		state.offNavmeshTicks += 1
		if state.offNavmeshTicks >= ArenaModeTuning.SOCCER_BALL_OFF_NAVMESH_SECONDS * TPS then
			state.offNavmeshTicks = 0
			state.ballHitter = nil
			table.insert(events, { kind = "ballReset", reason = "offNavmesh" })
			table.insert(events, { kind = "kartsReset", reason = "offNavmesh" })
		end
	else
		state.offNavmeshTicks = 0
	end

	for _, goal in state.goals do
		if CheckGoal.crossed(ballPrev, ballCur, goal.p1, goal.p2) then
			onGoal(state, goal.firstGoal, events)
		end
	end
	return events
end

return table.freeze(SoccerWorld)
