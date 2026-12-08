--!strict
-- src/client/net/ClientNet.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client end of the unreliable netcode: redundant tick-tagged input packets, snapshot reassembly,
-- input tick lead, interpolation delay and the live counters shown on the F3 overlay.
-- OpenKart netcode (no upstream counterpart).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClientLeadClock = require(Shared.net.ClientLeadClock)
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local InputRedundancy = require(Shared.net.InputRedundancy)
local JitterEstimator = require(Shared.net.JitterEstimator)
local NetCodec = require(Shared.net.NetCodec)
local RemoteRoster = require(Shared.net.RemoteRoster)

export type RemoteSample = { serverTime: number, kart: GreyboxProtocol.RemoteKartState }

export type Stats = {
	rttMs: number,
	rewindsPerSec: number,
	minDepth: number,
	leadRate: number,
	snapshotHz: number,
	snapshotBytes: number,
	lossPct: number,
	interpDelayMs: number,
	inputBytes: number,
}

local ClientNet = {}

local SEND_MIN_INTERVAL_SEC = 1 / 70 -- one packet per 60 Hz frame at most
local FRAME_HISTORY = 64
local SAMPLE_HISTORY = 600 -- bound while nothing drains the queue (loading)

local frames: { NetCodec.Frame } = {}
local lead = ClientLeadClock.new()
local jitter = JitterEstimator.new()
local reassembler = NetCodec.newReassembler()
local ackSeq = 0
local lastSendAt = 0.0
local lastTick = 0
local lastId = -1
local roster = RemoteRoster.new()
local samples: { RemoteSample } = {}

local windowStart = os.clock()
local received, skipped, rewinds, bytes, inputBytes = 0, 0, 0, 0, 0
local stats: Stats = {
	rttMs = 0,
	rewindsPerSec = 0,
	minDepth = 0,
	leadRate = 1,
	snapshotHz = 0,
	snapshotBytes = 0,
	lossPct = 0,
	interpDelayMs = 0,
	inputBytes = 0,
}

-- Call when the race is rebuilt; the connection estimates (RTT, jitter) stay.
function ClientNet.reset()
	table.clear(frames)
	ackSeq = 0
	lastTick = 0
	ClientNet.clearRemotes()
end

function ClientNet.clearRemotes()
	RemoteRoster.clear(roster)
	table.clear(samples)
end

function ClientNet.push(seq: number, input: NetCodec.Input, reset: boolean, grantNitro: boolean)
	table.insert(frames, { seq = seq, input = input, reset = reset, grantNitro = grantNitro })
	if #frames > FRAME_HISTORY then
		table.remove(frames, 1)
	end
end

function ClientNet.send(remote: UnreliableRemoteEvent)
	local now = os.clock()
	if #frames == 0 or now - lastSendAt < SEND_MIN_INTERVAL_SEC then
		return
	end
	lastSendAt = now
	local packet = NetCodec.encodeInputs(now * 1000, InputRedundancy.select(frames, ackSeq))
	inputBytes = buffer.len(packet)
	remote:FireServer(packet)
end

-- Returns the snapshot once all of its fragments are in and it is newer than the last one.
function ClientNet.onPacket(raw: any, notice: any, serverNow: number): GreyboxProtocol.TelemetryPacket?
	if type(raw) ~= "buffer" then
		return nil
	end
	bytes += buffer.len(raw)
	local payload = NetCodec.reassemble(reassembler, raw)
	if payload == nil then
		return nil
	end
	local id = reassembler.newestDone
	if lastId >= 0 and id > lastId and id - lastId < 120 then
		skipped += id - lastId - 1
	end
	lastId = id
	received += 1

	local snapshot = GreyboxProtocol.unpackSnapshot(payload, notice)
	if snapshot == nil or snapshot.tick <= lastTick then
		return nil
	end
	lastTick = snapshot.tick
	ackSeq = snapshot.lastInputSeq
	if snapshot.serverTime ~= nil then
		JitterEstimator.observe(jitter, serverNow, snapshot.serverTime)
	end
	-- Merged here, not by the frame loop: it keeps only the newest snapshot, and each one carries different karts.
	local sentAt = snapshot.serverTime or serverNow
	for _, kart in RemoteRoster.apply(roster, snapshot.remoteKarts or {}, sentAt) do
		table.insert(samples, { serverTime = sentAt, kart = kart })
		if #samples > SAMPLE_HISTORY then
			table.remove(samples, 1)
		end
	end
	local net = snapshot.net
	if net ~= nil then
		ClientLeadClock.observeDepth(lead, net.minDepth, net.epoch)
		if net.echoMs ~= nil then
			ClientLeadClock.observeEcho(lead, os.clock() * 1000, net.echoMs, net.holdMs)
		end
	end
	return snapshot
end

-- Every kart update received since the last call, for the interpolation buffers.
function ClientNet.takeRemoteSamples(): { RemoteSample }
	local out = samples
	samples = {}
	return out
end

-- All known remote karts, and how old each one's state is at `serverTime`.
function ClientNet.remotes(serverTime: number): ({ GreyboxProtocol.RemoteKartState }, { [string]: number })
	local list = RemoteRoster.list(roster)
	local ages: { [string]: number } = {}
	for _, kart in list do
		ages[kart.id] = RemoteRoster.age(roster, kart.id, serverTime)
	end
	return list, ages
end

-- Multiplier for the client's fixed-step dt.
function ClientNet.leadRate(): number
	return lead.rate
end

function ClientNet.epoch(): number
	return lead.epoch
end

function ClientNet.noteRewind()
	rewinds += 1
end

-- How far behind the synced server clock to draw interpolated entities.
function ClientNet.stepInterpDelay(dt: number): number
	return JitterEstimator.step(jitter, dt)
end

function ClientNet.stats(): Stats
	local now = os.clock()
	local span = now - windowStart
	if span >= 1.0 then
		local count = math.max(1, received)
		stats = {
			rttMs = lead.rttMs or 0,
			rewindsPerSec = rewinds / span,
			minDepth = lead.minDepth,
			leadRate = lead.rate,
			snapshotHz = received / span,
			snapshotBytes = bytes / count,
			lossPct = 100 * skipped / math.max(1, skipped + received),
			interpDelayMs = jitter.bufferSec * 1000,
			inputBytes = inputBytes,
		}
		windowStart = now
		received, skipped, rewinds, bytes = 0, 0, 0, 0
	end
	return stats
end

return ClientNet
