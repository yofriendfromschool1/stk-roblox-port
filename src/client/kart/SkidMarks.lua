--!strict
-- src/client/kart/SkidMarks.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/skid_marks.cpp:L96-L231, L281-L290 (STK 1.5)
-- Road-aligned skid ribbons under both rear wheels. Each upstream strip is one pooled Trail whose
-- two Attachments follow the wheel contact; a new strip never joins the previous one.

local Workspace = game:GetService("Workspace")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Math3D = require(Shared.sim.Math3D)
local SkidMarkMath = require(Shared.kart.SkidMarkMath)
local VfxAssets = require(Shared.vfx.VfxAssets)

type Strip = {
	a0: Attachment,
	a1: Attachment,
	trail: Trail,
	freeAt: number, -- os.clock() once every segment has faded
	startedAt: number,
}

type Wheel = {
	strips: { Strip },
	current: Strip?,
}

export type SkidMarks = {
	left: Wheel,
	right: Wheel,
}

local SkidMarks = {}

local ATTACHMENT_NAME = "OpenKartSkidMark"

local TRANSPARENCY: NumberSequence = (function()
	local points = {}
	for _, point in SkidMarkMath.fadeKeypoints() do
		table.insert(points, NumberSequenceKeypoint.new(point[1], point[2]))
	end
	return NumberSequence.new(points)
end)()

local colorSequences: { [string]: ColorSequence? } = {}

-- One shared ColorSequence per mark colour (grey, pink, Nolok green).
local function colorFor(color: SkidMarkMath.MarkColor): ColorSequence
	local key = color.r .. "," .. color.g .. "," .. color.b
	local existing = colorSequences[key]
	if existing ~= nil then
		return existing
	end
	local created = ColorSequence.new(Color3.fromRGB(color.r, color.g, color.b))
	colorSequences[key] = created
	return created
end

local function newStrip(): Strip
	local a0 = Instance.new("Attachment")
	a0.Name = ATTACHMENT_NAME
	a0.Parent = Workspace.Terrain
	local a1 = Instance.new("Attachment")
	a1.Name = ATTACHMENT_NAME
	a1.Parent = Workspace.Terrain

	local trail = Instance.new("Trail")
	trail.Name = "SkidMarkTrail"
	trail.Enabled = false
	trail.Attachment0 = a0
	trail.Attachment1 = a1
	trail.Texture = VfxAssets.get("skidmarks_cc0.png")
	trail.TextureMode = Enum.TextureMode.Static
	trail.TextureLength = SkidMarkMath.TEXTURE_LENGTH
	trail.Lifetime = SkidMarkMath.ENGINE_LIFETIME_CAP
	trail.MinLength = 0.05
	trail.FaceCamera = false
	trail.LightEmission = 0
	trail.LightInfluence = 0
	trail.Color = colorFor(SkidMarkMath.GREY_COLOR)
	trail.Transparency = TRANSPARENCY
	trail.Parent = a0

	return { a0 = a0, a1 = a1, trail = trail, freeAt = 0, startedAt = 0 }
end

-- A faded strip is reused first; past the STK budget the oldest strip is taken (L210-L221).
local function acquire(wheel: Wheel, budget: number, now: number): Strip
	local oldest: Strip? = nil
	for _, strip in wheel.strips do
		if strip.freeAt <= now then
			return strip
		end
		if oldest == nil or strip.startedAt < oldest.startedAt then
			oldest = strip
		end
	end
	if #wheel.strips < budget or oldest == nil then
		local strip = newStrip()
		table.insert(wheel.strips, strip)
		return strip
	end
	return oldest
end

local function finish(wheel: Wheel, now: number)
	local strip = wheel.current
	if strip then
		strip.trail.Enabled = false
		strip.freeAt = now + SkidMarkMath.ENGINE_LIFETIME_CAP
		wheel.current = nil
	end
end

local function place(strip: Strip, edges: { Math3D.Vec3 })
	strip.a0.WorldPosition = Vector3.new(edges[1].x, edges[1].y, edges[1].z)
	strip.a1.WorldPosition = Vector3.new(edges[2].x, edges[2].y, edges[2].z)
end

-- A strip keeps the colour it started with; a pooled strip is recoloured when it is reused
-- (skid_marks.cpp:L281-L283).
local function advance(wheel: Wheel, edges: { Math3D.Vec3 }, budget: number, now: number, color: SkidMarkMath.MarkColor)
	local strip = wheel.current
	if strip then
		place(strip, edges)
		return
	end
	local fresh = acquire(wheel, budget, now)
	fresh.trail.Enabled = false
	fresh.trail:Clear()
	fresh.trail.Color = colorFor(color)
	place(fresh, edges)
	fresh.trail.Enabled = true
	fresh.startedAt = now
	fresh.freeAt = math.huge
	wheel.current = fresh
end

function SkidMarks.create(): SkidMarks
	return {
		left = { strips = {}, current = nil },
		right = { strips = {}, current = nil },
	}
end

-- `contacts` are world-space rear wheel contact points; nil ends the current strips.
function SkidMarks.update(
	marks: SkidMarks,
	contacts: { left: Vector3, right: Vector3, normal: Vector3 }?,
	numKarts: number,
	color: SkidMarkMath.MarkColor?
)
	local now = os.clock()
	local edges = nil
	if contacts then
		edges = SkidMarkMath.ribbonEdges(
			Math3D.vec3(contacts.left.X, contacts.left.Y, contacts.left.Z),
			Math3D.vec3(contacts.right.X, contacts.right.Y, contacts.right.Z),
			Math3D.vec3(contacts.normal.X, contacts.normal.Y, contacts.normal.Z)
		)
	end
	if edges == nil then
		finish(marks.left, now)
		finish(marks.right, now)
		return
	end
	local budget = SkidMarkMath.maxStripsPerWheel(numKarts)
	local markColor = color or SkidMarkMath.GREY_COLOR
	advance(marks.left, edges.left, budget, now, markColor)
	advance(marks.right, edges.right, budget, now, markColor)
end

-- Removes every mark (race reset or kart teardown).
function SkidMarks.clear(marks: SkidMarks)
	for _, wheel in { marks.left, marks.right } do
		for _, strip in wheel.strips do
			strip.a0:Destroy()
			strip.a1:Destroy()
		end
		table.clear(wheel.strips)
		wheel.current = nil
	end
end

return table.freeze(SkidMarks)
