--!strict
-- src/server/KartAssetHydrator.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Hydrates MeshPart MeshId/MeshSize in ReplicatedStorage.Assets.Karts via InsertService
-- when Rojo live-sync cannot write MeshPart.MeshId directly from .model.json.

local AssetService = game:GetService("AssetService")
local InsertService = game:GetService("InsertService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaData = require(Shared.track.ArenaData)
local ItemBoundsData = require(Shared.items.ItemBoundsData)
local KartBoundsData = require(Shared.kart.KartBoundsData)

local KartAssetHydrator = {}
local hydratedKartCache: { [string]: boolean } = {}
local inFlightKarts: { [string]: boolean } = {}
local meshTemplateCache: { [string]: MeshPart } = {}
local meshTemplatePending: { [string]: boolean } = {}
local skinnedTemplateCache: { [string]: MeshPart } = {}
local skinnedTemplatePending: { [string]: boolean } = {}

local function getTargetCollisionFidelity(placeholder: MeshPart): Enum.CollisionFidelity
	if placeholder:GetAttribute("DesiredCollisionFidelity") == "PreciseConvexDecomposition" then
		return Enum.CollisionFidelity.PreciseConvexDecomposition
	end
	return placeholder.CollisionFidelity
end

local function needsHydration(placeholder: MeshPart): boolean
	if placeholder.MeshId == "" or placeholder.MeshSize.Magnitude <= 1e-4 then
		return true
	end
	-- A skinned kart part is only complete once its imported Bones are present.
	if placeholder:GetAttribute("KartSkinned") == true and placeholder:FindFirstChildWhichIsA("Bone", true) == nil then
		return true
	end
	local expX = placeholder:GetAttribute("ExpectedMeshSizeX")
	local expY = placeholder:GetAttribute("ExpectedMeshSizeY")
	local expZ = placeholder:GetAttribute("ExpectedMeshSizeZ")
	if type(expX) == "number" and type(expY) == "number" and type(expZ) == "number" then
		local ms = placeholder.MeshSize
		if math.abs(ms.X - expX) > 0.05 or math.abs(ms.Y - expY) > 0.05 or math.abs(ms.Z - expZ) > 0.05 then
			return true
		end
	end
	if placeholder:GetAttribute("DesiredCollisionFidelity") == "PreciseConvexDecomposition" then
		return placeholder.CollisionFidelity ~= Enum.CollisionFidelity.PreciseConvexDecomposition
	end
	return false
end

local function getOrFetchMeshTemplate(rawAssetId: string, targetFidelity: Enum.CollisionFidelity): (boolean, any)
	local cacheKey = rawAssetId .. "|" .. targetFidelity.Name
	while meshTemplatePending[cacheKey] do
		task.wait()
	end
	local cached = meshTemplateCache[cacheKey]
	if cached then
		return true, cached:Clone()
	end
	meshTemplatePending[cacheKey] = true
	local ok, createdOrErr = pcall(function(): MeshPart
		return InsertService:CreateMeshPartAsync(rawAssetId, targetFidelity, Enum.RenderFidelity.Precise)
	end)
	meshTemplatePending[cacheKey] = nil
	if ok then
		meshTemplateCache[cacheKey] = createdOrErr :: MeshPart
		return true, (createdOrErr :: MeshPart):Clone()
	end
	return false, createdOrErr
end

local function countBones(part: MeshPart): number
	local n = 0
	for _, d in part:GetDescendants() do
		if d:IsA("Bone") then
			n += 1
		end
	end
	return n
end

-- A skinned kart part must come from its Model asset: InsertService:CreateMeshPartAsync returns the mesh without the
-- Bone instances the importer created, so Bone.Transform would have nothing to drive (tools/stk2rbx/kart_skin.py).
local function getOrFetchSkinnedTemplate(modelAssetId: string, expectedBones: number): (boolean, any)
	while skinnedTemplatePending[modelAssetId] do
		task.wait()
	end
	local cached = skinnedTemplateCache[modelAssetId]
	if cached then
		return true, cached:Clone()
	end
	skinnedTemplatePending[modelAssetId] = true
	local ok, resultOrErr = pcall(function(): MeshPart
		local id = tonumber(modelAssetId)
		if id == nil then
			error("bad model asset id " .. modelAssetId)
		end
		local container = AssetService:LoadAssetAsync(id)
		local mesh = container:FindFirstChildWhichIsA("MeshPart", true)
		if mesh == nil then
			container:Destroy()
			error("no MeshPart in model asset " .. modelAssetId)
		end
		local bones = countBones(mesh)
		if bones == 0 or (expectedBones > 0 and bones ~= expectedBones) then
			container:Destroy()
			error(string.format("model asset %s has %d Bones, expected %d", modelAssetId, bones, expectedBones))
		end
		mesh.Parent = nil
		container:Destroy()
		return mesh
	end)
	skinnedTemplatePending[modelAssetId] = nil
	if ok then
		skinnedTemplateCache[modelAssetId] = resultOrErr :: MeshPart
		return true, (resultOrErr :: MeshPart):Clone()
	end
	return false, resultOrErr
end

local function hydrateMeshPart(placeholder: MeshPart): MeshPart?
	local targetFidelity = getTargetCollisionFidelity(placeholder)
	-- Rojo .model.json writes MeshId without MeshSize; zero MeshSize or stale ExpectedMeshSize distorts Size.
	if not needsHydration(placeholder) then
		return placeholder
	end

	local rawAssetId = placeholder:GetAttribute("MeshAssetId")
	if type(rawAssetId) ~= "string" or rawAssetId == "" then
		rawAssetId = placeholder.MeshId
	end
	if type(rawAssetId) ~= "string" or rawAssetId == "" then
		return nil
	end

	local ok, createdOrErr = false, nil :: any
	local skinnedModelId = placeholder:GetAttribute("KartModelAssetId")
	if
		placeholder:GetAttribute("KartSkinned") == true
		and type(skinnedModelId) == "string"
		and skinnedModelId ~= ""
	then
		local expected = placeholder:GetAttribute("KartBoneCount")
		ok, createdOrErr = getOrFetchSkinnedTemplate(skinnedModelId, if type(expected) == "number" then expected else 0)
		if ok then
			-- CollisionFidelity / RenderFidelity cannot be written by a runtime Script (PluginOrOpenCloud capability):
			-- the loaded part keeps the asset defaults, which is fine for a part with CanCollide / CanQuery off.
			local mesh = createdOrErr :: MeshPart
			for _, child in mesh:GetChildren() do
				-- A SurfaceAppearance left by the glb import would override the TextureID applied below.
				if child:IsA("SurfaceAppearance") then
					child:Destroy()
				end
			end
		else
			warn(
				string.format(
					"[OpenKart] Skinned kart part %s fell back to its static mesh: %s",
					placeholder.Name,
					tostring(createdOrErr)
				)
			)
		end
	end
	if not ok then
		ok, createdOrErr = getOrFetchMeshTemplate(rawAssetId, targetFidelity)
	end
	if not ok then
		warn(
			string.format(
				"[OpenKart] Failed to hydrate MeshPart %s (%s): %s",
				placeholder.Name,
				rawAssetId,
				tostring(createdOrErr)
			)
		)
		return nil
	end
	local created = createdOrErr :: MeshPart

	created.Name = placeholder.Name
	created.Anchored = placeholder.Anchored
	created.CanCollide = placeholder.CanCollide
	created.CanTouch = placeholder.CanTouch
	created.CanQuery = placeholder.CanQuery
	created.Massless = placeholder.Massless
	created.DoubleSided = placeholder.DoubleSided
	created.Transparency = placeholder.Transparency
	created.CastShadow = placeholder.CastShadow
	created.Size = placeholder.Size
	created.CFrame = placeholder.CFrame
	created.Color = placeholder.Color
	created.Material = placeholder.Material
	created.TextureID = placeholder.TextureID

	for attrName, attrVal in placeholder:GetAttributes() do
		created:SetAttribute(attrName, attrVal)
	end

	for _, child in placeholder:GetChildren() do
		child.Parent = created
	end

	created.Parent = placeholder.Parent
	placeholder:Destroy()
	return created
end

function KartAssetHydrator.assertSubmeshBounds(model: Model, expectedByPart: { [string]: { number } }, tol: number?)
	local tolerance = tol or 0.01
	for partName, exp in expectedByPart do
		local child = model:FindFirstChild(partName)
		if not (child and child:IsA("MeshPart")) then
			error(string.format("[OpenKart] Missing MeshPart '%s' in %s", partName, model.Name))
		end
		local mp = child :: MeshPart
		if mp.MeshId == "" or mp.MeshSize.Magnitude <= 1e-4 then
			error(
				string.format(
					"[OpenKart] Unhydrated MeshPart '%s' in %s (MeshId='%s', MeshSize=%.4f,%.4f,%.4f)",
					partName,
					model.Name,
					mp.MeshId,
					mp.MeshSize.X,
					mp.MeshSize.Y,
					mp.MeshSize.Z
				)
			)
		end
		local expX = math.max(exp[1], 0.05)
		local expY = math.max(exp[2], 0.05)
		local expZ = math.max(exp[3], 0.05)
		local dx = math.abs(mp.Size.X - expX)
		local dy = math.abs(mp.Size.Y - expY)
		local dz = math.abs(mp.Size.Z - expZ)
		-- MeshSize is the raw mesh extent, except that Roblox pads a zero-thickness mesh (a flat quad) to 0.05 studs.
		local mdx = math.min(math.abs(mp.MeshSize.X - exp[1]), math.abs(mp.MeshSize.X - expX))
		local mdy = math.min(math.abs(mp.MeshSize.Y - exp[2]), math.abs(mp.MeshSize.Y - expY))
		local mdz = math.min(math.abs(mp.MeshSize.Z - exp[3]), math.abs(mp.MeshSize.Z - expZ))
		if
			dx > tolerance
			or dy > tolerance
			or dz > tolerance
			or mdx > tolerance
			or mdy > tolerance
			or mdz > tolerance
		then
			error(
				string.format(
					"[OpenKart] Bounds mismatch on %s.%s: Size=(%.4f,%.4f,%.4f) MeshSize=(%.4f,%.4f,%.4f) expected=(%.4f,%.4f,%.4f)",
					model.Name,
					partName,
					mp.Size.X,
					mp.Size.Y,
					mp.Size.Z,
					mp.MeshSize.X,
					mp.MeshSize.Y,
					mp.MeshSize.Z,
					exp[1],
					exp[2],
					exp[3]
				)
			)
		end
	end
end

local function hydrateModelFolder(folder: Instance?, boundsLookup: { [string]: { [string]: { number } } }?): number
	if folder == nil then
		return 0
	end
	local toHydrate: { { model: Model, part: MeshPart } } = {}
	local models: { Model } = {}
	for _, assetModel in folder:GetChildren() do
		if assetModel:IsA("MeshPart") then
			if needsHydration(assetModel) then
				table.insert(toHydrate, { model = assetModel :: any, part = assetModel })
			end
		elseif assetModel:IsA("Model") then
			table.insert(models, assetModel)
			for _, child in assetModel:GetChildren() do
				if child:IsA("MeshPart") and needsHydration(child) then
					table.insert(toHydrate, { model = assetModel, part = child })
				end
			end
		end
	end

	-- Parallelize network hydration when dev live-sync leaves MeshSize == 0; baked .rbxmx skips completely.
	local hydratedCount = 0
	if #toHydrate > 0 then
		local t0 = os.clock()
		local pending = #toHydrate
		for _, item in toHydrate do
			task.spawn(function()
				local mp = hydrateMeshPart(item.part)
				if mp ~= nil and mp.MeshId ~= "" and mp.MeshSize.Magnitude > 1e-4 then
					hydratedCount += 1
				end
				pending -= 1
			end)
		end
		while pending > 0 do
			task.wait()
		end
		print(
			string.format(
				"[OpenKart] Parallel hydrated %d/%d MeshParts in %s (%.1f ms)",
				hydratedCount,
				#toHydrate,
				folder.Name,
				(os.clock() - t0) * 1000
			)
		)
	end

	for _, assetModel in models do
		local allReady = true
		for _, child in assetModel:GetChildren() do
			if child:IsA("MeshPart") and (child.MeshId == "" or child.MeshSize.Magnitude <= 1e-4) then
				allReady = false
				break
			end
		end
		if allReady and boundsLookup ~= nil then
			local expected = boundsLookup[assetModel.Name]
			if expected ~= nil then
				KartAssetHydrator.assertSubmeshBounds(assetModel, expected, ItemBoundsData.TOLERANCE_STUDS)
			end
		end
		assetModel:SetAttribute("MeshesHydrated", allReady)
	end

	return hydratedCount
end

-- Lazy per-kart hydration: hydrates only the requested kart template on demand (never the full roster at boot).
function KartAssetHydrator.hydrateKart(kartId: string): boolean
	if hydratedKartCache[kartId] then
		return true
	end
	while inFlightKarts[kartId] do
		task.wait(0.05)
	end
	if hydratedKartCache[kartId] then
		return true
	end
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	local kartsFolder = if assets then assets:FindFirstChild("Karts") else nil
	if kartsFolder == nil then
		return false
	end
	local template = kartsFolder:FindFirstChild(kartId)
	if not (template and template:IsA("Model")) then
		return false
	end

	inFlightKarts[kartId] = true
	local toHydrate: { MeshPart } = {}
	for _, child in template:GetChildren() do
		if child:IsA("MeshPart") and needsHydration(child) then
			table.insert(toHydrate, child)
		end
	end
	if #toHydrate > 0 then
		local t0 = os.clock()
		local pending = #toHydrate
		local hydratedCount = 0
		for _, part in toHydrate do
			task.spawn(function()
				local mp = hydrateMeshPart(part)
				if mp ~= nil and mp.MeshId ~= "" and mp.MeshSize.Magnitude > 1e-4 then
					hydratedCount += 1
				end
				pending -= 1
			end)
		end
		while pending > 0 do
			task.wait()
		end
		print(
			string.format(
				"[OpenKart] Lazy hydrated kart '%s' (%d/%d MeshParts in %.1f ms)",
				kartId,
				hydratedCount,
				#toHydrate,
				(os.clock() - t0) * 1000
			)
		)
	end

	local allReady = true
	for _, child in template:GetChildren() do
		if child:IsA("MeshPart") and (child.MeshId == "" or child.MeshSize.Magnitude <= 1e-4) then
			allReady = false
			break
		end
	end
	if allReady then
		local expected = KartBoundsData.karts[kartId]
		if expected ~= nil then
			KartAssetHydrator.assertSubmeshBounds(template, expected, KartBoundsData.TOLERANCE_STUDS)
		end
		hydratedKartCache[kartId] = true
	end
	template:SetAttribute("MeshesHydrated", allReady)
	inFlightKarts[kartId] = nil
	return allReady
end

-- Lazy per-track hydration of the template in ServerStorage.Assets.Tracks (only the track about to be
-- cloned into Workspace is ever hydrated, never the whole catalog).
local hydratedTrackCache: { [string]: boolean } = {}
local inFlightTracks: { [string]: boolean } = {}

function KartAssetHydrator.getTrackTemplate(trackId: string): Model?
	local assets = ServerStorage:FindFirstChild("Assets")
	local tracksFolder = if assets then assets:FindFirstChild("Tracks") else nil
	local template = if tracksFolder then tracksFolder:FindFirstChild(trackId) else nil
	if template ~= nil and template:IsA("Model") then
		return template
	end
	return nil
end

function KartAssetHydrator.hydrateTrack(trackId: string): boolean
	while inFlightTracks[trackId] do
		task.wait(0.05)
	end
	if hydratedTrackCache[trackId] then
		return true
	end
	local template = KartAssetHydrator.getTrackTemplate(trackId)
	if template == nil then
		return false
	end
	inFlightTracks[trackId] = true
	local count = 0
	for _, subFolder in template:GetChildren() do
		if subFolder:IsA("Folder") then
			count += hydrateModelFolder(subFolder, nil)
		end
	end
	local ready = true
	for _, desc in template:GetDescendants() do
		if desc:IsA("MeshPart") and (desc.MeshId == "" or desc.MeshSize.Magnitude <= 1e-4) then
			ready = false
			break
		end
	end
	template:SetAttribute("MeshesHydrated", ready)
	hydratedTrackCache[trackId] = ready
	inFlightTracks[trackId] = nil
	print(
		string.format(
			"[OpenKart] Hydrated track '%s' (%d MeshParts replaced, ready=%s)",
			trackId,
			count,
			tostring(ready)
		)
	)
	return ready
end

-- A soccer ball with its own look (xr_soccer: green geodesic mesh and texture, scene.xml glow) is published as
-- ReplicatedStorage.Assets.Items["soccer_ball_<trackId>"] for ArenaPresenter. If the mesh cannot be fetched, the shared
-- soccer ball is published under that name so the field still has a ball. Returns whether the own mesh was hydrated.
function KartAssetHydrator.hydrateBallVisual(trackId: string): boolean
	local data = ArenaData.get(trackId)
	local visual = if data ~= nil and data.ball ~= nil then data.ball.visual else nil
	if visual == nil then
		return false
	end
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	local items = if assets then assets:FindFirstChild("Items") else nil
	if items == nil then
		return false
	end
	local name = "soccer_ball_" .. trackId
	if items:FindFirstChild(name) ~= nil then
		return true
	end
	local ok, createdOrErr = getOrFetchMeshTemplate(visual.meshId, Enum.CollisionFidelity.Box)
	if not ok then
		warn(
			string.format(
				"[OpenKart] Failed to hydrate ball mesh %s for %s: %s",
				visual.meshId,
				trackId,
				tostring(createdOrErr)
			)
		)
		local shared = items:FindFirstChild("soccer_ball")
		if shared ~= nil and items:FindFirstChild(name) == nil then
			local fallback = shared:Clone()
			fallback.Name = name
			fallback.Parent = items
		end
		return false
	end
	if items:FindFirstChild(name) ~= nil then
		return true -- another thread hydrated it while this one waited on the fetch
	end
	local main = createdOrErr :: MeshPart
	main.Name = "Main"
	main.Anchored = true
	main.CanCollide = false
	main.CanTouch = false
	main.CanQuery = false
	main.Massless = true
	main.TextureID = visual.textureId
	local model = Instance.new("Model")
	model.Name = name
	main.Parent = model
	model.PrimaryPart = main
	model:SetAttribute("MeshesHydrated", main.MeshSize.Magnitude > 1e-4)
	model.Parent = items
	return true
end

function KartAssetHydrator.hydrateAll(): number
	local t0 = os.clock()
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	if assets == nil then
		return 0
	end
	-- Boot hydrates ONLY Items (0 karts at boot: karts hydrate lazily on preview/race; tracks hydrate in hydrateTrack).
	local kartsCount = 0
	local itemBounds: { [string]: { [string]: { number } } } = {}
	for itemId, subs in ItemBoundsData.items do
		local byPart: { [string]: { number } } = {}
		for partName, info in subs do
			byPart[partName] = info.size
		end
		itemBounds[itemId] = byPart
	end
	local itemsCount = hydrateModelFolder(assets:FindFirstChild("Items"), itemBounds)
	print(
		string.format(
			"[OpenKart] HydrateAll total=%.1f ms (karts=%d items=%d; tracks hydrate lazily)",
			(os.clock() - t0) * 1000,
			kartsCount,
			itemsCount
		)
	)
	local itemsFolder = assets:FindFirstChild("Items")
	if itemsFolder then
		for _, itemModel in itemsFolder:GetChildren() do
			if itemModel:IsA("Model") then
				for _, child in itemModel:GetChildren() do
					if child:IsA("BasePart") and not child:IsA("MeshPart") then
						error(
							string.format(
								"[OpenKart] Non-MeshPart '%s' found in item template '%s'",
								child.Name,
								itemModel.Name
							)
						)
					end
				end
				local expected = itemBounds[itemModel.Name]
				if expected ~= nil then
					KartAssetHydrator.assertSubmeshBounds(itemModel, expected, ItemBoundsData.TOLERANCE_STUDS)
				end
			end
		end
	end
	return kartsCount + itemsCount
end

return table.freeze(KartAssetHydrator)
