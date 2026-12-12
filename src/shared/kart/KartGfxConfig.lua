--!strict
-- src/shared/kart/KartGfxConfig.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gfx/{skid0,skid1,skid2,nitro,nitro-smoke,zipper_fire,kart_exhaust}.xml,
-- src/karts/kart_gfx.cpp:L56-L129, L460-L510, src/karts/skidding.cpp:L264-L312, L536-L581,
-- data/kart_characteristics.xml:L174 (STK 1.5)
-- Particle kinds, kart GFX lights and timing constants. Values are copied verbatim from upstream:
-- lengths in metres, lifetimes in milliseconds, velocity in metres per millisecond (STK space,
-- +Z forward). Blend modes come from textures/materials.xml (rev 18627).

export type ParticleKindName = "skid0" | "skid1" | "skid2" | "nitro" | "nitroSmoke" | "zipper" | "exhaust"

export type ParticleKind = {
	texture: string, -- key in VfxAssets.textures, or a built-in rbxasset:// path
	rateMin: number,
	rateMax: number,
	decayRate: number, -- particles/s lost per second
	lifetimeMinMs: number,
	lifetimeMaxMs: number,
	sizeMin: number,
	sizeMax: number,
	sizeIncrease: number, -- x-increase-factor; STK default 0 (stk_particle.cpp:L49)
	spreadDeg: number,
	velocity: { number }, -- { x, y, z } m/ms
	colorMin: { number },
	colorMax: { number },
	box: { number }?, -- box emitter size; nil for the 3 cm sphere emitters
	additive: boolean,
	important: boolean, -- kart_gfx.cpp:L112-L129
	opacity: number?, -- peak particle opacity on top of the texture alpha; nil means 1
}

local KartGfxConfig = {}

local function kind(def: ParticleKind): ParticleKind
	return table.freeze(def)
end

KartGfxConfig.kinds = table.freeze({
	skid0 = kind({
		texture = "skid-particle1.png",
		rateMin = 200,
		rateMax = 200,
		decayRate = 0,
		lifetimeMinMs = 60,
		lifetimeMaxMs = 70,
		sizeMin = 0.17,
		sizeMax = 0.17,
		sizeIncrease = 0,
		spreadDeg = 25,
		velocity = { 0, 0.008, -0.015 },
		colorMin = { 253, 253, 253 },
		colorMax = { 254, 254, 254 },
		box = nil,
		additive = true,
		important = true,
	}),
	skid1 = kind({
		texture = "skid-particle1.png",
		rateMin = 2000,
		rateMax = 2000,
		decayRate = 0,
		lifetimeMinMs = 60,
		lifetimeMaxMs = 70,
		sizeMin = 0.13,
		sizeMax = 0.13,
		sizeIncrease = 0,
		spreadDeg = 15,
		velocity = { 0, 0.008, -0.015 },
		colorMin = { 254, 254, 254 },
		colorMax = { 255, 255, 255 },
		box = nil,
		additive = true,
		important = true,
	}),
	skid2 = kind({
		texture = "skid-particle2.png",
		rateMin = 2500,
		rateMax = 2500,
		decayRate = 0,
		lifetimeMinMs = 65,
		lifetimeMaxMs = 75,
		sizeMin = 0.17,
		sizeMax = 0.17,
		sizeIncrease = 0,
		spreadDeg = 15,
		velocity = { 0, 0.008, -0.015 },
		colorMin = { 255, 255, 50 },
		colorMax = { 255, 255, 150 },
		box = nil,
		additive = true,
		important = true,
	}),
	nitro = kind({
		texture = "nitro-particle.png",
		rateMin = 600,
		rateMax = 800,
		decayRate = 0,
		lifetimeMinMs = 85,
		lifetimeMaxMs = 120,
		sizeMin = 0.1,
		sizeMax = 0.25,
		sizeIncrease = 1.2,
		spreadDeg = 2,
		velocity = { 0, 0, -0.003 },
		colorMin = { 255, 255, 255 },
		colorMax = { 255, 255, 255 },
		box = { 0.05, 0.05, 0.05 },
		additive = true,
		important = true,
	}),
	nitroSmoke = kind({
		texture = "smoke_nitro_cc0.png",
		rateMin = 500,
		rateMax = 800,
		decayRate = 0,
		lifetimeMinMs = 100,
		lifetimeMaxMs = 150,
		sizeMin = 0.2,
		sizeMax = 0.4,
		sizeIncrease = 0,
		spreadDeg = 30,
		velocity = { 0, 0, -0.006 },
		colorMin = { 255, 255, 255 },
		colorMax = { 255, 255, 255 },
		box = { 0.35, 0.2, 0.2 },
		additive = false,
		important = false,
	}),
	-- data/gfx/kart_exhaust.xml, emitted while driving or idling (kart_gfx.cpp:L124-L129, L490-L492).
	-- Upstream picks each particle's grey at random from black..white; one mid grey and a low opacity stand in
	-- (docs/divergences.md).
	exhaust = kind({
		texture = "rbxasset://textures/particles/smoke_main.dds", -- engine built-in, nothing to upload
		rateMin = 200,
		rateMax = 300,
		decayRate = 0,
		lifetimeMinMs = 10,
		lifetimeMaxMs = 40,
		sizeMin = 0.05,
		sizeMax = 0.1,
		sizeIncrease = 5,
		spreadDeg = 2,
		velocity = { 0, 0.005, -0.01 },
		colorMin = { 128, 128, 128 },
		colorMax = { 128, 128, 128 },
		box = { 0.05, 0.05, 0.1 },
		additive = false,
		important = false,
		opacity = 0.4,
	}),
	zipper = kind({
		texture = "zipper-particle.png",
		rateMin = 800,
		rateMax = 1000,
		decayRate = 800,
		lifetimeMinMs = 100,
		lifetimeMaxMs = 300,
		sizeMin = 0.2,
		sizeMax = 0.4,
		sizeIncrease = 0,
		spreadDeg = 30,
		velocity = { 0, 0.001, -0.003 },
		colorMin = { 255, 255, 255 },
		colorMax = { 255, 255, 255 },
		box = { 0.35, 0.2, 0.2 },
		additive = true,
		important = true,
	}),
}) :: { [string]: ParticleKind }

