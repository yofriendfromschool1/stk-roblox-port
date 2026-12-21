--!strict
-- src/client/kart/KartPresentation.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_model.cpp:L471-L486, L1267-L1311 (STK 1.5)
-- Client visual assembly for a kart (hydrated MeshParts, rigid wheel spin/steer/suspension,
-- attachments). Skid, nitro and zipper effects live in KartGfx; slipstream in SlipstreamVfx.

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AttachmentZoomMath = require(Shared.items.AttachmentZoomMath)
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local HeadlightState = require(Shared.kart.HeadlightState)
local ItemTuning = require(Shared.ItemTuning)
local InvulnStarsPresentation = require("./InvulnStarsPresentation")
local ItemVisuals = require("../items/ItemVisuals")
local KartAnimator = require("./KartAnimator")
local KartBoundsData = require(Shared.kart.KartBoundsData)
local KartGfx = require("./KartGfx")
local KartHatData = require(Shared.kart.KartHatData)
local KartTuning = require(Shared.KartTuning)
local KartVisualMath = require(Shared.kart.KartVisualMath)
local RefereePresentation = require("./RefereePresentation")
local SeasonalHats = require(Shared.kart.SeasonalHats)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinVariantPalette = require(Shared.settings.SkinVariantPalette)
local SlipstreamVfx = require("./SlipstreamVfx")
local SlipstreamVfxMath = require(Shared.kart.SlipstreamVfxMath)
local SwatterVisualMath = require(Shared.items.SwatterVisualMath)
local TeamColorState = require(Shared.kart.TeamColorState)
local ThreeDAnimation = require(Shared.track.ThreeDAnimation)
local Units = require(Shared.Units)

export type StaticSubpart = {
	part: BasePart,
	localCf: CFrame,
	baseSize: Vector3,
}

export type WheelVisual = {
	part: BasePart,
	localPos: Vector3,
	baseOrientCf: CFrame,
	radiusMeters: number,
	spinRad: number,
	slot: number, -- 1: FL, 2: FR, 3: RL, 4: RR
	offsetCf: CFrame, -- identity unless the wheel is split over several parts (add-on karts over 20k triangles)
}

export type AttachmentSubpart = {
	name: string,
	part: MeshPart,
	localPos: Vector3,
	baseRot: CFrame,
	baseSize: Vector3,
}

export type AttachmentVisual = {
	part: MeshPart,
	localCf: CFrame,
	activeTransparency: number,
	subparts: { AttachmentSubpart }?,
	-- Unscaled mesh size and the zoom-in target scale (attachment.cpp:L612-L653): the shield is kart sized.
	baseSize: Vector3,
	wantedScale: number,
}

export type OriginalPartColor = {
	part: BasePart,
	color: Color3,
	surfaceApp: SurfaceAppearance?,
	surfaceColor: Color3?,
}

export type HeadlightLampVisual = {
	lensPart: Part,
	spotLight: SpotLight,
	localCf: CFrame,
	localPos: Vector3,
}

export type HatVisual = {
	subparts: { AttachmentSubpart },
	anchorCf: CFrame,
	scale: Vector3,
	bone: Bone?,
	bonePart: BasePart?,
	bonePartLocalCf: CFrame?,
	hatInBoneLocalCf: CFrame?,
	enabled: boolean,
}

export type VisualKart = {
	model: Model,
	isTexturedMesh: boolean,
	staticParts: { StaticSubpart },
	wheels: { WheelVisual }, -- the four slot parts (FL, FR, RL, RR), then any extra wheel chunks
	attachments: { [number]: AttachmentVisual },
	plungerFacePart: MeshPart?,
	plungerFaceLocalCf: CFrame,
	gfx: KartGfx.KartGfx,
	invulnStars: InvulnStarsPresentation.InvulnStarsHandle,
	slipstreamVfx: SlipstreamVfx.SlipstreamVfxInstance,
	originCf: CFrame, -- ground-level kart origin from the last update
	rescueBird: RefereePresentation.RescueBirdHandle?,
	nametagGui: BillboardGui?,
	nametagLabel: TextLabel?,
	nametagRankBg: Frame?,
	nametagRankLabel: TextLabel?,
	nametagRankText: string?,
	variantHighlight: Highlight?,
	appliedVariantIdx: number?,
	originalPartColors: { OriginalPartColor },
	appliedTeam: number?,
	lastKartHighlightSetting: boolean,
	teamRing: Part?,
	kartHeightM: number,
	headlights: { HeadlightLampVisual },
	headlightsEnabled: boolean,
	-- Swatter presentation state (swatter.cpp:L108-L226): node yaw is held through FROM_TARGET, the swing/removal
	-- clip frame is smoothed between snapshots, and the knocked-off bomb is driven by a render-clock latch.
	swatterYawDeg: number,
	swatterSmoother: SwatterVisualMath.FrameSmoother,
	flingLatch: SwatterVisualMath.FlingLatch,
	lastBombTicksLeft: number,
	-- Attachment zoom-in (attachment.cpp:L139-L140, L612-L653), anchored to the render clock when the attachment appears.
	zoomLatch: AttachmentZoomMath.ZoomLatch,
	-- Driver / steering-wheel animation (kart_model.cpp:L1081-L1405); nil for karts without an animated part.
	animator: KartAnimator.Animator?,
	hatVisual: HatVisual?,
	isGhost: boolean?,
	ghostTransparency: number?,
}

-- Swatter part name -> joint index in SwatterAnimData (Arm, Hand, Swatter, Swatter.001).
local SWATTER_PART_JOINT: { [string]: number } = {
	Arm = 1,
	Hand = 2,
	Swatter = 3,
	SwatterHead = 4,
}

local WHEEL_SLOT_NAMES = {
	"WheelFrontLeft",
	"WheelFrontRight",
	"WheelRearLeft",
	"WheelRearRight",
}

local WHEEL_SLOT_SET: { [string]: boolean } = {
	WheelFrontLeft = true,
	WheelFrontRight = true,
	WheelRearLeft = true,
	WheelRearRight = true,
}

local FLIP_Y180_CF = CFrame.Angles(0, math.pi, 0)

local KartPresentation = {}

local function resolveHydratedKartTemplate(kartId: string): Model?
	local assets = ReplicatedStorage:FindFirstChild("Assets") or ReplicatedStorage:WaitForChild("Assets", 5)
	if not assets then
		return nil
	end
	local karts = assets:FindFirstChild("Karts") or assets:WaitForChild("Karts", 5)
	if not karts then
		return nil
	end
	local template = karts:FindFirstChild(kartId) or karts:WaitForChild(kartId, 5)
	if not (template and template:IsA("Model")) then
		return nil
	end

	local deadline = os.clock() + 5.0
	while template:GetAttribute("MeshesHydrated") ~= true and os.clock() < deadline do
		local ready = true
		local meshCount = 0
		for _, child in template:GetChildren() do
			if child:IsA("MeshPart") then
				meshCount += 1
				if child.MeshId == "" then
					ready = false
					break
				end
			end
		end
		if ready and meshCount > 0 then
			break
		end
		task.wait(0.05)
	end

	for _, child in template:GetChildren() do
		if child:IsA("MeshPart") and (child.MeshId == "" or child.MeshSize.Magnitude <= 1e-4) then
			return nil
		end
	end
	return template
end

