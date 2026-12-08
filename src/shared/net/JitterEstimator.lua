--!strict
-- src/shared/net/JitterEstimator.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Chooses how far behind the synced server clock to draw interpolated entities: the fastest recent
-- transit plus a buffer sized by arrival jitter, slewed so render time never jumps.
-- OpenKart netcode (no upstream counterpart). Pure Luau (zero Roblox API).

export type State = {
	ages: { number }, -- recent (arrival - serverTime) samples
	cursor: number,
	delaySec: number?, -- total delay behind the server clock
	targetSec: number,
	bufferSec: number, -- buffer part of the delay, for telemetry
}

local JitterEstimator = {}

JitterEstimator.WINDOW = 30 -- 1 s of snapshots
JitterEstimator.MIN_BUFFER_SEC = 0.08
JitterEstimator.MAX_BUFFER_SEC = 0.11
-- Two 30 Hz snapshot intervals cover one lost snapshot; the jitter spread is added on top.
local BASE_SEC = 2 / 30
local SLEW_PER_SEC = 0.05
local JUMP_SEC = 0.5

function JitterEstimator.new(): State
	return { ages = {}, cursor = 0, delaySec = nil, targetSec = 0.1, bufferSec = 0.1 }
end

function JitterEstimator.observe(state: State, arrivalServerNow: number, snapshotServerTime: number): ()
	state.cursor = state.cursor % JitterEstimator.WINDOW + 1
	state.ages[state.cursor] = arrivalServerNow - snapshotServerTime
	local lowest, highest = math.huge, -math.huge
	for _, age in state.ages do
		lowest = math.min(lowest, age)
		highest = math.max(highest, age)
	end
	state.bufferSec =
		math.clamp(BASE_SEC + (highest - lowest), JitterEstimator.MIN_BUFFER_SEC, JitterEstimator.MAX_BUFFER_SEC)
	state.targetSec = math.max(0, lowest) + state.bufferSec
end

-- Advances the slew and returns the delay to subtract from the server clock.
function JitterEstimator.step(state: State, dt: number): number
	local delay = state.delaySec
	local target = state.targetSec
	if delay == nil or math.abs(target - delay) > JUMP_SEC then
		if #state.ages == 0 then
			return target
		end
		delay = target
	else
		local maxStep = SLEW_PER_SEC * math.max(0, dt)
		delay += math.clamp(target - delay, -maxStep, maxStep)
	end
	state.delaySec = delay
	return delay :: number
end

return table.freeze(JitterEstimator)
