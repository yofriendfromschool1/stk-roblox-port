--!strict
-- src/shared/vfx/VfxAssets.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roblox image ids for assets/vfx. Mirrors `textures` in assets/vfx/roblox_assets.json
-- (tests/VfxAssets.spec.luau keeps the two identical). Credits: assets/CREDITS.md.

local VfxAssets = {}

VfxAssets.textures = table.freeze({
	["slipstream.png"] = "rbxassetid://108315561444015",
	["slipstream2.png"] = "rbxassetid://123533793280683",
	["slipstream_bonus.png"] = "rbxassetid://113245685011538",
	["streak_core_cc0.png"] = "rbxassetid://94906245797716",
	["explode.png"] = "rbxassetid://97263948438627",
	["skid-particle1.png"] = "rbxassetid://78708309281541",
	["skid-particle2.png"] = "rbxassetid://73004826347594",
	["nitro-particle.png"] = "rbxassetid://78323431302802",
	["zipper-particle.png"] = "rbxassetid://139158508542987",
	["smoke_nitro_cc0.png"] = "rbxassetid://134529293457258",
	["skidmarks_cc0.png"] = "rbxassetid://75947985505297",
	["slipstream_rot.png"] = "rbxassetid://77563476241781",
	["slipstream2_rot.png"] = "rbxassetid://124494815997569",
	["slipstream_bonus_rot.png"] = "rbxassetid://75015868613252",
	["snowflake.png"] = "rbxassetid://114857020947287",
	["starparticle.png"] = "rbxassetid://86191146051789",
	["rain_streak_cc0.png"] = "rbxassetid://131517535979941",
}) :: { [string]: string }

function VfxAssets.get(name: string): string
	local id = VfxAssets.textures[name]
	assert(id ~= nil, "unknown VFX texture: " .. name)
	return id
end

return VfxAssets
