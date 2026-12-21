--!strict
-- src/client/kart/InvulnStarsPresentation.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/stars.cpp:L36-L161 (STK 1.5)
-- Pooled 7-star orbiting invulnerability ring rendered as yellow 5-pointed BillboardGui sprites
-- using STK's textures/starparticle.png above each kart model.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local InvulnStarsMath = require(Shared.kart.InvulnStarsMath)
local Units = require(Shared.Units)
local VfxAssets = require(Shared.vfx.VfxAssets)

type StarNode = {
	attachment: Attachment,
	gui: BillboardGui,
	image: ImageLabel,
}

export type InvulnStarsHandle = {
	rootPart: Part,
	stars: { StarNode },
	centerHeightM: number,
	state: InvulnStarsMath.StarsState,
	visible: boolean,
}

local InvulnStarsPresentation = {}

function InvulnStarsPresentation.create(model: Model, centerHeightM: number): InvulnStarsHandle
	local rootPart = Instance.new("Part")
	rootPart.Name = "InvulnStarsRoot"
	rootPart.Size = Vector3.new(0.05, 0.05, 0.05)
	rootPart.Anchored = true
	rootPart.CanCollide = false
	rootPart.CanTouch = false
	rootPart.CanQuery = false
	rootPart.CastShadow = false
	rootPart.Massless = true
	rootPart.Transparency = 1
	rootPart.Parent = model

	local starTex = VfxAssets.get("starparticle.png")
	local stars: { StarNode } = table.create(InvulnStarsMath.STAR_AMOUNT)
	for i = 1, InvulnStarsMath.STAR_AMOUNT do
		local att = Instance.new("Attachment")
		att.Name = "StarAnchor_" .. tostring(i)
		att.Parent = rootPart

		local gui = Instance.new("BillboardGui")
		gui.Name = "InvulnStar_" .. tostring(i)
		gui.Adornee = att
		gui.LightInfluence = 0
		gui.AlwaysOnTop = false
		gui.MaxDistance = 250
		gui.Size = UDim2.fromScale(0.01, 0.01)
		gui.Enabled = false
		gui.Parent = att

		local img = Instance.new("ImageLabel")
		img.Name = "StarSprite"
		img.BackgroundTransparency = 1
		img.BorderSizePixel = 0
		img.Size = UDim2.fromScale(1, 1)
		img.Image = starTex
		img.ScaleType = Enum.ScaleType.Fit
		img.Parent = gui

		stars[i] = {
			attachment = att,
			gui = gui,
			image = img,
		}
	end

	return {
		rootPart = rootPart,
		stars = stars,
		centerHeightM = centerHeightM,
		state = InvulnStarsMath.createState(),
		visible = false,
	}
end

local function hideStars(handle: InvulnStarsHandle)
	if not handle.visible then
		return
	end
	for _, s in handle.stars do
		s.gui.Enabled = false
	end
	handle.visible = false
end

function InvulnStarsPresentation.setHidden(handle: InvulnStarsHandle)
	hideStars(handle)
end

function InvulnStarsPresentation.update(
	handle: InvulnStarsHandle,
	kartOriginCf: CFrame,
	invulnerableTicks: number,
	dt: number,
	hideForCamera: boolean?
)
	local active, remSec, periodSec = InvulnStarsMath.stepState(handle.state, invulnerableTicks, dt)
	if not active or hideForCamera == true then
		hideStars(handle)
		return
	end
	local frame = InvulnStarsMath.evaluate(remSec, periodSec, handle.centerHeightM)
	if not frame.visible then
		hideStars(handle)
		return
	end
	handle.rootPart.CFrame = kartOriginCf
	for i, pose in frame.stars do
		local node = handle.stars[i]
		local sizeStuds = Units.metersToStuds(pose.size)
		node.attachment.Position =
			Vector3.new(Units.metersToStuds(pose.x), Units.metersToStuds(pose.y), Units.metersToStuds(pose.z))
		node.gui.Size = UDim2.fromScale(sizeStuds, sizeStuds)
		node.gui.Enabled = true
	end
	handle.visible = true
end

function InvulnStarsPresentation.reset(handle: InvulnStarsHandle)
	InvulnStarsMath.resetState(handle.state)
	hideStars(handle)
end

return table.freeze(InvulnStarsPresentation)
