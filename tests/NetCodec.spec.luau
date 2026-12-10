--!strict
-- tests/NetCodec.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Binary input and snapshot round-trips: sizes, quantization error and fragmentation.

local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local NetCodec = require("../src/shared/net/NetCodec")
local NetSim = require("./support/NetSim")

type TestCase = { name: string, fn: () -> () }

local function expect(value: any, message: string?): any
	if not value then
		error(message or "expectation failed", 2)
	end
	return value
end

local function frame(seq: number, steer: number, accel: number): NetCodec.Frame
	return {
		seq = seq,
		input = NetCodec.quantizeInput({
			accel = accel,
			brake = false,
			steer = steer,
			drift = steer > 0.5,
			nitro = false,
			fire = false,
			lookBack = false,
		}),
	}
end

local function remote(id: string, i: number): GreyboxProtocol.RemoteKartState
	local q = Math3D.quatFromAxisAngle({ x = 0.2, y = 1, z = -0.1 }, i * 0.71)
	return {
		id = id,
		kartId = "tux",
		pos = { 400 + i * 3.17, 12.345, -611.9 + i },
		rot = { q.w, q.x, q.y, q.z },
		linVel = { 24.987, -0.5, -13.333 },
		speed = 28.321,
		steer = -0.6182,
		attachmentType = 0,
		plungerFaceTicks = 0,
		isSquashed = false,
		rank = (i % 20) + 1,
		lap = 2,
		trackNodeIdx = 37,
		nextCheckpoint = 4,
		lapStartTick = 70000,
		heldAccel = 1,
	}
end

local function netState(): KartSolver.NetState
	local state = KartSolver.createState(KartTuning.buildProfileForKart("tux", "best"), { x = 1, y = 2, z = 3 }, 0.5)
	return KartSolver.captureNetState(state)
end

