--!strict
-- src/shared/vr/VRPose.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). The seated upper-body pose a VR driver replicates: head rotation,
-- both hands (kart-local, relative to the seat anchor) and how far each hand is closed (grip and trigger, for the
-- driver's finger bones). There is deliberately no pelvis, leg or root
-- field: whatever a client sends, the receiver keeps the hips and legs where the kart animation puts them.
--
-- Wire format (UnreliableRemoteEvent "VrPose", 37 bytes, little endian):
--   u8  flags   bit0 head, bit1 left hand, bit2 right hand, bit3 left on wheel, bit4 right on wheel
--   i16 x3      head yaw, pitch, roll (degrees * 100), kart-local YXZ
--   per hand (left, then right):
--     i16 x3    position x, y, z relative to the seat anchor (studs * 1000)
--     i16 x3    rotation yaw, pitch, roll (degrees * 100), kart-local YXZ
--   i16         steering wheel angle (degrees * 100)
--   u8 x4       left grip, left trigger, right grip, right trigger (0..255)

local VRTuning = require("./VRTuning")

local VRPose = {}

export type Hand = {
	tracked: boolean,
	onWheel: boolean,
	pos: { number }, -- x, y, z
	rot: { number }, -- yaw, pitch, roll degrees
	grip: number, -- 0..1
	trigger: number, -- 0..1
}

export type Pose = {
	headTracked: boolean,
	head: { number }, -- yaw, pitch, roll degrees
	left: Hand,
	right: Hand,
	wheelDeg: number,
}

VRPose.BYTES = 37

local POS_SCALE = 1000
local ANGLE_SCALE = 100
local MAX_I16 = 32767

local function finite(v: number): number
	if v ~= v or v == math.huge or v == -math.huge then
		return 0
	end
	return v
end

local function clampAngle(v: number, limit: number): number
	return math.clamp(finite(v), -limit, limit)
end

-- Wrap to (-180, 180].
local function wrap(v: number): number
	v = finite(v)
	return (v + 180) % 360 - 180
end

function VRPose.newHand(): Hand
	return { tracked = false, onWheel = false, pos = { 0, 0, 0 }, rot = { 0, 0, 0 }, grip = 0, trigger = 0 }
end

function VRPose.new(): Pose
	return { headTracked = false, head = { 0, 0, 0 }, left = VRPose.newHand(), right = VRPose.newHand(), wheelDeg = 0 }
end

local function sanitizeHand(src: Hand): Hand
	local hand = VRPose.newHand()
	hand.tracked = src.tracked == true
	hand.onWheel = src.onWheel == true
	for axis = 1, 3 do
		hand.pos[axis] =
			math.clamp(finite(src.pos[axis] or 0), VRTuning.HAND_BOX_MIN[axis], VRTuning.HAND_BOX_MAX[axis])
		hand.rot[axis] = wrap(src.rot[axis] or 0)
	end
	hand.grip = math.clamp(finite(src.grip or 0), 0, 1)
	hand.trigger = math.clamp(finite(src.trigger or 0), 0, 1)
	return hand
end

-- Clamp every field to what a seated driver can do. The result is a fresh table: the input is never trusted or kept.
function VRPose.sanitize(src: Pose): Pose
	return {
		headTracked = src.headTracked == true,
		head = {
			clampAngle(src.head[1] or 0, VRTuning.HEAD_YAW_LIMIT_DEG),
			clampAngle(src.head[2] or 0, VRTuning.HEAD_PITCH_LIMIT_DEG),
			clampAngle(src.head[3] or 0, VRTuning.HEAD_ROLL_LIMIT_DEG),
		},
		left = sanitizeHand(src.left),
		right = sanitizeHand(src.right),
		wheelDeg = clampAngle(src.wheelDeg, VRTuning.WHEEL_MAX_DEG),
	}
end

local function toI16(value: number, scale: number): number
	return math.clamp(math.floor(finite(value) * scale + 0.5), -MAX_I16, MAX_I16)
end

local function writeHand(buf: buffer, offset: number, hand: Hand): number
	for axis = 1, 3 do
		buffer.writei16(buf, offset, toI16(hand.pos[axis], POS_SCALE))
		offset += 2
	end
	for axis = 1, 3 do
		buffer.writei16(buf, offset, toI16(hand.rot[axis], ANGLE_SCALE))
		offset += 2
	end
	return offset
end

local function readHand(buf: buffer, offset: number, tracked: boolean, onWheel: boolean): (Hand, number)
	local hand = VRPose.newHand()
	hand.tracked = tracked
	hand.onWheel = onWheel
	for axis = 1, 3 do
		hand.pos[axis] = buffer.readi16(buf, offset) / POS_SCALE
		offset += 2
	end
	for axis = 1, 3 do
		hand.rot[axis] = buffer.readi16(buf, offset) / ANGLE_SCALE
		offset += 2
	end
	return hand, offset
end

-- Sanitise, then pack. Always VRPose.BYTES long.
function VRPose.encode(src: Pose): buffer
	local pose = VRPose.sanitize(src)
	local buf = buffer.create(VRPose.BYTES)
	local flags = 0
	if pose.headTracked then
		flags += 1
	end
	if pose.left.tracked then
		flags += 2
	end
	if pose.right.tracked then
		flags += 4
	end
	if pose.left.onWheel then
		flags += 8
	end
	if pose.right.onWheel then
		flags += 16
	end
	buffer.writeu8(buf, 0, flags)
	local offset = 1
	for axis = 1, 3 do
		buffer.writei16(buf, offset, toI16(pose.head[axis], ANGLE_SCALE))
		offset += 2
	end
	offset = writeHand(buf, offset, pose.left)
	offset = writeHand(buf, offset, pose.right)
	buffer.writei16(buf, offset, toI16(pose.wheelDeg, ANGLE_SCALE))
	offset += 2
	for _, hand in { pose.left, pose.right } do
		buffer.writeu8(buf, offset, math.floor(hand.grip * 255 + 0.5))
		buffer.writeu8(buf, offset + 1, math.floor(hand.trigger * 255 + 0.5))
		offset += 2
	end
	return buf
end

-- Unpack and clamp a packet from the network. nil unless it is exactly VRPose.BYTES long.
function VRPose.decode(raw: any): Pose?
	if typeof(raw) ~= "buffer" or buffer.len(raw) ~= VRPose.BYTES then
		return nil
	end
	local buf = raw :: buffer
	local flags = buffer.readu8(buf, 0)
	local pose = VRPose.new()
	pose.headTracked = bit32.band(flags, 1) ~= 0
	local offset = 1
	for axis = 1, 3 do
		pose.head[axis] = buffer.readi16(buf, offset) / ANGLE_SCALE
		offset += 2
	end
	pose.left, offset = readHand(buf, offset, bit32.band(flags, 2) ~= 0, bit32.band(flags, 8) ~= 0)
	pose.right, offset = readHand(buf, offset, bit32.band(flags, 4) ~= 0, bit32.band(flags, 16) ~= 0)
	pose.wheelDeg = buffer.readi16(buf, offset) / ANGLE_SCALE
	offset += 2
	for _, hand in { pose.left, pose.right } do
		hand.grip = buffer.readu8(buf, offset) / 255
		hand.trigger = buffer.readu8(buf, offset + 1) / 255
		offset += 2
	end
	return VRPose.sanitize(pose)
end

-- A remote driver's pose moves towards the newest packet so 25 Hz updates do not judder. `alpha` = 0..1.
function VRPose.blend(from: Pose, to: Pose, alpha: number): Pose
	local t = math.clamp(finite(alpha), 0, 1)
	local function angle(a: number, b: number): number
		return wrap(a + wrap(b - a) * t)
	end
	local function hand(a: Hand, b: Hand): Hand
		local out = VRPose.newHand()
		out.tracked, out.onWheel = b.tracked, b.onWheel
		for i = 1, 3 do
			out.pos[i] = if a.tracked then a.pos[i] + (b.pos[i] - a.pos[i]) * t else b.pos[i]
			out.rot[i] = if a.tracked then angle(a.rot[i], b.rot[i]) else b.rot[i]
		end
		out.grip = a.grip + (b.grip - a.grip) * t
		out.trigger = a.trigger + (b.trigger - a.trigger) * t
		return out
	end
	local out = VRPose.new()
	out.headTracked = to.headTracked
	for i = 1, 3 do
		out.head[i] = if from.headTracked then angle(from.head[i], to.head[i]) else to.head[i]
	end
	out.left, out.right = hand(from.left, to.left), hand(from.right, to.right)
	out.wheelDeg = from.wheelDeg + (to.wheelDeg - from.wheelDeg) * t
	return out
end

-- Server rate limit: should a packet arriving at `now` (seconds) be accepted after one at `lastAt`?
function VRPose.acceptsPacket(lastAt: number?, now: number): boolean
	return lastAt == nil or now - lastAt >= VRTuning.POSE_SERVER_MIN_INTERVAL
end

-- True when two poses differ enough to be worth sending (saves bandwidth while the player sits still).
function VRPose.differs(a: Pose, b: Pose): boolean
	local function far(x: { number }, y: { number }, tol: number): boolean
		for i = 1, #x do
			if math.abs(x[i] - y[i]) > tol then
				return true
			end
		end
		return false
	end
	if a.headTracked ~= b.headTracked or a.left.tracked ~= b.left.tracked or a.right.tracked ~= b.right.tracked then
		return true
	end
	if a.left.onWheel ~= b.left.onWheel or a.right.onWheel ~= b.right.onWheel then
		return true
	end
	return far(a.head, b.head, 0.4)
		or far(a.left.pos, b.left.pos, 0.004)
		or far(a.right.pos, b.right.pos, 0.004)
		or far(a.left.rot, b.left.rot, 0.6)
		or far(a.right.rot, b.right.rot, 0.6)
		or math.abs(a.wheelDeg - b.wheelDeg) > 0.4
		or math.abs(a.left.grip - b.left.grip) > 0.05
		or math.abs(a.right.grip - b.right.grip) > 0.05
		or math.abs(a.left.trigger - b.left.trigger) > 0.05
		or math.abs(a.right.trigger - b.right.trigger) > 0.05
end

return VRPose
