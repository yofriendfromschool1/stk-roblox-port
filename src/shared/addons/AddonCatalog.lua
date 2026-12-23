--!strict
-- src/shared/addons/AddonCatalog.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Add-on catalog model: normalises the catalog JSON (bundled AddonCatalogFallback or the live DataStore entry
-- pushed by tools/stk2rbx/addon_sync.py), merges live over fallback, and answers the trust question
-- "is this modelAssetId one the server published?". Pure Luau so Lune can test it.

export type AddonType = "track" | "arena" | "soccer" | "kart"

export type AddonEntry = {
	id: string,
	type: AddonType,
	-- Arena / soccer add-ons: every mode the map's track.xml flags allow (arena, ctf, soccer). Racing tracks: "egghunt"
	-- when the author placed Easter eggs. nil for other tracks, karts and catalog entries published before the field
	-- existed; read it through AddonCatalog.modesOf.
	modes: { string }?,
	name: string,
	designer: string,
	license: string,
	revision: number,
	modelAssetId: string, -- digits only; the server loads rbxassetid://<modelAssetId>
	iconAssetId: string, -- digits only, "" when the add-on has no thumbnail
	description: string,
	removed: boolean,
}

export type Catalog = {
	version: number,
	updatedAt: string,
	addons: { AddonEntry },
}

export type Tab = "Tracks" | "Arenas" | "Soccer" | "Karts" | "Installed"

local AddonCatalog = {}

AddonCatalog.SCHEMA_VERSION = 1
AddonCatalog.DATASTORE_NAME = "OpenKart_AddonCatalog_v1"
AddonCatalog.DATASTORE_KEY = "catalog"
AddonCatalog.REFRESH_SECONDS = 600
AddonCatalog.TABS = { "Tracks", "Arenas", "Soccer", "Karts", "Installed" } :: { Tab }
AddonCatalog.ID_PREFIX = "addon_"

local TYPE_BY_TAB: { [string]: AddonType } = {
	Tracks = "track",
	Karts = "kart",
}

-- The arena tabs list by mode, so a map that hosts several (bizarre-darkness) is under each of them.
local MODES_BY_TAB: { [string]: { string } } = {
	Arenas = { "battle", "ctf" },
	Soccer = { "soccer" },
}

-- Canonical order of the modes a map type can host besides racing (tools/stk2rbx/addon_sync.arena_modes, egg_modes).
local ARENA_MODES = table.freeze({ "battle", "ctf", "soccer" })
local MODES_BY_TYPE: { [string]: { string } } = {
	arena = ARENA_MODES,
	soccer = ARENA_MODES,
	track = table.freeze({ "egghunt" }),
}

-- Roblox policy (AGENTS.md): no off-site links anywhere in-game. Anything URL-like in text is dropped to "".
local URL_PATTERNS = { "://", "www%.", "%.com", "%.net", "%.org", "%.io", "@" }

function AddonCatalog.looksLikeUrl(text: string): boolean
	local lower = string.lower(text)
	for _, pattern in ipairs(URL_PATTERNS) do
		if string.find(lower, pattern) ~= nil then
			return true
		end
	end
	return false
end

-- The upstream feed's license field is sometimes a file path ("/addons/2/valley/license.json") instead of a label.
-- That must never reach a card: such a value is dropped to "" (the UI then says "License: see credits").
function AddonCatalog.isRawLicensePath(text: string): boolean
	local lower = string.lower(text)
	return string.find(lower, "^%s*[/\\]") ~= nil
		or string.find(lower, "[/\\]addons[/\\]") ~= nil
		or string.find(lower, "^%a:[/\\]") ~= nil
		or string.find(lower, "%.json%s*$") ~= nil
		or string.find(lower, "%.txt%s*$") ~= nil
		or string.find(lower, "%.md%s*$") ~= nil
		or string.find(lower, "%.xml%s*$") ~= nil
end

-- A license label that is safe to render: never a URL or a file path.
function AddonCatalog.cleanLicense(raw: any): string
	if type(raw) ~= "string" or AddonCatalog.isRawLicensePath(raw) then
		return ""
	end
	local text = string.gsub(raw, "[%c]", " ")
	if AddonCatalog.looksLikeUrl(text) then
		return ""
	end
	return string.sub(text, 1, 60)
end

