--!strict
-- src/server/AddonService.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Official STK add-ons, streamed on demand without republishing the place (docs/addons-setup.md):
--   * the catalog is read from DataStore `OpenKart_AddonCatalog_v1` / `catalog` at start and every 10 minutes,
--     merged over the bundled AddonCatalogFallback;
--   * each player's installed list lives in `InstalledAddons_<userId>`;
--   * a picked add-on's Model is loaded with AssetService:LoadAssetAsync from the id the *server's* catalog
--     holds (a client can only name an add-on id), stripped of scripts, hydrated and cached (LRU 6 tracks / 16 karts);
--   * add-ons a player has INSTALLED are loaded in the background after they join (AddonPreload: bounded, deduped,
--     never the rest of the catalog), so picking one is a cache hit. Concurrent requests for one add-on share a load.

local AssetService = game:GetService("AssetService")
local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AddonCatalog = require(Shared.addons.AddonCatalog)
local AddonChunkCache = require("./AddonChunkCache")
local AddonHydrationReport = require(Shared.addons.AddonHydrationReport)
local AddonImage = require(Shared.addons.AddonImage)
local AddonAppearance = require(Shared.addons.AddonAppearance)
local AddonVisualPlan = require(Shared.addons.AddonVisualPlan)
local AddonCatalogFallback = require(Shared.addons.AddonCatalogFallback)
local AddonLibrary = require(Shared.addons.AddonLibrary)
local AddonLoader = require(Shared.addons.AddonLoader)
local AddonLru = require(Shared.addons.AddonLru)
local AddonPreload = require(Shared.addons.AddonPreload)
local AddonRegistry = require(Shared.addons.AddonRegistry)
local ArenaData = require(Shared.track.ArenaData)
local ArenaNavGen = require(Shared.track.ArenaNavGen)
local EasterEggSets = require(Shared.track.EasterEggSets)
local SingleFlight = require(Shared.addons.SingleFlight)
local TrackRegistry = require(Shared.track.TrackRegistry)
local TrackCollisionRegistry = require("./trackdata/TrackCollisionRegistry")

local AddonService = {}

local CACHE_FOLDER_NAME = "AddonCache"
local REMOTE_COOLDOWN_SECONDS = 0.4
local PREPARE_COOLDOWN_SECONDS = 1.5

local holder = AddonCatalog.newHolder(AddonCatalogFallback)
local catalogStore: DataStore? = nil
local started = false
local lastRefreshAt = 0.0
local lastCallAt: { [Player]: number } = {}
local lastPrepareAt: { [Player]: number } = {}

local function getCatalogStore(): DataStore?
	if catalogStore == nil then
		local ok, store = pcall(function()
			return DataStoreService:GetDataStore(AddonCatalog.DATASTORE_NAME)
		end)
		if ok then
			catalogStore = store
		end
	end
	return catalogStore
end

local library = AddonLibrary.new(function(): any
	local ok, store = pcall(function()
		return DataStoreService:GetDataStore("OpenKart_InstalledAddons_v1")
	end)
	return if ok then store else nil
end, function()
	return holder.merged
end)

local cacheFolder: Folder = (function()
	local existing = ServerStorage:FindFirstChild(CACHE_FOLDER_NAME) :: Instance?
	if existing ~= nil and existing:IsA("Folder") then
		return existing
	end
	local f = Instance.new("Folder")
	f.Name = CACHE_FOLDER_NAME
	f.Parent = ServerStorage
	return f
end)()

local templates: { [string]: Instance } = {}
local kartTemplates: { [string]: Instance } = {}
local runtimeRemote: RemoteEvent? = nil

local dataRegistered: { [string]: boolean } = {}
local listedTracks: { [string]: boolean } = {} -- add-on ids listCatalogTrack put in the menu catalog

-- Mesh sources of uploaded glb Models, shared by every add-on that references them and freed with the last one.
local meshCache: { [string]: MeshPart? } = {}
local meshOwners: { [string]: { [string]: boolean } } = {}
local meshFlight = SingleFlight.new()
local MESH_LOAD_CONCURRENCY = 5

-- Runtime payloads: which players already hold an add-on's registration (FireClient is skipped for them), and the
-- ids that were ever sent to anyone (only those are replayed to late joiners; merely preloaded ones are not).
local sentTo: { [Player]: { [string]: number } } = {} -- os.clock() of the last send
local RESEND_SECONDS = 30 -- a client may have dropped the registration (catalog refresh): re-send after this long
local broadcastIds: { [string]: boolean } = {}

-- Background preload of installed add-ons.
local preloadQueue = AddonPreload.new()
local foreground = 0 -- explicit requests (a pick, a race loading) running now: the preload stands aside
local pinnedRaceTrack: string? = nil
local preloadGate: () -> boolean = function()
	return true
end
local chunkPreloader: ((trackId: string) -> ())? = nil
local PRELOAD_PACE_SECONDS = 0.25
local PRELOAD_RETRY_SECONDS = 5

