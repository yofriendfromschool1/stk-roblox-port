--!strict
-- src/shared/menu/OnlineTrackCells.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Name and thumbnail of each online vote candidate. An add-on candidate is usually not registered on this client
-- (the server lists the whole add-on catalog for the vote), so those come from the add-on catalog, the same data
-- the Add-Ons browser shows. Pure Luau so Lune can test it. OpenKart UI: nothing ported from STK.

local AddonCatalog = require("../addons/AddonCatalog")

export type Cell = { id: string, name: string, image: string }

-- The fields of CatalogData.TrackEntry a cell needs.
export type Track = { id: string, name: string, screenshotId: string }

local OnlineTrackCells = {}

function OnlineTrackCells.build(
	candidates: { string },
	tracks: { any }, -- { Track }; CatalogData entries carry more fields
	catalog: AddonCatalog.Catalog,
	randomId: string,
	randomImage: string
): { Cell }
	local byId: { [string]: Track } = {}
	for _, track in ipairs(tracks) do
		byId[track.id] = track
	end
	local out: { Cell } = {}
	for _, id in ipairs(candidates) do
		if id == randomId then
			table.insert(out, { id = id, name = "Random Track", image = randomImage })
			continue
		end
		local addon = AddonCatalog.find(catalog, id)
		if addon ~= nil and addon.type ~= "kart" then
			-- The catalog wins over a registered entry: its thumbnail is the one the server resolved.
			local image = if addon.iconAssetId ~= "" then "rbxassetid://" .. addon.iconAssetId else ""
			table.insert(out, { id = id, name = addon.name, image = image })
		elseif byId[id] ~= nil then
			table.insert(out, { id = id, name = byId[id].name, image = byId[id].screenshotId })
		end
	end
	return out
end

return OnlineTrackCells
