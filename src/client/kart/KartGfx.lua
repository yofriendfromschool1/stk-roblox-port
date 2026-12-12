--!strict
-- src/client/kart/KartGfx.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_gfx.cpp:L56-L129, L255-L287, L460-L510,
-- src/karts/skidding.cpp:L264-L312, src/graphics/skid_marks.cpp:L96-L231,
-- src/physics/btKart.cpp:L366-L409 (STK 1.5)
-- Roblox instances for one kart's skid sparks, nitro flame and smoke, zipper fire, lights and
-- skid marks. All numbers come from the shared KartGfx* / SkidMarkMath modules.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local KartGfxConfig = require(Shared.kart.KartGfxConfig)
local KartGfxMath = require(Shared.kart.KartGfxMath)
local KartTuning = require(Shared.KartTuning)
local SkidMarkMath = require(Shared.kart.SkidMarkMath)
local Units = require(Shared.Units)
local VfxAssets = require(Shared.vfx.VfxAssets)
local SkidMarks = require("./SkidMarks")

export type Raycast = (origin: Vector3, direction: Vector3, length: number) -> (Vector3?, Vector3?)

export type FrameInput = {
	speed: number,
	engineMaxSpeed: number,
	skidState: string,
	skidTier: number,
	nitroActive: boolean,
	wheelsOnGround: boolean,
	bubblegumStuck: boolean?, -- forces skid marks on while true (kart.cpp:L3379-L3386)
	bubblegumNolok: boolean?,
	numKarts: number,
	zipperTriggered: boolean,
	slipstreamReady: boolean,
	raycast: Raycast?, -- track surfaces only
}

type BoxEmitter = {
	part: Part,
	localCf: CFrame,
	emitter: ParticleEmitter,
}

export type KartGfx = {
	model: Model,
	anchors: KartGfxMath.KartAnchors,
	latch: KartGfxMath.SkidLatch,
	skidEmitters: { ParticleEmitter },
	skidKind: string,
	flameEmitters: { ParticleEmitter },
	smoke: { BoxEmitter },
	exhaust: { BoxEmitter },
	zipper: BoxEmitter,
	zipperRate: number,
	nitroLight: PointLight,
	skidLight: PointLight,
	skidMarks: SkidMarks.SkidMarks,
}

local KartGfx = {}

local function toVector3(v: { x: number, y: number, z: number }): Vector3
	return Vector3.new(Units.metersToStuds(v.x), Units.metersToStuds(v.y), Units.metersToStuds(v.z))
end

local function applyKind(emitter: ParticleEmitter, kindName: string)
	local def = KartGfxConfig.kinds[kindName]
	local curves = KartGfxMath.particleCurves(kindName)

	local size = {}
	for _, key in curves.size do
		table.insert(size, NumberSequenceKeypoint.new(key[1], Units.metersToStuds(key[2]), Units.metersToStuds(key[3])))
	end
	local transparency = {}
	for _, key in curves.transparency do
		table.insert(transparency, NumberSequenceKeypoint.new(key[1], key[2]))
	end
	local color = {}
	for _, key in curves.color do
		table.insert(color, ColorSequenceKeypoint.new(key[1], Color3.fromRGB(key[2], key[3], key[4])))
	end

	emitter.Texture = if string.sub(def.texture, 1, 11) == "rbxasset://"
		then def.texture
		else VfxAssets.get(def.texture)
	emitter.Lifetime = NumberRange.new(curves.lifetimeMin, curves.lifetimeMax)
	emitter.Speed = NumberRange.new(Units.metersToStuds(curves.speed))
	emitter.SpreadAngle = Vector2.new(curves.spreadDeg, curves.spreadDeg)
	emitter.Size = NumberSequence.new(size)
	emitter.Transparency = NumberSequence.new(transparency)
	emitter.Color = ColorSequence.new(color)
	emitter.LightEmission = if def.additive then 1 else 0
