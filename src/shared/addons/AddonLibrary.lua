--!strict
-- src/shared/addons/AddonLibrary.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Per-player installed add-on list, persisted as `InstalledAddons_<userId>` in a DataStore with an in-session
-- fallback when DataStores are unreachable (Studio without API access). Pure Luau: the store is injected.

local AddonCatalog = require("./AddonCatalog")

export type StoreLike = {
	GetAsync: (StoreLike, string) -> any,
	SetAsync: (StoreLike, string, any) -> any,
}

export type Library = {
	getStore: () -> StoreLike?,
	getCatalog: () -> AddonCatalog.Catalog,
	sessions: { [number]: { [string]: boolean } },
	order: { [number]: { string } },
	persisted: { [number]: boolean }, -- false = last save failed, kept in session only
}

local AddonLibrary = {}

AddonLibrary.MAX_INSTALLED = 64
AddonLibrary.KEY_PREFIX = "InstalledAddons_"

function AddonLibrary.new(getStore: () -> StoreLike?, getCatalog: () -> AddonCatalog.Catalog): Library
	return { getStore = getStore, getCatalog = getCatalog, sessions = {}, order = {}, persisted = {} }
end

local function keyFor(userId: number): string
	return AddonLibrary.KEY_PREFIX .. tostring(userId)
end

function AddonLibrary.load(lib: Library, userId: number): { string }
	if lib.sessions[userId] ~= nil then
		return AddonLibrary.list(lib, userId)
	end
	local set: { [string]: boolean } = {}
	local order: { string } = {}
	local store = lib.getStore()
	if store ~= nil then
		local ok, value = pcall(function()
			return store:GetAsync(keyFor(userId))
		end)
		if ok and type(value) == "table" then
			for _, id in ipairs(value) do
				if AddonCatalog.isValidId(id) and not set[id] and #order < AddonLibrary.MAX_INSTALLED then
					set[id] = true
					table.insert(order, id)
				end
			end
		end
		lib.persisted[userId] = ok
	else
		lib.persisted[userId] = false
	end
	lib.sessions[userId] = set
	lib.order[userId] = order
	return order
end

function AddonLibrary.list(lib: Library, userId: number): { string }
	local order = lib.order[userId]
	return if order ~= nil then table.clone(order) else {}
end

function AddonLibrary.isInstalled(lib: Library, userId: number, addonId: string): boolean
	local set = lib.sessions[userId]
	return set ~= nil and set[addonId] == true
end

local function save(lib: Library, userId: number): boolean
	local store = lib.getStore()
	if store == nil then
		lib.persisted[userId] = false
		return false
	end
	local snapshot = table.clone(lib.order[userId] or {})
	local ok = pcall(function()
		store:SetAsync(keyFor(userId), snapshot)
	end)
	lib.persisted[userId] = ok
	return ok
end

-- Installs or uninstalls. Only ids present in the server's catalog can be installed; uninstalling an id that
-- later left the catalog is allowed so players can always clean their list.
function AddonLibrary.setInstalled(
	lib: Library,
	userId: number,
	addonId: any,
	wantInstalled: boolean
): (boolean, string?)
	if not AddonCatalog.isValidId(addonId) then
		return false, "invalid id"
	end
	local id = addonId :: string
	AddonLibrary.load(lib, userId)
	local set = lib.sessions[userId]
	local order = lib.order[userId]
	if wantInstalled then
		if AddonCatalog.find(lib.getCatalog(), id) == nil then
			return false, "unknown add-on"
		end
		if set[id] then
			return true, nil
		end
		if #order >= AddonLibrary.MAX_INSTALLED then
			return false, "library full"
		end
		set[id] = true
		table.insert(order, id)
	else
		if not set[id] then
			return true, nil
		end
		set[id] = nil
		local idx = table.find(order, id)
		if idx ~= nil then
			table.remove(order, idx)
		end
	end
	save(lib, userId)
	return true, nil
end

function AddonLibrary.release(lib: Library, userId: number)
	lib.sessions[userId] = nil
	lib.order[userId] = nil
	lib.persisted[userId] = nil
end

return AddonLibrary
