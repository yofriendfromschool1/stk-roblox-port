--!strict
-- src/server/GreyboxKartServer.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Server-authoritative 120 Hz KartSolver simulation broadcasting 30 Hz state snapshots over
-- UnreliableRemoteEvent (no replicated anchored visual parts; client renders & predicts locally).

local AssetService = game:GetService("AssetService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AIController = require(Shared.ai.AIController)
local ArenaData = require(Shared.track.ArenaData)
local ArenaModeTuning = require(Shared.race.modes.ArenaModeTuning)
local ArenaSession = require(Shared.race.modes.ArenaSession)
local CheckManager = require(Shared.race.CheckManager)
local CheckTrigger = require(Shared.race.CheckTrigger)
local RaceGrid = require(Shared.race.RaceGrid)
local EdgeRescue = require(Shared.sim.EdgeRescue)
local FixedStep = require(Shared.sim.FixedStep)
local Flyable = require(Shared.sim.Flyable)
local GhostCodec = require(Shared.replay.GhostCodec)
local GhostRecorder = require(Shared.replay.GhostRecorder)
local AchievementService = require("./AchievementService")
local TimeTrialSanity = require(Shared.achievements.TimeTrialSanity)
local GhostStore = require("./GhostStore")
local HighscoreStore = require("./HighscoreStore")
local GhostStoreCore = require(Shared.replay.GhostStoreCore)
local RankingEngine = require(Shared.ranking.RankingEngine)
local RankingStore = require("./RankingStore")
local GreyboxArenaData = require(Shared.track.GreyboxArenaData)
local BallSnapshotGate = require(Shared.net.BallSnapshotGate)
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local NetCodec = require(Shared.net.NetCodec)
local ServerInputBuffer = require(Shared.net.ServerInputBuffer)
local SnapshotThrottle = require(Shared.net.SnapshotThrottle)
local SpectatorRoster = require(Shared.net.SpectatorRoster)
local ItemEffectState = require(Shared.sim.ItemEffectState)
local ItemTuning = require(Shared.ItemTuning)
local ItemWorld = require(Shared.items.ItemWorld)
local AddonChunkCache = require("./AddonChunkCache")
local AddonService = require("./AddonService")
local KartAssetHydrator = require("./KartAssetHydrator")
local AiDebugStats = require("./AiDebugStats")
local KartSolver = require(Shared.sim.KartSolver)
local KartTuning = require(Shared.KartTuning)
local LiveJoinHold = require(Shared.sim.LiveJoinHold)
local LiveJoinPolicy = require(Shared.net.LiveJoinPolicy)
local LobbyState = require(Shared.net.LobbyState)
local AfkPolicy = require(Shared.net.AfkPolicy)
local Math3D = require(Shared.sim.Math3D)
local MenuFlow = require(Shared.menu.MenuFlow)
local EasterEggHunt = require(Shared.race.modes.EasterEggHunt)
local EasterEggSets = require(Shared.track.EasterEggSets)
local EggHuntRecords = require("./EggHuntRecords")
local FollowTheLeader = require(Shared.race.modes.FollowTheLeader)
local FtlPace = require(Shared.ai.FtlPace)
local GrandPrix = require(Shared.race.modes.GrandPrix)
local ModeDirector = require(Shared.race.modes.ModeDirector)
local RaceModeTuning = require(Shared.race.modes.RaceModeTuning)
local Units = require(Shared.Units)
local OnlineLayoutMath = require(Shared.ui.OnlineLayoutMath)
local PowerupManager = require(Shared.items.PowerupManager)
local RaceLoadState = require(Shared.race.RaceLoadState)
local RaceState = require(Shared.sim.RaceState)
local ReservedLobbyService = require("./ReservedLobbyService")
local ArtistDebug = require(Shared.debug.ArtistDebug)
local FreeFlyMath = require(Shared.debug.FreeFlyMath)
local ServerNameFilter = require("./ServerNameFilter")
local VrPoseRelay = require("./VrPoseRelay")
local SfxEvents = require(Shared.audio.SfxEvents)
local RobloxWorldQuery = require(Shared.sim.RobloxWorldQuery)
local SandtrackRoadProbeData = require(Shared.track.SandtrackRoadProbeData)
local SettingsStore = require("./SettingsStore")
local SkinVariantPalette = require(Shared.settings.SkinVariantPalette)
local Standings = require(Shared.race.Standings)
local SoccerWorld = require(Shared.race.modes.SoccerWorld)
local TeamAssign = require(Shared.race.modes.TeamAssign)
local TestDummyKart = require(Shared.race.TestDummyKart)
local TrackObjectWorld = require(Shared.sim.TrackObjectWorld)
local SurfaceMaterials = require(Shared.track.SurfaceMaterials)
local TrackCollisionRegistry = require("./trackdata/TrackCollisionRegistry")
local TrackRegistry = require(Shared.track.TrackRegistry)

type PlayerKartEntry = {
	player: Player,
	state: KartSolver.KartState,
	progress: AIController.AIState,
	input: KartSolver.KartInput,
	inputBuffer: ServerInputBuffer.State,
	throttle: SnapshotThrottle.State,
	resetSeq: number,
	resetRequested: boolean,
	forceSnapshot: boolean,
	resetNoticeText: string,
	resetNoticeExpirySec: number,
	lastDiagLogSec: number,
	lastLoggedSweepCount: number,
	lastHornSec: number,
	ghostRecorder: GhostRecorder.RecorderState?,
}

local DEBUG_ALLOW_NITRO_GRANT = RunService:IsStudio()

local SNAPSHOT_INTERVAL_SEC = 1 / GreyboxProtocol.SNAPSHOT_RATE_HZ
-- Comfortably more than two chassis lengths (KartTuning chassis.length).
local CONTACT_RESEND_METERS = 5.0

local RBX_MATERIALS: { [string]: Enum.Material } = {
	Concrete = Enum.Material.Concrete,
	Sand = Enum.Material.Sand,
	Slate = Enum.Material.Slate,
	Glass = Enum.Material.Glass,
	Sandstone = Enum.Material.Sandstone,
	Neon = Enum.Material.Neon,
}

local GreyboxKartServer = {}

local function addLabel(parent: BasePart, text: string, yOffsetStuds: number, color: Color3?)
	local billboard = Instance.new("BillboardGui")
	billboard.Name = "PatchLabel"
	billboard.Size = UDim2.fromOffset(220, 32)
	billboard.StudsOffset = Vector3.new(0, yOffsetStuds, 0)
	billboard.AlwaysOnTop = false
	billboard.MaxDistance = 120
	billboard.Parent = parent

	local label = Instance.new("TextLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundColor3 = Color3.fromRGB(14, 16, 22)
	label.BackgroundTransparency = 0.25
	label.BorderSizePixel = 0
	label.Font = Enum.Font.Code
	label.TextSize = 14
	label.TextColor3 = color or Color3.fromRGB(240, 244, 250)
	label.Text = text
	label.Parent = billboard
end

local function makeSurfacePart(
	parent: Instance,
	name: string,
	size: Vector3,
	cf: CFrame,
	color: Color3,
	material: Enum.Material,
	surfaceMaterialName: string,
	canCollide: boolean?,
	transparency: number?
): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	local collide = if canCollide ~= nil then canCollide else true
	part.CanCollide = collide
	part.CanTouch = false
	part.CanQuery = collide
	part.Size = size
	part.CFrame = cf
	part.Color = color
	part.Material = material
	part.Transparency = transparency or 0
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	part:SetAttribute("SurfaceMaterial", surfaceMaterialName)
	part.Parent = parent
	return part
end

local function buildThinRoadMeshProbe(parent: Instance): MeshPart?
	local ok, result = pcall(function(): MeshPart
		local em = AssetService:CreateEditableMesh()
		local vIds: { number } = table.create(#SandtrackRoadProbeData.vertices)
		for i, v in SandtrackRoadProbeData.vertices do
			vIds[i] = em:AddVertex(Vector3.new(v[1], v[2], v[3]))
		end
		for _, tri in SandtrackRoadProbeData.triangles do
			em:AddTriangle(vIds[tri[1]], vIds[tri[2]], vIds[tri[3]])
		end
		return AssetService:CreateMeshPartAsync(Content.fromObject(em), {
			CollisionFidelity = Enum.CollisionFidelity.PreciseConvexDecomposition,
			RenderFidelity = Enum.RenderFidelity.Precise,
		})
	end)

	if not ok then
		warn("[OpenKart] SandtrackRoadProbe CreateMeshPartAsync failed: " .. tostring(result))
		return nil
	end

	local meshPart = result
	meshPart.Name = "SandtrackRoadProbe"
	meshPart.Anchored = true
	meshPart.CanCollide = true
	meshPart.CanTouch = false
	meshPart.CanQuery = true
	meshPart.DoubleSided = true
	meshPart.Color = Color3.fromRGB(70, 75, 84)
	meshPart.Material = Enum.Material.Asphalt
	-- CreateMeshPartAsync preserves local vertex origin (min_y = 0), so place cleanly at ground Y = 0.05
	meshPart.CFrame = CFrame.new(-18, 0.05, -36)
	meshPart:SetAttribute("SurfaceMaterial", SandtrackRoadProbeData.sourceMaterial)
	meshPart:SetAttribute("ProbeTriangles", #SandtrackRoadProbeData.triangles)
	meshPart:SetAttribute("SourceTrack", SandtrackRoadProbeData.sourceTrack)
	meshPart.Parent = parent
	addLabel(meshPart, "SANDTRACK ROAD PROBE (64 tris)", 3.0, Color3.fromRGB(165, 225, 255))
	return meshPart
end

local function createGreyboxArena(): (Folder, BasePart)
	local existingArena = Workspace:FindFirstChild(GreyboxProtocol.ARENA_NAME)
	if existingArena and existingArena:IsA("Model") then
		local existingSurfaces = existingArena:FindFirstChild("Surfaces")
		if existingSurfaces and existingSurfaces:IsA("Folder") and existingArena.PrimaryPart then
			return existingSurfaces, existingArena.PrimaryPart
		end
	end

	local arena = Instance.new("Model")
	arena.Name = GreyboxProtocol.ARENA_NAME
	arena.ModelStreamingMode = Enum.ModelStreamingMode.Persistent

	local surfaces = Instance.new("Folder")
	surfaces.Name = "Surfaces"
	surfaces.Parent = arena

	local primaryRoad: BasePart? = nil
	for _, box in GreyboxArenaData.boxes do
		local cf = CFrame.new(box.pos[1], box.pos[2], box.pos[3])
			* CFrame.Angles(math.rad(box.rotDeg[1]), math.rad(box.rotDeg[2]), math.rad(box.rotDeg[3]))
		local part = makeSurfacePart(
			surfaces,
			box.name,
			Vector3.new(box.size[1], box.size[2], box.size[3]),
			cf,
			Color3.fromRGB(box.colorRgb[1], box.colorRgb[2], box.colorRgb[3]),
			RBX_MATERIALS[box.rbxMaterial] or Enum.Material.Concrete,
			box.material,
			box.canCollide,
			box.transparency
		)
		if box.isPrimary then
			primaryRoad = part
		end
		if box.label and box.labelY and box.labelColorRgb then
			addLabel(
				part,
				box.label,
				box.labelY,
				Color3.fromRGB(box.labelColorRgb[1], box.labelColorRgb[2], box.labelColorRgb[3])
			)
		end
	end
	assert(primaryRoad ~= nil, "GreyboxArenaData missing isPrimary box")
	local primaryPart: BasePart = primaryRoad

	-- Real sandtrack road.jpg thin-mesh collision probe (64 tris)
	buildThinRoadMeshProbe(surfaces)

	-- Flush non-collidable, non-queryable visual grid lines
	local planeSize = GreyboxArenaData.planeSizeStuds
	local half = planeSize * 0.5
	local gridSpacing = GreyboxArenaData.gridSpacingStuds

	local gridFolder = Instance.new("Folder")
	gridFolder.Name = "GridLines"
	gridFolder.Parent = arena

	for offset = -half, half, gridSpacing do
		local isCenter = (offset == 0)
		local thickness = if isCenter then 0.35 else 0.12
		local color = if isCenter then Color3.fromRGB(220, 185, 70) else Color3.fromRGB(98, 102, 110)

		local lineX = Instance.new("Part")
		lineX.Name = "GridX_" .. tostring(offset)
		lineX.Anchored = true
		lineX.CanCollide = false
		lineX.CanTouch = false
		lineX.CanQuery = false
		lineX.Material = Enum.Material.SmoothPlastic
		lineX.Color = color
		lineX.Size = Vector3.new(planeSize, 0.02, thickness)
		lineX.CFrame = CFrame.new(0, 0.005, offset)
		lineX.Parent = gridFolder

		local lineZ = Instance.new("Part")
		lineZ.Name = "GridZ_" .. tostring(offset)
		lineZ.Anchored = true
		lineZ.CanCollide = false
		lineZ.CanTouch = false
		lineZ.CanQuery = false
		lineZ.Material = Enum.Material.SmoothPlastic
		lineZ.Color = color
		lineZ.Size = Vector3.new(thickness, 0.02, planeSize)
		lineZ.CFrame = CFrame.new(offset, 0.005, 0)
		lineZ.Parent = gridFolder
	end

	arena.PrimaryPart = primaryPart
	arena.Parent = Workspace
	return surfaces, primaryPart
end

local function sanitizeInput(raw: any): (KartSolver.KartInput, number, boolean, boolean)
	if type(raw) ~= "table" then
		return { accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false },
			0,
			false,
			false
	end
	local seq = if type(raw.seq) == "number" and raw.seq == raw.seq then math.floor(raw.seq) else 0
	local accel = if type(raw.accel) == "number" and raw.accel == raw.accel then math.clamp(raw.accel, 0, 1) else 0
	local steer = if type(raw.steer) == "number" and raw.steer == raw.steer then math.clamp(raw.steer, -1, 1) else 0
	local brake = raw.brake == true
	local drift = raw.drift == true
	local nitro = raw.nitro == true
	local fire = raw.fire == true
	local lookBack = raw.lookBack == true
	local reset = raw.reset == true
	local grantNitro = raw.debugGrantNitro == true
	return {
		accel = accel,
		brake = brake,
		steer = steer,
		drift = drift,
		nitro = nitro,
		fire = fire,
		lookBack = lookBack,
	},
		seq,
		reset,
		grantNitro
end

-- Fragment ids stay per player for the life of the server, so a respawned kart never reuses one.
local snapshotIds: { [Player]: number } = setmetatable({}, { __mode = "k" }) :: any

local function fireSnapshotPacket(
	telemetryRemote: UnreliableRemoteEvent,
	entry: PlayerKartEntry,
	currentTick: number,
	now: number,
	itemWorld: ItemWorld.ItemWorldState,
	flyableWorld: Flyable.FlyableWorldState,
	remoteKarts: { GreyboxProtocol.RemoteKartState },
	ballNet: { number }?
)
	local notice = if now < entry.resetNoticeExpirySec then entry.resetNoticeText else ""
	local inputBuffer = entry.inputBuffer
	local echoMs = inputBuffer.echoClientTimeMs
	local payload, noticeArg = GreyboxProtocol.packSnapshot(
		currentTick,
		ServerInputBuffer.ackSeq(inputBuffer, currentTick),
		entry.resetSeq,
		KartSolver.captureNetState(entry.state, itemWorld, flyableWorld),
		notice,
		remoteKarts,
		Workspace:GetServerTimeNow(),
		{
			net = {
				minDepth = ServerInputBuffer.minDepth(inputBuffer),
				epoch = inputBuffer.epoch,
				echoMs = echoMs,
				holdMs = math.floor((os.clock() - inputBuffer.echoReceivedAt) * 1000),
				missed = inputBuffer.missed,
				late = inputBuffer.late,
			},
			ball = ballNet,
		}
	)
	local id = (snapshotIds[entry.player] or 0) + 1
	snapshotIds[entry.player] = id
	for _, packet in NetCodec.fragment(payload, id) do
		telemetryRemote:FireClient(entry.player, packet, noticeArg)
	end
end

-- A spectator owns no kart: the same snapshot stream without own-kart state (docs/decisions.md section 35).
local function fireSpectatorPacket(
	telemetryRemote: UnreliableRemoteEvent,
	player: Player,
	currentTick: number,
	itemWorld: ItemWorld.ItemWorldState,
	flyableWorld: Flyable.FlyableWorldState,
	remoteKarts: { GreyboxProtocol.RemoteKartState },
	ballNet: { number }?,
	raceTick: number,
	racePhase: string
)
	local payload = GreyboxProtocol.packSpectatorSnapshot(
		currentTick,
		Workspace:GetServerTimeNow(),
		remoteKarts,
		ItemWorld.captureSnapshot(itemWorld),
		Flyable.captureSnapshot(flyableWorld),
		ballNet,
		raceTick,
		racePhase
	)
	local id = (snapshotIds[player] or 0) + 1
	snapshotIds[player] = id
	for _, packet in NetCodec.fragment(payload, id) do
		telemetryRemote:FireClient(player, packet, nil)
	end
end

local function buildChunkMeshPart(chunk: TrackCollisionRegistry.CollisionChunk): (boolean, MeshPart | string)
	local minY, maxY = math.huge, -math.huge
	for i = 2, #chunk.verts, 3 do
		local y = chunk.verts[i]
		if y < minY then
			minY = y
		end
		if y > maxY then
			maxY = y
		end
	end
	local isThinDeck = (maxY - minY) < 0.10

	local function tryCreate(extrudeBackface: boolean, fidelity: Enum.CollisionFidelity): (boolean, any)
		return pcall(function(): MeshPart
			local em = AssetService:CreateEditableMesh()
			local vIds: { number } = table.create(#chunk.verts // 3)
			for i = 1, #chunk.verts, 3 do
				table.insert(vIds, em:AddVertex(Vector3.new(chunk.verts[i], chunk.verts[i + 1], chunk.verts[i + 2])))
			end
			for i = 1, #chunk.tris, 3 do
				em:AddTriangle(vIds[chunk.tris[i]], vIds[chunk.tris[i + 1]], vIds[chunk.tris[i + 2]])
			end
			if extrudeBackface then
				local thickness = if isThinDeck then 0.15 else 0.05
				local backIds: { number } = table.create(#vIds)
				for i = 1, #chunk.verts, 3 do
					table.insert(
						backIds,
						em:AddVertex(Vector3.new(chunk.verts[i], chunk.verts[i + 1] - thickness, chunk.verts[i + 2]))
					)
				end
				local dirEdges: { [number]: { [number]: boolean } } = {}
				for i = 1, #chunk.tris, 3 do
					local a, b, c = chunk.tris[i], chunk.tris[i + 1], chunk.tris[i + 2]
					em:AddTriangle(backIds[c], backIds[b], backIds[a])
					dirEdges[a] = dirEdges[a] or {}
					dirEdges[a][b] = true
					dirEdges[b] = dirEdges[b] or {}
					dirEdges[b][c] = true
					dirEdges[c] = dirEdges[c] or {}
					dirEdges[c][a] = true
				end
				for i = 1, #chunk.tris, 3 do
					local a, b, c = chunk.tris[i], chunk.tris[i + 1], chunk.tris[i + 2]
					local pairs = { { a, b }, { b, c }, { c, a } }
					for _, edge in pairs do
						local u, v = edge[1], edge[2]
						if not (dirEdges[v] and dirEdges[v][u]) then
							em:AddTriangle(vIds[u], backIds[u], backIds[v])
							em:AddTriangle(vIds[u], backIds[v], vIds[v])
						end
					end
				end
			end
			return AssetService:CreateMeshPartAsync(Content.fromObject(em), {
				CollisionFidelity = fidelity,
				RenderFidelity = Enum.RenderFidelity.Automatic,
			})
		end)
	end
	local ok, res = tryCreate(isThinDeck, Enum.CollisionFidelity.PreciseConvexDecomposition)
	if not ok and not isThinDeck then
		ok, res = tryCreate(true, Enum.CollisionFidelity.PreciseConvexDecomposition)
	end
	if not ok then
		ok, res = tryCreate(true, Enum.CollisionFidelity.Hull)
	end
	if not ok then
		ok, res = tryCreate(true, Enum.CollisionFidelity.Box)
	end
	return ok, res
end

-- Builds the invisible collision chunks of one track under `surfaces` (`batchLimit` EditableMesh builds in flight).
local function buildCollisionChunksDirect(trackId: string, surfaces: Folder, batchLimit: number)
	local chunks = TrackCollisionRegistry.load(trackId)
	if chunks == nil then
		return
	end
	local total = #chunks
	local remaining = total
	local failedCount = 0
	local doneEvent = Instance.new("BindableEvent")
	local nextIdx = 1
	local function spawnNext()
		while nextIdx <= total do
			local idx = nextIdx
			nextIdx += 1
			local chunk = chunks[idx]
			local ok, partOrErr = buildChunkMeshPart(chunk)
			if ok then
				local mp = partOrErr :: MeshPart
				mp.Name = string.format("ColChunk_%03d_%s", idx, chunk.materialStem)
				mp.Anchored = true
				mp.CanCollide = true
				mp.CanTouch = false
				mp.CanQuery = true
				mp.CastShadow = false -- invisible collision proxy: never part of the shadow map (8k-14k chunks per track)
				mp.DoubleSided = true
				mp.Transparency = 1
				mp.CFrame = CFrame.new(chunk.center[1], chunk.center[2], chunk.center[3])
				mp:SetAttribute("SurfaceMaterial", chunk.material)
				-- `modeCond` exists only in the generated data of tracks with race-mode-gated objects (tools/stk2rbx).
				local modeCond = (chunk :: any).modeCond
				if type(modeCond) == "string" then
					mp:SetAttribute("ModeCond", modeCond)
				end
				mp.Parent = surfaces
			else
				failedCount += 1
				warn(
					string.format(
						"[OpenKart] ColChunk_%03d_%s failed: %s",
						idx,
						chunk.materialStem,
						tostring(partOrErr)
					)
				)
			end
			remaining -= 1
			if remaining == 0 then
				doneEvent:Fire()
			end
		end
	end
	for _ = 1, math.min(batchLimit, total) do
		task.spawn(spawnNext)
	end
	if remaining > 0 then
		doneEvent.Event:Wait()
	end
	doneEvent:Destroy()
	assert(failedCount == 0, string.format("[OpenKart] %d %s collision chunks failed to build", failedCount, trackId))
end

-- Stock tracks build their chunks every round. Add-on tracks build them once into AddonChunkCache (also ahead of
-- time for installed add-ons, see AddonService.preloadInstalled) and every round after that clones the template:
-- the EditableMesh + CreateMeshPartAsync + convex decomposition pass of 8k-14k chunks no longer repeats.
local function buildCollisionChunks(trackId: string, surfaces: Folder)
	if not AddonService.isAddonId(trackId) then
		buildCollisionChunksDirect(trackId, surfaces, 16)
		return
	end
	local template = AddonChunkCache.ensure(trackId, function(folder: Folder)
		buildCollisionChunksDirect(trackId, folder, 16)
	end)
	if template ~= nil and AddonChunkCache.cloneInto(trackId, surfaces) then
		return
	end
	surfaces:ClearAllChildren() -- evicted mid-clone or the cache build failed: build straight into the race
	buildCollisionChunksDirect(trackId, surfaces, 16)
end

AddonService.setChunkPreloader(function(trackId: string)
	AddonChunkCache.ensure(trackId, function(folder: Folder)
		buildCollisionChunksDirect(trackId, folder, 4) -- gentle: this runs while players are in menus
	end)
end)

-- Shows/collides the objects whose scene `if=` depends on the race mode (e.g. olivermath's `isEasterEgg` ramp):
-- track.cpp evaluates the condition once at world start (track_object.cpp:L387-L443), so this runs per race.
-- Collision chunks keep CanCollide == CanQuery (asserted in loadTrackGeometry); visuals are hidden via Transparency.
local function applyModeGates(trackModel: Instance?, raceType: string?, reversed: boolean?)
	if trackModel == nil then
		return
	end
	for _, desc in trackModel:GetDescendants() do
		if desc:IsA("BasePart") then
			local cond = desc:GetAttribute("ModeCond")
			if type(cond) == "string" then
				local active = TrackObjectWorld.evalCondition(cond, reversed == true, raceType)
				if desc:FindFirstAncestor("Surfaces") ~= nil then
					desc.CanCollide = active
					desc.CanQuery = active
				else
					desc.Transparency = if active then 0 else 1
					desc.CastShadow = active
				end
			end
		end
	end
end

-- Replaces whatever track is in Workspace with `trackId`: the previous OpenKartActiveTrack clone is destroyed and
-- the template (ServerStorage.Assets.Tracks, hydrated on demand) is cloned in, so only the active track is
-- ever present in Workspace.
local function loadTrackGeometry(trackId: string): (Folder, BasePart)
	local prevLegacy = Workspace:FindFirstChild("Tracks")
	if prevLegacy then
		prevLegacy:Destroy()
	end
	local prevArena = Workspace:FindFirstChild(GreyboxProtocol.ARENA_NAME)
	if prevArena then
		prevArena:Destroy()
	end
	local prevActive = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	if prevActive then
		prevActive:Destroy()
	end

	if trackId == "openkart_arena" then
		return createGreyboxArena()
	end

	-- Add-on tracks stream in on demand (AddonService); their template lives in ServerStorage.AddonCache.
	local isAddon = AddonService.isAddonId(trackId)
	if isAddon and not AddonService.prepareForRace(trackId) then
		warn(string.format("[OpenKart] Add-on track '%s' failed to load; falling back to openkart_arena", trackId))
		return createGreyboxArena()
	end
	KartAssetHydrator.hydrateTrack(trackId)
	KartAssetHydrator.hydrateBallVisual(trackId)
	local template = if isAddon
		then AddonService.getTrackTemplate(trackId)
		else KartAssetHydrator.getTrackTemplate(trackId)
	if template then
		local cloned = template:Clone()
		cloned.Name = TrackRegistry.ACTIVE_TRACK_MODEL_NAME
		cloned.ModelStreamingMode = Enum.ModelStreamingMode.Persistent
		cloned:SetAttribute("TrackId", trackId)
		local surfaces = cloned:FindFirstChild("Surfaces")
		local primary: BasePart? = cloned.PrimaryPart or cloned:FindFirstChildWhichIsA("BasePart", true)
		if surfaces and surfaces:IsA("Folder") and primary then
			buildCollisionChunks(trackId, surfaces)
			for _, desc in cloned:GetDescendants() do
				if desc:IsA("BasePart") then
					if desc:IsDescendantOf(surfaces) then
						assert(
							desc.CanCollide == desc.CanQuery,
							string.format(
								"[OpenKart] Surfaces part '%s' flag mismatch: CanCollide=%s CanQuery=%s",
								desc.Name,
								tostring(desc.CanCollide),
								tostring(desc.CanQuery)
							)
						)
					else
						desc.CanCollide = false
						desc.CanQuery = false
					end
				end
			end
			cloned.PrimaryPart = primary
			applyModeGates(cloned, "NORMAL_RACE", false)
			cloned.Parent = Workspace
			return surfaces, primary
		end
		cloned:Destroy()
	end

	warn(string.format("[OpenKart] Track template '%s' missing; falling back to openkart_arena", trackId))
	return createGreyboxArena()
end

function GreyboxKartServer.start()
	Players.CharacterAutoLoads = false
	KartAssetHydrator.hydrateAll()

	local activeTrack = TrackRegistry.get(TrackRegistry.DEFAULT_TRACK_ID)
	local surfacesFolder, arenaPrimaryPart = loadTrackGeometry(activeTrack.trackId)
	Workspace:SetAttribute("OpenKartActiveTrack", activeTrack.trackId)
	Workspace:SetAttribute("OpenKartRaceStartTime", Workspace:GetServerTimeNow())
	-- Movers and movables of the current race; declared here so the wheel rays can see moving decks.
	local trackObjectWorld = TrackObjectWorld.create({})
	local function createWorldQuery(): KartSolver.WorldQuery
		return TrackObjectWorld.wrapQuery(RobloxWorldQuery.create(surfacesFolder), function()
			return trackObjectWorld
		end)
	end
	local worldQuery = createWorldQuery()
	local loadedTrackId = activeTrack.trackId
	local geometryLoading = false

	local remotesFolder = Instance.new("Folder")
	remotesFolder.Name = GreyboxProtocol.REMOTES_FOLDER
	remotesFolder.Parent = ReplicatedStorage

	local inputRemote = Instance.new("UnreliableRemoteEvent")
	inputRemote.Name = GreyboxProtocol.INPUT_REMOTE
	inputRemote.Parent = remotesFolder

	local telemetryRemote = Instance.new("UnreliableRemoteEvent")
	telemetryRemote.Name = GreyboxProtocol.TELEMETRY_REMOTE
	telemetryRemote.Parent = remotesFolder

	SettingsStore.bindRemotes(remotesFolder)
	GhostStore.bindRemotes(remotesFolder)
	HighscoreStore.bindRemotes(remotesFolder)
	RankingStore.bindRemotes(remotesFolder)
	AchievementService.start(remotesFolder)
	-- Bowling / cake hits credit the owner (achievements_status.cpp:L631 addKartHit); server-only observer.
	Flyable.setHitObserver(function(ownerId: number, victimId: number, kind: string)
		AchievementService.onKartHit(ownerId, kind, tostring(victimId))
	end)

	local sessionCommandRemote = Instance.new("RemoteEvent")
	sessionCommandRemote.Name = "SessionCommand"
	sessionCommandRemote.Parent = remotesFolder

	local sessionStateRemote = Instance.new("RemoteEvent")
	sessionStateRemote.Name = "SessionState"
	sessionStateRemote.Parent = remotesFolder

	local clientAssetsLoadedRemote = Instance.new("RemoteEvent")
	clientAssetsLoadedRemote.Name = GreyboxProtocol.CLIENT_ASSETS_LOADED_REMOTE
	clientAssetsLoadedRemote.Parent = remotesFolder

	local localP2InputRemote = Instance.new("RemoteEvent")
	localP2InputRemote.Name = "LocalP2Input"
	localP2InputRemote.Parent = remotesFolder

	local lobbyCommandRemote = Instance.new("RemoteEvent")
	lobbyCommandRemote.Name = "LobbyCommand"
	lobbyCommandRemote.Parent = remotesFolder

	local lobbyStateRemote = Instance.new("RemoteEvent")
	lobbyStateRemote.Name = "LobbyState"
	lobbyStateRemote.Parent = remotesFolder

	AddonService.start(remotesFolder)

	local hydrateKartRemote = Instance.new("RemoteFunction")
	hydrateKartRemote.Name = "HydrateKart"
	hydrateKartRemote.Parent = remotesFolder
	hydrateKartRemote.OnServerInvoke = function(_player: Player, rawKartId: any): boolean
		if type(rawKartId) ~= "string" then
			return false
		end
		return KartAssetHydrator.hydrateKart(rawKartId)
	end

	local fastestLapRemote = Instance.new("RemoteEvent")
	fastestLapRemote.Name = "FastestLap"
	fastestLapRemote.Parent = remotesFolder

	-- Movable track objects (crates, balls): changed bodies only, reliable (docs/decisions.md §26).
	local trackObjectsRemote = Instance.new("RemoteEvent")
	trackObjectsRemote.Name = "TrackObjects"
	trackObjectsRemote.Parent = remotesFolder

	-- Follow the Leader / Easter Egg Hunt / Grand Prix state for HUDs (reliable, event-driven + 2 Hz clock refresh).
	local modeStateRemote = Instance.new("RemoteEvent")
	modeStateRemote.Name = "ModeState"
	modeStateRemote.Parent = remotesFolder

	-- Soccer ball / puck pose, ~30 Hz, unreliable (docs/decisions.md §32). Separate from the kart snapshot.

	-- Online AFK check (one local: see the local-variable note below). `kicks` are applied after the tick.
	local afk = {
		tracker = AfkPolicy.newTracker(),
		remote = Instance.new("RemoteEvent"),
		kicks = {} :: { Player },
	}
	afk.remote.Name = "AfkNotice"
	afk.remote.Parent = remotesFolder

	local hornRemote = Instance.new("RemoteEvent")
	hornRemote.Name = GreyboxProtocol.HORN_REMOTE
	hornRemote.Parent = remotesFolder

	VrPoseRelay.start(remotesFolder)

	local DIFFICULTY_INDEX: { [string]: number } = {
		novice = 0,
		intermediate = 1,
		expert = 2,
		best = 3,
	}

	local sessionPhase: "MENU" | "LOBBY" | "LOADING" | "RACING" = "MENU"
	local inLobbySession = false
	local lobbyFinishReturnAt: number? = nil
	-- Spectate / live join (docs/decisions.md section 35): players watching the running match own no kart entry.
	local spectators = SpectatorRoster.new()
	local spectatorPlayers: { [number]: Player } = {}
	local spectatorThrottles: { [number]: SnapshotThrottle.State } = {}
	local spectatorForce: { [number]: boolean } = {}
	local spectatorLoading: { [number]: boolean } = {} -- arrived mid-match and still loading the track
	local liveJoinHolds: { [Player]: LiveJoinHold.Hold } = {}
	-- Defined after the fixed stepper and the kart helpers exist; the lobby handlers below only call them.
	local beginSpectating: (player: Player, preAdmitted: boolean) -> boolean
	local endSpectating: (player: Player) -> ()
	local liveJoinPlayer: (player: Player) -> (boolean, string?)
	local promoteWaitingPlayers: () -> ()
	local raceLoadSeq = 0
	local raceLoadGate: RaceLoadState.ServerLoadGate? = nil
	local lobby = LobbyState.create({
		serverName = "OpenKart Lobby",
		trackId = activeTrack.trackId,
		laps = 5,
		difficulty = "intermediate",
		raceType = "NORMAL_RACE",
		maxPlayers = 8,
		aiCount = 3,
	})
	local sessionConfig: MenuFlow.SessionConfig = MenuFlow.sanitizeSessionConfig(nil)
	local profile = KartTuning.buildProfileForKart(sessionConfig.kartId, sessionConfig.difficulty)
	local raceClock = RaceState.create(sessionConfig.laps)
	-- The add-on preload builds collision chunks only while no race is running.
	AddonService.setPreloadGate(function(): boolean
		return not RaceState.isActiveRacePhase(raceClock.phase)
	end)
	local fastestLapTicks = -1
	local fastestLapKartId = ""
	local fastestLapHolderName = ""
	local function initRaceProgress(
		state: KartSolver.KartState,
		spawnPos: { x: number, y: number, z: number },
		yaw: number
	)
		local p = CheckManager.initKartProgress(activeTrack.checkpoints, spawnPos, yaw)
		state.race.raceTick = raceClock.raceTick
		state.race.phase = raceClock.phase
		state.race.lap = p.lap
		state.race.nextCheckpoint = p.nextCheckpoint
		state.race.raceFinished = p.raceFinished
		state.race.finishTick = p.finishTick
	end

	local itemWorld = ItemWorld.fromArenaSpec(activeTrack :: any, sessionConfig.raceType)
	local flyableWorld = Flyable.createWorld()
	trackObjectWorld = TrackObjectWorld.create(activeTrack.trackObjects, activeTrack.reversed, sessionConfig.raceType)
	local trackTriggerWorld = CheckTrigger.create(activeTrack.actionTriggers)
	local dummyEnabled = true
	local dummyState =
		TestDummyKart.create(profile, nil, activeTrack.dummyStartPos, activeTrack.dummyStartYawRad, 10007)
	initRaceProgress(dummyState, activeTrack.dummyStartPos, activeTrack.dummyStartYawRad)
	local dummyAI = TestDummyKart.createAIState(
		dummyState,
		activeTrack.drivelineQuadCenters,
		activeTrack.drivelineBranches,
		sessionConfig.difficulty
	)
	type ExtraAI = { id: number, sid: string, state: KartSolver.KartState, ai: AIController.AIState }
	local extraAIs: { ExtraAI } = {}
	-- Battle / soccer match (ArenaSession); `session` is nil in the racing modes. Kart states stay in the STK frame.
	local arena: {
		session: ArenaSession.Session?,
		stateBySid: { [string]: KartSolver.KartState },
		sidOfState: { [KartSolver.KartState]: string },
		prevEffect: { [string]: number },
		hitter: { [string]: string }, -- victim sid -> attacker sid of the hit that just landed
		ballGate: BallSnapshotGate.State, -- forced snapshots only when a ball contact starts
	} =
		{
			session = nil,
			stateBySid = {},
			sidOfState = {},
			prevEffect = {},
			hitter = {},
			ballGate = BallSnapshotGate.new(),
		}
	local aiDebug: AiDebugStats.Stats? = if RunService:IsStudio() then {} else nil
	local localP2State: KartSolver.KartState? = nil
	local localP2AI: AIController.AIState? = nil
	local localP2Owner: Player? = nil
	local localP2Input: KartSolver.KartInput = {
		accel = 0,
		brake = false,
		steer = 0,
		drift = false,
		nitro = false,
		fire = false,
		lookBack = false,
	}
	local LOCAL_P2_KART_ID = -2
	local LOCAL_P2_STRING_ID = "local_p2"
	local powerupMgr = PowerupManager.new(
		sessionConfig.raceType,
		DIFFICULTY_INDEX[sessionConfig.difficulty] or 1,
		ItemTuning.IMPLEMENTED_POWERUPS
	)
	local rollCounter = 0
	local modeDirector = ModeDirector.new()
	local ftlLeaderHitLatched = false
	local ftlTracker: FtlPace.Tracker? = nil -- FTL race distances, built on the race's first tick
	local modeLastFinish: { order: { string }, times: { [string]: number } }? = nil
	-- Achievement bookkeeping (one local: this function is close to the Luau local-variable limit).
	local ach: {
		ghostSlots: { AchievementService.GhostSlotRef }?,
		prev: { [Player]: { held: number, count: number, skid: string } },
		numKarts: number?, -- karts in this race, for its high score (ghosts are not karts)
	} =
		{ ghostSlots = nil, prev = {} }
	local eggBestTime: number? = nil
	local eggNewBest = false
	local modeBroadcastAccum = 0.0
	local entries: { [Player]: PlayerKartEntry } = {}
	local totalDroppedDebt = 0.0
	local snapshotAccum = 0.0

	local function modeAiName(kId: string): string
		return string.upper(string.sub(kId, 1, 1)) .. string.sub(kId, 2) .. " (AI)"
	end

	local function gridOffsetPos(
		basePos: { x: number, y: number, z: number },
		yawRad: number,
		lateralOffset: number,
		backOffset: number
	): { x: number, y: number, z: number }
		local fwdX = math.sin(yawRad)
		local fwdZ = math.cos(yawRad)
		local rightX = math.cos(yawRad)
		local rightZ = -math.sin(yawRad)
		return {
			x = basePos.x + rightX * lateralOffset - fwdX * backOffset,
			-- A row behind slot 0 follows the start's slope; seatOnRoad then snaps it onto the real surface.
			y = RaceGrid.estimateY(basePos.y, activeTrack.startGradient, backOffset),
			z = basePos.z + rightZ * lateralOffset - fwdZ * backOffset,
		}
	end

	-- Race-start seating: puts a grid position on the real collision surface (hit + suspension rest) so a row on a
	-- slope or an elevated road is never buried in it or hovering over it (RaceGrid, Track::findGround).
	local function seatOnRoad(pos: { x: number, y: number, z: number }): { x: number, y: number, z: number }
		local seated = RaceGrid.seat(worldQuery, pos)
		return seated
	end

	local function getLobbyUserId(player: Player): number
		return if player.UserId ~= 0 then player.UserId else 1
	end

	-- Voting deadlines use the replicated server clock so clients can draw the timer bar from endsAtSec.
	local function lobbyNow(): number
		return Workspace:GetServerTimeNow()
	end

	-- The kart a lobby player picked on the online kart-select screen (admitted players only).
	local function lobbyKartFor(player: Player): string
		local uid = getLobbyUserId(player)
		for _, lp in ipairs(lobby.players) do
			if lp.userId == uid and lp.admitted then
				return lp.kartId
			end
		end
		return sessionConfig.kartId
	end

	local hostedLobbyId: string? = nil
	-- Grouped in one table to stay comfortably under Luau's 200-local function limit.
	local mp: {
		lastLiveJoinSig: string?,
		newEntry: ((Player, typeof(profile), { x: number, y: number, z: number }, number, number?) -> PlayerKartEntry)?,
		handleReturnToLobby: (() -> ())?,
		inLobbyRoster: (number) -> boolean,
		isMultiplayerSession: () -> boolean,
		-- The server's own view of the session for ArtistDebug's solo-only checks (flight, quick launch).
		artistContext: () -> ArtistDebug.SessionContext,
		syncRegistry: () -> (),
		removePlayerFromActiveMatch: (Player) -> (),
		leaveLobbyPlayer: (Player, boolean) -> (),
	} =
		{
			lastLiveJoinSig = nil,
			newEntry = nil,
			handleReturnToLobby = nil,
			inLobbyRoster = function(_uid: number): boolean
				return false
			end,
			isMultiplayerSession = function(): boolean
				return false
			end,
			artistContext = function(): ArtistDebug.SessionContext
				return {
					playMode = "ONLINE",
					inLobbySession = true,
					isReservedServer = true,
					localP2Active = false,
					humanPlayerCount = 2,
				}
			end,
			syncRegistry = function() end,
			removePlayerFromActiveMatch = function(_p: Player) end,
			leaveLobbyPlayer = function(_p: Player, _tp: boolean) end,
		}

	mp.inLobbyRoster = function(uid: number): boolean
		for _, lp in ipairs(lobby.players) do
			if lp.userId == uid then
				return true
			end
		end
		return false
	end

	mp.isMultiplayerSession = function(): boolean
		return inLobbySession or hostedLobbyId ~= nil or #lobby.players > 0
	end

	mp.artistContext = function(): ArtistDebug.SessionContext
		return {
			playMode = sessionConfig.playMode,
			inLobbySession = mp.isMultiplayerSession(),
			isReservedServer = hostedLobbyId ~= nil,
			localP2Active = localP2State ~= nil,
			humanPlayerCount = #Players:GetPlayers(),
		}
	end

	game:BindToClose(function()
		if hostedLobbyId ~= nil then
			ReservedLobbyService.removeReservedLobby(hostedLobbyId, true)
		end
	end)

	type ActiveRankedParticipant = {
		userId: number,
		displayName: string,
		eliminated: boolean,
		finished: boolean,
		finishTimeSec: number,
	}
	local activeRankedMatch: {
		evaluated: boolean,
		isOnline: boolean,
		isRanked: boolean,
		hasPassword: boolean,
		raceType: string,
		participants: { [number]: ActiveRankedParticipant },
	}? =
		nil

	-- Whether a player arriving now may only watch, or may also drive (LiveJoinPolicy, server_lobby.cpp:L1158-L1293).
	-- Ranked is checked first and also looks at the lobby setting, so the answer cannot be loosened mid-match.
	local function liveJoinDecision(): LiveJoinPolicy.Decision
		local session = arena.session
		local kartCount, kartCapacity = 0, 0
		if session ~= nil then
			local starts = if session.raceType == "CAPTURE_THE_FLAG"
				then session.arena.ctfStarts
				else session.arena.battleStarts
			kartCount = #session.ids
			kartCapacity = #starts
		end
		local ranked = (activeRankedMatch ~= nil and activeRankedMatch.isRanked)
			or (inLobbySession and lobby.settings.ranked == true)
		return LiveJoinPolicy.evaluate({
			isRanked = ranked,
			raceType = sessionConfig.raceType,
			phase = sessionPhase,
			racePhaseActive = RaceState.isActiveRacePhase(raceClock.phase),
			matchOver = modeDirector.ended or (session ~= nil and session.over),
			leaderProgress = nil,
			kartCount = kartCount,
			kartCapacity = kartCapacity,
		})
	end

	-- "LOBBY" | "IN_RACE" | "IN_MATCH" for the Find Servers list (arena modes are matches, the rest races).
	local function matchStatusOf(): string
		if not inLobbySession or (sessionPhase ~= "LOADING" and sessionPhase ~= "RACING") then
			return "LOBBY"
		end
		return if ArenaSession.isArenaRaceType(sessionConfig.raceType) then "IN_MATCH" else "IN_RACE"
	end

	local function lobbyRegistryStatus(): ReservedLobbyService.LobbyStatus
		local admitted = 0
		local hostName = ""
		for _, lp in ipairs(lobby.players) do
			if lp.admitted then
				admitted += 1
			end
			if lobby.hostUserId ~= nil and lp.userId == lobby.hostUserId then
				hostName = lp.name
			end
		end
		return {
			playerCount = admitted,
			serverName = lobby.settings.serverName,
			trackId = lobby.settings.trackId,
			difficulty = lobby.settings.difficulty,
			raceType = lobby.settings.raceType,
			maxPlayers = lobby.settings.maxPlayers,
			aiCount = lobby.settings.aiCount,
			ranked = lobby.settings.ranked,
			matchStatus = matchStatusOf(),
			hostUserId = lobby.hostUserId,
			hostName = hostName,
		}
	end

	mp.syncRegistry = function()
		if hostedLobbyId == nil then
			return
		end
		local status = lobbyRegistryStatus()
		if status.playerCount <= 0 and #lobby.players == 0 then
			ReservedLobbyService.removeReservedLobby(hostedLobbyId, false)
			if not ReservedLobbyService.isLive() then
				hostedLobbyId = nil
			end
		else
			ReservedLobbyService.syncLobbyStatus(hostedLobbyId, status)
		end
	end

	local function broadcastSessionState(targetPlayer: Player?)
		-- Lobby races give every player their own kart, so each client gets its own copy of the config.
		local perPlayerKart = inLobbySession and (sessionPhase == "LOADING" or sessionPhase == "RACING")
		local function payloadFor(recipient: Player?)
			local phase = sessionPhase
			local recInLobby = inLobbySession
			-- No kart and not watching while a lobby match runs: this player is in the lobby room (removed for being
			-- AFK, or waiting for the next round), so a broadcast must not pull them back into the race view.
			if recipient ~= nil then
				local recUid = getLobbyUserId(recipient)
				local inRoster = mp.inLobbyRoster(recUid)
				if
					inLobbySession
					and entries[recipient] == nil
					and (sessionPhase == "LOADING" or sessionPhase == "RACING")
					and not SpectatorRoster.has(spectators, recUid)
				then
					phase = if inRoster then "LOBBY" else "MENU"
					recInLobby = inRoster
				elseif sessionPhase == "LOBBY" and not inRoster then
					phase = "MENU"
					recInLobby = false
				end
			end
			local cfg = sessionConfig
			if perPlayerKart and recipient ~= nil then
				cfg = table.clone(sessionConfig)
				cfg.kartId = lobbyKartFor(recipient)
			end
			local spectatorUid = if recipient ~= nil then getLobbyUserId(recipient) else nil
			local spectating = spectatorUid ~= nil and SpectatorRoster.has(spectators, spectatorUid)
			local decision = if spectating then liveJoinDecision() else nil
			local liveJoinText: string? = nil
			if decision ~= nil then
				local isRankedNow = (activeRankedMatch ~= nil and activeRankedMatch.isRanked)
					or (inLobbySession and lobby.settings.ranked == true)
				if
					decision.reason == "NO_GAME"
					and RaceState.isStartPhase(raceClock.phase)
					and LiveJoinPolicy.supportsLiveJoining(sessionConfig.raceType)
					and not isRankedNow
				then
					liveJoinText = "Race starting — live join opens at GO!"
				else
					liveJoinText = LiveJoinPolicy.reasonText(decision.reason)
				end
			end
			local hold = if recipient ~= nil then liveJoinHolds[recipient] else nil
			-- The loading screen's kart showcase: one entry per racer, humans first.
			local matchKarts: { string }? = nil
			if sessionPhase == "LOADING" or (spectating and spectatorLoading[spectatorUid :: number]) then
				local karts: { string } = {}
				for _, entry in entries do
					table.insert(karts, entry.state.profile.kartId)
				end
				if localP2State ~= nil then
					table.insert(karts, localP2State.profile.kartId)
				end
				if dummyEnabled then
					table.insert(karts, dummyState.profile.kartId)
				end
				for _, extra in extraAIs do
					table.insert(karts, extra.state.profile.kartId)
				end
				matchKarts = karts
			end
			return {
				matchKarts = matchKarts,
				-- A spectator still loading the track is shown the LOADING phase whatever the race is doing.
				phase = if spectating and spectatorLoading[spectatorUid :: number] then "LOADING" else phase,
				config = cfg,
				localP2Active = localP2State ~= nil,
				inLobbySession = recInLobby,
				hostUserId = lobby.hostUserId,
				isReservedServer = hostedLobbyId ~= nil,
				loadSeq = raceLoadSeq,
				spectator = spectating,
				liveJoin = if decision ~= nil
					then {
						allowed = decision.allowed,
						reason = decision.reason,
						text = liveJoinText,
					}
					else nil,
				liveJoinUntilTick = if hold ~= nil then hold.untilTick else nil,
			}
		end
		if targetPlayer ~= nil then
			sessionStateRemote:FireClient(targetPlayer, payloadFor(targetPlayer))
		elseif perPlayerKart or mp.isMultiplayerSession() or sessionPhase == "LOBBY" then
			for _, recipient in Players:GetPlayers() do
				sessionStateRemote:FireClient(recipient, payloadFor(recipient))
			end
		else
			sessionStateRemote:FireAllClients(payloadFor(nil))
		end
	end

	local function broadcastModeState(targetPlayer: Player?)
		local snap = ModeDirector.snapshot(modeDirector, Workspace:GetServerTimeNow())
		snap.seq = raceLoadSeq
		if snap.egg ~= nil then
			snap.egg.best = eggBestTime
			snap.egg.newBest = eggNewBest
		end
		modeBroadcastAccum = 0.0
		if targetPlayer ~= nil then
			modeStateRemote:FireClient(targetPlayer, snap)
		else
			modeStateRemote:FireAllClients(snap)
		end
	end

	local function beginRaceFromLoading()
		if sessionPhase ~= "LOADING" then
			return
		end
		raceLoadGate = nil
		sessionPhase = "RACING"
		mp.lastLiveJoinSig = nil
		Workspace:SetAttribute("OpenKartRaceStartTime", Workspace:GetServerTimeNow())
		broadcastSessionState(nil)
		broadcastModeState(nil)
		mp.syncRegistry()
	end

	local function broadcastLobbyState(targetPlayer: Player?)
		local payload = {
			type = "SNAPSHOT",
			snapshot = LobbyState.getPublicSnapshot(lobby, lobbyNow()),
		}
		if targetPlayer ~= nil then
			lobbyStateRemote:FireClient(targetPlayer, payload)
		else
			lobbyStateRemote:FireAllClients(payload)
		end
	end

	local function pickAIKartId(aiSlot: number, playerKartId: string): string
		local order = KartTuning.KART_ORDER
		local n = #order
		local candidate = order[((aiSlot - 1) % n) + 1]
		if candidate == playerKartId then
			candidate = order[(aiSlot % n) + 1]
		end
		return candidate
	end

	local function teardownMatchWorld()
		lobbyFinishReturnAt = nil
		fastestLapTicks = -1
		fastestLapKartId = ""
		fastestLapHolderName = ""
		itemWorld = ItemWorld.forMatch(activeTrack :: any, sessionConfig.raceType, worldQuery)
		flyableWorld = Flyable.createWorld()
		trackObjectWorld =
			TrackObjectWorld.create(activeTrack.trackObjects, activeTrack.reversed, sessionConfig.raceType)
		trackTriggerWorld = CheckTrigger.create(activeTrack.actionTriggers)
		extraAIs = {}
		localP2State = nil
		localP2AI = nil
		localP2Owner = nil
		arena.session = nil
		arena.stateBySid = {}
		arena.sidOfState = {}
		arena.prevEffect = {}
		arena.hitter = {}
		BallSnapshotGate.reset(arena.ballGate)
	end

	-- Swaps the Workspace geometry (and the world query karts raycast against) when a race needs another track.
	-- The simulation is paused while the new track's collision chunks build (Heartbeat checks geometryLoading).
	local function ensureTrackLoaded(trackId: string)
		while geometryLoading do
			task.wait(0.05)
		end
		if loadedTrackId == trackId then
			return
		end
		geometryLoading = true
		local ok, err = pcall(function()
			surfacesFolder, arenaPrimaryPart = loadTrackGeometry(trackId)
			worldQuery = createWorldQuery()
			loadedTrackId = if Workspace:FindFirstChild(GreyboxProtocol.ARENA_NAME) then "openkart_arena" else trackId
		end)
		geometryLoading = false
		if not ok then
			error(string.format("[OpenKart] failed to load track '%s': %s", trackId, tostring(err)))
		end
	end

	local function applySessionStart(
		rawConfig: any,
		requestingPlayer: Player?,
		fromLobby: boolean?,
		gpContinue: boolean?
	)
		inLobbySession = (fromLobby == true)
		-- sanitizeSessionConfig drops tracks the server has not listed; an add-on picked from the catalog (vote or
		-- solo) is listed here, and ensureTrackLoaded below streams its Model in before the race starts.
		if type(rawConfig) == "table" then
			AddonService.listCatalogTrack(rawConfig.trackId)
		end
		sessionConfig = MenuFlow.sanitizeSessionConfig(rawConfig)
		local rankedParticipants: { [number]: ActiveRankedParticipant } = {}
		local activeLobbySet: { [number]: boolean }? = nil
		if inLobbySession then
			local set: { [number]: boolean } = {}
			for _, lp in ipairs(lobby.players) do
				if lp.admitted and lp.waitingInLobby ~= true then
					set[lp.userId] = true
				end
			end
			activeLobbySet = set
			-- Exclude opted-out, unadmitted, or departed players from entries, and restore any
			-- active lobby member who was previously sitting out in the lobby room.
			for p in pairs(entries) do
				if set[getLobbyUserId(p)] ~= true then
					entries[p] = nil
					liveJoinHolds[p] = nil
				end
			end
			if mp.newEntry ~= nil then
				for _, p in Players:GetPlayers() do
					if set[getLobbyUserId(p)] == true and entries[p] == nil then
						entries[p] = mp.newEntry(p, profile, activeTrack.startPos, activeTrack.startYawRad)
					end
				end
			end
		end
		for _, entry in entries do
			local uid = getLobbyUserId(entry.player)
			if activeLobbySet == nil or activeLobbySet[uid] == true then
				local dName = entry.player.Name
				rankedParticipants[uid] = {
					userId = uid,
					displayName = dName,
					eliminated = false,
					finished = false,
					finishTimeSec = 0.0,
				}
			end
		end
		activeRankedMatch = {
			evaluated = false,
			isOnline = inLobbySession,
			isRanked = inLobbySession and lobby.settings.ranked,
			hasPassword = inLobbySession and lobby.settings.hasPassword,
			raceType = sessionConfig.raceType :: string,
			participants = rankedParticipants,
		}
		RankingStore.broadcastRaceResult({ type = "RACE_RESULT_CLEAR" })
		-- Later Grand Prix races come from the cup (grand_prix_data.cpp:L324-L351), not from the menu config.
		if gpContinue == true and modeDirector.gp ~= nil then
			local nextTrack = GrandPrix.currentTrack(modeDirector.gp)
			if nextTrack ~= nil then
				sessionConfig.trackId = nextTrack.trackId
				sessionConfig.laps = nextTrack.laps
				sessionConfig.reverse = nextTrack.reverse
			end
		end
		ensureTrackLoaded(sessionConfig.trackId)
		applyModeGates(
			Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME),
			sessionConfig.raceType,
			sessionConfig.reverse
		)
		SurfaceMaterials.setActive(sessionConfig.trackId)
		Workspace:SetAttribute("OpenKartActiveTrack", sessionConfig.trackId)
		Workspace:SetAttribute("OpenKartActiveTrackReverse", sessionConfig.reverse == true)
		activeTrack = TrackRegistry.getOriented(sessionConfig.trackId, sessionConfig.reverse)
		ItemEffectState.setActiveCannons(activeTrack.cannons)
		teardownMatchWorld()
		AfkPolicy.reset(afk.tracker)
		profile = KartTuning.buildProfileForKart(sessionConfig.kartId, sessionConfig.difficulty)
		KartAssetHydrator.hydrateKart(profile.kartId)
		if sessionConfig.raceType == "TIME_TRIAL" and sessionConfig.ghostSlots ~= nil then
			for _, slot in sessionConfig.ghostSlots do
				if type(slot.kartId) == "string" and #slot.kartId > 0 then
					KartAssetHydrator.hydrateKart(slot.kartId)
				end
			end
		end
		local rt = sessionConfig.raceType
		local hasAI = (rt == "NORMAL_RACE" or rt == "FOLLOW_THE_LEADER")
		-- FTL and egg hunts have no laps (follow_the_leader.cpp:L41 setNumLaps(99999); easter_egg_hunt.hpp:L61)
		raceClock = RaceState.create(
			if rt == "FOLLOW_THE_LEADER" or rt == "EASTER_EGG_HUNT" then RaceModeTuning.FTL_LAPS else sessionConfig.laps
		)
		-- -R / --race-now (STK world_status.cpp:L90-L93): skip the track intro and ready-set-go and start at GO. Only for a
		-- solo session started by a Studio session or a player with Artist Debug on; ArtistDebug validates both here,
		-- because the client's request is just a payload field. GO_TICK (not MUSIC) keeps lap times measured from GO.
		local quickLaunch = ArtistDebug.serverQuickLaunch(
			if type(rawConfig) == "table" then rawConfig.quickLaunch else nil,
			RunService:IsStudio(),
			if requestingPlayer ~= nil then SettingsStore.getCachedSettings(requestingPlayer) else nil,
			mp.artistContext()
		)
		if quickLaunch ~= nil and quickLaunch.raceNow and not sessionConfig.tutorial then
			raceClock.raceTick = RaceState.GO_TICK
			raceClock.phase = RaceState.phaseAtTick(RaceState.GO_TICK, -1) :: RaceState.RacePhase
		end
		local playerTotal = 0
		for _ in entries do
			playerTotal += 1
		end
		local totalRacers = math.max(
			1,
			playerTotal
				+ (if hasAI or MenuFlow.isArenaRaceType(rt) then sessionConfig.aiCount else 0)
				+ (if sessionConfig.playMode == "LOCAL_2P" then 1 else 0)
		)
		powerupMgr = PowerupManager.new(
			-- The tutorial's boxes hold bowling balls only (data/powerup.xml:L259-L265).
			if sessionConfig.tutorial then "TUTORIAL" else sessionConfig.raceType,
			totalRacers,
			ItemTuning.IMPLEMENTED_POWERUPS,
			sessionConfig.difficulty
		)
		dummyEnabled = (hasAI and sessionConfig.aiCount >= 1)

		-- Mode bookkeeping (FTL / egg hunt / Grand Prix): racer ids in world order, AI first, humans last
		-- (race_manager.cpp:L478-L507), so the FTL leader is the first AI.
		local modeRacers: { string } = {}
		local modeNames: { [string]: string } = {}
		local modeKartIds: { [string]: string } = {}
		if dummyEnabled then
			local aiKart = pickAIKartId(1, profile.kartId)
			table.insert(modeRacers, TestDummyKart.DUMMY_STRING_ID)
			modeNames[TestDummyKart.DUMMY_STRING_ID] = modeAiName(aiKart)
			modeKartIds[TestDummyKart.DUMMY_STRING_ID] = aiKart
		end
		if hasAI then
			for i = 2, sessionConfig.aiCount do
				local sid = "ai_" .. tostring(i)
				local aiKart = pickAIKartId(i, profile.kartId)
				table.insert(modeRacers, sid)
				modeNames[sid] = modeAiName(aiKart)
				modeKartIds[sid] = aiKart
			end
		end
		if sessionConfig.playMode == "LOCAL_2P" then
			table.insert(modeRacers, LOCAL_P2_STRING_ID)
			modeNames[LOCAL_P2_STRING_ID] = "Player 2"
			modeKartIds[LOCAL_P2_STRING_ID] = if localP2State ~= nil
				then localP2State.profile.kartId
				else profile.kartId
		end
		local aiRacerCount = #modeRacers
		local modeHumans: { string } = {}
		local humanIdx = aiRacerCount
		for _, entry in entries do
			humanIdx += 1
			local sid = tostring(if entry.player.UserId ~= 0 then entry.player.UserId else humanIdx)
			table.insert(modeRacers, sid)
			table.insert(modeHumans, sid)
			modeNames[sid] = entry.player.Name
			-- The kart they are about to be seated in; entry.state still holds the previous race's here.
			modeKartIds[sid] = if fromLobby == true then lobbyKartFor(entry.player) else profile.kartId
		end
		local eggPositions: { { number } }? = nil
		local eggSetName: string? = nil
		if rt == "EASTER_EGG_HUNT" then
			local sets = EasterEggSets.get(sessionConfig.trackId)
			if sets == nil then
				warn(string.format("[OpenKart] Egg hunt on '%s', which has no eggs", sessionConfig.trackId))
			else
				local chosen, chosenName = EasterEggHunt.selectSet(sets, sessionConfig.difficulty)
				eggSetName = chosenName
				if chosen ~= nil then
					-- Roblox studs (S = diag(1, 1, -1)) -> STK meters, as ItemWorld.fromArenaSpec does for track items
					eggPositions = {}
					for _, p in chosen do
						table.insert(eggPositions :: { { number } }, {
							p[1] / Units.STUDS_PER_METER,
							p[2] / Units.STUDS_PER_METER,
							-p[3] / Units.STUDS_PER_METER,
						})
					end
				end
			end
		end
		for _, entry in entries do
			if rt == "TIME_TRIAL" then
				local pName = entry.player.Name
				entry.ghostRecorder = GhostRecorder.create({
					userId = entry.player.UserId,
					displayName = pName,
					kartId = sessionConfig.kartId,
					trackId = sessionConfig.trackId,
					laps = sessionConfig.laps,
					reverse = sessionConfig.reverse == true,
				})
			else
				entry.ghostRecorder = nil
			end
		end
		ModeDirector.begin(modeDirector, {
			raceType = rt,
			gpId = sessionConfig.gpId,
			cup = if sessionConfig.gpId ~= nil and sessionConfig.gpId ~= ""
				then MenuFlow.getGrandPrix(sessionConfig.gpId)
				else nil,
			gpContinue = gpContinue,
			racers = modeRacers,
			humans = modeHumans,
			names = modeNames,
			kartIds = modeKartIds,
			eggPositions = eggPositions,
			eggSet = eggSetName,
		})
		do
			-- World::reset: a new race (or restart) clears the per-race counters; an open race counts as aborted.
			local aiTotal = if hasAI or MenuFlow.isArenaRaceType(rt) then sessionConfig.aiCount else 0
			local ghostRun = rt == "TIME_TRIAL" and sessionConfig.ghostSlots ~= nil and #sessionConfig.ghostSlots > 0
			-- OpenKart time trials have no AI karts: ghost opponents stand in for them (docs/divergences.md).
			ach.ghostSlots = if ghostRun then sessionConfig.ghostSlots :: any else nil
			if ghostRun then
				aiTotal = #(sessionConfig.ghostSlots :: any)
			end
			ach.numKarts = playerTotal + (if rt == "TIME_TRIAL" or rt == "EASTER_EGG_HUNT" then 0 else aiTotal)
			for _, achEntry in entries do
				if sessionConfig.tutorial then
					-- The tutorial earns nothing: close any race still open and open none.
					AchievementService.onRaceEnd(achEntry.player.UserId, { finished = false, position = 0 })
					continue
				end
				AchievementService.onRaceStart(
					achEntry.player.UserId,
					{
						raceType = rt,
						difficulty = sessionConfig.difficulty,
						trackId = sessionConfig.trackId,
						ghost = ghostRun,
						numKarts = playerTotal + (if rt == "TIME_TRIAL" then 0 else aiTotal),
						numAIs = aiTotal,
					},
					if ghostRun
						then {
							configKey = GhostStoreCore.makeConfigKey(
								sessionConfig.trackId,
								sessionConfig.laps,
								sessionConfig.reverse == true
							),
							slots = ach.ghostSlots :: { AchievementService.GhostSlotRef },
							fetch = GhostStore.fetchBlob,
						}
						else nil
				)
			end
		end
		ftlLeaderHitLatched = false
		ftlTracker = nil
		modeLastFinish = nil
		eggNewBest = false
		eggBestTime = nil
		if rt == "EASTER_EGG_HUNT" and requestingPlayer ~= nil then
			eggBestTime =
				EggHuntRecords.getBest(requestingPlayer.UserId, sessionConfig.trackId, sessionConfig.difficulty)
		end
		-- Start slots: FTL leader at slot 0, followers at the rear of the 20-slot grid (follow_the_leader.cpp:L111-L120);
		-- a Grand Prix grid is the score-sorted order (race_manager.cpp:L590-L597).
		local function modeSlotFor(sid: string, defaultIdx0: number): number?
			local gi = ModeDirector.gridIndex(modeDirector, sid)
			local idx0 = if gi ~= nil then gi else defaultIdx0
			if rt == "FOLLOW_THE_LEADER" then
				return FollowTheLeader.startSlotFor(idx0, #modeRacers)
			end
			return gi
		end
		local function modeGridPos(slot: number): { x: number, y: number, z: number }
			local row = math.floor(slot / 2)
			local side = if slot % 2 == 0 then -2.4 else 2.4
			return gridOffsetPos(activeTrack.startPos, activeTrack.startYawRad, side, row * 3.5)
		end
		local dummyProf = if dummyEnabled
			then KartTuning.buildProfileForKart(pickAIKartId(1, profile.kartId), sessionConfig.difficulty)
			else profile
		if dummyEnabled then
			KartAssetHydrator.hydrateKart(dummyProf.kartId)
		end
		local dummySlot = modeSlotFor(TestDummyKart.DUMMY_STRING_ID, 0)
		local dummySpawn = seatOnRoad(if dummySlot ~= nil then modeGridPos(dummySlot) else activeTrack.dummyStartPos)
		local dummyYaw = if dummySlot ~= nil then activeTrack.startYawRad else activeTrack.dummyStartYawRad
		dummyState = TestDummyKart.create(dummyProf, nil, dummySpawn, dummyYaw, 10007 + 7919)
		initRaceProgress(dummyState, dummySpawn, dummyYaw)
		dummyAI = TestDummyKart.createAIState(
			dummyState,
			activeTrack.drivelineQuadCenters,
			activeTrack.drivelineBranches,
			sessionConfig.difficulty
		)

		extraAIs = {}
		if hasAI and sessionConfig.aiCount >= 2 then
			for i = 2, sessionConfig.aiCount do
				local row = math.floor((i + playerTotal - 1) / 2)
				local side = if ((i + playerTotal) % 2) == 0 then -2.4 else 2.4
				local extraSlot = modeSlotFor("ai_" .. tostring(i), i - 1)
				local spawnPos = seatOnRoad(
					if extraSlot ~= nil
						then modeGridPos(extraSlot)
						else gridOffsetPos(activeTrack.startPos, activeTrack.startYawRad, side, row * 3.5)
				)
				local seed = 10007 + i * 7919
				local aiProf = KartTuning.buildProfileForKart(pickAIKartId(i, profile.kartId), sessionConfig.difficulty)
				KartAssetHydrator.hydrateKart(aiProf.kartId)
				local aiState = KartSolver.createState(aiProf, spawnPos, activeTrack.startYawRad, seed)
				initRaceProgress(aiState, spawnPos, activeTrack.startYawRad)
				table.insert(extraAIs, {
					id = -100 - i,
					sid = "ai_" .. tostring(i),
					state = aiState,
					ai = AIController.createState(
						activeTrack.drivelineQuadCenters,
						aiState.pos,
						seed,
						activeTrack.drivelineBranches :: any,
						sessionConfig.difficulty
					),
				})
			end
		end

		local defPowerup, defCount = ItemTuning.getDefaultCollectibles(sessionConfig.raceType, sessionConfig.laps)
		if sessionConfig.playMode == "LOCAL_2P" then
			local p2Pos = seatOnRoad(gridOffsetPos(activeTrack.startPos, activeTrack.startYawRad, 2.8, 0.0))
			local p2 = KartSolver.createState(profile, p2Pos, activeTrack.startYawRad)
			initRaceProgress(p2, p2Pos, activeTrack.startYawRad)
			if defCount > 0 then
				KartSolver.setPowerup(p2, defPowerup, defCount)
			end
			localP2State = p2
			localP2AI = AIController.createState(
				activeTrack.drivelineQuadCenters,
				p2.pos,
				nil,
				activeTrack.drivelineBranches :: any,
				sessionConfig.difficulty
			)
			localP2Owner = requestingPlayer
			localP2Input = {
				accel = 0,
				brake = false,
				steer = 0,
				drift = false,
				nitro = false,
				fire = false,
				lookBack = false,
			}
		else
			localP2State = nil
			localP2AI = nil
			localP2Owner = nil
		end

		Workspace:SetAttribute("OpenKartRaceStartTime", Workspace:GetServerTimeNow())
		local slotIdx = 0
		for _, entry in entries do
			slotIdx += 1
			local pRow = math.floor((slotIdx - 1) / 2)
			local pSide = if slotIdx == 1 then 0.0 elseif (slotIdx % 2) == 0 then 2.4 else -2.4
			local pSid = tostring(if entry.player.UserId ~= 0 then entry.player.UserId else aiRacerCount + slotIdx)
			local pSlot = modeSlotFor(pSid, aiRacerCount + slotIdx - 1)
			local pSpawn = seatOnRoad(
				if pSlot ~= nil
					then modeGridPos(pSlot)
					elseif slotIdx == 1 then activeTrack.startPos
					else gridOffsetPos(activeTrack.startPos, activeTrack.startYawRad, pSide, pRow * 3.5)
			)
			entry.player.ReplicationFocus = arenaPrimaryPart
			local entryProfile = profile
			if fromLobby == true then
				local lobbyKart = lobbyKartFor(entry.player)
				if lobbyKart ~= profile.kartId then
					entryProfile = KartTuning.buildProfileForKart(lobbyKart, sessionConfig.difficulty)
					KartAssetHydrator.hydrateKart(entryProfile.kartId)
				end
			end
			entry.state = KartSolver.createState(
				entryProfile,
				pSpawn,
				activeTrack.startYawRad,
				10007 + math.abs(entry.player.UserId)
			)
			initRaceProgress(entry.state, pSpawn, activeTrack.startYawRad)
			if defCount > 0 then
				KartSolver.setPowerup(entry.state, defPowerup, defCount)
			end
			entry.progress = AIController.createState(activeTrack.drivelineQuadCenters, entry.state.pos)
			entry.input = ServerInputBuffer.new().lastInput
			entry.inputBuffer = ServerInputBuffer.new()
			entry.throttle = SnapshotThrottle.new()
			entry.resetSeq += 1
			entry.lastHornSec = -10.0
			entry.forceSnapshot = true
		end
		if MenuFlow.isArenaRaceType(rt) then
			local aData = ArenaData.get(sessionConfig.trackId)
			assert(aData ~= nil, "no arena data for " .. sessionConfig.trackId)
			local acfg: MenuFlow.ArenaConfig = sessionConfig.arena or {}
			local aiIds: { string } = {}
			for i = 1, sessionConfig.aiCount do
				table.insert(aiIds, "ai_" .. tostring(i))
			end
			local ids: { string } = table.clone(aiIds)
			for _, sid in modeHumans do
				table.insert(ids, sid)
			end
			-- Red / blue teams and their start slots for soccer and CTF (world.cpp:L1544-L1606).
			local teams: { [string]: number } = {}
			local slots: { [string]: number } = {}
			if rt == "SOCCER" or rt == "CAPTURE_THE_FLAG" then
				local specs: { TeamAssign.Human } = {}
				for _, sid in modeHumans do
					local chosenTeam: number? = acfg.team
					if fromLobby == true then
						local uidNum = tonumber(sid)
						if uidNum ~= nil then
							for _, lp in ipairs(lobby.players) do
								if lp.userId == uidNum and lp.admitted and (lp.team == 0 or lp.team == 1) then
									chosenTeam = lp.team
									break
								end
							end
						end
					end
					table.insert(specs, { id = sid, team = chosenTeam })
				end
				local balancedSpecs = TeamAssign.autoBalance(specs)
				local redAi = acfg.redAi
				if fromLobby == true or redAi == nil then
					local balancedRedAi, _ = TeamAssign.balancedAi(#aiIds + #balancedSpecs, balancedSpecs)
					redAi = balancedRedAi
				end
				for _, e in TeamAssign.build(aiIds, redAi :: number, balancedSpecs) do
					teams[e.id] = e.team
					slots[e.id] = e.slot
				end
			end
			local session = ArenaSession.new({
				arena = aData,
				raceType = rt,
				difficulty = sessionConfig.difficulty,
				ids = ids,
				humans = modeHumans,
				teams = teams,
				slots = slots,
				config = acfg :: any,
				seed = 10007 + raceLoadSeq * 31,
				worldQuery = worldQuery,
			})
			arena.session = session
			extraAIs = {}
			for i, sid in aiIds do
				local pos, yaw = ArenaSession.startPose(session, sid)
				local seed = 10007 + (i + 1) * 7919
				local aiProf = KartTuning.buildProfileForKart(pickAIKartId(i, profile.kartId), sessionConfig.difficulty)
				KartAssetHydrator.hydrateKart(aiProf.kartId)
				local aiState = KartSolver.createState(aiProf, pos, yaw, seed)
				ArenaSession.placeKart(aiState, pos, yaw, worldQuery)
				aiState.team = teams[sid]
				initRaceProgress(aiState, aiState.pos, yaw)
				ModeDirector.labelRacer(modeDirector, sid, modeAiName(aiProf.kartId), aiProf.kartId)
				table.insert(extraAIs, {
					id = -100 - i,
					sid = sid,
					state = aiState,
					ai = AIController.createState(
						activeTrack.drivelineQuadCenters,
						aiState.pos,
						seed,
						activeTrack.drivelineBranches :: any,
						sessionConfig.difficulty
					),
				})
				arena.stateBySid[sid] = aiState
				arena.sidOfState[aiState] = sid
				ArenaSession.addAi(session, sid)
			end
			local humanIdx2 = 0
			for _, entry in entries do
				humanIdx2 += 1
				local sid = modeHumans[humanIdx2]
				local pos, yaw = ArenaSession.startPose(session, sid)
				ArenaSession.placeKart(entry.state, pos, yaw, worldQuery)
				entry.state.team = teams[sid]
				arena.stateBySid[sid] = entry.state
				arena.sidOfState[entry.state] = sid
				entry.forceSnapshot = true
			end
			ModeDirector.attachArena(modeDirector, session)
		end
		local loadingPlayers: { Player } = {}
		for _, entry in entries do
			table.insert(loadingPlayers, entry.player)
		end
		raceLoadSeq += 1
		raceLoadGate =
			RaceLoadState.createGate(loadingPlayers, os.clock(), RaceLoadState.DEFAULT_CLIENT_LOAD_TIMEOUT_SEC)
		sessionPhase = "LOADING"
		mp.lastLiveJoinSig = nil
		broadcastSessionState(nil)
		broadcastModeState(nil)
		mp.syncRegistry()
		if raceLoadGate ~= nil and raceLoadGate.completed then
			beginRaceFromLoading()
		end
	end

	local function resetFullRace()
		applySessionStart(sessionConfig, localP2Owner, inLobbySession)
	end

	sessionCommandRemote.OnServerEvent:Connect(function(player: Player, cmd: any, payload: any)
		if cmd == "RETURN_TO_MENU" and afk.tracker.benched[getLobbyUserId(player)] then
			-- Removed for being AFK: leaving now must not tear the others' match down.
			mp.leaveLobbyPlayer(player, true)
			return
		end
		if cmd == "REQUEST_STATE" then
			broadcastSessionState(player)
			broadcastModeState(player)
			trackObjectsRemote:FireClient(player, TrackObjectWorld.captureSync(trackObjectWorld, true))
		elseif cmd == "START_RACE" then
			-- Never allow any client to unilaterally start or restart a race on a multiplayer lobby/reserved server.
			if mp.isMultiplayerSession() then
				return
			end
			modeDirector.gp = nil
			applySessionStart(payload, player, false)
		elseif cmd == "GP_NEXT" then
			if mp.isMultiplayerSession() then
				return
			end
			-- Grand Prix: continue with the next race of the cup once the standings screen is dismissed.
			if modeDirector.gp ~= nil and modeDirector.gpPhase == "STANDINGS" and sessionPhase == "RACING" then
				applySessionStart(sessionConfig, player, false, true)
			end
		elseif cmd == "RETURN_TO_MENU" then
			-- In multiplayer, leaving only removes this player and never tears down the server for others.
			if mp.isMultiplayerSession() then
				mp.leaveLobbyPlayer(player, true)
				return
			end
			inLobbySession = false
			raceLoadGate = nil
			teardownMatchWorld()
			modeDirector = ModeDirector.new()
			sessionPhase = "MENU"
			promoteWaitingPlayers()
			broadcastSessionState(nil)
			broadcastModeState(nil)
		end
	end)

	clientAssetsLoadedRemote.OnServerEvent:Connect(function(player: Player, seq: any)
		-- A spectator who arrived mid-match finished loading the track: start streaming the match to them. They are
		-- not part of the race load gate, so this never delays the racers.
		local spectatorUid = getLobbyUserId(player)
		if spectatorLoading[spectatorUid] then
			if type(seq) == "number" and seq ~= raceLoadSeq then
				return
			end
			spectatorLoading[spectatorUid] = nil
			spectatorForce[spectatorUid] = true
			if sessionPhase == "RACING" then
				broadcastSessionState(player)
				broadcastModeState(player)
			end
			return
		end
		if sessionPhase ~= "LOADING" or raceLoadGate == nil then
			return
		end
		if type(seq) == "number" and seq ~= raceLoadSeq then
			return
		end
		if RaceLoadState.markPlayerReady(raceLoadGate, player) then
			beginRaceFromLoading()
		end
	end)

	local function handleReturnToLobby()
		raceLoadGate = nil
		mp.lastLiveJoinSig = nil
		LobbyState.returnToLobby(lobby)
		teardownMatchWorld()
		modeDirector = ModeDirector.new()
		sessionPhase = "LOBBY"
		promoteWaitingPlayers()
		broadcastLobbyState(nil)
		broadcastSessionState(nil)
		broadcastModeState(nil)
		mp.syncRegistry()
	end
	mp.handleReturnToLobby = handleReturnToLobby

	mp.removePlayerFromActiveMatch = function(player: Player)
		local uid = getLobbyUserId(player)
		if sessionPhase == "RACING" and activeRankedMatch ~= nil and not activeRankedMatch.evaluated then
			local rp = activeRankedMatch.participants[uid]
			if rp ~= nil and not rp.finished then
				rp.eliminated = true
			end
		end
		local entry = entries[player]
		entries[player] = nil
		liveJoinHolds[player] = nil
		ach.prev[player] = nil
		afk.tracker.states[player] = nil
		if entry ~= nil then
			local sid = arena.sidOfState[entry.state] or tostring(uid)
			ModeDirector.removeRacer(modeDirector, sid)
			if arena.session ~= nil then
				local evs = ArenaSession.removeKart(arena.session, sid)
				for _, ev in evs do
					if ev.kind == "eliminate" and ev.id ~= nil then
						local st = arena.stateBySid[ev.id]
						if st ~= nil then
							st.race.raceFinished = true
							st.race.finishTick = raceClock.raceTick
						end
					elseif ev.kind == "finishAll" and ev.order ~= nil then
						local finishOrder = ev.order
						for i, fsid in finishOrder do
							local st = arena.stateBySid[fsid]
							if st ~= nil then
								st.race.raceFinished = true
								st.race.finishTick = raceClock.raceTick + i
							end
						end
						modeLastFinish = { order = finishOrder, times = ev.times or {} }
						AchievementService.onModeFinished(finishOrder)
					end
				end
				arena.stateBySid[sid] = nil
				arena.sidOfState[entry.state] = nil
				arena.prevEffect[sid] = nil
				arena.hitter[sid] = nil
				modeDirector.dirty = true
			end
			for _, other in entries do
				other.forceSnapshot = true
			end
			mp.lastLiveJoinSig = nil
			if sessionPhase == "LOADING" and raceLoadGate ~= nil then
				if RaceLoadState.removePlayer(raceLoadGate, player) and next(entries) ~= nil then
					beginRaceFromLoading()
				end
			end
		end
		if inLobbySession and (sessionPhase == "RACING" or sessionPhase == "LOADING") and next(entries) == nil then
			if #lobby.players > 0 then
				handleReturnToLobby()
			else
				raceLoadGate = nil
				mp.lastLiveJoinSig = nil
				LobbyState.returnToLobby(lobby)
				teardownMatchWorld()
				modeDirector = ModeDirector.new()
				inLobbySession = false
				sessionPhase = "MENU"
				promoteWaitingPlayers()
				broadcastLobbyState(nil)
				broadcastSessionState(nil)
				broadcastModeState(nil)
				mp.syncRegistry()
			end
		end
	end

	-- Re-evaluates the running vote (unanimous 5 s fast-start, majority end, timeout). Returns true when
	-- the vote resolved and the race load began; callers broadcast the lobby state otherwise.
	-- An add-on track/arena may win a vote even if nobody pre-selected it: list it from the catalog, and only
	-- accept it when it suits the lobby's mode (the same rule the menu applies).
	local function isVotableAddonTrack(trackId: string, raceType: string): boolean
		if not AddonService.listCatalogTrack(trackId) then
			return false
		end
		for _, entry in ipairs(MenuFlow.tracksFor(raceType)) do
			if entry.id == trackId then
				return true
			end
		end
		return false
	end

	local function pumpVoting(): boolean
		if lobby.phase ~= "VOTING" or not lobby.voting.active then
			return false
		end
		local cfg = LobbyState.evaluateVoting(lobby, lobbyNow())
		if cfg == nil then
			return false
		end
		broadcastLobbyState(nil)
		applySessionStart(cfg, nil, true)
		return true
	end

	mp.leaveLobbyPlayer = function(player: Player, teleportOut: boolean)
		local uid = getLobbyUserId(player)
		endSpectating(player)
		afk.tracker.benched[uid] = nil
		local prevHost = lobby.hostUserId
		local newHost = LobbyState.removePlayer(lobby, uid)
		mp.removePlayerFromActiveMatch(player)
		if #lobby.players == 0 then
			raceLoadGate = nil
			mp.lastLiveJoinSig = nil
			LobbyState.returnToLobby(lobby)
			teardownMatchWorld()
			modeDirector = ModeDirector.new()
			inLobbySession = false
			sessionPhase = "MENU"
		end
		mp.syncRegistry()
		if not pumpVoting() then
			broadcastLobbyState(nil)
		end
		if newHost ~= prevHost and #lobby.players > 0 then
			broadcastSessionState(nil)
		end
		if player.Parent ~= nil then
			sessionStateRemote:FireClient(player, {
				phase = "MENU",
				config = sessionConfig,
				localP2Active = false,
				inLobbySession = false,
				hostUserId = nil,
				isReservedServer = hostedLobbyId ~= nil,
				loadSeq = raceLoadSeq,
				spectator = false,
			})
			broadcastModeState(player)
			if teleportOut and hostedLobbyId ~= nil and ReservedLobbyService.isLive() then
				ReservedLobbyService.teleportToPublicServer(player)
			end
		end
	end

	local function sanitizeLobbyPatch(player: Player, payload: any): any
		if type(payload) ~= "table" then
			return payload
		end
		local patch: { [string]: any } = table.clone(payload)
		if type(patch.serverName) == "string" then
			patch.serverName = ServerNameFilter.filterServerName(player, patch.serverName)
		end
		if patch.password ~= nil and not OnlineLayoutMath.validatePassword(patch.password) then
			patch.password = nil
		end
		if patch.ranked == nil and type(patch.isRanked) == "boolean" then
			patch.ranked = patch.isRanked
		end
		if patch.ranked ~= nil and type(patch.ranked) ~= "boolean" then
			patch.ranked = nil
		end
		return patch
	end

	lobbyCommandRemote.OnServerEvent:Connect(function(player: Player, cmd: any, payload: any)
		local uid = getLobbyUserId(player)
		if cmd == "REQUEST_LOBBY_STATE" then
			broadcastLobbyState(player)
		elseif cmd == "JOIN_LOBBY" then
			local dName = player.Name
			local cachedSum = RankingStore.getCachedSummary(uid, dName)
			LobbyState.addPlayer(lobby, uid, player.Name, false, cachedSum.rank, cachedSum.points)
			if sessionPhase ~= "RACING" then
				sessionPhase = "LOBBY"
			end
			broadcastLobbyState(nil)
			broadcastSessionState(player)
		elseif cmd == "LEAVE_LOBBY" then
			mp.leaveLobbyPlayer(player, true)
		elseif cmd == "KICK_PLAYER" then
			local targetUid = if type(payload) == "table" then tonumber(payload.targetUserId) else tonumber(payload)
			if targetUid == nil then
				return
			end
			local ok, reason = LobbyState.kickPlayer(lobby, uid, targetUid)
			if not ok then
				lobbyStateRemote:FireClient(player, { type = "KICK_RESULT", ok = false, reason = reason })
				return
			end
			local targetPlayer: Player? = nil
			for _, p in Players:GetPlayers() do
				if getLobbyUserId(p) == targetUid then
					targetPlayer = p
					break
				end
			end
			if targetPlayer ~= nil then
				endSpectating(targetPlayer)
				afk.tracker.benched[targetUid] = nil
				mp.removePlayerFromActiveMatch(targetPlayer)
				lobbyStateRemote:FireClient(targetPlayer, { type = "KICKED", reason = "Removed by the host." })
				sessionStateRemote:FireClient(targetPlayer, {
					phase = "MENU",
					config = sessionConfig,
					localP2Active = false,
					inLobbySession = false,
					hostUserId = nil,
					isReservedServer = hostedLobbyId ~= nil,
					loadSeq = raceLoadSeq,
					spectator = false,
				})
				broadcastModeState(targetPlayer)
				if hostedLobbyId ~= nil and ReservedLobbyService.isLive() then
					ReservedLobbyService.teleportToPublicServer(targetPlayer)
				end
			end
			mp.syncRegistry()
			if not pumpVoting() then
				broadcastLobbyState(nil)
			end
		elseif cmd == "SUBMIT_PASSWORD" then
			local pw = if type(payload) == "table" then payload.password else payload
			local ok, reason = LobbyState.submitPassword(lobby, uid, pw)
			lobbyStateRemote:FireClient(player, {
				type = "PASSWORD_RESULT",
				ok = ok,
				reason = reason,
			})
			if ok then
				broadcastLobbyState(nil)
			end
		elseif cmd == "UPDATE_SETTINGS" then
			local ok, reason = LobbyState.updateSettings(lobby, uid, sanitizeLobbyPatch(player, payload))
			if ok then
				if hostedLobbyId ~= nil then
					ReservedLobbyService.syncLobbyStatus(hostedLobbyId, lobbyRegistryStatus())
				end
				broadcastLobbyState(nil)
			else
				lobbyStateRemote:FireClient(player, { type = "SETTINGS_RESULT", ok = false, reason = reason })
			end
		elseif cmd == "SET_KART" then
			local kartId = if type(payload) == "table" then payload.kartId else payload
			local ok = LobbyState.setPlayerKart(lobby, uid, kartId)
			if ok then
				broadcastLobbyState(nil)
			end
		elseif cmd == "SET_TEAM" then
			local teamVal = if type(payload) == "table" then payload.team else payload
			local ok = LobbyState.setPlayerTeam(lobby, uid, teamVal)
			if ok then
				broadcastLobbyState(nil)
			end
		elseif cmd == "SET_READY" then
			local readyVal = if type(payload) == "table" then payload.ready == true else payload == true
			local ok = LobbyState.setPlayerReady(lobby, uid, readyVal)
			if ok then
				broadcastLobbyState(nil)
			end
		elseif cmd == "START_LOBBY_RACE" or cmd == "BEGIN_VOTE" then
			AddonService.listCatalogTracks()
			local ok, reason = LobbyState.beginVoting(lobby, uid, lobbyNow())
			if ok then
				broadcastLobbyState(nil)
			else
				lobbyStateRemote:FireClient(player, { type = "START_RESULT", ok = false, reason = reason })
			end
		elseif cmd == "SUBMIT_VOTE" then
			-- No instant "everyone voted" resolve: pumpVoting applies the unanimous 5 s fast-start / STK rules.
			local ok = LobbyState.submitVote(lobby, uid, payload, isVotableAddonTrack)
			if ok and not pumpVoting() then
				broadcastLobbyState(nil)
			end
		elseif cmd == "RETRACT_VOTE" then
			local ok = LobbyState.retractVote(lobby, uid)
			if ok and not pumpVoting() then
				broadcastLobbyState(nil)
			end
		elseif cmd == "BACK_TO_LOBBY" then
			local ok = LobbyState.clientBackToLobby(lobby, uid)
			if ok and not pumpVoting() then
				broadcastLobbyState(nil)
			end
		elseif cmd == "RETURN_TO_LOBBY" then
			if inLobbySession then
				-- Only the active host ends the match for everyone; a guest (or AFK-benched host) leaves
				-- only their own kart cleanly and waits in the lobby room while everyone else keeps racing.
				if uid == lobby.hostUserId and not afk.tracker.benched[uid] then
					handleReturnToLobby()
				else
					local rosterEntry: LobbyState.LobbyPlayer? = nil
					for _, lp in ipairs(lobby.players) do
						if lp.userId == uid then
							rosterEntry = lp
							break
						end
					end
					if rosterEntry ~= nil then
						endSpectating(player)
						rosterEntry.waitingInLobby = true
						rosterEntry.ready = false
						mp.removePlayerFromActiveMatch(player)
						-- If removing this player didn't already trigger handleReturnToLobby (other racers remain),
						-- return ONLY this player to the lobby room while the match continues.
						if inLobbySession and (sessionPhase == "RACING" or sessionPhase == "LOADING") then
							broadcastModeState(nil)
							broadcastLobbyState(nil)
							broadcastSessionState(player)
						end
					end
				end
			end
		elseif cmd == "SPECTATE" then
			-- A player in the lobby room while a match runs asks to watch it.
			if
				inLobbySession
				and (sessionPhase == "RACING" or sessionPhase == "LOADING")
				and entries[player] == nil
				and not SpectatorRoster.has(spectators, uid)
			then
				beginSpectating(player, false)
			end
		elseif cmd == "LEAVE_SPECTATE" then
			if SpectatorRoster.has(spectators, uid) then
				endSpectating(player)
				broadcastSessionState(player)
				broadcastLobbyState(nil)
			end
		elseif cmd == "SPECTATE_TARGET" then
			local sid = if type(payload) == "table" then payload.sid else payload
			if SpectatorRoster.has(spectators, uid) and type(sid) == "string" and #sid <= 32 then
				SpectatorRoster.setTarget(spectators, uid, sid)
				spectatorForce[uid] = true
			end
		elseif cmd == "LIVE_JOIN" then
			local ok, reason = liveJoinPlayer(player)
			lobbyStateRemote:FireClient(player, {
				type = "LIVE_JOIN_RESULT",
				ok = ok,
				reason = reason,
				text = LiveJoinPolicy.reasonText(reason),
			})
		elseif cmd == "CREATE_SERVER" then
			local function reply(ok: boolean, reason: string?, mode: string?)
				lobbyStateRemote:FireClient(player, { type = "CREATE_RESULT", ok = ok, reason = reason, mode = mode })
			end
			if type(payload) ~= "table" then
				reply(false, "Invalid request.", nil)
				return
			end
			if sessionPhase == "RACING" or sessionPhase == "LOADING" or lobby.phase ~= "LOBBY" then
				reply(false, "A race is in progress on this server.", nil)
				return
			end
			local nameOk, nameMsg = OnlineLayoutMath.validateServerName(payload.serverName)
			if not nameOk then
				reply(false, nameMsg, nil)
				return
			end
			local pwOk, pwMsg = OnlineLayoutMath.validatePassword(payload.password)
			if not pwOk then
				reply(false, pwMsg, nil)
				return
			end
			-- Roblox ToS: the typed name is filtered before it is stored, listed or shown to anyone.
			local filteredName = ServerNameFilter.filterServerName(player, payload.serverName)
			local sanitized = LobbyState.create({
				serverName = filteredName,
				maxPlayers = OnlineLayoutMath.clampMaxPlayers(
					tonumber(payload.maxPlayers) or OnlineLayoutMath.MAX_PLAYERS_DEFAULT,
					Players.MaxPlayers
				),
				difficulty = payload.difficulty,
				raceType = payload.raceType,
				aiCount = payload.aiCount,
				password = payload.password,
				ranked = if payload.ranked ~= nil then payload.ranked else payload.isRanked,
			})
			local password = if type(payload.password) == "string" then payload.password else ""
			if ReservedLobbyService.isLive() then
				local res = ReservedLobbyService.createReservedLobby(player, sanitized.settings, password)
				if not res.ok or res.entry == nil then
					reply(false, "Could not reserve a server (" .. tostring(res.reason) .. ").", nil)
					return
				end
				local joinOk, joinReason = ReservedLobbyService.joinReservedLobby(player, res.entry.lobbyId, "", true)
				if not joinOk then
					ReservedLobbyService.removeReservedLobby(res.entry.lobbyId, false)
					reply(false, "Teleport failed (" .. tostring(joinReason) .. ").", nil)
					return
				end
				reply(true, nil, "TELEPORT")
			else
				-- Studio / single-server fallback: this server becomes the created server.
				local dName = player.Name
				local cachedSum = RankingStore.getCachedSummary(uid, dName)
				LobbyState.addPlayer(lobby, uid, player.Name, false, cachedSum.rank, cachedSum.points)
				local patch = {
					serverName = sanitized.settings.serverName,
					maxPlayers = sanitized.settings.maxPlayers,
					difficulty = sanitized.settings.difficulty,
					raceType = sanitized.settings.raceType,
					aiCount = sanitized.settings.aiCount,
					password = password,
					ranked = sanitized.settings.ranked,
				}
				local ok, reason = LobbyState.createServer(lobby, uid, patch)
				if not ok then
					reply(false, "This server already has a host (" .. tostring(reason) .. ").", nil)
					return
				end
				sessionPhase = "LOBBY"
				local res = ReservedLobbyService.createReservedLobby(player, lobby.settings, password)
				if res.ok and res.entry ~= nil then
					hostedLobbyId = res.entry.lobbyId
				end
				broadcastLobbyState(nil)
				broadcastSessionState(player)
				reply(true, nil, "LOCAL")
			end
		elseif cmd == "LIST_RESERVED_SERVERS" then
			local res = ReservedLobbyService.listReservedLobbies()
			if hostedLobbyId ~= nil then
				-- The registry copy of this server can lag behind live state: patch or prune it.
				local status = lobbyRegistryStatus()
				for i = #res.entries, 1, -1 do
					local listed = res.entries[i]
					if listed.lobbyId == hostedLobbyId then
						if status.playerCount <= 0 then
							table.remove(res.entries, i)
						else
							listed.playerCount = status.playerCount
							listed.serverName = status.serverName
							listed.trackId = status.trackId
							listed.difficulty = status.difficulty
							listed.raceType = status.raceType
							listed.maxPlayers = status.maxPlayers
							listed.aiCount = status.aiCount
							listed.hasPassword = lobby.settings.hasPassword
							listed.ranked = lobby.settings.ranked
							listed.isRanked = lobby.settings.ranked
							listed.matchStatus = status.matchStatus
							if type(status.hostName) == "string" and #status.hostName > 0 then
								listed.hostName = status.hostName
							end
						end
					end
				end
			end
			lobbyStateRemote:FireClient(player, {
				type = "RESERVED_LIST",
				ok = res.ok,
				reason = res.reason,
				entries = res.entries,
			})
		elseif cmd == "JOIN_RESERVED_SERVER" then
			local lid = if type(payload) == "table" then tostring(payload.lobbyId or "") else tostring(payload or "")
			local candPw = if type(payload) == "table" and type(payload.password) == "string"
				then payload.password
				else ""
			local ok, reason = ReservedLobbyService.joinReservedLobby(player, lid, candPw)
			local localJoin = ok and not ReservedLobbyService.isLive() and lid == hostedLobbyId
			if localJoin then
				-- Studio fallback: the listed server is this one, so enter its lobby (or spectate if running).
				local dName = player.Name
				local cachedSum = RankingStore.getCachedSummary(uid, dName)
				LobbyState.addPlayer(lobby, uid, player.Name, true, cachedSum.rank, cachedSum.points)
				LobbyState.submitPassword(lobby, uid, candPw)
				if
					inLobbySession
					and (sessionPhase == "RACING" or sessionPhase == "LOADING")
					and next(entries) ~= nil
				then
					if not SpectatorRoster.has(spectators, uid) and entries[player] == nil then
						beginSpectating(player, true)
					else
						broadcastLobbyState(nil)
						broadcastSessionState(player)
					end
				else
					if sessionPhase ~= "RACING" and sessionPhase ~= "LOADING" then
						sessionPhase = "LOBBY"
					end
					broadcastLobbyState(nil)
					broadcastSessionState(player)
				end
				mp.syncRegistry()
			elseif ok and not ReservedLobbyService.isLive() then
				ok, reason = false, "LOBBY_NOT_FOUND"
			end
			lobbyStateRemote:FireClient(player, {
				type = "RESERVED_JOIN_RESULT",
				ok = ok,
				reason = reason,
				mode = if ReservedLobbyService.isLive() then "TELEPORT" else "LOCAL",
			})
		end
	end)

	if RunService:IsStudio() then
		local studioLobbyHook = Instance.new("BindableFunction")
		studioLobbyHook.Name = "OpenKartStudioLobbyHook"
		studioLobbyHook.Parent = remotesFolder
		studioLobbyHook.OnInvoke = function(op: string, a: any, b: any): (any, any)
			if op == "getSnapshot" then
				return LobbyState.getPublicSnapshot(lobby, lobbyNow()), nil
			elseif op == "now" then
				return lobbyNow(), nil
			elseif op == "submitGuestVote" then
				local ok, reason = LobbyState.submitVote(lobby, tonumber(a) or 202, b)
				if ok and not pumpVoting() then
					broadcastLobbyState(nil)
				end
				return ok, reason
			elseif op == "setGuestKart" then
				local ok, reason = LobbyState.setPlayerKart(lobby, tonumber(a) or 202, b)
				if ok then
					broadcastLobbyState(nil)
				end
				return ok, reason
			elseif op == "addGuest" then
				local _, admitted = LobbyState.addPlayer(lobby, tonumber(a) or 202, tostring(b or "Guest"))
				broadcastLobbyState(nil)
				return admitted, nil
			elseif op == "submitGuestPassword" then
				local ok, reason = LobbyState.submitPassword(lobby, tonumber(a) or 202, tostring(b or ""))
				if ok then
					broadcastLobbyState(nil)
				end
				return ok, reason
			elseif op == "setGuestReady" then
				local ok, reason = LobbyState.setPlayerReady(lobby, tonumber(a) or 202, b == true)
				if ok then
					broadcastLobbyState(nil)
				end
				return ok, reason
			elseif op == "removeGuest" then
				LobbyState.removePlayer(lobby, tonumber(a) or 202)
				if not pumpVoting() then
					broadcastLobbyState(nil)
				end
				return true, nil
			elseif op == "forceSpectate" then
				-- Studio audit: turn a racer into a late arrival (as if they left and came back mid-match).
				local target: Player? = nil
				for _, p in Players:GetPlayers() do
					if a == nil or p.Name == a or p.UserId == tonumber(a) then
						target = p
						break
					end
				end
				if target == nil or not (sessionPhase == "RACING" or sessionPhase == "LOADING") then
					return false, "NO_TARGET_OR_MATCH"
				end
				entries[target] = nil
				liveJoinHolds[target] = nil
				return beginSpectating(target, true), nil
			elseif op == "getSpectators" then
				local out = {}
				for _, spec in SpectatorRoster.list(spectators) do
					table.insert(out, {
						userId = spec.userId,
						targetSid = spec.targetSid,
						loading = spectatorLoading[spec.userId] == true,
					})
				end
				return {
					spectators = out,
					count = spectators.count,
					phase = sessionPhase,
					entries = (function()
						local n = 0
						for _ in entries do
							n += 1
						end
						return n
					end)(),
					holds = (function()
						local n = 0
						for _ in liveJoinHolds do
							n += 1
						end
						return n
					end)(),
				},
					nil
			elseif op == "getKartState" then
				for _, e in entries do
					local hold = liveJoinHolds[e.player]
					return {
						y = e.state.pos.y,
						speed = e.state.speed,
						kartRaceTick = e.state.race.raceTick,
						clockTick = raceClock.raceTick,
						holdUntil = if hold ~= nil then hold.untilTick else nil,
					},
						nil
				end
				return nil, "NO_ENTRY"
			elseif op == "liveJoin" then
				for _, p in Players:GetPlayers() do
					return liveJoinPlayer(p)
				end
				return false, "NO_PLAYER"
			elseif op == "setRankedForAudit" then
				-- Studio audit: flip the lobby's ranked flag to prove the live-join ranked gate.
				lobby.settings.ranked = a == true
				return lobby.settings.ranked, nil
			elseif op == "simulateRankedFinish" then
				if type(a) ~= "table" or type(a.participants) ~= "table" then
					return { ok = false, reason = "INVALID_ARGS" }, nil
				end
				local raceType = if type(a.raceType) == "string" then a.raceType else lobby.settings.raceType
				local isRanked = if a.isRanked ~= nil then a.isRanked == true else lobby.settings.ranked
				local hasPassword = if a.hasPassword ~= nil then a.hasPassword == true else lobby.settings.hasPassword
				local isOnline = if a.isOnline ~= nil then a.isOnline == true else true
				local eligible, reason, humans = RankingEngine.isMatchEligible({
					isOnline = isOnline,
					isRanked = isRanked,
					hasPassword = hasPassword,
					raceType = raceType,
					participants = a.participants,
				})
				if not eligible then
					RankingStore.broadcastRaceResult({
						type = "RACE_RESULT",
						ranked = false,
						reason = reason,
						reasonText = RankingEngine.reasonLabel(reason),
						results = {},
					})
					return { ok = true, ranked = false, reason = reason, deltas = {} }, nil
				end
				local isTT = (raceType == "TIME_TRIAL") or (a.isTimeTrial == true)
				local res = RankingStore.commitRace(humans, isTT)
				local resultsByUid: { [number]: any } = {}
				local extraSummaries: { [number]: any } = {}
				for _, d in ipairs(res.deltas) do
					local summary = RankingStore.getCachedSummary(d.userId, d.displayName)
					LobbyState.setPlayerRanking(lobby, d.userId, summary.rank, d.newPoints)
					extraSummaries[d.userId] = summary
					resultsByUid[d.userId] = {
						userId = d.userId,
						displayName = d.displayName,
						oldPoints = d.oldPoints,
						newPoints = d.newPoints,
						delta = d.delta,
						rank = summary.rank,
						eliminated = d.eliminated,
					}
				end
				broadcastLobbyState(nil)
				RankingStore.broadcastProfiles(nil, extraSummaries)
				RankingStore.broadcastRaceResult({
					type = "RACE_RESULT",
					ranked = true,
					storageMode = res.storageMode,
					results = resultsByUid,
				})
				return { ok = true, ranked = true, deltas = res.deltas, storageMode = res.storageMode }, nil
			end
			return nil, "UNKNOWN_OP"
		end
	end

	local localP2PrevFire = false
	local localP2PrevHorn = false
	local localP2LastHornSec = -10.0
	localP2InputRemote.OnServerEvent:Connect(function(player: Player, rawPacket: any)
		if sessionPhase ~= "RACING" or localP2State == nil or player ~= localP2Owner then
			return
		end
		local sanitized, _, wantsReset = sanitizeInput(rawPacket)
		localP2Input = sanitized
		local p2FireDown = sanitized.fire == true
		local p2FireClicked = p2FireDown and not localP2PrevFire
		localP2PrevFire = p2FireDown
		local p2HornDown = type(rawPacket) == "table" and rawPacket.horn == true
		local p2Honked = p2HornDown and not localP2PrevHorn
		localP2PrevHorn = p2HornDown
		-- Fire honks only when it has no item to use; the Horn button always does.
		local p2FireHonk = p2FireClicked
			and not ItemEffectState.isItemUseSuppressed(localP2State.itemEffect)
			and (localP2State.heldPowerupCount <= 0 or RaceState.isStartPhase(raceClock.phase))
		if (p2Honked or p2FireHonk) and not localP2State.race.raceFinished then
			local now = os.clock()
			if SfxEvents.serverAllowsHorn(localP2LastHornSec, now) then
				localP2LastHornSec = now
				hornRemote:FireClient(player, LOCAL_P2_STRING_ID)
			end
		end
		if wantsReset and localP2State ~= nil then
			localP2State = KartSolver.createState(profile, activeTrack.startPos, activeTrack.startYawRad)
			initRaceProgress(localP2State :: KartSolver.KartState, activeTrack.startPos, activeTrack.startYawRad)
		end
	end)

	hornRemote.OnServerEvent:Connect(function(player: Player)
		if sessionPhase ~= "RACING" then
			return
		end
		local entry = entries[player]
		if not entry or entry.state.race.raceFinished then
			return
		end
		if ModeDirector.isEliminated(modeDirector, tostring(player.UserId)) then
			return
		end
		-- No item gate: the Horn action honks while holding one. The remote only replicates a sound, rate-limited here.
		local now = os.clock()
		if not SfxEvents.serverAllowsHorn(entry.lastHornSec, now) then
			return
		end
		entry.lastHornSec = now
		local senderKey = tostring(player.UserId)
		for otherPlayer in entries do
			if otherPlayer ~= player then
				hornRemote:FireClient(otherPlayer, senderKey)
			end
		end
	end)

	if RunService:IsStudio() then
		local debugItemRemote = Instance.new("RemoteEvent")
		debugItemRemote.Name = "OpenKartDebugGrantItem"
		debugItemRemote.Parent = remotesFolder
		debugItemRemote.OnServerEvent:Connect(function(player: Player, itemType: any, itemCount: any)
			local entry = entries[player]
			if not entry or type(itemType) ~= "number" then
				return
			end
			local clampedType = math.clamp(math.floor(itemType), 0, 10)
			local count = if type(itemCount) == "number" then math.clamp(math.floor(itemCount), 0, 3) else 1
			entry.state.heldPowerup = clampedType
			entry.state.heldPowerupCount = if clampedType == 0 then 0 else math.max(1, count)
		end)

		local restartRaceRemote = Instance.new("RemoteEvent")
		restartRaceRemote.Name = "OpenKartDebugRestartRace"
		restartRaceRemote.Parent = remotesFolder
		restartRaceRemote.OnServerEvent:Connect(function(_player: Player)
			resetFullRace()
		end)

		local switchTrackRemote = Instance.new("RemoteEvent")
		switchTrackRemote.Name = "OpenKartSwitchTrack"
		switchTrackRemote.Parent = remotesFolder
		switchTrackRemote.OnServerEvent:Connect(function(_player: Player, nextTrackId: any)
			if type(nextTrackId) ~= "string" then
				return
			end
			-- Studio-only: restart the current session on another track (applySessionStart loads its geometry).
			local nextConfig = table.clone(sessionConfig)
			nextConfig.trackId = TrackRegistry.get(nextTrackId).trackId
			applySessionStart(nextConfig, localP2Owner, inLobbySession)
		end)

		local debugHarness = Instance.new("BindableFunction")
		debugHarness.Name = "OpenKartDebugHarness"
		debugHarness.Parent = remotesFolder
		debugHarness.OnInvoke = function(op: string, a: any, b: any, c: any, d: any, e: any): any
			local firstEntry: any = nil
			for _, entry in entries do
				firstEntry = entry
				break
			end
			if op == "teleportPlayer" and firstEntry ~= nil then
				local st: KartSolver.KartState = firstEntry.state
				local yaw = tonumber(d) or 0.0
				local pitch = tonumber(e) or 0.0
				st.pos = { x = tonumber(a) or st.pos.x, y = tonumber(b) or st.pos.y, z = tonumber(c) or st.pos.z }
				local qY = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw)
				local qP = if pitch ~= 0.0
					then Math3D.quatFromAxisAngle({ x = 1, y = 0, z = 0 }, pitch)
					else Math3D.quatIdentity()
				st.rot = Math3D.quatNormalize(Math3D.quatMul(qY, qP))
				st.linVel = { x = 0, y = 0, z = 0 }
				st.angVel = { x = 0, y = 0, z = 0 }
				st.speed = 0.0
				firstEntry.forceSnapshot = true
				return true
			elseif op == "arenaDump" then
				-- Read-only match telemetry for Studio playtests (ball, score, goal phase, kart poses).
				local sess = arena.session
				if sess == nil then
					return nil
				end
				local karts: { [string]: any } = {}
				for _, sid in sess.ids do
					local st = arena.stateBySid[sid]
					if st ~= nil then
						karts[sid] = {
							st.pos.x,
							st.pos.y,
							st.pos.z,
							st.speed,
							sess.teams[sid] or -1,
							if sess.humans[sid] then 1 else 0,
							if KartSolver.isRescuing(st) then 1 else 0,
						}
					end
				end
				local ballBody = sess.ball
				return {
					tick = sess.tick,
					over = sess.over,
					ball = if ballBody ~= nil
						then {
							ballBody.pos.x,
							ballBody.pos.y,
							ballBody.pos.z,
							ballBody.linVel.x,
							ballBody.linVel.y,
							ballBody.linVel.z,
							if ballBody.enabled then 1 else 0,
						}
						else nil,
					soccer = if sess.soccer ~= nil
						then {
							red = SoccerWorld.score(sess.soccer, ArenaModeTuning.TEAM_RED),
							blue = SoccerWorld.score(sess.soccer, ArenaModeTuning.TEAM_BLUE),
							goalPhase = SoccerWorld.isGoalPhase(sess.soccer),
							hitter = sess.soccer.ballHitter,
							winner = sess.soccer.winner,
						}
						else nil,
					values = ArenaSession.kartValues(sess),
					ctf = if sess.ctf ~= nil
						then {
							red = { sess.ctf.red.status, sess.ctf.red.holder or "" },
							blue = { sess.ctf.blue.status, sess.ctf.blue.holder or "" },
							redScore = sess.ctf.redScore,
							blueScore = sess.ctf.blueScore,
							raceOver = sess.ctf.raceOver,
							winner = sess.ctf.winner,
						}
						else nil,
					karts = karts,
				}
			elseif op == "arenaAiDump" then
				-- Read-only per-AI navigation state for arena Studio playtests (target, uturn/stuck flags, no-progress clock).
				local sess = arena.session
				if sess == nil then
					return nil
				end
				local rows: { [string]: any } = {}
				for sid, ka in sess.ais do
					local ai = ka.ai
					local tp = ai.targetPoint
					local ks = arena.stateBySid[sid]
					local upY, fwdX, fwdZ = 1.0, 0.0, 0.0
					if ks ~= nil then
						local _, up, fwd = Math3D.quatBasis(ks.rot)
						upY, fwdX, fwdZ = up.y, fwd.x, fwd.z
					end
					rows[sid] = {
						upY = upY,
						fx = fwdX,
						fz = fwdZ,
						ground = ks ~= nil and ks.isOnGround,
						wheels = if ks ~= nil then ks.numWheelsOnGround else 0,
						lvy = if ks ~= nil then ks.linVel.y else 0,
						node = ai.currentNode or -1,
						tnode = ai.targetNode or -1,
						tx = if tp ~= nil then tp.x else 0,
						tz = if tp ~= nil then tp.z else 0,
						uturn = ai.isUturn,
						stuck = ai.isStuck,
						anchorTicks = ai.anchorTicks,
						offRoad = ai.offRoadTicks,
						overtake = ka.memory.overtakeBall,
						chasing = ka.memory.chasingBall,
						brake = ka.memory.forceBrake,
						steer = ai.prevSteer,
					}
				end
				return rows
			elseif op == "triggerArenaMatchEnd" then
				local sess = arena.session
				if sess == nil then
					return false
				end
				local evs = ArenaSession.forceFinishForTest(sess, tonumber(a), tonumber(b))
				for _, ev in evs do
					if ev.kind == "finishAll" and ev.order ~= nil then
						for i, sid in ev.order do
							local st = arena.stateBySid[sid]
							if st ~= nil then
								st.race.raceFinished = true
								st.race.finishTick = raceClock.raceTick + i
							end
						end
						modeLastFinish = { order = ev.order, times = ev.times or {} }
					end
				end
				for _, entry in entries do
					entry.state.race.raceFinished = true
					entry.forceSnapshot = true
				end
				modeDirector.dirty = true
				broadcastModeState(nil)
				return true
			elseif op == "setRaceTick" then
				local tTick = math.max(0, math.floor(tonumber(a) or 0))
				raceClock.raceTick = tTick
				raceClock.phase = RaceState.phaseAtTick(tTick, -1) :: RaceState.RacePhase
				for _, entry in entries do
					entry.state.race.raceTick = tTick
					entry.state.race.phase = raceClock.phase
					if entry.ghostRecorder ~= nil then
						GhostRecorder.markCheated(entry.ghostRecorder, "debug_set_tick")
					end
					entry.forceSnapshot = true
				end
				return raceClock.phase
			elseif op == "triggerPlayerRescue" and firstEntry ~= nil then
				local st: KartSolver.KartState = firstEntry.state
				local targetPos, targetYawRad, targetQuad, targetBranch = CheckManager.resolveClampedRescuePose(
					st.lastRescueQuadIdx,
					st.lastRescuePos,
					st.lastRescueYawRad,
					activeTrack.checkpoints,
					st.race.lap,
					st.race.nextCheckpoint,
					activeTrack.drivelineQuadCenters,
					activeTrack.startPos,
					activeTrack.startYawRad,
					worldQuery,
					profile.collisionHeight,
					st.pos,
					st.lastRescueBranchIdx,
					activeTrack.drivelineBranches
				)
				-- Same floor snap as triggerKartRescue (World::moveKartTo -> Track::findGround).
				local snappedPos, snappedYaw, _, _, snappedUp = CheckManager.verifyRescuePlacement(
					targetPos,
					targetYawRad,
					activeTrack.drivelineQuadCenters,
					worldQuery,
					profile.collisionHeight,
					nil,
					activeTrack.drivelineBranches,
					st.lastRescueBranchIdx,
					CheckManager.getRescueNormal(
						activeTrack.drivelineQuadNormals,
						targetQuad,
						activeTrack.drivelineBranches,
						targetBranch
					),
					activeTrack.drivelineQuadNormals
				)
				local ok = KartSolver.triggerRescue(st, snappedPos, snappedYaw, snappedUp)
				firstEntry.forceSnapshot = true
				return {
					started = ok,
					rescueTicks = st.rescueTicks,
					originPos = { st.pos.x, st.pos.y, st.pos.z },
					targetPos = { snappedPos.x, snappedPos.y, snappedPos.z },
				}
			elseif op == "getPlayerState" and firstEntry ~= nil then
				local st: KartSolver.KartState = firstEntry.state
				return {
					pos = { st.pos.x, st.pos.y, st.pos.z },
					rot = { st.rot.w, st.rot.x, st.rot.y, st.rot.z },
					rescueTicks = st.rescueTicks,
					inputSuppressed = ItemEffectState.isDriverInputSuppressed(st.itemEffect),
					racePhase = st.race.phase,
					raceTick = st.race.raceTick,
					userId = firstEntry.player.UserId,
					speed = st.speed,
					nitroEnergy = st.nitro.energy,
					nitroActive = st.nitro.active,
					minNitroTicks = st.nitro.minNitroTicks,
					lap = st.race.lap,
					nextCheckpoint = st.race.nextCheckpoint,
					trackId = activeTrack.trackId,
					stuckTicks = st.stuckTicks,
					linVel = { st.linVel.x, st.linVel.y, st.linVel.z },
					lastSafePos = { st.lastSafePos.x, st.lastSafePos.y, st.lastSafePos.z },
				}
			elseif op == "getWheelContacts" and firstEntry ~= nil then
				-- Studio audit: per-wheel ray contact (normal, point, distance, material) and the chassis up vector, for
				-- per-tick ramp/seam telemetry. Read-only.
				local st: KartSolver.KartState = firstEntry.state
				local wheels = {}
				for i, w in st.wheels do
					wheels[i] = {
						contact = w.isInContact,
						normal = { w.contactNormalWS.x, w.contactNormalWS.y, w.contactNormalWS.z },
						point = { w.contactPointWS.x, w.contactPointWS.y, w.contactPointWS.z },
						distance = w.rawHitDistance,
						material = w.materialName,
					}
				end
				local _, up = Math3D.quatBasis(st.rot)
				return {
					raceTick = st.race.raceTick,
					pos = { st.pos.x, st.pos.y, st.pos.z },
					up = { up.x, up.y, up.z },
					speed = st.speed,
					linVel = { st.linVel.x, st.linVel.y, st.linVel.z },
					wheels = wheels,
				}
			elseif op == "driftFire" and firstEntry ~= nil then
				local st: KartSolver.KartState = firstEntry.state
				local visYaw = tonumber(a) or 0.0
				local pType = tonumber(b) or ItemTuning.POWERUP_BOWLING
				st.speed = 20.0
				st.skid.visualRotation = visYaw
				local proxy = KartSolver.makeFlyableProxy(firstEntry.player.UserId, st, 1, sessionConfig.difficulty)
				local proxies = { proxy }
				local spawned: Flyable.FlyableEntry? = nil
				if pType == ItemTuning.POWERUP_BOWLING then
					spawned = Flyable.spawnBowling(flyableWorld, proxy, false)
				elseif pType == ItemTuning.POWERUP_CAKE then
					spawned = Flyable.spawnCake(flyableWorld, proxy, proxies, false)
				elseif pType == ItemTuning.POWERUP_PLUNGER then
					spawned = Flyable.spawnPlunger(flyableWorld, proxy, proxies, false, false)
				end
				firstEntry.forceSnapshot = true
				local _, _, alignedFwd = Math3D.quatBasis(KartSolver.getAlignedRotation(st))
				local _, _, physFwd = Math3D.quatBasis(st.rot)
				local launchVel = if spawned then spawned.vel else { x = 0, y = 0, z = 0 }
				return {
					launchVel = { launchVel.x, launchVel.y, launchVel.z },
					alignedFwd = { alignedFwd.x, alignedFwd.y, alignedFwd.z },
					physFwd = { physFwd.x, physFwd.y, physFwd.z },
				}
			elseif op == "SET_ALL_POWERUPS" and type(a) == "table" then
				local items = a :: { { number } }
				local targets: { KartSolver.KartState } = {}
				if firstEntry ~= nil then
					table.insert(targets, firstEntry.state)
				end
				if dummyEnabled then
					table.insert(targets, dummyState)
				end
				for _, extra in extraAIs do
					table.insert(targets, extra.state)
				end
				if localP2State ~= nil then
					table.insert(targets, localP2State)
				end
				for idx, stTarget in targets do
					local spec = items[idx]
					if type(spec) == "table" then
						local pType = math.clamp(math.floor(tonumber(spec[1]) or 0), 0, 10)
						local pCount = math.max(0, math.floor(tonumber(spec[2]) or 0))
						stTarget.heldPowerup = pType
						stTarget.heldPowerupCount = if pType == 0 then 0 else math.max(1, pCount)
					end
				end
				if firstEntry ~= nil then
					firstEntry.forceSnapshot = true
				end
				return #targets
			elseif op == "setSkinVariant" and type(a) == "string" then
				local vIdx = if type(b) == "number"
					then math.clamp(math.floor(b), 1, 6)
					else SkinVariantPalette.nameToIndex(tostring(b))
				Workspace:SetAttribute("OpenKartVariantOverride_" .. a, vIdx)
				if firstEntry ~= nil then
					firstEntry.forceSnapshot = true
				end
				return vIdx
			elseif op == "teleportBot" and type(a) == "string" then
				local targetSt: KartSolver.KartState? = nil
				if a == TestDummyKart.DUMMY_STRING_ID then
					targetSt = dummyState
				else
					for _, extra in extraAIs do
						if extra.sid == a then
							targetSt = extra.state
							break
						end
					end
				end
				if targetSt ~= nil then
					targetSt.pos = {
						x = tonumber(b) or targetSt.pos.x,
						y = tonumber(c) or targetSt.pos.y,
						z = tonumber(d) or targetSt.pos.z,
					}
					local yaw = tonumber(e) or 0.0
					targetSt.rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw)
					targetSt.linVel = { x = 0, y = 0, z = 0 }
					targetSt.angVel = { x = 0, y = 0, z = 0 }
					targetSt.speed = 0.0
					if firstEntry ~= nil then
						firstEntry.forceSnapshot = true
					end
					return true
				end
				return false
			elseif op == "dropLogEnable" then
				KartSolver.debugDrop.enabled = a == true
				KartSolver.debugDrop.thresholdMps = tonumber(b) or 10.0
				return KartSolver.debugDrop.enabled
			elseif op == "dropLogGet" then
				local copy = table.clone(KartSolver.debugDrop.log)
				if a == "clear" then
					table.clear(KartSolver.debugDrop.log)
				end
				return copy
			elseif op == "getTrackObjects" then
				-- Studio telemetry: every track-object body's pose and sleep state (sim space).
				local rows = {}
				for _, body in trackObjectWorld.bodies do
					table.insert(rows, {
						id = body.id,
						kind = body.kind,
						enabled = body.enabled,
						pos = { body.pos.x, body.pos.y, body.pos.z },
						vel = { body.linVel.x, body.linVel.y, body.linVel.z },
						init = { body.initPos.x, body.initPos.y, body.initPos.z },
						asleep = body.asleep,
						grounded = body.grounded,
						resetWhenBelow = body.resetWhenBelow,
					})
				end
				return rows
			elseif op == "getMatchCounts" then
				local dynCount = 0
				for _, it in itemWorld.items do
					if not it.original then
						dynCount += 1
					end
				end
				return {
					flyables = #flyableWorld.entries,
					dynamicItems = dynCount,
				}
			elseif op == "spawnTestHazards" and firstEntry ~= nil then
				local st: KartSolver.KartState = firstEntry.state
				local proxy = KartSolver.makeFlyableProxy(firstEntry.player.UserId, st, 1, sessionConfig.difficulty)
				local proxies = { proxy }
				Flyable.spawnBowling(flyableWorld, proxy, false)
				Flyable.spawnCake(flyableWorld, proxy, proxies, false)
				Flyable.spawnPlunger(flyableWorld, proxy, proxies, false, false)
				ItemWorld.dropNewItem(itemWorld, "banana", st.pos, firstEntry.player.UserId, worldQuery)
				ItemWorld.dropBubblegum(itemWorld, st.pos, firstEntry.player.UserId, worldQuery)
				firstEntry.forceSnapshot = true
				return true
			elseif op == "dropGum" then
				-- a, b, c = STK-space position; d = true for gum dropped by Nolok
				local dropped = ItemWorld.dropBubblegum(
					itemWorld,
					{ x = tonumber(a) or 0, y = tonumber(b) or 0, z = tonumber(c) or 0 },
					0,
					worldQuery,
					d == true
				)
				if firstEntry ~= nil then
					firstEntry.forceSnapshot = true
				end
				return dropped.id
			elseif op == "restartRace" then
				resetFullRace()
				return true
			elseif op == "attachBomb" and firstEntry ~= nil then
				local targetSt: KartSolver.KartState = if a == TestDummyKart.DUMMY_STRING_ID
					then dummyState
					else firstEntry.state
				for _, extra in extraAIs do
					if extra.sid == a then
						targetSt = extra.state
					end
				end
				local ticks = math.max(0, math.floor(tonumber(b) or 7200))
				targetSt.attachmentType = ItemTuning.ATTACHMENT_BOMB
				targetSt.attachmentTicksLeft = ticks
				targetSt.attachmentPrevOwnerId = -1
				firstEntry.forceSnapshot = true
				return ticks
			elseif op == "attachParachute" and firstEntry ~= nil then
				-- a = "local" or an AI sid, b = ticks, c = initial speed (defaults to the current speed)
				local targetSt: KartSolver.KartState? = if a == "local"
					then firstEntry.state
					elseif a == TestDummyKart.DUMMY_STRING_ID then dummyState
					else nil
				for _, extra in extraAIs do
					if extra.sid == a then
						targetSt = extra.state
					end
				end
				if targetSt == nil then
					return false
				end
				local ticks = math.max(0, math.floor(tonumber(b) or 1200))
				targetSt.attachmentType = ItemTuning.ATTACHMENT_PARACHUTE
				targetSt.attachmentTicksLeft = ticks
				targetSt.attachmentInitialSpeed = tonumber(c) or targetSt.speed
				ItemEffectState.setParachuteDrag(targetSt.itemEffect, true)
				firstEntry.forceSnapshot = true
				return ticks
			elseif (op == "aiTelemetry" or op == "aiPerturb") and aiDebug ~= nil then
				local racers: { AiDebugStats.Racer } = {}
				if dummyEnabled then
					table.insert(racers, { sid = TestDummyKart.DUMMY_STRING_ID, state = dummyState, ai = dummyAI })
				end
				for _, extra in extraAIs do
					table.insert(racers, extra)
				end
				if op == "aiTelemetry" then
					if a == "reset" then
						table.clear(aiDebug)
					end
					return AiDebugStats.report(aiDebug, racers, activeTrack)
				end
				for _, racer in racers do
					if racer.sid == a then
						return AiDebugStats.perturb(racer, tostring(b), activeTrack)
					end
				end
				return false
			elseif op == "getCollisionParticipants" then
				local outKarts = {}
				local function pushK(idNum: number, sid: string, st: KartSolver.KartState)
					table.insert(outKarts, {
						id = idNum,
						sid = sid,
						kartId = st.profile.kartId,
						pos = { st.pos.x, st.pos.y, st.pos.z },
						rot = { st.rot.w, st.rot.x, st.rot.y, st.rot.z },
						linVel = { st.linVel.x, st.linVel.y, st.linVel.z },
						speed = st.speed,
						effectType = st.itemEffect.effectType,
						isSuppressed = ItemEffectState.isDriverInputSuppressed(st.itemEffect),
					})
				end
				if dummyEnabled then
					pushK(TestDummyKart.DUMMY_KART_ID, TestDummyKart.DUMMY_STRING_ID, dummyState)
				end
				for _, extra in extraAIs do
					pushK(extra.id, extra.sid, extra.state)
				end
				if localP2State ~= nil then
					pushK(LOCAL_P2_KART_ID, LOCAL_P2_STRING_ID, localP2State)
				end
				local pIdx = 1
				for _, pEntry in entries do
					pIdx += 1
					local numId = if pEntry.player.UserId ~= 0 then pEntry.player.UserId else pIdx
					pushK(numId, tostring(numId), pEntry.state)
				end
				return { count = #outKarts, karts = outKarts }
			elseif op == "setPlayerVelocity" and firstEntry ~= nil then
				local vx = tonumber(a) or 0.0
				local vy = tonumber(b) or 0.0
				local vz = tonumber(c) or 0.0
				firstEntry.state.linVel = { x = vx, y = vy, z = vz }
				local _, _, fwd = Math3D.quatBasis(firstEntry.state.rot)
				firstEntry.state.speed = Math3D.dot(firstEntry.state.linVel, fwd)
				if firstEntry.ghostRecorder ~= nil then
					GhostRecorder.markCheated(firstEntry.ghostRecorder, "debug_set_velocity")
				end
				firstEntry.forceSnapshot = true
				return true
			elseif op == "fireTestBowling" and firstEntry ~= nil then
				local shooterSt = firstEntry.state
				local shooterId = if firstEntry.player.UserId ~= 0 then firstEntry.player.UserId else 2
				local proxy = KartSolver.makeFlyableProxy(shooterId, shooterSt, 1, sessionConfig.difficulty)
				local entry = Flyable.spawnBowling(flyableWorld, proxy, a == true)
				if type(b) == "number" and type(c) == "number" then
					local speed = tonumber(d) or Math3D.len(entry.vel)
					local dir = Math3D.normalize({ x = b :: number, y = 0, z = c :: number }, { x = 0, y = 0, z = 1 })
					entry.vel = Math3D.scale(dir, speed)
				end
				firstEntry.forceSnapshot = true
				return entry.id
			elseif op == "measureMaxPen" then
				local parts: { KartSolver.CollisionParticipant } = {}
				if dummyEnabled then
					table.insert(parts, { id = TestDummyKart.DUMMY_KART_ID, state = dummyState })
				end
				for _, extra in extraAIs do
					table.insert(parts, { id = extra.id, state = extra.state })
				end
				if localP2State ~= nil then
					table.insert(parts, { id = LOCAL_P2_KART_ID, state = localP2State })
				end
				local pIdx = 1
				for _, pEntry in entries do
					pIdx += 1
					local numId = if pEntry.player.UserId ~= 0 then pEntry.player.UserId else pIdx
					table.insert(parts, { id = numId, state = pEntry.state })
				end
				return KartSolver.measureMaxKartPenetration(parts)
			elseif op == "fireTestFlyable" or op == "giveShield" or op == "listFlyables" then
				-- Studio-only counterplay probes; items are used through the normal stepWithItems paths
				local karts: { { sid: string, id: number, state: KartSolver.KartState } } = {}
				if firstEntry ~= nil then
					local userId = firstEntry.player.UserId
					table.insert(
						karts,
						{ sid = "player", id = if userId ~= 0 then userId else 2, state = firstEntry.state }
					)
				end
				if dummyEnabled then
					table.insert(
						karts,
						{ sid = TestDummyKart.DUMMY_STRING_ID, id = TestDummyKart.DUMMY_KART_ID, state = dummyState }
					)
				end
				for _, extra in extraAIs do
					table.insert(karts, { sid = extra.sid, id = extra.id, state = extra.state })
				end
				if op == "listFlyables" then
					local flyables = {}
					for _, fly in flyableWorld.entries do
						table.insert(flyables, {
							id = fly.id,
							kind = fly.kind,
							ownerId = fly.ownerId,
							targetKartId = fly.targetKartId,
							pos = { fly.pos.x, fly.pos.y, fly.pos.z },
							trackedGroundY = fly.trackedGroundY,
							currentMaxHeight = fly.currentMaxHeight,
							movedToInfinity = fly.movedToInfinity,
						})
					end
					local kartInfo = {}
					for _, kart in karts do
						kartInfo[kart.sid] = {
							id = kart.id,
							pos = { kart.state.pos.x, kart.state.pos.y, kart.state.pos.z },
							speed = kart.state.speed,
							effectType = kart.state.itemEffect.effectType,
							attachmentType = kart.state.attachmentType,
							attachmentTicksLeft = kart.state.attachmentTicksLeft,
						}
					end
					return { flyables = flyables, karts = kartInfo }
				end

				-- fireTestFlyable(ownerSlot, kind, lookBack, targetSlot?) / giveShield(slot)
				local powerupByKind: { [string]: number } = {
					bowling = ItemTuning.POWERUP_BOWLING,
					cake = ItemTuning.POWERUP_CAKE,
					plunger = ItemTuning.POWERUP_PLUNGER,
					rubber_ball = ItemTuning.POWERUP_RUBBERBALL,
					swatter = ItemTuning.POWERUP_SWATTER,
				}
				local powerup = if op == "giveShield" then ItemTuning.POWERUP_BUBBLEGUM else powerupByKind[tostring(b)]
				local owner: { sid: string, id: number, state: KartSolver.KartState }? = nil
				local proxies: { Flyable.KartProxy } = {}
				for index, kart in karts do
					if kart.sid == a then
						owner = kart
					end
					-- The requested target is ranked first so a basketball homes on it
					local rank = if kart.sid == d then 1 else index + 1
					table.insert(
						proxies,
						KartSolver.makeFlyableProxy(kart.id, kart.state, rank, sessionConfig.difficulty :: string)
					)
				end
				if owner == nil or powerup == nil then
					return false
				end
				local before = flyableWorld.nextId
				KartSolver.setPowerup(owner.state, powerup, 1)
				owner.state.fireWasDown = false
				KartSolver.stepWithItems(
					owner.state,
					{
						accel = 0,
						brake = false,
						steer = 0,
						drift = false,
						fire = true,
						lookBack = op == "fireTestFlyable" and c == true,
					},
					worldQuery,
					FixedStep.FIXED_DT,
					itemWorld,
					{
						isServer = true,
						advanceItemWorld = false,
						kartId = owner.id,
						flyableWorld = flyableWorld,
						allKartProxies = proxies,
						drivelineCenters = activeTrack.drivelineQuadCenters,
					}
				)
				if firstEntry ~= nil then
					firstEntry.forceSnapshot = true
				end
				if op == "giveShield" then
					return KartSolver.isShielded(owner.state)
				end
				if powerup == ItemTuning.POWERUP_SWATTER then
					-- Armed: a bomb-removal swing when the kart carried a bomb, otherwise the 10 s swatter.
					return owner.state.attachmentType == ItemTuning.ATTACHMENT_SWATTER
				end
				return if flyableWorld.nextId > before then before else false
			elseif op == "grantNitro" and firstEntry ~= nil then
				KartSolver.addNitro(firstEntry.state, tonumber(a) or 20.0)
				if firstEntry.ghostRecorder ~= nil then
					GhostRecorder.markCheated(firstEntry.ghostRecorder, "debug_grant_nitro")
				end
				firstEntry.forceSnapshot = true
				return true
			elseif op == "simulateTimeTrialGhostRun" then
				local targetPlayer = if firstEntry ~= nil then firstEntry.player else nil
				local uid = if targetPlayer ~= nil then targetPlayer.UserId else 1
				local dName = if targetPlayer ~= nil then targetPlayer.Name else "StudioPlayer"
				local tId = if type(a) == "string" and #a > 0 then a else activeTrack.trackId
				local trk = TrackRegistry.getOriented(tId, false)
				local pts = trk.drivelineQuadCenters
				local samples: { GhostCodec.GhostSample } = {}
				local sampleCount = 80
				for sIdx = 1, sampleCount do
					local frac = (sIdx - 1) / math.max(1, sampleCount - 1)
					local pIdx = math.clamp(1 + math.floor(frac * math.max(1, #pts - 1)), 1, #pts)
					local pNextIdx = math.min(#pts, pIdx + 1)
					local pt = pts[pIdx]
					local ptNext = pts[pNextIdx]
					local dx = ptNext.x - pt.x
					local dz = ptNext.z - pt.z
					local yaw = if (dx * dx + dz * dz) > 1e-6 then math.atan2(dx, dz) else trk.startYawRad
					table.insert(samples, {
						pos = { x = pt.x, y = (pt.y or 0) + 0.35, z = pt.z },
						rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw),
						steer = math.sin(sIdx * 0.2) * 0.35,
						skidding = (sIdx >= 20 and sIdx <= 35),
						nitro = (sIdx >= 40 and sIdx <= 55),
						zipper = (sIdx >= 56 and sIdx <= 64),
					})
				end
				local totalTimeMs = math.round(((sampleCount - 1) / GhostCodec.SAMPLE_HZ) * 1000)
				local meta: GhostCodec.GhostMetadata = {
					userId = uid,
					displayName = dName,
					kartId = "tux",
					trackId = tId,
					laps = 1,
					reverse = false,
					totalTimeMs = totalTimeMs,
					bestLapMs = totalTimeMs,
					recordedAt = os.time(),
					version = GhostCodec.VERSION,
				}
				local payload, encErr = GhostCodec.encode(meta, samples)
				if payload == nil then
					return { ok = false, err = encErr }
				end
				local cfgKey = GhostStoreCore.makeConfigKey(tId, 1, false)
				local saveRes = GhostStore.submitRunSync(uid, cfgKey, meta, payload)
				local listRes = GhostStore.listForConfig(uid, cfgKey)
				return {
					ok = true,
					configKey = cfgKey,
					payloadBytes = #payload,
					saveResult = saveRes,
					listCount = #listRes.globalTop10,
					hasPb = listRes.personalBest ~= nil,
					slot = {
						kind = "pb",
						userId = uid,
						displayName = dName,
						kartId = "tux",
						totalTimeMs = totalTimeMs,
					},
				}
			elseif op == "switchTrack" and type(a) == "string" then
				local nextConfig = table.clone(sessionConfig)
				-- An add-on id is registered by applySessionStart (prepareForRace), so it cannot be looked up yet.
				nextConfig.trackId = if AddonService.isAddonId(a) then a else TrackRegistry.get(a).trackId
				if type(b) == "string" then
					-- optional kart id (an add-on kart must be loaded so its profile is registered first)
					if AddonService.isAddonId(b) then
						AddonService.ensureLoaded(b)
					end
					nextConfig.kartId = b
				end
				if type(c) == "number" then
					nextConfig.aiCount = math.max(0, math.floor(c)) -- 0 = a solo drive with no dummy or AI karts
				end
				applySessionStart(nextConfig, localP2Owner, inLobbySession)
				return activeTrack.trackId
			elseif op == "startSoccer" and type(a) == "string" then
				local nextConfig = table.clone(sessionConfig)
				nextConfig.trackId = TrackRegistry.get(a).trackId
				nextConfig.raceType = "SOCCER"
				nextConfig.aiCount = tonumber(b) or 1
				nextConfig.arena = { goalTarget = tonumber(c) or 3 }
				applySessionStart(nextConfig, localP2Owner, false)
				return activeTrack.trackId
			elseif op == "setBall" and type(a) == "table" then
				local sess = arena.session
				if sess == nil or sess.ball == nil then
					return false
				end
				local ballBody = sess.ball
				if type(a.pos) == "table" then
					local px, py, pz = tonumber(a.pos[1]) or 0, tonumber(a.pos[2]) or 0, tonumber(a.pos[3]) or 0
					ballBody.pos = { x = px, y = py, z = pz }
					ballBody.prevPos = { x = px, y = py, z = pz }
				end
				if type(a.vel) == "table" then
					ballBody.linVel = {
						x = tonumber(a.vel[1]) or 0,
						y = tonumber(a.vel[2]) or 0,
						z = tonumber(a.vel[3]) or 0,
					}
				end
				ballBody.enabled = true
				if a.hitter ~= nil and sess.soccer ~= nil then
					local hitterId = if a.hitter == "first" then sess.ids[1] else tostring(a.hitter)
					SoccerWorld.setBallHitter(sess.soccer, hitterId)
				end
				return true
			end
			return nil
		end
	end

	-- Solver input each kart received on its last tick, replicated so clients can predict nearby karts.
	local appliedInputs: { [KartSolver.KartState]: KartSolver.KartInput } = setmetatable({}, { __mode = "k" }) :: any
	local function heldAccelOf(state: KartSolver.KartState): number
		local applied = appliedInputs[state]
		return if applied ~= nil then applied.accel else 0.0
	end
	local function heldBrakeOf(state: KartSolver.KartState): boolean
		local applied = appliedInputs[state]
		return applied ~= nil and applied.brake
	end

	local stepper: FixedStep.Accumulator
	stepper = FixedStep.new({
		onDebtDropped = function(dropped: number)
			totalDroppedDebt += dropped
			local droppedTicks = math.round(dropped / FixedStep.FIXED_DT)
			for _, entry in entries do
				ServerInputBuffer.shift(entry.inputBuffer, droppedTicks)
			end
			warn(string.format("[OpenKart] FixedStep shed %.4fs debt at tick %d", dropped, stepper:getTick()))
		end,
	})

	ReservedLobbyService.setTeleportFailureHandler(
		function(player: Player, reason: string, retrying: boolean, message: string)
			lobbyStateRemote:FireClient(player, {
				type = "TELEPORT_ERROR",
				reason = reason,
				retrying = retrying,
				message = message,
			})
		end
	)

	-- One kart entry for a connected player (arrival, return to the lobby, live join).
	local function newEntry(
		player: Player,
		entryProfile: typeof(profile),
		pos: { x: number, y: number, z: number },
		yaw: number,
		seed: number?
	): PlayerKartEntry
		player.ReplicationFocus = arenaPrimaryPart
		local state = KartSolver.createState(entryProfile, pos, yaw, seed)
		initRaceProgress(state, pos, yaw)
		return {
			player = player,
			state = state,
			progress = AIController.createState(activeTrack.drivelineQuadCenters, state.pos),
			input = {
				accel = 0,
				brake = false,
				steer = 0,
				drift = false,
				nitro = false,
				fire = false,
				lookBack = false,
			},
			inputBuffer = ServerInputBuffer.new(),
			throttle = SnapshotThrottle.new(),
			resetSeq = 1,
			resetRequested = false,
			forceSnapshot = true,
			resetNoticeText = "",
			resetNoticeExpirySec = 0,
			lastDiagLogSec = 0,
			lastLoggedSweepCount = 0,
			lastHornSec = -10.0,
			ghostRecorder = nil,
		}
	end
	mp.newEntry = newEntry

	local function displayNameOf(player: Player): string
		return player.Name
	end

	-- A player who arrives while a match runs only watches (server_lobby.cpp:L1453-L1458). They own no kart entry,
	-- are not in the load gate, the ranked roster or the arena, and are sent the track through the normal
	-- LOADING phase first. False when the lobby cannot admit them (password / full): they wait in the lobby room.
	beginSpectating = function(player: Player, preAdmitted: boolean): boolean
		local uid = getLobbyUserId(player)
		local cached = RankingStore.getCachedSummary(uid, displayNameOf(player))
		LobbyState.addPlayer(lobby, uid, player.Name, preAdmitted, cached.rank, cached.points)
		if not LobbyState.admitSpectator(lobby, uid, preAdmitted) then
			broadcastLobbyState(nil)
			return false
		end
		SpectatorRoster.add(spectators, uid, os.clock())
		spectatorPlayers[uid] = player
		spectatorThrottles[uid] = SnapshotThrottle.new()
		spectatorLoading[uid] = true
		spectatorForce[uid] = true
		LobbyState.setSpectating(lobby, uid, true)
		player.ReplicationFocus = arenaPrimaryPart
		broadcastLobbyState(nil)
		broadcastSessionState(player)
		broadcastModeState(player)
		return true
	end

	endSpectating = function(player: Player)
		local uid = getLobbyUserId(player)
		SpectatorRoster.remove(spectators, uid)
		spectatorPlayers[uid] = nil
		spectatorThrottles[uid] = nil
		spectatorLoading[uid] = nil
		spectatorForce[uid] = nil
		LobbyState.setSpectating(lobby, uid, false)
	end

	-- Live join (server_lobby.cpp:L1400-L1493): STK reuses a reserved kart slot; OpenKart registers the kart in the
	-- running arena session. The race clock and every other kart's tick are untouched, the new kart reaches the
	-- other receivers through its first full record, and it hovers for 3 s (kart.cpp:L1427-L1440) so every client
	-- has it before it can touch anyone.
	liveJoinPlayer = function(player: Player): (boolean, string?)
		local uid = getLobbyUserId(player)
		if not SpectatorRoster.has(spectators, uid) or entries[player] ~= nil then
			return false, "NOT_SPECTATING"
		end
		if spectatorLoading[uid] then
			return false, "STILL_LOADING"
		end
		local decision = liveJoinDecision()
		if not decision.allowed then
			return false, decision.reason
		end
		local session = arena.session
		if session == nil then
			return false, "NO_GAME"
		end
		local sid = tostring(uid)
		local rt = session.raceType
		local team: number? = nil
		local slot: number? = nil
		if rt == "SOCCER" or rt == "CAPTURE_THE_FLAG" then
			if session.teams[sid] ~= nil then
				-- Back after leaving this match: the same team and start slot.
				team, slot = session.teams[sid], session.slots[sid]
			else
				local lobbyTeam: number? = nil
				for _, lp in ipairs(lobby.players) do
					if lp.userId == uid and lp.admitted and (lp.team == 0 or lp.team == 1) then
						lobbyTeam = lp.team
						break
					end
				end
				team = lobbyTeam or TeamAssign.liveJoinTeam(session.teams)
				slot = TeamAssign.nextSlot(session.slots, session.teams, team :: number)
			end
		end
		if not ArenaSession.addLiveKart(session, sid, team, slot) then
			return false, "NO_GAME"
		end
		local rawPos, yaw = ArenaSession.startPose(session, sid)
		local kartId = lobbyKartFor(player)
		local entryProfile = if kartId ~= profile.kartId
			then KartTuning.buildProfileForKart(kartId, sessionConfig.difficulty)
			else profile
		KartAssetHydrator.hydrateKart(entryProfile.kartId)
		local pos = ArenaSession.resolveSafeSpawnPos(rawPos, worldQuery, entryProfile.collisionHeight)
		-- Keep live-join hover strictly below any arena ceiling/dome barrier.
		local ceilHit = worldQuery.raycast(
			{ x = pos.x, y = pos.y + 0.5, z = pos.z },
			{ x = 0, y = 1, z = 0 },
			KartTuning.liveJoin.hoverHeightM + 1.0
		)
		if ceilHit ~= nil and ceilHit.distance < KartTuning.liveJoin.hoverHeightM + 0.5 then
			pos = { x = pos.x, y = math.max(pos.y, pos.y - KartTuning.liveJoin.hoverHeightM * 0.5), z = pos.z }
		end
		local entry = newEntry(player, entryProfile, pos, yaw, 10007 + math.abs(player.UserId))
		entry.state.team = team
		arena.stateBySid[sid] = entry.state
		arena.sidOfState[entry.state] = sid
		local hold = LiveJoinHold.new(pos, yaw, LiveJoinHold.untilTickFor(raceClock.raceTick))
		liveJoinHolds[player] = hold
		-- Pin the kart at hoverHeightM immediately so the very first snapshot matches LiveJoinHold.fromNet.
		LiveJoinHold.apply(hold, entry.state, raceClock.raceTick)
		entries[player] = entry
		afk.tracker.benched[uid] = nil
		endSpectating(player)
		mp.lastLiveJoinSig = nil
		ModeDirector.addRacer(modeDirector, sid, displayNameOf(player), entryProfile.kartId)
		broadcastSessionState(player)
		broadcastModeState(nil)
		broadcastLobbyState(nil)
		mp.syncRegistry()
		return true, nil
	end

	-- The round is over: spectators and anyone else without a kart come back into the roster with a kart on the
	-- grid, so the next kart select / vote / race treats them like every other lobby member.
	promoteWaitingPlayers = function()
		AfkPolicy.reset(afk.tracker)
		SpectatorRoster.endRound(spectators)
		table.clear(spectatorPlayers)
		table.clear(spectatorThrottles)
		table.clear(spectatorLoading)
		table.clear(spectatorForce)
		table.clear(liveJoinHolds)
		local filterToLobby = mp.isMultiplayerSession()
		for _, p in Players:GetPlayers() do
			if entries[p] == nil and (not filterToLobby or mp.inLobbyRoster(getLobbyUserId(p))) then
				entries[p] = newEntry(p, profile, activeTrack.startPos, activeTrack.startYawRad)
			end
		end
	end

	local function spawnForPlayer(player: Player)
		local arrivalOk, arrivalErr, arrivalEntry = ReservedLobbyService.validateArrival(player)
		if not arrivalOk then
			warn(string.format("[OpenKart][Matchmaking] Rejected %s arrival: %s", player.Name, tostring(arrivalErr)))
			player:Kick("Invalid lobby teleport token (" .. tostring(arrivalErr) .. ").")
			return
		end
		if arrivalEntry ~= nil then
			-- Arrived through Create/Find Server: apply the registry settings once and join the lobby
			-- already admitted (join token and password were checked before the teleport).
			if hostedLobbyId == nil then
				hostedLobbyId = arrivalEntry.lobbyId
				LobbyState.applyServerConfig(lobby, {
					serverName = arrivalEntry.serverName,
					trackId = arrivalEntry.trackId,
					difficulty = arrivalEntry.difficulty,
					raceType = arrivalEntry.raceType,
					maxPlayers = arrivalEntry.maxPlayers,
					aiCount = arrivalEntry.aiCount,
					hasPassword = arrivalEntry.hasPassword,
					ranked = arrivalEntry.ranked,
				}, arrivalEntry.hostUserId)
				ReservedLobbyService.startTtlRefresh(arrivalEntry.lobbyId, lobbyRegistryStatus)
			end
			local uid = getLobbyUserId(player)
			local dName = player.Name
			local cachedSum = RankingStore.getCachedSummary(uid, dName)
			LobbyState.addPlayer(lobby, uid, player.Name, true, cachedSum.rank, cachedSum.points)
			if sessionPhase ~= "RACING" and sessionPhase ~= "LOADING" then
				sessionPhase = "LOBBY"
			end
			broadcastLobbyState(nil)
			mp.syncRegistry()
		end
		RankingStore.loadPlayerAsync(player, function(summary)
			local uid = getLobbyUserId(player)
			if LobbyState.setPlayerRanking(lobby, uid, summary.rank, summary.points) then
				broadcastLobbyState(nil)
			end
		end)
		if entries[player] then
			return
		end
		-- Arriving while a match runs: watch it, and drive only through a live join (server_lobby.cpp:L1225-L1293).
		if inLobbySession and (sessionPhase == "RACING" or sessionPhase == "LOADING") and next(entries) ~= nil then
			if not SpectatorRoster.has(spectators, getLobbyUserId(player)) then
				beginSpectating(player, arrivalEntry ~= nil)
			end
			return
		end
		entries[player] = newEntry(player, profile, activeTrack.startPos, activeTrack.startYawRad)
	end

	local function removeForPlayer(player: Player)
		local uid = getLobbyUserId(player)
		endSpectating(player)
		afk.tracker.benched[uid] = nil
		local prevHost = lobby.hostUserId
		local newHost = LobbyState.removePlayer(lobby, uid)
		mp.removePlayerFromActiveMatch(player)
		if #lobby.players == 0 and (inLobbySession or sessionPhase == "LOBBY") then
			raceLoadGate = nil
			mp.lastLiveJoinSig = nil
			LobbyState.returnToLobby(lobby)
			teardownMatchWorld()
			modeDirector = ModeDirector.new()
			inLobbySession = false
			sessionPhase = "MENU"
		end
		mp.syncRegistry()
		if not pumpVoting() then
			broadcastLobbyState(nil)
		end
		if newHost ~= prevHost and #lobby.players > 0 then
			broadcastSessionState(nil)
		end
	end

	Players.PlayerAdded:Connect(spawnForPlayer)
	Players.PlayerRemoving:Connect(removeForPlayer)
	for _, player in Players:GetPlayers() do
		spawnForPlayer(player)
	end

	inputRemote.OnServerEvent:Connect(function(player: Player, rawPacket: any)
		local entry = entries[player]
		if not entry then
			return
		end
		local packet = NetCodec.decodeInputs(rawPacket)
		if packet == nil then
			return
		end
		local wantsReset, wantsGrantNitro =
			ServerInputBuffer.receive(entry.inputBuffer, packet, stepper:getTick(), os.clock())
		if wantsReset then
			entry.resetRequested = true
		end
		if DEBUG_ALLOW_NITRO_GRANT and wantsGrantNitro then
			KartSolver.addNitro(entry.state, profile.nitro.bigContainer)
			if entry.ghostRecorder ~= nil then
				GhostRecorder.markCheated(entry.ghostRecorder, "debugGrantNitro")
			end
			entry.forceSnapshot = true
		end
	end)

	-- Kart id used by the flyables / collisions (extraAIs.id, or the human's UserId) -> match sid.
	local function arenaSidOfKartId(id: number): string?
		for _, extra in extraAIs do
			if extra.id == id then
				return extra.sid
			end
		end
		return tostring(id)
	end

	local function computeStandingsAndProxies(): ({ [string]: number }, { Flyable.KartProxy })
		local racers: { TestDummyKart.RacerProgress } = {}
		local idx = 0
		if dummyEnabled then
			idx += 1
			table.insert(racers, {
				id = TestDummyKart.DUMMY_STRING_ID,
				state = dummyState,
				initialPosition = idx,
				aiState = dummyAI,
			})
		end
		for _, extra in extraAIs do
			idx += 1
			-- An eliminated FTL kart is out of the world: no rank, no target for items (follow_the_leader.cpp:L155)
			if not ModeDirector.isEliminated(modeDirector, extra.sid) then
				table.insert(racers, {
					id = extra.sid,
					state = extra.state,
					initialPosition = idx,
					aiState = extra.ai,
				})
			end
		end
		if
			localP2State ~= nil
			and localP2AI ~= nil
			and not ModeDirector.isEliminated(modeDirector, LOCAL_P2_STRING_ID)
		then
			idx += 1
			table.insert(racers, {
				id = LOCAL_P2_STRING_ID,
				state = localP2State,
				initialPosition = idx,
				aiState = localP2AI,
			})
		end
		for _, entry in entries do
			idx += 1
			local sid = tostring(if entry.player.UserId ~= 0 then entry.player.UserId else idx)
			if not ModeDirector.isEliminated(modeDirector, sid) then
				table.insert(racers, {
					id = sid,
					state = entry.state,
					initialPosition = idx,
					aiState = entry.progress,
				})
			end
		end
		local ranked = Standings.compute(
			TestDummyKart.buildStandingsEntries(racers, activeTrack.drivelineQuadCenters, activeTrack.checkpoints)
		)
		local rankById: { [string]: number } = {}
		for _, r in ranked do
			rankById[r.id] = r.rank
		end
		local proxies: { Flyable.KartProxy } = {}
		if dummyEnabled then
			table.insert(
				proxies,
				KartSolver.makeFlyableProxy(
					TestDummyKart.DUMMY_KART_ID,
					dummyState,
					rankById[TestDummyKart.DUMMY_STRING_ID] or 1,
					sessionConfig.difficulty
				)
			)
		end
		for _, extra in extraAIs do
			if not ModeDirector.isEliminated(modeDirector, extra.sid) then
				table.insert(
					proxies,
					KartSolver.makeFlyableProxy(
						extra.id,
						extra.state,
						rankById[extra.sid] or 1,
						sessionConfig.difficulty
					)
				)
			end
		end
		if localP2State ~= nil then
			table.insert(
				proxies,
				KartSolver.makeFlyableProxy(
					LOCAL_P2_KART_ID,
					localP2State,
					rankById[LOCAL_P2_STRING_ID] or 2,
					sessionConfig.difficulty
				)
			)
		end
		local pIdx = 1
		for _, entry in entries do
			pIdx += 1
			local numId = if entry.player.UserId ~= 0 then entry.player.UserId else pIdx
			local sid = tostring(numId)
			if not ModeDirector.isEliminated(modeDirector, sid) then
				table.insert(
					proxies,
					KartSolver.makeFlyableProxy(numId, entry.state, rankById[sid] or 2, sessionConfig.difficulty)
				)
			end
		end
		if arena.session ~= nil then
			-- Flyable owners: remember who hit whom so the match can credit the attacker (flyable.cpp:L603).
			for _, p in proxies do
				local origExplode, origSquash = p.onExplode, p.onSquash
				local victim = arenaSidOfKartId(p.id)
				p.onExplode = function(directHit: boolean, worldTicks: number, hitterId: number?)
					origExplode(directHit, worldTicks, hitterId)
					local hitter = if hitterId ~= nil then arenaSidOfKartId(hitterId) else nil
					if victim ~= nil and hitter ~= nil then
						arena.hitter[victim] = hitter
					end
				end
				p.onSquash = function(durationSec: number, slowdown: number, worldTicks: number, hitterId: number?)
					origSquash(durationSec, slowdown, worldTicks, hitterId)
					local hitter = if hitterId ~= nil then arenaSidOfKartId(hitterId) else nil
					if victim ~= nil and hitter ~= nil then
						arena.hitter[victim] = hitter
					end
				end
			end
		end
		return rankById, proxies
	end

	local voteSnapshotAccum = 0.0
	RunService.Heartbeat:Connect(function(dt: number)
		if geometryLoading then
			return
		end
		if sessionPhase == "LOADING" then
			if raceLoadGate ~= nil then
				local done, timedOut = RaceLoadState.tickGate(raceLoadGate, os.clock())
				if done then
					if timedOut then
						warn("[OpenKart] Client asset load timeout; starting race")
					end
					beginRaceFromLoading()
				end
			end
			return
		end
		if sessionPhase ~= "RACING" then
			if lobby.phase == "VOTING" and lobby.voting.active then
				local resolvedCfg = LobbyState.evaluateVoting(lobby, lobbyNow())
				if resolvedCfg ~= nil then
					broadcastLobbyState(nil)
					applySessionStart(resolvedCfg, nil, true)
				else
					voteSnapshotAccum += dt
					if voteSnapshotAccum >= 0.5 then
						voteSnapshotAccum = 0.0
						broadcastLobbyState(nil)
					end
				end
			end
			return
		end
		debug.profilebegin("OpenKart_ServerSim")
		local _, _ = stepper:advance(dt, function(fixedDt: number)
			local prevPhase = raceClock.phase
			local racePhase: RaceState.RacePhase = RaceState.step(raceClock) :: RaceState.RacePhase
			local raceTick = raceClock.raceTick
			ItemWorld.tick(itemWorld)
			-- IPO movers are a pure function of the ticks since GO (three_d_animation.cpp:L86-L92).
			TrackObjectWorld.setSimMoverTick(trackObjectWorld, TrackObjectWorld.moverTicks(trackObjectWorld, raceTick))
			local activeHazards = TrackObjectWorld.getActiveHazardPositions(trackObjectWorld)
			local rankById, preProxies = computeStandingsAndProxies()

			-- Follow the Leader / Easter Egg Hunt / Grand Prix: advance the mode and apply its events.
			if modeDirector.ftl ~= nil or modeDirector.egg ~= nil then
				local ranking: { string } = {}
				for sid in rankById do
					table.insert(ranking, sid)
				end
				table.sort(ranking, function(a, b)
					return (rankById[a] or 0) < (rankById[b] or 0)
				end)
				local positions: { [string]: { number } } = {}
				if modeDirector.egg ~= nil then
					local pIdx = #modeDirector.humans
					for _, entry in entries do
						pIdx += 1
						local sid = tostring(if entry.player.UserId ~= 0 then entry.player.UserId else pIdx)
						positions[sid] = { entry.state.pos.x, entry.state.pos.y, entry.state.pos.z }
					end
				end
				-- Leader hit: explosion or rescue start (follow_the_leader.cpp:L230-L236; explosion_animation.cpp:L64-L69)
				if modeDirector.ftl ~= nil and dummyEnabled then
					local hitNow = dummyState.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION
						or KartSolver.isRescuing(dummyState)
					if hitNow and not ftlLeaderHitLatched then
						ModeDirector.leaderHit(modeDirector)
					end
					ftlLeaderHitLatched = hitNow
				end
				local function stateForSid(sid: string): KartSolver.KartState?
					if sid == TestDummyKart.DUMMY_STRING_ID then
						return dummyState
					end
					for _, extra in extraAIs do
						if extra.sid == sid then
							return extra.state
						end
					end
					local fallback = #extraAIs + (if dummyEnabled then 1 else 0)
					for _, entry in entries do
						fallback += 1
						if tostring(if entry.player.UserId ~= 0 then entry.player.UserId else fallback) == sid then
							return entry.state
						end
					end
					return nil
				end
				for _, ev in
					ModeDirector.step(modeDirector, fixedDt, RaceState.isActiveRacePhase(racePhase), ranking, positions)
				do
					if ev.kind == "eliminate" and ev.id ~= nil then
						local st = stateForSid(ev.id)
						if st ~= nil then
							st.race.raceFinished = true
							st.race.finishTick = raceTick
						end
						for _, e in entries do
							e.forceSnapshot = true
						end
					elseif ev.kind == "finishAll" and ev.order ~= nil then
						-- Everybody finishes in the final order (follow_the_leader.cpp:L244-L283 terminateRace).
						for i, sid in ev.order do
							local st = stateForSid(sid)
							if st ~= nil then
								st.race.raceFinished = true
								st.race.finishTick = raceTick + i
							end
						end
						modeLastFinish = { order = ev.order, times = ev.times or {} }
						-- Follow the leader and egg hunts have no laps, so this is their only end of race.
						AchievementService.onModeFinished(ev.order)
						if modeDirector.egg ~= nil then
							local egg = modeDirector.egg
							for _, entry in entries do
								local best, isNew = EggHuntRecords.submit(
									entry.player.UserId,
									sessionConfig.trackId,
									sessionConfig.difficulty,
									egg.finishTime
								)
								eggBestTime = best
								eggNewBest = isNew
								HighscoreStore.submit(entry.player.UserId, {
									mode = "EASTER_EGG_HUNT",
									track = sessionConfig.trackId,
									difficulty = sessionConfig.difficulty,
									karts = 1,
									laps = 0,
									reverse = false,
									time = egg.finishTime,
									kart = entry.state.profile.kartId,
								})
							end
						end
						for _, e in entries do
							e.forceSnapshot = true
						end
					end
				end
				if modeDirector.dirty then
					broadcastModeState(nil)
				end
			end

			-- Follow the Leader: every kart's signed race distance and position, for the AI contexts below.
			local ftlRacers: { FtlPace.Racer } = {}
			if modeDirector.ftl ~= nil then
				local function addRacer(sid: string, st: KartSolver.KartState, ai: AIController.AIState, human: boolean)
					table.insert(ftlRacers, {
						sid = sid,
						state = st,
						lapDistance = ai.lapDistance,
						rank = if ModeDirector.isEliminated(modeDirector, sid) then nil else rankById[sid],
						isHuman = human,
					})
				end
				if dummyEnabled then
					addRacer(TestDummyKart.DUMMY_STRING_ID, dummyState, dummyAI, false)
				end
				for _, ex in extraAIs do
					addRacer(ex.sid, ex.state, ex.ai, false)
				end
				if localP2State ~= nil and localP2AI ~= nil then
					addRacer(LOCAL_P2_STRING_ID, localP2State, localP2AI, true)
				end
				local humanIdx = #extraAIs + (if dummyEnabled then 1 else 0)
				for _, e in entries do
					humanIdx += 1
					local sid = tostring(if e.player.UserId ~= 0 then e.player.UserId else humanIdx)
					addRacer(sid, e.state, e.progress, true)
				end
				local tracker = ftlTracker
					or FtlPace.create(AIController.computeTotalLapLength(activeTrack.drivelineQuadCenters))
				ftlTracker = tracker
				FtlPace.trackAll(tracker, ftlRacers)
			end

			local function buildAIContext(
				aiState: AIController.AIState,
				ks: KartSolver.KartState,
				aiPosIdx: number,
				sid: string
			): AIController.AIContext
				local playerDist = 0.0
				for _, e in entries do
					playerDist = aiState.totalDistance - e.progress.totalDistance
					break
				end
				local nearestAheadDist = 999.0
				local nearestBehindDist = 999.0
				local aheadAngleAbs = 3.14
				local behindAngleAbs = 3.14
				local aheadInvuln = false
				local behindInvuln = false
				local aheadHasShield = false
				local invRot = Math3D.quatConjugate(ks.rot)
				local function checkOpp(oppState: KartSolver.KartState, oppDist: number)
					if oppState == ks then
						return
					end
					local lc = Math3D.quatRotateVec(invRot, Math3D.sub(oppState.pos, ks.pos))
					local ang = math.atan2(math.abs(lc.x), math.abs(lc.z))
					local delta = oppDist - aiState.totalDistance
					if delta >= 0.0 and lc.z > 0.0 and delta < nearestAheadDist then
						nearestAheadDist = delta
						aheadAngleAbs = ang
						aheadInvuln = oppState.itemEffect.invulnerableTicks > 0
						aheadHasShield = oppState.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
					elseif delta < 0.0 and lc.z < 0.0 and -delta < nearestBehindDist then
						nearestBehindDist = -delta
						behindAngleAbs = ang
						behindInvuln = oppState.itemEffect.invulnerableTicks > 0
					end
				end
				for _, e in entries do
					checkOpp(e.state, e.progress.totalDistance)
				end
				if localP2State ~= nil and localP2AI ~= nil then
					checkOpp(localP2State, localP2AI.totalDistance)
				end
				if dummyEnabled then
					checkOpp(dummyState, dummyAI.totalDistance)
				end
				for _, ex in extraAIs do
					checkOpp(ex.state, ex.ai.totalDistance)
				end
				local ctx: AIController.AIContext = {
					difficulty = sessionConfig.difficulty :: string,
					distToPlayer = playerDist,
					aiPos = aiPosIdx,
					numAi = sessionConfig.aiCount,
					nearestAheadDist = nearestAheadDist,
					nearestBehindDist = nearestBehindDist,
					aheadAngleAbs = aheadAngleAbs,
					behindAngleAbs = behindAngleAbs,
					aheadInvuln = aheadInvuln,
					behindInvuln = behindInvuln,
					aheadHasShield = aheadHasShield,
					itemWorld = itemWorld,
					trackObjectWorld = trackObjectWorld,
					lapsRemaining = math.max(1, raceClock.totalLaps - math.max(0, ks.race.lap)),
					hazards = activeHazards,
				}
				if modeDirector.ftl ~= nil and ftlTracker ~= nil then
					-- Replaces the player distance, AI position and ahead / behind karts with the FTL rules.
					FtlPace.applyContext(ctx, ftlTracker, sid, modeDirector.ftl.leaderId, ftlRacers)
				end
				return ctx
			end

			local arenaCtx: ArenaSession.Context = {
				getState = function(sid: string): KartSolver.KartState?
					return arena.stateBySid[sid]
				end,
				query = worldQuery,
				dt = fixedDt,
				active = RaceState.isActiveRacePhase(racePhase),
				itemWorld = itemWorld,
				trackObjectWorld = trackObjectWorld,
			}

			-- Apply what the match reported (ArenaSession events): eliminations and the final order finish karts,
			-- teleports and eliminations are pushed to clients at once.
			local function applyArenaEvents(evs: { ArenaSession.Event })
				if #evs == 0 then
					return
				end
				for _, ev in evs do
					if ev.kind == "goal" and ev.correct == true and type(ev.scorerId) == "string" then
						AchievementService.onSoccerGoal(tonumber(ev.scorerId) or 0)
					elseif ev.kind == "capture" and type(ev.id) == "string" then
						AchievementService.onCtfCapture(tonumber(ev.id) or 0)
					end
					if ev.kind == "eliminate" and ev.id ~= nil then
						local st = arena.stateBySid[ev.id]
						if st ~= nil then
							st.race.raceFinished = true
							st.race.finishTick = raceTick
						end
					elseif ev.kind == "finishAll" and ev.order ~= nil then
						for i, sid in ev.order do
							local st = arena.stateBySid[sid]
							if st ~= nil then
								st.race.raceFinished = true
								st.race.finishTick = raceTick + i
							end
						end
						modeLastFinish = { order = ev.order, times = ev.times or {} }
						AchievementService.onModeFinished(ev.order)
					elseif ev.kind == "place" and ev.id ~= nil then
						-- A goal reset teleports the kart: the client snaps to it instead of reconciling.
						local st = arena.stateBySid[ev.id]
						for _, e in entries do
							if e.state == st then
								e.resetSeq += 1
							end
						end
					end
				end
				for _, e in entries do
					e.forceSnapshot = true
				end
				modeDirector.dirty = true
			end

			-- Debug label for the rescue log (KartSolver.debugDrop): which trigger fired.
			local function rescueReason(
				kState: KartSolver.KartState,
				stuck: boolean,
				edge: boolean,
				requested: boolean
			): string
				local parts: { string } = {}
				if requested then
					table.insert(parts, "requested")
				end
				if kState.pos.y < activeTrack.voidResetYMeters then
					table.insert(parts, "void")
				end
				if kState.resetTriggered then
					table.insert(parts, "reset:" .. kState.activeMaterialName)
				end
				if stuck then
					table.insert(parts, "stuck")
				end
				if edge then
					table.insert(parts, "edge")
				end
				return table.concat(parts, "+")
			end

			-- Battle / soccer rescue (rescue_animation.cpp:L82 counts it as a hit): soccer karts return to their start
			-- slot, battle karts to the start farthest from every other kart (world_with_rank.cpp:L175-L215).
			local function triggerArenaRescue(kState: KartSolver.KartState): boolean
				local sess = arena.session :: ArenaSession.Session
				local sid = arena.sidOfState[kState]
				if sid == nil then
					return false
				end
				local others: { Math3D.Vec3 } = {}
				for osid, st in arena.stateBySid do
					if osid ~= sid then
						table.insert(others, st.pos)
					end
				end
				local pos, yaw = ArenaSession.rescuePose(sess, sid, others, worldQuery, kState.profile.collisionHeight)
				KartSolver.debugDrop.reason = "arena"
				local ok = KartSolver.triggerRescue(kState, pos, yaw, { x = 0, y = 1, z = 0 })
				if ok then
					applyArenaEvents(ArenaSession.kartHit(sess, sid, nil, arenaCtx))
				end
				return ok
			end

			local function triggerKartRescue(
				kState: KartSolver.KartState,
				prof: KartTuning.KartProfile,
				reason: string?
			): boolean
				if arena.session ~= nil then
					return triggerArenaRescue(kState)
				end
				KartSolver.debugDrop.reason = reason or ""
				local targetPos, targetYawRad, targetQuad, targetBranch = CheckManager.resolveClampedRescuePose(
					kState.lastRescueQuadIdx,
					kState.lastRescuePos,
					kState.lastRescueYawRad,
					activeTrack.checkpoints,
					kState.race.lap,
					kState.race.nextCheckpoint,
					activeTrack.drivelineQuadCenters,
					activeTrack.startPos,
					activeTrack.startYawRad,
					worldQuery,
					prof.collisionHeight,
					kState.pos,
					kState.lastRescueBranchIdx,
					activeTrack.drivelineBranches
				)
				if activeTrack.rescueStepsBack == true and targetQuad > 0 then
					targetPos, targetYawRad, targetQuad, targetBranch = CheckManager.stepRescueBack(
						targetPos,
						targetYawRad,
						targetQuad,
						targetBranch,
						kState.race.lap,
						kState.race.nextCheckpoint,
						activeTrack.checkpoints,
						activeTrack.drivelineQuadCenters,
						activeTrack.drivelineBranches,
						prof.collisionHeight
					)
				end
				if targetQuad > 0 then
					kState.lastRescueQuadIdx = targetQuad
					kState.lastRescueBranchIdx = targetBranch
				end
				local verifiedPos, verifiedYaw, groundOk, errReason, verifiedUp = CheckManager.verifyRescuePlacement(
					targetPos,
					targetYawRad,
					activeTrack.drivelineQuadCenters,
					worldQuery,
					prof.collisionHeight,
					nil,
					activeTrack.drivelineBranches,
					targetBranch,
					CheckManager.getRescueNormal(
						activeTrack.drivelineQuadNormals,
						targetQuad,
						activeTrack.drivelineBranches,
						targetBranch
					),
					activeTrack.drivelineQuadNormals
				)
				if not groundOk then
					warn(string.format("[OpenKart][Rescue] Post-rescue ground check failed: %s", tostring(errReason)))
				end
				return KartSolver.triggerRescue(kState, verifiedPos, verifiedYaw, verifiedUp)
			end

			local function stepArenaAi(extra: { id: number, sid: string, state: KartSolver.KartState })
				local sess = arena.session :: ArenaSession.Session
				local st = extra.state
				local input: KartSolver.KartInput = {
					accel = 0,
					brake = false,
					steer = 0,
					drift = false,
					nitro = false,
					fire = false,
					lookBack = false,
				}
				local wantsRescue = false
				if arenaCtx.active and not st.race.raceFinished then
					input, wantsRescue = ArenaSession.aiInput(sess, extra.sid, st, arenaCtx)
				end
				if
					(st.pos.y < activeTrack.voidResetYMeters or st.resetTriggered or wantsRescue)
					and not KartSolver.isRescuing(st)
				then
					triggerKartRescue(st, st.profile, "arena")
				end
				local filtered = KartSolver.stepRaceInput(st, input, raceTick, racePhase)
				appliedInputs[st] = filtered
				local rank = rankById[extra.sid] or 1
				KartSolver.stepWithItems(st, filtered, worldQuery, fixedDt, itemWorld, {
					isServer = true,
					advanceItemWorld = false,
					kartId = extra.id,
					flyableWorld = flyableWorld,
					allKartProxies = preProxies,
					drivelineCenters = activeTrack.drivelineQuadCenters,
					rank = rank,
					difficulty = sessionConfig.difficulty :: string,
					rollPowerup = function(_s, ev)
						rollCounter += 1
						local seed = math.floor(os.clock() * 1000)
							+ rollCounter * 7919
							+ ev.id * 101
							+ itemWorld.elapsedTicks * 31
						return powerupMgr:getRandomPowerup(rank, seed, itemWorld.elapsedTicks * fixedDt)
					end,
				})
				if not RaceState.isStartPhase(racePhase) and not KartSolver.isRescuing(st) then
					KartSolver.stepCannons(st, activeTrack.cannons)
					TrackObjectWorld.collideKart(trackObjectWorld, st, itemWorld.elapsedTicks)
				end
			end

			local function recordLapCompletion(kartId: string, holderName: string, completedLapTicks: number?)
				if completedLapTicks ~= nil and completedLapTicks > 0 then
					if fastestLapTicks < 0 or completedLapTicks < fastestLapTicks then
						fastestLapTicks = completedLapTicks
						fastestLapKartId = kartId
						fastestLapHolderName = holderName
						fastestLapRemote:FireAllClients({
							kartId = kartId,
							holderName = holderName,
							timeTicks = completedLapTicks,
						})
						for _, e in entries do
							e.forceSnapshot = true
						end
					end
				end
			end

			local function formatAiDisplayName(kId: string): string
				return string.upper(string.sub(kId, 1, 1)) .. string.sub(kId, 2) .. " (AI)"
			end

			if dummyEnabled then
				local dummyAnimSuppressed = ItemEffectState.isDriverInputSuppressed(dummyState.itemEffect)
				local dummyEdgeRescue, nextDummyDescent = EdgeRescue.evaluate({
					numWheelsGrounded = KartSolver.countGroundedWheels(dummyState),
					pos = dummyState.pos,
					linVelY = dummyState.linVel.y,
					airborneDescentTicks = dummyState.airborneDescentTicks,
					racePhase = racePhase,
					isRescuing = KartSolver.isRescuing(dummyState),
					hasItemAnimation = dummyAnimSuppressed,
					worldQuery = worldQuery,
					drivelineQuadCenters = activeTrack.drivelineQuadCenters,
					drivelineBranches = activeTrack.drivelineBranches,
					activeBranchIdx = dummyState.lastRescueBranchIdx,
					hintQuadIdx = dummyState.lastRescueQuadIdx,
					deferToResetContact = activeTrack.edgeRescueDefersToReset == true,
				})
				dummyState.airborneDescentTicks = nextDummyDescent
				local dummyStuck = AIController.stepStuckWatchdog(
					dummyAI,
					dummyState,
					RaceState.isActiveRacePhase(racePhase),
					dummyAnimSuppressed,
					raceTick
				)
				if
					EdgeRescue.wantsAutoRescue({
						eggHunt = modeDirector.egg ~= nil,
						posY = dummyState.pos.y,
						voidY = activeTrack.voidResetYMeters,
						resetTriggered = dummyState.resetTriggered,
						offTrack = dummyEdgeRescue,
						stuck = dummyStuck,
					}) and not KartSolver.isRescuing(dummyState)
				then
					if
						triggerKartRescue(
							dummyState,
							dummyState.profile,
							rescueReason(dummyState, dummyStuck, dummyEdgeRescue, false)
						) and aiDebug ~= nil
					then
						local racer = { sid = TestDummyKart.DUMMY_STRING_ID, state = dummyState, ai = dummyAI }
						AiDebugStats.noteRescue(aiDebug, racer, dummyStuck)
					end
				end
				local dummyRank = rankById[TestDummyKart.DUMMY_STRING_ID] or 1
				local rawDummyInput = if dummyState.race.raceFinished
					then AIController.computeCoastInput(
						dummyAI,
						dummyState,
						activeTrack.drivelineQuadCenters,
						fixedDt,
						activeTrack.drivelineBranches :: any
					)
					else TestDummyKart.computeCruiseInput(
						dummyState,
						dummyAI,
						fixedDt,
						nil,
						activeTrack.drivelineQuadCenters,
						buildAIContext(dummyAI, dummyState, 1, TestDummyKart.DUMMY_STRING_ID),
						activeTrack.drivelineBranches
					)
				local dummyInput = KartSolver.stepRaceInput(dummyState, rawDummyInput, raceTick, racePhase)
				appliedInputs[dummyState] = dummyInput
				if aiDebug ~= nil then
					local racer = { sid = TestDummyKart.DUMMY_STRING_ID, state = dummyState, ai = dummyAI }
					AiDebugStats.record(aiDebug, racer, dummyInput, activeTrack)
				end
				KartSolver.stepWithItems(dummyState, dummyInput, worldQuery, fixedDt, itemWorld, {
					isServer = true,
					advanceItemWorld = false,
					kartId = TestDummyKart.DUMMY_KART_ID,
					flyableWorld = flyableWorld,
					allKartProxies = preProxies,
					drivelineCenters = activeTrack.drivelineQuadCenters,
					rank = dummyRank,
					difficulty = sessionConfig.difficulty :: string,
					rollPowerup = function(_s, ev)
						rollCounter += 1
						local seed = math.floor(os.clock() * 1000)
							+ rollCounter * 7919
							+ ev.id * 101
							+ itemWorld.elapsedTicks * 31
						return powerupMgr:getRandomPowerup(dummyRank, seed, itemWorld.elapsedTicks * fixedDt)
					end,
				})
				if not KartSolver.isRescuing(dummyState) and not dummyState.rescueJustFinished then
					local _, _, _, dLapTicks = CheckManager.stepKart(
						dummyState.race,
						activeTrack.checkpoints,
						KartSolver.getCheckPrevPos(dummyState),
						dummyState.pos,
						raceTick,
						raceClock.totalLaps
					)
					if not RaceState.isStartPhase(racePhase) then
						KartSolver.stepCannons(dummyState, activeTrack.cannons)
						TrackObjectWorld.collideKart(trackObjectWorld, dummyState, itemWorld.elapsedTicks)
						CheckTrigger.stepKart(
							trackTriggerWorld,
							TestDummyKart.DUMMY_STRING_ID,
							KartSolver.getCheckPrevPos(dummyState),
							dummyState.pos,
							raceTick
						)
					end
					recordLapCompletion(
						TestDummyKart.DUMMY_STRING_ID,
						formatAiDisplayName(dummyState.profile.kartId),
						dLapTicks
					)
					local dBrIdx, dQIdx = AIController.getCurrentBranchAndNode(
						dummyAI,
						activeTrack.drivelineQuadCenters,
						activeTrack.drivelineBranches :: any
					)
					KartSolver.updateLastRescuePose(
						dummyState,
						activeTrack.checkpoints,
						activeTrack.drivelineQuadCenters,
						worldQuery,
						activeTrack.drivelineBranches,
						dBrIdx,
						dQIdx
					)
				end
			end

			for aiIdx, extra in extraAIs do
				if ModeDirector.isEliminated(modeDirector, extra.sid) then
					continue
				end
				if arena.session ~= nil then
					stepArenaAi(extra)
					continue
				end
				local extraAnimSuppressed = ItemEffectState.isDriverInputSuppressed(extra.state.itemEffect)
				local extraEdgeRescue, nextExtraDescent = EdgeRescue.evaluate({
					numWheelsGrounded = KartSolver.countGroundedWheels(extra.state),
					pos = extra.state.pos,
					linVelY = extra.state.linVel.y,
					airborneDescentTicks = extra.state.airborneDescentTicks,
					racePhase = racePhase,
					isRescuing = KartSolver.isRescuing(extra.state),
					hasItemAnimation = extraAnimSuppressed,
					worldQuery = worldQuery,
					drivelineQuadCenters = activeTrack.drivelineQuadCenters,
					drivelineBranches = activeTrack.drivelineBranches,
					activeBranchIdx = extra.state.lastRescueBranchIdx,
					hintQuadIdx = extra.state.lastRescueQuadIdx,
					deferToResetContact = activeTrack.edgeRescueDefersToReset == true,
				})
				extra.state.airborneDescentTicks = nextExtraDescent
				local extraStuck = AIController.stepStuckWatchdog(
					extra.ai,
					extra.state,
					RaceState.isActiveRacePhase(racePhase),
					extraAnimSuppressed,
					raceTick
				)
				if
					EdgeRescue.wantsAutoRescue({
						eggHunt = modeDirector.egg ~= nil,
						posY = extra.state.pos.y,
						voidY = activeTrack.voidResetYMeters,
						resetTriggered = extra.state.resetTriggered,
						offTrack = extraEdgeRescue,
						stuck = extraStuck,
					}) and not KartSolver.isRescuing(extra.state)
				then
					if
						triggerKartRescue(
							extra.state,
							extra.state.profile,
							rescueReason(extra.state, extraStuck, extraEdgeRescue, false)
						) and aiDebug ~= nil
					then
						AiDebugStats.noteRescue(aiDebug, extra, extraStuck)
					end
				end
				local extraRank = rankById[extra.sid] or 1
				local rawExtraInput = if extra.state.race.raceFinished
					then AIController.computeCoastInput(
						extra.ai,
						extra.state,
						activeTrack.drivelineQuadCenters,
						fixedDt,
						activeTrack.drivelineBranches :: any
					)
					else TestDummyKart.computeCruiseInput(
						extra.state,
						extra.ai,
						fixedDt,
						nil,
						activeTrack.drivelineQuadCenters,
						buildAIContext(extra.ai, extra.state, aiIdx + 1, extra.sid),
						activeTrack.drivelineBranches
					)
				local extraInput = KartSolver.stepRaceInput(extra.state, rawExtraInput, raceTick, racePhase)
				appliedInputs[extra.state] = extraInput
				if aiDebug ~= nil then
					AiDebugStats.record(aiDebug, extra, extraInput, activeTrack)
				end
				KartSolver.stepWithItems(extra.state, extraInput, worldQuery, fixedDt, itemWorld, {
					isServer = true,
					advanceItemWorld = false,
					kartId = extra.id,
					flyableWorld = flyableWorld,
					allKartProxies = preProxies,
					drivelineCenters = activeTrack.drivelineQuadCenters,
					rank = extraRank,
					difficulty = sessionConfig.difficulty :: string,
					rollPowerup = function(_s, ev)
						rollCounter += 1
						local seed = math.floor(os.clock() * 1000)
							+ rollCounter * 7919
							+ ev.id * 101
							+ itemWorld.elapsedTicks * 31
						return powerupMgr:getRandomPowerup(extraRank, seed, itemWorld.elapsedTicks * fixedDt)
					end,
				})
				if not KartSolver.isRescuing(extra.state) and not extra.state.rescueJustFinished then
					local _, _, _, eLapTicks = CheckManager.stepKart(
						extra.state.race,
						activeTrack.checkpoints,
						KartSolver.getCheckPrevPos(extra.state),
						extra.state.pos,
						raceTick,
						raceClock.totalLaps
					)
					if not RaceState.isStartPhase(racePhase) then
						KartSolver.stepCannons(extra.state, activeTrack.cannons)
						TrackObjectWorld.collideKart(trackObjectWorld, extra.state, itemWorld.elapsedTicks)
						CheckTrigger.stepKart(
							trackTriggerWorld,
							extra.sid,
							KartSolver.getCheckPrevPos(extra.state),
							extra.state.pos,
							raceTick
						)
					end
					recordLapCompletion(extra.sid, formatAiDisplayName(extra.state.profile.kartId), eLapTicks)
					local eBrIdx, eQIdx = AIController.getCurrentBranchAndNode(
						extra.ai,
						activeTrack.drivelineQuadCenters,
						activeTrack.drivelineBranches :: any
					)
					KartSolver.updateLastRescuePose(
						extra.state,
						activeTrack.checkpoints,
						activeTrack.drivelineQuadCenters,
						worldQuery,
						activeTrack.drivelineBranches,
						eBrIdx,
						eQIdx
					)
				end
			end

			if localP2State ~= nil and localP2AI ~= nil then
				local p2EdgeRescue, nextP2Descent = EdgeRescue.evaluate({
					numWheelsGrounded = KartSolver.countGroundedWheels(localP2State),
					pos = localP2State.pos,
					linVelY = localP2State.linVel.y,
					airborneDescentTicks = localP2State.airborneDescentTicks,
					racePhase = racePhase,
					isRescuing = KartSolver.isRescuing(localP2State),
					hasItemAnimation = ItemEffectState.isDriverInputSuppressed(localP2State.itemEffect),
					worldQuery = worldQuery,
					drivelineQuadCenters = activeTrack.drivelineQuadCenters,
					drivelineBranches = activeTrack.drivelineBranches,
					activeBranchIdx = localP2State.lastRescueBranchIdx,
					hintQuadIdx = localP2State.lastRescueQuadIdx,
					deferToResetContact = activeTrack.edgeRescueDefersToReset == true,
				})
				localP2State.airborneDescentTicks = nextP2Descent
				if
					EdgeRescue.wantsAutoRescue({
						eggHunt = modeDirector.egg ~= nil,
						posY = localP2State.pos.y,
						voidY = activeTrack.voidResetYMeters,
						resetTriggered = localP2State.resetTriggered,
						offTrack = p2EdgeRescue,
						stuck = false,
					}) and not KartSolver.isRescuing(localP2State)
				then
					triggerKartRescue(
						localP2State,
						localP2State.profile,
						rescueReason(localP2State, false, p2EdgeRescue, false)
					)
				end
				local p2Raw = if localP2State.race.raceFinished
					then AIController.computeCoastInput(
						localP2AI,
						localP2State,
						activeTrack.drivelineQuadCenters,
						fixedDt
					)
					else localP2Input
				local p2Filtered = KartSolver.stepRaceInput(localP2State, p2Raw, raceTick, racePhase)
				appliedInputs[localP2State] = p2Filtered
				KartSolver.stepWithItems(localP2State, p2Filtered, worldQuery, fixedDt, itemWorld, {
					isServer = true,
					advanceItemWorld = false,
					kartId = LOCAL_P2_KART_ID,
					flyableWorld = flyableWorld,
					allKartProxies = preProxies,
					drivelineCenters = activeTrack.drivelineQuadCenters,
					rank = rankById[LOCAL_P2_STRING_ID] or 2,
					difficulty = sessionConfig.difficulty :: string,
					rollPowerup = function(_s, ev)
						rollCounter += 1
						local seed = math.floor(os.clock() * 1000)
							+ rollCounter * 7919
							+ ev.id * 101
							+ itemWorld.elapsedTicks * 31
						return powerupMgr:getRandomPowerup(
							rankById[LOCAL_P2_STRING_ID] or 2,
							seed,
							itemWorld.elapsedTicks * fixedDt
						)
					end,
				})
				if not KartSolver.isRescuing(localP2State) and not localP2State.rescueJustFinished then
					local _, _, _, p2LapTicks = CheckManager.stepKart(
						localP2State.race,
						activeTrack.checkpoints,
						KartSolver.getCheckPrevPos(localP2State),
						localP2State.pos,
						raceTick,
						raceClock.totalLaps
					)
					if not RaceState.isStartPhase(racePhase) then
						KartSolver.stepCannons(localP2State, activeTrack.cannons)
						TrackObjectWorld.collideKart(trackObjectWorld, localP2State, itemWorld.elapsedTicks)
						CheckTrigger.stepKart(
							trackTriggerWorld,
							"local_p2",
							KartSolver.getCheckPrevPos(localP2State),
							localP2State.pos,
							raceTick
						)
					end
					recordLapCompletion(LOCAL_P2_STRING_ID, "Player 2", p2LapTicks)
					local p2BrIdx, p2QIdx = AIController.getCurrentBranchAndNode(
						localP2AI,
						activeTrack.drivelineQuadCenters,
						activeTrack.drivelineBranches :: any
					)
					KartSolver.updateLastRescuePose(
						localP2State,
						activeTrack.checkpoints,
						activeTrack.drivelineQuadCenters,
						worldQuery,
						activeTrack.drivelineBranches,
						p2BrIdx,
						p2QIdx
					)
				end
				AIController.updateProgress(localP2AI, localP2State.pos, activeTrack.drivelineQuadCenters)
			end

			local collisionParticipants: { KartSolver.CollisionParticipant } = {}
			if dummyEnabled then
				table.insert(collisionParticipants, { id = TestDummyKart.DUMMY_KART_ID, state = dummyState })
			end
			for _, extra in extraAIs do
				if not ModeDirector.isEliminated(modeDirector, extra.sid) then
					table.insert(collisionParticipants, { id = extra.id, state = extra.state })
				end
			end
			if localP2State ~= nil then
				table.insert(collisionParticipants, { id = LOCAL_P2_KART_ID, state = localP2State })
			end
			local playerFallbackIdx = 1
			local playerCount = 0
			local finishedPlayerCount = 0

			for _, entry in entries do
				playerCount += 1
				playerFallbackIdx += 1
				-- Exactly one buffered input per server tick, so the seq mapping never drifts.
				entry.input = ServerInputBuffer.consume(entry.inputBuffer, stepper:getTick())
				if inLobbySession then
					local afkEvent = AfkPolicy.step(
						afk.tracker,
						entry.player,
						RaceState.isActiveRacePhase(racePhase) and not entry.state.race.raceFinished,
						AfkPolicy.isActive(entry.input, entry.resetRequested),
						fixedDt
					)
					if afkEvent == "KICK" then
						table.insert(afk.kicks, entry.player)
					elseif afkEvent ~= nil then
						afk.remote:FireClient(
							entry.player,
							{ state = afkEvent, secondsLeft = AfkPolicy.KICK_SEC - AfkPolicy.WARN_SEC }
						)
					end
				end
				if
					ModeDirector.isEliminated(
						modeDirector,
						tostring(if entry.player.UserId ~= 0 then entry.player.UserId else playerFallbackIdx)
					)
				then
					entry.state.race.raceFinished = true
					finishedPlayerCount += 1
					continue
				end
				local pEdgeRescue, nextPDescent = false, entry.state.airborneDescentTicks
				-- arenas have no driveline: only the void plane and reset surfaces rescue
				if arena.session == nil then
					pEdgeRescue, nextPDescent = EdgeRescue.evaluate({
						numWheelsGrounded = KartSolver.countGroundedWheels(entry.state),
						pos = entry.state.pos,
						linVelY = entry.state.linVel.y,
						airborneDescentTicks = entry.state.airborneDescentTicks,
						racePhase = racePhase,
						isRescuing = KartSolver.isRescuing(entry.state),
						hasItemAnimation = ItemEffectState.isDriverInputSuppressed(entry.state.itemEffect),
						worldQuery = worldQuery,
						drivelineQuadCenters = activeTrack.drivelineQuadCenters,
						drivelineBranches = activeTrack.drivelineBranches,
						activeBranchIdx = entry.state.lastRescueBranchIdx,
						hintQuadIdx = entry.state.lastRescueQuadIdx,
						deferToResetContact = activeTrack.edgeRescueDefersToReset == true,
					})
				end
				entry.state.airborneDescentTicks = nextPDescent
				if
					(
						entry.resetRequested
						or EdgeRescue.wantsAutoRescue({
							eggHunt = modeDirector.egg ~= nil,
							posY = entry.state.pos.y,
							voidY = activeTrack.voidResetYMeters,
							resetTriggered = entry.state.resetTriggered,
							offTrack = pEdgeRescue,
							stuck = false,
						})
					) and not KartSolver.isRescuing(entry.state)
				then
					if entry.state.resetTriggered then
						entry.resetNoticeText = "RESET (" .. entry.state.activeMaterialName .. ")"
						entry.resetNoticeExpirySec = os.clock() + 1.5
					end
					triggerKartRescue(
						entry.state,
						profile,
						rescueReason(entry.state, false, pEdgeRescue, entry.resetRequested)
					)
					entry.resetRequested = false
					entry.forceSnapshot = true
				end
				local kartId = if entry.player.UserId ~= 0 then entry.player.UserId else playerFallbackIdx
				local myRank = rankById[tostring(kartId)] or 2
				local rawPlayerInput = if entry.state.race.raceFinished
					then AIController.computeCoastInput(
						entry.progress,
						entry.state,
						activeTrack.drivelineQuadCenters,
						fixedDt
					)
					else entry.input
				local filteredInput = KartSolver.stepRaceInput(entry.state, rawPlayerInput, raceTick, racePhase)
				appliedInputs[entry.state] = filteredInput
				local events = KartSolver.stepWithItems(entry.state, filteredInput, worldQuery, fixedDt, itemWorld, {
					isServer = true,
					advanceItemWorld = false,
					kartId = kartId,
					flyableWorld = flyableWorld,
					allKartProxies = preProxies,
					drivelineCenters = activeTrack.drivelineQuadCenters,
					rank = myRank,
					difficulty = "best",
					rollPowerup = function(_s, ev)
						rollCounter += 1
						local seed = math.floor(os.clock() * 1000)
							+ rollCounter * 7919
							+ ev.id * 101
							+ itemWorld.elapsedTicks * 31
						return powerupMgr:getRandomPowerup(myRank, seed, itemWorld.elapsedTicks * fixedDt)
					end,
				})
				-- Artist Debug flight (STK debug.cpp:L1674-L1689). The request rides the ordinary input packet; the server
				-- re-derives permission from its own session state and the player's saved settings, so in any
				-- multiplayer session (or with Artist Debug off) the request is dropped and the kart never leaves physics.
				if entry.inputBuffer.flyAxis ~= 0 then
					local flyAxis = ArtistDebug.acceptFlyAxis(
						entry.inputBuffer.flyAxis,
						SettingsStore.getCachedSettings(entry.player),
						mp.artistContext()
					)
					if flyAxis ~= 0 then
						FreeFlyMath.applyKartFlight(entry.state, flyAxis, fixedDt)
						entry.state.airborneDescentTicks = 0
						if entry.ghostRecorder ~= nil then
							GhostRecorder.markCheated(entry.ghostRecorder, "artist_debug_flight")
						end
					end
				end
				if entry.player.UserId ~= 0 then
					-- Achievement events derived from authoritative state transitions (never client-reported).
					local achUid = entry.player.UserId
					local achSt = entry.state
					for _, achEv in events do
						if achEv.isBanana then
							AchievementService.onBananaHit(achUid)
						end
					end
					local achPrev = ach.prev[entry.player]
					if achPrev ~= nil and racePhase == "RACE_PHASE" then
						if
							achPrev.held ~= ItemTuning.POWERUP_NONE
							and (
								achSt.heldPowerup == ItemTuning.POWERUP_NONE
								or (achSt.heldPowerup == achPrev.held and achSt.heldPowerupCount < achPrev.count)
							)
						then
							AchievementService.onPowerupUsed(achUid)
						end
						if
							achPrev.skid == "SKID_NONE"
							and achSt.skid.state ~= "SKID_NONE"
							and achSt.skid.state ~= "SKID_BREAK"
						then
							AchievementService.onSkid(achUid)
						end
					end
					ach.prev[entry.player] =
						{ held = achSt.heldPowerup, count = achSt.heldPowerupCount, skid = achSt.skid.state }
				end
				-- A live joiner hovers above its start for 3 s (kart.cpp:L1427-L1440); the client applies the same hold.
				LiveJoinHold.apply(liveJoinHolds[entry.player], entry.state, entry.state.race.raceTick)
				local chkChanged = false
				local justFin = false
				if not KartSolver.isRescuing(entry.state) and not entry.state.rescueJustFinished then
					local stepChanged, _, finNow, pLapTicks = CheckManager.stepKart(
						entry.state.race,
						activeTrack.checkpoints,
						KartSolver.getCheckPrevPos(entry.state),
						entry.state.pos,
						raceTick,
						raceClock.totalLaps
					)
					justFin = finNow
					if entry.player.UserId ~= 0 then
						-- Readable in a live server's console: why a driven lap did or did not count.
						if pLapTicks ~= nil then
							print(
								string.format(
									"[OpenKart][Lap] %d finished a lap on %s (now lap %d)",
									entry.player.UserId,
									activeTrack.trackId,
									entry.state.race.lap
								)
							)
						elseif not stepChanged then
							local why = CheckManager.describeRejectedLapPass(
								entry.state.race,
								activeTrack.checkpoints,
								KartSolver.getCheckPrevPos(entry.state),
								entry.state.pos
							)
							if why ~= nil then
								warn(
									string.format(
										"[OpenKart][Lap] %d on %s: %s",
										entry.player.UserId,
										activeTrack.trackId,
										why
									)
								)
							end
						end
						if pLapTicks ~= nil and pLapTicks > 0 and not sessionConfig.tutorial then
							AchievementService.onLapEnd(entry.player.UserId)
						end
						if finNow then
							-- A time trial's place, ghost count and ghost wins are AchievementService's, from the store.
							local trackDefaultLaps = TrackRegistry.get(sessionConfig.trackId).defaultLaps
							AchievementService.onRaceEnd(entry.player.UserId, {
								finished = true,
								position = rankById[tostring(kartId)] or 1,
								laps = sessionConfig.laps,
								defaultLaps = trackDefaultLaps,
								reverse = sessionConfig.reverse == true,
								numAIs = sessionConfig.aiCount,
								timeSec = RaceState.getRaceElapsedSec(entry.state.race.finishTick),
								lapLengthM = TimeTrialSanity.drivelineLengthM(activeTrack.drivelineQuadCenters),
							})
							local rt = sessionConfig.raceType
							local cheated = entry.ghostRecorder ~= nil and entry.ghostRecorder.cheated
							if
								(rt == "NORMAL_RACE" or rt == "TIME_TRIAL")
								and not sessionConfig.tutorial
								and not cheated
							then
								HighscoreStore.submit(entry.player.UserId, {
									mode = rt,
									track = sessionConfig.trackId,
									difficulty = sessionConfig.difficulty,
									karts = ach.numKarts or 1,
									laps = sessionConfig.laps,
									reverse = sessionConfig.reverse == true,
									time = RaceState.getRaceElapsedSec(entry.state.race.finishTick),
									kart = entry.state.profile.kartId,
								})
							end
						end
					end
					if not RaceState.isStartPhase(racePhase) then
						KartSolver.stepCannons(entry.state, activeTrack.cannons)
						TrackObjectWorld.collideKart(trackObjectWorld, entry.state, itemWorld.elapsedTicks)
						CheckTrigger.stepKart(
							trackTriggerWorld,
							tostring(kartId),
							KartSolver.getCheckPrevPos(entry.state),
							entry.state.pos,
							raceTick
						)
					end
					chkChanged = stepChanged
					local holder = entry.player.Name
					recordLapCompletion(tostring(kartId), holder, pLapTicks)
					local pBrIdx, pQIdx = AIController.getCurrentBranchAndNode(
						entry.progress,
						activeTrack.drivelineQuadCenters,
						activeTrack.drivelineBranches :: any
					)
					KartSolver.updateLastRescuePose(
						entry.state,
						activeTrack.checkpoints,
						activeTrack.drivelineQuadCenters,
						worldQuery,
						activeTrack.drivelineBranches,
						pBrIdx,
						pQIdx
					)
					KartSolver.useNearestRescuePoint(entry.state, activeTrack.rescuePoints)
				end
				AIController.updateProgress(entry.progress, entry.state.pos, activeTrack.drivelineQuadCenters)
				if entry.ghostRecorder ~= nil then
					GhostRecorder.recordTick(entry.ghostRecorder, raceTick, entry.state)
					if
						(justFin or entry.state.race.raceFinished)
						and not entry.ghostRecorder.finalized
						and entry.state.race.finishTick > RaceState.GO_TICK
					then
						local trackLenM = TimeTrialSanity.drivelineLengthM(activeTrack.drivelineQuadCenters)
						local recRes = GhostRecorder.finish(
							entry.ghostRecorder,
							entry.state.race.finishTick,
							entry.state,
							trackLenM,
							os.time()
						)
						if recRes.ok and recRes.meta ~= nil and recRes.payload ~= nil then
							local cfgKey = GhostStoreCore.makeConfigKey(
								sessionConfig.trackId,
								sessionConfig.laps,
								sessionConfig.reverse == true
							)
							GhostStore.submitRunAsync(entry.player, cfgKey, recRes.meta, recRes.payload)
						else
							local totMs = math.max(
								1,
								math.round(RaceState.getRaceElapsedSec(entry.state.race.finishTick) * 1000.0)
							)
							GhostStore.notifyRunResult(entry.player, {
								rejectedReason = recRes.reason or "invalid",
								persisted = false,
								storageMode = "session",
								isNewPB = false,
								isNewTop10 = false,
								totalTimeMs = totMs,
								bestLapMs = totMs,
							})
						end
					end
				end
				table.insert(collisionParticipants, { id = kartId, state = entry.state })
				if racePhase ~= prevPhase or chkChanged or #events > 0 then
					entry.forceSnapshot = true
				end
				if entry.state.race.raceFinished then
					finishedPlayerCount += 1
				end
			end

			if playerCount > 0 and finishedPlayerCount == playerCount and raceClock.delayFinishStartTick < 0 then
				if modeDirector.gp ~= nil and not modeDirector.raceRecorded then
					local order: { string }
					local times: { [string]: number } = {}
					if modeLastFinish ~= nil then
						order = modeLastFinish.order
						times = modeLastFinish.times
					else
						-- Normal race: final order = current ranks (finished karts first); unfinished karts get an
						-- extrapolated time just behind the last finisher (RaceManager::kartFinishedRace, race_manager.cpp:L1055).
						order = {}
						for sid in rankById do
							table.insert(order, sid)
						end
						table.sort(order, function(a, b)
							return (rankById[a] or 0) < (rankById[b] or 0)
						end)
						local lastTime = 0
						for _, entryP in entries do
							if entryP.state.race.finishTick >= 0 then
								lastTime = math.max(lastTime, RaceState.getRaceElapsedSec(entryP.state.race.finishTick))
							end
						end
						for i, sid in order do
							times[sid] = lastTime + i
						end
						for _, entryP in entries do
							local psid = tostring(entryP.player.UserId)
							if entryP.state.race.finishTick >= 0 then
								times[psid] = RaceState.getRaceElapsedSec(entryP.state.race.finishTick)
							end
						end
					end
					ModeDirector.recordRace(modeDirector, order, times)
					if modeDirector.gp ~= nil and GrandPrix.isFinished(modeDirector.gp) then
						for _, gpEntry in entries do
							AchievementService.onGpFinished(
								gpEntry.player.UserId,
								modeDirector.gp.cup.id,
								sessionConfig.difficulty
							)
							-- A cup's high score is the player's total time over all its races (grand_prix_data.cpp).
							local sid = tostring(gpEntry.player.UserId)
							for _, gpKart in modeDirector.gp.karts do
								if gpKart.id == sid then
									HighscoreStore.submit(gpEntry.player.UserId, {
										mode = "GRAND_PRIX",
										track = modeDirector.gp.cup.id,
										difficulty = sessionConfig.difficulty,
										karts = #modeDirector.gp.karts,
										laps = 0,
										reverse = false,
										time = gpKart.overallTime,
										kart = gpEntry.state.profile.kartId,
									})
								end
							end
						end
					end
					broadcastModeState(nil)
				end
				if activeRankedMatch ~= nil and not activeRankedMatch.evaluated then
					activeRankedMatch.evaluated = true
					for _, entryP in entries do
						local uid = getLobbyUserId(entryP.player)
						local rp = activeRankedMatch.participants[uid]
						if rp ~= nil then
							rp.finished = entryP.state.race.raceFinished
							rp.finishTimeSec = if entryP.state.race.finishTick >= 0
								then RaceState.getRaceElapsedSec(entryP.state.race.finishTick)
								else RaceState.getRaceElapsedSec(raceClock.raceTick)
						end
					end
					local participantsList: { RankingEngine.RaceParticipant } = {}
					for _, rp in pairs(activeRankedMatch.participants) do
						table.insert(participantsList, {
							userId = rp.userId,
							displayName = rp.displayName,
							isAI = false,
							isEliminated = rp.eliminated or not rp.finished,
							timeSec = rp.finishTimeSec,
						})
					end
					local eligible, reason, humans = RankingEngine.isMatchEligible({
						isOnline = activeRankedMatch.isOnline,
						isRanked = activeRankedMatch.isRanked,
						hasPassword = activeRankedMatch.hasPassword,
						raceType = activeRankedMatch.raceType,
						participants = participantsList,
					})
					if eligible then
						for _, rankedHuman in humans do
							if not rankedHuman.isEliminated then
								AchievementService.onRankedFinished(rankedHuman.userId)
							end
						end
						local isTT = (activeRankedMatch.raceType == "TIME_TRIAL")
						task.spawn(function()
							local res = RankingStore.commitRace(humans, isTT)
							local resultsByUid: { [number]: any } = {}
							local extraSummaries: { [number]: any } = {}
							for _, d in ipairs(res.deltas) do
								local summary = RankingStore.getCachedSummary(d.userId, d.displayName)
								LobbyState.setPlayerRanking(lobby, d.userId, summary.rank, d.newPoints)
								extraSummaries[d.userId] = summary
								resultsByUid[d.userId] = {
									userId = d.userId,
									displayName = d.displayName,
									oldPoints = d.oldPoints,
									newPoints = d.newPoints,
									delta = d.delta,
									rank = summary.rank,
									eliminated = d.eliminated,
								}
							end
							broadcastLobbyState(nil)
							RankingStore.broadcastProfiles(nil, extraSummaries)
							RankingStore.broadcastRaceResult({
								type = "RACE_RESULT",
								ranked = true,
								storageMode = res.storageMode,
								results = resultsByUid,
							})
						end)
					else
						RankingStore.broadcastRaceResult({
							type = "RACE_RESULT",
							ranked = false,
							reason = reason,
							reasonText = RankingEngine.reasonLabel(reason),
							results = {},
						})
					end
				end
				RaceState.enterDelayFinish(raceClock)
				for _, entry in entries do
					entry.state.race.phase = raceClock.phase
					entry.forceSnapshot = true
				end
			end

			-- After every kart has stepped: the chassis sweep inside step() does not see other karts.
			local contactOpts = { numKarts = #collisionParticipants, applyAttachments = true }
			if KartSolver.resolveKartKartCollisions(collisionParticipants, contactOpts) > 0 then
				-- Only players near another kart can have been in a contact.
				for _, other in entries do
					local p = other.state.pos
					for _, cp in collisionParticipants do
						local dx, dz = cp.state.pos.x - p.x, cp.state.pos.z - p.z
						if cp.state ~= other.state and dx * dx + dz * dz < CONTACT_RESEND_METERS ^ 2 then
							other.forceSnapshot = true
							break
						end
					end
				end
			end

			local ssParticipants: { KartSolver.SlipstreamParticipant } = table.create(#collisionParticipants)
			for _, cp in collisionParticipants do
				local isDummy = (cp.id == TestDummyKart.DUMMY_KART_ID)
				local diffPreset = KartTuning.difficulties[cp.state.profile.difficulty]
				local disableSS = isDummy and diffPreset ~= nil and diffPreset.aiDisableSlipstreamUsage
				table.insert(ssParticipants, {
					id = cp.id,
					state = cp.state,
					disableSlipstream = disableSS,
				})
			end
			if KartSolver.stepSlipstream(ssParticipants, fixedDt, stepper:getTick()) > 0 then
				for _, other in entries do
					other.forceSnapshot = true
				end
			end

			local sortedSwatterAttackers = table.clone(collisionParticipants)
			-- Effect types before the swatter pass, to credit squashed victims to the swinging human.
			local swatterPreEffects: { [any]: number } = {}
			for _, cpPre in sortedSwatterAttackers do
				swatterPreEffects[cpPre] = cpPre.state.itemEffect.effectType
			end
			table.sort(sortedSwatterAttackers, function(a, b)
				return a.id < b.id
			end)
			for _, attackerCp in sortedSwatterAttackers do
				local attackerState = attackerCp.state
				if attackerState.attachmentType == ItemTuning.ATTACHMENT_SWATTER then
					if
						KartSolver.checkSwatterHits(
							attackerState,
							sortedSwatterAttackers,
							itemWorld.elapsedTicks,
							itemWorld.isBattle or (sessionConfig.raceType == "SOCCER")
						) > 0
					then
						for _, victimCp in sortedSwatterAttackers do
							local effNow = victimCp.state.itemEffect.effectType
							if victimCp ~= attackerCp and effNow ~= swatterPreEffects[victimCp] and effNow ~= 0 then
								AchievementService.onKartHit(attackerCp.id, "swatter", tostring(victimCp.id))
							end
							swatterPreEffects[victimCp] = effNow
						end
						if arena.session ~= nil then
							local attackerSid = arena.sidOfState[attackerState]
							for vsid, vst in arena.stateBySid do
								local eff = vst.itemEffect.effectType
								if
									attackerSid ~= nil
									and vsid ~= attackerSid
									and eff ~= (arena.prevEffect[vsid] or 0)
									and arena.hitter[vsid] == nil
								then
									arena.hitter[vsid] = attackerSid
								end
							end
						end
						for _, other in entries do
							other.forceSnapshot = true
						end
					end
				end
			end

			if arena.session ~= nil then
				local sess = arena.session
				if modeDirector.running ~= arenaCtx.active then
					modeDirector.running = arenaCtx.active
					modeDirector.dirty = true
				end
				-- Hits: a new explosion / squash effect is a World::kartHit (flyable owner or swatter attacker
				-- if known, otherwise a self / unknown hit, free_for_all.cpp:L115-L121).
				for _, sid in sess.ids do
					local st = arena.stateBySid[sid]
					if st ~= nil then
						local eff = st.itemEffect.effectType
						local prev = arena.prevEffect[sid] or 0
						if
							eff ~= prev
							and (eff == ItemEffectState.EFFECT_EXPLOSION or eff == ItemEffectState.EFFECT_SQUASH)
						then
							applyArenaEvents(ArenaSession.kartHit(sess, sid, arena.hitter[sid], arenaCtx))
						end
						if eff == ItemEffectState.EFFECT_NONE or eff ~= prev then
							arena.hitter[sid] = nil
						end
						arena.prevEffect[sid] = eff
					end
				end
				applyArenaEvents(ArenaSession.step(sess, arenaCtx))
				if sess.dirty then
					modeDirector.dirty = true
				end
				if modeDirector.dirty then
					broadcastModeState(nil)
				end
				local ballTouchedThisTick = sess.ball ~= nil
					and BallSnapshotGate.shouldForce(
						arena.ballGate,
						sess.ball.lastKartContactTick == sess.ball.tick,
						sess.ball.tick
					)
				if ballTouchedThisTick then
					for _, entry in entries do
						entry.forceSnapshot = true
					end
				end
			end

			local _, postProxies = computeStandingsAndProxies()
			for _, proxy in postProxies do
				local pState = (proxy :: any)._state
				if pState ~= nil then
					KartSolver.refreshFlyableProxy(proxy, pState, proxy.rank)
				end
			end
			local preFlyCount = #flyableWorld.entries
			local preEffects: { [Player]: number } = {}
			for player, entry in entries do
				preEffects[player] = entry.state.itemEffect.effectType
			end
			Flyable.step(
				flyableWorld,
				postProxies,
				worldQuery,
				fixedDt,
				activeTrack.drivelineQuadCenters,
				itemWorld.elapsedTicks,
				-- the track's movables, plus the soccer ball / puck (which has already stepped this tick)
				TrackObjectWorld.flyableObjectsWith(
					trackObjectWorld,
					if arena.session ~= nil then ArenaSession.flyableObjects(arena.session, arenaSidOfKartId) else nil
				)
			)
			flyableWorld.cancelEffects = nil -- destruction VFX/SFX are presented by client prediction
			TrackObjectWorld.stepMovables(trackObjectWorld, worldQuery, fixedDt)
			if raceTick % 6 == 0 then
				local moved = TrackObjectWorld.captureSync(trackObjectWorld)
				if #moved > 0 then
					trackObjectsRemote:FireAllClients(moved)
				end
			end
			local flyChanged = (#flyableWorld.entries ~= preFlyCount)
			local ballHitByFlyable = arena.session ~= nil
				and arena.session.ball ~= nil
				and BallSnapshotGate.shouldForce(
					arena.ballGate,
					arena.session.ball.lastKartContactTick == arena.session.ball.tick,
					arena.session.ball.tick
				)
			for player, entry in entries do
				if flyChanged or ballHitByFlyable or entry.state.itemEffect.effectType ~= preEffects[player] then
					entry.forceSnapshot = true
				end
			end

			-- Online AFK check: take idle players' karts out of the match and return only them to the lobby room.
			if #afk.kicks > 0 then
				for _, player in afk.kicks do
					local entry = entries[player]
					if entry == nil then
						continue
					end
					local uid = getLobbyUserId(player)
					local sid = arena.sidOfState[entry.state] or tostring(uid)
					local ranked = activeRankedMatch
					if ranked ~= nil and not ranked.evaluated and ranked.participants[uid] ~= nil then
						ranked.participants[uid].eliminated = true
					end
					entries[player] = nil
					liveJoinHolds[player] = nil
					ach.prev[player] = nil
					afk.tracker.states[player] = nil
					afk.tracker.benched[uid] = true
					ModeDirector.removeRacer(modeDirector, sid)
					if arena.session ~= nil then
						applyArenaEvents(ArenaSession.removeKart(arena.session, sid))
						arena.stateBySid[sid] = nil
						arena.sidOfState[entry.state] = nil
						arena.prevEffect[sid] = nil
						arena.hitter[sid] = nil
					end
					LobbyState.benchPlayer(lobby, uid)
					print(
						string.format(
							"[OpenKart][AFK] %d returned to the lobby after %ds idle",
							uid,
							AfkPolicy.KICK_SEC
						)
					)
					afk.remote:FireClient(player, { state = "REMOVED" })
					broadcastSessionState(player)
				end
				table.clear(afk.kicks)
				if next(entries) == nil then
					handleReturnToLobby() -- no human kart is left to finish the match
				else
					broadcastModeState(nil)
					broadcastLobbyState(nil)
				end
			end

			if inLobbySession and sessionPhase == "RACING" then
				local pTotal = 0
				local pFinished = 0
				for _, entry in entries do
					pTotal += 1
					if entry.state.race.raceFinished then
						pFinished += 1
					end
				end
				if pTotal > 0 and pFinished == pTotal then
					if lobbyFinishReturnAt == nil then
						lobbyFinishReturnAt = os.clock() + 6.0
					elseif os.clock() >= lobbyFinishReturnAt then
						handleReturnToLobby()
					end
				end
			end
		end)
		debug.profileend()

		-- Re-broadcast SessionState to spectators whenever live-join availability changes (e.g. SET -> GO,
		-- a racer leaving to open a slot, or the match finishing) so the Join Match button appears immediately.
		if inLobbySession and sessionPhase == "RACING" and spectators.count > 0 then
			local ljDecision = liveJoinDecision()
			local ljSig = (if ljDecision.allowed then "1" else "0") .. ":" .. tostring(ljDecision.reason or "")
			if ljSig ~= mp.lastLiveJoinSig then
				mp.lastLiveJoinSig = ljSig
				for _, spec in SpectatorRoster.list(spectators) do
					local specPlayer: Player? = spectatorPlayers[spec.userId]
					if specPlayer ~= nil and specPlayer.Parent ~= nil and not spectatorLoading[spec.userId] then
						broadcastSessionState(specPlayer)
					end
				end
			end
		end

		if modeDirector.ftl ~= nil or modeDirector.arena ~= nil then
			modeBroadcastAccum += dt
			local tiresOut = false
			if modeDirector.arena ~= nil then
				for _, tire in modeDirector.arena.tires do
					tiresOut = tiresOut or tire.active
				end
			end
			if modeBroadcastAccum >= (if tiresOut then 0.1 else 0.5) then
				broadcastModeState(nil)
			end
		end

		local now = os.clock()
		local currentTick = stepper:getTick()
		snapshotAccum += dt
		local periodicDue = snapshotAccum >= SNAPSHOT_INTERVAL_SEC
		if periodicDue then
			snapshotAccum %= SNAPSHOT_INTERVAL_SEC
		end

		local latestRanks, _ = computeStandingsAndProxies()
		local function getRemoteSlipstreamTimes(s: KartSolver.KartState): (number, number)
			local ssTime = if s.slipstream.inZone then math.max(0.0, s.slipstream.slipstreamTime) else 0.0
			local ssInc = s.maxSpeedState.increases["SLIPSTREAM"]
			local fadeRatio = if ssInc.active and ssInc.maxAddSpeed > 0
				then (ssInc.currentSpeedup / ssInc.maxAddSpeed)
				else 0.0
			local ssBonus = math.max(s.slipstream.bonusTime, fadeRatio)
			return ssTime, ssBonus
		end
		local function resolveVariantIdx(sid: string, defaultIdx: number, playerObj: Player?): number
			local ov = Workspace:GetAttribute("OpenKartVariantOverride_" .. sid)
			if type(ov) == "number" then
				return math.clamp(math.floor(ov), 1, 6)
			end
			if playerObj ~= nil then
				return SkinVariantPalette.nameToIndex(SettingsStore.getCachedVariantName(playerObj))
			end
			return defaultIdx
		end
		local dummySSTime, dummySSBonus = getRemoteSlipstreamTimes(dummyState)
		local dummyTel = KartSolver.getTelemetry(dummyState)
		local dummyRemoteState: GreyboxProtocol.RemoteKartState = {
			id = TestDummyKart.DUMMY_STRING_ID,
			kartId = dummyState.profile.kartId,
			pos = { dummyState.pos.x, dummyState.pos.y, dummyState.pos.z },
			rot = { dummyState.rot.w, dummyState.rot.x, dummyState.rot.y, dummyState.rot.z },
			linVel = { dummyState.linVel.x, dummyState.linVel.y, dummyState.linVel.z },
			speed = dummyState.speed,
			steer = dummyState.steer,
			attachmentType = dummyTel.attachmentType,
			attachmentTicksLeft = dummyTel.attachmentTicksLeft,
			swatterPhase = dummyTel.swatterPhase,
			swatterAnimTicks = dummyTel.swatterAnimTicks,
			swatterBombMode = dummyTel.swatterBombMode,
			swatterHasTarget = dummyTel.swatterTargetId ~= 0,
			bubblegumStuck = dummyTel.bubblegumTicks > 0,
			bubblegumNolok = dummyTel.bubblegumNolok,
			swatterTargetYawRad = dummyTel.swatterTargetYawRad,
			plungerFaceTicks = dummyTel.plungerFaceTicks,
			timedImpulseTicks = dummyState.timedImpulseTicks,
			heldAccel = heldAccelOf(dummyState),
			heldBrake = heldBrakeOf(dummyState),
			isSquashed = dummyTel.isSquashed,
			isExploding = (dummyTel.effectType == ItemEffectState.EFFECT_EXPLOSION),
			isCannon = (dummyTel.effectType == ItemEffectState.EFFECT_CANNON),
			explosionTicks = if dummyTel.effectType == ItemEffectState.EFFECT_EXPLOSION
				then dummyTel.effectTicksRemaining
				else 0,
			invulnerableTicks = dummyTel.invulnerableTicks,
			skidState = dummyTel.skidState,
			skidTier = dummyTel.skidTier,
			nitroActive = dummyTel.nitroActive,
			rank = latestRanks[TestDummyKart.DUMMY_STRING_ID] or 1,
			lap = dummyState.race.lap,
			nextCheckpoint = dummyState.race.nextCheckpoint,
			raceFinished = dummyState.race.raceFinished,
			finishTick = dummyState.race.finishTick,
			bestLapTicks = dummyState.race.bestLapTicks,
			lapStartTick = dummyState.race.lapStartTick,
			rescueTicks = dummyState.rescueTicks,
			heldPowerup = dummyState.heldPowerup,
			heldPowerupCount = dummyState.heldPowerupCount,
			trackNodeIdx = dummyAI.trackNodeIdx,
			slipstreamTime = dummySSTime,
			slipstreamBonusTime = dummySSBonus,
			skinVariantIdx = resolveVariantIdx(TestDummyKart.DUMMY_STRING_ID, 5, nil),
		}

		local function buildExtraRecord(extraIdx: number, extra: ExtraAI): GreyboxProtocol.RemoteKartState
			local eTel = KartSolver.getTelemetry(extra.state)
			local eSSTime, eSSBonus = getRemoteSlipstreamTimes(extra.state)
			local defaultBotVar = ((extraIdx + 2) % 6) + 1
			return {
				id = extra.sid,
				kartId = extra.state.profile.kartId,
				pos = { extra.state.pos.x, extra.state.pos.y, extra.state.pos.z },
				rot = { extra.state.rot.w, extra.state.rot.x, extra.state.rot.y, extra.state.rot.z },
				linVel = { extra.state.linVel.x, extra.state.linVel.y, extra.state.linVel.z },
				speed = extra.state.speed,
				steer = extra.state.steer,
				attachmentType = eTel.attachmentType,
				attachmentTicksLeft = eTel.attachmentTicksLeft,
				swatterPhase = eTel.swatterPhase,
				swatterAnimTicks = eTel.swatterAnimTicks,
				swatterBombMode = eTel.swatterBombMode,
				swatterHasTarget = eTel.swatterTargetId ~= 0,
				bubblegumStuck = eTel.bubblegumTicks > 0,
				bubblegumNolok = eTel.bubblegumNolok,
				swatterTargetYawRad = eTel.swatterTargetYawRad,
				plungerFaceTicks = eTel.plungerFaceTicks,
				timedImpulseTicks = extra.state.timedImpulseTicks,
				heldAccel = heldAccelOf(extra.state),
				heldBrake = heldBrakeOf(extra.state),
				isSquashed = eTel.isSquashed,
				isExploding = (eTel.effectType == ItemEffectState.EFFECT_EXPLOSION),
				isCannon = (eTel.effectType == ItemEffectState.EFFECT_CANNON),
				explosionTicks = if eTel.effectType == ItemEffectState.EFFECT_EXPLOSION
					then eTel.effectTicksRemaining
					else 0,
				invulnerableTicks = eTel.invulnerableTicks,
				skidState = eTel.skidState,
				skidTier = eTel.skidTier,
				nitroActive = eTel.nitroActive,
				rank = latestRanks[extra.sid] or 1,
				lap = extra.state.race.lap,
				nextCheckpoint = extra.state.race.nextCheckpoint,
				raceFinished = extra.state.race.raceFinished,
				finishTick = extra.state.race.finishTick,
				bestLapTicks = extra.state.race.bestLapTicks,
				lapStartTick = extra.state.race.lapStartTick,
				rescueTicks = extra.state.rescueTicks,
				heldPowerup = extra.state.heldPowerup,
				heldPowerupCount = extra.state.heldPowerupCount,
				trackNodeIdx = extra.ai.trackNodeIdx,
				slipstreamTime = eSSTime,
				slipstreamBonusTime = eSSBonus,
				skinVariantIdx = resolveVariantIdx(extra.sid, defaultBotVar, nil),
			}
		end
		local function buildEntryRecord(other: PlayerKartEntry): GreyboxProtocol.RemoteKartState
			local sid = tostring(if other.player.UserId ~= 0 then other.player.UserId else 1)
			local oTel = KartSolver.getTelemetry(other.state)
			local oSSTime, oSSBonus = getRemoteSlipstreamTimes(other.state)
			return {
				id = sid,
				kartId = other.state.profile.kartId,
				pos = { other.state.pos.x, other.state.pos.y, other.state.pos.z },
				rot = { other.state.rot.w, other.state.rot.x, other.state.rot.y, other.state.rot.z },
				linVel = { other.state.linVel.x, other.state.linVel.y, other.state.linVel.z },
				speed = other.state.speed,
				steer = other.state.steer,
				attachmentType = oTel.attachmentType,
				attachmentTicksLeft = oTel.attachmentTicksLeft,
				swatterPhase = oTel.swatterPhase,
				swatterAnimTicks = oTel.swatterAnimTicks,
				swatterBombMode = oTel.swatterBombMode,
				swatterHasTarget = oTel.swatterTargetId ~= 0,
				bubblegumStuck = oTel.bubblegumTicks > 0,
				bubblegumNolok = oTel.bubblegumNolok,
				swatterTargetYawRad = oTel.swatterTargetYawRad,
				plungerFaceTicks = oTel.plungerFaceTicks,
				timedImpulseTicks = other.state.timedImpulseTicks,
				heldAccel = heldAccelOf(other.state),
				heldBrake = heldBrakeOf(other.state),
				isSquashed = oTel.isSquashed,
				isExploding = (oTel.effectType == ItemEffectState.EFFECT_EXPLOSION),
				isCannon = (oTel.effectType == ItemEffectState.EFFECT_CANNON),
				explosionTicks = if oTel.effectType == ItemEffectState.EFFECT_EXPLOSION
					then oTel.effectTicksRemaining
					else 0,
				invulnerableTicks = oTel.invulnerableTicks,
				skidState = oTel.skidState,
				skidTier = oTel.skidTier,
				nitroActive = oTel.nitroActive,
				rank = latestRanks[sid] or 1,
				lap = other.state.race.lap,
				nextCheckpoint = other.state.race.nextCheckpoint,
				raceFinished = other.state.race.raceFinished,
				finishTick = other.state.race.finishTick,
				bestLapTicks = other.state.race.bestLapTicks,
				lapStartTick = other.state.race.lapStartTick,
				rescueTicks = other.state.rescueTicks,
				heldPowerup = other.state.heldPowerup,
				heldPowerupCount = other.state.heldPowerupCount,
				trackNodeIdx = other.progress.trackNodeIdx,
				slipstreamTime = oSSTime,
				slipstreamBonusTime = oSSBonus,
				skinVariantIdx = resolveVariantIdx(sid, 1, other.player),
			}
		end

		for _, entry in entries do
			local curr = entry.state
			local currTel = KartSolver.getTelemetry(curr)
			if
				(
					curr.maxCompressionRatio >= 1.0
					or curr.chassisSweepHitCount > entry.lastLoggedSweepCount
					or currTel.slipstreamInZone
					or currTel.slipstreamActive
				) and (now - entry.lastDiagLogSec) > 0.25
			then
				entry.lastDiagLogSec = now
				entry.lastLoggedSweepCount = curr.chassisSweepHitCount
				local n1 = curr.wheels[1].contactNormalWS
				print(
					string.format(
						"[OpenKart Diag] v=%.2fm/s y=%.3fm comp=%.2f sweeps=%d depen=%d mat=%s n1=(%.2f,%.2f,%.2f) ssInZone=%s chargeTicks=%d ready=%s act=%s max=%.2f",
						curr.speed,
						curr.pos.y,
						curr.maxCompressionRatio,
						curr.chassisSweepHitCount,
						curr.depenetrationCount,
						curr.activeMaterialName,
						n1.x,
						n1.y,
						n1.z,
						tostring(currTel.slipstreamInZone),
						currTel.slipstreamChargeTicks,
						tostring(currTel.slipstreamReady),
						tostring(currTel.slipstreamActive),
						currTel.currentMaxSpeed
					)
				)
			end

			if periodicDue or entry.forceSnapshot then
				local periodic = periodicDue
				entry.forceSnapshot = false
				local remotesForPlayer: { GreyboxProtocol.RemoteKartState } = {}
				if dummyEnabled then
					table.insert(remotesForPlayer, dummyRemoteState)
				end
				for extraIdx, extra in extraAIs do
					table.insert(remotesForPlayer, buildExtraRecord(extraIdx, extra))
				end
				if localP2State ~= nil and localP2AI ~= nil then
					local p2Tel = KartSolver.getTelemetry(localP2State)
					local p2SSTime, p2SSBonus = getRemoteSlipstreamTimes(localP2State)
					table.insert(remotesForPlayer, {
						id = LOCAL_P2_STRING_ID,
						kartId = localP2State.profile.kartId,
						pos = { localP2State.pos.x, localP2State.pos.y, localP2State.pos.z },
						rot = { localP2State.rot.w, localP2State.rot.x, localP2State.rot.y, localP2State.rot.z },
						linVel = { localP2State.linVel.x, localP2State.linVel.y, localP2State.linVel.z },
						speed = localP2State.speed,
						steer = localP2State.steer,
						attachmentType = p2Tel.attachmentType,
						attachmentTicksLeft = p2Tel.attachmentTicksLeft,
						swatterPhase = p2Tel.swatterPhase,
						swatterAnimTicks = p2Tel.swatterAnimTicks,
						swatterBombMode = p2Tel.swatterBombMode,
						swatterHasTarget = p2Tel.swatterTargetId ~= 0,
						bubblegumStuck = p2Tel.bubblegumTicks > 0,
						bubblegumNolok = p2Tel.bubblegumNolok,
						swatterTargetYawRad = p2Tel.swatterTargetYawRad,
						plungerFaceTicks = p2Tel.plungerFaceTicks,
						timedImpulseTicks = localP2State.timedImpulseTicks,
						heldAccel = heldAccelOf(localP2State),
						heldBrake = heldBrakeOf(localP2State),
						isSquashed = p2Tel.isSquashed,
						isExploding = (p2Tel.effectType == ItemEffectState.EFFECT_EXPLOSION),
						isCannon = (p2Tel.effectType == ItemEffectState.EFFECT_CANNON),
						explosionTicks = if p2Tel.effectType == ItemEffectState.EFFECT_EXPLOSION
							then p2Tel.effectTicksRemaining
							else 0,
						invulnerableTicks = p2Tel.invulnerableTicks,
						skidState = p2Tel.skidState,
						skidTier = p2Tel.skidTier,
						nitroActive = p2Tel.nitroActive,
						rank = latestRanks[LOCAL_P2_STRING_ID] or 2,
						lap = localP2State.race.lap,
						nextCheckpoint = localP2State.race.nextCheckpoint,
						raceFinished = localP2State.race.raceFinished,
						finishTick = localP2State.race.finishTick,
						bestLapTicks = localP2State.race.bestLapTicks,
						lapStartTick = localP2State.race.lapStartTick,
						rescueTicks = localP2State.rescueTicks,
						heldPowerup = localP2State.heldPowerup,
						heldPowerupCount = localP2State.heldPowerupCount,
						trackNodeIdx = localP2AI.trackNodeIdx,
						slipstreamTime = p2SSTime,
						slipstreamBonusTime = p2SSBonus,
						skinVariantIdx = resolveVariantIdx(LOCAL_P2_STRING_ID, 3, nil),
					})
				end
				for _, other in entries do
					if other ~= entry then
						table.insert(remotesForPlayer, buildEntryRecord(other))
					end
				end
				entry.state.fastestLapTicks = fastestLapTicks
				entry.state.fastestLapKartId = fastestLapKartId
				entry.state.fastestLapHolderName = fastestLapHolderName
				local ballNet = if arena.session ~= nil then ArenaSession.ballNet(arena.session) else nil
				-- Distant karts are sent less often; the receiver's own state and the ball are not.
				local eyes: { SnapshotThrottle.Point } = { entry.state.pos }
				if localP2State ~= nil and entry.player == localP2Owner then
					table.insert(eyes, localP2State.pos)
				end
				remotesForPlayer =
					SnapshotThrottle.select(entry.throttle, remotesForPlayer, eyes, periodic, now, entry.resetSeq)
				fireSnapshotPacket(
					telemetryRemote,
					entry,
					currentTick,
					now,
					itemWorld,
					flyableWorld,
					remotesForPlayer,
					ballNet
				)
			end
		end

		-- Spectators: every kart, the ball, items and projectiles, thinned by distance from the kart they watch.
		if spectators.count > 0 and sessionPhase == "RACING" then
			local specBallNet = if arena.session ~= nil then ArenaSession.ballNet(arena.session) else nil
			local allRemotes: { GreyboxProtocol.RemoteKartState } = {}
			local builtRemotes = false
			for _, spec in SpectatorRoster.list(spectators) do
				local specPlayer: Player? = spectatorPlayers[spec.userId]
				if
					specPlayer == nil
					or specPlayer.Parent == nil
					or spectatorLoading[spec.userId]
					or not (periodicDue or spectatorForce[spec.userId])
				then
					continue
				end
				spectatorForce[spec.userId] = nil
				if not builtRemotes then
					builtRemotes = true
					if dummyEnabled then
						table.insert(allRemotes, dummyRemoteState)
					end
					for extraIdx, extra in extraAIs do
						table.insert(allRemotes, buildExtraRecord(extraIdx, extra))
					end
					for _, other in entries do
						table.insert(allRemotes, buildEntryRecord(other))
					end
				end
				-- The eye is the watched kart (the first kart until one is chosen): without one every kart would
				-- fall into the far tier.
				local eye: SnapshotThrottle.Point? = nil
				for _, rk in allRemotes do
					if rk.id == spec.targetSid then
						eye = { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] }
						break
					end
				end
				if eye == nil and allRemotes[1] ~= nil then
					local first = allRemotes[1]
					eye = { x = first.pos[1], y = first.pos[2], z = first.pos[3] }
				end
				local thinned = SnapshotThrottle.select(
					spectatorThrottles[spec.userId],
					allRemotes,
					if eye ~= nil then { eye } else {},
					periodicDue,
					now,
					raceLoadSeq
				)
				fireSpectatorPacket(
					telemetryRemote,
					specPlayer,
					currentTick,
					itemWorld,
					flyableWorld,
					thinned,
					specBallNet,
					raceClock.raceTick,
					raceClock.phase
				)
			end
		end
	end)
end

return table.freeze(GreyboxKartServer)
