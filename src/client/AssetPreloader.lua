--!strict
-- src/client/AssetPreloader.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client-side asset collector, persistent preload cache, background warmup, and progress-tracked PreloadAsync.

local ContentProvider = game:GetService("ContentProvider")
local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RaceLoadState = require(Shared.race.RaceLoadState)
local SfxCatalog = require(Shared.audio.SfxCatalog)
local TrackRegistry = require(Shared.track.TrackRegistry)
local VfxAssets = require(Shared.vfx.VfxAssets)

export type ProgressCallback = (loadedCount: number, totalCount: number, fraction: number, statusText: string) -> ()

export type PreloadResult = {
	loadedCount: number,
	totalCount: number,
	timedOut: boolean,
	cancelled: boolean,
	elapsedSec: number,
}

type PreloadItem = {
	key: string,
	target: Instance | string,
}

local BATCH_SIZE = 100

local AssetPreloader = {}

local preloadedCache: { [string]: boolean } = {}
local soundScratchById: { [string]: Sound } = {}
local warmupStarted = false

local function pushStringItem(out: { PreloadItem }, raw: any)
	local norm = RaceLoadState.normalizeAssetId(raw)
	if norm ~= nil then
		table.insert(out, { key = norm, target = norm })
	end
end

local function pushSoundItem(out: { PreloadItem }, raw: any)
	local norm = RaceLoadState.normalizeAssetId(raw)
	if norm == nil then
		return
	end
	local snd: Sound? = soundScratchById[norm]
	if not snd then
		local created = Instance.new("Sound")
		created.Name = "PreloadSound"
		created.SoundId = norm
		soundScratchById[norm] = created
		snd = created
	end
	table.insert(out, { key = "sound:" .. norm, target = (snd :: Sound) :: Instance })
end

local function collectFromInstanceTree(root: Instance?, out: { PreloadItem }, scopePrefix: string)
	if root == nil then
		return
	end
	local function inspect(inst: Instance)
		if inst:IsA("MeshPart") then
			local meshKey = RaceLoadState.normalizeAssetId(inst.MeshId) or inst.Name
			local texKey = RaceLoadState.normalizeAssetId(inst.TextureID) or ""
			table.insert(out, {
				key = "mesh:" .. meshKey .. "|" .. texKey,
				target = inst :: Instance,
			})
		elseif inst:IsA("SurfaceAppearance") then
			local parent = inst.Parent
			local parentKey = if parent and parent:IsA("MeshPart")
				then (RaceLoadState.normalizeAssetId(parent.MeshId) or parent.Name)
				else scopePrefix
			table.insert(out, {
				key = "sa:" .. parentKey .. "|" .. inst.Name,
				target = inst :: Instance,
			})
		elseif
			inst:IsA("Decal")
			or inst:IsA("Texture")
			or inst:IsA("ParticleEmitter")
			or inst:IsA("Beam")
			or inst:IsA("Trail")
		then
			local texInst: any = inst
			pushStringItem(out, texInst.Texture)
		elseif inst:IsA("SpecialMesh") then
			local meshKey = RaceLoadState.normalizeAssetId(inst.MeshId) or inst.Name
			local texKey = RaceLoadState.normalizeAssetId(inst.TextureId) or ""
			table.insert(out, {
				key = "smesh:" .. meshKey .. "|" .. texKey,
				target = inst :: Instance,
			})
		elseif inst:IsA("Sound") then
			pushSoundItem(out, inst.SoundId)
		elseif inst:IsA("Sky") then
			pushStringItem(out, inst.SkyboxBk)
			pushStringItem(out, inst.SkyboxDn)
			pushStringItem(out, inst.SkyboxFt)
			pushStringItem(out, inst.SkyboxLf)
			pushStringItem(out, inst.SkyboxRt)
			pushStringItem(out, inst.SkyboxUp)
		elseif inst:IsA("ImageLabel") or inst:IsA("ImageButton") then
			pushStringItem(out, inst.Image)
		end
	end
	inspect(root)
	for _, desc in root:GetDescendants() do
		inspect(desc)
	end