local tests: { TestCase } = {
	{
		name = "inputs round-trip exactly and a held throttle packs into 11 bytes",
		fn = function()
			local frames: { NetCodec.Frame } = {}
			for seq = 5000, 5031 do
				table.insert(frames, frame(seq, 0, 1))
			end
			local buf = NetCodec.encodeInputs(123456, frames)
			expect(buffer.len(buf) == 11, "bytes " .. buffer.len(buf))
			local packet = expect(NetCodec.decodeInputs(buf))
			expect(packet.newestSeq == 5031 and #packet.frames == 32)
			expect(packet.clientTimeMs == 123456 % 65536)
			for i, f in packet.frames do
				expect(f.seq == frames[i].seq)
				expect(f.input.accel == frames[i].input.accel and f.input.steer == frames[i].input.steer)
			end
		end,
	},
	{
		name = "analog steering stays small and quantizing twice changes nothing",
		fn = function()
			local frames: { NetCodec.Frame } = {}
			for seq = 1, 32 do
				-- one new steering value per 60 Hz render frame
				table.insert(frames, frame(seq, math.sin(math.ceil(seq / 2)), 1))
			end
			local buf = NetCodec.encodeInputs(0, frames)
			expect(buffer.len(buf) <= 7 + 16 * 4, "bytes " .. buffer.len(buf))
			local packet = expect(NetCodec.decodeInputs(buf))
			for i, f in packet.frames do
				local again = NetCodec.quantizeInput(f.input)
				expect(again.steer == frames[i].input.steer, "server must simulate the predicted value")
				expect(again.accel == frames[i].input.accel)
			end
			expect(NetCodec.quantizeInput(frame(1, 1, 1).input).steer == 1)
			expect(NetCodec.quantizeInput(frame(1, -1, 0.5).input).accel == 0.5)
		end,
	},
	{
		name = "malformed input payloads are rejected",
		fn = function()
			expect(NetCodec.decodeInputs("x") == nil)
			expect(NetCodec.decodeInputs(buffer.create(3)) == nil)
			local buf = NetCodec.encodeInputs(0, { frame(9, 0, 1) })
			buffer.writeu8(buf, 7, 255) -- run longer than MAX_INPUT_FRAMES
			expect(NetCodec.decodeInputs(buf) == nil)
		end,
	},
	{
		name = "smallest-three quaternions keep a 1 stud arm within 0.02 studs",
		fn = function()
			local random = NetSim.rng(11)
			local worst = 0
			for _ = 1, 3000 do
				local q = Math3D.quatNormalize({
					w = random() * 2 - 1,
					x = random() * 2 - 1,
					y = random() * 2 - 1,
					z = random() * 2 - 1,
				})
				local w, x, y, z = NetCodec.unpackQuat(NetCodec.packQuat(q.w, q.x, q.y, q.z))
				for _, arm in { { x = 1, y = 0, z = 0 }, { x = 0, y = 1, z = 0 }, { x = 0, y = 0, z = 1 } } do
					local a = Math3D.quatRotateVec(q, arm)
					local b = Math3D.quatRotateVec({ w = w, x = x, y = y, z = z }, arm)
					worst = math.max(worst, Math3D.len(Math3D.sub(a, b)))
				end
			end
			expect(worst < 0.02, "worst " .. worst)
		end,
	},
	{
		name = "remote karts cost about 43 bytes each and decode within 0.02 studs",
		fn = function()
			local ns = netState()
			local base = buffer.len(GreyboxProtocol.packSnapshot(1, 1, 1, ns, "", nil, 1))
			local remotes: { GreyboxProtocol.RemoteKartState } = {}
			for i = 1, 11 do
				table.insert(remotes, remote("ai_" .. i, i))
			end
			table.insert(remotes, remote("1234567890", 12))
			local buf = GreyboxProtocol.packSnapshot(1, 1, 1, ns, "", remotes, 1)
			local perKart = (buffer.len(buf) - base - 1) / 12
			expect(perKart <= 45, "bytes per remote " .. perKart)
			local packet = expect(GreyboxProtocol.unpackSnapshot(buf, nil))
			local decoded = expect(packet.remoteKarts)
			expect(#decoded == 12)
			for i, rk in decoded do
				local src = remotes[i]
				expect(rk.id == src.id, "id " .. rk.id)
				for axis = 1, 3 do
					expect(math.abs(rk.pos[axis] - src.pos[axis]) < 0.02)
					expect(math.abs((rk.linVel :: { number })[axis] - (src.linVel :: { number })[axis]) < 0.02)
				end
				expect(math.abs(rk.speed - src.speed) < 0.02 and math.abs(rk.steer - src.steer) < 0.001)
				expect(rk.lapStartTick == 70000 and rk.finishTick == -1 and rk.rank == src.rank)
			end
		end,
	},
	{
		name = "net info and ball travel in the snapshot at the kart's tick",
		fn = function()
			local ball = { 3.25, 1.5, -40.75, 12.5, 0, -3.5, 1, 0, 0, 0, 2, -4, 6, 7 }
			local buf = GreyboxProtocol.packSnapshot(900, 77, 2, netState(), "", nil, 5, {
				net = { minDepth = -3, epoch = 4, echoMs = 65000, holdMs = 12 },
				ball = ball,
			})
			local packet = expect(GreyboxProtocol.unpackSnapshot(buf, nil))
			local net = expect(packet.net)
			expect(net.minDepth == -3 and net.epoch == 4 and net.echoMs == 65000 and net.holdMs == 12)
			local got = expect(packet.ball)
			for i, v in ball do
				expect(math.abs(got[i] - v) < 0.02, "ball field " .. i .. " = " .. got[i])
			end
			local plain = expect(
				GreyboxProtocol.unpackSnapshot(GreyboxProtocol.packSnapshot(1, 1, 1, netState(), "", nil, 1), nil)
			)
			expect(plain.ball == nil and plain.net ~= nil and plain.net.echoMs == nil)
		end,
	},
	{
		name = "server input-buffer counters ride the snapshot as two wrapping bytes; packets without them are unchanged",
		fn = function()
			local ball = { 3.25, 1.5, -40.75, 12.5, 0, -3.5, 1, 0, 0, 0, 2, -4, 6, 7 }
			local base = { minDepth = 4, epoch = 1, echoMs = 100, holdMs = 3 }
			local plain = GreyboxProtocol.packSnapshot(900, 77, 2, netState(), "", nil, 5, { net = base, ball = ball })
			local withStats = GreyboxProtocol.packSnapshot(900, 77, 2, netState(), "", nil, 5, {
				net = { minDepth = 4, epoch = 1, echoMs = 100, holdMs = 3, missed = 300, late = 5 },
				ball = ball,
			})
			expect(
				buffer.len(withStats) == buffer.len(plain) + 2,
				"two bytes, got " .. buffer.len(withStats) - buffer.len(plain)
			)
			local got = expect(GreyboxProtocol.unpackSnapshot(withStats, nil))
			expect(got.net.missed == 300 % 256 and got.net.late == 5, "counters " .. tostring(got.net.missed))
			expect(got.net.minDepth == 4 and got.net.echoMs == 100, "net header intact")
			expect(math.abs(got.ball[1] - ball[1]) < 0.02, "ball block still decodes")
			local back = expect(GreyboxProtocol.unpackSnapshot(plain, nil))
			expect(back.net.missed == nil and back.net.late == nil, "no counters without the flag")
			-- a snapshot without a ball (the usual race) carries them too
			local noBall = GreyboxProtocol.packSnapshot(901, 77, 2, netState(), "", nil, 5, {
				net = { minDepth = 4, epoch = 1, echoMs = 100, holdMs = 3, missed = 9, late = 8 },
			})
			local nb = expect(GreyboxProtocol.unpackSnapshot(noBall, nil))
			expect(nb.net.missed == 9 and nb.net.late == 8 and nb.ball == nil, "race snapshot")
		end,
	},
	{
		name = "a full 20-kart snapshot fragments under the packet limit and reassembles",
		fn = function()
			local remotes: { GreyboxProtocol.RemoteKartState } = {}
			for i = 1, 19 do
				table.insert(remotes, remote(tostring(100000 + i), i))
			end
			local payload = GreyboxProtocol.packSnapshot(7, 1, 1, netState(), "", remotes, 1)
			local packets = NetCodec.fragment(payload, 41)
			expect(#packets >= 2)
			for _, p in packets do
				expect(buffer.len(p) <= NetCodec.MAX_PACKET_BYTES, "packet " .. buffer.len(p))
			end
			local r = NetCodec.newReassembler()
			local whole: buffer? = nil
			for i = #packets, 1, -1 do -- reordered delivery
				whole = NetCodec.reassemble(r, packets[i]) or whole
			end
			expect(whole ~= nil and buffer.tostring(whole) == buffer.tostring(payload))
			expect(NetCodec.reassemble(r, packets[1]) == nil, "duplicates of a finished id are ignored")
		end,
	},
	{
		name = "a lost fragment drops only its own snapshot",
		fn = function()
			local r = NetCodec.newReassembler()
			local big = buffer.create(2000)
			buffer.fill(big, 0, 7) -- no zeros, so it is not packed below one fragment
			local first = NetCodec.fragment(big, 1)
			local second = NetCodec.fragment(big, 2)
			expect(NetCodec.reassemble(r, first[1]) == nil) -- first[2] is lost
			local got: buffer? = nil
			for _, p in second do
				got = NetCodec.reassemble(r, p) or got
			end
			expect(got ~= nil and buffer.len(got) == 2000)
			expect(NetCodec.reassemble(r, first[2]) == nil, "stale fragment")
		end,
	},
	{
		name = "zero-packing is lossless, shrinks snapshots and rejects truncated input",
		fn = function()
			local random = NetSim.rng(9)
			for _, len in { 0, 1, 7, 8, 9, 313, 900 } do
				local data = buffer.create(len)
				for i = 0, len - 1 do
					buffer.writeu8(data, i, if random() < 0.4 then 0 else math.floor(random() * 256))
				end
				local back = NetCodec.unpackZeros(NetCodec.packZeros(data))
				expect(back ~= nil and buffer.tostring(back) == buffer.tostring(data), "round trip " .. len)
			end
			local payload = GreyboxProtocol.packSnapshot(7, 1, 1, netState(), "", { remote("ai_1", 1) }, 1)
			local packets = NetCodec.fragment(payload, 3)
			expect(buffer.len(packets[1]) < buffer.len(payload), "smaller on the wire")
			local whole = NetCodec.reassemble(NetCodec.newReassembler(), packets[1])
			expect(whole ~= nil and buffer.tostring(whole) == buffer.tostring(payload), "exact bytes back")
			local packed = NetCodec.packZeros(payload)
			local cut = buffer.create(buffer.len(packed) - 1)
			buffer.copy(cut, 0, packed, 0, buffer.len(cut))
			expect(NetCodec.unpackZeros(cut) == nil, "truncated")
		end,
	},
}

return tests
