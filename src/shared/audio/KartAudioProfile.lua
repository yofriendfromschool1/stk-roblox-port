--!strict
-- src/shared/audio/KartAudioProfile.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_properties.cpp:L101 (default engine_small), L532-L605 (kart.xml <sounds engine> /
-- <skid name>: "large" -> engine_large, "small" -> engine_small, a skid node picks the default or a kart .ogg)
-- and src/karts/kart.cpp:L3054-L3069 (the engine source comes from getEngineSfxType, the skid source only
-- exists when the kart names one) (STK 1.5).
-- Divergence (docs/divergences.md "Per-kart engine and skid sounds"): `engineSound = "none"` is an OpenKart
-- extension for a kart with no engine loop at all; upstream has no silent engine.
-- Pure Luau: resolves which SFX ids a kart's engine and skid loops use (zero Roblox API).

local CatalogData = require("../menu/CatalogData")
local SfxCatalog = require("./SfxCatalog")

export type Profile = {
	engineEnabled: boolean,
	engineSfxId: string,
	skidSfxId: string,
}

local KartAudioProfile = {}

-- Kart ids not in the official roster (add-ons, tests) keep the single engine OpenKart always had.
KartAudioProfile.DEFAULT_ENGINE_SFX = "engine_large"
KartAudioProfile.DEFAULT_SKID_SFX = "skid"

local function isPlayableSfx(id: string): boolean
	local entry = SfxCatalog.get(id)
	return entry ~= nil and entry.assetId ~= ""
end

-- engineSound / skidSound are the kart.xml values emitted by tools/stk2rbx/catalog_emit.py.
function KartAudioProfile.resolve(kartId: string?, engineSound: string?, skidSound: string?): Profile
	local engineEnabled = true
	local engineSfxId = KartAudioProfile.DEFAULT_ENGINE_SFX
	if engineSound == "small" then
		engineSfxId = "engine_small"
	elseif engineSound == "none" then
		engineEnabled = false
	end

	local skidSfxId = KartAudioProfile.DEFAULT_SKID_SFX
	if skidSound ~= nil and skidSound ~= "" and skidSound ~= "default" and kartId ~= nil then
		-- A kart-specific skid file is registered as skid_<kartId>; until its audio asset is uploaded the
		-- entry has no asset id and the kart falls back to the shared skid sound.
		local customId = "skid_" .. kartId
		if isPlayableSfx(customId) then
			skidSfxId = customId
		end
	end
	return { engineEnabled = engineEnabled, engineSfxId = engineSfxId, skidSfxId = skidSfxId }
end

local cache: { [string]: Profile } = {}

function KartAudioProfile.forKart(kartId: string?): Profile
	local key = kartId or ""
	local cached = cache[key]
	if cached ~= nil then
		return cached
	end
	local engineSound: string? = nil
	local skidSound: string? = nil
	for _, kart in CatalogData.karts do
		if kart.id == kartId then
			engineSound = kart.engineSound
			skidSound = kart.skidSound
			break
		end
	end
	local profile = KartAudioProfile.resolve(kartId, engineSound, skidSound)
	cache[key] = profile
	return profile
end

return KartAudioProfile
