--!strict
-- src/shared/menu/KartSelectMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure-Luau kart class filtering, search filtering, and random kart selection
-- ported from src/states_screens/kart_selection.cpp (STK 1.5).

export type KartClassFilter = "all" | "light" | "medium" | "heavy"

-- The tabs under the kart and track grids (kart_selection.cpp:L1110-L1180: groups plus "All", and Favorites).
export type Group = "all" | "standard" | "addons" | "favorites"

export type FilterableKart = {
	id: string,
	name: string,
	kartType: string,
	kartClass: string?,
	iconId: string,
	playable: boolean,
}

local CLASS_FILTERS: { KartClassFilter } = { "all", "light", "medium", "heavy" }

local CLASS_LABELS: { [KartClassFilter]: string } = {
	all = "All",
	light = "Light",
	medium = "Medium",
	heavy = "Heavy",
}

local KartSelectMath = {}
KartSelectMath.CLASS_FILTERS = CLASS_FILTERS
KartSelectMath.CLASS_LABELS = CLASS_LABELS

function KartSelectMath.getClassForEntry(entry: FilterableKart): string
	if type(entry.kartClass) == "string" and entry.kartClass ~= "" then
		return string.lower(entry.kartClass)
	end
	local kt = string.lower(entry.kartType or "medium")
	if kt == "light" or kt == "medium" or kt == "heavy" then
		return kt
	end
	return "medium"
end

function KartSelectMath.inGroup(entry: { id: string, addon: any }, group: Group, favorites: { string }?): boolean
	if group == "standard" then
		return entry.addon ~= true
	elseif group == "addons" then
		return entry.addon == true
	elseif group == "favorites" then
		return favorites ~= nil and table.find(favorites, entry.id) ~= nil
	end
	return true
end

function KartSelectMath.groupTabs(favorites: { string }): { { id: string, label: string } }
	local tabs = {
		{ id = "all", label = "All" },
		{ id = "standard", label = "Standard" },
		{ id = "addons", label = "Add-Ons" },
	}
	if #favorites > 0 then
		table.insert(tabs, { id = "favorites", label = "Favorites" })
	end
	return tabs
end

-- Adds `id` to the list or takes it out; a new list either way.
function KartSelectMath.toggleFavorite(favorites: { string }, id: string): { string }
	local out = table.clone(favorites)
	local at = table.find(out, id)
	if at ~= nil then
		table.remove(out, at)
	else
		table.insert(out, id)
	end
	return out
end

function KartSelectMath.matches(name: string, query: string?): boolean
	local q = string.lower(string.match(query or "", "^%s*(.-)%s*$") or "")
	return q == "" or string.find(string.lower(name), q, 1, true) ~= nil
end

function KartSelectMath.filterKarts<T>(
	karts: { T },
	classFilter: KartClassFilter,
	searchQuery: string?,
	group: Group?,
	favorites: { string }?
): { T }
	local out: { T } = {}
	for _, entry in ipairs(karts) do
		local k = entry :: any
		if k.playable and KartSelectMath.inGroup(k, group or "all", favorites) then
			local cls = KartSelectMath.getClassForEntry(k)
			local classOk = (classFilter == "all") or (cls == classFilter)
			if classOk and KartSelectMath.matches(k.name or k.id, searchQuery) then
				table.insert(out, entry)
			end
		end
	end
	return out
end

function KartSelectMath.stepClassFilter(current: KartClassFilter, delta: number): KartClassFilter
	local idx = 1
	for i, f in ipairs(CLASS_FILTERS) do
		if f == current then
			idx = i
			break
		end
	end
	local n = #CLASS_FILTERS
	local nextIdx = ((idx - 1 + delta) % n) + 1
	return CLASS_FILTERS[nextIdx]
end

function KartSelectMath.pickRandomKartId<T>(filteredKarts: { T }, seed: number): string?
	if #filteredKarts == 0 then
		return nil
	end
	local idx = (math.floor(math.abs(seed)) % #filteredKarts) + 1
	return (filteredKarts[idx] :: any).id
end

return table.freeze(KartSelectMath)