local function dropRuntime(id: string)
	dataRegistered[id] = nil
	broadcastIds[id] = nil
	for _, sent in sentTo do
		sent[id] = nil
	end
	for meshId, owners in meshOwners do
		owners[id] = nil
		if next(owners) == nil then
			meshOwners[meshId] = nil
			local source = meshCache[meshId]
			if source ~= nil then
				meshCache[meshId] = nil
				source:Destroy()
			end
		end
	end
	AddonChunkCache.drop(id)
	local template: Instance? = templates[id]
	if template ~= nil then
		templates[id] = nil
		template:Destroy()
	end
	local kartTemplate: Instance? = kartTemplates[id]
	if kartTemplate ~= nil then
		kartTemplates[id] = nil
		kartTemplate:Destroy()
	end
	TrackRegistry.unregisterDynamic(id)
	TrackCollisionRegistry.unregisterDynamic(id)
	ArenaData.unregisterDynamic(id)
	EasterEggSets.unregisterDynamic(id)
	AddonRegistry.unregister(id)
end

local loader = AddonLoader.new({
	getCatalog = function()
		return holder.merged
	end,
	loadAsset = function(assetId: number): any
		local wrapper = AssetService:LoadAssetAsync(assetId)
		local inner = wrapper:FindFirstChildWhichIsA("Model")
		if inner == nil then
			wrapper:Destroy()
			error("asset holds no Model")
		end
		inner.Parent = nil
		wrapper:Destroy()
		return inner
	end,
	jsonDecode = function(text: string): any
		return HttpService:JSONDecode(text)
	end,
	isScript = function(inst: any): boolean
		return (inst :: Instance):IsA("LuaSourceContainer")
	end,
	onEvict = function(loaded)
		dropRuntime(loaded.entry.id)
	end,
})

-- Old publishes stored Decal ids; AddonImage resolves them to the Image the Decal wraps (cached per id).
local imageResolver = AddonImage.new(function(assetId: number): any
	return AssetService:LoadAssetAsync(assetId)
end, function(wrapper: any): string?
	local decal = (wrapper :: Instance):FindFirstChildWhichIsA("Decal", true)
	if decal ~= nil and decal.Texture ~= "" then
		return decal.Texture
	end
	return nil
end, function(wrapper: any)
	(wrapper :: Instance):Destroy()
end)

-- SurfaceAppearance.ColorMap/NormalMap/MetalnessMap/RoughnessMap/AlphaMode need Plugin capability: a runtime Script
-- must NEVER write them (guarded by tests/NoPluginWrites.spec.luau). AddonAppearance reparents the SurfaceAppearance
-- serialized offline in the .rbxmx placeholder (alpha cutouts) as-is, or sets MeshPart.TextureID (opaque meshes).
-- A surface whose stock texture was never uploaded gets a flat tint instead of the untextured clay white.
local function applyTrackAppearance(mesh: MeshPart, plan: AddonVisualPlan.Plan, preBaked: Instance?): boolean
	mesh.Material = if plan.glow
		then Enum.Material.Neon
		elseif plan.vertexColors and plan.imageUrl == "" then Enum.Material.SmoothPlastic
		else Enum.Material.Concrete
	return AddonAppearance.apply(mesh, plan, preBaked)
end

-- Loads (once, however many callers ask at the same time) the MeshPart inside an uploaded glb Model.
local function fetchMeshSource(meshModelId: string): MeshPart?
	local cached = meshCache[meshModelId]
	if cached ~= nil then
		return cached
	end
	local ok, source = pcall(SingleFlight.run, meshFlight, meshModelId, function(): MeshPart?
		local again = meshCache[meshModelId]
		if again ~= nil then
			return again
		end
		local okLoad, wrapper = pcall(function()
			return AssetService:LoadAssetAsync(tonumber(meshModelId) :: number)
		end)
		if not okLoad then
			warn(string.format("[AddonService] mesh asset %s failed to load: %s", meshModelId, tostring(wrapper)))
			return nil
		end
		local found = wrapper:FindFirstChildWhichIsA("MeshPart", true)
		if found ~= nil then
			found.Parent = nil
			meshCache[meshModelId] = found
		end
		wrapper:Destroy()
		return found
	end)
	return if ok then source :: MeshPart? else nil
end

-- Fetches every distinct submesh of an add-on at once (bounded) before hydration walks the placeholders: a track with
-- 100 submeshes used to cost 100 sequential LoadAssetAsync round trips.
local function prefetchMeshes(visuals: Instance)
	local ids: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, placeholder in visuals:GetChildren() do
		local meshModelId = placeholder:GetAttribute("MeshModelAssetId")
		if
			type(meshModelId) == "string"
			and string.match(meshModelId, "^%d+$") ~= nil
			and not seen[meshModelId]
			and meshCache[meshModelId] == nil
		then
			seen[meshModelId] = true
			table.insert(ids, meshModelId)
		end
	end
	AddonPreload.runBounded(ids, MESH_LOAD_CONCURRENCY, fetchMeshSource)
end

