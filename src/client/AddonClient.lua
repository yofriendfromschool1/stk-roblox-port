--!strict
-- src/client/AddonClient.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client side of the add-on system: catalog + installed list from AddonService, local registration of the
-- player's installed add-ons into the menu catalogs, and the runtime data of add-ons the server streamed in.

local ContentProvider = game:GetService("ContentProvider")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AddonCatalog = require(Shared.addons.AddonCatalog)
local AddonCatalogFallback = require(Shared.addons.AddonCatalogFallback)
local AddonPreload = require(Shared.addons.AddonPreload)
local AddonRegistry = require(Shared.addons.AddonRegistry)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local ArenaData = require(Shared.track.ArenaData)
local EasterEggSets = require(Shared.track.EasterEggSets)
local TrackRegistry = require(Shared.track.TrackRegistry)

export type State = {
	catalog: AddonCatalog.Catalog,
	installed: { [string]: boolean },
	live: boolean,
	loaded: boolean,
}

local AddonClient = {}

local state: State = {
	catalog = AddonCatalog.merge(AddonCatalog.normalize(AddonCatalogFallback), nil),
	installed = {},
	live = false,
	loaded = false,
}
local listeners: { () -> () } = {}
local bound = false
-- Tracks the server streamed in (another player's pick, or an online vote). They stay registered while this
-- client plays on them, installed or not; the select screens only card the installed ones.
local streamed: { [string]: boolean } = {}
local kartWarmed: { [string]: boolean } = {}

local function remotes(): Instance?
	return ReplicatedStorage:FindFirstChild("OpenKartRemotes") or ReplicatedStorage:WaitForChild("OpenKartRemotes", 10)
end

local function notify()
	for _, fn in ipairs(listeners) do
		task.spawn(fn)
	end
end

function AddonClient.get(): State
	return state
end

function AddonClient.onChanged(fn: () -> ()): () -> ()
	table.insert(listeners, fn)
	return function()
		local idx = table.find(listeners, fn)
		if idx ~= nil then
			table.remove(listeners, idx)
		end
	end
end

-- Lists installed add-ons in Track/Kart select from the catalog alone (name, author, thumbnail); the real
-- track data arrives with AddonRuntime once the server streams the Model in (PrepareAddon).
local function syncRegistry()
	for _, entry in ipairs(state.catalog.addons) do
		local wanted = state.installed[entry.id] == true
		if wanted and not AddonRegistry.isRegistered(entry.id) then
			if entry.type == "kart" then
				AddonRegistry.registerKart(entry, "medium")
			else
				AddonRegistry.registerTrack(entry, 3)
			end
		elseif not wanted and AddonRegistry.isRegistered(entry.id) and not streamed[entry.id] then
			TrackRegistry.unregisterDynamic(entry.id)
			EasterEggSets.unregisterDynamic(entry.id)
			AddonRegistry.unregister(entry.id)
		end
	end
end

-- Background warm of the INSTALLED add-ons' thumbnails (never the rest of the catalog): once per image, in small
-- batches, off the main flow, so the select screens and the loading grid find them already downloaded.
local warmedIcons: { [string]: boolean } = {}
local iconWarmRunning = false
local ICON_BATCH = 16

local function preloadInstalledIcons()
	if iconWarmRunning then
		return
	end
	local urls = AddonPreload.clientIconUrls(state.catalog, state.installed, warmedIcons)
	if #urls == 0 then
		return
	end
	iconWarmRunning = true
	task.spawn(function()
		for i = 1, #urls, ICON_BATCH do
			pcall(function()
				ContentProvider:PreloadAsync(table.move(urls, i, math.min(i + ICON_BATCH - 1, #urls), 1, {}))
			end)
			task.wait()
		end
		iconWarmRunning = false
		preloadInstalledIcons() -- an install that arrived meanwhile
	end)
end

-- An installed add-on kart's template arrives through ReplicatedStorage after PrepareAddon: warm its meshes in the
-- background so the first preview / race start does not pay the download.
local function preloadInstalledKartTemplate(id: string)
	task.spawn(function()
		local assets = ReplicatedStorage:FindFirstChild("Assets") or ReplicatedStorage:WaitForChild("Assets", 10)
		local karts = if assets ~= nil then assets:FindFirstChild("Karts") or assets:WaitForChild("Karts", 10) else nil
		local template = if karts ~= nil then karts:FindFirstChild(id) or karts:WaitForChild(id, 10) else nil
		if template ~= nil then
			pcall(function()
				ContentProvider:PreloadAsync({ template })
			end)
		end
	end)
end

local function applyRuntime(payload: any)
	if type(payload) ~= "table" or type(payload.id) ~= "string" then
		return
	end
	local entry = AddonCatalog.normalizeEntry(payload.entry)
	if entry == nil or entry.id ~= payload.id then
		return
	end
	if payload.kind == "track" and type(payload.trackData) == "table" then
		payload.trackData.trackId = entry.id
		payload.trackData.name = entry.name
		TrackRegistry.registerDynamic(payload.trackData)
		if entry.type == "track" and payload.eggs ~= nil then
			EasterEggSets.registerDynamic(entry.id, payload.eggs)
		end
		-- Arena / soccer add-ons: the HUD minimap is the navmesh, so it must exist on the client as well.
		if (entry.type == "arena" or entry.type == "soccer") and type(payload.arenaData) == "table" then
			payload.arenaData.trackId = entry.id
			ArenaData.registerDynamic(entry.id, payload.arenaData)
		end
		streamed[entry.id] = true
		AddonRegistry.registerTrack(entry, tonumber(payload.trackData.defaultLaps) or 3)
	elseif payload.kind == "kart" and type(payload.kartData) == "table" then
		SkinIconResolver.rememberAddonKartIcons({ entry })
		AddonRegistry.registerKart(
			entry,
			tostring(payload.kartData.kartType),
			AddonRegistry.dimsFromKartData(payload.kartData)
		)
		if state.installed[entry.id] == true and not kartWarmed[entry.id] then
			kartWarmed[entry.id] = true
			preloadInstalledKartTemplate(entry.id)
		end
	end
end

local function bind()
	if bound then
		return
	end
	local folder = remotes()
	if folder == nil then
		return
	end
	bound = true
	local ev = folder:WaitForChild("AddonRuntime", 10)
	if ev ~= nil and ev:IsA("RemoteEvent") then
		ev.OnClientEvent:Connect(applyRuntime)
	end
end

local function invoke(name: string, ...: any): any
	local folder = remotes()
	if folder == nil then
		return nil
	end
	local rf = folder:FindFirstChild(name) or folder:WaitForChild(name, 10)
	if rf == nil or not rf:IsA("RemoteFunction") then
		return nil
	end
	local ok, res = pcall(rf.InvokeServer, rf, ...)
	return if ok then res else nil
end

function AddonClient.refresh(forceLive: boolean?): boolean
	bind()
	local res = invoke("GetAddonCatalog", forceLive == true)
	if type(res) ~= "table" then
		return false
	end
	local catalog = AddonCatalog.normalize(res.catalog)
	if catalog ~= nil then
		state.catalog = catalog
	end
	state.installed = {}
	if type(res.installed) == "table" then
		for _, id in ipairs(res.installed) do
			if type(id) == "string" then
				state.installed[id] = true
			end
		end
	end
	state.live = res.live == true
	state.loaded = true
	SkinIconResolver.rememberAddonKartIcons(state.catalog.addons)
	syncRegistry()
	notify()
	task.defer(preloadInstalledIcons)
	return true
end

function AddonClient.setInstalled(addonId: string, want: boolean): (boolean, string?)
	local res = invoke("ToggleInstallAddon", addonId, want)
	if type(res) ~= "table" or res.ok ~= true then
		return false, if type(res) == "table" and type(res.reason) == "string" then res.reason else "request failed"
	end
	state.installed = {}
	for _, id in ipairs(res.installed or {}) do
		state.installed[id] = true
	end
	syncRegistry()
	notify()
	task.defer(preloadInstalledIcons)
	return true, nil
end

local PREPARED_TTL_SECONDS = 20
local PREPARE_RETRY_SECONDS = 1.6 -- AddonService PREPARE_COOLDOWN_SECONDS (1.5) plus a margin
local preparedAt: { [string]: number } = {}

-- Yields until the server has the add-on loaded; call before selecting an add-on track or kart. A recent success
-- (the Kart Select preview asks for it on highlight) is reused, and the server's request cooldown is waited out once.
function AddonClient.prepare(addonId: string): (boolean, string?)
	bind()
	local last = preparedAt[addonId]
	if last ~= nil and os.clock() - last < PREPARED_TTL_SECONDS then
		return true, nil
	end
	local res = invoke("PrepareAddon", addonId)
	if type(res) == "table" and res.ok ~= true and res.reason == "slow down" then
		task.wait(PREPARE_RETRY_SECONDS)
		res = invoke("PrepareAddon", addonId)
	end
	if type(res) ~= "table" or res.ok ~= true then
		return false, if type(res) == "table" and type(res.reason) == "string" then res.reason else "request failed"
	end
	preparedAt[addonId] = os.clock()
	applyRuntime(res.payload)
	return true, nil
end

function AddonClient.isAddonId(id: string): boolean
	return string.sub(id, 1, #AddonCatalog.ID_PREFIX) == AddonCatalog.ID_PREFIX
end

return AddonClient