end

local function newEmitter(name: string, kindName: string, parent: Instance): ParticleEmitter
	local emitter = Instance.new("ParticleEmitter")
	emitter.Name = name
	emitter.Enabled = false
	emitter.Rate = 0
	emitter.LightInfluence = 0
	emitter.EmissionDirection = Enum.NormalId.Front
	emitter.Rotation = NumberRange.new(0)
	emitter.RotSpeed = NumberRange.new(0)
	emitter.Drag = 0
	emitter.Acceleration = Vector3.zero
	emitter.VelocityInheritance = 0
	emitter.LockedToPart = false
	applyKind(emitter, kindName)
	emitter.Parent = parent
	return emitter
end

-- Frame whose LookVector (the Front face) is the particle velocity of `kindName`.
local function emitterFrame(position: Vector3, kindName: string): CFrame
	local direction = KartGfxMath.particleCurves(kindName).direction
	return CFrame.lookAt(position, position + Vector3.new(direction.x, direction.y, direction.z))
end

function KartGfx.create(model: Model, chassisRoot: BasePart, chassisLocalCf: CFrame, kartId: string): KartGfx
	local anchors = KartGfxMath.anchorsFor(kartId)

	local function attachment(name: string, kartSpaceCf: CFrame): Attachment
		local att = Instance.new("Attachment")
		att.Name = name
		att.CFrame = chassisLocalCf:ToObjectSpace(kartSpaceCf)
		att.Parent = chassisRoot
		return att
	end

	local skidEmitters = {}
	for i, anchor in { anchors.skidLeft, anchors.skidRight } do
		local side = if i == 1 then "Left" else "Right"
		local att = attachment("GfxSkid" .. side, emitterFrame(toVector3(anchor), "skid0"))
		table.insert(skidEmitters, newEmitter("SkidSparks" .. side, "skid0", att))
	end

	local flameEmitters = {}
	for i, anchor in anchors.nitroFlame do
		local att = attachment("GfxNitro" .. i, emitterFrame(toVector3(anchor), "nitro"))
		table.insert(flameEmitters, newEmitter("NitroFlame" .. i, "nitro", att))
	end

	-- Box emitters need a volume, so they sit on invisible parts placed every frame.
	local function boxEmitter(name: string, kindName: string, anchor: { x: number, y: number, z: number }): BoxEmitter
		local box = assert(KartGfxConfig.kinds[kindName].box, "box emitter kind expected")
		local part = Instance.new("Part")
		part.Name = name
		part.Anchored = true
		part.CanCollide = false
		part.CanTouch = false
		part.CanQuery = false
		part.CastShadow = false
		part.Massless = true
		part.Transparency = 1
		part.Size = Vector3.new(Units.metersToStuds(box[1]), Units.metersToStuds(box[2]), Units.metersToStuds(box[3]))
		local localCf = emitterFrame(toVector3(anchor), kindName)
		part.CFrame = localCf
		part.Parent = model
		return { part = part, localCf = localCf, emitter = newEmitter(name .. "Emitter", kindName, part) }
	end

	local smoke = {}
	for i, anchor in anchors.nitroSmoke do
		table.insert(smoke, boxEmitter("NitroSmoke" .. i, "nitroSmoke", anchor))
	end
	local exhaust = {}
	for i, anchor in anchors.exhaust do
		table.insert(exhaust, boxEmitter("Exhaust" .. i, "exhaust", anchor))
	end
	local zipper = boxEmitter("ZipperFire", "zipper", anchors.zipper)

	local function light(name: string, kind: string, position: Vector3): PointLight
		local def = KartGfxConfig.lights[kind]
		local point = Instance.new("PointLight")
		point.Name = name
		point.Enabled = false
		point.Color = Color3.new(def.color[1], def.color[2], def.color[3])
		point.Range = Units.metersToStuds(def.radius)
		point.Brightness = def.energy * KartGfxConfig.LIGHT_BRIGHTNESS_PER_ENERGY
		point.Parent = attachment(name .. "Anchor", CFrame.new(position))
		return point
	end

	return {
		model = model,
		anchors = anchors,
		latch = KartGfxMath.newSkidLatch(),
		skidEmitters = skidEmitters,
		skidKind = "skid0",
		flameEmitters = flameEmitters,
		smoke = smoke,
		exhaust = exhaust,
		zipper = zipper,
		zipperRate = 0,
		nitroLight = light("NitroLight", "nitro", toVector3(anchors.nitroLight)),
		skidLight = light("SkidLight", "skid1", toVector3(anchors.skidLight)),
		skidMarks = SkidMarks.create(),
	}