end

local function filterUncachedItems(items: { PreloadItem }): { PreloadItem }
	local seen: { [string]: boolean } = {}
	local out: { PreloadItem } = {}
	for _, item in ipairs(items) do
		if not preloadedCache[item.key] and not seen[item.key] then
			seen[item.key] = true
			table.insert(out, item)
		end
	end
	return out
end

function AssetPreloader.isCached(assetId: string): boolean
	local norm = RaceLoadState.normalizeAssetId(assetId)
	if norm == nil then
		return false
	end
	if preloadedCache[norm] == true or preloadedCache["sound:" .. norm] == true then
		return true
	end
	local meshPrefix = "mesh:" .. norm .. "|"
	for key in preloadedCache do
		if string.sub(key, 1, #meshPrefix) == meshPrefix then
			return true
		end
	end
	return false
end

function AssetPreloader.getCachedCount(): number
	local count = 0
	for _ in preloadedCache do
		count += 1
	end
	return count
end

function AssetPreloader.collectSharedItemAndVfxAssets(): { PreloadItem }
	local items: { PreloadItem } = {}

	-- Replicated item, projectile, attachment, and kart templates
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	if assets then
		collectFromInstanceTree(assets:FindFirstChild("Items"), items, "Items")
		collectFromInstanceTree(assets:FindFirstChild("Karts"), items, "Karts")
	end

	-- VFX particle/trail/beam/explosion textures
	for _, texId in VfxAssets.textures do
		pushStringItem(items, texId)
	end

	-- All SFX (throw, bounce, explosion, plunger, swatter, parachute, anvil, nitro, skid, etc.)
	for _, entry in SfxCatalog.ENTRIES do
		pushSoundItem(items, entry.assetId)
	end

	-- Countdown light textures + plunger face overlay (referee mesh is in Assets.Items)
	pushStringItem(items, "rbxassetid://116341572804380")
	pushStringItem(items, "rbxassetid://121128868153438")
	pushStringItem(items, "rbxassetid://78001462400352")
	pushStringItem(items, "rbxassetid://86029430083812")

	return items
end

function AssetPreloader.collectTrackAssets(trackId: string): { PreloadItem }
	local items: { PreloadItem } = {}

	-- Active track geometry in Workspace
	local activeTrackModel = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	if activeTrackModel then
		collectFromInstanceTree(activeTrackModel, items, trackId)
	end
	local greyboxArena = Workspace:FindFirstChild("GreyboxArena")
	if greyboxArena then
		collectFromInstanceTree(greyboxArena, items, "GreyboxArena")
	end

	-- Skybox in Lighting + TrackRegistry environment skyBox
	for _, child in Lighting:GetChildren() do
		if child:IsA("Sky") then
			collectFromInstanceTree(child, items, trackId .. "_Sky")
		end
	end

	local ok, cfg = pcall(function()
		return TrackRegistry.get(trackId)
	end)
	if ok and cfg ~= nil then
		if cfg.environment and cfg.environment.skyBox then
			local sb = cfg.environment.skyBox
			pushStringItem(items, sb.top)
			pushStringItem(items, sb.bottom)
			pushStringItem(items, sb.left)
			pushStringItem(items, sb.right)
			pushStringItem(items, sb.front)
			pushStringItem(items, sb.back)
		end
		if cfg.billboards then
			for _, bb in ipairs(cfg.billboards) do
				pushStringItem(items, bb.imageId)
			end
		end
	end

	return items
end

local function preloadBatchWithTimeout(
	batch: { PreloadItem },
	deadlineSec: number,
	isCancelled: (() -> boolean)?
): boolean
	if #batch == 0 then
		return false
	end
	local targets: { any } = {}
	for _, item in ipairs(batch) do
		table.insert(targets, item.target)
	end
	local finished = false
	task.spawn(function()
		pcall(function()
			ContentProvider:PreloadAsync(targets)
		end)
		finished = true
	end)

	while not finished do
		if isCancelled and isCancelled() then
			return false
		end
		if os.clock() >= deadlineSec then
			return true
		end
		task.wait()
	end
	for _, item in ipairs(batch) do
		preloadedCache[item.key] = true
	end
	return false
end

function AssetPreloader.warmupSharedAssetsAsync()
	if warmupStarted then
		return
	end
	warmupStarted = true
	task.spawn(function()
		task.wait(0.25)
		local uncached = filterUncachedItems(AssetPreloader.collectSharedItemAndVfxAssets())
		if #uncached == 0 then
			return
		end
		local deadline = os.clock() + 30.0
		for i = 1, #uncached, BATCH_SIZE do
			if os.clock() >= deadline then
				break
			end
			local batch: { PreloadItem } = {}
			for j = i, math.min(i + BATCH_SIZE - 1, #uncached) do
				table.insert(batch, uncached[j])
			end
			preloadBatchWithTimeout(batch, deadline, nil)
		end
	end)
end

function AssetPreloader.preloadForRace(
	trackId: string,
	trackDisplayName: string,
	onProgress: ProgressCallback?,
	timeoutSec: number?,
	isCancelled: (() -> boolean)?,
	extraImages: { string }?
): PreloadResult
	local startSec = os.clock()
	local effectiveTimeout = timeoutSec or RaceLoadState.DEFAULT_PRELOAD_TIMEOUT_SEC
	local deadline = startSec + effectiveTimeout

	local combined: { PreloadItem } = {}
	-- Portraits and item icons first: they are what the loading screen itself is showing.
	if extraImages ~= nil then
		for _, image in extraImages do
			pushStringItem(combined, image)
		end
	end
	for _, item in ipairs(AssetPreloader.collectSharedItemAndVfxAssets()) do
		table.insert(combined, item)
	end
	for _, item in ipairs(AssetPreloader.collectTrackAssets(trackId)) do
		table.insert(combined, item)
	end

	local uncached = filterUncachedItems(combined)
	local totalCount = #uncached
	local loadedCount = 0

	if totalCount == 0 then
		if onProgress then
			onProgress(0, 0, 1.0, string.format("%s ready!", trackDisplayName))
		end
		return {
			loadedCount = 0,
			totalCount = 0,
			timedOut = false,
			cancelled = false,
			elapsedSec = os.clock() - startSec,
		}
	end

	if onProgress then
		onProgress(0, totalCount, 0.0, string.format("Loading %s... 0%% (0 / %d)", trackDisplayName, totalCount))
	end

	local timedOut = false
	local cancelled = false

	for i = 1, totalCount, BATCH_SIZE do
		if isCancelled and isCancelled() then
			cancelled = true
			break
		end
		if os.clock() >= deadline then
			timedOut = true
			break
		end
		local batch: { PreloadItem } = {}
		for j = i, math.min(i + BATCH_SIZE - 1, totalCount) do
			table.insert(batch, uncached[j])
		end
		local batchTimedOut = preloadBatchWithTimeout(batch, deadline, isCancelled)
		if isCancelled and isCancelled() then
			cancelled = true
			break
		end
		if batchTimedOut then
			timedOut = true
			break
		end
		loadedCount += #batch
		local frac = RaceLoadState.computeProgress(loadedCount, totalCount)
		local pct = math.floor(frac * 100 + 0.5)
		if onProgress then
			local status = if loadedCount >= totalCount
				then "Preloading items & textures... 100%"
				else string.format("Loading %s... %d%% (%d / %d)", trackDisplayName, pct, loadedCount, totalCount)
			onProgress(loadedCount, totalCount, frac, status)
		end
	end

	if not cancelled and onProgress then
		onProgress(loadedCount, totalCount, 1.0, "Waiting for players...")
	end

	return {
		loadedCount = loadedCount,
		totalCount = totalCount,
		timedOut = timedOut,
		cancelled = cancelled,
		elapsedSec = os.clock() - startSec,
	}
end

return AssetPreloader