-- Box emitters span z in [-0.6 - boxZ, -0.6] of emitter space (particle_emitter.cpp:L257-L261).
KartGfxConfig.BOX_Z_OFFSET = 0.6
-- Added to both nitro emitter points, cancelling BOX_Z_OFFSET (kart_gfx.cpp:L101-L106).
KartGfxConfig.NITRO_EMITTER_DELTA_Z = 0.6
KartGfxConfig.SKID_ANCHOR_HEIGHT = 0.05 -- kart_gfx.cpp:L94-L97
KartGfxConfig.SKID_ANCHOR_BEHIND_WHEEL = 0.1 -- kart_gfx.cpp:L94-L97

-- Particle alpha: smoothstep(0, 0.35, 1 - t) (cpu_particle_manager.cpp:L115-L131).
KartGfxConfig.ALPHA_FADE_SPAN = 0.35

KartGfxConfig.GRAPHICAL_JUMP_TIME = 0.4 -- kart_characteristics.xml:L174
KartGfxConfig.SKID_BONUS_GFX_TIME = 1.0 -- skidding.cpp:L563-L568
KartGfxConfig.ZIPPER_RATE = 800 -- kart.cpp:L1849-L1852
KartGfxConfig.SLIPSTREAM_READY_ZIPPER_RATE = 9 -- slip_stream.cpp:L1123-L1124

export type GfxLight = {
	height: number,
	behind: number, -- distance behind half the kart length
	energy: number,
	radius: number,
	color: { number }, -- 0..1
}

-- kart_gfx.cpp:L56-L90: position (0, height, -0.5 * length - behind)
KartGfxConfig.lights = table.freeze({
	nitro = table.freeze({ height = 0.5, behind = 0.05, energy = 0.4, radius = 5, color = { 0.0, 0.4, 1.0 } }),
	skid1 = table.freeze({ height = 0.1, behind = 0.05, energy = 0.3, radius = 3, color = { 1.0, 0.6, 0.0 } }),
	skid2 = table.freeze({ height = 0.1, behind = 0.05, energy = 0.4, radius = 4, color = { 1.0, 0.1, 0.0 } }),
}) :: { [string]: GfxLight }

-- Roblox PointLight.Brightness per unit of STK light energy (engine mapping, see docs/divergences.md).
KartGfxConfig.LIGHT_BRIGHTNESS_PER_ENERGY = 5

return table.freeze(KartGfxConfig)