-- Replaces each Visuals placeholder carrying `MeshModelAssetId` with the MeshPart inside that uploaded glb Model.
-- Returns (meshOk, wantsTexture, textureOk) for the load report; nil when the child is not a mesh placeholder.
local function hydratePlaceholder(placeholder: Instance, ownerId: string): (boolean?, boolean, boolean)
	do
		if not placeholder:IsA("BasePart") then
			return nil, false, false
		end
		local meshModelId = placeholder:GetAttribute("MeshModelAssetId")
		if type(meshModelId) ~= "string" or string.match(meshModelId, "^%d+$") == nil then
			warn(
				string.format(
					"[AddonService] visual '%s' has no MeshModelAssetId (glb never uploaded)",
					placeholder.Name
				)
			)
			return false, false, false
		end
		local source = fetchMeshSource(meshModelId)
		if source ~= nil then
			local owners = meshOwners[meshModelId]
			if owners == nil then
				owners = {}
				meshOwners[meshModelId] = owners
			end
			owners[ownerId] = true
		end
		if source ~= nil then
			local mesh = source:Clone()
			mesh.Name = placeholder.Name
			mesh.Anchored = true
			mesh.CanCollide = false
			mesh.CanQuery = false -- visuals never take part in the kart raycasts (assert in loadTrackGeometry)
			mesh.CanTouch = false
			mesh.CastShadow = placeholder:GetAttribute("CastShadow") == true
			-- The placeholder CFrame already carries the 180-degree glb-import turn (addon_sync.py FLIP_Y180).
			mesh.CFrame = placeholder.CFrame
			local plan = AddonVisualPlan.build(placeholder:GetAttributes(), imageResolver)
			if plan.transparency ~= nil then
				mesh.Transparency = plan.transparency
			end
			if plan.propScale ~= nil then
				mesh.Size = mesh.Size * Vector3.new(plan.propScale.x, plan.propScale.y, plan.propScale.z)
			end
			for attrName, attrValue in placeholder:GetAttributes() do
				if AddonVisualPlan.isCopiedAttribute(attrName) then
					mesh:SetAttribute(attrName, attrValue)
				end
			end
			local imageUrl = plan.imageUrl
			if imageUrl ~= "" and mesh:GetAttribute("UvScrollU") ~= nil then
				mesh:SetAttribute("UvScrollImage", imageUrl) -- AddonVisualEffects tiles it on a scrolling SurfaceGui
			end
			-- A SurfaceAppearance the glb import left on the MeshPart overrides TextureID and a second one is ignored:
			-- drop any before applying ours so the resolved Image id is the one that renders.
			for _, child in mesh:GetChildren() do
				if child:IsA("SurfaceAppearance") then
					child:Destroy()
				end
			end
			-- Offline-serialized SurfaceAppearance (already carries ColorMap): reparent untouched, never write it.
			local preBaked: Instance? = placeholder:FindFirstChildOfClass("SurfaceAppearance")
			if preBaked ~= nil then
				preBaked = preBaked:Clone()
			end
			local wantsTexture = plan.wantsTexture
			if placeholder:GetAttribute("KartRole") ~= nil then
				AddonAppearance.applyKart(mesh, plan)
			else
				-- A texture step failure must never keep the mesh from being parented below.
				local okTex, errTex = pcall(applyTrackAppearance, mesh, plan, preBaked)
				if not okTex then
					warn(
						string.format(
							"[AddonService] visual '%s' texture step failed: %s",
							placeholder.Name,
							tostring(errTex)
						)
					)
				end
			end
			if wantsTexture and imageUrl == "" then
				warn(string.format("[AddonService] visual '%s' texture id did not resolve", placeholder.Name))
			end
			mesh.Parent = placeholder.Parent
			placeholder:Destroy()
			return true, wantsTexture, imageUrl ~= ""
		else
			-- Never drop a mesh silently: an invisible placeholder means its glb upload failed or was never made.
			warn(
				string.format(
					"[OpenKart] Add-on visual '%s' has no uploaded mesh and stays invisible",
					placeholder.Name
				)
			)
			placeholder.Transparency = 1
			return false, false, false
		end
	end
end

-- One bad submesh (asset permission, malformed attribute) must not fail the whole add-on: warn and keep going.
local function hydrateVisuals(visuals: Instance, ownerId: string): AddonHydrationReport.Report
	local report = AddonHydrationReport.new()
	pcall(prefetchMeshes, visuals)
	for _, placeholder in visuals:GetChildren() do
		local name = placeholder.Name
		local ok, meshOk, wantsTexture, textureOk = pcall(hydratePlaceholder, placeholder, ownerId)
		if not ok then
			local err = tostring(meshOk)
			warn(string.format("[AddonService] visual '%s' failed to hydrate: %s", name, err))
			if placeholder:IsA("BasePart") then
				placeholder.Transparency = 1
			end
			AddonHydrationReport.record(report, name, false, false, false, err)
		elseif meshOk ~= nil then
			AddonHydrationReport.record(
				report,
				name,
				meshOk,
				wantsTexture,
				textureOk,
				if meshOk then nil else "no mesh"
			)
		end
	end
	return report
end

