--!strict
-- src/shared/net/BallSnapshotGate.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Decides when a kart or projectile touching the soccer ball forces an immediate snapshot to every client.
-- A hit changes the ball's velocity in a way no client can predict, so the tick the contact starts is sent at once.
-- A kart that keeps pushing the ball touches it every tick; forcing a snapshot for each of those ticks sends the
-- full state at the 120 Hz tick rate instead of the 30 Hz snapshot rate, and every one of them can start a client
-- rewind. A sphere that is dribbled stays in contact far longer than a puck that slides away, so it is the sphere
-- fields that flooded the clients. Follow-up ticks ride the normal snapshot cadence.
-- OpenKart netcode (no upstream counterpart). Pure Luau (zero Roblox API).

export type State = {
	lastTouchTick: number,
	forcedThisTick: boolean,
}

local BallSnapshotGate = {}

function BallSnapshotGate.new(): State
	return { lastTouchTick = -1000, forcedThisTick = false }
end

--- `touched`: the ball's last contact is this tick. `tick`: the ball's tick. Safe to call more than once a tick.
function BallSnapshotGate.shouldForce(state: State, touched: boolean, tick: number): boolean
	if not touched then
		return false
	end
	if state.lastTouchTick == tick then
		return state.forcedThisTick
	end
	local starts = tick - state.lastTouchTick > 1
	state.lastTouchTick = tick
	state.forcedThisTick = starts
	return starts
end

function BallSnapshotGate.reset(state: State)
	state.lastTouchTick = -1000
	state.forcedThisTick = false
end

return BallSnapshotGate
