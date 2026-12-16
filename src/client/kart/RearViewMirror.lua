--!strict
-- src/client/kart/RearViewMirror.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "Rear-view mirror"); STK 1.5 has no mirror. A small floating VR rear-view glass,
-- built only on the LOCAL VR player's client:
--   * the glass is an invisible client-created Part in a client-only Workspace folder (never replicated, never built
--     for a flat-screen player, no housing, no stalk, no kart part);
--   * its SurfaceGui lives in LocalPlayer.PlayerGui (a SurfaceGui parented under Workspace or Camera would stop its
--     ViewportFrame from rendering) with Adornee = the glass, LightInfluence 0 and a 320 x 112 FixedSize canvas;
--   * the ViewportFrame gets an explicit rear-facing Camera and bright lighting; its WorldModel holds a capped subset
--     of the largest (road / driveline) track parts plus throttled proxies of the karts and projectiles within
--     RearViewMirrorMath.PROXY_RANGE studs behind the player. Proxies are cloned a slice per frame so a Quest 2 never
--     freezes on join, and destroying the controller's SurfaceGui + glass leaves nothing behind.

local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RearViewMirrorMath = require(Shared.kart.RearViewMirrorMath)
local RearViewMirrorRules = require(Shared.kart.RearViewMirrorRules)
local TrackRegistry = require(Shared.track.TrackRegistry)
local TrackEnvironment = require("../TrackEnvironment")

local RearViewMirror = {}

-- The picture is flipped left-right by drawing the ViewportFrame with a negative width (see divergences.md).
local FLIP_WITH_NEGATIVE_SIZE = true
local CANVAS_SIZE = Vector2.new(RearViewMirrorRules.CANVAS_WIDTH, RearViewMirrorRules.CANVAS_HEIGHT)
local FALLBACK_BACKGROUND = Color3.fromRGB(135, 185, 235)
local CONTAINER_NAME = "OpenKartLocalVrMirror"
local GUI_NAME = "OpenKartRearViewMirror"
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

-- Live feed ----------------------------------------------------------------------------------------------------------

type KartProxy = { pairs: { { src: BasePart, proxy: BasePart } }, folder: Folder }
type FlyProxy = { src: BasePart, proxy: BasePart }

type BuildJob = {
	source: Instance,
	children: { Instance }, -- top-level track children still to scan
	childIndex: number,
	candidates: { BasePart },
	sizes: { number },
	order: { number }?, -- set when scanning is done: candidate indices, biggest first, capped
	index: number,
	cloned: number,
	folder: Folder,
}

