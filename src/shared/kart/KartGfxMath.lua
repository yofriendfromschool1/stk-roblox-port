--!strict
-- src/shared/kart/KartGfxMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_gfx.cpp:L94-L129, L165-L181, L255-L287, L460-L510,
-- src/karts/skidding.cpp:L264-L312, L536-L591, src/karts/kart.cpp:L3305-L3316,
-- src/graphics/particle_emitter.cpp:L237-L319, src/graphics/stk_particle.cpp:L63-L81,
-- src/graphics/cpu_particle_manager.cpp:L115-L131 (STK 1.5)
-- Pure-Luau emitter placement, skid / nitro / zipper emission state and particle curves.
-- All positions are kart-origin space in Roblox axes (-Z forward).

local KartBoundsData = require("./KartBoundsData")
local KartGfxConfig = require("./KartGfxConfig")
local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3
type ParticleKind = KartGfxConfig.ParticleKind

export type KartAnchors = {
	wheelless: boolean,
	rearLeftWheel: Vec3,
	rearRightWheel: Vec3,
	skidLeft: Vec3,
	skidRight: Vec3,
	-- Centres of the emitter volumes. Index 1 is NITRO1 / NITROSMOKE1, index 2 the second of each.
	nitroFlame: { Vec3 },
	nitroSmoke: { Vec3 },
	exhaust: { Vec3 }, -- empty when kart.xml has no <exhaust>
	zipper: Vec3,
	nitroLight: Vec3,
	skidLight: Vec3,
}

export type SkidLatch = {
	accumulating: boolean,
	accumTime: number,
	heldTier: number,
	tailTime: number,
	tailLevel: number,
}

export type SkidGfx = {
	emitting: boolean,
	level: number, -- 0, 1 or 2; meaningful while emitting
	lightLevel: number, -- 0 = no skid light
	jumping: boolean, -- graphical jump at the start of a skid
}

export type ParticleCurves = {
	lifetimeMin: number,
	lifetimeMax: number,
	speed: number,
	direction: Vec3,
	spreadDeg: number, -- half-angle either side of `direction`
	size: { { number } }, -- { time, value, envelope }
	transparency: { { number } }, -- { time, transparency }
	color: { { number } }, -- { time, r, g, b } in 0..255
}

local KartGfxMath = {}

local FALLBACK_KART = "tux"

local function vec(t: { number }): Vec3
	return Math3D.vec3(t[1], t[2], t[3])
end

local anchorCache: { [string]: KartAnchors } = {}

function KartGfxMath.anchorsFor(kartId: string): KartAnchors
	local cached = anchorCache[kartId]
	if cached then
		return cached
	end
	local data = KartBoundsData.gfxAnchors[kartId] or KartBoundsData.gfxAnchors[FALLBACK_KART]
	local rearLeft = vec(data.rearLeftWheel)
	local rearRight = vec(data.rearRightWheel)
	local back = KartGfxConfig.SKID_ANCHOR_BEHIND_WHEEL
	local height = KartGfxConfig.SKID_ANCHOR_HEIGHT

	local flameBox = assert(KartGfxConfig.kinds.nitro.box, "nitro box")
	local smokeBox = assert(KartGfxConfig.kinds.nitroSmoke.box, "nitro-smoke box")
	local exhaustBox = assert(KartGfxConfig.kinds.exhaust.box, "exhaust box")
	local zipperBox = assert(KartGfxConfig.kinds.zipper.box, "zipper box")

	-- The +0.6 delta cancels the box offset, so a box ends at the emitter point and extends backwards.
	-- Without emitters STK uses rear_nitro_center and no delta (kart_gfx.cpp:L99-L108).
	local emitterA: Vec3
	local emitterB: Vec3
	if data.nitroA and data.nitroB then
		emitterA = vec(data.nitroA)
		emitterB = vec(data.nitroB)
	else
		emitterA = Math3D.vec3(0, data.height * 0.2, data.length * 0.1 + KartGfxConfig.BOX_Z_OFFSET)
		emitterB = emitterA
	end
	local function boxCentre(point: Vec3, box: { number }): Vec3
		return Math3D.vec3(point.x, point.y, point.z + box[3] * 0.5)
	end

	local zipperZ = data.length * 0.35 + KartGfxConfig.BOX_Z_OFFSET + zipperBox[3] * 0.5
	local nitroLight = KartGfxConfig.lights.nitro
	local skidLight = KartGfxConfig.lights.skid1

	local anchors: KartAnchors = table.freeze({
		wheelless = data.wheelless,
		rearLeftWheel = rearLeft,
		rearRightWheel = rearRight,
		skidLeft = Math3D.vec3(rearLeft.x, height, rearLeft.z + back),
		skidRight = Math3D.vec3(rearRight.x, height, rearRight.z + back),
		-- NITRO1 = emitter a, NITRO2 = b; NITROSMOKE1 = b, NITROSMOKE2 = a (kart_gfx.cpp:L112-L115)
		nitroFlame = { boxCentre(emitterA, flameBox), boxCentre(emitterB, flameBox) },
		nitroSmoke = { boxCentre(emitterB, smokeBox), boxCentre(emitterA, smokeBox) },
		-- EXHAUST1 = emitter a, EXHAUST2 = b, on the nitro emitter points (kart_gfx.cpp:L124-L129)
		exhaust = if data.hasExhaust then { boxCentre(emitterA, exhaustBox), boxCentre(emitterB, exhaustBox) } else {},
		zipper = Math3D.vec3(0, data.height * 0.35, zipperZ),
		nitroLight = Math3D.vec3(0, nitroLight.height, data.length * 0.5 + nitroLight.behind),
		skidLight = Math3D.vec3(0, skidLight.height, data.length * 0.5 + skidLight.behind),
	})
	anchorCache[kartId] = anchors
	return anchors
