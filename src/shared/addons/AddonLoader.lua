--!strict
-- src/shared/addons/AddonLoader.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Core of the on-demand add-on loader: trust-checks the add-on id against the server's catalog, loads the Model
-- through an injected `loadAsset` (AssetService:LoadAssetAsync in production), strips any script, hydrates the
-- chunked Metadata and keeps the templates in an LRU (6 tracks / 16 karts). Roblox calls are all injected, so
-- Lune tests drive it with fakes.

local AddonCatalog = require("./AddonCatalog")
local AddonLru = require("./AddonLru")
local AddonMetadata = require("./AddonMetadata")
local SingleFlight = require("./SingleFlight")

export type Instance = AddonMetadata.Node & {
	Destroy: (Instance) -> (),
	GetDescendants: (Instance) -> { Instance },
	IsScript: ((Instance) -> boolean)?,
}

export type Loaded = {
	entry: AddonCatalog.AddonEntry,
	model: Instance,
	hydrated: AddonMetadata.Hydrated,
	strippedScripts: number,
}

export type Deps = {
	getCatalog: () -> AddonCatalog.Catalog,
	loadAsset: (assetId: number) -> Instance, -- may throw
	jsonDecode: (string) -> any,
	isScript: (Instance) -> boolean,
	trackCapacity: number?,
	kartCapacity: number?,
	onEvict: ((Loaded) -> ())?,
}

export type Loader = {
	deps: Deps,
	cache: { [string]: Loaded },
	trackLru: AddonLru.Lru,
	kartLru: AddonLru.Lru,
	flight: SingleFlight.Flight, -- concurrent requests for one add-on share a single load
	failures: { [string]: string },
}

local AddonLoader = {}

AddonLoader.DEFAULT_TRACK_CAPACITY = 6
AddonLoader.DEFAULT_KART_CAPACITY = 16
AddonLoader.CLASS_LOAD_ATTEMPTS = 2

function AddonLoader.new(deps: Deps): Loader
	return {
		deps = deps,
		cache = {},
		trackLru = AddonLru.new(deps.trackCapacity or AddonLoader.DEFAULT_TRACK_CAPACITY),
		kartLru = AddonLru.new(deps.kartCapacity or AddonLoader.DEFAULT_KART_CAPACITY),
		flight = SingleFlight.new(),
		failures = {},
	}
end

local function lruFor(loader: Loader, entry: AddonCatalog.AddonEntry): AddonLru.Lru
	return if entry.type == "kart" then loader.kartLru else loader.trackLru
end

-- Removes every script-like descendant. Add-on Models are zero-script by construction; this is the defence
-- against a tampered or mis-published asset.
function AddonLoader.stripScripts(root: Instance, isScript: (Instance) -> boolean): number
	local count = 0
	for _, desc in ipairs(root:GetDescendants()) do
		if isScript(desc) then
			count += 1
			desc:Destroy()
		end
	end
	return count
end

function AddonLoader.get(loader: Loader, addonId: string): Loaded?
	return loader.cache[addonId]
end

function AddonLoader.pin(loader: Loader, addonId: string, pinned: boolean)
	local loaded = loader.cache[addonId]
	if loaded ~= nil then
		AddonLru.setPinned(lruFor(loader, loaded.entry), addonId, pinned)
	end
end

local function evict(loader: Loader, keys: { string })
	for _, key in ipairs(keys) do
		local loaded = loader.cache[key]
		if loaded ~= nil then
			loader.cache[key] = nil
			if loader.deps.onEvict ~= nil then
				loader.deps.onEvict(loaded)
			end
			loaded.model:Destroy()
		end
	end
end

function AddonLoader.isLoading(loader: Loader, addonId: string): boolean
	return SingleFlight.isRunning(loader.flight, addonId)
end

-- The yielding part of a request: fetch, strip, hydrate, cache. Runs once per add-on at a time (SingleFlight).
local function loadFresh(
	loader: Loader,
	id: string,
	entry: AddonCatalog.AddonEntry,
	assetIdText: string
): (Loaded?, string?)
	local model: Instance? = nil
	local lastErr = "load failed"
	for _ = 1, AddonLoader.CLASS_LOAD_ATTEMPTS do
		local ok, res = pcall(loader.deps.loadAsset, tonumber(assetIdText) :: number)
		if ok and res ~= nil then
			model = res :: Instance
			break
		end
		lastErr = tostring(res)
	end
	if model == nil then
		loader.failures[id] = lastErr
		return nil, "load failed: " .. lastErr
	end
	local stripped = AddonLoader.stripScripts(model, loader.deps.isScript)
	local hydrated, err = AddonMetadata.hydrate(model, loader.deps.jsonDecode)
	if hydrated == nil then
		model:Destroy()
		loader.failures[id] = err or "bad metadata"
		return nil, err or "bad metadata"
	end
	local expectKind = if entry.type == "kart" then "kart" else "track"
	if hydrated.kind ~= expectKind then
		model:Destroy()
		loader.failures[id] = "metadata kind mismatch"
		return nil, "metadata kind mismatch"
	end
	local loaded: Loaded = { entry = entry, model = model, hydrated = hydrated, strippedScripts = stripped }
	loader.cache[id] = loaded
	loader.failures[id] = nil
	evict(loader, AddonLru.touch(lruFor(loader, entry), id))
	return loaded, nil
end

-- Loads (or returns the cached) add-on. `claimedAssetId` is whatever a client sent; it only has to match the
-- catalog, it is never used to load anything. Returns (loaded, nil) or (nil, reason). Yields while the Model
-- streams in; a second request for the same add-on waits for the first instead of failing or loading it twice.
function AddonLoader.request(loader: Loader, addonId: any, claimedAssetId: any?): (Loaded?, string?)
	local catalog = loader.deps.getCatalog()
	local assetIdText = AddonCatalog.trustedModelAssetId(catalog, addonId, claimedAssetId)
	if assetIdText == nil then
		return nil, "untrusted add-on"
	end
	local id = addonId :: string
	local entry = AddonCatalog.find(catalog, id) :: AddonCatalog.AddonEntry
	local cached = loader.cache[id]
	if cached ~= nil and cached.entry.modelAssetId == entry.modelAssetId then
		evict(loader, AddonLru.touch(lruFor(loader, entry), id))
		return cached, nil
	end
	if cached ~= nil and not SingleFlight.isRunning(loader.flight, id) then
		-- A newer revision was published: drop the stale template and reload.
		AddonLru.remove(lruFor(loader, cached.entry), id)
		evict(loader, { id })
	end
	local ok, loaded, err = pcall(SingleFlight.run, loader.flight, id, function()
		return loadFresh(loader, id, entry, assetIdText)
	end)
	if not ok then
		loader.failures[id] = tostring(loaded)
		return nil, "load failed: " .. tostring(loaded)
	end
	return loaded :: Loaded?, err :: string?
end

return AddonLoader
