--!strict
-- src/shared/addons/AddonVisualPlan.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure part of AddonService.hydratePlaceholder: turns a Visuals placeholder's attributes into the appearance a hydrated
-- MeshPart must get (Image url, matte roughness map, flat tint, prop scale). Kept free of Instances so Lune can test it.
-- Origin: Open Kart add-on pipeline (tools/stk2rbx/addon_sync.py writes the attributes read here); no STK source.

local AddonImage = require("./AddonImage")

export type Plan = {
	imageUrl: string, -- "" when the surface has no resolvable Image id
	wantsTexture: boolean,
	roughnessUrl: string?,
	alphaTransparency: boolean,
	transparency: number?, -- extra Part.Transparency of a water surface
	doubleSided: boolean,
	glow: boolean, -- a zipper pad: bright Neon material (STK draws it with the `ziplight` gloss/emission map)
	flat: { r: number, g: number, b: number }?, -- tint used only when imageUrl == ""
	vertexColors: boolean, -- the mesh is vertex-painted: smooth plastic, so no material pattern muddies the colours
	propScale: { x: number, y: number, z: number }?,
}

local AddonVisualPlan = {}

local SKIPPED_ATTRIBUTES: { [string]: boolean } = {
	MeshModelAssetId = true,
	TextureDecalId = true,
	TextureImageId = true,
	TextureName = true,
}

-- Attributes copied onto the hydrated mesh (everything except the asset-id plumbing).
function AddonVisualPlan.isCopiedAttribute(name: string): boolean
	return not SKIPPED_ATTRIBUTES[name]
end

function AddonVisualPlan.build(attrs: { [string]: any }, resolver: AddonImage.Resolver): Plan
	local imageId = attrs.TextureImageId
	local imageUrl = ""
	if type(imageId) == "string" and string.match(imageId, "^%d+$") ~= nil then
		imageUrl = "rbxassetid://" .. imageId -- published as an Image: usable as-is
	else
		imageUrl = AddonImage.resolve(resolver, attrs.TextureDecalId)
	end
	local rough = attrs.RoughnessImageId
	local plan: Plan = {
		imageUrl = imageUrl,
		wantsTexture = type(imageId) == "string" or attrs.TextureDecalId ~= nil,
		roughnessUrl = if type(rough) == "string" and string.match(rough, "^%d+$") ~= nil
			then "rbxassetid://" .. rough
			else nil,
		alphaTransparency = attrs.AlphaMode == 1,
		transparency = if type(attrs.SurfaceTransparency) == "number"
			then math.clamp(attrs.SurfaceTransparency, 0, 1)
			else nil,
		doubleSided = attrs.DoubleSided == true,
		glow = attrs.Zipper == true or attrs.Emissive == true,
		flat = nil,
		vertexColors = attrs.VertexColors == true,
		propScale = nil,
	}
	local r, g, b = attrs.FlatR, attrs.FlatG, attrs.FlatB
	if type(r) == "number" and type(g) == "number" and type(b) == "number" then
		plan.flat = { r = r, g = g, b = b }
	end
	local sx, sy, sz = attrs.PropScaleX, attrs.PropScaleY, attrs.PropScaleZ
	if type(sx) == "number" and type(sy) == "number" and type(sz) == "number" then
		plan.propScale = { x = sx, y = sy, z = sz }
	end
	return plan
end

return AddonVisualPlan
