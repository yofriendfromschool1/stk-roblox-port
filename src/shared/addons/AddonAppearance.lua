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
		return true
	end
	local flat = plan.flat
	if flat ~= nil then
		mesh.Color = Color3.fromRGB(flat.r, flat.g, flat.b)
	end
	return false
end

return table.freeze(AddonAppearance)