local function buildTrackTemplate(loaded: AddonLoader.Loaded)
	local id = loaded.entry.id
	local source = loaded.model :: any
	local template = Instance.new("Model")
	template.Name = id
	local visuals = source:FindFirstChild("Visuals") :: Instance?
	local visualsClone: Instance = if visuals ~= nil then visuals:Clone() else Instance.new("Folder")
	visualsClone.Name = "Visuals"
	local report = hydrateVisuals(visualsClone, id)
	visualsClone.Parent = template
	local surfaces = Instance.new("Folder")
	surfaces.Name = "Surfaces" -- GreyboxKartServer.buildCollisionChunks fills it from TrackCollisionRegistry
	surfaces.Parent = template
	template:SetAttribute("AddonId", id)
	template:SetAttribute("Revision", loaded.entry.revision)
	template.Parent = cacheFolder
	templates[id] = template
	local env = (loaded.hydrated.trackData :: any).environment
	local sky = type(env) == "table" and type(env.skyBox) == "table"
	print(AddonHydrationReport.format(id, loaded.entry.revision, report, sky))
end

local function childFolder(parent: Instance, name: string): Folder
	local existing = parent:FindFirstChild(name)
	if existing ~= nil and existing:IsA("Folder") then
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = name
	folder.Parent = parent
	return folder
end

local function kartsFolder(): Folder
	return childFolder(childFolder(ReplicatedStorage, "Assets"), "Karts")
end

-- Rebuilds the stock-kart template shape KartPresentation clones (ChassisRoot + body MeshParts + four WheelXxx
-- parts with LocalPos*/WheelRadiusStuds attributes) from the Model's kart visuals. It lives in
-- ReplicatedStorage.Assets.Karts so every client receives it. Returns false when no mesh hydrated, in which case
-- no template is made and the client keeps its greybox kart rather than an invisible one.
local function buildKartTemplate(loaded: AddonLoader.Loaded): boolean
	local id = loaded.entry.id
	local source = loaded.model :: any
	local visuals = source:FindFirstChild("Visuals") :: Instance?
	if visuals == nil then
		return false
	end
	local visualsClone = visuals:Clone()
	hydrateVisuals(visualsClone, id)
	local template = Instance.new("Model")
	template.Name = id
	local meshCount = 0
	local hatAnchorJson: string? = nil
	for _, child in visualsClone:GetChildren() do
		if child:IsA("MeshPart") then
			meshCount += 1
			if hatAnchorJson == nil then
				local attr = child:GetAttribute("HatAnchorJson")
				if type(attr) == "string" and attr ~= "" then
					hatAnchorJson = attr
				end
			end
			child.Parent = template
		end
	end
	visualsClone:Destroy()
	if meshCount == 0 then
		template:Destroy()
		return false
	end
	local chassis = (loaded.hydrated.kartData :: any).chassis
	local size = Vector3.new(0.82, 0.68, 1.44)
	local center = Vector3.zero
	if type(chassis) == "table" and type(chassis.size) == "table" and type(chassis.min) == "table" then
		local sx, sy, sz = tonumber(chassis.size[1]), tonumber(chassis.size[2]), tonumber(chassis.size[3])
		local mx, my, mz = tonumber(chassis.min[1]), tonumber(chassis.min[2]), tonumber(chassis.min[3])
		if sx and sy and sz and mx and my and mz then
			size = Vector3.new(math.max(sx, 0.1), math.max(sy, 0.1), math.max(sz, 0.1))
			center = Vector3.new(mx + sx * 0.5, my + sy * 0.5, mz + sz * 0.5)
		end
	end
	local root = Instance.new("Part")
	root.Name = "ChassisRoot"
	root.Size = size
	root.CFrame = CFrame.new(center)
	root.Transparency = 1
	root.Anchored = true
	root.CanCollide = false
	root.CanQuery = false
	root.CanTouch = false
	if hatAnchorJson ~= nil then
		root:SetAttribute("HatAnchorJson", hatAnchorJson)
	end
	root.Parent = template
	template.PrimaryPart = root
	template:SetAttribute("AddonId", id)
	template:SetAttribute("Revision", loaded.entry.revision)
	template:SetAttribute("MeshesHydrated", true)
	local old: Instance? = kartTemplates[id]
	if old ~= nil then
		old:Destroy()
	end
	template.Parent = kartsFolder()
	kartTemplates[id] = template
	return true
end

-- dataRegistered (declared above dropRuntime) is the proof the Model data is registered: AddonRegistry alone is
-- not, because listCatalogTrack lists a catalog-only entry there before the Model has streamed in.

-- Runs one registration step; a thrown error becomes a server warning plus a `step: message` reason.
local function runStep(id: string, step: string, fn: () -> any): (boolean, string?)
	local ok, res = pcall(fn)
	if not ok then
		local msg = string.format("%s failed: %s", step, tostring(res))
		warn(string.format("[AddonService] '%s' %s", id, msg))
		return false, msg
	end
	if res == false then
		local msg = string.format("%s rejected the add-on data", step)
		warn(string.format("[AddonService] '%s' %s", id, msg))
		return false, msg
	end
	return true, nil
end

