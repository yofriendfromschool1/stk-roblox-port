--!strict
-- src/shared/net/InputAckClock.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Maps the server's fixed tick onto one client's input sequence (one seq per 120 Hz client tick),
-- so a snapshot acknowledges the client tick its state corresponds to. The server holds the latest
-- input across several ticks; acknowledging only that packet's seq made the client replay ticks the
-- snapshot already contained, by a different amount on almost every snapshot.
-- A constant error in the offset is harmless to prediction; a changing one is a visible position
-- pulse, and an acknowledgement ahead of the client cannot be replayed at all. So the offset
-- follows the windowed minimum (latest packet arrivals) and trails it by a safety lag.
-- OpenKart netcode (no upstream counterpart; STK uses RewindManager). Pure Luau (zero Roblox API).

export type State = {
	offset: number?, -- client seq minus server tick
	samples: { number }, -- ring buffer of recent offset measurements
	cursor: number,
}

local InputAckClock = {}

InputAckClock.WINDOW_PACKETS = 60 -- 2 s of 30 Hz input heartbeats
-- One 60 Hz frame / Heartbeat batch of 120 Hz ticks: keeps the acknowledgement behind the client
-- when both ends advance two ticks at a time and latency is near zero.
InputAckClock.SAFETY_TICKS = 2
InputAckClock.RISE_HYSTERESIS_TICKS = 1

function InputAckClock.new(): State
	return { offset = nil, samples = {}, cursor = 0 }
end

-- Call when a packet with a new highest seq arrives. serverTick is the last simulated tick: the
-- packet's input first applies on the next one.
function InputAckClock.observe(state: State, packetSeq: number, serverTick: number): ()
	state.cursor = state.cursor % InputAckClock.WINDOW_PACKETS + 1
	state.samples[state.cursor] = packetSeq - 1 - serverTick

	local lowest = math.huge
	for _, sample in state.samples do
		lowest = math.min(lowest, sample)
	end

	local offset = state.offset
	if offset == nil or lowest < offset or lowest > offset + InputAckClock.RISE_HYSTERESIS_TICKS then
		state.offset = lowest
	end
end

-- The server dropped this many ticks of simulation time (FixedStep debt shed), so every later
-- server tick stands for a client seq that much higher.
function InputAckClock.shift(state: State, droppedTicks: number): ()
	for i, sample in state.samples do
		state.samples[i] = sample + droppedTicks
	end
	local offset = state.offset
	if offset ~= nil then
		state.offset = offset + droppedTicks
	end
end

-- Sequence number to acknowledge in a snapshot taken at serverTick. 0 before any input arrived.
function InputAckClock.ackSeq(state: State, serverTick: number): number
	local offset = state.offset
	if offset == nil then
		return 0
	end
	return math.max(0, serverTick + offset - InputAckClock.SAFETY_TICKS)
end

return table.freeze(InputAckClock)
