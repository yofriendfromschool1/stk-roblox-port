--!strict
-- src/shared/addons/AddonImage.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Decal id -> Image id resolver for add-on thumbnails and mesh textures. Open Cloud "Decal" uploads return a Decal
-- asset id, which ImageLabel.Image / MeshPart.TextureID cannot show; the Image the Decal wraps can. New publishes
-- upload Images directly (tools/stk2rbx/addon_sync.py), so this is the safety net for ids published earlier.
-- The asset loader is injected so Lune can test it without Roblox services.

export type Resolver = {
	cache: { [string]: string },
	load: (assetId: number) -> any?, -- yields; returns the loaded wrapper Instance or nil/error
	textureOf: (wrapper: any) -> string?, -- Decal.Texture of the loaded wrapper, nil when it holds no Decal
	destroy: (wrapper: any) -> (),
}

local AddonImage = {}

function AddonImage.new(
	load: (assetId: number) -> any?,
	textureOf: (wrapper: any) -> string?,
	destroy: (wrapper: any) -> ()
): Resolver
	return { cache = {}, load = load, textureOf = textureOf, destroy = destroy }
end

-- "rbxassetid://<imageId>" for a digits-only asset id (Decal or already an Image); "" for anything else.
function AddonImage.resolve(resolver: Resolver, assetId: any): string
	if type(assetId) ~= "string" or string.match(assetId, "^%d+$") == nil then
		return ""
	end
	local cached = resolver.cache[assetId]
	if cached ~= nil then
		return cached
	end
	local resolved = "rbxassetid://" .. assetId -- an id that is already an Image keeps working
	local ok, wrapper = pcall(resolver.load, tonumber(assetId) :: number)
	if ok and wrapper ~= nil then
		local texture = resolver.textureOf(wrapper)
		if texture ~= nil then
			local imageId = string.match(texture, "(%d+)%s*$")
			if imageId ~= nil then
				resolved = "rbxassetid://" .. imageId
			end
		end
		resolver.destroy(wrapper)
	end
	resolver.cache[assetId] = resolved
	return resolved
end

-- Non-yielding lookup: the resolved "rbxassetid://<imageId>" when this id was resolved before, else nil.
function AddonImage.peek(resolver: Resolver, assetId: any): string?
	if type(assetId) ~= "string" then
		return nil
	end
	return resolver.cache[assetId]
end

-- Digits-only id of the resolved image ("" when none), the form the catalog's iconAssetId uses.
function AddonImage.resolveDigits(resolver: Resolver, assetId: any): string
	return string.match(AddonImage.resolve(resolver, assetId), "(%d+)$") or ""
end

return AddonImage
