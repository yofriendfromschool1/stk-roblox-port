--!strict
-- src/shared/addons/AddonAppearance.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Applies a resolved AddonVisualPlan to a hydrated add-on MeshPart. SurfaceAppearance map properties (ColorMap,
-- AlphaMode ...) need Plugin capability, so a runtime Script never writes them: an alpha cutout carries a
-- SurfaceAppearance serialized offline in the .rbxmx placeholder (addon_sync.py) which is reparented as-is, and an
-- opaque mesh keeps MeshPart.TextureID. Origin: Open Kart add-on pipeline; no STK source.

local AddonVisualPlan = require("./AddonVisualPlan")

local AddonAppearance = {}

-- Returns true when an Image (SurfaceAppearance ColorMap or TextureID) now covers the mesh.
function AddonAppearance.apply(mesh: any, plan: AddonVisualPlan.Plan, preBaked: any?): boolean
	mesh.DoubleSided = plan.doubleSided
	if preBaked ~= nil then
		preBaked.Parent = mesh
		return true -- its ColorMap overrides TextureID, so TextureID stays untouched
	end
	if plan.imageUrl ~= "" then
		mesh.TextureID = plan.imageUrl
		if plan.vertexColors then
			mesh.Color = Color3.new(1, 1, 1) -- the mesh's own colours multiply the texture, unchanged
		end
		return true
	end
	local flat = plan.flat
	if flat ~= nil then
		mesh.Color = Color3.fromRGB(flat.r, flat.g, flat.b)
	end
	return false
end

-- Applies a resolved AddonVisualPlan to a hydrated add-on kart MeshPart.
-- Preserves TextureID when an Image is resolved; otherwise applies vertex-color white or flat RGB tint.
-- Optional `color3` / `smoothMaterial` let headless Lune tests supply stand-ins for Roblox globals.
function AddonAppearance.applyKart(mesh: any, plan: AddonVisualPlan.Plan, color3: any?, smoothMaterial: any?): boolean
	mesh.TextureID = plan.imageUrl
	if plan.imageUrl ~= "" then
		return true
	end
	local c3 = color3 or Color3
	local mat = if smoothMaterial ~= nil then smoothMaterial else Enum.Material.SmoothPlastic
	if plan.vertexColors then
		mesh.Color = c3.new(1, 1, 1)
		mesh.Material = mat
		return false
	end
	local flat = plan.flat
	if flat ~= nil then
		mesh.Color = c3.fromRGB(flat.r, flat.g, flat.b)
		mesh.Material = mat
	end
	return false
end

return table.freeze(AddonAppearance)
