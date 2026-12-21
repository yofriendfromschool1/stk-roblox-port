--!strict
-- src/shared/net/NetCodec.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Fixed-layout binary codecs for the unreliable input and snapshot streams: input quantization and
-- run-length packing, smallest-three quaternions, and fragmentation of oversize snapshots.
-- OpenKart netcode (no upstream counterpart; STK uses its own NetworkString protocol).
-- Pure Luau (zero Roblox API).

local KartSolver = require("../sim/KartSolver")

-- Only the fields a player controls travel; skidControl and instantSteer are solver-side.
export type Input = KartSolver.KartInput

-- One 120 Hz client tick of input. reset / grantNitro are one-shot requests carried on that tick.
export type Frame = {
	seq: number,
	input: Input,
	reset: boolean?,
	grantNitro: boolean?,
	-- Artist Debug kart flight (+1 up / -1 down). Carried in the brake / nitro flag bits under FLAG_FLY, so it adds no
	-- remote and no bytes; the server ignores it unless ArtistDebug.serverMayFly (the session is solo).
	flyAxis: number?,
}

export type InputPacket = {
	newestSeq: number,
	clientTimeMs: number,
	frames: { Frame }, -- oldest first, contiguous seqs
}

export type Reassembler = {
	partials: { [number]: { count: number, have: number, parts: { buffer } } },
	newestDone: number,
}

local NetCodec = {}

-- UnreliableRemoteEvent drops payloads near 900 bytes; leave room for the reset notice string.
NetCodec.MAX_PACKET_BYTES = 850
NetCodec.FRAGMENT_HEADER_BYTES = 6
NetCodec.MAX_INPUT_FRAMES = 40
NetCodec.INPUT_HEADER_BYTES = 7
NetCodec.INPUT_RUN_BYTES = 4

local ACCEL_STEPS = 200
local STEER_STEPS = 127

