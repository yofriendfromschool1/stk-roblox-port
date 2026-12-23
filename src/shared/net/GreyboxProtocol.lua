--!strict
-- src/shared/net/GreyboxProtocol.lua
-- SPDX-License-Identifier: GPL-3.0-or-later

local Flyable = require("../sim/Flyable")
local RubberBallPath = require("../sim/RubberBallPath")
local ItemEffectState = require("../sim/ItemEffectState")
local ItemTuning = require("../ItemTuning")
local ItemWorld = require("../items/ItemWorld")
local KartSolver = require("../sim/KartSolver")
local NetCodec = require("./NetCodec")
local KartTuning = require("../KartTuning")
local MaxSpeed = require("../kart/MaxSpeed")
local RaceState = require("../sim/RaceState")
local Skidding = require("../kart/Skidding")
local Slipstream = require("../sim/Slipstream")

export type RemoteKartState = {
	id: string,
	kartId: string?,
	pos: { number },
	rot: { number },
	linVel: { number }?,
	speed: number,
	steer: number,
	attachmentType: number,
	attachmentTicksLeft: number?,
	swatterPhase: number?,
	swatterAnimTicks: number?,
	swatterBombMode: boolean?,
	swatterHasTarget: boolean?,
	swatterTargetYawRad: number?,
	plungerFaceTicks: number,
	timedImpulseTicks: number?,
	isSquashed: boolean,
	isExploding: boolean?,
	-- Kart is flying through a cannon (kinematic like a rescue; pose comes from the snapshot).
	isCannon: boolean?,
	-- Floor bubblegum stuck to the tyres (forces pink / Nolok green skid marks, kart.cpp:L3375-L3386).
	bubblegumStuck: boolean?,
	bubblegumNolok: boolean?,
	skidState: Skidding.SkidStateName?,
	skidTier: number?,
	nitroActive: boolean?,
	rank: number,
	lap: number?,
	nextCheckpoint: number?,
	raceFinished: boolean?,
	finishTick: number?,
	bestLapTicks: number?,
	lapStartTick: number?,
	rescueTicks: number?,
	explosionTicks: number?,
	invulnerableTicks: number?,
	heldPowerup: number?,
	heldPowerupCount: number?,
	trackNodeIdx: number?,
	slipstreamTime: number?,
	slipstreamBonusTime: number?,
	skinVariantIdx: number?,
	-- Throttle the server applied on this tick, so nearby remotes can be predicted (RemoteKartPrediction).
	-- Quantized to coast / half / full throttle or brake in the two spare bits of the rank byte.
	heldAccel: number?,
	heldBrake: boolean?,
	-- Motion-only record: pose, velocity, flags and rank. The receiver keeps the rest from the last full one
	-- (SnapshotThrottle sends it, RemoteRoster merges it).
	lean: boolean?,
}

export type ClientInputPacket = {
	seq: number,
	accel: number,
	brake: boolean,
	steer: number,
	drift: boolean,
	nitro: boolean,
	fire: boolean?,
	lookBack: boolean?,
	reset: boolean,
	debugGrantNitro: boolean,
}

export type TelemetryPacket = {
	tick: number,
	lastInputSeq: number,
	resetSeq: number,
	serverTime: number?,
	resetNotice: string,
	netState: KartSolver.NetState,
	remoteKarts: { RemoteKartState }?,
	-- Input jitter buffer report for the client's lead controller and round-trip estimate
	net: SnapshotNetInfo?,
	-- Soccer ball / puck at the same tick as netState (SoccerBall.capture layout, 14 numbers)
	ball: { number }?,
	-- Spectator packet (docs/decisions.md section 35): netState is an all-zero block, only remoteKarts, the ball,
	-- item world and flyables carry data.
	spectator: boolean?,
}

export type SnapshotNetInfo = {
	minDepth: number,
	epoch: number,
	echoMs: number?,
	holdMs: number,
	-- Cumulative server input-buffer counters (ticks held on the last input, inputs that arrived after their tick),
	-- sent as two wrapping bytes; nil when the packet does not carry them.
	missed: number?,
	late: number?,
}

export type SnapshotExtra = {
	net: SnapshotNetInfo?,
	ball: { number }?,
	spectator: boolean?,
}

local SKID_CONTROLS: { Skidding.SkidControl } = { "NONE", "NO_DIRECTION", "LEFT", "RIGHT" }
local SKID_CONTROL_TO_ID: { [Skidding.SkidControl]: number } = {}
for idx, name in SKID_CONTROLS do
	SKID_CONTROL_TO_ID[name :: Skidding.SkidControl] = idx
end

local SKID_STATES: { Skidding.SkidStateName } = {
	"SKID_NONE",
	"SKID_ACCUMULATE_LEFT",
	"SKID_ACCUMULATE_RIGHT",
	"SKID_SHOW_GFX_LEFT",
	"SKID_SHOW_GFX_RIGHT",
	"SKID_BREAK",
}
local SKID_STATE_TO_ID: { [Skidding.SkidStateName]: number } = {}
for idx, name in SKID_STATES do
	SKID_STATE_TO_ID[name :: Skidding.SkidStateName] = idx
end

local INC_CATS: { MaxSpeed.SpeedIncreaseCategory } = {
	"ZIPPER",
	"SLIPSTREAM",
	"NITRO",
	"RUBBER",
	"SKIDDING",
	"RED_SKIDDING",
}
local INC_CAT_TO_ID: { [MaxSpeed.SpeedIncreaseCategory]: number } = {}
for idx, name in INC_CATS do
	INC_CAT_TO_ID[name :: MaxSpeed.SpeedIncreaseCategory] = idx
end

local ITEM_TYPES: { ItemWorld.ItemType } = { "small-nitro", "big-nitro", "item", "banana", "bubblegum" }
local ITEM_TYPE_TO_ID: { [ItemWorld.ItemType]: number } = {}
for idx, name in ITEM_TYPES do
	ITEM_TYPE_TO_ID[name :: ItemWorld.ItemType] = idx
end

local FLYABLE_KINDS: { Flyable.FlyableKind } = { "bowling", "cake", "plunger", "rubber_ball" }
local FLYABLE_KIND_TO_ID: { [Flyable.FlyableKind]: number } = {}
for idx, name in FLYABLE_KINDS do
	FLYABLE_KIND_TO_ID[name :: Flyable.FlyableKind] = idx
end

local KART_ID_TO_IDX: { [string]: number } = {}
for idx, kid in ipairs(KartTuning.KART_ORDER) do
	KART_ID_TO_IDX[kid] = idx
end

-- 18 B tick header + 7 B net info + 288 B fixed local kart state
local CORE_HEADER_BYTES = 313
local BALL_BYTES = 36
local NO_ECHO = 65535
local EXT_BALL = 1
local EXT_SPECTATOR = 2
local EXT_INPUT_STATS = 4 -- two bytes after the ball block: missed % 256, late % 256
local VELOCITY_SCALE = 100 -- 0.01 m/s steps
local STEER_SCALE = 10000
local BALL_SPIN_SCALE = 200 -- 0.005 rad/s steps
local ITEM_EFFECT_BASE_BYTES = 12
local ITEM_EFFECT_EXPLOSION_BYTES = 88
local ITEM_EFFECT_RESCUE_BYTES = 116
-- origin pos f64x3 + origin rot f64x4, cannon id u8, skidRot/fraction/width f32, running rot f32x4
local ITEM_EFFECT_CANNON_BYTES = 85
local ITEM_EFFECT_PULL_BYTES = 16
local SWATTER_STATE_BYTES = 11
local REMOTE_SWATTER_BYTES = 5
local INCREASE_ENTRY_BYTES = 17
local COOLDOWN_ENTRY_BYTES = 6
-- +2: terrain normal x/z as i8 (y rebuilt >= 0), so dropped gum/banana lie flush on banked road
local DYNAMIC_ITEM_ENTRY_BYTES = 30
local FLYABLE_BASE_BYTES = 84
local FLYABLE_CUSTOM_PHYS_BYTES = 12
local FLYABLE_TARGET_BYTES = 8
local FLYABLE_RUBBER_BYTES = 53 -- timers and height (16), then the flight curve (RubberBallPath.State)
local FLYABLE_PLUNGER_BYTES = 23
-- Remote karts are presentation and near-field prediction only, so their pose is quantized.
local REMOTE_KART_FIXED_BYTES = 38
-- A motion-only record stops after the rank byte; the top bit of the id-kind byte marks it.
local REMOTE_KART_LEAN_BYTES = 25
local REMOTE_LEAN_FLAG = 128
local REMOTE_HAS_PLUNGER = 1
local REMOTE_HAS_IMPULSE = 2
local REMOTE_HAS_SLIPSTREAM = 4
local REMOTE_HAS_ATTACH_TICKS = 8
local REMOTE_HAS_FINISH = 16
local REMOTE_HAS_BEST_LAP = 32
local REMOTE_HAS_RESCUE = 64
local REMOTE_HAS_HIT_TIMERS = 128
local SLIPSTREAM_BYTES = 65

local function defaultFlyablePhys(kind: Flyable.FlyableKind): (number, number, number)
	if kind == "bowling" then
		return ItemTuning.bowling.RADIUS, ItemTuning.bowling.GRAVITY, ItemTuning.bowling.RESTITUTION
	elseif kind == "cake" then
		return ItemTuning.cake.RADIUS, ItemTuning.cake.GRAVITY, ItemTuning.cake.RESTITUTION
	elseif kind == "plunger" then
		return ItemTuning.plunger.RADIUS, 0.0, 0.5
	else
		return ItemTuning.rubberBall.RADIUS, 0.0, 0.0
	end
end

local function hasCustomFlyablePhys(e: Flyable.NetFlyableEntry): boolean
	local defR, defG, defE = defaultFlyablePhys(e.kind)
	return math.abs(e.radius - defR) > 1e-6
		or math.abs(e.gravity - defG) > 1e-6
		or math.abs(e.restitution - defE) > 1e-6
end

local function hasRubberBallFields(e: Flyable.NetFlyableEntry): boolean
	return e.kind == "rubber_ball" or e.deleteTicks ~= -1 or e.drivelineIdx ~= 1 or e.bouncePhaseSec ~= 0.0
end

local function hasPlungerBandFields(e: Flyable.NetFlyableEntry): boolean
	return e.keepAliveTicks >= 0 or e.bandState ~= 0
end

local function computeItemEffectBytes(eff: ItemEffectState.NetEffectState): number
	local size = ITEM_EFFECT_BASE_BYTES
	if eff.effectType == ItemEffectState.EFFECT_EXPLOSION then
		size += ITEM_EFFECT_EXPLOSION_BYTES
	elseif eff.effectType == ItemEffectState.EFFECT_RESCUE then
		size += ITEM_EFFECT_RESCUE_BYTES
	elseif eff.effectType == ItemEffectState.EFFECT_CANNON then
		size += ITEM_EFFECT_CANNON_BYTES
	end
	if eff.slowdownFraction ~= 1.0 or eff.externalPullTicks > 0 then
		size += ITEM_EFFECT_PULL_BYTES
	end
	return size
end

local function computeFlyableEntryBytes(e: Flyable.NetFlyableEntry): number
	local size = FLYABLE_BASE_BYTES
	if hasCustomFlyablePhys(e) then
		size += FLYABLE_CUSTOM_PHYS_BYTES
	end
	if e.targetKartId ~= 0 then
		size += FLYABLE_TARGET_BYTES
	end
	if hasRubberBallFields(e) then
		size += FLYABLE_RUBBER_BYTES
	end
	if hasPlungerBandFields(e) then
		size += FLYABLE_PLUNGER_BYTES
	end
	return size
end

local GreyboxProtocol = {}