end

local function setEmitter(emitter: ParticleEmitter, rate: number, allowed: boolean)
	local enabled = allowed and rate >= 1
	if enabled and emitter.Rate ~= rate then
		emitter.Rate = rate
	end
	emitter.Enabled = enabled
end

-- Rear wheel contact points, raycast along the kart's down axis (btKart::getVisualContactPoint).
local function wheelContacts(
	gfx: KartGfx,
	kartOriginCf: CFrame,
	raycast: Raycast
): { left: Vector3, right: Vector3, normal: Vector3 }?
	local suspension = KartTuning.suspension
	local length = Units.metersToStuds(suspension.rest + suspension.travel + SkidMarkMath.RAY_EXTRA)
	local down = -kartOriginCf.UpVector
	local function cast(wheel: { x: number, y: number, z: number }): (Vector3?, Vector3?)
		local source = Vector3.new(
			Units.metersToStuds(wheel.x),
			Units.metersToStuds(wheel.y),
			Units.metersToStuds(wheel.z * SkidMarkMath.RAY_WHEEL_Z_SCALE)
		)
		-- Start a suspension rest length above the hub so a compressed wheel cannot start below ground.
		local origin = kartOriginCf:PointToWorldSpace(source) - down * Units.metersToStuds(suspension.rest)
		return raycast(origin, down, length + Units.metersToStuds(suspension.rest))
	end
	local left, leftNormal = cast(gfx.anchors.rearLeftWheel)
	local right, rightNormal = cast(gfx.anchors.rearRightWheel)
	if left == nil or right == nil or leftNormal == nil or rightNormal == nil then
		return nil
	end
	local normal = leftNormal + rightNormal
	if normal.Magnitude < 1e-3 then
		return nil
	end
	return { left = left, right = right, normal = normal.Unit }
end

