--!strict
-- tests/GoalHold.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Soccer goal phase: the server tells clients the phase ended on the tick it ends (not up to 0.5 s later), and the
-- client's prediction lets go of the karts and the ball as soon as the kart reset arrives, whatever order the
-- mode state and the reset snapshot arrive in.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local ContactWorld = require("./support/ContactWorld")
local GoalHoldPrediction = require("../src/shared/race/modes/GoalHoldPrediction")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local SoccerWorld = require("../src/shared/race/modes/SoccerWorld")

type TestCase = { name: string, fn: () -> () }

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local TPS = ArenaModeTuning.TICKS_PER_SECOND
local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE

local function newKart(pos: { x: number, y: number, z: number }, yaw: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	return KartSolver.createState(prof, { x = pos.x, y = pos.y, z = pos.z }, yaw)
end

-- Runs a soccer session through a goal. Returns, per tick, whether the goal phase was on and whether the session was
-- dirty after the step (the server broadcasts the mode state when it is), plus the tick the kart reset happened.
local function goalTimeline(): ({ boolean }, { boolean }, number, number)
	local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
	local sess = ArenaSession.new({
		arena = arena,
		raceType = "SOCCER",
		difficulty = "hard",
		ids = { "r1", "b1" },
		humans = {},
		teams = { r1 = RED, b1 = BLUE },
		slots = { r1 = 1, b1 = 0 },
		config = { goalTarget = 3 },
	})
	local states: { [string]: KartSolver.KartState } = {}
	for _, sid in { "r1", "b1" } do
		local pos, yaw = ArenaSession.startPose(sess, sid)
		states[sid] = newKart(pos, yaw)
	end
	local ctx: ArenaSession.Context = {
		getState = function(sid: string)
			return states[sid]
		end,
		query = ContactWorld.query,
		dt = 1 / TPS,
		active = true,
		itemWorld = nil,
	}
	local ball = sess.ball :: any
	ball.enabled = true
	ball.pos = { x = 0, y = 0.36, z = 64.0 }
	ball.prevPos = { x = 0, y = 0.36, z = 64.0 }
	ball.linVel = { x = 0, y = 0, z = 12 }
	(sess.soccer :: any).ballHitter = "r1"
	ArenaSession.snapshot(sess) -- clears the initial dirty flag

	local phase: { boolean } = {}
	local dirty: { boolean } = {}
	local resetTick = -1
	for tick = 1, 3 * TPS + 40 do
		local events = ArenaSession.step(sess, ctx)
		for _, e in events do
			if e.kind == "kartsReset" and resetTick < 0 then
				resetTick = tick
			end
		end
		phase[tick] = SoccerWorld.isGoalPhase(sess.soccer :: SoccerWorld.State)
		dirty[tick] = sess.dirty
		ArenaSession.snapshot(sess) -- what the server's broadcast does: send, then clear the flag
	end
	local goalTick = 0
	for tick = 1, #phase do
		if phase[tick] then
			goalTick = tick
			break
		end
	end
	return phase, dirty, goalTick, resetTick
end

local tests: { TestCase } = {
	{
		name = "the session is dirty on the tick the goal phase ends, so clients hear it at once",
		fn = function()
			local phase, dirty, goalTick, resetTick = goalTimeline()
			check(goalTick > 0, "a goal was scored")
			check(resetTick > goalTick, "the karts were reset")
			local endTick = -1
			for tick = goalTick + 1, #phase do
				if phase[tick - 1] and not phase[tick] then
					endTick = tick
					break
				end
			end
			check(endTick > 0, "the phase ended")
			check(dirty[endTick], "no mode-state update on the tick the phase ended")
			-- and nothing keeps the session dirty for no reason in the quiet ticks after it
			check(not dirty[endTick + 5], "dirty again with nothing to report")
			check(dirty[goalTick], "the goal tick itself reports the phase start")
		end,
	},
	{
		name = "the kart reset comes before the phase ends (the case the client gate has to cover)",
		fn = function()
			local phase, _, _, resetTick = goalTimeline()
			check(phase[resetTick], "reset happens while the mode state still says goal phase")
			check(not phase[resetTick + 1] or not phase[resetTick + 2], "and the phase ends right after it")
		end,
	},
	{
		name = "GoalHoldPrediction: holds during the phase, lets go of kart and ball on the reset, re-arms for the next goal",
		fn = function()
			local gate = GoalHoldPrediction.new()
			check(not GoalHoldPrediction.active(gate, false), "no hold outside a goal phase")
			check(GoalHoldPrediction.active(gate, true), "hold during the phase")
			GoalHoldPrediction.onKartsReset(gate, true)
			check(
				not GoalHoldPrediction.active(gate, true),
				"the reset releases the hold while the mode state still says goal"
			)
			check(not GoalHoldPrediction.active(gate, false), "the mode state catching up changes nothing")
			check(GoalHoldPrediction.active(gate, true), "the next goal holds again")
		end,
	},
	{
		name = "a reset snapshot with no goal phase on the client does not pre-release the next phase",
		fn = function()
			local gate = GoalHoldPrediction.new()
			GoalHoldPrediction.onKartsReset(gate, false) -- race start grid placement
			check(GoalHoldPrediction.active(gate, true), "a goal right after still holds")
		end,
	},
	{
		name = "any arrival order of the mode state and the reset snapshot: the client is never holding after the reset arrived",
		fn = function()
			local phase, _, goalTick, resetTick = goalTimeline()
			local endTick = resetTick + 1
			for modeDelay = 0, 60, 3 do
				for resetDelay = 0, 60, 3 do
					local gate = GoalHoldPrediction.new()
					local stuck = 0
					for t = goalTick, endTick + 120 do
						-- what the client knows at client time t: the mode state as of t - modeDelay, a reset that
						-- happened at resetTick once t >= resetTick + resetDelay
						local seen = t - modeDelay
						local modeGoal = if seen < 1 then false else (phase[math.min(seen, #phase)] == true)
						if t == resetTick + resetDelay then
							GoalHoldPrediction.onKartsReset(gate, modeGoal)
						end
						local holding = GoalHoldPrediction.active(gate, modeGoal)
						if t >= resetTick + resetDelay and holding then
							stuck += 1
						end
					end
					check(
						stuck == 0,
						string.format(
							"held %d ticks after the reset (mode +%d, reset +%d)",
							stuck,
							modeDelay,
							resetDelay
						)
					)
				end
			end
		end,
	},
}

return tests