GreyboxProtocol.REMOTES_FOLDER = "OpenKartRemotes"
GreyboxProtocol.INPUT_REMOTE = "KartInputU" -- UnreliableRemoteEvent, NetCodec buffer
GreyboxProtocol.TELEMETRY_REMOTE = "KartTelemetry"
GreyboxProtocol.CLIENT_ASSETS_LOADED_REMOTE = "ClientAssetsLoaded"
GreyboxProtocol.HORN_REMOTE = "KartHorn"
-- VR drivers' seated upper-body pose, ~25 Hz, unreliable (client -> server -> other clients; docs/decisions.md).
GreyboxProtocol.VR_POSE_REMOTE = "VrPose"
GreyboxProtocol.ARENA_NAME = "GreyboxArena"
GreyboxProtocol.LOCAL_KARTS_FOLDER = "LocalGreyboxKarts"
GreyboxProtocol.PLANE_NAME = "GreyboxPlane"
GreyboxProtocol.SNAPSHOT_RATE_HZ = 30
GreyboxProtocol.SPAWN_HEIGHT_METERS = 0.35
GreyboxProtocol.VOID_RESET_Y_METERS = -20.0

function GreyboxProtocol.resolveNumericKartId(stringId: string, fallbackIdx: number?): number
	if stringId == "Dummy_1" or stringId == "dummy" then
		return -1001
	elseif stringId == "local_p2" then
		return -2
	end
	local aiStr = string.match(stringId, "^ai_(%d+)$")
	if aiStr ~= nil then
		local aiNum = tonumber(aiStr)
		if aiNum ~= nil then
			return -100 - aiNum
		end
	end
	local num = tonumber(stringId)
	if num ~= nil then
		return num
	end
	return -(1000 + (fallbackIdx or 0))
end

local function clampU8(n: number): number
	return math.clamp(math.round(n), 0, 255)
end

local function clampI8(n: number): number
	return math.clamp(math.round(n), -128, 127)
end

local function clampU16(n: number): number
	return math.clamp(math.round(n), 0, 65535)
end

local function clampU32(n: number): number
	return math.clamp(math.round(n), 0, 4294967295)
end

local function clampI16(n: number): number
	return math.clamp(math.round(n), -32768, 32767)
end

local function clampI32(n: number): number
	return math.clamp(math.round(n), -2147483648, 2147483647)
end

-- Rank uses the low 6 bits of its byte; the top 2 bits carry the held throttle code.
local RANK_MASK = 63
local HELD_SHIFT = 6
local HELD_COAST = 0
local HELD_BRAKE = 1
local HELD_HALF_THROTTLE = 2
local HELD_FULL_THROTTLE = 3
local FULL_THROTTLE_MIN = 0.75

local function encodeHeldThrottle(accel: number, brake: boolean): number
	if accel >= FULL_THROTTLE_MIN then
		return HELD_FULL_THROTTLE
	elseif accel > 0.0 then
		return HELD_HALF_THROTTLE
	elseif brake then
		return HELD_BRAKE
	end
	return HELD_COAST
end

local function isItemEffectActive(eff: ItemEffectState.NetEffectState?): boolean
	if eff == nil then
		return false
	end
	return eff.effectType ~= 0
		or eff.ticksRemaining > 0
		or eff.invulnerableTicks > 0
		or eff.plungerFaceTicks > 0
		or eff.externalPullTicks > 0
		or eff.parachuteDragActive
end

local function isSlipstreamStateActive(ss: Slipstream.NetSlipstreamState?): boolean
	if ss == nil then
		return false
	end
	return ss.mode == "COLLECT"
		or ss.inZone
		or ss.chargeTicks > 0
		or ss.slipstreamTime > 0.0
		or ss.bonusTime > 0.0
		or ss.bonusActive
		or ss.currentTargetId ~= nil
		or ss.previousTargetId ~= nil
		or ss.speedIncreaseTick >= 0
		or ss.inInnerQuad
		or ss.inOuterQuad
end

-- Kart ids travel as a tag plus a number: "ai_N" and numeric user ids cover every real kart.
local function encodeRemoteId(id: string): (number, number)
	local aiNum = tonumber(string.match(id, "^ai_(%d+)$"))
	if aiNum ~= nil and aiNum <= 255 and id == "ai_" .. tostring(aiNum) then
		return 0, aiNum
	end
	local num = tonumber(id)
	if num ~= nil and string.format("%.0f", num) == id then
		return 1, num
	end
	return 2, 0
end

local function remoteIdBytes(id: string): number
	local kind = encodeRemoteId(id)
	if kind == 0 then
		return 2
	elseif kind == 1 then
		return 9
	end
	return 2 + math.min(#id, 255)
end

-- Remote positions travel as 24-bit millimetres: 1 mm steps over +-8 km.
local MM24_BIAS = 8388608

local function writeMm24(buf: buffer, off: number, metres: number)
	local v = math.clamp(math.round(metres * 1000) + MM24_BIAS, 0, 2 * MM24_BIAS - 1)
	buffer.writeu16(buf, off, v % 65536)
	buffer.writeu8(buf, off + 2, v // 65536)
end

local function readMm24(buf: buffer, off: number): number
	return (buffer.readu16(buf, off) + buffer.readu8(buf, off + 2) * 65536 - MM24_BIAS) / 1000
end

local function remotePresence(rk: RemoteKartState): (number, number)
	local flags, size = 0, 0
	if rk.plungerFaceTicks ~= 0 then
		flags += REMOTE_HAS_PLUNGER
		size += 2
	end
	if (rk.timedImpulseTicks or 0) ~= 0 then
		flags += REMOTE_HAS_IMPULSE
		size += 2
	end
	if (rk.slipstreamTime or 0) > 0 or (rk.slipstreamBonusTime or 0) > 0 then
		flags += REMOTE_HAS_SLIPSTREAM
		size += 2
	end
	if (rk.attachmentTicksLeft or 0) ~= 0 then
		flags += REMOTE_HAS_ATTACH_TICKS
		size += 2
	end
	if (rk.finishTick or -1) ~= -1 then
		flags += REMOTE_HAS_FINISH
		size += 4
	end
	if (rk.bestLapTicks or -1) ~= -1 then
		flags += REMOTE_HAS_BEST_LAP
		size += 4
	end
	if (rk.rescueTicks or 0) > 0 then
		flags += REMOTE_HAS_RESCUE
		size += 2
	end
	if (rk.explosionTicks or 0) > 0 or (rk.invulnerableTicks or 0) > 0 then
		flags += REMOTE_HAS_HIT_TIMERS
		size += 4
	end
	return flags, size
end

local function remoteKartBytes(rk: RemoteKartState): number
	if rk.lean then
		return remoteIdBytes(rk.id) + REMOTE_KART_LEAN_BYTES
	end
	local _, optional = remotePresence(rk)
	local swatter = if rk.attachmentType == ItemTuning.ATTACHMENT_SWATTER then REMOTE_SWATTER_BYTES else 0
	return remoteIdBytes(rk.id) + REMOTE_KART_FIXED_BYTES + optional + swatter
end

local function writeRemoteKart(buf: buffer, off: number, rk: RemoteKartState): number
	local kind, num = encodeRemoteId(rk.id)
	buffer.writeu8(buf, off, kind + (if rk.lean then REMOTE_LEAN_FLAG else 0))
	if kind == 0 then
		buffer.writeu8(buf, off + 1, num)
		off += 2
	elseif kind == 1 then
		buffer.writef64(buf, off + 1, num)
		off += 9
	else
		local rid = string.sub(rk.id, 1, 255)
		buffer.writeu8(buf, off + 1, #rid)
		buffer.writestring(buf, off + 2, rid)
		off += 2 + #rid
	end

	for axis = 1, 3 do
		writeMm24(buf, off + (axis - 1) * 3, rk.pos[axis])
	end
	buffer.writeu32(buf, off + 9, NetCodec.packQuat(rk.rot[1], rk.rot[2], rk.rot[3], rk.rot[4]))
	local rv = rk.linVel
	for axis = 1, 3 do
		buffer.writei16(buf, off + 11 + axis * 2, clampI16((if rv then (rv[axis] or 0) else 0) * VELOCITY_SCALE))
	end
	buffer.writei16(buf, off + 19, clampI16(rk.speed * VELOCITY_SCALE))
	buffer.writei16(buf, off + 21, clampI16(rk.steer * STEER_SCALE))

	local skidTierBits = bit32.lshift(math.clamp(rk.skidTier or 0, 0, 3), 3)
	local skidStateKey: Skidding.SkidStateName = rk.skidState or "SKID_NONE"
	local skidStateId = SKID_STATE_TO_ID[skidStateKey] or 1
	local rkFlags = (if rk.isSquashed then 1 else 0)
		+ (if rk.raceFinished then 2 else 0)
		+ (if rk.nitroActive then 4 else 0)
		+ skidTierBits
		+ bit32.lshift(skidStateId, 5)
	buffer.writeu8(buf, off + 23, rkFlags)
	local heldCode = encodeHeldThrottle(rk.heldAccel or 0.0, rk.heldBrake == true)
	local rankBits = math.clamp(math.round(rk.rank), 0, RANK_MASK)
	buffer.writeu8(buf, off + 24, rankBits + bit32.lshift(heldCode, HELD_SHIFT))
	if rk.lean then
		return off + REMOTE_KART_LEAN_BYTES
	end
	buffer.writei8(buf, off + 25, clampI8(rk.lap or -1))
	buffer.writeu16(buf, off + 26, clampU16(rk.trackNodeIdx or 1))
	buffer.writeu8(buf, off + 28, clampU8(rk.nextCheckpoint or 0))
	local kartIdxByte = bit32.band(KART_ID_TO_IDX[rk.kartId or "tux"] or 16, 31)
	local varBits = bit32.lshift(math.clamp((rk.skinVariantIdx or 1) - 1, 0, 7), 5)
	buffer.writeu8(buf, off + 29, kartIdxByte + varBits)
	-- Bits 0-3 held powerup (ids <= 10), bit 4 in a cannon, bit 5 gum from Nolok, bit 6 gum stuck,
	-- bit 7 exploding.
	local hpByte = bit32.band(clampU8(rk.heldPowerup or 0), 15)
		+ (if rk.isCannon then 16 else 0)
		+ (if rk.bubblegumNolok then 32 else 0)
		+ (if rk.bubblegumStuck then 64 else 0)
		+ (if rk.isExploding then 128 else 0)
	buffer.writeu8(buf, off + 30, hpByte)
	buffer.writeu8(buf, off + 31, clampU8(rk.heldPowerupCount or 0))
	buffer.writei32(buf, off + 32, clampI32(rk.lapStartTick or 240))
	buffer.writeu8(buf, off + 36, clampU8(rk.attachmentType))
	local presence = remotePresence(rk)
	buffer.writeu8(buf, off + 37, presence)
	off += REMOTE_KART_FIXED_BYTES

	if bit32.btest(presence, REMOTE_HAS_PLUNGER) then
		buffer.writei16(buf, off, clampI16(rk.plungerFaceTicks))
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_IMPULSE) then
		buffer.writei16(buf, off, clampI16(rk.timedImpulseTicks or 0))
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_SLIPSTREAM) then
		buffer.writeu8(buf, off, clampU8(math.max(0, rk.slipstreamTime or 0) * (255 / 8.0)))
		buffer.writeu8(buf, off + 1, clampU8(math.max(0, rk.slipstreamBonusTime or 0) * (255 / 8.0)))
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_ATTACH_TICKS) then
		buffer.writei16(buf, off, clampI16(rk.attachmentTicksLeft or 0))
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_FINISH) then
		buffer.writei32(buf, off, clampI32(rk.finishTick or -1))
		off += 4
	end
	if bit32.btest(presence, REMOTE_HAS_BEST_LAP) then
		buffer.writei32(buf, off, clampI32(rk.bestLapTicks or -1))
		off += 4
	end
	if bit32.btest(presence, REMOTE_HAS_RESCUE) then
		buffer.writeu16(buf, off, clampU16(rk.rescueTicks or 0))
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_HIT_TIMERS) then
		buffer.writeu16(buf, off, clampU16(rk.explosionTicks or 0))
		buffer.writeu16(buf, off + 2, clampU16(rk.invulnerableTicks or 0))
		off += 4
	end

	if rk.attachmentType == ItemTuning.ATTACHMENT_SWATTER then
		-- Bit 3 says a target exists, so a bearing of exactly 0 is not mistaken for "no target".
		local rSwFlags = bit32.band(rk.swatterPhase or 0, 3)
			+ (if rk.swatterBombMode then 4 else 0)
			+ (if rk.swatterHasTarget then 8 else 0)
		buffer.writeu8(buf, off, rSwFlags)
		buffer.writei16(buf, off + 1, clampI16(rk.swatterAnimTicks or 0))
		local clampedYaw = math.clamp(rk.swatterTargetYawRad or 0.0, -math.pi, math.pi)
		buffer.writei16(buf, off + 3, clampI16(clampedYaw * 10000.0))
		off += REMOTE_SWATTER_BYTES
	end
	return off
