--!strict
-- src/shared/addons/AddonRegistry.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Runtime registration of add-on tracks and karts into the menu catalog (CatalogData) and the kart roster
-- (KartTuning), so MenuFlow.sanitizeSessionConfig and the select screens treat them like built-in content.
-- Runs on both the server (after AddonService loaded the Model) and the client (after PrepareAddon returned).
-- Add-on entries carry `addon = true` so the select screens can badge and filter them.

local AddonCatalog = require("./AddonCatalog")
local CatalogData = require("../menu/CatalogData")
local KartTuning = require("../KartTuning")

local AddonRegistry = {}

local listeners: { () -> () } = {}
local registered: { [string]: "track" | "kart" } = {}

local function fire()
	for _, fn in ipairs(listeners) do
		task.spawn(fn)
	end
end

function AddonRegistry.onChanged(fn: () -> ()): () -> ()
	table.insert(listeners, fn)
	return function()
		local idx = table.find(listeners, fn)
		if idx ~= nil then
			table.remove(listeners, idx)
		end
	end
end

function AddonRegistry.isRegistered(id: string): boolean
	return registered[id] ~= nil
end

local function removeFrom(list: { any }, id: string)
	for i = #list, 1, -1 do
		if list[i].id == id then
			table.remove(list, i)
		end
	end
end

function AddonRegistry.registerTrack(entry: AddonCatalog.AddonEntry, defaultLaps: number)
	if registered[entry.id] ~= nil then
		-- Already listed from the catalog alone: the Model's real lap count replaces the placeholder, and a refreshed
		-- catalog may name more modes.
		for _, existing in ipairs(CatalogData.tracks) do
			if existing.id == entry.id then
				existing.defaultLaps = math.clamp(defaultLaps, 1, 20)
				existing.modes = entry.modes
			end
		end
		return
	end
	registered[entry.id] = "track"
	local arena: string? = nil
	if entry.type == "soccer" then
		arena = "soccer"
	elseif entry.type == "arena" then
		arena = "battle"
	end
	table.insert(
		CatalogData.tracks,
		{
			id = entry.id,
			name = entry.name,
			designer = if entry.designer ~= "" then entry.designer else "Unknown",
			defaultLaps = math.clamp(defaultLaps, 1, 20),
			screenshotId = if entry.iconAssetId ~= "" then "rbxassetid://" .. entry.iconAssetId else "",
			playable = true,
			arena = arena,
			modes = entry.modes,
			addon = true,
		} :: any
	)
	fire()
end

local DIM_MIN, DIM_MAX = 0.3, 3.0 -- metres; mirrors addon_sync.KART_DIM_LIMITS

-- Hitbox from the converter's `kartData.dims` (chassis bounds, abstract_kart.cpp:L119-L140). cogShiftY is half the
-- height, a tall kart's height first capped against its length (kart_properties.cpp:L363-L373): without the cap the
-- wheels attach above the kart origin and a tall kart rides sunk into the road. Anything malformed returns nil.
function AddonRegistry.dimsFromKartData(kartData: any): KartTuning.KartDimensions?
	local d = if type(kartData) == "table" then kartData.dims else nil
	if type(d) ~= "table" then
		return nil
	end
	local w, h, l = d.width, d.height, d.length
	if type(w) ~= "number" or type(h) ~= "number" or type(l) ~= "number" then
		return nil
	end
	if w ~= w or h ~= h or l ~= l then
		return nil
	end
	w, h, l = math.clamp(w, DIM_MIN, DIM_MAX), math.clamp(h, DIM_MIN, DIM_MAX), math.clamp(l, DIM_MIN, DIM_MAX)
	local cogShiftY = math.min(h, KartTuning.chassis.maxHeightToLengthRatio * l) * 0.5
	return { width = w, height = h, length = l, cogShiftY = cogShiftY }
end

function AddonRegistry.registerKart(entry: AddonCatalog.AddonEntry, kartType: string, dims: KartTuning.KartDimensions?)
	local className: "light" | "medium" | "heavy" = if kartType == "light" or kartType == "heavy"
		then kartType
		else "medium"
	if registered[entry.id] ~= nil then
		-- The class must match the server's (client prediction uses it): update in place.
		local spec = KartTuning.getKartSpec(entry.id)
		local dimsChanged = dims ~= nil
			and (spec.dims.width ~= dims.width or spec.dims.height ~= dims.height or spec.dims.length ~= dims.length)
		if spec.id == entry.id and (spec.className ~= className or dimsChanged) then
			KartTuning.setAddonKartSpec(entry.id, {
				id = spec.id,
				name = spec.name,
				className = className,
				hasWheels = spec.hasWheels,
				dims = dims or spec.dims,
			})
			for _, existing in ipairs(CatalogData.karts) do
				if existing.id == entry.id then
					existing.kartType = className
				end
			end
			fire()
		end
		return
	end
	registered[entry.id] = "kart"
	local base = KartTuning.karts.tux
	KartTuning.setAddonKartSpec(entry.id, {
		id = entry.id,
		name = entry.name,
		className = className,
		hasWheels = true,
		dims = dims or base.dims, -- the converter's measured chassis box; the standard box when absent
	})
	table.insert(
		CatalogData.karts,
		{
			id = entry.id,
			name = entry.name,
			kartType = className,
			iconId = if entry.iconAssetId ~= "" then "rbxassetid://" .. entry.iconAssetId else "",
			playable = true,
			addon = true,
		} :: any
	)
	fire()
end

function AddonRegistry.unregister(id: string)
	local kind = registered[id]
	if kind == nil then
		return
	end
	registered[id] = nil
	if kind == "track" then
		removeFrom(CatalogData.tracks :: any, id)
	else
		removeFrom(CatalogData.karts :: any, id)
		KartTuning.setAddonKartSpec(id, nil)
	end
	fire()
end

return AddonRegistry