-- Collision + metadata are critical (the race cannot run without them); template / visual failures only warn.
local function registerLoaded(loaded: AddonLoader.Loaded): (boolean, string?)
	local entry = loaded.entry
	local id = entry.id
	if loaded.hydrated.kind == "track" then
		local data = loaded.hydrated.trackData :: any
		data.trackId = id -- the catalog id is authoritative, whatever the Model claims
		data.name = entry.name
		local ok, why = runStep(id, "track metadata", function()
			return TrackRegistry.registerDynamic(data)
		end)
		if not ok then
			return false, why
		end
		ok, why = runStep(id, "track collision", function()
			TrackCollisionRegistry.registerDynamic(id, loaded.hydrated.collision :: any)
			return true
		end)
		if not ok then
			return false, why
		end
		-- The Egg Hunt list takes racing tracks only (easter_egg_screen.cpp:L232-L236), so a soccer field's eggs stay unused.
		if entry.type == "track" and loaded.hydrated.eggs ~= nil then
			runStep(id, "easter eggs", function()
				return EasterEggSets.registerDynamic(id, loaded.hydrated.eggs)
			end)
		end
		local arenaRaw = loaded.hydrated.arenaData
		if (entry.type == "arena" or entry.type == "soccer") and type(arenaRaw) == "table" then
			arenaRaw.trackId = id
			-- A battle / CTF arena without navmesh.xml gets a generated one, or its AI karts could not move.
			if arenaRaw.navmesh == nil and arenaRaw.kind ~= "soccer" then
				runStep(id, "arena navmesh", function()
					arenaRaw.navmesh =
						ArenaNavGen.generate(loaded.hydrated.collision :: any, ArenaNavGen.seedsFor(arenaRaw))
					return true
				end)
			end
			-- A battle / CTF navmesh that cannot serve its arena is rebuilt for the AI, if the rebuild does better.
			if arenaRaw.kind ~= "soccer" and ArenaData.hasBrokenNavmesh(arenaRaw :: any) then
				runStep(id, "arena navmesh repair", function()
					local generated = ArenaNavGen.generate(
						loaded.hydrated.collision :: any,
						ArenaNavGen.seedsFor(arenaRaw),
						{ clearance = ArenaNavGen.SOCCER_CLEARANCE }
					)
					if generated ~= nil then
						local repaired = table.clone(arenaRaw)
						repaired.navmesh = generated
						if not ArenaData.hasBrokenNavmesh(repaired :: any) then
							ArenaData.registerAiNavmesh(id, generated :: any)
						end
					end
					return true
				end)
			end
			-- A soccer pitch whose navmesh is mostly slivers (vivid-vacuum) is rebuilt from the real collision: the strips
			-- cover void, walls and banks, and the AI drove at the centres of cells it could not reach.
			if arenaRaw.kind == "soccer" and ArenaData.hasSliverNavmesh(arenaRaw :: any) then
				runStep(id, "arena navmesh rebuild", function()
					local generated = ArenaNavGen.generate(
						loaded.hydrated.collision :: any,
						ArenaNavGen.seedsFor(arenaRaw),
						{ clearance = ArenaNavGen.SOCCER_CLEARANCE }
					)
					if generated ~= nil then
						ArenaData.registerAiNavmesh(id, generated :: any)
					end
					return true
				end)
			end
			ok, why = runStep(id, "arena data", function()
				return ArenaData.registerDynamic(id, arenaRaw)
			end)
			if not ok then
				return false, why
			end
		end
		local templateOk = runStep(id, "track visuals", function()
			buildTrackTemplate(loaded)
			return true
		end)
		local existing: Instance? = templates[id]
		if not templateOk and existing == nil then
			-- Degrade to an invisible-visuals track: collision + metadata are intact.
			local fallback = Instance.new("Model")
			fallback.Name = id
			local surfaces = Instance.new("Folder")
			surfaces.Name = "Surfaces"
			surfaces.Parent = fallback
			fallback:SetAttribute("AddonId", id)
			fallback:SetAttribute("Revision", entry.revision)
			fallback.Parent = cacheFolder
			templates[id] = fallback
		end
		AddonRegistry.registerTrack(entry, tonumber(data.defaultLaps) or 3)
	else
		local kd = loaded.hydrated.kartData :: any
		AddonRegistry.registerKart(entry, tostring(kd.kartType), AddonRegistry.dimsFromKartData(kd))
		local built = false
		runStep(id, "kart visuals", function()
			built = buildKartTemplate(loaded)
			return true
		end)
		if not built then
			warn(string.format("[OpenKart] Add-on kart '%s' has no hydrated meshes; clients use the greybox kart", id))
		end
	end
	dataRegistered[id] = true
	return true, nil
end

local ensureFlight = SingleFlight.new()
local pumpPreload: () -> () = function() end

local function ensureLoadedOnce(addonId: any): ({ [string]: any }?, string?)
	local loaded, err = AddonLoader.request(loader, addonId, nil)
	if loaded == nil then
		return nil, err
	end
	if not dataRegistered[loaded.entry.id] then
		local ok, why = registerLoaded(loaded)
		if not ok then
			dropRuntime(loaded.entry.id)
			AddonLoader.pin(loader, loaded.entry.id, false)
			return nil, "add-on data rejected: " .. tostring(why)
		end
	end
	local payload: { [string]: any } = {
		id = loaded.entry.id,
		kind = loaded.hydrated.kind,
		entry = loaded.entry,
	}
	if loaded.hydrated.kind == "track" then
		payload.trackData = loaded.hydrated.trackData
		payload.arenaData = loaded.hydrated.arenaData -- arena / soccer navmesh: clients draw the minimap from it
		payload.eggs = loaded.hydrated.eggs -- clients draw the eggs; collecting them is the server's business
	else
		payload.kartData = loaded.hydrated.kartData
	end
	return payload, nil
