--!strict
-- src/shared/replay/GhostCodec.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/replay/replay_base.hpp:L40-L114, src/replay/replay_recorder.cpp:L115-L312,
-- src/replay/replay_play.cpp:L395-L531 (STK 1.5)
-- Compact 20 Hz binary buffer + pure-Luau Base64 ghost replay codec.

local Math3D = require("../sim/Math3D")

export type GhostMetadata = {
	userId: number,
	displayName: string,
	kartId: string,
	trackId: string,
	laps: number,
	reverse: boolean,
	totalTimeMs: number,
	bestLapMs: number,
	recordedAt: number,
	version: number,
}

export type GhostSample = {
	pos: Math3D.Vec3,
	rot: Math3D.Quat,
	steer: number,
	skidding: boolean,
	nitro: boolean,
	zipper: boolean,
}

export type DecodedGhost = {
	meta: GhostMetadata,
	samples: { GhostSample },
	sampleTimes: { number },
	totalTimeSec: number,
}

local GhostCodec = {}

GhostCodec.VERSION = 1
GhostCodec.MAGIC = "OKGH"
GhostCodec.SAMPLE_HZ = 20
GhostCodec.SAMPLE_STRIDE_TICKS = 6
GhostCodec.SAMPLE_DT = 1.0 / GhostCodec.SAMPLE_HZ
GhostCodec.MAX_SAMPLES = 7200
GhostCodec.MAX_ENCODED_BYTES = 120000
GhostCodec.POS_SCALE = 100.0
GhostCodec.KEYFRAME_INTERVAL = 120
GhostCodec.DELTA_ROT_MAX = 0.12

local HEADER_BYTES = 16
local KEYFRAME_BYTES = 17
local DELTA_BYTES = 6
local REPEAT_ESCAPE_BYTE = 0x80
local INV_SQRT2 = 1.0 / math.sqrt(2.0)

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_ENC: { [number]: string } = {}
local B64_DEC: { [number]: number } = {}
for i = 1, 64 do
	local ch = string.sub(B64_ALPHABET, i, i)
	B64_ENC[i - 1] = ch
	B64_DEC[string.byte(ch)] = i - 1
end

function GhostCodec.base64Encode(buf: buffer, len: number): string
	local n = math.min(len, buffer.len(buf))
	if n == 0 then
		return ""
	end
	local out: { string } = table.create(math.ceil(n / 3) * 4)
	local outIdx = 0
	local i = 0
	while i < n do
		local b0 = buffer.readu8(buf, i)
		local has1 = (i + 1) < n
		local has2 = (i + 2) < n
		local b1 = if has1 then buffer.readu8(buf, i + 1) else 0
		local b2 = if has2 then buffer.readu8(buf, i + 2) else 0
		local triple = bit32.bor(bit32.lshift(b0, 16), bit32.lshift(b1, 8), b2)
		outIdx += 1
		out[outIdx] = B64_ENC[bit32.band(bit32.rshift(triple, 18), 63)]
		outIdx += 1
		out[outIdx] = B64_ENC[bit32.band(bit32.rshift(triple, 12), 63)]
		outIdx += 1
		out[outIdx] = if has1 then B64_ENC[bit32.band(bit32.rshift(triple, 6), 63)] else "="
		outIdx += 1
		out[outIdx] = if has2 then B64_ENC[bit32.band(triple, 63)] else "="
		i += 3
	end
	return table.concat(out)
end