function KartGfx.update(gfx: KartGfx, kartOriginCf: CFrame, input: FrameInput, dt: number)
	local particlesAttr = gfx.model:GetAttribute("OpenKartParticlesLevel")
	local particles = if typeof(particlesAttr) == "number" then particlesAttr else 2
	local isAI = gfx.model:GetAttribute("OpenKartIsAI") == true
	local dynamicLights = gfx.model:GetAttribute("OpenKartDynamicLights") ~= false

	for _, box in gfx.smoke do
		box.part.CFrame = kartOriginCf * box.localCf
	end
	for _, box in gfx.exhaust do
		box.part.CFrame = kartOriginCf * box.localCf
	end
	gfx.zipper.part.CFrame = kartOriginCf * gfx.zipper.localCf

	-- Skid sparks: one emitter per rear wheel whose particle kind follows the bonus level.
	local skid = KartGfxMath.skidGfxStep(gfx.latch, input.skidState, input.skidTier, dt)
	local kindName = KartGfxMath.skidKindName(skid.level)
	if skid.emitting and kindName ~= gfx.skidKind then
		gfx.skidKind = kindName
		for _, emitter in gfx.skidEmitters do
			applyKind(emitter, kindName)
		end
	end
	local skidAllowed = skid.emitting and KartGfxMath.isEffectEnabled(kindName, particles, isAI)
	for _, emitter in gfx.skidEmitters do
		setEmitter(emitter, KartGfxConfig.kinds[gfx.skidKind].rateMin, skidAllowed)
	end

	local skidLightOn = dynamicLights and skid.lightLevel > 0
	if skidLightOn then
		local def = KartGfxConfig.lights[if skid.lightLevel >= 2 then "skid2" else "skid1"]
		gfx.skidLight.Color = Color3.new(def.color[1], def.color[2], def.color[3])
		gfx.skidLight.Range = Units.metersToStuds(def.radius)
		gfx.skidLight.Brightness = def.energy * KartGfxConfig.LIGHT_BRIGHTNESS_PER_ENERGY
	end
	gfx.skidLight.Enabled = skidLightOn

	-- Nitro flame and smoke
	local flameRate, smokeRate = KartGfxMath.nitroRates(input.nitroActive, input.speed, input.engineMaxSpeed)
	local flameAllowed = KartGfxMath.isEffectEnabled("nitro", particles, isAI)
	for _, emitter in gfx.flameEmitters do
		setEmitter(emitter, flameRate, flameAllowed)
	end
	local smokeAllowed = KartGfxMath.isEffectEnabled("nitroSmoke", particles, isAI)
	for _, box in gfx.smoke do
		setEmitter(box.emitter, smokeRate, smokeAllowed)
	end
	gfx.nitroLight.Enabled = dynamicLights and flameRate > 0

	gfx.zipperRate = KartGfxMath.zipperRate(gfx.zipperRate, dt, input.zipperTriggered, input.slipstreamReady)
	setEmitter(gfx.zipper.emitter, gfx.zipperRate, KartGfxMath.isEffectEnabled("zipper", particles, isAI))

	local exhaustRate = KartGfxMath.exhaustRate(flameRate, gfx.zipperRate, skid.level)
	local exhaustAllowed = KartGfxMath.isEffectEnabled("exhaust", particles, isAI)
	for _, box in gfx.exhaust do
		setEmitter(box.emitter, exhaustRate, exhaustAllowed)
	end

	-- Skid marks are drawn at every graphics level (kart.cpp:L3030-L3034, L3371-L3386).
	local contacts = nil
	local raycast = input.raycast
	if
		raycast ~= nil
		and not gfx.anchors.wheelless
		and SkidMarkMath.isSkidding(input.skidState, input.wheelsOnGround, skid.jumping, input.bubblegumStuck)
	then
		contacts = wheelContacts(gfx, kartOriginCf, raycast)
	end
	SkidMarks.update(
		gfx.skidMarks,
		contacts,
		input.numKarts,
		SkidMarkMath.markColor(input.bubblegumStuck == true, input.bubblegumNolok == true)
	)
end

-- Stops every effect and removes the skid marks, keeping the instances for reuse.
function KartGfx.reset(gfx: KartGfx)
	gfx.latch = KartGfxMath.newSkidLatch()
	gfx.zipperRate = 0
	for _, emitter in gfx.skidEmitters do
		emitter.Enabled = false
		emitter:Clear()
	end
	for _, emitter in gfx.flameEmitters do
		emitter.Enabled = false
		emitter:Clear()
	end
	for _, box in gfx.smoke do
		box.emitter.Enabled = false
		box.emitter:Clear()
	end
	for _, box in gfx.exhaust do
		box.emitter.Enabled = false
		box.emitter:Clear()
	end
	gfx.zipper.emitter.Enabled = false
	gfx.zipper.emitter:Clear()
	gfx.nitroLight.Enabled = false
	gfx.skidLight.Enabled = false
	SkidMarks.clear(gfx.skidMarks)
end

-- Emitters and lights live inside the kart model; only the world-space marks need explicit removal.
function KartGfx.destroy(gfx: KartGfx)
	SkidMarks.clear(gfx.skidMarks)
end

return table.freeze(KartGfx)
