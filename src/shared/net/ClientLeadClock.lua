--!strict
-- src/shared/net/ClientLeadClock.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Keeps the client's input tick ahead of the server's by one-way latency plus a jitter margin. The
-- server reports the worst depth of its input buffer; the client runs its fixed step slightly fast or
-- slow until that depth sits at the target, which makes the lead exactly RTT/2 + observed jitter +
-- TARGET_DEPTH_TICKS. Also smooths the round-trip estimate from echoed timestamps.
-- OpenKart netcode (no upstream counterpart). Pure Luau (zero Roblox API).

export type State = {
	rate: number, -- multiplier for the client's fixed-step dt
	rttMs: number?,
	minDepth: number,
	epoch: number,
}

local ClientLeadClock = {}

-- Covers a lost packet (2 ticks at 60 Hz send) twice over.
ClientLeadClock.TARGET_DEPTH_TICKS = 4
ClientLeadClock.DEADBAND_TICKS = 2
-- Speed up faster than slow down: a late input costs a correction, an early one only latency.
ClientLeadClock.UP_GAIN = 0.005
ClientLeadClock.DOWN_GAIN = 0.0015
ClientLeadClock.MAX_RATE_UP = 0.03
ClientLeadClock.MAX_RATE_DOWN = 0.015
local RTT_ALPHA = 0.1
local RTT_LIMIT_MS = 10000

function ClientLeadClock.new(): State
	return { rate = 1.0, rttMs = nil, minDepth = 0, epoch = -1 }
end

function ClientLeadClock.observeDepth(state: State, minDepth: number, epoch: number): ()
	state.minDepth = minDepth
	if epoch ~= state.epoch then
		-- New mapping: its depth window has not filled yet.
		state.epoch = epoch
		state.rate = 1.0
		return
	end
	local err = ClientLeadClock.TARGET_DEPTH_TICKS - minDepth
	if err > 0 then
		state.rate = 1.0 + math.min(ClientLeadClock.MAX_RATE_UP, err * ClientLeadClock.UP_GAIN)
	elseif err < -ClientLeadClock.DEADBAND_TICKS then
		local excess = err + ClientLeadClock.DEADBAND_TICKS
		state.rate = 1.0 + math.max(-ClientLeadClock.MAX_RATE_DOWN, excess * ClientLeadClock.DOWN_GAIN)
	else
		state.rate = 1.0
	end
end

-- echoMs is the client timestamp the server last received, holdMs how long it sat there.
function ClientLeadClock.observeEcho(state: State, nowMs: number, echoMs: number, holdMs: number): ()
	local sample = (math.floor(nowMs) - echoMs - holdMs) % 65536
	if sample > RTT_LIMIT_MS then
		return
	end
	local rtt = state.rttMs
	state.rttMs = if rtt == nil then sample else rtt + (sample - rtt) * RTT_ALPHA
end

return table.freeze(ClientLeadClock)