local function cleanText(raw: any, maxLen: number): string
	if type(raw) ~= "string" then
		return ""
	end
	if AddonCatalog.looksLikeUrl(raw) then
		return ""
	end
	-- Control characters out, length capped.
	local text = string.gsub(raw, "[%c]", " ")
	return string.sub(text, 1, maxLen)
end

local function digitsOnly(raw: any): string
	local text = if type(raw) == "number" then string.format("%d", raw) else raw
	if type(text) == "string" and #text > 0 and #text <= 20 and string.match(text, "^%d+$") ~= nil then
		return text
	end
	return ""
end

function AddonCatalog.isValidId(id: any): boolean
	return type(id) == "string" and #id <= 64 and string.match(id, "^[%w_%-]+$") ~= nil
end

local function cleanModes(raw: any, kind: string): { string }?
	local allowed = MODES_BY_TYPE[kind]
	if type(raw) ~= "table" or allowed == nil then
		return nil
	end
	local out: { string } = {}
	for _, mode in allowed do
		if table.find(raw, mode) ~= nil then
			table.insert(out, mode)
		end
	end
	return if #out > 0 then out else nil
end

-- The modes an entry hosts, racing aside. Without the field the type says it: a battle arena or a soccer field, never
-- CTF or Egg Hunt.
function AddonCatalog.modesOf(entry: AddonEntry): { string }
	if entry.modes ~= nil then
		return entry.modes
	elseif entry.type == "arena" then
		return { "battle" }
	elseif entry.type == "soccer" then
		return { "soccer" }
	end
	return {}
end

-- Returns the cleaned entry, or nil when it lacks what the server needs to load it.
function AddonCatalog.normalizeEntry(raw: any): AddonEntry?
	if type(raw) ~= "table" then
		return nil
	end
	local id = raw.id
	if not AddonCatalog.isValidId(id) then
		return nil
	end
	local kind = raw.type
	if kind ~= "track" and kind ~= "arena" and kind ~= "soccer" and kind ~= "kart" then
		return nil
	end
	local modelAssetId = digitsOnly(raw.modelAssetId)
	local removed = raw.removed == true
	if modelAssetId == "" and not removed then
		return nil
	end
	local revision = raw.revision
	if type(revision) ~= "number" or revision ~= revision then
		revision = 0
	end
	local name = cleanText(raw.name, 48)
	return {
		id = id :: string,
		type = kind :: AddonType,
		modes = cleanModes(raw.modes, kind),
		name = if name ~= "" then name else id :: string,
		designer = cleanText(raw.designer, 48),
		license = AddonCatalog.cleanLicense(raw.license),
		revision = math.floor(revision),
		modelAssetId = modelAssetId :: string,
		iconAssetId = digitsOnly(raw.iconAssetId),
		description = cleanText(raw.description, 160),
		removed = removed,
	}
end

function AddonCatalog.normalize(raw: any): Catalog?
	if type(raw) ~= "table" or type(raw.addons) ~= "table" then
		return nil
	end
	local out: { AddonEntry } = {}
	local seen: { [string]: boolean } = {}
	for _, item in ipairs(raw.addons) do
		local entry = AddonCatalog.normalizeEntry(item)
		if entry ~= nil and not seen[entry.id] then
			seen[entry.id] = true
			table.insert(out, entry)
		end
	end
	return {
		version = if type(raw.version) == "number" then raw.version else AddonCatalog.SCHEMA_VERSION,
		updatedAt = cleanText(raw.updatedAt, 32),
		addons = out,
	}
end

-- Live entries replace fallback entries by id (a live `removed` entry retracts the add-on); fallback-only entries stay.
function AddonCatalog.merge(fallback: Catalog?, live: Catalog?): Catalog
	local byId: { [string]: AddonEntry } = {}
	local order: { string } = {}
	local function add(entry: AddonEntry)
		if byId[entry.id] == nil then
			table.insert(order, entry.id)
		end
		byId[entry.id] = entry
	end
	if fallback ~= nil then
		for _, entry in ipairs(fallback.addons) do
			add(entry)
		end
	end
	if live ~= nil then
		for _, entry in ipairs(live.addons) do
			-- A live entry written before `modes` existed keeps the bundled ones: they come from the map's track.xml.
			local bundled = byId[entry.id]
			if entry.modes == nil and bundled ~= nil and bundled.type == entry.type and bundled.modes ~= nil then
				local patched = table.clone(entry)
				patched.modes = bundled.modes
				add(patched)
			else
				add(entry)
			end
		end
	end
	local addons: { AddonEntry } = {}
	for _, id in ipairs(order) do
		local entry = byId[id]
		if not entry.removed then
			table.insert(addons, entry)
		end
	end
	table.sort(addons, function(a, b)
		if a.type ~= b.type then
			return a.type < b.type
		end
		return string.lower(a.name) < string.lower(b.name)
	end)
	local updatedAt = if live ~= nil and live.updatedAt ~= ""
		then live.updatedAt
		else (if fallback ~= nil then fallback.updatedAt else "")
	return { version = AddonCatalog.SCHEMA_VERSION, updatedAt = updatedAt, addons = addons }
