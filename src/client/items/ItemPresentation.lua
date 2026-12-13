--!strict
-- src/client/items/ItemPresentation.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/item.cpp:L458-L508, src/items/item.hpp:L415 (STK 1.5)
-- Visual renderer for arena pickups & dropped hazards.
-- Strictly requires hydrated MeshPart templates from ReplicatedStorage.Assets.Items
-- (zero primitive Part fallbacks) and asserts live MeshId + 2 mm bounds against ItemBoundsData.
-- Bubblegum visual roles:
--   - Held powerup: HUD icon bubblegum-icon.png (bound in GameHud.client.lua)
--   - Dropped road hazard: bubblegum.rbxmx (gum mesh below)
--   - Forward-fired shield bubble: bubblegum_shield.rbxmx (in Assets.Items; Attachment runtime flagged in port-map.md)

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ItemVisuals = require("./ItemVisuals")
local ItemWorld = require(Shared.items.ItemWorld)
local PickupHologramMath = require(Shared.items.PickupHologramMath)
local TrackRegistry = require(Shared.track.TrackRegistry)
local Units = require(Shared.Units)

export type VisualSubpart = ItemVisuals.VisualSubpart

export type ItemVisualInstance = {
	id: number,
	modelId: string,
	container: Model,
	subparts: { VisualSubpart },
	wasAvailable: boolean,
	respawnAnimStartSec: number?,
	hologram: Hologram?, -- only while the item is away
	ticksAway: number, -- ticksTillReturn at the previous sync, to see the timer run out
	lastBurstSec: number?,
}

export type Burst = {
	startSec: number,
	center: Vector3,
	dots: { Part },
}

export type Hologram = {
	part: Part,
	image: ImageLabel,
	ground: CFrame, -- on the road under the item, up = road normal
}

export type ItemPresentationController = {
	folder: Folder,
	instances: { [number]: ItemVisualInstance },
	glowBudget: number, -- nearest items that get an outline ("Glow (outlines)"); 0 = off
	nextGlowUpdateSec: number,
	bursts: { Burst }, -- respawn pop-outs still playing
}

-- Item outline colours, data/items.xml:L3-L11 (applied by item.cpp:L410)
local GLOW_COLORS: { [string]: Color3 } = {
	["item"] = Color3.fromRGB(31, 202, 253),
	["banana"] = Color3.fromRGB(197, 152, 37),
	["big-nitro"] = Color3.fromRGB(0, 70, 158),
	["small-nitro"] = Color3.fromRGB(0, 70, 158),
	["bubblegum"] = Color3.fromRGB(246, 150, 209),
}
local GLOW_NAME = "OpenKartItemGlow"
local GLOW_UPDATE_SEC = 0.2

local TYPE_TO_MODEL_ID: { [ItemWorld.ItemType]: string } = {
	["small-nitro"] = "nitrotank-small",
	["big-nitro"] = "nitrotank-big",
	["item"] = "gift-box",
	["banana"] = "banana",
	["bubblegum"] = "bubblegum",
}

local HOLOGRAM_LIFT_STUDS = 0.15 -- clear of the road surface
local GROUND_SEARCH_STUDS = 12

local ItemPresentation = {}

-- The road under an item: a short ray against the active track's collision surfaces, else the item's own height.
local function groundFrame(originPos: Vector3, tiltCf: CFrame): CFrame
	local track = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	local surfaces = if track ~= nil then track:FindFirstChild("Surfaces") else nil
	if surfaces ~= nil then
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Include
		params.FilterDescendantsInstances = { surfaces }
		local hit = Workspace:Raycast(originPos + Vector3.yAxis * 2, -Vector3.yAxis * GROUND_SEARCH_STUDS, params)
		if hit ~= nil and hit.Normal.Y > 0.3 then
			local axis = Vector3.new(0, 1, 0):Cross(hit.Normal)
			local tilt = if axis.Magnitude > 1e-4
				then CFrame.fromAxisAngle(axis.Unit, math.acos(math.clamp(hit.Normal.Y, -1, 1)))
				else CFrame.identity
			return CFrame.new(hit.Position + hit.Normal * HOLOGRAM_LIFT_STUDS) * tilt
		end
	end
	return CFrame.new(originPos + Vector3.yAxis * HOLOGRAM_LIFT_STUDS) * tiltCf
end