end

function KartGfxMath.newSkidLatch(): SkidLatch
	return { accumulating = false, accumTime = 0, heldTier = 0, tailTime = 0, tailLevel = 0 }
end

local function isAccumulating(skidState: string): boolean
	return skidState == "SKID_ACCUMULATE_LEFT" or skidState == "SKID_ACCUMULATE_RIGHT"
end

local function isShowGfx(skidState: string): boolean
	return skidState == "SKID_SHOW_GFX_LEFT" or skidState == "SKID_SHOW_GFX_RIGHT"
end

-- Skidding::updateGraphics from replicated state alone. STK keeps the released bonus level on screen
-- while its speed increase is active and for at most 1 s (m_skid_bonus_end_ticks); the sim zeroes
-- the tier one tick after release, so the level is latched here.
function KartGfxMath.skidGfxStep(latch: SkidLatch, skidState: string, skidTier: number, dt: number): SkidGfx
	latch.tailTime = math.max(0, latch.tailTime - dt)
	local accumulating = isAccumulating(skidState)
	if accumulating then
		if not latch.accumulating then
			latch.accumTime = 0
			latch.heldTier = 0
		else
			latch.accumTime += dt
		end
		latch.heldTier = skidTier
	elseif latch.accumulating and isShowGfx(skidState) then
		local released = math.max(latch.heldTier, skidTier)
		if released >= 1 then
			latch.tailLevel = released
			latch.tailTime = KartGfxConfig.SKID_BONUS_GFX_TIME
		end
	end
	latch.accumulating = accumulating
	if skidState == "SKID_BREAK" then
		latch.tailTime = 0
	end

	local jumping = accumulating and latch.accumTime < KartGfxConfig.GRAPHICAL_JUMP_TIME
	local level = if accumulating then skidTier else 0
	if latch.tailTime > 0 then
		level = latch.tailLevel
	end

	local emitting = level >= 1 or (accumulating and not jumping)
	return {
		emitting = emitting,
		level = level,
		lightLevel = if level >= 1 then math.min(level, 2) else 0,
		jumping = jumping,
	}
end

function KartGfxMath.skidKindName(level: number): string
	if level >= 2 then
		return "skid2"
	elseif level == 1 then
		return "skid1"
	end
	return "skid0"
end