end

-- Every add-on that is a place to play (race track, battle arena, soccer field), in catalog order.
function AddonCatalog.trackEntries(catalog: Catalog): { AddonEntry }
	local out: { AddonEntry } = {}
	for _, entry in ipairs(catalog.addons) do
		if entry.type ~= "kart" then
			table.insert(out, entry)
		end
	end
	return out
end

function AddonCatalog.find(catalog: Catalog, id: string): AddonEntry?
	for _, entry in ipairs(catalog.addons) do
		if entry.id == id then
			return entry
		end
	end
	return nil
end

-- The only gate for Asset IDs: a client may name an add-on id, never an asset id. When a client does send an
-- asset id (`claimedAssetId`), it must equal the catalog's.
function AddonCatalog.trustedModelAssetId(catalog: Catalog, id: any, claimedAssetId: any?): string?
	if type(id) ~= "string" then
		return nil
	end
	local entry = AddonCatalog.find(catalog, id)
	if entry == nil or entry.modelAssetId == "" then
		return nil
	end
	if claimedAssetId ~= nil and digitsOnly(claimedAssetId) ~= entry.modelAssetId then
		return nil
	end
	return entry.modelAssetId
end

function AddonCatalog.filter(
	catalog: Catalog,
	tab: Tab,
	query: string,
	installed: { [string]: boolean }
): { AddonEntry }
	local needle = string.lower(query)
	local wantType = TYPE_BY_TAB[tab]
	local wantModes = MODES_BY_TAB[tab]
	local out: { AddonEntry } = {}
	for _, entry in ipairs(catalog.addons) do
		local tabOk = false
		if tab == "Installed" then
			tabOk = installed[entry.id] == true
		elseif wantModes ~= nil then
			local modes = AddonCatalog.modesOf(entry)
			for _, mode in wantModes do
				tabOk = tabOk or table.find(modes, mode) ~= nil
			end
		else
			tabOk = entry.type == wantType
		end
		if tabOk then
			if
				needle == ""
				or string.find(string.lower(entry.name), needle, 1, true) ~= nil
				or string.find(string.lower(entry.designer), needle, 1, true) ~= nil
			then
				table.insert(out, entry)
			end
		end
	end
	if wantModes ~= nil then
		-- The catalog is ordered by type then name; a mode tab mixes types.
		table.sort(out, function(a, b)
			return string.lower(a.name) < string.lower(b.name)
		end)
	end
	return out
end

-- A catalog holder that starts from the bundled fallback and is overridden by the live DataStore entry
-- without a republish. `readLive` returns (ok, value); a failed read keeps the last good live copy.
export type Holder = {
	fallback: Catalog,
	live: Catalog?,
	merged: Catalog,
	lastRefreshOk: boolean,
}

function AddonCatalog.newHolder(fallbackRaw: any): Holder
	local fallback = AddonCatalog.normalize(fallbackRaw) or { version = 1, updatedAt = "", addons = {} }
	return {
		fallback = fallback,
		live = nil,
		merged = AddonCatalog.merge(fallback, nil),
		lastRefreshOk = false,
	}
end

function AddonCatalog.refresh(holder: Holder, readLive: () -> (boolean, any)): boolean
	local ok, value = readLive()
	holder.lastRefreshOk = false
	if not ok then
		return false
	end
	if value == nil then
		-- Store reachable but empty: nothing published yet; the fallback stands.
		holder.lastRefreshOk = true
		return true
	end
	local live = AddonCatalog.normalize(value)
	if live == nil then
		return false
	end
	holder.live = live
	holder.merged = AddonCatalog.merge(holder.fallback, live)
	holder.lastRefreshOk = true
	return true
end

return AddonCatalog