end

-- Load + register, one run per add-on at a time: a second caller (a pick during the background preload, two players
-- choosing the same add-on) parks and gets the same payload instead of loading, hydrating or registering it twice.
local function ensureShared(addonId: any): ({ [string]: any }?, string?)
	if type(addonId) ~= "string" then
		return ensureLoadedOnce(addonId)
	end
	local payload, err = SingleFlight.run(ensureFlight, addonId, function()
		return ensureLoadedOnce(addonId)
	end)
	return payload :: { [string]: any }?, err :: string?
end

-- Yields. Loads `addonId` (a catalog id) and registers it for this server. Returns the runtime payload clients
-- need to register the same add-on locally, or nil + reason. An explicit request: the preload pauses meanwhile.
function AddonService.ensureLoaded(addonId: any): ({ [string]: any }?, string?)
	foreground += 1
	local ok, payload, err = pcall(ensureShared, addonId)
	foreground -= 1
	if foreground == 0 then
		task.defer(pumpPreload)
	end
	if not ok then
		error(payload, 0)
	end
	return payload, err
end

-- No yield. True when the add-on is already loaded and registered, so serving it costs no asset load.
function AddonService.isReady(addonId: any): boolean
	if type(addonId) ~= "string" or not dataRegistered[addonId] then
		return false
	end
	local loaded = AddonLoader.get(loader, addonId)
	local entry = AddonCatalog.find(holder.merged, addonId)
	return loaded ~= nil and entry ~= nil and loaded.entry.modelAssetId == entry.modelAssetId
end

-- Sends an add-on's registration to every player that does not hold it yet (the optional requester already has it
-- from the RemoteFunction reply). Replaces the unconditional FireAllClients of every request.
local function deliver(payload: { [string]: any }, requester: Player?)
	local id = payload.id :: string
	broadcastIds[id] = true
	local re = runtimeRemote
	for _, player in Players:GetPlayers() do
		local sent = sentTo[player]
		if sent == nil then
			sent = {}
			sentTo[player] = sent
		end
		local last = sent[id]
		local now = os.clock()
		if last == nil or now - last > RESEND_SECONDS or player == requester then
			sent[id] = now
			if re ~= nil and player ~= requester then
				re:FireClient(player, payload)
			end
		end
	end
end

function AddonService.isAddonId(id: any): boolean
	return type(id) == "string" and string.sub(id, 1, #AddonCatalog.ID_PREFIX) == AddonCatalog.ID_PREFIX
end

-- Called by the race loader right before it clones the track template; yields while the Model streams in.
function AddonService.prepareForRace(trackId: string): boolean
	if not AddonService.isAddonId(trackId) then
		return true
	end
	local payload = AddonService.ensureLoaded(trackId)
	if payload == nil then
		return false
	end
	-- Only the running race's track is pinned: the previous one goes back into the LRU (it used to stay pinned
	-- forever, so every raced add-on track stayed in memory).
	local previous = pinnedRaceTrack
	if previous ~= nil and previous ~= trackId then
		AddonService.releaseRace(previous)
	end
	pinnedRaceTrack = trackId
	AddonLoader.pin(loader, trackId, true)
	AddonChunkCache.pin(trackId, true)
	-- Nobody may have pre-loaded this add-on (an online vote can pick one straight from the catalog), so the
	-- clients that do not hold it get the runtime data now, before the session state that names the track reaches them.
	deliver(payload, nil)
	return true
end

-- No yield. Lists a catalog add-on track/arena in the server's menu catalog without loading its Model, so
-- MenuFlow.sanitizeSessionConfig and lobby vote candidates accept it; prepareForRace streams it in afterwards.
function AddonService.listCatalogTrack(addonId: any): boolean
	if not AddonService.isAddonId(addonId) then
		return false
	end
	local entry = AddonCatalog.find(holder.merged, addonId)
	if entry == nil or (entry.type ~= "track" and entry.type ~= "arena" and entry.type ~= "soccer") then
		return false
	end
	if not AddonRegistry.isRegistered(entry.id) then
		AddonRegistry.registerTrack(entry, 3)
	end
	listedTracks[entry.id] = true
	return true
end

-- No yield. Lists every catalog track, arena and soccer field, so an online vote offers all of them; the winner
-- is loaded and streamed to every client by prepareForRace. Ones the catalog has since retracted are dropped.
function AddonService.listCatalogTracks()
	local current: { [string]: boolean } = {}
	for _, entry in ipairs(AddonCatalog.trackEntries(holder.merged)) do
		current[entry.id] = AddonService.listCatalogTrack(entry.id)
	end
	for id in listedTracks do
		if not current[id] then
			listedTracks[id] = nil
			AddonRegistry.unregister(id)
		end
	end
end

function AddonService.releaseRace(trackId: string)
	if AddonService.isAddonId(trackId) then
		AddonLoader.pin(loader, trackId, false)
		AddonChunkCache.pin(trackId, false)
		if pinnedRaceTrack == trackId then
			pinnedRaceTrack = nil
		end
	end
end