-- kart.cpp:L3305-L3316 and KartGFX::updateNitroGraphics (kart_gfx.cpp:L460-L494)
function KartGfxMath.nitroRates(nitroActive: boolean, speed: number, engineMaxSpeed: number): (number, number)
	if not nitroActive or engineMaxSpeed <= 0 then
		return 0, 0
	end
	local frac = math.min(math.abs(speed) / engineMaxSpeed, 1)
	if frac <= 0 then
		return 0, 0
	end
	local flame = KartGfxConfig.kinds.nitro
	local smoke = KartGfxConfig.kinds.nitroSmoke
	return flame.rateMin + frac * (flame.rateMax - flame.rateMin),
		smoke.rateMin + frac * (smoke.rateMax - smoke.rateMin)
end

-- STK never stops the exhaust (kart_gfx.cpp:L490-L492, relative rate 1 = the maximum). It is held back here while
-- the nitro flame, zipper fire or charged drift sparks are showing, so the boost effect reads on its own.
function KartGfxMath.exhaustRate(flameRate: number, zipperRate: number, skidLevel: number): number
	if flameRate > 0 or zipperRate >= 1 or skidLevel >= 1 then
		return 0
	end
	return KartGfxConfig.kinds.exhaust.rateMax
end

-- Zipper fire: set to 800/s when triggered, decaying 800/s per second (zipper_fire.xml),
-- and held at 9/s while a slipstream bonus is ready.
function KartGfxMath.zipperRate(previous: number, dt: number, triggered: boolean, slipstreamReady: boolean): number
	local rate: number
	if triggered then
		rate = KartGfxConfig.ZIPPER_RATE
	else
		rate = math.max(0, previous - KartGfxConfig.kinds.zipper.decayRate * dt)
	end
	if slipstreamReady then
		rate = math.max(rate, KartGfxConfig.SLIPSTREAM_READY_ZIPPER_RATE)
	end
	return rate
end

-- KartGFX::addEffect (kart_gfx.cpp:L173-L181): particles 0 = none; 1 = important effects on
-- non-AI karts only; 2 = everything.
function KartGfxMath.isEffectEnabled(kindName: string, particlesLevel: number, isAI: boolean): boolean
	if particlesLevel < 1 then
		return false
	end
	if particlesLevel < 2 then
		return KartGfxConfig.kinds[kindName].important and not isAI
	end
	return true
end

local function smoothstep(x: number): number
	local t = math.clamp(x, 0, 1)
	return t * t * (3 - 2 * t)
end

function KartGfxMath.particleAlpha(lifeFraction: number): number
	return smoothstep((1 - lifeFraction) / KartGfxConfig.ALPHA_FADE_SPAN)
end

function KartGfxMath.particleCurves(kindName: string): ParticleCurves
	local def: ParticleKind = KartGfxConfig.kinds[kindName]
	-- STK emitter space is +Z forward; Roblox kart space is -Z forward.
	local velocity = Math3D.vec3(def.velocity[1], def.velocity[2], -def.velocity[3])
	local speed = Math3D.len(velocity) * 1000

	local sizeMid = (def.sizeMin + def.sizeMax) * 0.5
	local sizeEnvelope = (def.sizeMax - def.sizeMin) * 0.5

	local fadeStart = 1 - KartGfxConfig.ALPHA_FADE_SPAN
	local transparency = { { 0, 0 } }
	for step = 0, 4 do
		local t = fadeStart + KartGfxConfig.ALPHA_FADE_SPAN * step / 4
		local alpha = if step == 4 then 0 else KartGfxMath.particleAlpha(t)
		table.insert(transparency, { if step == 4 then 1 else t, 1 - alpha })
	end
	local opacity = def.opacity or 1
	for _, key in transparency do
		key[2] = 1 - (1 - key[2]) * opacity
	end

	return {
		lifetimeMin = def.lifetimeMinMs / 1000,
		lifetimeMax = def.lifetimeMaxMs / 1000,
		speed = speed,
		direction = Math3D.normalize(velocity),
		spreadDeg = def.spreadDeg * 0.5,
		size = {
			{ 0, sizeMid, sizeEnvelope },
			{ 1, sizeMid * def.sizeIncrease, sizeEnvelope * def.sizeIncrease },
		},
		transparency = transparency,
		color = {
			{ 0, def.colorMin[1], def.colorMin[2], def.colorMin[3] },
			{ 1, def.colorMax[1], def.colorMax[2], def.colorMax[3] },
		},
	}
end

return table.freeze(KartGfxMath)