local function createHologram(kind: PickupHologramMath.Kind, ground: CFrame, folder: Folder): Hologram
	local part = Instance.new("Part")
	part.Name = "RespawnMarker"
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.CFrame = ground
	local gui = Instance.new("SurfaceGui")
	gui.Face = Enum.NormalId.Front -- the face a CFrame's LookVector points out of
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(256, 256)
	gui.LightInfluence = 0
	gui.Brightness = 2
	gui.Parent = part
	local image = Instance.new("ImageLabel")
	image.BackgroundTransparency = 1
	image.Size = UDim2.fromScale(1, 1)
	image.Image = PickupHologramMath.IMAGES[kind]
	image.ImageColor3 = GLOW_COLORS[kind]
	image.Parent = gui
	part.Parent = folder
	return { part = part, image = image, ground = ground }
end

local function removeHologram(vis: ItemVisualInstance)
	local holo = vis.hologram
	if holo ~= nil then
		holo.part:Destroy()
		vis.hologram = nil
	end
end

-- STK shows the icon of a collected box, banana or nitro until it returns (item.cpp:L542-L557).
local function updateHologram(
	vis: ItemVisualInstance,
	entry: ItemWorld.ItemEntry,
	isBattle: boolean,
	originPos: Vector3,
	tiltCf: CFrame,
	nowSec: number,
	folder: Folder
)
	local kind = PickupHologramMath.kindFor(entry.itemType)
	local pose = if kind ~= nil
		then PickupHologramMath.pose(entry.ticksTillReturn, ItemWorld.returnTicks(entry.itemType, isBattle), nowSec)
		else nil
	if kind == nil or pose == nil then
		removeHologram(vis)
		return
	end
	local holo = vis.hologram or createHologram(kind :: PickupHologramMath.Kind, groundFrame(originPos, tiltCf), folder)
	vis.hologram = holo
	local studs = Units.metersToStuds(pose.diameterM)
	-- Upright on the road (perpendicular to its surface), turned about the road normal towards the camera.
	local up = holo.ground.UpVector
	local center = holo.ground.Position + up * (studs * 0.5)
	local camera = Workspace.CurrentCamera
	local viewPos = if camera then camera.CFrame.Position else center + Vector3.zAxis
	local look = Vector3.new(
		PickupHologramMath.facing(viewPos.X, viewPos.Y, viewPos.Z, center.X, center.Y, center.Z, up.X, up.Y, up.Z)
	)
	holo.part.Size = Vector3.new(studs, studs, 0.05)
	holo.part.CFrame = CFrame.lookAt(center, center + look, up)
	holo.image.ImageTransparency = pose.transparency
end

local function spawnBurst(ctrl: ItemPresentationController, center: Vector3, nowSec: number)
	local dots: { Part } = {}
	for _ = 1, PickupHologramMath.BURST_DOTS do
		local dot = Instance.new("Part")
		dot.Name = "RespawnDot"
		dot.Shape = Enum.PartType.Ball
		dot.Material = Enum.Material.Neon
		dot.Color = Color3.new(1, 1, 1)
		dot.Anchored = true
		dot.CanCollide = false
		dot.CanQuery = false
		dot.CanTouch = false
		dot.CastShadow = false
		dot.Size = Vector3.one * Units.metersToStuds(PickupHologramMath.BURST_DOT_M)
		dot.CFrame = CFrame.new(center)
		dot.Parent = ctrl.folder
		table.insert(dots, dot)
	end
	table.insert(ctrl.bursts, { startSec = nowSec, center = center, dots = dots })
end

local BURST_DIRECTIONS = PickupHologramMath.burstDirections()

local function updateBursts(ctrl: ItemPresentationController, nowSec: number)
	for index = #ctrl.bursts, 1, -1 do
		local burst = ctrl.bursts[index]
		local pose = PickupHologramMath.burst(nowSec - burst.startSec)
		if pose == nil then
			for _, dot in burst.dots do
				dot:Destroy()
			end
			table.remove(ctrl.bursts, index)
			continue
		end
		local radius = Units.metersToStuds(pose.radiusM)
		local size = Vector3.one * Units.metersToStuds(pose.dotDiameterM)
		for i, dot in burst.dots do
			local dir = BURST_DIRECTIONS[i]
			dot.Size = size
			dot.CFrame = CFrame.new(burst.center + Vector3.new(dir[1], dir[2], dir[3]) * radius)
			dot.Transparency = pose.transparency
		end
	end
end

