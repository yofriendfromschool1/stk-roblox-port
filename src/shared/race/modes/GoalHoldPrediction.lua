--!strict
-- src/shared/race/modes/GoalHoldPrediction.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client side of the soccer goal phase. The server pins every kart and keeps the ball off while the phase runs
-- (ArenaSession freezeKarts / stepSoccer), then puts the karts back on their grid slots and re-enables the ball one
-- tick before the phase ends (SoccerWorld SOCCER_RESET_TICKS_BEFORE_END). The client learns "goal phase" from the mode
-- state, which can trail the server; the kart reset (a `place` snapshot) is the earlier, exact signal, so it releases
-- the hold for kart and ball alike. Without that the predicted ball stayed frozen until the mode state caught up and
-- every snapshot in between rewound on a ball mismatch.
-- OpenKart netcode (no upstream counterpart). Pure Luau (zero Roblox API).

export type Gate = {
	released: boolean, -- the kart reset arrived while the mode state still said "goal phase"
}

local GoalHoldPrediction = {}

function GoalHoldPrediction.new(): Gate
	return { released = false }
end

--- True while the client must hold its kart and keep its ball off.
--- `modeGoalPhase` is the (possibly stale) goal phase flag of the mode state.
function GoalHoldPrediction.active(gate: Gate, modeGoalPhase: boolean): boolean
	if not modeGoalPhase then
		gate.released = false
		return false
	end
	return not gate.released
end

--- The server just reset the karts (resetSeq bump): the phase is over for prediction purposes.
function GoalHoldPrediction.onKartsReset(gate: Gate, modeGoalPhase: boolean)
	gate.released = modeGoalPhase
end

return GoalHoldPrediction