type Live = {
	container: Folder,
	glass: Part,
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
	headScale: number,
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
	-- Bright, flat lighting so the small feed is never dark or blank whatever the track's own ambient is.
	vp.Ambient = Lighting.Ambient:Lerp(Color3.new(1, 1, 1), 0.55)
	vp.LightColor = Color3.new(1, 1, 1):Lerp(Lighting.ColorShift_Top, 0.2)
	vp.LightDirection = -Lighting:GetSunDirection()
	live.trackId = TrackEnvironment.getActiveTrackId()
end

local function buildLive(headScale: number): Live?
	local playerGui = Players.LocalPlayer and Players.LocalPlayer:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return nil
	end
	local container = Instance.new("Folder")
	container.Name = CONTAINER_NAME
	local glass = Instance.new("Part")
	glass.Name = "MirrorGlass"
	glass.Size = Vector3.new(RearViewMirrorRules.GLASS_WIDTH, RearViewMirrorRules.GLASS_HEIGHT, 0.01)
	glass.Transparency = 1 -- only its SurfaceGui is drawn
	glass.Anchored = true
	glass.CanCollide = false
	glass.CanTouch = false
	glass.CanQuery = false
	glass.CastShadow = false
	glass.Massless = true
	glass.Parent = container
	container.Parent = Workspace -- created by this client only: never replicated

	-- Parented to PlayerGui: a SurfaceGui under Workspace / Camera does not render its ViewportFrame children.
	local gui = Instance.new("SurfaceGui")
	gui.Name = GUI_NAME
	gui.Face = Enum.NormalId.Front
	gui.LightInfluence = 0
	gui.AlwaysOnTop = true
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
	viewport.CurrentCamera = camera -- explicit: the feed never falls back to the player's own camera
	viewport.Parent = gui
	gui.Parent = playerGui
	glass:SetAttribute("OpenKartMirrorLive", true)
	glass:SetAttribute("OpenKartMirrorFlip", if FLIP_WITH_NEGATIVE_SIZE then "viewport-negative-width" else "none")

	local live: Live = {
		container = container,
		glass = glass,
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
		headScale = headScale,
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
	live.container:Destroy()
	RearViewMirrorMath.resetThrottle(ctrl.throttle)
end

-- Starts (or restarts) the one-time track proxy. Nothing is cloned here: the job scans the track a slice per frame,
-- then clones the largest parts (road / driveline first) a slice per frame, up to MAX_TRACK_PARTS.
local function beginTrackBuild(live: Live, track: Instance?)
	live.job = nil
	live.trackFolder:ClearAllChildren()
	live.trackParts = 0
	live.trackSource = track
	applyLighting(live)
	if track == nil then
		return -- the track unloaded: the feed is empty until the next one
	end
	local children: { Instance } = {}
	for _, child in track:GetChildren() do
		if not TRACK_SKIP_CHILDREN[child.Name] then
			table.insert(children, child)
		end
	end
	live.job = {
		source = track,
		children = children,
		childIndex = 1,
		candidates = {},
		sizes = {},
		order = nil,
		index = 1,
		cloned = 0,
		folder = live.trackFolder,
	}
end

local function stepTrackBuild(live: Live)
	local job = live.job
	if job == nil then
		return
	end
	if job.order == nil then
		-- Scan phase: look at a bounded number of instances per frame.
		local budget = RearViewMirrorMath.SCAN_PARTS_PER_SLICE
		while job.childIndex <= #job.children and budget > 0 do
			local child = job.children[job.childIndex]
			job.childIndex += 1
			local function consider(inst: Instance)
				if inst:IsA("BasePart") and not inst:IsA("Terrain") then
					local size = inst.Size
					local largest = math.max(size.X, size.Y, size.Z)
					if RearViewMirrorMath.keepTrackPart(inst.Transparency, largest, false) then
						table.insert(job.candidates, inst)
						table.insert(job.sizes, largest)
					end
				end
			end
			consider(child)
			local descendants = child:GetDescendants()
			budget -= #descendants + 1
			for _, desc in descendants do
				consider(desc)
			end
		end
		if job.childIndex > #job.children then
			job.order = RearViewMirrorMath.pickLargest(job.sizes, RearViewMirrorMath.MAX_TRACK_PARTS)
		end
		return
	end
	-- Clone phase.
	local order = job.order :: { number }
	local last = math.min(job.index + RearViewMirrorMath.BUILD_PARTS_PER_SLICE - 1, #order)
	for i = job.index, last do
		local src = job.candidates[order[i]]
		if src.Parent ~= nil then
			makeProxy(src).Parent = job.folder
			job.cloned += 1
		end
	end
	job.index = last + 1
	live.trackParts = job.cloned
	if job.index > #order then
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
	end, destroyKartProxy, RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH)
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
	end, destroyFlyProxy, RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH)
	for _, fly in live.flyables.entries do
		syncProxyPose(fly.src, fly.proxy)
	end

	local glass = live.glass
	glass:SetAttribute("OpenKartMirrorTrackParts", live.trackParts)
	glass:SetAttribute("OpenKartMirrorKartProxies", live.karts.count)
	glass:SetAttribute("OpenKartMirrorFlyProxies", live.flyables.count)
end

-- One call per render frame, after the kart visuals were posed. `mode` is the persisted setting; `vrActive` whether this
-- client is a VR player (anyone else never gets a mirror); `localVisual` the local kart's VisualKart (nil while there is
-- none); `seatLocal` the driver's eye anchor in that kart's frame; `remoteVisuals` the other karts;
-- `flyableInstances` FlyablePresentation's live projectiles.
function RearViewMirror.update(
	ctrl: Controller,
	dt: number,
	mode: RearViewMirrorRules.Mode,
	vrActive: boolean,
	localVisual: any?,
	seatLocal: Vector3?,
	headScale: number,
	remoteVisuals: { [string]: any },
	flyableInstances: { [number]: any }
)
	local wanted = RearViewMirrorRules.isLiveFeedActive(mode, vrActive) and localVisual ~= nil and seatLocal ~= nil
	if not wanted or localVisual == nil or seatLocal == nil then
		teardownLive(ctrl)
		return
	end
	local live = ctrl.live
	if live ~= nil and (live.gui.Parent == nil or live.container.Parent == nil) then
		teardownLive(ctrl)
		live = nil
	end
	if live == nil then
		live = buildLive(headScale)
		if live == nil then
			return
		end
		ctrl.live = live
		ctrl.liveBuilds += 1
	end
	local liveFeed = live :: Live
	liveFeed.headScale = headScale

	-- The glass floats in the cockpit, fixed to the kart: above the level gaze, facing the eye.
	local placement = RearViewMirrorRules.floatingPlacement(toVec(seatLocal), headScale)
	local originCf: CFrame = localVisual.originCf
	local localPos = fromVec(placement.pos)
	local mirrorCf = originCf * CFrame.lookAt(localPos, seatLocal, Vector3.yAxis)
	liveFeed.glass.Size = Vector3.new(placement.width, placement.height, 0.01)
	liveFeed.glass.CFrame = mirrorCf

	local track = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	if track ~= liveFeed.trackSource or liveFeed.trackId ~= TrackEnvironment.getActiveTrackId() then
		if track ~= liveFeed.trackSource then
			beginTrackBuild(liveFeed, track)
		else
			applyLighting(liveFeed)
		end
	end
	stepTrackBuild(liveFeed)

	-- The camera follows the chassis every frame (cheap); the proxies refresh at the throttled rate.
	local mirrorPos = mirrorCf.Position
	local basis = RearViewMirrorMath.rearCameraBasis(toVec(originCf.LookVector), toVec(originCf.UpVector))
	liveFeed.camera.CFrame = CFrame.fromMatrix(mirrorPos, fromVec(basis.right), fromVec(basis.up), fromVec(basis.back))

	if RearViewMirrorMath.advance(ctrl.throttle, dt) then
		refreshProxies(liveFeed, mirrorPos, basis.look, remoteVisuals, flyableInstances)
	end
end

function RearViewMirror.destroy(ctrl: Controller)
	teardownLive(ctrl)
end

return RearViewMirror