local function assertKartLiveBounds(model: Model, kartId: string)
	local expected = KartBoundsData.karts[kartId]
	if expected == nil then
		return
	end
	local tol = KartBoundsData.TOLERANCE_STUDS
	for partName, exp in expected do
		local child = model:FindFirstChild(partName)
		if not (child and child:IsA("MeshPart")) then
			error(string.format("[OpenKart] %s missing MeshPart '%s'", kartId, partName))
		end
		local mp = child :: MeshPart
		if
			mp.MeshSize.Magnitude <= 1e-4
			or math.abs(mp.Size.X - math.max(exp[1], 0.05)) > tol
			or math.abs(mp.Size.Y - math.max(exp[2], 0.05)) > tol
			or math.abs(mp.Size.Z - math.max(exp[3], 0.05)) > tol
		then
			error(
				string.format(
					"[OpenKart] %s live MeshPart.Size mismatch on %s: Size=(%.4f,%.4f,%.4f) MeshSize=(%.4f,%.4f,%.4f) expected=(%.4f,%.4f,%.4f)",
					kartId,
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

local function makeVfxHolder(
	name: string,
	size: Vector3,
	color: Color3,
	material: Enum.Material,
	parent: Instance
): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.CanCollide = false
	part.CanTouch = false
	part.CanQuery = false
	part.Massless = true
	part.Size = size
	part.Color = color
	part.Material = material
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	part.Parent = parent
	return part
end

local function buildGreyboxFallback(model: Model, profile: KartTuning.KartProfile): ({ StaticSubpart }, { WheelVisual })
	local wStuds = Units.metersToStuds(profile.width)
	local hStuds = Units.metersToStuds(profile.collisionHeight)
	local lStuds = Units.metersToStuds(profile.length)

	local chassis = makeVfxHolder(
		"Chassis",
		Vector3.new(wStuds, hStuds * 0.65, lStuds),
		Color3.fromRGB(45, 130, 235),
		Enum.Material.SmoothPlastic,
		model
	)
	local nose = makeVfxHolder(
		"NoseMarker",
		Vector3.new(wStuds * 0.65, hStuds * 0.35, lStuds * 0.25),
		Color3.fromRGB(245, 245, 250),
		Enum.Material.SmoothPlastic,
		model
	)

	local staticParts: { StaticSubpart } = {
		{ part = chassis :: BasePart, localCf = CFrame.new(0, hStuds * 0.5, 0), baseSize = chassis.Size },
		{ part = nose :: BasePart, localCf = CFrame.new(0, hStuds * 0.75, -lStuds * 0.35), baseSize = nose.Size },
	}

	local wheels: { WheelVisual } = {}
	local wheelSize = Vector3.new(Units.metersToStuds(0.18), Units.metersToStuds(0.28), Units.metersToStuds(0.28))
	for i, hp in profile.wheelHardpoints do
		local w = makeVfxHolder(WHEEL_SLOT_NAMES[i], wheelSize, Color3.fromRGB(30, 32, 36), Enum.Material.Rubber, model)
		local r = if i <= 2 then 0.11 else 0.14
		table.insert(wheels, {
			part = w :: BasePart,
			localPos = Vector3.new(Units.metersToStuds(hp.x), r, Units.metersToStuds(-hp.z)),
			baseOrientCf = CFrame.identity,
			radiusMeters = r,
			spinRad = 0.0,
			slot = i,
			offsetCf = CFrame.identity,
		})
	end

	return staticParts, wheels
end

function KartPresentation.create(
	kartKey: Player | string,
	profile: KartTuning.KartProfile,
	kartId: string?,
	nametagText: string?,
	skinVariant: (string | number)?,
	isAI: boolean?
): VisualKart
	local keyStr = if typeof(kartKey) == "string" then kartKey else tostring((kartKey :: Player).UserId)
	local folder = Workspace:FindFirstChild(GreyboxProtocol.LOCAL_KARTS_FOLDER)
	if not folder then
		local f = Instance.new("Folder")
		f.Name = GreyboxProtocol.LOCAL_KARTS_FOLDER
		f.Parent = Workspace
		folder = f
	end

	local existing = (folder :: Folder):FindFirstChild("Kart_" .. keyStr)
	if existing then
		existing:Destroy()
	end

	local resolvedKartId = kartId or "tux"
	local template = resolveHydratedKartTemplate(resolvedKartId)
	if template == nil and resolvedKartId ~= "tux" and string.sub(resolvedKartId, 1, 6) == "addon_" then
		-- An add-on kart whose meshes did not hydrate shows the stock Tux, never the raw collision box.
		template = resolveHydratedKartTemplate("tux")
	end
	local model: Model
	local staticParts: { StaticSubpart } = {}
	local wheels: { WheelVisual } = {}
	local isTexturedMesh = false

	if template ~= nil then
		model = template:Clone()
		model.Name = "Kart_" .. keyStr
		assertKartLiveBounds(model, resolvedKartId)
		isTexturedMesh = true

		local chassisRoot = model:FindFirstChild("ChassisRoot")
		if chassisRoot and chassisRoot:IsA("BasePart") then
			chassisRoot.Anchored = true
			chassisRoot.CanCollide = false
			chassisRoot.CanTouch = false
			chassisRoot.CanQuery = false
			chassisRoot.Massless = true
			model.PrimaryPart = chassisRoot
			table.insert(staticParts, {
				part = chassisRoot,
				localCf = chassisRoot.CFrame,
				baseSize = chassisRoot.Size,
			})
		end

		for _, child in model:GetChildren() do
			if
				child:IsA("BasePart")
				and child.Name ~= "ChassisRoot"
				and not WHEEL_SLOT_SET[child.Name]
				and KartVisualMath.extraWheelChunkSlot(child.Name) == nil
			then
				local p = child :: BasePart
				p.Anchored = true
				p.CanCollide = false
				p.CanTouch = false
				p.CanQuery = false
				p.Massless = true
				local lx = p:GetAttribute("LocalPosX")
				local ly = p:GetAttribute("LocalPosY")
				local lz = p:GetAttribute("LocalPosZ")
				local pos = if type(lx) == "number"
						and type(ly) == "number"
						and type(lz) == "number"
					then Vector3.new(lx, ly, lz)
					else p.Position
				local orient = if p:GetAttribute("ImportFlipY180") == true then FLIP_Y180_CF else CFrame.identity
				table.insert(staticParts, {
					part = p,
					localCf = CFrame.new(pos) * orient,
					baseSize = p.Size,
				})
			end
		end

		local function addWheel(wPart: BasePart, i: number)
			wPart.Anchored = true
			wPart.CanCollide = false
			wPart.CanTouch = false
			wPart.CanQuery = false
			wPart.Massless = true
			local lx = wPart:GetAttribute("LocalPosX")
			local ly = wPart:GetAttribute("LocalPosY")
			local lz = wPart:GetAttribute("LocalPosZ")
			local pos = if type(lx) == "number"
					and type(ly) == "number"
					and type(lz) == "number"
				then Vector3.new(lx, ly, lz)
				else wPart.Position
			local rawR = wPart:GetAttribute("WheelRadiusStuds")
			local radius = if type(rawR) == "number" then Units.studsToMeters(rawR) else (if i <= 2 then 0.11 else 0.14)
			local orient = if wPart:GetAttribute("ImportFlipY180") == true then FLIP_Y180_CF else CFrame.identity
			-- A split wheel's chunk sits at this kart-local offset from the pivot (addon_sync.py WheelOffset*).
			local ox = wPart:GetAttribute("WheelOffsetX")
			local oy = wPart:GetAttribute("WheelOffsetY")
			local oz = wPart:GetAttribute("WheelOffsetZ")
			local offset = if type(ox) == "number"
					and type(oy) == "number"
					and type(oz) == "number"
				then Vector3.new(ox, oy, oz)
				else Vector3.zero
			table.insert(wheels, {
				part = wPart,
				localPos = pos,
				baseOrientCf = orient,
				radiusMeters = radius,
				spinRad = 0.0,
				slot = i,
				offsetCf = CFrame.new(orient:VectorToObjectSpace(offset)),
			})
		end

		for i, slotName in WHEEL_SLOT_NAMES do
			local wPart = model:FindFirstChild(slotName)
			if wPart and wPart:IsA("BasePart") then
				addWheel(wPart, i)
			end
		end
		for _, child in model:GetChildren() do
			local slot = KartVisualMath.extraWheelChunkSlot(child.Name)
			if slot ~= nil and child:IsA("BasePart") then
				addWheel(child, slot)
			end
		end
	else
		warn("[OpenKart] Hydrated Tux template missing; falling back to greybox kart primitives")
		model = Instance.new("Model")
		model.Name = "Kart_" .. keyStr
		staticParts, wheels = buildGreyboxFallback(model, profile)
		local rootPart = makeVfxHolder(
			"ChassisRoot",
			Vector3.new(0.2, 0.2, 0.2),
			Color3.new(1, 1, 1),
			Enum.Material.SmoothPlastic,
			model
		)
		rootPart.Transparency = 1
		model.PrimaryPart = rootPart
		table.insert(staticParts, { part = rootPart :: BasePart, localCf = CFrame.identity, baseSize = rootPart.Size })
	end

	local attachmentDefs = {
		{ atype = ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD, itemId = "bubblegum_shield", trans = 0.45 },
		{ atype = ItemTuning.ATTACHMENT_PARACHUTE, itemId = "parachute", trans = 0.0 },
		{ atype = ItemTuning.ATTACHMENT_ANVIL, itemId = "anchor", trans = 0.0 },
		{ atype = ItemTuning.ATTACHMENT_BOMB, itemId = "bomb", trans = 0.0 },
		{ atype = ItemTuning.ATTACHMENT_SWATTER, itemId = "swatter", trans = 0.0 },
	}
	local attachments: { [number]: AttachmentVisual } = {}
	for _, def in attachmentDefs do
		local created = ItemVisuals.create(def.itemId, "attachment")
		if created then
			local subList: { AttachmentSubpart } = {}
			local firstPart = created.subparts[1].part
			local localCf: CFrame
			if def.atype == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD then
				-- The kart-sized scale (attachment.cpp:L614-L615 max(1, highestPoint * 1.1)) is applied per frame by the
				-- zoom-in, so the mesh keeps its unscaled size here.
				localCf = CFrame.new(0, 0.35, 0) * created.subparts[1].baseRot
			else
				localCf = CFrame.new(created.subparts[1].localPos) * created.subparts[1].baseRot
			end
			for _, sp in created.subparts do
				local mp = sp.part
				mp.Name = "Attach_" .. def.itemId .. "_" .. mp.Name
				mp.Transparency = 1.0
				mp.Parent = model
				table.insert(subList, {
					name = mp.Name,
					part = mp,
					localPos = sp.localPos,
					baseRot = sp.baseRot,
					baseSize = sp.baseSize,
				})
			end
			created.model:Destroy()
			attachments[def.atype] = {
				part = firstPart,
				localCf = localCf,
				activeTransparency = def.trans,
				subparts = subList,
				baseSize = created.subparts[1].baseSize,
				wantedScale = AttachmentZoomMath.wantedScale(def.atype, profile.collisionHeight),
			}
		end
	end

	local plungerFacePart: MeshPart? = nil
	-- Measured from tux.spm frame-20 Driver submesh eye/face surface (docs/kart-spec.md:L59-L83); rigid approximation.
	-- Unflipped plunger mesh places the +Z suction cup against Tux's beak/eyes (~z=-0.20) with handle extending -Z.
	local plungerFaceLocalCf = CFrame.new(0, 0.58, -0.62)
	local createdPlunger = ItemVisuals.create("plunger", "attachment")
	if createdPlunger then
		local pFace = createdPlunger.subparts[1].part
		pFace.Name = "Attach_plunger_face"
		pFace.Transparency = 1.0
		pFace.Parent = model
		createdPlunger.model:Destroy()
		plungerFacePart = pFace
	end

	local chassisPart: BasePart? = model.PrimaryPart
	local chassisLocalCf = CFrame.identity
	for _, sp in staticParts do
		if sp.part == chassisPart then
			chassisLocalCf = sp.localCf
		end
	end
	local gfx = KartGfx.create(model, chassisPart or staticParts[1].part, chassisLocalCf, resolvedKartId)
	local starsAnchor = KartBoundsData.gfxAnchors[resolvedKartId] or KartBoundsData.gfxAnchors["tux"]
	local starsCenterY = if starsAnchor ~= nil then starsAnchor.height else profile.collisionHeight
	local invulnStars = InvulnStarsPresentation.create(model, starsCenterY)
	local slipstreamVfx = SlipstreamVfx.create()
	model:SetAttribute("OpenKartIsAI", isAI == true)
	-- Skid marks and slipstream Beams live in world space, so release them with the model.
	model.Destroying:Connect(function()
		KartGfx.destroy(gfx)
		SlipstreamVfx.destroy(slipstreamVfx)
	end)
	local rescueBird = RefereePresentation.createRescueBird(model)

	-- Nametag BillboardGui attached after hydration completes (world.cpp:L563-L564: nil for local kart)
	-- World-space stud Size (Scale) + world-space 1.5 m offset (kart.cpp:L3436) so text never grows at distance.
	local nametagGui: BillboardGui? = nil
	local nametagLabel: TextLabel? = nil
	local nametagRankBg: Frame? = nil
	local nametagRankLabel: TextLabel? = nil
	if type(nametagText) == "string" and #nametagText > 0 and model.PrimaryPart ~= nil then
		local nt = Instance.new("BillboardGui")
		nt.Name = "KartNametag"
		nt.Adornee = model.PrimaryPart
		nt.Size = UDim2.fromScale(4.5, 0.85)
		nt.StudsOffsetWorldSpace = Vector3.new(0, 1.5, 0)
		nt.MaxDistance = 250
		nt.AlwaysOnTop = false
		nt.Parent = model.PrimaryPart

		local ntLbl = Instance.new("TextLabel")
		ntLbl.Name = "NameLabel"
		ntLbl.Size = UDim2.fromScale(1, 1)
		ntLbl.BackgroundTransparency = 1
		ntLbl.Font = Enum.Font.FredokaOne
		ntLbl.TextScaled = true
		ntLbl.TextColor3 = Color3.fromRGB(255, 190, 55)
		ntLbl.TextStrokeColor3 = Color3.fromRGB(15, 15, 20)
		ntLbl.TextStrokeTransparency = 0.0
		ntLbl.Text = nametagText
		ntLbl.Parent = nt

		local rankBg = Instance.new("Frame")
		rankBg.Name = "RankPill"
		rankBg.AnchorPoint = Vector2.new(0.5, 1)
		rankBg.Position = UDim2.fromScale(0.5, 1)
		rankBg.Size = UDim2.fromScale(0.76, 0.34)
		rankBg.BackgroundColor3 = Color3.fromRGB(16, 22, 34)
		rankBg.BackgroundTransparency = 0.25
		rankBg.BorderSizePixel = 0
		rankBg.Visible = false
		rankBg.Parent = nt
		local rankCorner = Instance.new("UICorner")
		rankCorner.CornerRadius = UDim.new(0.45, 0)
		rankCorner.Parent = rankBg

		local rankLbl = Instance.new("TextLabel")
		rankLbl.Name = "RankText"
		rankLbl.Size = UDim2.fromScale(0.92, 0.90)
		rankLbl.Position = UDim2.fromScale(0.04, 0.05)
		rankLbl.BackgroundTransparency = 1
		rankLbl.Font = Enum.Font.GothamBold
		rankLbl.TextScaled = true
		rankLbl.TextColor3 = Color3.fromRGB(255, 222, 105)
		rankLbl.TextStrokeColor3 = Color3.fromRGB(10, 12, 18)
		rankLbl.TextStrokeTransparency = 0.2
		rankLbl.Text = ""
		rankLbl.Parent = rankBg

		nametagGui = nt
		nametagLabel = ntLbl
		nametagRankBg = rankBg
		nametagRankLabel = rankLbl
	end

	local variantHighlight = Instance.new("Highlight")
	variantHighlight.Name = "OpenKartVariantTint"
	variantHighlight.Adornee = model
	variantHighlight.DepthMode = Enum.HighlightDepthMode.Occluded
	variantHighlight.FillTransparency = 0.80
	variantHighlight.OutlineTransparency = 0.25
	variantHighlight.Enabled = false
	variantHighlight.Parent = model

	local originalPartColors: { OriginalPartColor } = {}
	for _, sp in staticParts do
		if sp.part.Name == "ChassisRoot" and sp.part.Transparency >= 0.99 then
			continue
		end
		local sa = sp.part:FindFirstChildOfClass("SurfaceAppearance")
		table.insert(originalPartColors, {
			part = sp.part,
			color = sp.part.Color,
			surfaceApp = sa,
			surfaceColor = if sa ~= nil then sa.Color else nil,
		})
	end

	local teamRing = Instance.new("Part")
	teamRing.Name = "TeamRing"
	teamRing.Shape = Enum.PartType.Cylinder
	teamRing.Anchored = true
	teamRing.CanCollide = false
	teamRing.CanTouch = false
	teamRing.CanQuery = false
	teamRing.CastShadow = false
	teamRing.Massless = true
	teamRing.Material = Enum.Material.Neon
	teamRing.Size = Vector3.new(0.05, 2.2, 2.2)
	teamRing.Transparency = 1.0
	teamRing.Parent = model

	local headlightSpecs =
		HeadlightState.resolveSpecs(resolvedKartId, profile.width, profile.collisionHeight, profile.length)
	local headlights: { HeadlightLampVisual } = {}
	for i, spec in headlightSpecs do
		local lampColor = Color3.fromRGB(spec.color[1], spec.color[2], spec.color[3])
		local lensPart = Instance.new("Part")
		lensPart.Name = "HeadlightAnchor_" .. tostring(i)
		lensPart.Shape = Enum.PartType.Block
		lensPart.Size = Vector3.new(0.05, 0.05, 0.05)
		lensPart.Material = Enum.Material.SmoothPlastic
		lensPart.Color = lampColor
		lensPart.Anchored = true
		lensPart.CanCollide = false
		lensPart.CanTouch = false
		lensPart.CanQuery = false
		lensPart.CastShadow = false
		lensPart.Massless = true
		lensPart.Transparency = 1.0
		lensPart.Parent = model

		local spot = Instance.new("SpotLight")
		spot.Name = "HeadlightSpot_" .. tostring(i)
		spot.Face = Enum.NormalId.Front
		spot.Angle = spec.angleDeg
		spot.Range = spec.range
		spot.Brightness = spec.brightness
		spot.Color = lampColor
		spot.Shadows = false
		spot.Enabled = false
		spot.Parent = lensPart

		local lPos = Vector3.new(
			Units.metersToStuds(spec.pos[1]),
			Units.metersToStuds(spec.pos[2]),
			Units.metersToStuds(spec.pos[3]) - HeadlightState.SPOT_FORWARD_OFFSET
		)
		table.insert(headlights, {
			lensPart = lensPart,
			spotLight = spot,
			localPos = lPos,
			localCf = CFrame.new(lPos) * CFrame.Angles(math.rad(HeadlightState.SPOT_PITCH_DEG), 0, 0),
		})
	end

	model:SetAttribute("OpenKartTeam", TeamColorState.TEAM_NONE)
	model:SetAttribute("OpenKartHeadlightsOn", false)
	model.Parent = folder

	local createdAnimator = if isTexturedMesh then KartAnimator.create(model, resolvedKartId) else nil

	-- Built-in STK 1.5 seasonal holiday hats (main.cpp:L424-L504, kart_model.cpp:L234-L246, L564-L578).
	local hatVisual: HatVisual? = nil
	local hatAnchor: SeasonalHats.HatAnchor? = KartHatData.karts[resolvedKartId]
	if hatAnchor == nil then
		local rawHatAttr = model.PrimaryPart and model.PrimaryPart:GetAttribute("HatAnchorJson")
		if type(rawHatAttr) ~= "string" or rawHatAttr == "" then
			for _, child in model:GetChildren() do
				if child:IsA("BasePart") then
					local candidate = child:GetAttribute("HatAnchorJson")
					if type(candidate) == "string" and candidate ~= "" then
						rawHatAttr = candidate
						break
					end
				end
			end
		end
		if type(rawHatAttr) == "string" and rawHatAttr ~= "" then
			local ok, decoded = pcall(HttpService.JSONDecode, HttpService, rawHatAttr)
			if ok and type(decoded) == "table" then
				hatAnchor = decoded :: any
			end
		end
	end
	local todayHatId = SeasonalHats.resolveTodayHatId(true)
	if hatAnchor ~= nil and todayHatId ~= nil then
		local createdHat = ItemVisuals.create(todayHatId, "attachment")
		if createdHat ~= nil then
			local rbxHat = SeasonalHats.anchorToRoblox(hatAnchor)
			local stkQ = ThreeDAnimation.quatFromHprDegrees(
				hatAnchor.rotation[1] or 0,
				hatAnchor.rotation[2] or 0,
				hatAnchor.rotation[3] or 0
			)
			local rbxQ = SeasonalHats.stkQuatToRoblox(stkQ)
			local anchorCf = CFrame.new(rbxHat.localPos[1], rbxHat.localPos[2], rbxHat.localPos[3])
				* CFrame.new(0, 0, 0, rbxQ.x, rbxQ.y, rbxQ.z, rbxQ.w)
			local hatScale = Vector3.new(rbxHat.scale[1], rbxHat.scale[2], rbxHat.scale[3])
			local subList: { AttachmentSubpart } = {}
			for _, sp in createdHat.subparts do
				local mp = sp.part
				mp.Name = "Hat_" .. todayHatId .. "_" .. mp.Name
				mp.Anchored = true
				mp.CanCollide = false
				mp.CanTouch = false
				mp.CanQuery = false
				mp.Massless = true
				mp:SetAttribute("SeasonalHat", true)
				mp.Size = sp.baseSize * hatScale
				mp.Parent = model
				table.insert(subList, {
					name = mp.Name,
					part = mp,
					localPos = sp.localPos * hatScale,
					baseRot = sp.baseRot,
					baseSize = sp.baseSize * hatScale,
				})
			end
			createdHat.model:Destroy()

			local targetBone: Bone? = nil
			local targetBonePart: BasePart? = nil
			local targetBonePartLocalCf: CFrame? = nil
			local hatInBoneLocalCf: CFrame? = nil
			if createdAnimator ~= nil and createdAnimator.skeleton ~= nil and #rbxHat.bone > 0 then
				local wantLower = string.lower(rbxHat.bone)
				local partLocalLookup: { [BasePart]: CFrame? } = {}
				for _, sp in staticParts do
					partLocalLookup[sp.part] = sp.localCf
				end
				-- Deterministic multi-part bone selection: prefer a driver-grouped MeshPart,
				-- tie-breaking by BasePart.Name (7 stock karts repeat `Head` across multiple parts).
				local bestScore = -1
				local bestName = ""
				for _, b in createdAnimator.skeleton.bindings do
					if string.lower(b.bone.Name) == wantLower then
						local anc = b.bone:FindFirstAncestorWhichIsA("BasePart")
						local localCf = if anc ~= nil then partLocalLookup[anc] else nil
						if anc ~= nil and localCf ~= nil then
							local gname = createdAnimator.partGroup[anc]
							local score = if gname == "driver" then 2 elseif gname ~= nil then 1 else 0
							if
								targetBone == nil
								or score > bestScore
								or (score == bestScore and anc.Name < bestName)
							then
								targetBone = b.bone
								targetBonePart = anc
								targetBonePartLocalCf = localCf
								bestScore = score
								bestName = anc.Name
							end
						end
					end
				end
				if targetBone ~= nil and targetBonePartLocalCf ~= nil then
					local chain = CFrame.identity
					local cur: Instance? = targetBone
					while cur ~= nil and cur:IsA("Bone") do
						chain = (cur :: Bone).CFrame * chain
						cur = cur.Parent
					end
					-- Matches kart_model.cpp:L564-L578, L1446-L1495:
					--   H_kart(t) = O * P * B_anim * (P * B_rest)^-1 * A
					-- Including P^-1 cancels both bonePart.LocalPos and ImportFlipY180 at rest.
					hatInBoneLocalCf = (targetBonePartLocalCf * chain):Inverse() * anchorCf
				end
			end

			hatVisual = {
				subparts = subList,
				anchorCf = anchorCf,
				scale = hatScale,
				bone = targetBone,
				bonePart = targetBonePart,
				bonePartLocalCf = targetBonePartLocalCf,
				hatInBoneLocalCf = hatInBoneLocalCf,
				enabled = true,
			}
		end
	end

	local createdVisual: VisualKart = {
		model = model,
		isTexturedMesh = isTexturedMesh,
		staticParts = staticParts,
		wheels = wheels,
		attachments = attachments,
		plungerFacePart = plungerFacePart,
		plungerFaceLocalCf = plungerFaceLocalCf,
		gfx = gfx,
		invulnStars = invulnStars,
		slipstreamVfx = slipstreamVfx,
		originCf = CFrame.identity,
		rescueBird = rescueBird,
		nametagGui = nametagGui,
		nametagLabel = nametagLabel,
		nametagRankBg = nametagRankBg,
		nametagRankLabel = nametagRankLabel,
		nametagRankText = nil,
		variantHighlight = variantHighlight,
		appliedVariantIdx = nil,
		originalPartColors = originalPartColors,
		appliedTeam = nil,
		lastKartHighlightSetting = false,
		teamRing = teamRing,
		kartHeightM = profile.collisionHeight,
		headlights = headlights,
		headlightsEnabled = false,
		swatterYawDeg = 0.0,
		swatterSmoother = SwatterVisualMath.newFrameSmoother(),
		flingLatch = SwatterVisualMath.newFlingLatch(),
		lastBombTicksLeft = 0,
		zoomLatch = AttachmentZoomMath.newLatch(),
		animator = createdAnimator,
		hatVisual = hatVisual,
	}
	KartPresentation.applySkinVariant(createdVisual, skinVariant)
	return createdVisual
end

-- Node scale of the attachment zoom-in applied to one rigid subpart (Irrlicht T*R*S: the mesh offset and size scale
-- about the node origin). Per-axis scale (parachute) is taken along the part's own axes; uniform scale stays exact
-- for any rotation.
local function zoomSubpart(
	localPos: Vector3,
	baseRot: CFrame,
	baseSize: Vector3,
	zs: AttachmentZoomMath.ZoomScale
): (Vector3, Vector3)
	if zs.x == zs.y and zs.y == zs.z then
		return localPos * zs.x, baseSize * zs.x
	end
	local nodeScale = Vector3.new(zs.x, zs.y, zs.z)
	local function along(axis: Vector3): number
		return math.abs(axis.X) * nodeScale.X + math.abs(axis.Y) * nodeScale.Y + math.abs(axis.Z) * nodeScale.Z
	end
	local partScale = Vector3.new(along(baseRot.RightVector), along(baseRot.UpVector), along(baseRot.LookVector))
	return localPos * nodeScale, baseSize * partScale
end

export type EffectsInput = {
	engineMaxSpeed: number,
	wheelsOnGround: boolean,
	-- Floor bubblegum stuck to the tyres forces pink (Nolok: green) skid marks (kart.cpp:L3375-L3386).
	bubblegumStuck: boolean,
	bubblegumNolok: boolean,
	numKarts: number,
	zipperTriggered: boolean,
	slipstreamReady: boolean,
	raycast: KartGfx.Raycast?,
	invulnerableTicks: number?,
	hideStarsForCamera: boolean?,
}

-- Driver-animation inputs the caller knows and the presentation does not: finish state, final rank, hit.
export type AnimInput = {
	finished: boolean,
	rank: number,
	hit: boolean,
}

export type SwatterAnimInput = {
	phase: number,
	animTicks: number,
	bombMode: boolean,
	hasTarget: boolean,
	targetYawRad: number,
}

function KartPresentation.update(
	visuals: VisualKart,
	bodyCFrame: CFrame,
	speedMps: number,
	dt: number,
	steer: number,
	wheelSuspensions: { number },
	skidTier: number,
	skidState: string,
	nitroActive: boolean,
	attachmentType: number?,
	isSquashed: boolean?,
	plungerFaceTicks: number?,
	effects: EffectsInput,
	attachmentTicksLeft: number?,
	swatterAnimInput: SwatterAnimInput?,
	rescueTicks: number?,
	animInput: AnimInput?
)
	local groundOffsetY = Units.metersToStuds(KartVisualMath.computeBodyGroundOffsetY())
	local kartOriginCf = bodyCFrame * CFrame.new(0, groundOffsetY, 0)
	local squashScaleY = if isSquashed == true then 0.5 else 1.0
	visuals.originCf = kartOriginCf

	local animator = visuals.animator
	if animator ~= nil then
		local camera = Workspace.CurrentCamera
		local distStuds = if camera ~= nil then (camera.CFrame.Position - kartOriginCf.Position).Magnitude else 0
		local hit = isSquashed == true
			or (plungerFaceTicks or 0) > 0
			or (rescueTicks or 0) > 0
			or (animInput ~= nil and animInput.hit)
		KartAnimator.update(
			animator,
			kartOriginCf.Position.Y,
			dt,
			steer,
			speedMps,
			skidTier,
			nitroActive,
			effects.wheelsOnGround,
			if animInput ~= nil
				then {
					finished = animInput.finished,
					rank = animInput.rank,
					numKarts = effects.numKarts,
					hit = hit,
				}
				else {
					finished = false,
					rank = 1,
					numKarts = effects.numKarts,
					hit = hit,
				},
			distStuds
		)
	end
	for _, sp in visuals.staticParts do
		local animOffset = KartAnimator.offsetFor(animator, sp.part)
		local composedCf = if animOffset ~= nil then animOffset * sp.localCf else sp.localCf
		local p = composedCf.Position
		local rot = composedCf.Rotation
		local px, py, pz, sx, sy, sz = KartVisualMath.computeSquashedSubpart(
			p.X,
			p.Y,
			p.Z,
			rot.RightVector.Y,
			rot.UpVector.Y,
			rot.LookVector.Y,
			sp.baseSize.X,
			sp.baseSize.Y,
			sp.baseSize.Z,
			squashScaleY
		)
		sp.part.Size = Vector3.new(sx, sy, sz)
		sp.part.CFrame = kartOriginCf * CFrame.new(px, py, pz) * rot
	end

	local hatVis = visuals.hatVisual
	if hatVis ~= nil then
		if not hatVis.enabled then
			for _, sp in hatVis.subparts do
				sp.part.Transparency = 1.0
			end
		else
			local hatRootLocalCf: CFrame
			local bone = hatVis.bone
			local bonePart = hatVis.bonePart
			if bone ~= nil and bonePart ~= nil and hatVis.bonePartLocalCf ~= nil and hatVis.hatInBoneLocalCf ~= nil then
				local boneChain = CFrame.identity
				local cur: Instance? = bone
				while cur ~= nil and cur:IsA("Bone") do
					local b = cur :: Bone
					boneChain = (b.CFrame * b.Transform) * boneChain
					cur = b.Parent
				end
				local partOffset = KartAnimator.offsetFor(animator, bonePart) or CFrame.identity
				hatRootLocalCf = partOffset * hatVis.bonePartLocalCf * boneChain * hatVis.hatInBoneLocalCf
			else
				local driverOffset = CFrame.identity
				if animator ~= nil then
					for part, gname in animator.partGroup do
						if gname == "driver" then
							driverOffset = KartAnimator.offsetFor(animator, part) or CFrame.identity
							break
						end
					end
				end
				hatRootLocalCf = driverOffset * hatVis.anchorCf
			end
			for _, sp in hatVis.subparts do
				local subCf = hatRootLocalCf * CFrame.new(sp.localPos) * sp.baseRot
				local p = subCf.Position
				local rot = subCf.Rotation
				local px, py, pz, sx, sy, sz = KartVisualMath.computeSquashedSubpart(
					p.X,
					p.Y,
					p.Z,
					rot.RightVector.Y,
					rot.UpVector.Y,
					rot.LookVector.Y,
					sp.baseSize.X,
					sp.baseSize.Y,
					sp.baseSize.Z,
					squashScaleY
				)
				sp.part.Size = Vector3.new(sx, sy, sz)
				sp.part.CFrame = kartOriginCf * CFrame.new(px, py, pz) * rot
				sp.part.Transparency = if visuals.isGhost then (visuals.ghostTransparency or 0.45) else 0.0
			end
		end
	end

	local steerAngleRad = KartVisualMath.computeSteerWheelAngleRad(steer)
	for _, w in visuals.wheels do
		w.spinRad = KartVisualMath.advanceWheelSpin(w.spinRad, speedMps, dt, w.radiusMeters)
		local suspLen = wheelSuspensions[w.slot] or KartVisualMath.DEFAULT_REST_SUSPENSION_M
		local suspOffsetY = Units.metersToStuds(KartVisualMath.computeWheelSuspensionOffsetY(suspLen))
		local steerCf = if w.slot <= 2 then CFrame.Angles(0, -steerAngleRad, 0) else CFrame.identity
		w.part.CFrame = kartOriginCf
			* CFrame.new(w.localPos.X, w.localPos.Y + suspOffsetY, w.localPos.Z)
			* steerCf
			* w.baseOrientCf
			* CFrame.Angles(w.spinRad, 0, 0)
			* w.offsetCf
	end

	KartGfx.update(visuals.gfx, kartOriginCf, {
		speed = speedMps,
		engineMaxSpeed = effects.engineMaxSpeed,
		skidState = skidState,
		skidTier = skidTier,
		nitroActive = nitroActive,
		wheelsOnGround = effects.wheelsOnGround,
		bubblegumStuck = effects.bubblegumStuck,
		bubblegumNolok = effects.bubblegumNolok,
		numKarts = effects.numKarts,
		zipperTriggered = effects.zipperTriggered,
		slipstreamReady = effects.slipstreamReady,
		raycast = effects.raycast,
	}, dt)

	-- Active kart attachment visual mesh + expiring shield flash + skeletal swatter / bomb knock-off
	-- (attachment.cpp:L570-L668, swatter.cpp:L108-L226)
	local activeAttach = attachmentType or ItemTuning.ATTACHMENT_NONE
	local nowSec = os.clock()
	-- Zoom-in since the attachment was set (attachment.cpp:L139-L140); nil while the kart carries nothing.
	local zoomElapsed = AttachmentZoomMath.step(visuals.zoomLatch, nowSec, activeAttach, attachmentTicksLeft or 0)
	local swIn = swatterAnimInput
	local bombMode = activeAttach == ItemTuning.ATTACHMENT_SWATTER and swIn ~= nil and swIn.bombMode
	if activeAttach == ItemTuning.ATTACHMENT_BOMB then
		-- The knocked-off bomb's dial stays at the time it had left when the swatter replaced it (swatter.cpp:L133-L141).
		visuals.lastBombTicksLeft = attachmentTicksLeft or 0
	end
	local flingFrame = SwatterVisualMath.stepFlingLatch(
		visuals.flingLatch,
		nowSec,
		bombMode,
		if activeAttach == ItemTuning.ATTACHMENT_SWATTER then (attachmentTicksLeft or 0) else nil
	)

	local swatterJoints: { SwatterVisualMath.RobloxJoint }? = nil
	if activeAttach == ItemTuning.ATTACHMENT_SWATTER then
		local ticks = attachmentTicksLeft or 0
		local clip: string
		local frame: number
		if bombMode then
			clip = SwatterVisualMath.CLIP_BOMB_REMOVAL
			frame = SwatterVisualMath.smoothFrame(
				visuals.swatterSmoother,
				nowSec,
				SwatterVisualMath.bombFrame(ticks),
				ItemTuning.swatter.BOMB_FPS
			)
			visuals.swatterYawDeg = SwatterVisualMath.BOMB_NODE_YAW_DEG
		else
			clip = SwatterVisualMath.CLIP_SWATTER
			local phase = if swIn then swIn.phase else ItemTuning.SWATTER_PHASE_AIMING
			frame = SwatterVisualMath.smoothFrame(
				visuals.swatterSmoother,
				nowSec,
				SwatterVisualMath.swatFrame(phase, if swIn then swIn.animTicks else 0, ticks),
				ItemTuning.swatter.ANIM_FPS
			)
			-- pointToTarget runs while aiming and swinging down, not on the way back (swatter.cpp:L198-L221).
			if phase ~= ItemTuning.SWATTER_PHASE_FROM_TARGET then
				visuals.swatterYawDeg = SwatterVisualMath.nodeYawDeg(
					swIn ~= nil and swIn.hasTarget,
					if swIn then swIn.targetYawRad else 0.0
				)
			end
		end
		local worlds = SwatterVisualMath.jointWorlds(clip, frame)
		local joints: { SwatterVisualMath.RobloxJoint } = {}
		for j, world in worlds do
			joints[j] = SwatterVisualMath.toRoblox(world)
		end
		swatterJoints = joints
	else
		SwatterVisualMath.resetFrameSmoother(visuals.swatterSmoother)
	end

	-- Exact bomb.spm Hand bone pivot & dial normal in Roblox studs (STK z -> -z):
	local BOMB_HAND_PIVOT_RBX = Vector3.new(0.0, 0.4136, 1.0295)
	local BOMB_DIAL_NORMAL_RBX = Vector3.new(0.0, 0.258819, 0.965926).Unit

	-- `nodeScale` is the uniform zoom-in scale of the bomb node (the hand pivots about its scaled pivot).
	local function poseBombHand(baseCf: CFrame, sp: AttachmentSubpart, ticksLeft: number, nodeScale: number)
		local secLeft = math.clamp(ticksLeft / 120.0, 0.0, 60.0)
		local angleRad = (60.0 - secLeft) * (math.pi / 30.0)
		local rotCf = CFrame.fromAxisAngle(BOMB_DIAL_NORMAL_RBX, angleRad)
		sp.part.Size = sp.baseSize * nodeScale
		sp.part.CFrame = baseCf
			* CFrame.new(BOMB_HAND_PIVOT_RBX * nodeScale)
			* rotCf
			* CFrame.new((sp.localPos - BOMB_HAND_PIVOT_RBX) * nodeScale)
			* sp.baseRot
	end

	for atype, att in visuals.attachments do
		local subList = att.subparts
		if atype == activeAttach then
			local zs = AttachmentZoomMath.scaleAt(atype, zoomElapsed or math.huge, att.wantedScale)
			if atype == ItemTuning.ATTACHMENT_SWATTER and swatterJoints ~= nil and subList ~= nil then
				local swOff = ItemTuning.swatter.POS_OFFSET
				-- SWAT_POS_OFFSET node, then node yaw about +Y (STK Euler Y of theta is Roblox -theta); STK -Z behind
				-- the kart maps to Roblox +Z.
				local nodeCf = kartOriginCf
					* CFrame.new(
						Units.metersToStuds(swOff.x),
						Units.metersToStuds(swOff.y),
						Units.metersToStuds(-swOff.z)
					)
					* CFrame.Angles(0, -math.rad(visuals.swatterYawDeg), 0)
				for _, sp in subList do
					local jointIndex = SWATTER_PART_JOINT[string.match(sp.name, "_(%w+)$") or ""]
					local joint = if jointIndex then swatterJoints[jointIndex] else nil
					if joint == nil then
						sp.part.Transparency = 1.0
						continue
					end
					local r = joint.rot
					-- The zoom-in node scale (uniform for the swatter) scales every node-space offset; the node
					-- position itself (SWAT_POS_OFFSET) is translation only and stays put (Irrlicht T*R*S).
					local zoom = zs.x
					local jointCf = CFrame.new(
						Units.metersToStuds(joint.px) * zoom,
						Units.metersToStuds(joint.py) * zoom,
						Units.metersToStuds(joint.pz) * zoom,
						r[1],
						r[2],
						r[3],
						r[4],
						r[5],
						r[6],
						r[7],
						r[8],
						r[9]
					)
					-- Keyframed joint scale (the head squashes on impact) scales the part about the joint origin.
					local lp = sp.localPos
					sp.part.Size = Vector3.new(
						sp.baseSize.X * joint.sx * zoom,
						sp.baseSize.Y * joint.sy * zoom,
						sp.baseSize.Z * joint.sz * zoom
					)
					sp.part.CFrame = nodeCf
						* jointCf
						* CFrame.new(lp.X * joint.sx * zoom, lp.Y * joint.sy * zoom, lp.Z * joint.sz * zoom)
						* sp.baseRot
					sp.part.Transparency = att.activeTransparency
				end
			elseif atype == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD and attachmentTicksLeft ~= nil then
				-- Inflates about the node origin: the kart-sized shield grows 0.3 -> wanted with an elastic overshoot.
				att.part.Size = att.baseSize * zs.x
				att.part.CFrame = kartOriginCf * att.localCf
				local visible = KartVisualMath.isBubblegumShieldVisible(attachmentTicksLeft)
				att.part.Transparency = if visible then att.activeTransparency else 1.0
			elseif atype == ItemTuning.ATTACHMENT_BOMB and subList ~= nil then
				for _, sp in subList do
					if string.find(sp.name, "_Hand$") then
						poseBombHand(kartOriginCf, sp, attachmentTicksLeft or 0, zs.x)
					else
						sp.part.Size = sp.baseSize * zs.x
						sp.part.CFrame = kartOriginCf * CFrame.new(sp.localPos * zs.x) * sp.baseRot
					end
					sp.part.Transparency = att.activeTransparency
				end
			else
				if subList ~= nil then
					for _, sp in subList do
						-- Parachute (and anvil) zoom in about the node origin; the parachute scales per axis.
						local pos, size = zoomSubpart(sp.localPos, sp.baseRot, sp.baseSize, zs)
						sp.part.Size = size
						sp.part.CFrame = kartOriginCf * CFrame.new(pos) * sp.baseRot
						sp.part.Transparency = att.activeTransparency
					end
				else
					att.part.CFrame = kartOriginCf * att.localCf
					att.part.Transparency = att.activeTransparency
				end
			end
		elseif atype == ItemTuning.ATTACHMENT_BOMB and flingFrame ~= nil then
			-- Knocked-off bomb (swatter.cpp:L155-L166): slides along the kart's -X and tilts, then disappears.
			local pose = SwatterVisualMath.bombFlingPose(flingFrame)
			local bombThrowCf = kartOriginCf
				* CFrame.new(Units.metersToStuds(pose.offsetXMeters), 0, 0)
				* CFrame.Angles(pose.tiltRobloxRad, 0, 0)
			if subList ~= nil then
				for _, sp in subList do
					if string.find(sp.name, "_Hand$") then
						poseBombHand(bombThrowCf, sp, visuals.lastBombTicksLeft, 1.0)
					else
						sp.part.Size = sp.baseSize
						sp.part.CFrame = bombThrowCf * CFrame.new(sp.localPos) * sp.baseRot
					end
					sp.part.Transparency = att.activeTransparency
				end
			else
				att.part.CFrame = bombThrowCf * att.localCf
				att.part.Transparency = att.activeTransparency
			end
		else
			if subList ~= nil then
				for _, sp in subList do
					sp.part.Transparency = 1.0
				end
			else
				att.part.Transparency = 1.0
			end
		end
	end

	if visuals.plungerFacePart ~= nil then
		if (plungerFaceTicks or 0) > 0 then
			local pf = visuals.plungerFaceLocalCf
			local pfPos = pf.Position
			visuals.plungerFacePart.CFrame = kartOriginCf
				* CFrame.new(pfPos.X, pfPos.Y * squashScaleY, pfPos.Z)
				* pf.Rotation
			visuals.plungerFacePart.Transparency = 0.0
		else
			visuals.plungerFacePart.Transparency = 1.0
		end
	end

	RefereePresentation.updateRescueBird(visuals.rescueBird, kartOriginCf, visuals.kartHeightM, rescueTicks or 0)
	InvulnStarsPresentation.update(
		visuals.invulnStars,
		kartOriginCf,
		effects.invulnerableTicks or 0,
		dt,
		effects.hideStarsForCamera
	)
	if visuals.teamRing ~= nil then
		visuals.teamRing.CFrame = kartOriginCf * CFrame.new(0, 0.05, 0) * CFrame.Angles(0, 0, math.pi / 2)
	end
	for _, lamp in visuals.headlights do
		local lp = lamp.localPos
		local posCf = CFrame.new(lp.X, lp.Y * squashScaleY, lp.Z)
			* CFrame.Angles(math.rad(HeadlightState.SPOT_PITCH_DEG), 0, 0)
		lamp.lensPart.CFrame = kartOriginCf * posCf
	end
end

function KartPresentation.setHeadlights(visual: VisualKart, enabled: boolean)
	if visual.headlightsEnabled == enabled then
		return
	end
	visual.headlightsEnabled = enabled
	visual.model:SetAttribute("OpenKartHeadlightsOn", enabled)
	for _, lamp in visual.headlights do
		lamp.spotLight.Enabled = enabled
		lamp.lensPart.Transparency = 1.0
	end
end

local function rgbColor(rgb: { number }): Color3
	return Color3.fromRGB(rgb[1], rgb[2], rgb[3])
end

function KartPresentation.applyTeamColor(visual: VisualKart, team: number?)
	local resolvedTeam = if team == TeamColorState.TEAM_RED or team == TeamColorState.TEAM_BLUE then team else nil
	if visual.appliedTeam == resolvedTeam then
		return
	end
	visual.appliedTeam = resolvedTeam
	visual.model:SetAttribute("OpenKartTeam", if resolvedTeam ~= nil then resolvedTeam else TeamColorState.TEAM_NONE)

	if resolvedTeam ~= nil then
		local pal = TeamColorState.getPalette(resolvedTeam)
		local bodyC = rgbColor(pal.bodyTint)
		local fillC = rgbColor(pal.highlightFill)
		local outlineC = rgbColor(pal.highlightOutline)
		local nameC = rgbColor(pal.nametag)
		for _, entry in visual.originalPartColors do
			entry.part.Color = bodyC
			if entry.surfaceApp ~= nil then
				entry.surfaceApp.Color = bodyC
			end
		end
		if visual.variantHighlight ~= nil then
			visual.variantHighlight.Enabled = true
			visual.variantHighlight.FillColor = fillC
			visual.variantHighlight.OutlineColor = outlineC
			visual.variantHighlight.FillTransparency = 0.62
			visual.variantHighlight.OutlineTransparency = 0.10
		end
		if visual.nametagLabel ~= nil then
			visual.nametagLabel.TextColor3 = nameC
		end
		if visual.teamRing ~= nil then
			visual.teamRing.Color = outlineC
			visual.teamRing.Transparency = 0.30
		end
	else
		for _, entry in visual.originalPartColors do
			entry.part.Color = entry.color
			if entry.surfaceApp ~= nil and entry.surfaceColor ~= nil then
				entry.surfaceApp.Color = entry.surfaceColor
			end
		end
		if visual.variantHighlight ~= nil then
			visual.variantHighlight.FillTransparency = 0.80
			visual.variantHighlight.OutlineTransparency = 0.25
			visual.variantHighlight.Enabled = visual.lastKartHighlightSetting
		end
		if visual.teamRing ~= nil then
			visual.teamRing.Transparency = 1.0
		end
		local prevIdx = visual.appliedVariantIdx
		visual.appliedVariantIdx = nil
		KartPresentation.applySkinVariant(visual, prevIdx)
	end
end

function KartPresentation.applySkinVariant(visual: VisualKart, variantOrIdx: (string | number)?): ()
	local resolvedIdx = if type(variantOrIdx) == "number"
		then math.clamp(math.floor(variantOrIdx), 1, #SkinVariantPalette.VARIANT_ORDER)
		else SkinVariantPalette.nameToIndex(if type(variantOrIdx) == "string" then variantOrIdx else nil)
	if visual.appliedVariantIdx == resolvedIdx then
		return
	end
	visual.appliedVariantIdx = resolvedIdx
	if visual.appliedTeam ~= nil then
		return
	end
	local pal = SkinVariantPalette.getPalette(resolvedIdx)
	local c = Color3.fromRGB(pal.variantColor.r, pal.variantColor.g, pal.variantColor.b)
	if visual.variantHighlight ~= nil then
		visual.variantHighlight.FillColor = c
		visual.variantHighlight.OutlineColor = c
	end
	if visual.nametagLabel ~= nil then
		local st = pal.nametagStroke
		visual.nametagLabel.TextColor3 = c
		visual.nametagLabel.TextStrokeColor3 = Color3.fromRGB(st.r, st.g, st.b)
		visual.nametagLabel.TextStrokeTransparency = 0.0
	end
end

function KartPresentation.applyVisualSettings(visual: VisualKart, graphics: SettingsSchema.GraphicsSettings)
	local shadowsEnabled = (not visual.isGhost) and (graphics.shadows > 0)
	-- KartGfx reads these every frame (STK importance gating and dynamic lights)
	visual.model:SetAttribute("OpenKartParticlesLevel", graphics.particles)
	visual.model:SetAttribute("OpenKartDynamicLights", graphics.dynamicLights)
	if not graphics.dynamicLights then
		visual.gfx.nitroLight.Enabled = false
		visual.gfx.skidLight.Enabled = false
	end
	KartAnimator.setEnabled(visual.animator, graphics.kartAnimations)
	if visual.hatVisual ~= nil then
		visual.hatVisual.enabled = graphics.seasonalHats ~= false
		if not visual.hatVisual.enabled then
			for _, sp in visual.hatVisual.subparts do
				sp.part.Transparency = 1.0
			end
		end
	end
	visual.lastKartHighlightSetting = graphics.kartHighlight
	if not visual.isGhost and visual.variantHighlight ~= nil and visual.appliedTeam == nil then
		visual.variantHighlight.Enabled = graphics.kartHighlight
	end
	for _, sub in ipairs(visual.staticParts) do
		sub.part.CastShadow = shadowsEnabled
	end
	for _, wheel in ipairs(visual.wheels) do
		wheel.part.CastShadow = shadowsEnabled
	end
end

function KartPresentation.applyGhostStyle(visual: VisualKart, tintColor: Color3, transparency: number?)
	local trans = transparency or 0.45
	visual.isGhost = true
	visual.ghostTransparency = trans
	visual.model:SetAttribute("OpenKartIsGhost", true)
	for _, sub in ipairs(visual.staticParts) do
		sub.part.CanCollide = false
		sub.part.CanQuery = false
		sub.part.CanTouch = false
		sub.part.CastShadow = false
		if sub.part.Name ~= "ChassisRoot" or sub.part.Transparency < 0.99 then
			sub.part.Transparency = trans
		end
	end
	for _, wheel in ipairs(visual.wheels) do
		wheel.part.CanCollide = false
		wheel.part.CanQuery = false
		wheel.part.CanTouch = false
		wheel.part.CastShadow = false
		wheel.part.Transparency = trans
	end
	if visual.variantHighlight ~= nil then
		visual.variantHighlight.DepthMode = Enum.HighlightDepthMode.Occluded
		visual.variantHighlight.FillColor = tintColor
		visual.variantHighlight.OutlineColor = tintColor
		visual.variantHighlight.FillTransparency = 0.65
		visual.variantHighlight.OutlineTransparency = 0.15
		visual.variantHighlight.Enabled = true
	end
	if visual.nametagLabel ~= nil then
		visual.nametagLabel.TextColor3 = tintColor
		visual.nametagLabel.TextStrokeColor3 = Color3.fromRGB(10, 14, 22)
		visual.nametagLabel.TextStrokeTransparency = 0.0
	end
end

function KartPresentation.setVisible(visual: VisualKart, visible: boolean)
	local targetTrans = if visible then (visual.ghostTransparency or 0.0) else 1.0
	for _, sub in ipairs(visual.staticParts) do
		if sub.part.Name ~= "ChassisRoot" or sub.part.Transparency < 0.99 then
			sub.part.Transparency = targetTrans
		end
	end
	for _, wheel in ipairs(visual.wheels) do
		wheel.part.Transparency = targetTrans
	end
	if visual.variantHighlight ~= nil then
		visual.variantHighlight.Enabled = visible and (visual.isGhost == true or visual.lastKartHighlightSetting)
	end
	if visual.nametagGui ~= nil then
		visual.nametagGui.Enabled = visible
	end
	if not visible then
		InvulnStarsPresentation.setHidden(visual.invulnStars)
	end
end

function KartPresentation.setNametagRank(visual: VisualKart, rankText: string?)
	if
		visual.nametagGui == nil
		or visual.nametagLabel == nil
		or visual.nametagRankBg == nil
		or visual.nametagRankLabel == nil
	then
		return
	end
	if visual.nametagRankText == rankText then
		return
	end
	visual.nametagRankText = rankText
	if type(rankText) == "string" and #rankText > 0 then
		visual.nametagGui.Size = UDim2.fromScale(4.5, 1.18)
		visual.nametagLabel.Size = UDim2.fromScale(1, 0.64)
		visual.nametagRankLabel.Text = rankText
		visual.nametagRankBg.Visible = true
	else
		visual.nametagGui.Size = UDim2.fromScale(4.5, 0.85)
		visual.nametagLabel.Size = UDim2.fromScale(1, 1)
		visual.nametagRankBg.Visible = false
	end
end

-- Drawn after all karts have been posed, so the funnel reaches the target's current position.
function KartPresentation.updateSlipstream(visual: VisualKart, input: SlipstreamVfxMath.SlipstreamVfxInput?, dt: number)
	SlipstreamVfx.update(visual.slipstreamVfx, visual.originCf, input, dt)
end

-- Clears every effect of a kart that is kept alive but taken out of the race.
function KartPresentation.reset(visual: VisualKart)
	KartPresentation.setHeadlights(visual, false)
	KartPresentation.applyTeamColor(visual, nil)
	SwatterVisualMath.resetFlingLatch(visual.flingLatch)
	SwatterVisualMath.resetFrameSmoother(visual.swatterSmoother)
	visual.swatterYawDeg = 0.0
	visual.lastBombTicksLeft = 0
	AttachmentZoomMath.resetLatch(visual.zoomLatch)
	KartAnimator.reset(visual.animator)
	KartGfx.reset(visual.gfx)
	InvulnStarsPresentation.reset(visual.invulnStars)
	SlipstreamVfx.destroy(visual.slipstreamVfx)
end

function KartPresentation.destroy(visual: VisualKart)
	KartGfx.destroy(visual.gfx)
	SlipstreamVfx.destroy(visual.slipstreamVfx)
	visual.model:Destroy()
end

return table.freeze(KartPresentation)