local FLAG_BRAKE = 1
local FLAG_DRIFT = 2
local FLAG_NITRO = 4
local FLAG_FIRE = 8
local FLAG_LOOKBACK = 16
local FLAG_RESET = 32
local FLAG_GRANT_NITRO = 64
-- A flying frame: FLAG_BRAKE means "down" and FLAG_NITRO means "up" instead (the kart's own brake / nitro are cleared).
local FLAG_FLY = 128

local QUAT_RANGE = math.sqrt(0.5)
local QUAT_STEPS = 1023

local function finite(n: number): number
	if n ~= n or n == math.huge or n == -math.huge then
		return 0
	end
	return n
end

local function accelCode(accel: number): number
	return math.round(math.clamp(finite(accel), 0, 1) * ACCEL_STEPS)
end

local function steerCode(steer: number): number
	return math.round(math.clamp(finite(steer), -1, 1) * STEER_STEPS)
end

-- The exact input the server will simulate. The client predicts with this too, so both ends step
-- bit-identical values.
function NetCodec.quantizeInput(input: Input): Input
	return {
		accel = accelCode(input.accel) / ACCEL_STEPS,
		brake = input.brake == true,
		steer = steerCode(input.steer) / STEER_STEPS,
		drift = input.drift == true,
		nitro = input.nitro == true,
		fire = input.fire == true,
		lookBack = input.lookBack == true,
	}
end

local function flagsOf(frame: Frame): number
	local input = frame.input
	local flyAxis = frame.flyAxis
	local flying = flyAxis ~= nil and flyAxis ~= 0 and flyAxis == flyAxis
	local brake = if flying then (flyAxis :: number) < 0 else input.brake
	local nitro = if flying then (flyAxis :: number) > 0 else input.nitro
	return (if brake then FLAG_BRAKE else 0)
		+ (if flying then FLAG_FLY else 0)
		+ (if input.drift then FLAG_DRIFT else 0)
		+ (if nitro then FLAG_NITRO else 0)
		+ (if input.fire then FLAG_FIRE else 0)
		+ (if input.lookBack then FLAG_LOOKBACK else 0)
		+ (if frame.reset then FLAG_RESET else 0)
		+ (if frame.grantNitro then FLAG_GRANT_NITRO else 0)
end

-- frames must be oldest first with contiguous seqs; only the newest MAX_INPUT_FRAMES are sent.
function NetCodec.encodeInputs(clientTimeMs: number, frames: { Frame }): buffer
	local n = #frames
	local first = math.max(1, n - NetCodec.MAX_INPUT_FRAMES + 1)
	local runs: { { len: number, accel: number, steer: number, flags: number } } = {}
	for i = first, n do
		local frame = frames[i]
		local accel = accelCode(frame.input.accel)
		local steer = steerCode(frame.input.steer)
		local flags = flagsOf(frame)
		local last = runs[#runs]
		if last ~= nil and last.accel == accel and last.steer == steer and last.flags == flags then
			last.len += 1
		else
			table.insert(runs, { len = 1, accel = accel, steer = steer, flags = flags })
		end
	end
	local buf = buffer.create(NetCodec.INPUT_HEADER_BYTES + #runs * NetCodec.INPUT_RUN_BYTES)
	buffer.writeu32(buf, 0, if n > 0 then math.max(0, frames[n].seq) else 0)
	buffer.writeu16(buf, 4, math.floor(clientTimeMs) % 65536)
	buffer.writeu8(buf, 6, #runs)
	local off = NetCodec.INPUT_HEADER_BYTES
	for _, run in runs do
		buffer.writeu8(buf, off, run.len)
		buffer.writeu8(buf, off + 1, run.accel)
		buffer.writei8(buf, off + 2, run.steer)
		buffer.writeu8(buf, off + 3, run.flags)
		off += NetCodec.INPUT_RUN_BYTES
	end
	return buf
end

-- Validates everything: the payload comes from an untrusted client.
function NetCodec.decodeInputs(raw: any): InputPacket?
	if type(raw) ~= "buffer" then
		return nil
	end
	local buf = raw :: buffer
	local len = buffer.len(buf)
	if len < NetCodec.INPUT_HEADER_BYTES then
		return nil
	end
	local newestSeq = buffer.readu32(buf, 0)
	local clientTimeMs = buffer.readu16(buf, 4)
	local runCount = buffer.readu8(buf, 6)
	if len ~= NetCodec.INPUT_HEADER_BYTES + runCount * NetCodec.INPUT_RUN_BYTES then
		return nil
	end
	local total = 0
	for i = 0, runCount - 1 do
		total += buffer.readu8(buf, NetCodec.INPUT_HEADER_BYTES + i * NetCodec.INPUT_RUN_BYTES)
	end
	if total < 1 or total > NetCodec.MAX_INPUT_FRAMES or newestSeq < total - 1 then
		return nil
	end
	local frames: { Frame } = table.create(total)
	local seq = newestSeq - total + 1
	local off = NetCodec.INPUT_HEADER_BYTES
	for _ = 1, runCount do
		local runLen = buffer.readu8(buf, off)
		local accel = math.min(buffer.readu8(buf, off + 1), ACCEL_STEPS) / ACCEL_STEPS
		local steer = math.clamp(buffer.readi8(buf, off + 2), -STEER_STEPS, STEER_STEPS) / STEER_STEPS
		local flags = buffer.readu8(buf, off + 3)
		local flying = bit32.btest(flags, FLAG_FLY)
		local flyAxis: number? = nil
		if flying then
			flyAxis = (if bit32.btest(flags, FLAG_NITRO) then 1 else 0)
				- (if bit32.btest(flags, FLAG_BRAKE) then 1 else 0)
		end
		for _ = 1, runLen do
			table.insert(frames, {
				seq = seq,
				input = {
					accel = accel,
					-- brake / nitro bits mean down / up on a flying frame, never the kart's own brake and nitro
					brake = not flying and bit32.btest(flags, FLAG_BRAKE),
					steer = steer,
					drift = bit32.btest(flags, FLAG_DRIFT),
					nitro = not flying and bit32.btest(flags, FLAG_NITRO),
					fire = bit32.btest(flags, FLAG_FIRE),
					lookBack = bit32.btest(flags, FLAG_LOOKBACK),
				},
				reset = bit32.btest(flags, FLAG_RESET),
				grantNitro = bit32.btest(flags, FLAG_GRANT_NITRO),
				flyAxis = flyAxis,
			})
			seq += 1
		end
		off += NetCodec.INPUT_RUN_BYTES
	end
	return { newestSeq = newestSeq, clientTimeMs = clientTimeMs, frames = frames }
end

-- Smallest three: 2 bits for the dropped (largest) component, 10 bits for each of the others.
function NetCodec.packQuat(w: number, x: number, y: number, z: number): number
	local c = { w, x, y, z }
	local len = math.sqrt(w * w + x * x + y * y + z * z)
	if not (len > 1e-9) or len == math.huge then
		c = { 1, 0, 0, 0 }
		len = 1
	end
	local largest = 1
	for i = 2, 4 do
		if math.abs(c[i]) > math.abs(c[largest]) then
			largest = i
		end
	end
	local sign = if c[largest] < 0 then -1 else 1
	local packed = largest - 1
	local shift = 2
	for i = 1, 4 do
		if i ~= largest then
			local unit = math.clamp((c[i] * sign / len + QUAT_RANGE) / (2 * QUAT_RANGE), 0, 1)
			packed += math.round(unit * QUAT_STEPS) * 2 ^ shift
			shift += 10
		end
	end
	return packed
end

function NetCodec.unpackQuat(packed: number): (number, number, number, number)
	local largest = packed % 4 + 1
	local c = { 0, 0, 0, 0 }
	local rest = math.floor(packed / 4)
	local sumSq = 0
	for i = 1, 4 do
		if i ~= largest then
			local v = (rest % 1024) / QUAT_STEPS * 2 * QUAT_RANGE - QUAT_RANGE
			rest = math.floor(rest / 1024)
			c[i] = v
			sumSq += v * v
		end
	end
	c[largest] = math.sqrt(math.max(0, 1 - sumSq))
	return c[1], c[2], c[3], c[4]
end

-- Set in the fragment-count byte when the joined payload is zero-packed.
local PACKED_FLAG = 128

-- Lossless: a u16 length, then for every 8 bytes a mask followed by the bytes that are not zero. Snapshots
-- are full of zero fields (idle timers, small integers in wide slots).
function NetCodec.packZeros(data: buffer): buffer
	local len = buffer.len(data)
	local out = buffer.create(2 + len + math.ceil(len / 8))
	buffer.writeu16(out, 0, len)
	local at = 2
	for from = 0, len - 1, 8 do
		local maskAt = at
		local mask = 0
		at += 1
		for i = 0, math.min(7, len - from - 1) do
			local byte = buffer.readu8(data, from + i)
			if byte ~= 0 then
				mask += bit32.lshift(1, i)
				buffer.writeu8(out, at, byte)
				at += 1
			end
		end
		buffer.writeu8(out, maskAt, mask)
	end
	local trimmed = buffer.create(at)
	buffer.copy(trimmed, 0, out, 0, at)
	return trimmed
end

-- nil when the input is not a whole packed block.
function NetCodec.unpackZeros(data: buffer): buffer?
	local size = buffer.len(data)
	if size < 2 then
		return nil
	end
	local len = buffer.readu16(data, 0)
	local out = buffer.create(len)
	local at = 2
	for from = 0, len - 1, 8 do
		if at >= size then
			return nil
		end
		local mask = buffer.readu8(data, at)
		at += 1
		for i = 0, math.min(7, len - from - 1) do
			if bit32.btest(mask, bit32.lshift(1, i)) then
				if at >= size then
					return nil
				end
				buffer.writeu8(out, from + i, buffer.readu8(data, at))
				at += 1
			end
		end
	end
	return if at == size then out else nil
end

-- Splits a payload so no packet exceeds MAX_PACKET_BYTES, zero-packing it first when that is smaller.
-- id must increase with every payload.
function NetCodec.fragment(source: buffer, id: number): { buffer }
	local payload, flag = source, 0
	if buffer.len(source) <= 65535 then
		local packed = NetCodec.packZeros(source)
		if buffer.len(packed) < buffer.len(source) then
			payload, flag = packed, PACKED_FLAG
		end
	end
	local header = NetCodec.FRAGMENT_HEADER_BYTES
	local chunk = NetCodec.MAX_PACKET_BYTES - header
	local len = buffer.len(payload)
	local count = math.max(1, math.ceil(len / chunk))
	assert(count < PACKED_FLAG, "snapshot too large to fragment")
	local out: { buffer } = table.create(count)
	for idx = 1, count do
		local from = (idx - 1) * chunk
		local size = math.min(chunk, len - from)
		local packet = buffer.create(header + size)
		buffer.writeu32(packet, 0, id % 4294967296)
		buffer.writeu8(packet, 4, idx)
		buffer.writeu8(packet, 5, count + flag)
		buffer.copy(packet, header, payload, from, size)
		out[idx] = packet
	end
	return out
end

function NetCodec.newReassembler(): Reassembler
	return { partials = {}, newestDone = -1 }
end

-- Returns the whole payload once every fragment of an id newer than the last completed one is in.
function NetCodec.reassemble(state: Reassembler, raw: any): buffer?
	if type(raw) ~= "buffer" then
		return nil
	end
	local packet = raw :: buffer
	local header = NetCodec.FRAGMENT_HEADER_BYTES
	if buffer.len(packet) < header then
		return nil
	end
	local id = buffer.readu32(packet, 0)
	local idx = buffer.readu8(packet, 4)
	local countByte = buffer.readu8(packet, 5)
	local packed = countByte >= PACKED_FLAG
	local count = countByte % PACKED_FLAG
	-- A far older id means the sender restarted its counter (server change).
	if id <= state.newestDone and state.newestDone - id < 100000 then
		return nil
	end
	if count < 1 or idx < 1 or idx > count then
		return nil
	end
	local size = buffer.len(packet) - header
	local part = buffer.create(size)
	buffer.copy(part, 0, packet, header, size)

	local partial = state.partials[id]
	if partial == nil or partial.count ~= count then
		partial = { count = count, have = 0, parts = {} }
		state.partials[id] = partial
	end
	if partial.parts[idx] == nil then
		partial.parts[idx] = part
		partial.have += 1
	end
	if partial.have < count then
		return nil
	end

	local total = 0
	for i = 1, count do
		total += buffer.len(partial.parts[i])
	end
	local out = buffer.create(total)
	local off = 0
	for i = 1, count do
		local p = partial.parts[i]
		buffer.copy(out, off, p, 0, buffer.len(p))
		off += buffer.len(p)
	end
	state.newestDone = id
	for other in state.partials do
		if other <= id then
			state.partials[other] = nil
		end
	end
	if packed then
		return NetCodec.unpackZeros(out)
	end
	return out
end

return table.freeze(NetCodec)