end

local function readRemoteKart(buf: buffer, off: number, bufLen: number): (RemoteKartState?, number)
	if off + 2 > bufLen then
		return nil, off
	end
	local kind = buffer.readu8(buf, off)
	local lean = kind >= REMOTE_LEAN_FLAG
	if lean then
		kind -= REMOTE_LEAN_FLAG
	end
	local id: string
	if kind == 0 then
		id = "ai_" .. tostring(buffer.readu8(buf, off + 1))
		off += 2
	elseif kind == 1 then
		if off + 9 > bufLen then
			return nil, off
		end
		id = string.format("%.0f", buffer.readf64(buf, off + 1))
		off += 9
	else
		local idLen = buffer.readu8(buf, off + 1)
		if off + 2 + idLen > bufLen then
			return nil, off
		end
		id = buffer.readstring(buf, off + 2, idLen)
		off += 2 + idLen
	end
	if off + (if lean then REMOTE_KART_LEAN_BYTES else REMOTE_KART_FIXED_BYTES) > bufLen then
		return nil, off
	end
	local rkFlags = buffer.readu8(buf, off + 23)
	local rankByte = buffer.readu8(buf, off + 24)
	local heldCode = bit32.rshift(rankByte, HELD_SHIFT)
	local kartByte = if lean then 0 else buffer.readu8(buf, off + 29)
	local hpByte = if lean then 0 else buffer.readu8(buf, off + 30)
	local presence = if lean then 0 else buffer.readu8(buf, off + 37)
	local qw, qx, qy, qz = NetCodec.unpackQuat(buffer.readu32(buf, off + 9))
	local rk: RemoteKartState = {
		id = id,
		pos = { readMm24(buf, off), readMm24(buf, off + 3), readMm24(buf, off + 6) },
		rot = { qw, qx, qy, qz },
		linVel = {
			buffer.readi16(buf, off + 13) / VELOCITY_SCALE,
			buffer.readi16(buf, off + 15) / VELOCITY_SCALE,
			buffer.readi16(buf, off + 17) / VELOCITY_SCALE,
		},
		speed = buffer.readi16(buf, off + 19) / VELOCITY_SCALE,
		steer = buffer.readi16(buf, off + 21) / STEER_SCALE,
		attachmentType = if lean then 0 else buffer.readu8(buf, off + 36),
		attachmentTicksLeft = 0,
		plungerFaceTicks = 0,
		timedImpulseTicks = 0,
		isSquashed = bit32.btest(rkFlags, 1),
		raceFinished = bit32.btest(rkFlags, 2),
		nitroActive = bit32.btest(rkFlags, 4),
		skidTier = bit32.band(bit32.rshift(rkFlags, 3), 3),
		skidState = SKID_STATES[bit32.band(bit32.rshift(rkFlags, 5), 7)] or "SKID_NONE",
		rank = bit32.band(rankByte, RANK_MASK),
		heldAccel = if heldCode == HELD_FULL_THROTTLE then 1.0 elseif heldCode == HELD_HALF_THROTTLE then 0.5 else 0.0,
		heldBrake = heldCode == HELD_BRAKE,
		lap = if lean then -1 else buffer.readi8(buf, off + 25),
		trackNodeIdx = if lean then 1 else buffer.readu16(buf, off + 26),
		nextCheckpoint = if lean then 0 else buffer.readu8(buf, off + 28),
		kartId = KartTuning.KART_ORDER[bit32.band(kartByte, 31)] or "tux",
		skinVariantIdx = math.clamp(bit32.rshift(kartByte, 5) + 1, 1, 6),
		heldPowerup = bit32.band(hpByte, 15),
		isCannon = bit32.btest(hpByte, 16),
		bubblegumNolok = bit32.btest(hpByte, 32),
		bubblegumStuck = bit32.btest(hpByte, 64),
		isExploding = bit32.btest(hpByte, 128),
		heldPowerupCount = if lean then 0 else buffer.readu8(buf, off + 31),
		lapStartTick = if lean then 240 else buffer.readi32(buf, off + 32),
		finishTick = -1,
		bestLapTicks = -1,
		rescueTicks = 0,
		explosionTicks = 0,
		invulnerableTicks = 0,
		slipstreamTime = 0,
		slipstreamBonusTime = 0,
		lean = lean,
	}
	if lean then
		return rk, off + REMOTE_KART_LEAN_BYTES
	end
	off += REMOTE_KART_FIXED_BYTES

	local optional = (if bit32.btest(presence, REMOTE_HAS_PLUNGER) then 2 else 0)
		+ (if bit32.btest(presence, REMOTE_HAS_IMPULSE) then 2 else 0)
		+ (if bit32.btest(presence, REMOTE_HAS_SLIPSTREAM) then 2 else 0)
		+ (if bit32.btest(presence, REMOTE_HAS_ATTACH_TICKS) then 2 else 0)
		+ (if bit32.btest(presence, REMOTE_HAS_FINISH) then 4 else 0)
		+ (if bit32.btest(presence, REMOTE_HAS_BEST_LAP) then 4 else 0)
		+ (if bit32.btest(presence, REMOTE_HAS_RESCUE) then 2 else 0)
		+ (if bit32.btest(presence, REMOTE_HAS_HIT_TIMERS) then 4 else 0)
	local swatter = rk.attachmentType == ItemTuning.ATTACHMENT_SWATTER
	if off + optional + (if swatter then REMOTE_SWATTER_BYTES else 0) > bufLen then
		return nil, off
	end
	if bit32.btest(presence, REMOTE_HAS_PLUNGER) then
		rk.plungerFaceTicks = buffer.readi16(buf, off)
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_IMPULSE) then
		rk.timedImpulseTicks = buffer.readi16(buf, off)
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_SLIPSTREAM) then
		rk.slipstreamTime = buffer.readu8(buf, off) * (8.0 / 255)
		rk.slipstreamBonusTime = buffer.readu8(buf, off + 1) * (8.0 / 255)
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_ATTACH_TICKS) then
		rk.attachmentTicksLeft = buffer.readi16(buf, off)
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_FINISH) then
		rk.finishTick = buffer.readi32(buf, off)
		off += 4
	end
	if bit32.btest(presence, REMOTE_HAS_BEST_LAP) then
		rk.bestLapTicks = buffer.readi32(buf, off)
		off += 4
	end
	if bit32.btest(presence, REMOTE_HAS_RESCUE) then
		rk.rescueTicks = buffer.readu16(buf, off)
		off += 2
	end
	if bit32.btest(presence, REMOTE_HAS_HIT_TIMERS) then
		rk.explosionTicks = buffer.readu16(buf, off)
		rk.invulnerableTicks = buffer.readu16(buf, off + 2)
		off += 4
	end
	if swatter then
		local rSwFlags = buffer.readu8(buf, off)
		rk.swatterPhase = bit32.band(rSwFlags, 3)
		rk.swatterBombMode = bit32.btest(rSwFlags, 4)
		rk.swatterHasTarget = bit32.btest(rSwFlags, 8)
		rk.swatterAnimTicks = buffer.readi16(buf, off + 1)
		rk.swatterTargetYawRad = buffer.readi16(buf, off + 3) / 10000.0
		off += REMOTE_SWATTER_BYTES
	end
	return rk, off
end

local function writeBall(buf: buffer, off: number, ball: { number })
	for i = 1, 6 do
		buffer.writef32(buf, off + (i - 1) * 4, ball[i])
	end
	buffer.writeu32(buf, off + 24, NetCodec.packQuat(ball[7], ball[8], ball[9], ball[10]))
	for i = 0, 2 do
		buffer.writei16(buf, off + 28 + i * 2, clampI16(ball[11 + i] * BALL_SPIN_SCALE))
	end
	buffer.writei16(buf, off + 34, clampI16(ball[14]))
end

local function readBall(buf: buffer, off: number): { number }
	local qw, qx, qy, qz = NetCodec.unpackQuat(buffer.readu32(buf, off + 24))
	return {
		buffer.readf32(buf, off),
		buffer.readf32(buf, off + 4),
		buffer.readf32(buf, off + 8),
		buffer.readf32(buf, off + 12),
		buffer.readf32(buf, off + 16),
		buffer.readf32(buf, off + 20),
		qw,
		qx,
		qy,
		qz,
		buffer.readi16(buf, off + 28) / BALL_SPIN_SCALE,
		buffer.readi16(buf, off + 30) / BALL_SPIN_SCALE,
		buffer.readi16(buf, off + 32) / BALL_SPIN_SCALE,
		buffer.readi16(buf, off + 34),
	}
end