local function instantiateVisual(entry: ItemWorld.ItemEntry, folder: Folder): ItemVisualInstance?
	local modelId = TYPE_TO_MODEL_ID[entry.itemType]
	if modelId == nil then
		error(string.format("[OpenKart] Unmapped ItemType '%s' for MeshPart lookup", tostring(entry.itemType)))
	end
	local initiallyAvailable = entry.ticksTillReturn <= 0
	local created = ItemVisuals.create(modelId, "pickup")
	if created == nil then
		return nil
	end

	local cloned = created.model
	cloned.Name = string.format("Item_%d_%s", entry.id, modelId)
	local subparts = created.subparts

	cloned.Parent = folder
	return {
		id = entry.id,
		modelId = modelId,
		container = cloned,
		subparts = subparts,
		wasAvailable = initiallyAvailable,
		respawnAnimStartSec = nil,
		hologram = nil,
		ticksAway = entry.ticksTillReturn,
		lastBurstSec = nil,
	}
end

function ItemPresentation.create(): ItemPresentationController
	local existing = Workspace:FindFirstChild("LocalArenaItems")
	if existing then
		existing:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "LocalArenaItems"
	folder.Parent = Workspace
	return {
		folder = folder,
		instances = {},
		glowBudget = 0,
		nextGlowUpdateSec = 0,
		bursts = {},
	}
end

function ItemPresentation.setGlowBudget(ctrl: ItemPresentationController, budget: number)
	ctrl.glowBudget = math.max(0, budget)
	ctrl.nextGlowUpdateSec = 0
end

-- Outlines the nearest available items, up to the budget
local function updateGlow(ctrl: ItemPresentationController, itemWorld: ItemWorld.ItemWorldState)
	local camera = Workspace.CurrentCamera
	local viewPos = if camera then camera.CFrame.Position else Vector3.zero
	local candidates: { { vis: ItemVisualInstance, itemType: ItemWorld.ItemType, dist: number } } = {}
	for _, entry in itemWorld.items do
		local vis = ctrl.instances[entry.id]
		local first = if vis then vis.subparts[1] else nil
		if vis and first and entry.ticksTillReturn <= 0 then
			table.insert(candidates, {
				vis = vis,
				itemType = entry.itemType,
				-- subparts are posed individually, so the model pivot is stale
				dist = (first.part.Position - viewPos).Magnitude,
			})
		end
	end
	table.sort(candidates, function(a, b)
		return a.dist < b.dist
	end)
	local lit: { [Instance]: boolean } = {}
	for index, candidate in candidates do
		if index > ctrl.glowBudget then
			break
		end
		local container = candidate.vis.container
		local highlight = container:FindFirstChild(GLOW_NAME) :: Highlight?
		if highlight == nil then
			local created = Instance.new("Highlight")
			created.Name = GLOW_NAME
			created.DepthMode = Enum.HighlightDepthMode.Occluded
			created.FillTransparency = 1
			created.OutlineTransparency = 0
			created.OutlineColor = GLOW_COLORS[candidate.itemType] or Color3.new(1, 1, 1)
			created.Adornee = container
			created.Parent = container
			highlight = created
		end
		(highlight :: Highlight).Enabled = true
		lit[container] = true
	end
	for _, vis in ctrl.instances do
		local highlight = vis.container:FindFirstChild(GLOW_NAME) :: Highlight?
		if highlight and not lit[vis.container] then
			highlight:Destroy()
		end
	end
end

function ItemPresentation.clear(ctrl: ItemPresentationController): ()
	for id, vis in ctrl.instances do
		vis.container:Destroy()
		ctrl.instances[id] = nil
	end
	table.clear(ctrl.instances)
	table.clear(ctrl.bursts)
	for _, child in ctrl.folder:GetChildren() do
		child:Destroy()
	end
end