function GhostCodec.base64Decode(str: string): buffer?
	local len = #str
	if len == 0 then
		return buffer.create(0)
	end
	if len % 4 ~= 0 then
		return nil
	end
	local pad = 0
	if string.byte(str, len) == 61 then
		pad += 1
	end
	if string.byte(str, len - 1) == 61 then
		pad += 1
	end
	local outLen = (len // 4) * 3 - pad
	if outLen < 0 then
		return nil
	end
	local buf = buffer.create(outLen)
	local outOff = 0
	for i = 1, len, 4 do
		local c0 = B64_DEC[string.byte(str, i)]
		local c1 = B64_DEC[string.byte(str, i + 1)]
		local b2Raw = string.byte(str, i + 2)
		local b3Raw = string.byte(str, i + 3)
		local c2 = if b2Raw == 61 then 0 else B64_DEC[b2Raw]
		local c3 = if b3Raw == 61 then 0 else B64_DEC[b3Raw]
		if c0 == nil or c1 == nil or c2 == nil or c3 == nil then
			return nil
		end
		local triple = bit32.bor(bit32.lshift(c0, 18), bit32.lshift(c1, 12), bit32.lshift(c2, 6), c3)
		if outOff < outLen then
			buffer.writeu8(buf, outOff, bit32.band(bit32.rshift(triple, 16), 255))
			outOff += 1
		end
		if outOff < outLen and b2Raw ~= 61 then
			buffer.writeu8(buf, outOff, bit32.band(bit32.rshift(triple, 8), 255))
			outOff += 1
		end
		if outOff < outLen and b3Raw ~= 61 then
			buffer.writeu8(buf, outOff, bit32.band(triple, 255))
			outOff += 1
		end
	end
	return buf
end

local function packSmallest3Quat(qIn: Math3D.Quat): (number, Math3D.Quat)
	local q = Math3D.quatNormalize(qIn)
	local comps = { q.w, q.x, q.y, q.z }
	local maxIdx = 1
	local maxAbs = math.abs(comps[1])
	for k = 2, 4 do
		local a = math.abs(comps[k])
		if a > maxAbs then
			maxAbs = a
			maxIdx = k
		end
	end
	if comps[maxIdx] < 0 then
		for k = 1, 4 do
			comps[k] = -comps[k]
		end
	end
	local u: { number } = {}
	for k = 1, 4 do
		if k ~= maxIdx then
			local qVal = math.clamp(math.round(((comps[k] + INV_SQRT2) / (2.0 * INV_SQRT2)) * 1023.0), 0, 1023)
			table.insert(u, qVal)
		end
	end
	local packed = bit32.bor(maxIdx - 1, bit32.lshift(u[1], 2), bit32.lshift(u[2], 12), bit32.lshift(u[3], 22))
	local recon = { 0, 0, 0, 0 }
	local sumSq = 0.0
	local ui = 0
	for k = 1, 4 do
		if k ~= maxIdx then
			ui += 1
			local val = (u[ui] / 1023.0) * (2.0 * INV_SQRT2) - INV_SQRT2
			recon[k] = val
			sumSq += val * val
		end
	end
	recon[maxIdx] = math.sqrt(math.max(0.0, 1.0 - sumSq))
	return packed, { w = recon[1], x = recon[2], y = recon[3], z = recon[4] }
end

local function unpackSmallest3Quat(packed: number): Math3D.Quat
	local maxIdx = bit32.band(packed, 3) + 1
	local u1 = bit32.band(bit32.rshift(packed, 2), 1023)
	local u2 = bit32.band(bit32.rshift(packed, 12), 1023)
	local u3 = bit32.band(bit32.rshift(packed, 22), 1023)
	local vals = {
		(u1 / 1023.0) * (2.0 * INV_SQRT2) - INV_SQRT2,
		(u2 / 1023.0) * (2.0 * INV_SQRT2) - INV_SQRT2,
		(u3 / 1023.0) * (2.0 * INV_SQRT2) - INV_SQRT2,
	}
	local recon = { 0, 0, 0, 0 }
	local sumSq = 0.0
	local vi = 0
	for k = 1, 4 do
		if k ~= maxIdx then
			vi += 1
			recon[k] = vals[vi]
			sumSq += vals[vi] * vals[vi]
		end
	end
	recon[maxIdx] = math.sqrt(math.max(0.0, 1.0 - sumSq))
	return { w = recon[1], x = recon[2], y = recon[3], z = recon[4] }
end

local function packFrameHeaderByte(isKeyframe: boolean, s: GhostSample): (number, number, number)
	local steerQ = math.clamp(math.round(math.clamp(s.steer, -1.0, 1.0) * 7.0), -7, 7)
	local steerNib = bit32.band(steerQ, 0xF)
	local flags = (if isKeyframe then 1 else 0)
		+ (if s.skidding then 2 else 0)
		+ (if s.nitro then 4 else 0)
		+ (if s.zipper then 8 else 0)
	return bit32.bor(flags, bit32.lshift(steerNib, 4)), steerQ, bit32.band(flags, 14)
end

local function unpackFrameHeaderByte(b: number): (boolean, boolean, boolean, boolean, number)
	local isKf = bit32.band(b, 1) ~= 0
	local skidding = bit32.band(b, 2) ~= 0
	local nitro = bit32.band(b, 4) ~= 0
	local zipper = bit32.band(b, 8) ~= 0
	local rawNib = bit32.rshift(b, 4)
	local steerQ = if rawNib >= 8 then rawNib - 16 else rawNib
	return isKf, skidding, nitro, zipper, math.clamp(steerQ / 7.0, -1.0, 1.0)
end

function GhostCodec.sanitizeMetadata(raw: any): GhostMetadata?
	if type(raw) ~= "table" then
		return nil
	end
	if type(raw.userId) ~= "number" or type(raw.trackId) ~= "string" or #raw.trackId == 0 then
		return nil
	end
	local totalTimeMs = tonumber(raw.totalTimeMs)
	if totalTimeMs == nil or totalTimeMs <= 0 then
		return nil
	end
	local lapsRaw = tonumber(raw.laps) or 3
	local bestLapRaw = tonumber(raw.bestLapMs) or totalTimeMs
	local displayName = if type(raw.displayName) == "string" and #raw.displayName > 0
		then string.sub(raw.displayName, 1, 48)
		else ("Player " .. tostring(math.floor(raw.userId)))
	local kartId = if type(raw.kartId) == "string" and #raw.kartId > 0 then string.sub(raw.kartId, 1, 32) else "tux"
	return {
		userId = math.floor(raw.userId),
		displayName = displayName,
		kartId = kartId,
		trackId = string.sub(raw.trackId, 1, 48),
		laps = math.clamp(math.floor(lapsRaw + 0.5), 1, 20),
		reverse = raw.reverse == true,
		totalTimeMs = math.max(1, math.round(totalTimeMs)),
		bestLapMs = math.max(1, math.round(bestLapRaw)),
		recordedAt = math.floor(tonumber(raw.recordedAt) or 0),
		version = math.floor(tonumber(raw.version) or GhostCodec.VERSION),
	}
end

function GhostCodec.encode(meta: GhostMetadata, samples: { GhostSample }): (string?, string?)
	local count = #samples
	if count < 2 or count > GhostCodec.MAX_SAMPLES then
		return nil, string.format("Invalid sample count %d", count)
	end

	-- Worst-case buffer: header + all keyframes. We only base64-encode the used bytes `off`.
	local maxBytes = HEADER_BYTES + count * KEYFRAME_BYTES
	local buf = buffer.create(maxBytes)

	buffer.writestring(buf, 0, GhostCodec.MAGIC)
	buffer.writeu8(buf, 4, GhostCodec.VERSION)
	buffer.writeu8(buf, 5, 0)
	buffer.writeu8(buf, 6, GhostCodec.SAMPLE_HZ)
	buffer.writeu8(buf, 7, 0)
	buffer.writeu32(buf, 8, count)
	buffer.writeu32(buf, 12, math.max(1, math.round(meta.totalTimeMs)))

	local off = HEADER_BYTES
	local accX, accY, accZ = 0, 0, 0
	local prevDx, prevDy, prevDz = 0, 0, 0
	local prevRot: Math3D.Quat = Math3D.quatIdentity()
	local prevSteerQ = 0
	local prevFlagBits = 0

	local i = 1
	while i <= count do
		local s = samples[i]
		local qTarget = Math3D.quatNormalize(s.rot)
		local ix = math.round(s.pos.x * GhostCodec.POS_SCALE)
		local iy = math.round(s.pos.y * GhostCodec.POS_SCALE)
		local iz = math.round(s.pos.z * GhostCodec.POS_SCALE)

		local forceKeyframe = (i == 1) or (((i - 1) % GhostCodec.KEYFRAME_INTERVAL) == 0)

		-- Check RLE repeat run for identical stationary frames
		if not forceKeyframe and prevDx == 0 and prevDy == 0 and prevDz == 0 then
			local _, curSteerQ, curFlagBits = packFrameHeaderByte(false, s)
			local dot =
				math.abs(prevRot.w * qTarget.w + prevRot.x * qTarget.x + prevRot.y * qTarget.y + prevRot.z * qTarget.z)
			if
				ix == accX
				and iy == accY
				and iz == accZ
				and curSteerQ == prevSteerQ
				and curFlagBits == prevFlagBits
				and dot >= 0.999999
			then
				local runLen = 1
				while
					runLen < 255
					and (i + runLen) <= count
					and (((i + runLen - 1) % GhostCodec.KEYFRAME_INTERVAL) ~= 0)
				do
					local ns = samples[i + runLen]
					local nix = math.round(ns.pos.x * GhostCodec.POS_SCALE)
					local niy = math.round(ns.pos.y * GhostCodec.POS_SCALE)
					local niz = math.round(ns.pos.z * GhostCodec.POS_SCALE)
					local _, nSteerQ, nFlagBits = packFrameHeaderByte(false, ns)
					local nq = Math3D.quatNormalize(ns.rot)
					local ndot = math.abs(prevRot.w * nq.w + prevRot.x * nq.x + prevRot.y * nq.y + prevRot.z * nq.z)
					if
						nix == accX
						and niy == accY
						and niz == accZ
						and nSteerQ == prevSteerQ
						and nFlagBits == prevFlagBits
						and ndot >= 0.999999
					then
						runLen += 1
					else
						break
					end
				end
				buffer.writeu8(buf, off, REPEAT_ESCAPE_BYTE)
				buffer.writeu8(buf, off + 1, runLen)
				off += 2
				i += runLen
				continue
			end
		end

		local useKeyframe = forceKeyframe
		local ddx, ddy, ddz = 0, 0, 0
		local qx, qy, qz = 0, 0, 0
		local qRelRecon: Math3D.Quat = Math3D.quatIdentity()

		if not useKeyframe then
			ddx = ix - (accX + prevDx)
			ddy = iy - (accY + prevDy)
			ddz = iz - (accZ + prevDz)
			if ddx < -127 or ddx > 127 or ddy < -127 or ddy > 127 or ddz < -127 or ddz > 127 then
				useKeyframe = true
			else
				local qRel = Math3D.quatMul(Math3D.quatConjugate(prevRot), qTarget)
				if qRel.w < 0 then
					qRel = { w = -qRel.w, x = -qRel.x, y = -qRel.y, z = -qRel.z }
				end
				if
					math.abs(qRel.x) > GhostCodec.DELTA_ROT_MAX
					or math.abs(qRel.y) > GhostCodec.DELTA_ROT_MAX
					or math.abs(qRel.z) > GhostCodec.DELTA_ROT_MAX
				then
					useKeyframe = true
				else
					qx = math.clamp(math.round((qRel.x / GhostCodec.DELTA_ROT_MAX) * 15.0), -15, 15)
					qy = math.clamp(math.round((qRel.y / GhostCodec.DELTA_ROT_MAX) * 31.0), -31, 31)
					qz = math.clamp(math.round((qRel.z / GhostCodec.DELTA_ROT_MAX) * 15.0), -15, 15)
					local rx = (qx / 15.0) * GhostCodec.DELTA_ROT_MAX
					local ry = (qy / 31.0) * GhostCodec.DELTA_ROT_MAX
					local rz = (qz / 15.0) * GhostCodec.DELTA_ROT_MAX
					local rw = math.sqrt(math.max(0.0, 1.0 - rx * rx - ry * ry - rz * rz))
					qRelRecon = { w = rw, x = rx, y = ry, z = rz }
				end
			end
		end

		if useKeyframe then
			local hdrByte, steerQ, flagBits = packFrameHeaderByte(true, s)
			local packedRot, reconRot = packSmallest3Quat(qTarget)
			buffer.writeu8(buf, off, hdrByte)
			buffer.writef32(buf, off + 1, s.pos.x)
			buffer.writef32(buf, off + 5, s.pos.y)
			buffer.writef32(buf, off + 9, s.pos.z)
			buffer.writeu32(buf, off + 13, packedRot)
			off += KEYFRAME_BYTES

			accX, accY, accZ = ix, iy, iz
			prevDx, prevDy, prevDz = 0, 0, 0
			prevRot = reconRot
			prevSteerQ = steerQ
			prevFlagBits = flagBits
		else
			local hdrByte, steerQ, flagBits = packFrameHeaderByte(false, s)
			local packedDeltaRot = bit32.bor(qx + 15, bit32.lshift(qy + 31, 5), bit32.lshift(qz + 15, 11))
			buffer.writeu8(buf, off, hdrByte)
			buffer.writei8(buf, off + 1, ddx)
			buffer.writei8(buf, off + 2, ddy)
			buffer.writei8(buf, off + 3, ddz)
			buffer.writeu16(buf, off + 4, packedDeltaRot)
			off += DELTA_BYTES

			prevDx += ddx
			prevDy += ddy
			prevDz += ddz
			accX += prevDx
			accY += prevDy
			accZ += prevDz
			prevRot = Math3D.quatNormalize(Math3D.quatMul(prevRot, qRelRecon))
			prevSteerQ = steerQ
			prevFlagBits = flagBits
		end
		i += 1
	end

	local encoded = GhostCodec.base64Encode(buf, off)
	if #encoded > GhostCodec.MAX_ENCODED_BYTES then
		return nil, string.format("Encoded ghost exceeds cap (%d > %d)", #encoded, GhostCodec.MAX_ENCODED_BYTES)
	end
	return encoded, nil
end

function GhostCodec.decode(meta: GhostMetadata, encoded: string): (DecodedGhost?, string?)
	if type(encoded) ~= "string" or #encoded == 0 then
		return nil, "Empty ghost payload"
	end
	local buf = GhostCodec.base64Decode(encoded)
	if buf == nil then
		return nil, "Invalid base64 payload"
	end
	local bufLen = buffer.len(buf)
	if bufLen < HEADER_BYTES then
		return nil, "Truncated ghost header"
	end
	local magic = buffer.readstring(buf, 0, 4)
	if magic ~= GhostCodec.MAGIC then
		return nil, "Bad ghost magic"
	end
	local version = buffer.readu8(buf, 4)
	if version ~= GhostCodec.VERSION then
		return nil, string.format("Unsupported ghost version %d", version)
	end
	local sampleHz = buffer.readu8(buf, 6)
	if sampleHz <= 0 then
		return nil, "Invalid sampleHz"
	end
	local sampleCount = buffer.readu32(buf, 8)
	local totalTimeMs = buffer.readu32(buf, 12)
	if sampleCount < 2 or sampleCount > GhostCodec.MAX_SAMPLES then
		return nil, string.format("Invalid sampleCount %d", sampleCount)
	end

	local samples: { GhostSample } = table.create(sampleCount)
	local sampleTimes: { number } = table.create(sampleCount)
	local off = HEADER_BYTES

	local accX, accY, accZ = 0, 0, 0
	local prevDx, prevDy, prevDz = 0, 0, 0
	local prevRot: Math3D.Quat = Math3D.quatIdentity()
	local lastSample: GhostSample? = nil

	local idx = 0
	while idx < sampleCount do
		if off >= bufLen then
			return nil, "Unexpected EOF in ghost payload"
		end
		local hdr = buffer.readu8(buf, off)
		if hdr == REPEAT_ESCAPE_BYTE then
			if off + 2 > bufLen or lastSample == nil then
				return nil, "Invalid repeat frame"
			end
			local repCount = buffer.readu8(buf, off + 1)
			off += 2
			if repCount < 1 or idx + repCount > sampleCount then
				return nil, "Invalid repeat count"
			end
			for _ = 1, repCount do
				idx += 1
				samples[idx] = {
					pos = { x = lastSample.pos.x, y = lastSample.pos.y, z = lastSample.pos.z },
					rot = { w = lastSample.rot.w, x = lastSample.rot.x, y = lastSample.rot.y, z = lastSample.rot.z },
					steer = lastSample.steer,
					skidding = lastSample.skidding,
					nitro = lastSample.nitro,
					zipper = lastSample.zipper,
				}
			end
			continue
		end

		local isKf, skidding, nitro, zipper, steer = unpackFrameHeaderByte(hdr)
		if isKf then
			if off + KEYFRAME_BYTES > bufLen then
				return nil, "Truncated keyframe"
			end
			local px = buffer.readf32(buf, off + 1)
			local py = buffer.readf32(buf, off + 5)
			local pz = buffer.readf32(buf, off + 9)
			local packedRot = buffer.readu32(buf, off + 13)
			off += KEYFRAME_BYTES

			local rot = unpackSmallest3Quat(packedRot)
			accX = math.round(px * GhostCodec.POS_SCALE)
			accY = math.round(py * GhostCodec.POS_SCALE)
			accZ = math.round(pz * GhostCodec.POS_SCALE)
			prevDx, prevDy, prevDz = 0, 0, 0
			prevRot = rot

			idx += 1
			local s: GhostSample = {
				pos = { x = px, y = py, z = pz },
				rot = rot,
				steer = steer,
				skidding = skidding,
				nitro = nitro,
				zipper = zipper,
			}
			samples[idx] = s
			lastSample = s
		else
			if off + DELTA_BYTES > bufLen then
				return nil, "Truncated delta frame"
			end
			local ddx = buffer.readi8(buf, off + 1)
			local ddy = buffer.readi8(buf, off + 2)
			local ddz = buffer.readi8(buf, off + 3)
			local packedDeltaRot = buffer.readu16(buf, off + 4)
			off += DELTA_BYTES

			prevDx += ddx
			prevDy += ddy
			prevDz += ddz
			accX += prevDx
			accY += prevDy
			accZ += prevDz

			local qx = bit32.band(packedDeltaRot, 31) - 15
			local qy = bit32.band(bit32.rshift(packedDeltaRot, 5), 63) - 31
			local qz = bit32.band(bit32.rshift(packedDeltaRot, 11), 31) - 15
			local rx = (qx / 15.0) * GhostCodec.DELTA_ROT_MAX
			local ry = (qy / 31.0) * GhostCodec.DELTA_ROT_MAX
			local rz = (qz / 15.0) * GhostCodec.DELTA_ROT_MAX
			local rw = math.sqrt(math.max(0.0, 1.0 - rx * rx - ry * ry - rz * rz))
			prevRot = Math3D.quatNormalize(Math3D.quatMul(prevRot, { w = rw, x = rx, y = ry, z = rz }))

			idx += 1
			local s: GhostSample = {
				pos = {
					x = accX / GhostCodec.POS_SCALE,
					y = accY / GhostCodec.POS_SCALE,
					z = accZ / GhostCodec.POS_SCALE,
				},
				rot = prevRot,
				steer = steer,
				skidding = skidding,
				nitro = nitro,
				zipper = zipper,
			}
			samples[idx] = s
			lastSample = s
		end
	end

	local totalTimeSec = math.max(totalTimeMs / 1000.0, (sampleCount - 1) / sampleHz)
	for i = 1, sampleCount - 1 do
		sampleTimes[i] = (i - 1) / sampleHz
	end
	sampleTimes[sampleCount] = totalTimeSec

	return {
		meta = meta,
		samples = samples,
		sampleTimes = sampleTimes,
		totalTimeSec = totalTimeSec,
	}, nil
end

return table.freeze(GhostCodec)
