--!strict
-- src/client/items/FlyableHitFx.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Flyable destruction VFX/SFX at the hit point.
-- ported from src/graphics/explosion.cpp:L37-L110, src/graphics/stk_particle.cpp:L59-L83, L347, L533-L534,
-- src/items/flyable.cpp:L631-L637, src/items/bowling.cpp:L188-L198 and data/gfx/explosion_cake.xml (STK 1.5)
-- Texture: stk-assets textures/explode.png (MiniBjorn, CC-BY-SA 3.0; assets/CREDITS.md)

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Flyable = require(Shared.sim.Flyable)
local SfxPlayer = require("../SfxPlayer")
local Units = require(Shared.Units)

-- data/gfx/explosion_cake.xml
local EXPLOSION = table.freeze({
	TEXTURE = "rbxassetid://97263948438627",
	EMITTER_RADIUS_M = 0.3,
	SPEED_MPS = 3.5, -- velocity y="0.0035" m/ms
	SPREAD_DEG = 180.0,
	RATE_PER_SEC = 500.0, -- midpoint of rate min="400" max="600"
	BURST_SEC = 0.1, -- explosion.cpp:L43
	LIFETIME_MIN_SEC = 1.0,
	LIFETIME_MAX_SEC = 1.2,
	SIZE_MIN_M = 0.6,
	SIZE_MAX_M = 0.85,
	END_SIZE_FACTOR = 0.6, -- x-increase-factor: size mixes to initial * factor (stk_particle.cpp:L347)
	FADE_START_AGE = 0.65, -- alpha = smoothstep(0, 0.35, 1 - age) (stk_particle.cpp:L533-L534)
	KEEP_ALIVE_SEC = 2.1, -- 0.1 s emission + m_explosion_ticks 2 s (explosion.cpp:L42-L43, L104)
})

-- Prediction replays can re-run the same destruction; one effect per flyable id inside this window
local REPLAY_WINDOW_SEC = 3.0

export type Controller = {
	folder: Folder,
	lastSeenById: { [number]: number },
}

local FlyableHitFx = {}

local function makeSizeSequence(): NumberSequence
	local mean = 0.5 * (EXPLOSION.SIZE_MIN_M + EXPLOSION.SIZE_MAX_M)
	local spread = 0.5 * (EXPLOSION.SIZE_MAX_M - EXPLOSION.SIZE_MIN_M)
	local factor = EXPLOSION.END_SIZE_FACTOR
	return NumberSequence.new({
		NumberSequenceKeypoint.new(0, Units.metersToStuds(mean), Units.metersToStuds(spread)),
		NumberSequenceKeypoint.new(1, Units.metersToStuds(mean * factor), Units.metersToStuds(spread * factor)),
	})
end

local function makeFadeSequence(): NumberSequence
	local fadeStart = EXPLOSION.FADE_START_AGE
	return NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(fadeStart, 0),
		NumberSequenceKeypoint.new(0.5 * (fadeStart + 1), 0.5),
		NumberSequenceKeypoint.new(1, 1),
	})
end

local function spawnBurst(holder: BasePart, particleMultiplier: number)
	local count = math.floor(EXPLOSION.RATE_PER_SEC * EXPLOSION.BURST_SEC * math.clamp(particleMultiplier, 0, 1))
	if count <= 0 then
		return
	end
	local emitter = Instance.new("ParticleEmitter")
	emitter.Name = "ExplosionCake"
	emitter.Texture = EXPLOSION.TEXTURE
	emitter.Enabled = false
	emitter.Rate = 0
	emitter.Shape = Enum.ParticleEmitterShape.Sphere
	emitter.ShapeStyle = Enum.ParticleEmitterShapeStyle.Volume
	emitter.SpreadAngle = Vector2.new(EXPLOSION.SPREAD_DEG, EXPLOSION.SPREAD_DEG)
	emitter.Speed = NumberRange.new(Units.metersToStuds(EXPLOSION.SPEED_MPS))
	emitter.Lifetime = NumberRange.new(EXPLOSION.LIFETIME_MIN_SEC, EXPLOSION.LIFETIME_MAX_SEC)
	emitter.Size = makeSizeSequence()
	emitter.Transparency = makeFadeSequence()
	emitter.Color = ColorSequence.new(Color3.new(1, 1, 1))
	emitter.LightEmission = 1 -- additive material (textures/materials.xml explode.png)
	emitter.LightInfluence = 0
	emitter.Parent = holder
	emitter:Emit(count)
end

function FlyableHitFx.create(): Controller
	local existing = Workspace:FindFirstChild("LocalFlyableFx")
	if existing then
		existing:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "LocalFlyableFx"
	folder.Parent = Workspace
	return { folder = folder, lastSeenById = {} }
end

function FlyableHitFx.clear(ctrl: Controller)
	table.clear(ctrl.lastSeenById)
	ctrl.folder:ClearAllChildren()
end

-- Consumes and empties the destruction events queued by Flyable.step
function FlyableHitFx.consume(
	ctrl: Controller,
	effects: { Flyable.CancelEffect },
	sfxPlayer: SfxPlayer.Player,
	particleMultiplier: number,
	nowSec: number
)
	for _, effect in effects do
		local lastSeen = ctrl.lastSeenById[effect.id]
		ctrl.lastSeenById[effect.id] = nowSec
		if lastSeen ~= nil and nowSec - lastSeen < REPLAY_WINDOW_SEC then
			continue
		end

		local diameter = Units.metersToStuds(2 * EXPLOSION.EMITTER_RADIUS_M)
		local holder = Instance.new("Part")
		holder.Name = string.format("HitFx_%d_%s", effect.id, effect.kind)
		holder.Anchored = true
		holder.CanCollide = false
		holder.CanTouch = false
		holder.CanQuery = false
		holder.CastShadow = false
		holder.Massless = true
		holder.Transparency = 1
		holder.Size = Vector3.new(diameter, diameter, diameter)
		holder.Position = Vector3.new(
			Units.metersToStuds(effect.pos.x),
			Units.metersToStuds(effect.pos.y),
			Units.metersToStuds(-effect.pos.z)
		)
		holder.Parent = ctrl.folder

		-- Bowling only plays a HitSFX; cake and basketball spawn the particle explosion
		if effect.kind == "cake" or effect.kind == "rubber_ball" then
			spawnBurst(holder, particleMultiplier)
		end
		if effect.sfxId ~= nil then
			SfxPlayer.playOneShot(sfxPlayer, effect.sfxId, holder, 1.0)
		end

		task.delay(EXPLOSION.KEEP_ALIVE_SEC, function()
			holder:Destroy()
		end)
	end
	table.clear(effects)
end

return table.freeze(FlyableHitFx)