-- GreyboxKartServer: true while no race is running (the preload only builds collision chunks then).
function AddonService.setPreloadGate(gate: () -> boolean)
	preloadGate = gate
end

-- GreyboxKartServer: builds the collision chunks of an add-on track into AddonChunkCache (yields).
function AddonService.setChunkPreloader(fn: (trackId: string) -> ())
	chunkPreloader = fn
end

function AddonService.getTrackTemplate(trackId: string): Model?
	local template = templates[trackId] :: Instance?
	if template ~= nil and template:IsA("Model") then
		return template
	end
	return nil
end

function AddonService.refreshCatalog(): boolean
	local ok = AddonCatalog.refresh(holder, function()
		local store = getCatalogStore()
		if store == nil then
			return false, nil
		end
		local readOk, value = pcall(function()
			return store:GetAsync(AddonCatalog.DATASTORE_KEY)
		end)
		return readOk, if readOk then value else nil
	end)
	lastRefreshAt = os.clock()
	return ok
end

function AddonService.getCatalog(): AddonCatalog.Catalog
	return holder.merged
end

local function throttled(player: Player, cooldown: number, table_: { [Player]: number }): boolean
	local now = os.clock()
	local last = table_[player]
	if last ~= nil and now - last < cooldown then
		return true
	end
	table_[player] = now
	return false
end

local function userIdOf(player: Player): number
	return if player.UserId ~= 0 then player.UserId else 1 -- Studio test players
end

-- Icons resolve in the background: the catalog reply never waits on LoadAssetAsync (it used to resolve all ~160
-- thumbnails one after another on the first call). A not-yet-resolved id is sent as it is; later replies carry the
-- resolved Image id.
local iconWarming: { [string]: boolean } = {}

local function warmIcons(ids: { string })
	local todo: { string } = {}
	for _, id in ids do
		if not iconWarming[id] and AddonImage.peek(imageResolver, id) == nil then
			iconWarming[id] = true
			table.insert(todo, id)
		end
	end
	if #todo == 0 then
		return
	end
	task.spawn(function()
		AddonPreload.runBounded(todo, 4, function(id: string)
			AddonImage.resolve(imageResolver, id)
			iconWarming[id] = nil
		end)
	end)
end

local function catalogPayload(player: Player, includeAllIcons: boolean): { [string]: any }
	local installed = AddonLibrary.load(library, userIdOf(player))
	local installedSet: { [string]: boolean } = {}
	for _, id in installed do
		installedSet[id] = true
	end
	local addons = {}
	local installedIcons: { string } = {}
	local otherIcons: { string } = {}
	for _, e in ipairs(holder.merged.addons) do
		local copy = table.clone(e :: any)
		local raw = copy.iconAssetId
		local peeked = AddonImage.peek(imageResolver, raw)
		if peeked ~= nil then
			copy.iconAssetId = string.match(peeked, "(%d+)$") or ""
		elseif type(raw) == "string" and string.match(raw, "^%d+$") ~= nil then
			table.insert(if installedSet[e.id] then installedIcons else otherIcons, raw)
		else
			copy.iconAssetId = ""
		end
		table.insert(addons, copy)
	end
	warmIcons(installedIcons)
	if includeAllIcons then
		warmIcons(otherIcons) -- the browser is open: its thumbnails are wanted, the Models still are not
	end
	local catalog = table.clone(holder.merged :: any)
	catalog.addons = addons
	return {
		catalog = catalog,
		installed = installed,
		live = holder.lastRefreshOk,
	}
end

function AddonService.bindRemotes(remotesFolder: Folder)
	local function rf(name: string): RemoteFunction
		local r = Instance.new("RemoteFunction")
		r.Name = name
		r.Parent = remotesFolder
		return r
	end
	local re = Instance.new("RemoteEvent")
	re.Name = "AddonRuntime"
	re.Parent = remotesFolder
	runtimeRemote = re

	rf("GetAddonCatalog").OnServerInvoke = function(player: Player, refresh: any): any
		if throttled(player, REMOTE_COOLDOWN_SECONDS, lastCallAt) then
			return nil
		end
		if refresh == true and os.clock() - lastRefreshAt > 20 then
			AddonService.refreshCatalog()
		end
		return catalogPayload(player, refresh == true)
	end

	rf("ToggleInstallAddon").OnServerInvoke = function(player: Player, addonId: any, want: any): any
		if throttled(player, REMOTE_COOLDOWN_SECONDS, lastCallAt) then
			return { ok = false, reason = "slow down" }
		end
		if type(addonId) ~= "string" or type(want) ~= "boolean" then
			return { ok = false, reason = "bad request" }
		end
		local ok, reason = AddonLibrary.setInstalled(library, userIdOf(player), addonId, want)
		local list = AddonLibrary.list(library, userIdOf(player))
		if ok then
			if want then
				AddonService.preloadInstalled(player, { addonId }) -- installing is intent: warm it in the background
			else
				AddonPreload.releaseId(preloadQueue, player, addonId)
			end
		end
		return { ok = ok, reason = reason, installed = list }
	end

	-- Solo and lobby pickers call this before choosing an add-on track/kart: the server streams the Model in and
	-- returns the runtime data the client registers locally. Only the id is read from the client.
	rf("PrepareAddon").OnServerInvoke = function(player: Player, addonId: any): any
		if type(addonId) ~= "string" or not AddonLibrary.isInstalled(library, userIdOf(player), addonId) then
			return { ok = false, reason = "not installed" }
		end
		-- A preloaded / already streamed add-on costs nothing to serve, so only real loads are rate limited.
		if not AddonService.isReady(addonId) and throttled(player, PREPARE_COOLDOWN_SECONDS, lastPrepareAt) then
			return { ok = false, reason = "slow down" }
		end
		local callOk, payload, err = pcall(AddonService.ensureLoaded, addonId)
		if not callOk then
			warn(string.format("[AddonService] PrepareAddon('%s') threw: %s", addonId, tostring(payload)))
			return { ok = false, reason = "server error: " .. tostring(payload), code = "EXCEPTION" }
		end
		if payload == nil then
			warn(string.format("[AddonService] PrepareAddon('%s') failed: %s", addonId, tostring(err)))
			return { ok = false, reason = err or "load failed", code = "LOAD_FAILED" }
		end
		-- Every client in the session needs the same registration (online lobbies stream it for everyone); the ones
		-- that already hold it are skipped, and the requester gets it in this reply.
		deliver(payload, player)
		return { ok = true, payload = payload }
	end
