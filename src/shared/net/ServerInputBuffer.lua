--!strict
-- src/shared/net/ServerInputBuffer.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Per-player jitter buffer of tick-tagged inputs. Each client input seq is one 120 Hz client tick and
-- the server consumes exactly one per server tick (seq = tick + offset), so a snapshot acknowledges
-- the very input it was simulated with. OpenKart netcode (STK's server rewinds instead, see
-- docs/decisions.md). Pure Luau (zero Roblox API).

local NetCodec = require("./NetCodec")

export type State = {
	offset: number?, -- consumed client seq minus server tick
	slots: { [number]: NetCodec.Frame },
	newestSeq: number,
	lastConsumedSeq: number,
	lastInput: NetCodec.Input,
	-- Artist Debug flight request (+1 / -1 / 0) of the consumed frame. The server applies it only when
	-- ArtistDebug.serverMayFly says the session is solo; held through a stall like lastInput.
	flyAxis: number,
	holdTicks: number,
	lowTicks: number,
	highTicks: number,
	ticksSinceReceive: number,
	epoch: number, -- bumps when the seq mapping is rebuilt
	missed: number,
	late: number,
	resetSeqSeen: number,
	grantSeqSeen: number,
	windowMin: number,
	prevWindowMin: number,
	windowTicks: number,
	-- Echo for the client's round-trip estimate
	echoClientTimeMs: number?,
	echoReceivedAt: number,
}

local ServerInputBuffer = {}

ServerInputBuffer.RING_SIZE = 256
-- Depth given to a new mapping; the client's lead controller then trims it.
ServerInputBuffer.ANCHOR_DEPTH_TICKS = 8
-- A held input is kept this long through a stall, then the kart coasts.
ServerInputBuffer.HOLD_LIMIT_TICKS = 60
ServerInputBuffer.REANCHOR_LOW_DEPTH = -8
ServerInputBuffer.REANCHOR_HIGH_DEPTH = 40
ServerInputBuffer.REANCHOR_AFTER_TICKS = 30
ServerInputBuffer.MAX_AHEAD_TICKS = 200
ServerInputBuffer.WINDOW_TICKS = 60
-- A seq this far below the newest means the client restarted its counter.
local RESTART_GAP = 1200