function ItemPresentation.sync(ctrl: ItemPresentationController, itemWorld: ItemWorld.ItemWorldState, nowSec: number)
	debug.profilebegin("OpenKart_ItemSync")
	local seen: { [number]: boolean } = {}
	for _, entry in itemWorld.items do
		if entry.itemType == "item" and not itemWorld.haveBonusBoxes then
			continue
		end
		seen[entry.id] = true
		local expectedModelId = TYPE_TO_MODEL_ID[entry.itemType]
		local vis: ItemVisualInstance? = ctrl.instances[entry.id]
		if vis ~= nil and vis.modelId ~= expectedModelId then
			removeHologram(vis)
			vis.container:Destroy()
			ctrl.instances[entry.id] = nil
			vis = nil
		end
		if vis == nil then
			local created = instantiateVisual(entry, ctrl.folder)
			if created == nil then
				continue
			end
			ctrl.instances[entry.id] = created
			vis = created
		end
		local activeVis = vis :: ItemVisualInstance
		local originPos = Vector3.new(
			Units.metersToStuds(entry.pos.x),
			Units.metersToStuds(entry.pos.y),
			Units.metersToStuds(-entry.pos.z)
		)

		-- STK ItemState::rotating() = (type != ITEM_BUBBLEGUM) at 120/40 = 3.0 rad/s (item.hpp:L415, item.cpp:L492-L504)
		local spinAngle = if entry.itemType ~= "bubblegum" then ((nowSec * 3.0) % (2.0 * math.pi)) else 0.0
		local spinRot = if spinAngle ~= 0.0 then CFrame.Angles(0, spinAngle, 0) else CFrame.identity
		-- Dropped items lie flush on banked road: rotate world +Y onto the terrain normal (item_manager.cpp:L305-L322
		-- passes the hit normal to the Item ctor); STK z maps to Roblox -z.
		local en = entry.normal
		local tiltCf = CFrame.identity
		if en ~= nil then
			local up = Vector3.new(en.x, en.y, -en.z)
			local axis = Vector3.new(0, 1, 0):Cross(up)
			if axis.Magnitude > 1e-4 then
				tiltCf = CFrame.fromAxisAngle(axis.Unit, math.acos(math.clamp(up.Y, -1, 1)))
			end
		end
		local originCf = CFrame.new(originPos) * tiltCf * spinRot

		-- STK Item::updateGraphics 1.0 s elastic squash-and-stretch appear animation (item.cpp:L464-L485)
		local isAvailable = entry.ticksTillReturn <= 0
		if isAvailable and not activeVis.wasAvailable then
			activeVis.respawnAnimStartSec = nowSec
		elseif not isAvailable then
			activeVis.respawnAnimStartSec = nil
		end
		activeVis.wasAvailable = isAvailable
		-- White dots pop out of the item's centre as its timer runs out (every item that leaves a marker)
		if
			PickupHologramMath.kindFor(entry.itemType) ~= nil
			and PickupHologramMath.finishedRespawn(activeVis.ticksAway, entry.ticksTillReturn)
			and nowSec - (activeVis.lastBurstSec or -math.huge) > 1.0 -- a reconcile can replay the last ticks
		then
			local center = Vector3.zero
			for _, sp in activeVis.subparts do
				center += sp.localPos / #activeVis.subparts
			end
			activeVis.lastBurstSec = nowSec
			spawnBurst(ctrl, (CFrame.new(originPos) * tiltCf):PointToWorldSpace(center), nowSec)
		end
		activeVis.ticksAway = entry.ticksTillReturn
		updateHologram(activeVis, entry, itemWorld.isBattle, originPos, tiltCf, nowSec, ctrl.folder)

		local factorH = 1.0
		local factorV = 1.0
		if isAvailable and activeVis.respawnAnimStartSec ~= nil then
			local p = math.max(0.0, nowSec - activeVis.respawnAnimStartSec)
			if p < 1.0 then
				local f = 1.0 - p
				factorV = math.max(0.05, math.sin(-13.0 * (math.pi * 0.5) * (p + 1.0)) * (2.0 ^ (-10.0 * p)) + 1.0)
				factorH = math.max(0.05, 1.0 - (f ^ 5 - f ^ 3 * math.sin(f * math.pi)))
			else
				activeVis.respawnAnimStartSec = nil
			end
		end

		local transparency = if not isAvailable then 1.0 elseif entry.deactiveTicks > 0 then 0.5 else 0.0

		for _, sp in activeVis.subparts do
			local scaledPos = Vector3.new(sp.localPos.X * factorH, sp.localPos.Y * factorV, sp.localPos.Z * factorH)
			sp.part.Size = Vector3.new(sp.baseSize.X * factorH, sp.baseSize.Y * factorV, sp.baseSize.Z * factorH)
			sp.part.CFrame = originCf * CFrame.new(scaledPos) * sp.baseRot
			sp.part.Transparency = transparency
		end
	end

	for id, vis in ctrl.instances do
		if not seen[id] then
			removeHologram(vis)
			vis.container:Destroy()
			ctrl.instances[id] = nil
		end
	end
	updateBursts(ctrl, nowSec)
	if nowSec >= ctrl.nextGlowUpdateSec then
		ctrl.nextGlowUpdateSec = nowSec + GLOW_UPDATE_SEC
		updateGlow(ctrl, itemWorld)
	end
	debug.profileend()
end

return table.freeze(ItemPresentation)
