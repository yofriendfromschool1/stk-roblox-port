--!strict
-- src/client/kart/SlipstreamVfx.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/slip_stream.cpp:L84-L138, L283-L415, L560-L658 (STK 1.5)
-- The STK airflow funnel and bonus cone as 14 curved-surface Beam strips each. The Beams and
-- their world-space Attachments are created once per kart and only re-posed afterwards.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Math3D = require(Shared.sim.Math3D)
local SlipstreamVfxMath = require(Shared.kart.SlipstreamVfxMath)
local Units = require(Shared.Units)
local VfxAssets = require(Shared.vfx.VfxAssets)

type Strip = {
	a0: Attachment,
	a1: Attachment,
	beam: Beam,
}

type Funnel = {
	strips: { Strip },
	offset: number,
	texture: string,
	alphaStep: number,
	visible: boolean,
}

export type SlipstreamVfxInstance = {
	stream: Funnel,
	bonus: Funnel,
	lastPosition: Vector3?,
	travel: Vector3?,
}

local SlipstreamVfx = {}

local ATTACHMENT_NAME = "OpenKartSlipstream"
local ALPHA_STEPS = 32
local MIN_TRAVEL = 0.02 -- studs moved before the travel direction is refreshed

local function newFunnel(): Funnel
	return { strips = {}, offset = 0, texture = "", alphaStep = -1, visible = false }
end

local function newStrip(): Strip
	local a0 = Instance.new("Attachment")
	a0.Name = ATTACHMENT_NAME
	a0.Parent = Workspace.Terrain
	local a1 = Instance.new("Attachment")
	a1.Name = ATTACHMENT_NAME
	a1.Parent = Workspace.Terrain

	local beam = Instance.new("Beam")
	beam.Name = "SlipstreamBeam"
	beam.Enabled = false
	beam.Attachment0 = a0
	beam.Attachment1 = a1
	beam.FaceCamera = false
	beam.CurveSize0 = 0
	beam.CurveSize1 = 0
	beam.TextureMode = Enum.TextureMode.Stretch
	beam.TextureLength = 1
	beam.TextureSpeed = 0 -- scrolled by SetTextureOffset so speed changes never jump
	beam.LightEmission = 1 -- additive (textures/materials.xml)
	beam.LightInfluence = 0
	beam.Color = ColorSequence.new(Color3.new(1, 1, 1))
	beam.Parent = a0

	return { a0 = a0, a1 = a1, beam = beam }
end

local function toVector3(v: Math3D.Vec3): Vector3
	return Vector3.new(v.x, v.y, v.z)
end

local function hide(funnel: Funnel)
	if funnel.visible then
		for _, strip in funnel.strips do
			strip.beam.Enabled = false
		end
		funnel.visible = false
	end
end

local function show(
	funnel: Funnel,
	geometry: { SlipstreamVfxMath.FunnelStrip },
	layer: SlipstreamVfxMath.SlipstreamLayer,
	dt: number
)
	if #funnel.strips == 0 then
		for _ = 1, #geometry do
			table.insert(funnel.strips, newStrip())
		end
	end

	funnel.offset = SlipstreamVfxMath.advanceScroll(funnel.offset, layer.uvSpeed, dt)

	local alphaStep = math.round(layer.alpha * ALPHA_STEPS)
	local retexture = funnel.texture ~= layer.texture
	local refade = funnel.alphaStep ~= alphaStep
	local transparency: NumberSequence? = nil
	if refade then
		-- Ring alpha {0, 1, 0} times the layer alpha
		transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(0.5, 1 - alphaStep / ALPHA_STEPS),
			NumberSequenceKeypoint.new(1, 1),
		})
	end
	funnel.texture = layer.texture
	funnel.alphaStep = alphaStep

	for i, strip in funnel.strips do
		local g = geometry[i]
		local p0, p1 = toVector3(g.p0), toVector3(g.p1)
		local axis = p1 - p0
		if axis.Magnitude < 1e-3 then
			strip.beam.Enabled = false
			continue
		end
		-- Attachment up (Y) is the Beam's width direction: the ring tangent.
		local tangent = toVector3(g.tangent)
		strip.a0.WorldCFrame = CFrame.fromMatrix(p0, axis.Unit, tangent)
		strip.a1.WorldCFrame = CFrame.fromMatrix(p1, axis.Unit, tangent)
		local beam = strip.beam
		beam.Width0 = Units.metersToStuds(g.width0)
		beam.Width1 = Units.metersToStuds(g.width1)
		if retexture then
			beam.Texture = VfxAssets.get(layer.texture)
		end
		if transparency then
			beam.Transparency = transparency
		end
		beam:SetTextureOffset(funnel.offset)
		beam.Enabled = true
	end
	funnel.visible = true
end

function SlipstreamVfx.create(): SlipstreamVfxInstance
	return { stream = newFunnel(), bonus = newFunnel(), lastPosition = nil, travel = nil }
end

-- Positions in `input` and `kartOriginCf` are world space (1 stud = 1 m).
function SlipstreamVfx.update(
	vfx: SlipstreamVfxInstance,
	kartOriginCf: CFrame,
	input: SlipstreamVfxMath.SlipstreamVfxInput?,
	dt: number
)
	local position = kartOriginCf.Position
	local last = vfx.lastPosition
	if last == nil then
		vfx.lastPosition = position
	elseif (position - last).Magnitude >= MIN_TRAVEL then
		vfx.travel = position - last
		vfx.lastPosition = position
	end

	local params = SlipstreamVfxMath.evaluate(input)
	local origin = Math3D.vec3(position.X, position.Y, position.Z)

	local target = if input then input.targetPosition else nil
	if params.stream.visible and target then
		show(vfx.stream, SlipstreamVfxMath.funnelStrips(origin, target), params.stream, dt)
	else
		hide(vfx.stream)
	end

	if params.bonus.visible then
		local travel = vfx.travel or kartOriginCf.LookVector
		local strips = SlipstreamVfxMath.bonusFunnelStrips(origin, Math3D.vec3(travel.X, travel.Y, travel.Z))
		show(vfx.bonus, strips, params.bonus, dt)
	else
		hide(vfx.bonus)
	end
end

-- Releases every Beam and Attachment. The instance stays usable and rebuilds them on demand.
function SlipstreamVfx.destroy(vfx: SlipstreamVfxInstance)
	for _, funnel in { vfx.stream, vfx.bonus } do
		for _, strip in funnel.strips do
			strip.a0:Destroy()
			strip.a1:Destroy()
		end
		table.clear(funnel.strips)
		funnel.visible = false
		funnel.texture = ""
		funnel.alphaStep = -1
	end
	vfx.lastPosition = nil
	vfx.travel = nil
end

return table.freeze(SlipstreamVfx)