end

-- ---- background preload of installed add-ons ------------------------------------------------------------------------

local function preloadContext(): AddonPreload.Context
	return {
		counts = { kart = AddonLru.size(loader.kartLru), track = AddonLru.size(loader.trackLru) },
		paused = foreground > 0 or not preloadGate(),
	}
end

-- Loads one queued add-on exactly like a pick would (so the pick is a cache hit), plus its collision chunks for a
-- track while the chunk cache has room and no race is running.
local function preloadOne(id: string): boolean
	local payload = ensureShared(id)
	if payload == nil then
		return false
	end
	local build = chunkPreloader
	if
		build ~= nil
		and payload.kind == "track"
		and TrackCollisionRegistry.has(id)
		and not AddonChunkCache.has(id)
		and not AddonChunkCache.isFull()
		and preloadGate()
	then
		pcall(build, id)
	end
	return true
end

pumpPreload = function()
	while true do
		local id = AddonPreload.nextJob(preloadQueue, preloadContext())
		if id == nil then
			return
		end
		task.spawn(function()
			local ok, res = pcall(preloadOne, id)
			AddonPreload.finish(preloadQueue, id, ok and res == true)
			task.wait(PRELOAD_PACE_SECONDS)
			pumpPreload()
		end)
	end
end

-- Queues `player`'s installed add-ons (all of them, or just `only`). Never touches an add-on that is not installed.
function AddonService.preloadInstalled(player: Player, only: { string }?)
	local installed = only or AddonLibrary.list(library, userIdOf(player))
	if only ~= nil then
		local checked: { string } = {}
		for _, id in only do
			if AddonLibrary.isInstalled(library, userIdOf(player), id) then
				table.insert(checked, id)
			end
		end
		installed = checked
	end
	AddonPreload.enqueueInstalled(preloadQueue, player, holder.merged, installed)
	task.defer(pumpPreload)
end

function AddonService.start(remotesFolder: Folder)
	if started then
		return
	end
	started = true
	AddonService.bindRemotes(remotesFolder)
	Players.PlayerAdded:Connect(function(player)
		-- The installed list loads first; the player's installed add-ons (never the rest of the catalog) then
		-- queue for the background preload so choosing one is a cache hit.
		task.spawn(function()
			AddonLibrary.load(library, userIdOf(player))
			if player.Parent ~= nil then
				AddonService.preloadInstalled(player, nil)
			end
		end)
		-- Late joiners learn about add-ons already streamed in. Add-ons that were only preloaded are not replayed:
		-- nobody asked for them yet, and PrepareAddon / prepareForRace deliver them when somebody does.
		local re = runtimeRemote
		if re ~= nil then
			local sent = sentTo[player]
			if sent == nil then
				sent = {}
				sentTo[player] = sent
			end
			for id, loaded in loader.cache do
				if broadcastIds[id] and dataRegistered[id] then
					local payload: { [string]: any } = { id = id, kind = loaded.hydrated.kind, entry = loaded.entry }
					payload.trackData = loaded.hydrated.trackData
					payload.arenaData = loaded.hydrated.arenaData
					payload.eggs = loaded.hydrated.eggs
					payload.kartData = loaded.hydrated.kartData
					sent[id] = os.clock()
					re:FireClient(player, payload)
				end
			end
		end
	end)
	Players.PlayerRemoving:Connect(function(player)
		AddonLibrary.release(library, userIdOf(player))
		AddonPreload.release(preloadQueue, player)
		lastCallAt[player] = nil
		lastPrepareAt[player] = nil
		sentTo[player] = nil
	end)
	-- A paused preload (a race was running) restarts here once the server is idle again.
	task.spawn(function()
		while true do
			task.wait(PRELOAD_RETRY_SECONDS)
			pumpPreload()
		end
	end)
	task.spawn(function()
		while true do
			AddonService.refreshCatalog()
			task.wait(AddonCatalog.REFRESH_SECONDS)
		end
	end)
end

return AddonService
