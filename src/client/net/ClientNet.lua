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
local WindowStats = require(Shared.net.WindowStats)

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
	-- Input -> sim: from the key press (or first changed input) to the fixed tick that carried it.
	inputToSimMsP50: number,
	inputToSimMsMax: number,
	-- Rollback replay: render-frame time spent re-simulating, and how many ticks.
	replayMsP50: number,
	replayMsMax: number,
	replayTicksMax: number,
	-- Every full rewind per second (rewindsPerSec counts only pose divergences) and the ones the gate deferred.
	rewindsAllPerSec: number,
	deferredPerSec: number,
	-- Since the race started: ticks the server input buffer had to hold the last input (missed) or received after
	-- their tick (late), and fire presses the client discarded (suppression, queue overflow).
	srvMissed: number,
	srvLate: number,
	pulsesDropped: number,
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
local rewindsAll, deferred, pulsesDropped, srvMissed, srvLate = 0, 0, 0, 0, 0
local lastSrvMissed: number?, lastSrvLate: number? = nil, nil -- last cumulative u8 counters from the server
local inputToSim = WindowStats.new()
local replayMs = WindowStats.new()
local replayTicksMax = 0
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
	inputToSimMsP50 = 0,
	inputToSimMsMax = 0,
	replayMsP50 = 0,
	replayMsMax = 0,
	replayTicksMax = 0,
	rewindsAllPerSec = 0,
	deferredPerSec = 0,
	srvMissed = 0,
	srvLate = 0,
	pulsesDropped = 0,
}

-- Call when the race is rebuilt; the connection estimates (RTT, jitter) stay.
function ClientNet.reset()
	table.clear(frames)
	ackSeq = 0
	lastTick = 0
	pulsesDropped, srvMissed, srvLate = 0, 0, 0
	lastSrvMissed, lastSrvLate = nil, nil
	ClientNet.clearRemotes()
end

function ClientNet.clearRemotes()
	RemoteRoster.clear(roster)
	table.clear(samples)
end

function ClientNet.push(seq: number, input: NetCodec.Input, reset: boolean, grantNitro: boolean, flyAxis: number?)
	table.insert(frames, { seq = seq, input = input, reset = reset, grantNitro = grantNitro, flyAxis = flyAxis })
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
		if net.missed ~= nil and net.late ~= nil then
			-- Cumulative u8 counters: the first packet only sets the baseline, later ones add the wrapped difference.
			-- A jump above 64 in one snapshot is a replaced server buffer (counters back at 0), not 64 missed ticks.
			if lastSrvMissed ~= nil and lastSrvLate ~= nil then
				local dMissed = (net.missed - lastSrvMissed) % 256
				local dLate = (net.late - lastSrvLate) % 256
				srvMissed += if dMissed <= 64 then dMissed else 0
				srvLate += if dLate <= 64 then dLate else 0
			end
			lastSrvMissed, lastSrvLate = net.missed, net.late
		end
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

--- Any rewind the gate allowed or deferred (not only pose divergences), for the F3 diagnosis row.
function ClientNet.noteRewindAny(wasDeferred: boolean)
	if wasDeferred then
		deferred += 1
	else
		rewindsAll += 1
	end
end

--- Frame time and tick count of one rollback replay.
function ClientNet.noteReplay(ms: number, ticks: number)
	WindowStats.push(replayMs, ms)
	replayTicksMax = math.max(replayTicksMax, ticks)
end

--- Milliseconds between an input event and the fixed tick that carried it.
function ClientNet.noteInputLatency(ms: number)
	WindowStats.push(inputToSim, ms)
end

function ClientNet.notePulsesDropped(count: number)
	pulsesDropped += count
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
		local inP50, inMax = WindowStats.roll(inputToSim)
		local rpP50, rpMax = WindowStats.roll(replayMs)
		stats = {
			inputToSimMsP50 = inP50,
			inputToSimMsMax = inMax,
			replayMsP50 = rpP50,
			replayMsMax = rpMax,
			replayTicksMax = replayTicksMax,
			rewindsAllPerSec = (rewindsAll + deferred) / span,
			deferredPerSec = deferred / span,
			srvMissed = srvMissed,
			srvLate = srvLate,
			pulsesDropped = pulsesDropped,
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
		rewindsAll, deferred = 0, 0
		replayTicksMax = 0
	end
	return stats
end

return ClientNet