-- Pack authoritative snapshot into a compact binary Luau buffer well below UnreliableRemoteEvent's ~900-byte limit.
function GreyboxProtocol.packSnapshot(
	tick: number,
	lastInputSeq: number,
	resetSeq: number,
	ns: KartSolver.NetState,
	resetNotice: string,
	remoteKarts: { RemoteKartState }?,
	serverTime: number?,
	extra: SnapshotExtra?
): (buffer, string?)
	local eff = ns.itemEffect
	local hasItemEffect = isItemEffectActive(eff)
	local iw = ns.itemWorldSnapshot
	local hasItemWorld = iw ~= nil
	local fw = ns.flyableSnapshot
	local hasFlyables = fw ~= nil and (#fw.entries > 0 or fw.nextId > 1)
	local nRemotes = if remoteKarts ~= nil then math.min(#remoteKarts, 255) else 0
	local hasRemoteKarts = nRemotes > 0
	local ss = ns.slipstream
	local hasSlipstream = isSlipstreamStateActive(ss)

	local hasSwatter = (ns.attachmentType == ItemTuning.ATTACHMENT_SWATTER)
	local fastestKartIdStr = string.sub(ns.fastestLapKartId or "", 1, 255)
	local holderName = string.sub(ns.fastestLapHolderName or "", 1, 255)
	local nIncs = math.min(#ns.increases, 255)
	local totalBytes = CORE_HEADER_BYTES
		+ #fastestKartIdStr
		+ #holderName
		+ (if hasSwatter then SWATTER_STATE_BYTES else 0)
		+ (if hasItemEffect and eff ~= nil then computeItemEffectBytes(eff) else 0)
		+ (if hasSlipstream then SLIPSTREAM_BYTES else 0)
		+ 1
		+ nIncs * INCREASE_ENTRY_BYTES

	local nCooldowns = 0
	local nDynamics = 0
	if iw ~= nil then
		nCooldowns = math.min(#iw.trackCooldowns, 255)
		nDynamics = math.min(#iw.dynamicItems, 255)
		totalBytes += 10 + nCooldowns * COOLDOWN_ENTRY_BYTES + nDynamics * DYNAMIC_ITEM_ENTRY_BYTES
	end

	local nFlyables = 0
	if hasFlyables and fw ~= nil then
		nFlyables = math.min(#fw.entries, 255)
		totalBytes += 3
		for idx = 1, nFlyables do
			totalBytes += computeFlyableEntryBytes(fw.entries[idx])
		end
	end

	if hasRemoteKarts and remoteKarts ~= nil then
		totalBytes += 1
		for idx = 1, nRemotes do
			totalBytes += remoteKartBytes(remoteKarts[idx])
		end
	end
	local ball = if extra ~= nil then extra.ball else nil
	if ball ~= nil then
		totalBytes += BALL_BYTES
	end
	local netForStats = if extra ~= nil then extra.net else nil
	local hasInputStats = netForStats ~= nil and netForStats.missed ~= nil and netForStats.late ~= nil
	if hasInputStats then
		totalBytes += 2
	end

	local buf = buffer.create(totalBytes)
	local off = 0

	buffer.writeu32(buf, off, clampU32(tick))
	off += 4
	buffer.writeu32(buf, off, clampU32(lastInputSeq))
	off += 4
	buffer.writeu16(buf, off, clampU16(resetSeq))
	off += 2
	buffer.writef64(buf, off, serverTime or 0.0)
	off += 8

	local net = if extra ~= nil then extra.net else nil
	buffer.writei8(buf, off, clampI8(if net ~= nil then net.minDepth else 0))
	buffer.writeu8(buf, off + 1, clampU8(if net ~= nil then net.epoch else 0))
	local echoMs = if net ~= nil then net.echoMs else nil
	buffer.writeu16(buf, off + 2, if echoMs ~= nil then clampU16(echoMs) else 0)
	local holdMs = if net ~= nil and echoMs ~= nil then math.clamp(net.holdMs, 0, NO_ECHO - 1) else NO_ECHO
	buffer.writeu16(buf, off + 4, clampU16(holdMs))
	buffer.writeu8(
		buf,
		off + 6,
		(if ball ~= nil then EXT_BALL else 0)
			+ (if extra ~= nil and extra.spectator == true then EXT_SPECTATOR else 0)
			+ (if hasInputStats then EXT_INPUT_STATS else 0)
	)
	off += 7
	if ball ~= nil then
		writeBall(buf, off, ball)
		off += BALL_BYTES
	end
	if hasInputStats and net ~= nil then
		buffer.writeu8(buf, off, (net.missed :: number) % 256)
		buffer.writeu8(buf, off + 1, (net.late :: number) % 256)
		off += 2
	end

	-- 13 f64 kinematics for exact deterministic replay (104 B)
	buffer.writef64(buf, off, ns.pos[1])
	buffer.writef64(buf, off + 8, ns.pos[2])
	buffer.writef64(buf, off + 16, ns.pos[3])
	buffer.writef64(buf, off + 24, ns.rot[1])
	buffer.writef64(buf, off + 32, ns.rot[2])
	buffer.writef64(buf, off + 40, ns.rot[3])
	buffer.writef64(buf, off + 48, ns.rot[4])
	buffer.writef64(buf, off + 56, ns.linVel[1])
	buffer.writef64(buf, off + 64, ns.linVel[2])
	buffer.writef64(buf, off + 72, ns.linVel[3])
	buffer.writef64(buf, off + 80, ns.angVel[1])
	buffer.writef64(buf, off + 88, ns.angVel[2])
	buffer.writef64(buf, off + 96, ns.angVel[3])
	off += 104

	-- 19 f32 secondary scalars (76 B)
	buffer.writef32(buf, off, ns.steer)
	buffer.writef32(buf, off + 4, ns.skidFactor)
	buffer.writef32(buf, off + 8, ns.steeringFraction)
	buffer.writef32(buf, off + 12, ns.visualRotation)
	buffer.writef32(buf, off + 16, ns.hopHeight)
	buffer.writef32(buf, off + 20, ns.remainingJumpTime)
	buffer.writef32(buf, off + 24, ns.nitroEnergy)
	buffer.writef32(buf, off + 28, ns.energyToMinRatio)
	buffer.writef32(buf, off + 32, ns.timedImpulsePerSec[1])
	buffer.writef32(buf, off + 36, ns.timedImpulsePerSec[2])
	buffer.writef32(buf, off + 40, ns.timedImpulsePerSec[3])
	buffer.writef32(buf, off + 44, ns.timedRotationRate)
	buffer.writef32(buf, off + 48, ns.terrainFraction)
	buffer.writef32(buf, off + 52, ns.terrainTargetFraction)
	buffer.writef32(buf, off + 56, ns.squashFraction or 1.0)
	buffer.writef32(buf, off + 60, ns.squashTargetFraction or 1.0)
	buffer.writef32(buf, off + 64, ns.attachmentInitialSpeed or 0.0)
	buffer.writef32(buf, off + 68, ns.bubbleFraction or 1.0)
	buffer.writef32(buf, off + 72, ns.bubbleTargetFraction or 1.0)
	off += 76

	-- sectionFlags (1 B)
	local sectionFlags = (if ns.bonusReady then 1 else 0)
		+ (if ns.nitroActive then 2 else 0)
		+ (if ns.fireWasDown then 4 else 0)
		+ (if hasItemEffect then 8 else 0)
		+ (if hasItemWorld then 16 else 0)
		+ (if hasFlyables then 32 else 0)
		+ (if hasRemoteKarts then 64 else 0)
		+ (if hasSlipstream then 128 else 0)
	buffer.writeu8(buf, off, sectionFlags)
	off += 1

	-- 7 small enum/count bytes (7 B)
	buffer.writeu8(buf, off, SKID_CONTROL_TO_ID[ns.latchedSkidControl] or 1)
	buffer.writeu8(buf, off + 1, SKID_STATE_TO_ID[ns.skidState] or 1)
	buffer.writeu8(buf, off + 2, clampU8(ns.currentTier))
	buffer.writeu8(buf, off + 3, clampU8(ns.heldPowerup or 0))
	buffer.writeu8(buf, off + 4, clampU8(ns.heldPowerupCount or 0))
	buffer.writeu8(buf, off + 5, clampU8(ns.attachmentType or 0))
	-- Low 7 bits stuckTicks (capped at 60 by the solver), top bit "airborne".
	buffer.writeu8(buf, off + 6, math.min(clampU8(ns.stuckTicks or 0), 127) + (if ns.airborne then 128 else 0))
	off += 7

	-- 12 i16 tick counters (24 B)
	buffer.writei16(buf, off, clampI16(ns.brakeTicks))
	buffer.writei16(buf, off + 2, clampI16(ns.skidTimeTicks))
	buffer.writei16(buf, off + 4, clampI16(ns.minNitroTicks))
	buffer.writei16(buf, off + 6, clampI16(ns.timedImpulseTicks))
	buffer.writei16(buf, off + 8, clampI16(ns.timedRotationTicks))
	buffer.writei16(buf, off + 10, clampI16(ns.bounceBackTicks))
	buffer.writei16(buf, off + 12, clampI16(ns.terrainFadeTicks))
	buffer.writei16(buf, off + 14, clampI16(ns.squashFadeTicks or 0))
	buffer.writei16(buf, off + 16, clampI16(ns.squashDurationTicks or 0))
	buffer.writei16(buf, off + 18, clampI16(ns.attachmentTicksLeft or 0))
	buffer.writei16(buf, off + 20, clampI16(ns.bubbleFadeTicks or 0))
	buffer.writei16(buf, off + 22, clampI16(ns.bubbleDurationTicks or 0))
	off += 24

	-- 18-byte race & start-bonus state
	local race = ns.race
	local racePhaseId = if race ~= nil then (RaceState.PHASE_TO_ID[race.phase] or 1) else 1
	local raceFlags = if race ~= nil
		then (if race.raceFinished then 1 else 0) + (if race.startupHasPressed then 2 else 0) + (if race.startupBoostFired
			then 4
			else 0)
		else 0
	buffer.writeu32(buf, off, clampU32(if race ~= nil then race.raceTick else 0))
	buffer.writei32(buf, off + 4, clampI32(if race ~= nil then race.finishTick else -1))
	buffer.writef32(buf, off + 8, if race ~= nil then race.startupBoostMps else 0.0)
	buffer.writeu8(buf, off + 12, clampU8(racePhaseId))
	buffer.writei8(buf, off + 13, clampI8(if race ~= nil then race.lap else -1))
	buffer.writeu8(buf, off + 14, clampU8(if race ~= nil then race.nextCheckpoint else 0))
	buffer.writeu8(buf, off + 15, raceFlags)
	buffer.writei16(buf, off + 16, clampI16(if race ~= nil then race.startupPenaltyTicks else 0))
	off += 18
	buffer.writeu32(buf, off, clampU32(ns.rngState or 135792468))
	off += 4

	local lrPos = ns.lastRescuePos
	buffer.writeu16(buf, off, clampU16(ns.lastRescueQuadIdx or 0))
	buffer.writef64(buf, off + 2, if lrPos then (lrPos[1] or 0) else 0)
	buffer.writef64(buf, off + 10, if lrPos then (lrPos[2] or 0) else 0)
	buffer.writef64(buf, off + 18, if lrPos then (lrPos[3] or 0) else 0)
	buffer.writef64(buf, off + 26, ns.lastRescueYawRad or 0.0)
	off += 34

	buffer.writeu32(buf, off, clampU32(if race ~= nil then (race.lapStartTick or 0) else 0))
	buffer.writei32(buf, off + 4, clampI32(if race ~= nil then (race.bestLapTicks or -1) else -1))
	buffer.writeu16(buf, off + 8, clampU16(ns.lastRescueBranchIdx or 0))
	buffer.writeu16(buf, off + 10, clampU16(ns.aiStuckTicks or 0))
	buffer.writei32(buf, off + 12, clampI32(ns.fastestLapTicks or -1))
	buffer.writeu16(buf, off + 16, clampU16(ns.rescueTicks or 0))
	buffer.writeu8(buf, off + 18, #fastestKartIdStr)
	if #fastestKartIdStr > 0 then
		buffer.writestring(buf, off + 19, fastestKartIdStr)
	end
	off += 19 + #fastestKartIdStr
	buffer.writeu8(buf, off, #holderName)
	if #holderName > 0 then
		buffer.writestring(buf, off + 1, holderName)
	end
	off += 1 + #holderName

	if hasSwatter then
		local swFlags = bit32.band(ns.swatterPhase or 0, 3)
			+ (if ns.swatterBombMode then 4 else 0)
			+ (if ns.swatterDiscardNow then 8 else 0)
		buffer.writeu8(buf, off, swFlags)
		buffer.writei16(buf, off + 1, clampI16(ns.swatterAnimTicks or 0))
		buffer.writei32(buf, off + 3, clampI32(ns.swatterTargetId or 0))
		buffer.writef32(buf, off + 7, ns.swatterTargetYawRad or 0.0)
		off += SWATTER_STATE_BYTES
	end

	if hasItemEffect and eff ~= nil then
		local hasExp = (eff.effectType == ItemEffectState.EFFECT_EXPLOSION)
		local hasRescue = (eff.effectType == ItemEffectState.EFFECT_RESCUE)
		local hasPull = (eff.slowdownFraction ~= 1.0 or eff.externalPullTicks > 0)
		local effFlags = (if eff.suppressThrottle then 1 else 0)
			+ (if eff.suppressSteer then 2 else 0)
			+ (if eff.suppressDrift then 4 else 0)
			+ (if eff.suppressFire then 8 else 0)
			+ (if eff.torqueSign then 16 else 0)
			+ (if eff.parachuteDragActive then 32 else 0)
			+ (if hasExp then 64 else 0)
			+ (if hasPull then 128 else 0)
		-- Bit 7 of the effect byte: floor bubblegum dropped by Nolok (effect types are below 8).
		buffer.writeu8(buf, off, bit32.band(clampU8(eff.effectType), 127) + (if eff.bubblegumNolok then 128 else 0))
		buffer.writeu8(buf, off + 1, effFlags)
		buffer.writei16(buf, off + 2, clampI16(eff.ticksRemaining))
		buffer.writei16(buf, off + 4, clampI16(eff.totalTicks))
		buffer.writei16(buf, off + 6, clampI16(eff.invulnerableTicks))
		buffer.writei16(buf, off + 8, clampI16(eff.plungerFaceTicks))
		buffer.writei16(buf, off + 10, clampI16(eff.externalPullTicks))
		off += ITEM_EFFECT_BASE_BYTES
		if hasExp then
			buffer.writef64(buf, off, eff.originPos[1])
			buffer.writef64(buf, off + 8, eff.originPos[2])
			buffer.writef64(buf, off + 16, eff.originPos[3])
			buffer.writef64(buf, off + 24, eff.originRot[1])
			buffer.writef64(buf, off + 32, eff.originRot[2])
			buffer.writef64(buf, off + 40, eff.originRot[3])
			buffer.writef64(buf, off + 48, eff.originRot[4])
			buffer.writef32(buf, off + 56, eff.normal[1])
			buffer.writef32(buf, off + 60, eff.normal[2])
			buffer.writef32(buf, off + 64, eff.normal[3])
			buffer.writef32(buf, off + 68, eff.initUpVel)
			buffer.writef32(buf, off + 72, eff.gravity)
			buffer.writef32(buf, off + 76, eff.addHeadingRate)
			buffer.writef32(buf, off + 80, eff.addPitchRate)
			buffer.writef32(buf, off + 84, eff.addRollRate)
			off += ITEM_EFFECT_EXPLOSION_BYTES
		elseif hasRescue then
			local rtp = eff.rescueTargetPos or { 0, 0, 0 }
			local rtr = eff.rescueTargetRot or { 1, 0, 0, 0 }
			buffer.writef64(buf, off, eff.originPos[1])
			buffer.writef64(buf, off + 8, eff.originPos[2])
			buffer.writef64(buf, off + 16, eff.originPos[3])
			buffer.writef64(buf, off + 24, eff.originRot[1])
			buffer.writef64(buf, off + 32, eff.originRot[2])
			buffer.writef64(buf, off + 40, eff.originRot[3])
			buffer.writef64(buf, off + 48, eff.originRot[4])
			buffer.writef64(buf, off + 56, rtp[1] or 0)
			buffer.writef64(buf, off + 64, rtp[2] or 0)
			buffer.writef64(buf, off + 72, rtp[3] or 0)
			buffer.writef64(buf, off + 80, rtr[1] or 1)
			buffer.writef64(buf, off + 88, rtr[2] or 0)
			buffer.writef64(buf, off + 96, rtr[3] or 0)
			buffer.writef64(buf, off + 104, rtr[4] or 0)
			buffer.writef32(buf, off + 112, eff.rescueHeight or ItemEffectState.RESCUE_HEIGHT_M)
			off += ITEM_EFFECT_RESCUE_BYTES
		elseif eff.effectType == ItemEffectState.EFFECT_CANNON then
			local c = eff.cannon
			local crot = if c ~= nil then c.rot else { 1, 0, 0, 0 }
			buffer.writef64(buf, off, eff.originPos[1])
			buffer.writef64(buf, off + 8, eff.originPos[2])
			buffer.writef64(buf, off + 16, eff.originPos[3])
			buffer.writef64(buf, off + 24, eff.originRot[1])
			buffer.writef64(buf, off + 32, eff.originRot[2])
			buffer.writef64(buf, off + 40, eff.originRot[3])
			buffer.writef64(buf, off + 48, eff.originRot[4])
			buffer.writeu8(buf, off + 56, if c ~= nil then clampU8(c.cannonId) else 255)
			buffer.writef32(buf, off + 57, if c ~= nil then c.skidRot else 0)
			buffer.writef32(buf, off + 61, if c ~= nil then c.fraction else 0)
			buffer.writef32(buf, off + 65, if c ~= nil then c.width else 0)
			buffer.writef32(buf, off + 69, crot[1])
			buffer.writef32(buf, off + 73, crot[2])
			buffer.writef32(buf, off + 77, crot[3])
			buffer.writef32(buf, off + 81, crot[4])
			off += ITEM_EFFECT_CANNON_BYTES
		end
		if hasPull then
			buffer.writef32(buf, off, eff.slowdownFraction)
			buffer.writef32(buf, off + 4, eff.externalPullAccel[1])
			buffer.writef32(buf, off + 8, eff.externalPullAccel[2])
			buffer.writef32(buf, off + 12, eff.externalPullAccel[3])
			off += ITEM_EFFECT_PULL_BYTES
		end
	end

	if hasSlipstream and ss ~= nil then
		local ssFlags = (if ss.mode == "COLLECT" then 1 else 0)
			+ (if ss.bonusActive then 2 else 0)
			+ (if ss.currentTargetId ~= nil then 4 else 0)
			+ (if ss.previousTargetId ~= nil then 8 else 0)
			+ (if ss.inInnerQuad then 16 else 0)
			+ (if ss.inOuterQuad then 32 else 0)
			+ (if ss.inZone then 64 else 0)
		buffer.writeu8(buf, off, ssFlags)
		buffer.writef64(buf, off + 1, ss.slipstreamTime)
		buffer.writef64(buf, off + 9, ss.bonusTime)
		buffer.writef64(buf, off + 17, ss.currentTargetId or 0)
		buffer.writef64(buf, off + 25, ss.previousTargetId or 0)
		buffer.writei32(buf, off + 33, clampI32(ss.speedIncreaseTick))
		buffer.writei16(buf, off + 37, clampI16(ss.speedIncreaseDurationTicks))
		local pp = ns.prevPos or ns.pos
		buffer.writef64(buf, off + 39, pp[1])
		buffer.writef64(buf, off + 47, pp[2])
		buffer.writef64(buf, off + 55, pp[3])
		buffer.writei16(buf, off + 63, clampI16(ss.chargeTicks))
		off += SLIPSTREAM_BYTES
	end

	buffer.writeu8(buf, off, nIncs)
	off += 1
	for idx = 1, nIncs do
		local inc = ns.increases[idx]
		buffer.writeu8(buf, off, INC_CAT_TO_ID[inc.cat] or 1)
		buffer.writef32(buf, off + 1, inc.maxAddSpeed)
		buffer.writef32(buf, off + 5, inc.currentSpeedup)
		buffer.writef32(buf, off + 9, inc.engineForce)
		buffer.writei16(buf, off + 13, clampI16(inc.durationTicks))
		buffer.writei16(buf, off + 15, clampI16(inc.fadeOutTicks))
		off += INCREASE_ENTRY_BYTES
	end

	if iw ~= nil then
		buffer.writei32(buf, off, clampI32(iw.elapsedTicks))
		buffer.writeu16(buf, off + 4, clampU16(iw.nextDynamicId))
		buffer.writei16(buf, off + 6, clampI16(iw.switchTicks or -1))
		buffer.writeu8(buf, off + 8, nCooldowns)
		buffer.writeu8(buf, off + 9, nDynamics)
		off += 10
		for idx = 1, nCooldowns do
			local cd = iw.trackCooldowns[idx]
			buffer.writeu16(buf, off, clampU16(cd.id))
			buffer.writei16(buf, off + 2, clampI16(cd.ticksTillReturn))
			buffer.writei16(buf, off + 4, clampI16(cd.deactiveTicks))
			off += COOLDOWN_ENTRY_BYTES
		end
		for idx = 1, nDynamics do
			local dyn = iw.dynamicItems[idx]
			buffer.writeu16(buf, off, clampU16(dyn.id))
			buffer.writeu8(buf, off + 2, ITEM_TYPE_TO_ID[dyn.itemType] or 4)
			-- Bit 7 of the original-type byte: gum dropped by Nolok (item type ids are small).
			buffer.writeu8(
				buf,
				off + 3,
				(if dyn.originalType then (ITEM_TYPE_TO_ID[dyn.originalType] or 0) else 0)
					+ (if dyn.fromNolok then 128 else 0)
			)
			buffer.writef32(buf, off + 4, dyn.pos.x)
			buffer.writef32(buf, off + 8, dyn.pos.y)
			buffer.writef32(buf, off + 12, dyn.pos.z)
			buffer.writei16(buf, off + 16, clampI16(dyn.deactiveTicks))
			buffer.writei16(buf, off + 18, clampI16(dyn.disappearCounter))
			buffer.writef64(buf, off + 20, dyn.ownerId)
			local dn = dyn.normal
			buffer.writei8(buf, off + 28, if dn ~= nil then math.round(math.clamp(dn.x, -1, 1) * 127) else 0)
			buffer.writei8(buf, off + 29, if dn ~= nil then math.round(math.clamp(dn.z, -1, 1) * 127) else 0)
			off += DYNAMIC_ITEM_ENTRY_BYTES
		end
	end

	if hasFlyables and fw ~= nil then
		buffer.writeu16(buf, off, clampU16(fw.nextId))
		buffer.writeu8(buf, off + 2, nFlyables)
		off += 3
		for idx = 1, nFlyables do
			local e = fw.entries[idx]
			local customPhys = hasCustomFlyablePhys(e)
			local hasTarget = (e.targetKartId ~= 0)
			local hasRubber = hasRubberBallFields(e)
			local hasPlunger = hasPlungerBandFields(e)
			local bFlags = (if e.reverseMode then 1 else 0)
				+ (if e.isBattle then 2 else 0)
				+ (if e.hasHitSomething then 4 else 0)
				+ (if e.movedToInfinity then 8 else 0)
				+ (if customPhys then 16 else 0)
				+ (if hasTarget then 32 else 0)
				+ (if hasRubber then 64 else 0)
				+ (if hasPlunger then 128 else 0)
			buffer.writeu16(buf, off, clampU16(e.id))
			buffer.writeu8(buf, off + 2, FLYABLE_KIND_TO_ID[e.kind] or 1)
			buffer.writeu8(buf, off + 3, bFlags)
			buffer.writef64(buf, off + 4, e.ownerId)
			buffer.writef64(buf, off + 12, e.pos[1])
			buffer.writef64(buf, off + 20, e.pos[2])
			buffer.writef64(buf, off + 28, e.pos[3])
			buffer.writef64(buf, off + 36, e.vel[1])
			buffer.writef64(buf, off + 44, e.vel[2])
			buffer.writef64(buf, off + 52, e.vel[3])
			buffer.writef32(buf, off + 60, e.rot[1])
			buffer.writef32(buf, off + 64, e.rot[2])
			buffer.writef32(buf, off + 68, e.rot[3])
			buffer.writef32(buf, off + 72, e.rot[4])
			buffer.writef32(buf, off + 76, e.speedScalar)
			buffer.writei16(buf, off + 80, clampI16(e.ticksSinceThrown))
			buffer.writei16(buf, off + 82, clampI16(e.maxLifespanTicks))
			off += FLYABLE_BASE_BYTES
			if customPhys then
				buffer.writef32(buf, off, e.radius)
				buffer.writef32(buf, off + 4, e.gravity)
				buffer.writef32(buf, off + 8, e.restitution)
				off += FLYABLE_CUSTOM_PHYS_BYTES
			end
			if hasTarget then
				buffer.writef64(buf, off, e.targetKartId)
				off += FLYABLE_TARGET_BYTES
			end
			if hasRubber then
				buffer.writei16(buf, off, clampI16(e.deleteTicks))
				buffer.writei16(buf, off + 2, clampI16(e.drivelineIdx))
				buffer.writef32(buf, off + 4, e.bouncePhaseSec)
				buffer.writef32(buf, off + 8, e.trackedGroundY)
				buffer.writef32(buf, off + 12, e.currentMaxHeight)
				local path = e.ball or RubberBallPath.create()
				buffer.writeu8(buf, off + 16, if path.aiming then 1 else 0)
				buffer.writei16(buf, off + 17, clampI16(path.i2))
				buffer.writei16(buf, off + 19, clampI16(path.i3))
				buffer.writef32(buf, off + 21, path.t)
				buffer.writef32(buf, off + 25, path.interval)
				buffer.writef32(buf, off + 29, path.p0.x)
				buffer.writef32(buf, off + 33, path.p0.y)
				buffer.writef32(buf, off + 37, path.p0.z)
				buffer.writef32(buf, off + 41, path.p1.x)
				buffer.writef32(buf, off + 45, path.p1.y)
				buffer.writef32(buf, off + 49, path.p1.z)
				off += FLYABLE_RUBBER_BYTES
			end
			if hasPlunger then
				buffer.writei16(buf, off, clampI16(e.keepAliveTicks))
				buffer.writeu8(buf, off + 2, clampU8(e.bandState))
				buffer.writef64(buf, off + 3, e.bandTargetKartId)
				buffer.writef32(buf, off + 11, e.bandAnchorPos[1])
				buffer.writef32(buf, off + 15, e.bandAnchorPos[2])
				buffer.writef32(buf, off + 19, e.bandAnchorPos[3])
				off += FLYABLE_PLUNGER_BYTES
			end
		end
	end

	if hasRemoteKarts and remoteKarts ~= nil then
		buffer.writeu8(buf, off, nRemotes)
		off += 1
		for idx = 1, nRemotes do
			off = writeRemoteKart(buf, off, remoteKarts[idx])
		end
	end

	assert(off == totalBytes, "GreyboxProtocol buffer size mismatch")
	local noticeArg: string? = if resetNotice ~= "" then resetNotice else nil
	return buf, noticeArg
end

function GreyboxProtocol.unpackSnapshot(rawPayload: any, rawNotice: any): TelemetryPacket?
	if type(rawPayload) ~= "buffer" then
		return nil
	end
	local buf = rawPayload :: buffer
	local bufLen = buffer.len(buf)
	if bufLen < CORE_HEADER_BYTES + 1 then
		return nil
	end

	local off = 0
	local tick = buffer.readu32(buf, off)
	local lastInputSeq = buffer.readu32(buf, off + 4)
	local resetSeq = buffer.readu16(buf, off + 8)
	local serverTime = buffer.readf64(buf, off + 10)
	off += 18

	local holdRaw = buffer.readu16(buf, off + 4)
	local netInfo: SnapshotNetInfo = {
		minDepth = buffer.readi8(buf, off),
		epoch = buffer.readu8(buf, off + 1),
		echoMs = if holdRaw ~= NO_ECHO then buffer.readu16(buf, off + 2) else nil,
		holdMs = if holdRaw ~= NO_ECHO then holdRaw else 0,
	}
	local extFlags = buffer.readu8(buf, off + 6)
	off += 7
	local ball: { number }? = nil
	if bit32.btest(extFlags, EXT_BALL) then
		if bufLen < CORE_HEADER_BYTES + BALL_BYTES + 1 then
			return nil
		end
		ball = readBall(buf, off)
		off += BALL_BYTES
	end
	if bit32.btest(extFlags, EXT_INPUT_STATS) then
		if off + 2 > bufLen then
			return nil
		end
		netInfo.missed = buffer.readu8(buf, off)
		netInfo.late = buffer.readu8(buf, off + 1)
		off += 2
	end

	local pos = { buffer.readf64(buf, off), buffer.readf64(buf, off + 8), buffer.readf64(buf, off + 16) }
	local rot = {
		buffer.readf64(buf, off + 24),
		buffer.readf64(buf, off + 32),
		buffer.readf64(buf, off + 40),
		buffer.readf64(buf, off + 48),
	}
	local linVel = { buffer.readf64(buf, off + 56), buffer.readf64(buf, off + 64), buffer.readf64(buf, off + 72) }
	local angVel = { buffer.readf64(buf, off + 80), buffer.readf64(buf, off + 88), buffer.readf64(buf, off + 96) }
	off += 104

	local steer = buffer.readf32(buf, off)
	local skidFactor = buffer.readf32(buf, off + 4)
	local steeringFraction = buffer.readf32(buf, off + 8)
	local visualRotation = buffer.readf32(buf, off + 12)
	local hopHeight = buffer.readf32(buf, off + 16)
	local remainingJumpTime = buffer.readf32(buf, off + 20)
	local nitroEnergy = buffer.readf32(buf, off + 24)
	local energyToMinRatio = buffer.readf32(buf, off + 28)
	local timedImpulsePerSec = {
		buffer.readf32(buf, off + 32),
		buffer.readf32(buf, off + 36),
		buffer.readf32(buf, off + 40),
	}
	local timedRotationRate = buffer.readf32(buf, off + 44)
	local terrainFraction = buffer.readf32(buf, off + 48)
	local terrainTargetFraction = buffer.readf32(buf, off + 52)
	local squashFraction = buffer.readf32(buf, off + 56)
	local squashTargetFraction = buffer.readf32(buf, off + 60)
	local attachmentInitialSpeed = buffer.readf32(buf, off + 64)
	local bubbleFraction = buffer.readf32(buf, off + 68)
	local bubbleTargetFraction = buffer.readf32(buf, off + 72)
	off += 76

	local sectionFlags = buffer.readu8(buf, off)
	off += 1
	local bonusReady = bit32.btest(sectionFlags, 1)
	local nitroActive = bit32.btest(sectionFlags, 2)
	local fireWasDown = bit32.btest(sectionFlags, 4)
	local hasItemEffect = bit32.btest(sectionFlags, 8)
	local hasItemWorld = bit32.btest(sectionFlags, 16)
	local hasFlyables = bit32.btest(sectionFlags, 32)
	local hasRemoteKarts = bit32.btest(sectionFlags, 64)
	local hasSlipstream = bit32.btest(sectionFlags, 128)

	local skidCtrlId = buffer.readu8(buf, off)
	local skidStateId = buffer.readu8(buf, off + 1)
	local currentTier = buffer.readu8(buf, off + 2)
	local heldPowerup = buffer.readu8(buf, off + 3)
	local heldPowerupCount = buffer.readu8(buf, off + 4)
	local attachmentType = buffer.readu8(buf, off + 5)
	local stuckByte = buffer.readu8(buf, off + 6)
	local stuckTicks = stuckByte % 128
	local airborne = stuckByte >= 128
	off += 7

	local brakeTicks = buffer.readi16(buf, off)
	local skidTimeTicks = buffer.readi16(buf, off + 2)
	local minNitroTicks = buffer.readi16(buf, off + 4)
	local timedImpulseTicks = buffer.readi16(buf, off + 6)
	local timedRotationTicks = buffer.readi16(buf, off + 8)
	local bounceBackTicks = buffer.readi16(buf, off + 10)
	local terrainFadeTicks = buffer.readi16(buf, off + 12)
	local squashFadeTicks = buffer.readi16(buf, off + 14)
	local squashDurationTicks = buffer.readi16(buf, off + 16)
	local attachmentTicksLeft = buffer.readi16(buf, off + 18)
	local bubbleFadeTicks = buffer.readi16(buf, off + 20)
	local bubbleDurationTicks = buffer.readi16(buf, off + 22)
	off += 24

	local raceTick = buffer.readu32(buf, off)
	local finishTick = buffer.readi32(buf, off + 4)
	local startupBoostMps = buffer.readf32(buf, off + 8)
	local racePhaseId = buffer.readu8(buf, off + 12)
	local raceLap = buffer.readi8(buf, off + 13)
	local raceNextCheckpoint = buffer.readu8(buf, off + 14)
	local raceFlags = buffer.readu8(buf, off + 15)
	local startupPenaltyTicks = buffer.readi16(buf, off + 16)
	off += 18
	local rngState = buffer.readu32(buf, off)
	off += 4

	local lastRescueQuadIdx = buffer.readu16(buf, off)
	local lastRescuePos = {
		buffer.readf64(buf, off + 2),
		buffer.readf64(buf, off + 10),
		buffer.readf64(buf, off + 18),
	}
	local lastRescueYawRad = buffer.readf64(buf, off + 26)
	off += 34

	if off + 19 > bufLen then
		return nil
	end
	local lapStartTick = buffer.readu32(buf, off)
	local bestLapTicks = buffer.readi32(buf, off + 4)
	local lastRescueBranchIdx = buffer.readu16(buf, off + 8)
	local aiStuckTicks = buffer.readu16(buf, off + 10)
	local fastestLapTicks = buffer.readi32(buf, off + 12)
	local rescueTicks = buffer.readu16(buf, off + 16)
	local fastestKartIdLen = buffer.readu8(buf, off + 18)
	off += 19
	if off + fastestKartIdLen + 1 > bufLen then
		return nil
	end
	local fastestLapKartId = if fastestKartIdLen > 0 then buffer.readstring(buf, off, fastestKartIdLen) else ""
	off += fastestKartIdLen
	local holderNameLen = buffer.readu8(buf, off)
	off += 1
	if off + holderNameLen > bufLen then
		return nil
	end
	local fastestLapHolderName = if holderNameLen > 0 then buffer.readstring(buf, off, holderNameLen) else ""
	off += holderNameLen

	local swatterPhase = ItemTuning.SWATTER_PHASE_AIMING
	local swatterAnimTicks = 0
	local swatterTargetId = 0
	local swatterTargetYawRad = 0.0
	local swatterBombMode = false
	local swatterDiscardNow = false
	if attachmentType == ItemTuning.ATTACHMENT_SWATTER then
		if off + SWATTER_STATE_BYTES > bufLen then
			return nil
		end
		local swFlags = buffer.readu8(buf, off)
		swatterPhase = bit32.band(swFlags, 3)
		swatterBombMode = bit32.btest(swFlags, 4)
		swatterDiscardNow = bit32.btest(swFlags, 8)
		swatterAnimTicks = buffer.readi16(buf, off + 1)
		swatterTargetId = buffer.readi32(buf, off + 3)
		swatterTargetYawRad = buffer.readf32(buf, off + 7)
		off += SWATTER_STATE_BYTES
	end
	local raceState: KartSolver.KartRaceState = {
		raceTick = raceTick,
		phase = RaceState.ID_TO_PHASE[racePhaseId] or "TRACK_INTRO_PHASE",
		lap = raceLap,
		nextCheckpoint = raceNextCheckpoint,
		raceFinished = bit32.btest(raceFlags, 1),
		finishTick = finishTick,
		startupHasPressed = bit32.btest(raceFlags, 2),
		startupBoostMps = startupBoostMps,
		startupPenaltyTicks = startupPenaltyTicks,
		startupBoostFired = bit32.btest(raceFlags, 4),
		lapStartTick = lapStartTick,
		bestLapTicks = bestLapTicks,
	}

	local itemEffect: ItemEffectState.NetEffectState
	if hasItemEffect then
		if off + ITEM_EFFECT_BASE_BYTES > bufLen then
			return nil
		end
		local effByte = buffer.readu8(buf, off)
		local effType = bit32.band(effByte, 127)
		local effFlags = buffer.readu8(buf, off + 1)
		local ticksRemaining = buffer.readi16(buf, off + 2)
		local totalTicks = buffer.readi16(buf, off + 4)
		local invulnerableTicks = buffer.readi16(buf, off + 6)
		local plungerFaceTicks = buffer.readi16(buf, off + 8)
		local externalPullTicks = buffer.readi16(buf, off + 10)
		off += ITEM_EFFECT_BASE_BYTES

		local originPos = { 0, 0, 0 }
		local originRot = { 1, 0, 0, 0 }
		local normal = { 0, 1, 0 }
		local initUpVel = 0.0
		local gravity = 0.0
		local addHeadingRate = 0.0
		local addPitchRate = 0.0
		local addRollRate = 0.0
		local rescueTargetPos = { 0, 0, 0 }
		local rescueTargetRot = { 1, 0, 0, 0 }
		local rescueHeight = ItemEffectState.RESCUE_HEIGHT_M
		local cannonState: ItemEffectState.NetCannonState? = nil
		if bit32.btest(effFlags, 64) then
			if off + ITEM_EFFECT_EXPLOSION_BYTES > bufLen then
				return nil
			end
			originPos = {
				buffer.readf64(buf, off),
				buffer.readf64(buf, off + 8),
				buffer.readf64(buf, off + 16),
			}
			originRot = {
				buffer.readf64(buf, off + 24),
				buffer.readf64(buf, off + 32),
				buffer.readf64(buf, off + 40),
				buffer.readf64(buf, off + 48),
			}
			normal = {
				buffer.readf32(buf, off + 56),
				buffer.readf32(buf, off + 60),
				buffer.readf32(buf, off + 64),
			}
			initUpVel = buffer.readf32(buf, off + 68)
			gravity = buffer.readf32(buf, off + 72)
			addHeadingRate = buffer.readf32(buf, off + 76)
			addPitchRate = buffer.readf32(buf, off + 80)
			addRollRate = buffer.readf32(buf, off + 84)
			off += ITEM_EFFECT_EXPLOSION_BYTES
		elseif effType == ItemEffectState.EFFECT_RESCUE then
			if off + ITEM_EFFECT_RESCUE_BYTES > bufLen then
				return nil
			end
			originPos = {
				buffer.readf64(buf, off),
				buffer.readf64(buf, off + 8),
				buffer.readf64(buf, off + 16),
			}
			originRot = {
				buffer.readf64(buf, off + 24),
				buffer.readf64(buf, off + 32),
				buffer.readf64(buf, off + 40),
				buffer.readf64(buf, off + 48),
			}
			rescueTargetPos = {
				buffer.readf64(buf, off + 56),
				buffer.readf64(buf, off + 64),
				buffer.readf64(buf, off + 72),
			}
			rescueTargetRot = {
				buffer.readf64(buf, off + 80),
				buffer.readf64(buf, off + 88),
				buffer.readf64(buf, off + 96),
				buffer.readf64(buf, off + 104),
			}
			rescueHeight = buffer.readf32(buf, off + 112)
			off += ITEM_EFFECT_RESCUE_BYTES
		elseif effType == ItemEffectState.EFFECT_CANNON then
			if off + ITEM_EFFECT_CANNON_BYTES > bufLen then
				return nil
			end
			originPos = {
				buffer.readf64(buf, off),
				buffer.readf64(buf, off + 8),
				buffer.readf64(buf, off + 16),
			}
			originRot = {
				buffer.readf64(buf, off + 24),
				buffer.readf64(buf, off + 32),
				buffer.readf64(buf, off + 40),
				buffer.readf64(buf, off + 48),
			}
			local cannonId = buffer.readu8(buf, off + 56)
			if cannonId ~= 255 then
				cannonState = {
					cannonId = cannonId,
					skidRot = buffer.readf32(buf, off + 57),
					fraction = buffer.readf32(buf, off + 61),
					width = buffer.readf32(buf, off + 65),
					rot = {
						buffer.readf32(buf, off + 69),
						buffer.readf32(buf, off + 73),
						buffer.readf32(buf, off + 77),
						buffer.readf32(buf, off + 81),
					},
				}
			end
			off += ITEM_EFFECT_CANNON_BYTES
		end

		local slowdownFraction = 1.0
		local externalPullAccel = { 0, 0, 0 }
		if bit32.btest(effFlags, 128) then
			if off + ITEM_EFFECT_PULL_BYTES > bufLen then
				return nil
			end
			slowdownFraction = buffer.readf32(buf, off)
			externalPullAccel = {
				buffer.readf32(buf, off + 4),
				buffer.readf32(buf, off + 8),
				buffer.readf32(buf, off + 12),
			}
			off += ITEM_EFFECT_PULL_BYTES
		end

		itemEffect = {
			effectType = effType,
			ticksRemaining = ticksRemaining,
			totalTicks = totalTicks,
			suppressThrottle = bit32.btest(effFlags, 1),
			suppressSteer = bit32.btest(effFlags, 2),
			suppressDrift = bit32.btest(effFlags, 4),
			suppressFire = bit32.btest(effFlags, 8),
			torqueSign = bit32.btest(effFlags, 16),
			bubblegumNolok = bit32.btest(effByte, 128),
			parachuteDragActive = bit32.btest(effFlags, 32),
			invulnerableTicks = invulnerableTicks,
			originPos = originPos,
			originRot = originRot,
			normal = normal,
			initUpVel = initUpVel,
			gravity = gravity,
			addHeadingRate = addHeadingRate,
			addPitchRate = addPitchRate,
			addRollRate = addRollRate,
			slowdownFraction = slowdownFraction,
			plungerFaceTicks = plungerFaceTicks,
			externalPullAccel = externalPullAccel,
			externalPullTicks = externalPullTicks,
			rescueTargetPos = rescueTargetPos,
			rescueTargetRot = rescueTargetRot,
			rescueHeight = rescueHeight,
			cannon = cannonState,
		}
	else
		itemEffect = {
			effectType = 0,
			ticksRemaining = 0,
			totalTicks = 0,
			suppressThrottle = false,
			suppressSteer = false,
			suppressDrift = false,
			suppressFire = false,
			torqueSign = false,
			bubblegumNolok = false,
			parachuteDragActive = false,
			invulnerableTicks = 0,
			originPos = { 0, 0, 0 },
			originRot = { 1, 0, 0, 0 },
			normal = { 0, 1, 0 },
			initUpVel = 0,
			gravity = 0,
			addHeadingRate = 0,
			addPitchRate = 0,
			addRollRate = 0,
			slowdownFraction = 1.0,
			plungerFaceTicks = 0,
			externalPullAccel = { 0, 0, 0 },
			externalPullTicks = 0,
		}
	end

	local slipstream: Slipstream.NetSlipstreamState? = nil
	local prevPos: { number }? = nil
	if hasSlipstream then
		if off + SLIPSTREAM_BYTES > bufLen then
			return nil
		end
		local ssFlags = buffer.readu8(buf, off)
		local hasCur = bit32.btest(ssFlags, 4)
		local hasPrev = bit32.btest(ssFlags, 8)
		local chargeTicks = buffer.readi16(buf, off + 63)
		slipstream = {
			mode = if bit32.btest(ssFlags, 1) then "COLLECT" else "NONE",
			inZone = bit32.btest(ssFlags, 64),
			chargeTicks = chargeTicks,
			slipstreamTime = buffer.readf64(buf, off + 1),
			bonusTime = buffer.readf64(buf, off + 9),
			bonusActive = bit32.btest(ssFlags, 2),
			currentTargetId = if hasCur then buffer.readf64(buf, off + 17) else nil,
			previousTargetId = if hasPrev then buffer.readf64(buf, off + 25) else nil,
			speedIncreaseTick = buffer.readi32(buf, off + 33),
			speedIncreaseDurationTicks = buffer.readi16(buf, off + 37),
			inInnerQuad = bit32.btest(ssFlags, 16),
			inOuterQuad = bit32.btest(ssFlags, 32),
		}
		prevPos = {
			buffer.readf64(buf, off + 39),
			buffer.readf64(buf, off + 47),
			buffer.readf64(buf, off + 55),
		}
		off += SLIPSTREAM_BYTES
	end

	if off + 1 > bufLen then
		return nil
	end
	local nIncs = buffer.readu8(buf, off)
	off += 1
	if off + nIncs * INCREASE_ENTRY_BYTES > bufLen then
		return nil
	end
	local increases: { KartSolver.NetIncreaseSnapshot } = table.create(nIncs)
	for _ = 1, nIncs do
		local cat = INC_CATS[buffer.readu8(buf, off)]
		if cat ~= nil then
			table.insert(increases, {
				cat = cat :: MaxSpeed.SpeedIncreaseCategory,
				maxAddSpeed = buffer.readf32(buf, off + 1),
				currentSpeedup = buffer.readf32(buf, off + 5),
				engineForce = buffer.readf32(buf, off + 9),
				durationTicks = buffer.readi16(buf, off + 13),
				fadeOutTicks = buffer.readi16(buf, off + 15),
			})
		end
		off += INCREASE_ENTRY_BYTES
	end

	local itemWorldSnapshot: ItemWorld.ItemWorldSnapshot? = nil
	if hasItemWorld then
		if off + 10 > bufLen then
			return nil
		end
		local elapsedTicks = buffer.readi32(buf, off)
		local nextDynamicId = buffer.readu16(buf, off + 4)
		local switchTicks = buffer.readi16(buf, off + 6)
		local nCooldowns = buffer.readu8(buf, off + 8)
		local nDynamics = buffer.readu8(buf, off + 9)
		off += 10
		if off + nCooldowns * COOLDOWN_ENTRY_BYTES + nDynamics * DYNAMIC_ITEM_ENTRY_BYTES > bufLen then
			return nil
		end
		local cooldowns: { ItemWorld.NetTrackCooldown } = table.create(nCooldowns)
		for _ = 1, nCooldowns do
			table.insert(cooldowns, {
				id = buffer.readu16(buf, off),
				ticksTillReturn = buffer.readi16(buf, off + 2),
				deactiveTicks = buffer.readi16(buf, off + 4),
			})
			off += COOLDOWN_ENTRY_BYTES
		end
		local dynamics: { ItemWorld.NetDynamicItem } = table.create(nDynamics)
		for _ = 1, nDynamics do
			local typeId = buffer.readu8(buf, off + 2)
			local origByte = buffer.readu8(buf, off + 3)
			local origId = bit32.band(origByte, 127)
			local nxq = buffer.readi8(buf, off + 28)
			local nzq = buffer.readi8(buf, off + 29)
			local dynNormal: { x: number, y: number, z: number }? = nil
			if nxq ~= 0 or nzq ~= 0 then
				local nx, nz = nxq / 127, nzq / 127
				local ny = math.sqrt(math.max(0.0, 1.0 - nx * nx - nz * nz))
				dynNormal = { x = nx, y = ny, z = nz }
			end
			local origType: ItemWorld.ItemType? = if origId > 0 then ITEM_TYPES[origId] :: ItemWorld.ItemType? else nil
			table.insert(dynamics, {
				id = buffer.readu16(buf, off),
				itemType = (ITEM_TYPES[typeId] or "banana") :: ItemWorld.ItemType,
				originalType = origType,
				pos = {
					x = buffer.readf32(buf, off + 4),
					y = buffer.readf32(buf, off + 8),
					z = buffer.readf32(buf, off + 12),
				},
				deactiveTicks = buffer.readi16(buf, off + 16),
				disappearCounter = buffer.readi16(buf, off + 18),
				ownerId = buffer.readf64(buf, off + 20),
				fromNolok = bit32.btest(origByte, 128),
				normal = dynNormal,
			})
			off += DYNAMIC_ITEM_ENTRY_BYTES
		end
		itemWorldSnapshot = {
			elapsedTicks = elapsedTicks,
			nextDynamicId = nextDynamicId,
			switchTicks = switchTicks,
			trackCooldowns = cooldowns,
			dynamicItems = dynamics,
		}
	end

	local flyableSnapshot: Flyable.FlyableSnapshot? = nil
	if hasFlyables then
		if off + 3 > bufLen then
			return nil
		end
		local nextId = buffer.readu16(buf, off)
		local nFly = buffer.readu8(buf, off + 2)
		off += 3
		local fEntries: { Flyable.NetFlyableEntry } = table.create(nFly)
		for _ = 1, nFly do
			if off + FLYABLE_BASE_BYTES > bufLen then
				return nil
			end
			local id = buffer.readu16(buf, off)
			local kindId = buffer.readu8(buf, off + 2)
			local kind: Flyable.FlyableKind = if kindId == 2
				then "cake"
				elseif kindId == 3 then "plunger"
				elseif kindId == 4 then "rubber_ball"
				else "bowling"
			local bFlags = buffer.readu8(buf, off + 3)
			local ownerId = buffer.readf64(buf, off + 4)
			local ePos = {
				buffer.readf64(buf, off + 12),
				buffer.readf64(buf, off + 20),
				buffer.readf64(buf, off + 28),
			}
			local eVel = {
				buffer.readf64(buf, off + 36),
				buffer.readf64(buf, off + 44),
				buffer.readf64(buf, off + 52),
			}
			local eRot = {
				buffer.readf32(buf, off + 60),
				buffer.readf32(buf, off + 64),
				buffer.readf32(buf, off + 68),
				buffer.readf32(buf, off + 72),
			}
			local speedScalar = buffer.readf32(buf, off + 76)
			local ticksSinceThrown = buffer.readi16(buf, off + 80)
			local maxLifespanTicks = buffer.readi16(buf, off + 82)
			off += FLYABLE_BASE_BYTES

			local radius, gravity, restitution = defaultFlyablePhys(kind)
			if bit32.btest(bFlags, 16) then
				if off + FLYABLE_CUSTOM_PHYS_BYTES > bufLen then
					return nil
				end
				radius = buffer.readf32(buf, off)
				gravity = buffer.readf32(buf, off + 4)
				restitution = buffer.readf32(buf, off + 8)
				off += FLYABLE_CUSTOM_PHYS_BYTES
			end

			local targetKartId = 0
			if bit32.btest(bFlags, 32) then
				if off + FLYABLE_TARGET_BYTES > bufLen then
					return nil
				end
				targetKartId = buffer.readf64(buf, off)
				off += FLYABLE_TARGET_BYTES
			end

			local deleteTicks = -1
			local drivelineIdx = 1
			local bouncePhaseSec = 0.0
			local trackedGroundY = ePos[2]
			local currentMaxHeight = ItemTuning.rubberBall.MAX_HEIGHT
			local ballPath: RubberBallPath.State? = nil
			if bit32.btest(bFlags, 64) then
				if off + FLYABLE_RUBBER_BYTES > bufLen then
					return nil
				end
				deleteTicks = buffer.readi16(buf, off)
				drivelineIdx = buffer.readi16(buf, off + 2)
				bouncePhaseSec = buffer.readf32(buf, off + 4)
				trackedGroundY = buffer.readf32(buf, off + 8)
				currentMaxHeight = buffer.readf32(buf, off + 12)
				if kind == "rubber_ball" then
					ballPath = {
						aiming = buffer.readu8(buf, off + 16) == 1,
						i2 = buffer.readi16(buf, off + 17),
						i3 = buffer.readi16(buf, off + 19),
						t = buffer.readf32(buf, off + 21),
						interval = buffer.readf32(buf, off + 25),
						p0 = {
							x = buffer.readf32(buf, off + 29),
							y = buffer.readf32(buf, off + 33),
							z = buffer.readf32(buf, off + 37),
						},
						p1 = {
							x = buffer.readf32(buf, off + 41),
							y = buffer.readf32(buf, off + 45),
							z = buffer.readf32(buf, off + 49),
						},
					}
				end
				off += FLYABLE_RUBBER_BYTES
			end

			local keepAliveTicks = -1
			local bandState = 0
			local bandTargetKartId = 0
			local bandAnchorPos = { 0, 0, 0 }
			if bit32.btest(bFlags, 128) then
				if off + FLYABLE_PLUNGER_BYTES > bufLen then
					return nil
				end
				keepAliveTicks = buffer.readi16(buf, off)
				bandState = buffer.readu8(buf, off + 2)
				bandTargetKartId = buffer.readf64(buf, off + 3)
				bandAnchorPos = {
					buffer.readf32(buf, off + 11),
					buffer.readf32(buf, off + 15),
					buffer.readf32(buf, off + 19),
				}
				off += FLYABLE_PLUNGER_BYTES
			end

			table.insert(fEntries, {
				id = id,
				kind = kind,
				ownerId = ownerId,
				pos = ePos,
				vel = eVel,
				rot = eRot,
				radius = radius,
				gravity = gravity,
				restitution = restitution,
				speedScalar = speedScalar,
				ticksSinceThrown = ticksSinceThrown,
				maxLifespanTicks = maxLifespanTicks,
				reverseMode = bit32.btest(bFlags, 1),
				isBattle = bit32.btest(bFlags, 2),
				hasHitSomething = bit32.btest(bFlags, 4),
				movedToInfinity = bit32.btest(bFlags, 8),
				keepAliveTicks = keepAliveTicks,
				targetKartId = targetKartId,
				deleteTicks = deleteTicks,
				drivelineIdx = drivelineIdx,
				bouncePhaseSec = bouncePhaseSec,
				trackedGroundY = trackedGroundY,
				currentMaxHeight = currentMaxHeight,
				ball = ballPath,
				bandState = bandState,
				bandTargetKartId = bandTargetKartId,
				bandAnchorPos = bandAnchorPos,
			})
		end
		flyableSnapshot = {
			nextId = nextId,
			entries = fEntries,
		}
	end

	local remoteKarts: { RemoteKartState }? = nil
	if hasRemoteKarts then
		if off + 1 > bufLen then
			return nil
		end
		local nRem = buffer.readu8(buf, off)
		off += 1
		local rList: { RemoteKartState } = table.create(nRem)
		for _ = 1, nRem do
			local rk, nextOff = readRemoteKart(buf, off, bufLen)
			if rk == nil then
				return nil
			end
			table.insert(rList, rk :: RemoteKartState)
			off = nextOff
		end
		remoteKarts = rList
	end

	local netState: KartSolver.NetState = {
		pos = pos,
		prevPos = prevPos,
		rot = rot,
		linVel = linVel,
		angVel = angVel,
		steer = steer,
		latchedSkidControl = SKID_CONTROLS[skidCtrlId] or "NONE",
		brakeTicks = brakeTicks,
		skidState = SKID_STATES[skidStateId] or "SKID_NONE",
		skidTimeTicks = skidTimeTicks,
		skidFactor = skidFactor,
		steeringFraction = steeringFraction,
		visualRotation = visualRotation,
		hopHeight = hopHeight,
		remainingJumpTime = remainingJumpTime,
		bonusReady = bonusReady,
		currentTier = currentTier,
		nitroEnergy = nitroEnergy,
		minNitroTicks = minNitroTicks,
		energyToMinRatio = energyToMinRatio,
		nitroActive = nitroActive,
		timedImpulsePerSec = timedImpulsePerSec,
		timedImpulseTicks = timedImpulseTicks,
		timedRotationTicks = timedRotationTicks,
		timedRotationRate = timedRotationRate,
		bounceBackTicks = bounceBackTicks,
		stuckTicks = stuckTicks,
		airborne = airborne,
		terrainFraction = terrainFraction,
		terrainTargetFraction = terrainTargetFraction,
		terrainFadeTicks = terrainFadeTicks,
		heldPowerup = heldPowerup,
		heldPowerupCount = heldPowerupCount,
		fireWasDown = fireWasDown,
		squashFraction = squashFraction,
		squashTargetFraction = squashTargetFraction,
		squashFadeTicks = squashFadeTicks,
		squashDurationTicks = squashDurationTicks,
		attachmentType = attachmentType,
		attachmentTicksLeft = attachmentTicksLeft,
		attachmentInitialSpeed = attachmentInitialSpeed,
		swatterPhase = swatterPhase,
		swatterAnimTicks = swatterAnimTicks,
		swatterTargetId = swatterTargetId,
		swatterTargetYawRad = swatterTargetYawRad,
		swatterBombMode = swatterBombMode,
		swatterDiscardNow = swatterDiscardNow,
		bubbleFraction = bubbleFraction,
		bubbleTargetFraction = bubbleTargetFraction,
		bubbleFadeTicks = bubbleFadeTicks,
		bubbleDurationTicks = bubbleDurationTicks,
		itemEffect = itemEffect,
		increases = increases,
		slipstreamChargeTicks = if slipstream ~= nil then slipstream.chargeTicks else 0,
		slipstream = slipstream,
		race = raceState,
		rngState = rngState,
		lastRescueQuadIdx = lastRescueQuadIdx,
		lastRescueBranchIdx = lastRescueBranchIdx,
		lastRescuePos = lastRescuePos,
		lastRescueYawRad = lastRescueYawRad,
		aiStuckTicks = aiStuckTicks,
		fastestLapTicks = fastestLapTicks,
		fastestLapKartId = fastestLapKartId,
		fastestLapHolderName = fastestLapHolderName,
		rescueTicks = rescueTicks,
		itemWorldSnapshot = itemWorldSnapshot,
		flyableSnapshot = flyableSnapshot,
	}

	return {
		tick = tick,
		lastInputSeq = lastInputSeq,
		resetSeq = resetSeq,
		serverTime = serverTime,
		resetNotice = if type(rawNotice) == "string" then rawNotice else "",
		netState = netState,
		remoteKarts = remoteKarts,
		net = netInfo,
		ball = ball,
		spectator = bit32.btest(extFlags, EXT_SPECTATOR),
	}
end

-- A spectator owns no kart, so its snapshot has no own-kart state. The block stays in the layout (the player
-- packet is unchanged) but is all zeros, which NetCodec's zero-packing reduces to a few bytes per 8. The item
-- world and flyables ride the block's sections unchanged.
function GreyboxProtocol.blankNetState(
	itemWorldSnapshot: ItemWorld.ItemWorldSnapshot?,
	flyableSnapshot: Flyable.FlyableSnapshot?,
	raceTick: number?,
	racePhase: string?
): KartSolver.NetState
	-- The race clock is the one own-kart field a spectator needs: it moves the track objects.
	local race: KartSolver.KartRaceState? = if raceTick ~= nil
		then {
			raceTick = raceTick,
			phase = (racePhase or "RACE_PHASE") :: any,
			lap = 0,
			nextCheckpoint = 0,
			raceFinished = false,
			finishTick = -1,
			startupHasPressed = false,
			startupBoostMps = 0,
			startupPenaltyTicks = 0,
			startupBoostFired = false,
			lapStartTick = 0,
			bestLapTicks = -1,
		}
		else nil
	return {
		race = race,
		pos = { 0, 0, 0 },
		rot = { 1, 0, 0, 0 },
		linVel = { 0, 0, 0 },
		angVel = { 0, 0, 0 },
		steer = 0,
		latchedSkidControl = "NONE",
		brakeTicks = 0,
		skidState = "SKID_NONE",
		skidTimeTicks = 0,
		skidFactor = 0,
		steeringFraction = 0,
		visualRotation = 0,
		hopHeight = 0,
		remainingJumpTime = 0,
		bonusReady = false,
		currentTier = 0,
		nitroEnergy = 0,
		minNitroTicks = 0,
		energyToMinRatio = 0,
		nitroActive = false,
		timedImpulsePerSec = { 0, 0, 0 },
		timedImpulseTicks = 0,
		timedRotationTicks = 0,
		timedRotationRate = 0,
		bounceBackTicks = 0,
		terrainFraction = 0,
		terrainTargetFraction = 0,
		terrainFadeTicks = 0,
		increases = {},
		itemWorldSnapshot = itemWorldSnapshot,
		flyableSnapshot = flyableSnapshot,
	}
end

-- Spectator snapshot: the same wire format with the spectator flag set and a blank own-kart block.
function GreyboxProtocol.packSpectatorSnapshot(
	tick: number,
	serverTime: number,
	remoteKarts: { RemoteKartState },
	itemWorldSnapshot: ItemWorld.ItemWorldSnapshot?,
	flyableSnapshot: Flyable.FlyableSnapshot?,
	ball: { number }?,
	raceTick: number?,
	racePhase: string?
): (buffer, string?)
	return GreyboxProtocol.packSnapshot(
		tick,
		0,
		0,
		GreyboxProtocol.blankNetState(itemWorldSnapshot, flyableSnapshot, raceTick, racePhase),
		"",
		remoteKarts,
		serverTime,
		{ spectator = true, ball = ball }
	)
end

return table.freeze(GreyboxProtocol)