local function neutral(): NetCodec.Input
	return { accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
end

function ServerInputBuffer.new(): State
	return {
		offset = nil,
		slots = {},
		newestSeq = -1,
		lastConsumedSeq = -1,
		lastInput = neutral(),
		flyAxis = 0,
		holdTicks = 0,
		lowTicks = 0,
		highTicks = 0,
		ticksSinceReceive = 0,
		epoch = 0,
		missed = 0,
		late = 0,
		resetSeqSeen = -1,
		grantSeqSeen = -1,
		windowMin = math.huge,
		prevWindowMin = math.huge,
		windowTicks = 0,
		echoClientTimeMs = nil,
		echoReceivedAt = 0,
	}
end

local function anchor(state: State, serverTick: number)
	state.offset = state.newestSeq - serverTick - ServerInputBuffer.ANCHOR_DEPTH_TICKS
	state.epoch = (state.epoch + 1) % 256
	state.lowTicks = 0
	state.highTicks = 0
	state.windowMin = math.huge
	state.prevWindowMin = math.huge
	state.windowTicks = 0
end

-- serverTick is the last simulated tick. Returns true for each one-shot request seen for the first
-- time; redundant copies of the same tick do not repeat it.
function ServerInputBuffer.receive(
	state: State,
	packet: NetCodec.InputPacket,
	serverTick: number,
	now: number
): (boolean, boolean)
	if packet.newestSeq + RESTART_GAP < state.newestSeq then
		state.newestSeq = -1
		state.lastConsumedSeq = -1
		state.resetSeqSeen = -1
		state.grantSeqSeen = -1
		state.offset = nil
		table.clear(state.slots)
	end

	local wantsReset, wantsGrant = false, false
	local advanced = packet.newestSeq > state.newestSeq
	if advanced then
		state.newestSeq = packet.newestSeq
		state.ticksSinceReceive = 0
		state.echoClientTimeMs = packet.clientTimeMs
		state.echoReceivedAt = now
	end
	if state.offset == nil then
		anchor(state, serverTick)
	end

	for _, frame in packet.frames do
		if frame.reset and frame.seq > state.resetSeqSeen then
			state.resetSeqSeen = frame.seq
			wantsReset = true
		end
		if frame.grantNitro and frame.seq > state.grantSeqSeen then
			state.grantSeqSeen = frame.seq
			wantsGrant = true
		end
		local slot = frame.seq % ServerInputBuffer.RING_SIZE
		local held = state.slots[slot]
		if held == nil or held.seq < frame.seq then
			if frame.seq <= state.lastConsumedSeq then
				state.late += 1
			end
			state.slots[slot] = frame
		end
	end
	return wantsReset, wantsGrant
end

-- Call exactly once per server tick. Returns the input to simulate and whether it had to be held.
function ServerInputBuffer.consume(state: State, serverTick: number): (NetCodec.Input, boolean)
	local offset = state.offset
	if offset == nil then
		return state.lastInput, false
	end
	state.ticksSinceReceive += 1
	local seq = serverTick + offset
	local depth = state.newestSeq - seq

	-- Rebuild the mapping when it is persistently wrong (client hitch, server stall, pause).
	local receiving = state.ticksSinceReceive <= ServerInputBuffer.REANCHOR_AFTER_TICKS
	state.lowTicks = if receiving and depth < ServerInputBuffer.REANCHOR_LOW_DEPTH then state.lowTicks + 1 else 0
	state.highTicks = if depth > ServerInputBuffer.REANCHOR_HIGH_DEPTH then state.highTicks + 1 else 0
	if
		state.lowTicks >= ServerInputBuffer.REANCHOR_AFTER_TICKS
		or state.highTicks >= ServerInputBuffer.REANCHOR_AFTER_TICKS
		or depth > ServerInputBuffer.MAX_AHEAD_TICKS
	then
		anchor(state, serverTick - 1)
		offset = state.offset :: number
		seq = serverTick + offset
		depth = state.newestSeq - seq
	end

	if receiving then
		state.windowMin = math.min(state.windowMin, depth)
	end
	state.windowTicks += 1
	if state.windowTicks >= ServerInputBuffer.WINDOW_TICKS then
		state.prevWindowMin = state.windowMin
		state.windowMin = math.huge
		state.windowTicks = 0
	end

	state.lastConsumedSeq = math.max(state.lastConsumedSeq, seq)
	local frame = if seq >= 0 then state.slots[seq % ServerInputBuffer.RING_SIZE] else nil
	if frame ~= nil and frame.seq == seq then
		state.lastInput = frame.input
		state.flyAxis = frame.flyAxis or 0
		state.holdTicks = 0
		return frame.input, false
	end

	state.missed += 1
	state.holdTicks += 1
	if state.holdTicks > ServerInputBuffer.HOLD_LIMIT_TICKS then
		state.lastInput = neutral()
		state.flyAxis = 0
	end
	return state.lastInput, true
end

-- The server shed this many ticks of simulation time (FixedStep debt), so later ticks map higher.
function ServerInputBuffer.shift(state: State, droppedTicks: number): ()
	local offset = state.offset
	if offset ~= nil then
		state.offset = offset + droppedTicks
	end
end

-- Client seq of the input simulated on serverTick; 0 before any input arrived.
function ServerInputBuffer.ackSeq(state: State, serverTick: number): number
	local offset = state.offset
	if offset == nil then
		return 0
	end
	return math.max(0, serverTick + offset)
end

-- Worst buffer depth over the last half to full second (ticks of input still queued).
function ServerInputBuffer.minDepth(state: State): number
	local m = math.min(state.windowMin, state.prevWindowMin)
	if m == math.huge then
		return ServerInputBuffer.ANCHOR_DEPTH_TICKS - 1
	end
	return m
end

return table.freeze(ServerInputBuffer)
