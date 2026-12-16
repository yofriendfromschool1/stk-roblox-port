--!strict
-- src/client/kart/RearViewMirror.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "Rear-view mirror"); STK 1.5 has no mirror. Two halves:
--   * attachHousing: a physical mirror (housing, stalk, glass) for every eligible kart, posed with the kart's other
--     static parts. Remote karts only ever get this: a plain reflective glass.
--   * a controller that, for the LOCAL kart and per the "Rear-View Mirror" setting, lays a SurfaceGui with a
--     ViewportFrame over the glass: a static clone of the track, throttled proxies of the karts and projectiles behind
--     the player, and a rear-facing camera. Everything it creates lives under one SurfaceGui, so tearing that down
--     (setting changed, track changed, kart destroyed) leaves nothing behind.

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local VRService = game:GetService("VRService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RearViewMirrorMath = require(Shared.kart.RearViewMirrorMath)
local RearViewMirrorRules = require(Shared.kart.RearViewMirrorRules)
local TrackRegistry = require(Shared.track.TrackRegistry)
local TrackEnvironment = require("../TrackEnvironment")
local VRRigApply = require("../vr/VRRigApply")

local RearViewMirror = {}

export type Housing = {
	kartId: string,
	glass: Part,
	parts: { Part },
	mount: RearViewMirrorRules.Mount,
}

-- The picture is flipped left-right by drawing the ViewportFrame with a negative width (see divergences.md).
local FLIP_WITH_NEGATIVE_SIZE = true
local CANVAS_SIZE = Vector2.new(360, 120)
local MAX_VIEW_DISTANCE = 45 -- studs from the camera: farther away the glass is a few pixels, so the feed is paused
local FALLBACK_BACKGROUND = Color3.fromRGB(135, 185, 235)
local STATIC_GLASS_COLOR = Color3.fromRGB(186, 200, 214)
local LIVE_GLASS_COLOR = Color3.fromRGB(24, 28, 34)
local HOUSING_COLOR = Color3.fromRGB(34, 36, 42)
-- Folders of an active track that hold collision or logic, never visuals.
local TRACK_SKIP_CHILDREN: { [string]: boolean } = {
	Surfaces = true,
	Collision = true,
	Triggers = true,
	Checkpoints = true,
}

local function toVec(v: Vector3): RearViewMirrorMath.Vec3
	return { x = v.X, y = v.Y, z = v.Z }
end

local function fromVec(v: RearViewMirrorMath.Vec3): Vector3
	return Vector3.new(v.x, v.y, v.z)
end

-- Housing ------------------------------------------------------------------------------------------------------------

local function newPart(name: string, size: Vector3, color: Color3, material: Enum.Material, parent: Instance): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Size = size
	part.Color = color
	part.Material = material
	part.Anchored = true
	part.CanCollide = false
	part.CanTouch = false
	part.CanQuery = false
	part.CastShadow = false
	part.Massless = true
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	part.Parent = parent
	return part
end

-- Kart-local bounding box of everything visible (invisible collision boxes and VFX anchors excluded).
local function localBounds(visual: any): (RearViewMirrorMath.Vec3, RearViewMirrorMath.Vec3)
	local lo = Vector3.new(math.huge, math.huge, math.huge)
	local hi = Vector3.new(-math.huge, -math.huge, -math.huge)
	local function include(center: Vector3, half: Vector3)
		lo = lo:Min(center - half)
		hi = hi:Max(center + half)
	end
	for _, sp in visual.staticParts do
		if sp.part.Transparency < 0.99 then
			local cf: CFrame = sp.localCf
			local s: Vector3 = sp.baseSize
			local r, u, l = cf.RightVector, cf.UpVector, cf.LookVector
			include(
				cf.Position,
				Vector3.new(
					(math.abs(r.X) * s.X + math.abs(u.X) * s.Y + math.abs(l.X) * s.Z) * 0.5,
					(math.abs(r.Y) * s.X + math.abs(u.Y) * s.Y + math.abs(l.Y) * s.Z) * 0.5,
					(math.abs(r.Z) * s.X + math.abs(u.Z) * s.Y + math.abs(l.Z) * s.Z) * 0.5
				)
			)
		end
	end
	for _, w in visual.wheels do
		local half = math.max(w.part.Size.X, w.part.Size.Y, w.part.Size.Z) * 0.5
		include(w.localPos, Vector3.new(half, half, half))
	end
	if lo.X == math.huge then
		return { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 0 }
	end
	return toVec(lo), toVec(hi)
end

local function modelFacts(visual: any): RearViewMirrorRules.KartFacts
	local slots: { [number]: boolean } = {}
	local slotCount = 0
	for _, w in visual.wheels do
		if not slots[w.slot] then
			slots[w.slot] = true
			slotCount += 1
		end
	end
	local hasBody = false
	for _, sp in visual.staticParts do
		if sp.part.Name ~= "ChassisRoot" then
			hasBody = true
			break
		end
	end
	return { wheelPartCount = slotCount, hasBody = hasBody }
end

-- Builds the housing on a freshly created textured kart visual and registers its parts as static kart parts (posed
-- with the chassis every frame, like the body meshes). Returns nil when the kart is not a physical vehicle.
function RearViewMirror.attachHousing(visual: any, kartId: string): Housing?
	if not visual.isTexturedMesh then
		return nil
	end
	if not RearViewMirrorRules.isEligible(kartId, modelFacts(visual)) then
		return nil
	end
	local seat, wheel
	local okRig, rig = pcall(VRRigApply.create, visual)
	if okRig and rig ~= nil then
		seat, wheel = toVec((rig :: any).seatLocal), toVec((rig :: any).wheelLocal)
	end
	local boundsMin, boundsMax = localBounds(visual)
	if seat == nil or wheel == nil then
		-- Same characterless default the VR rig uses: eye at 0.8 of the height, a little behind the centre.
		local height = math.max(boundsMax.y - boundsMin.y, 0.6)
		seat = { x = 0, y = height * 0.8, z = (boundsMax.z - boundsMin.z) * 0.06 }
		wheel = { x = 0, y = seat.y - 0.28, z = seat.z - 0.5 }
	end
	local norm = RearViewMirrorRules.normalizeId(kartId)
	local mount = RearViewMirrorRules.computeMount({
		seat = seat,
		wheel = wheel,
		boundsMin = boundsMin,
		boundsMax = boundsMax,
		enclosed = RearViewMirrorRules.ENCLOSED[norm] == true,
	})

	local model: Model = visual.model
	local gw, gh = RearViewMirrorRules.GLASS_WIDTH, RearViewMirrorRules.GLASS_HEIGHT
	local pad, depth = RearViewMirrorRules.HOUSING_PAD, RearViewMirrorRules.HOUSING_DEPTH
	local glassDepth = RearViewMirrorRules.GLASS_DEPTH
	-- Kart-local frame of the mirror head: -Z (look) points away from the driver, so the glass is on the +Z face.
	local pos = fromVec(mount.pos)
	local base = CFrame.lookAt(pos, pos + fromVec(mount.look), Vector3.yAxis)

	local parts: { Part } = {}
	local function register(part: Part, localCf: CFrame)
		table.insert(visual.staticParts, { part = part, localCf = localCf, baseSize = part.Size })
		table.insert(parts, part)
		part:SetAttribute("OpenKartMirrorPart", true)
	end

	local housing = newPart(
		"MirrorHousing",
		Vector3.new(gw + 2 * pad, gh + 2 * pad, depth),
		HOUSING_COLOR,
		Enum.Material.SmoothPlastic,
		model
	)
	register(housing, base)

	local glass =
		newPart("MirrorGlass", Vector3.new(gw, gh, glassDepth), STATIC_GLASS_COLOR, Enum.Material.Metal, model)
	glass.Reflectance = 0.35
	register(glass, base * CFrame.new(0, 0, depth * 0.5 + glassDepth * 0.5 - 0.002))

	-- Thin vertical stalk: up to the roof of an enclosed cabin, down to the cowl of an open kart.
	local halfHead = gh * 0.5 + pad
	local stalkFrom = if mount.enclosed then mount.pos.y + halfHead else mount.pos.y - halfHead
	local stalkLen = math.abs(mount.stalkAnchorY - stalkFrom)
	if stalkLen > 0.01 then
		local stalk = newPart(
			"MirrorStalk",
			Vector3.new(RearViewMirrorRules.STALK_THICKNESS, stalkLen, RearViewMirrorRules.STALK_THICKNESS),
			HOUSING_COLOR,
			Enum.Material.SmoothPlastic,
			model
		)
		register(stalk, CFrame.new(mount.pos.x, (stalkFrom + mount.stalkAnchorY) * 0.5, mount.pos.z))
	end

	glass:SetAttribute("OpenKartMirrorEligible", true)
	return { kartId = kartId, glass = glass, parts = parts, mount = mount }
end

-- Live feed ----------------------------------------------------------------------------------------------------------

type KartProxy = { pairs: { { src: BasePart, proxy: BasePart } }, folder: Folder }
type FlyProxy = { src: BasePart, proxy: BasePart }

type BuildJob = {
	source: Instance,
	candidates: { BasePart },
	index: number,
	cloned: number,
	folder: Folder,
}

type Live = {
	housing: Housing,
	gui: SurfaceGui,
	viewport: ViewportFrame,
	world: WorldModel,
	camera: Camera,
	trackFolder: Folder,
	dynamicFolder: Folder,
	trackSource: Instance?,
	trackId: string?,
	job: BuildJob?,
	karts: RearViewMirrorMath.Registry<KartProxy>,
	flyables: RearViewMirrorMath.Registry<FlyProxy>,
	trackParts: number,
}

export type Controller = {
	live: Live?,
	throttle: RearViewMirrorMath.Throttle,
	liveBuilds: number, -- how many live feeds were built (tests / Studio probes)
}

function RearViewMirror.newController(): Controller
	return { live = nil, throttle = RearViewMirrorMath.newThrottle(), liveBuilds = 0 }
end

-- A lightweight stand-in for a source part: same mesh and surface appearance, nothing else (no scripts, particles,
-- lights, bones, decals, attachments).
local function makeProxy(src: BasePart): BasePart
	local proxy = src:Clone()
	for _, child in proxy:GetChildren() do
		if not child:IsA("SurfaceAppearance") then
			child:Destroy()
		end
	end
	proxy.Anchored = true
	proxy.CanCollide = false
	proxy.CanQuery = false
	proxy.CanTouch = false
	proxy.CastShadow = false
	proxy.Massless = true
	return proxy
end

local function trackBackground(): Color3
	local env = TrackEnvironment.getActiveEnvironment()
	local c = if env ~= nil then env.skyColor else nil
	if c ~= nil then
		return Color3.fromRGB(math.clamp(c[1], 0, 255), math.clamp(c[2], 0, 255), math.clamp(c[3], 0, 255))
	end
	return FALLBACK_BACKGROUND
end

local function applyLighting(live: Live)
	local vp = live.viewport
	vp.BackgroundColor3 = trackBackground()
	vp.Ambient = Lighting.Ambient
	vp.LightColor = Color3.new(1, 1, 1):Lerp(Lighting.ColorShift_Top, 0.25):Lerp(Color3.new(0, 0, 0), 0.2)
	vp.LightDirection = -Lighting:GetSunDirection()
	live.trackId = TrackEnvironment.getActiveTrackId()
end

local function buildLive(housing: Housing): Live
	local glass = housing.glass
	local gui = Instance.new("SurfaceGui")
	gui.Name = "OpenKartRearViewMirror"
	gui.Face = Enum.NormalId.Back
	gui.LightInfluence = 0
	gui.AlwaysOnTop = false
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = CANVAS_SIZE
	gui.ClipsDescendants = true
	gui.Adornee = glass

	local viewport = Instance.new("ViewportFrame")
	viewport.Name = "Feed"
	viewport.BorderSizePixel = 0
	viewport.BackgroundTransparency = 0
	if FLIP_WITH_NEGATIVE_SIZE then
		-- Negative width + anchor on the right edge: the same rectangle, drawn left-right flipped (a real mirror).
		viewport.Size = UDim2.fromScale(-1, 1)
		viewport.Position = UDim2.fromScale(1, 0)
	else
		viewport.Size = UDim2.fromScale(1, 1)
	end

	local world = Instance.new("WorldModel")
	world.Name = "MirrorWorld"
	world.Parent = viewport
	local trackFolder = Instance.new("Folder")
	trackFolder.Name = "Track"
	trackFolder.Parent = world
	local dynamicFolder = Instance.new("Folder")
	dynamicFolder.Name = "Dynamic"
	dynamicFolder.Parent = world

	local camera = Instance.new("Camera")
	camera.Name = "RearCamera"
	camera.FieldOfView = RearViewMirrorMath.CAMERA_FOV_DEG
	camera.Parent = viewport
	viewport.CurrentCamera = camera
	viewport.Parent = gui

	glass.Color = LIVE_GLASS_COLOR
	glass.Material = Enum.Material.SmoothPlastic
	glass.Reflectance = 0
	gui.Parent = glass
	glass:SetAttribute("OpenKartMirrorLive", true)
	glass:SetAttribute("OpenKartMirrorFlip", if FLIP_WITH_NEGATIVE_SIZE then "viewport-negative-width" else "none")

	local live: Live = {
		housing = housing,
		gui = gui,
		viewport = viewport,
		world = world,
		camera = camera,
		trackFolder = trackFolder,
		dynamicFolder = dynamicFolder,
		trackSource = nil,
		trackId = nil,
		job = nil,
		karts = RearViewMirrorMath.newRegistry(),
		flyables = RearViewMirrorMath.newRegistry(),
		trackParts = 0,
	}
	applyLighting(live)
	return live
end

local function destroyKartProxy(_: string, proxy: KartProxy)
	proxy.folder:Destroy()
end

local function destroyFlyProxy(_: string, proxy: FlyProxy)
	proxy.proxy:Destroy()
end

local function setStaticGlass(housing: Housing)
	local glass = housing.glass
	if glass.Parent == nil then
		return
	end
	glass.Color = STATIC_GLASS_COLOR
	glass.Material = Enum.Material.Metal
	glass.Reflectance = 0.35
	glass:SetAttribute("OpenKartMirrorLive", false)
	glass:SetAttribute("OpenKartMirrorTrackParts", 0)
	glass:SetAttribute("OpenKartMirrorKartProxies", 0)
	glass:SetAttribute("OpenKartMirrorFlyProxies", 0)
end

local function teardownLive(ctrl: Controller)
	local live = ctrl.live
	if live == nil then
		return
	end
	ctrl.live = nil
	live.job = nil
	RearViewMirrorMath.clear(live.karts, destroyKartProxy)
	RearViewMirrorMath.clear(live.flyables, destroyFlyProxy)
	live.gui:Destroy() -- viewport, WorldModel, camera and every cloned proxy go with it
	setStaticGlass(live.housing)
	RearViewMirrorMath.resetThrottle(ctrl.throttle)
end

-- Starts (or restarts) the one-time track proxy: collect candidates now, clone them a slice per frame.
local function beginTrackBuild(live: Live, track: Instance?)
	live.job = nil
	live.trackFolder:ClearAllChildren()
	live.trackParts = 0
	live.trackSource = track
	applyLighting(live)
	if track == nil then
		return
	end
	local candidates: { BasePart } = {}
	local function consider(inst: Instance)
		if inst:IsA("BasePart") then
			local size = inst.Size
			if
				RearViewMirrorMath.keepTrackPart(inst.Transparency, math.max(size.X, size.Y, size.Z), false)
				and not inst:IsA("Terrain")
			then
				table.insert(candidates, inst)
			end
		end
	end
	for _, child in track:GetChildren() do
		if not TRACK_SKIP_CHILDREN[child.Name] then
			consider(child)
			for _, desc in child:GetDescendants() do
				consider(desc)
			end
		end
	end
	live.job = { source = track, candidates = candidates, index = 1, cloned = 0, folder = live.trackFolder }
end

local function stepTrackBuild(live: Live)
	local job = live.job
	if job == nil then
		return
	end
	local last = math.min(job.index + RearViewMirrorMath.BUILD_PARTS_PER_SLICE - 1, #job.candidates)
	for i = job.index, last do
		if job.cloned >= RearViewMirrorMath.MAX_TRACK_PARTS then
			job.index = #job.candidates + 1
			break
		end
		local src = job.candidates[i]
		if src.Parent ~= nil then
			makeProxy(src).Parent = job.folder
			job.cloned += 1
		end
	end
	job.index = math.max(job.index, last + 1)
	live.trackParts = job.cloned
	if job.index > #job.candidates then
		live.job = nil
	end
end

local function buildKartProxy(live: Live, visual: any): KartProxy
	local folder = Instance.new("Folder")
	folder.Name = "KartProxy"
	folder.Parent = live.dynamicFolder
	local out: { { src: BasePart, proxy: BasePart } } = {}
	local function add(src: BasePart)
		if src.Transparency >= 0.99 or src:GetAttribute("OpenKartMirrorPart") == true then
			return
		end
		local proxy = makeProxy(src)
		proxy.Parent = folder
		table.insert(out, { src = src, proxy = proxy })
	end
	for _, sp in visual.staticParts do
		add(sp.part)
	end
	for _, w in visual.wheels do
		add(w.part)
	end
	return { pairs = out, folder = folder }
end

local function syncProxyPose(src: BasePart, proxy: BasePart)
	proxy.CFrame = src.CFrame
	local size = src.Size
	if proxy.Size ~= size then
		proxy.Size = size
	end
end

local function refreshProxies(
	live: Live,
	mirrorPos: Vector3,
	back: RearViewMirrorMath.Vec3,
	remoteVisuals: { [string]: any },
	flyableInstances: { [number]: any }
)
	local wantedKarts: { [string]: boolean } = {}
	for id, visual in remoteVisuals do
		local model: Model? = visual.model
		if model ~= nil and model.Parent ~= nil and visual.originCf ~= nil then
			local rel = toVec(visual.originCf.Position - mirrorPos)
			if RearViewMirrorMath.inRange(rel, back, live.karts.entries[id] ~= nil) then
				wantedKarts[id] = true
			end
		end
	end
	RearViewMirrorMath.sync(live.karts, wantedKarts, function(id)
		return buildKartProxy(live, remoteVisuals[id])
	end, destroyKartProxy)
	for id, proxy in live.karts.entries do
		for _, pair in proxy.pairs do
			syncProxyPose(pair.src, pair.proxy)
		end
		-- A source kart that was hidden (rescued, finished) disappears from the mirror too.
		local visual = remoteVisuals[id]
		proxy.folder.Parent = if visual ~= nil and visual.model.Parent ~= nil then live.dynamicFolder else nil
	end

	local wantedFly: { [string]: boolean } = {}
	for id, vis in flyableInstances do
		local subpart: BasePart? = vis.subpart
		if subpart ~= nil and subpart.Parent ~= nil then
			local key = tostring(id)
			if
				RearViewMirrorMath.inRange(toVec(subpart.Position - mirrorPos), back, live.flyables.entries[key] ~= nil)
			then
				wantedFly[key] = true
			end
		end
	end
	RearViewMirrorMath.sync(live.flyables, wantedFly, function(key)
		local vis = flyableInstances[tonumber(key) :: number]
		if vis == nil or vis.subpart == nil then
			return nil
		end
		local proxy = makeProxy(vis.subpart)
		proxy.Parent = live.dynamicFolder
		return { src = vis.subpart, proxy = proxy }
	end, destroyFlyProxy)
	for _, fly in live.flyables.entries do
		syncProxyPose(fly.src, fly.proxy)
	end

	local glass = live.housing.glass
	glass:SetAttribute("OpenKartMirrorTrackParts", live.trackParts)
	glass:SetAttribute("OpenKartMirrorKartProxies", live.karts.count)
	glass:SetAttribute("OpenKartMirrorFlyProxies", live.flyables.count)
end

-- One call per render frame, after the kart visuals were posed. `mode` is the persisted setting; `localVisual` the
-- local kart's VisualKart (nil while there is none); `remoteVisuals` the other karts; `flyableInstances`
-- FlyablePresentation's live projectiles.
function RearViewMirror.update(
	ctrl: Controller,
	dt: number,
	mode: RearViewMirrorRules.Mode,
	localVisual: any?,
	remoteVisuals: { [string]: any },
	flyableInstances: { [number]: any }
)
	local housing: Housing? = if localVisual ~= nil then localVisual.mirror else nil
	local wantLive = housing ~= nil
		and housing.glass:IsDescendantOf(Workspace)
		and housing.glass.Transparency < 0.99
		and RearViewMirrorRules.isLiveFeedActive(mode, VRService.VREnabled)
	if not wantLive or housing == nil or localVisual == nil then
		teardownLive(ctrl)
		return
	end
	local existing = ctrl.live
	if existing ~= nil and (existing.housing ~= housing or existing.gui.Parent == nil) then
		teardownLive(ctrl)
		existing = nil
	end
	local live: Live
	if existing == nil then
		live = buildLive(housing)
		ctrl.live = live
		ctrl.liveBuilds += 1
	else
		live = existing
	end

	local cam = Workspace.CurrentCamera
	live.gui.Enabled = cam == nil or (cam.CFrame.Position - housing.glass.Position).Magnitude <= MAX_VIEW_DISTANCE
	if not live.gui.Enabled then
		return
	end

	local track = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	if track ~= live.trackSource or live.trackId ~= TrackEnvironment.getActiveTrackId() then
		if track ~= live.trackSource then
			beginTrackBuild(live, track)
		else
			applyLighting(live)
		end
	end
	stepTrackBuild(live)

	-- The camera follows the chassis every frame (cheap); the proxies refresh at the throttled rate.
	local originCf: CFrame = localVisual.originCf
	local mirrorPos = originCf:PointToWorldSpace(fromVec(housing.mount.pos))
	local basis = RearViewMirrorMath.rearCameraBasis(toVec(originCf.LookVector), toVec(originCf.UpVector))
	live.camera.CFrame = CFrame.fromMatrix(mirrorPos, fromVec(basis.right), fromVec(basis.up), fromVec(basis.back))

	if RearViewMirrorMath.advance(ctrl.throttle, dt) then
		refreshProxies(live, mirrorPos, basis.look, remoteVisuals, flyableInstances)
	end
end

function RearViewMirror.destroy(ctrl: Controller)
	teardownLive(ctrl)
end

return RearViewMirror
