--!strict
-- src/client/vr/VRMirrors.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_mirror.cpp:L77-L385: a centre mirror and, optionally, one on each
-- side, each a small rear view on glass in a housing fixed to the cockpit. Strictly visual: looking into one never
-- sets look back. Switched off, they cost nothing.
--
-- Roblox cannot render a second camera or horizontally mirror a ViewportFrame (negative UDim2 sizes fail/clip in
-- ViewportFrame, and ViewportFrame.IsMirrored is RobloxScriptSecurity-locked; docs/divergences.md "VR support").
-- Each glass is a positive-sized ViewportFrame over its own WorldModel holding stand-ins: the largest track parts,
-- a sky-to-horizon backdrop gradient, and the karts and projectiles behind, whose part CFrames are copied from the
-- live parts (no joints run inside a ViewportFrame).

local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RearViewMirrorMath = require(Shared.kart.RearViewMirrorMath)
local TrackRegistry = require(Shared.track.TrackRegistry)
local TrackEnvironment = require("../TrackEnvironment")
local VRCockpitLayout = require(Shared.vr.VRCockpitLayout)
local VRParts = require("./VRParts")

local VRMirrors = {}

-- Negative ViewportFrame sizes break/blank rendering in Roblox; keep positive size (docs/divergences.md).
local FLIP_WITH_NEGATIVE_SIZE = false
local FALLBACK_BACKGROUND = Color3.fromRGB(135, 185, 235)
-- Folders of an active track that hold collision or logic, never visuals.
local TRACK_SKIP_CHILDREN: { [string]: boolean } = {
	Surfaces = true,
	Collision = true,
	Triggers = true,
	Checkpoints = true,
}

-- Picture size per quality (vr_mirror.cpp:L88-L91), wing glasses at their own 0.17 x 0.105 shape.
local CENTRE_CANVAS = { Vector2.new(256, 128), Vector2.new(512, 256), Vector2.new(768, 384) }
local WING_CANVAS = { Vector2.new(192, 119), Vector2.new(320, 198), Vector2.new(480, 296) }
-- Track stand-ins per glass and quality (OpenKart choices: a ViewportFrame redraws every part it holds).
local CENTRE_PARTS = { 900, 1500, 2200 }
local WING_PARTS = { 300, 600, 900 }

type Pair = { src: BasePart, proxy: BasePart }
type KartProxy = { pairs: { Pair }, folder: Folder }

type Glass = {
	which: number,
	part: Part,
	gui: SurfaceGui,
	backdrop: Frame,
	backdropGrad: UIGradient,
	viewport: ViewportFrame,
	camera: Camera,
	trackFolder: Folder,
	dynamicFolder: Folder,
	housing: { Part },
	layout: VRCockpitLayout.Mirror?,
	karts: RearViewMirrorMath.Registry<KartProxy>,
	flyables: RearViewMirrorMath.Registry<Pair>,
	budget: number,
	cloned: number, -- how far down the track order this glass has got
}

type Scan = {
	children: { Instance },
	childIndex: number,
	candidates: { BasePart },
	sizes: { number },
	order: { number }?,
}

export type Mirrors = {
	folder: Folder,
	glasses: { Glass },
	key: string,
	layoutKey: string,
	trackSource: Instance?,
	trackId: string?,
	scan: Scan?,
	frame: number,
}

local function makeProxy(src: BasePart): BasePart
	local proxy = src:Clone()
	for _, child in proxy:GetChildren() do
		if
			not (
				child:IsA("SurfaceAppearance")
				or child:IsA("SpecialMesh")
				or child:IsA("Decal")
				or child:IsA("Texture")
			)
		then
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

local function applyLighting(glass: Glass)
	local vp = glass.viewport
	local env = TrackEnvironment.getActiveEnvironment()
	local sky = if env ~= nil then env.skyColor else nil
	local skyCol = if sky ~= nil then Color3.fromRGB(sky[1], sky[2], sky[3]) else FALLBACK_BACKGROUND
	local horizon = skyCol:Lerp(Color3.new(1, 1, 1), 0.28)
	local ground = skyCol:Lerp(Color3.fromRGB(48, 54, 62), 0.65)
	glass.backdrop.BackgroundColor3 = Color3.new(1, 1, 1)
	glass.backdropGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, skyCol),
		ColorSequenceKeypoint.new(0.52, horizon),
		ColorSequenceKeypoint.new(0.58, ground),
		ColorSequenceKeypoint.new(1, ground:Lerp(Color3.new(0, 0, 0), 0.25)),
	})
	vp.BackgroundColor3 = skyCol
	vp.Ambient = Lighting.Ambient:Lerp(Color3.new(1, 1, 1), 0.55)
	vp.LightColor = Color3.new(1, 1, 1):Lerp(Lighting.ColorShift_Top, 0.2)
	vp.LightDirection = -Lighting:GetSunDirection()
end

local function buildGlass(folder: Folder, playerGui: Instance, which: number, quality: number): Glass
	local centre = which == VRCockpitLayout.CENTRE
	local canvas = (if centre then CENTRE_CANVAS else WING_CANVAS)[quality + 1]
	local part = VRParts.new(folder, "Glass" .. which)
	part.Transparency = 1
	-- In PlayerGui: a SurfaceGui under Workspace does not render its ViewportFrame.
	local gui = Instance.new("SurfaceGui")
	gui.Name = "OpenKartVrMirror" .. which
	gui.Adornee = part
	gui.Face = Enum.NormalId.Front
	gui.LightInfluence = 0
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = canvas
	gui.ClipsDescendants = true
	gui.ResetOnSpawn = false

	-- Sky-to-horizon backdrop behind the transparent ViewportFrame (Sky instances do not render inside ViewportFrame).
	local backdrop = Instance.new("Frame")
	backdrop.Name = "SkyBackdrop"
	backdrop.Size = UDim2.fromScale(1, 1)
	backdrop.BorderSizePixel = 0
	backdrop.ZIndex = 1
	backdrop.Parent = gui
	local backdropGrad = Instance.new("UIGradient")
	backdropGrad.Rotation = 90
	backdropGrad.Parent = backdrop

	local viewport = Instance.new("ViewportFrame")
	viewport.Name = "Feed"
	viewport.BorderSizePixel = 0
	viewport.BackgroundTransparency = 1
	viewport.ZIndex = 2
	if FLIP_WITH_NEGATIVE_SIZE then
		viewport.Size = UDim2.fromScale(-1, 1)
		viewport.Position = UDim2.fromScale(1, 0)
	else
		viewport.Size = UDim2.fromScale(1, 1)
	end
	local world = Instance.new("WorldModel")
	world.Parent = viewport
	local trackFolder = Instance.new("Folder")
	trackFolder.Name = "Track"
	trackFolder.Parent = world
	local dynamicFolder = Instance.new("Folder")
	dynamicFolder.Name = "Dynamic"
	dynamicFolder.Parent = world
	local camera = Instance.new("Camera")
	camera.Parent = viewport
	viewport.CurrentCamera = camera
	viewport.Parent = gui
	gui.Parent = playerGui

	local glass: Glass = {
		which = which,
		part = part,
		gui = gui,
		backdrop = backdrop,
		backdropGrad = backdropGrad,
		viewport = viewport,
		camera = camera,
		trackFolder = trackFolder,
		dynamicFolder = dynamicFolder,
		housing = {},
		layout = nil,
		karts = RearViewMirrorMath.newRegistry(),
		flyables = RearViewMirrorMath.newRegistry(),
		budget = (if centre then CENTRE_PARTS else WING_PARTS)[quality + 1],
		cloned = 0,
	}
	applyLighting(glass)
	return glass
end

local function destroyKartProxy(_: string, proxy: KartProxy)
	proxy.folder:Destroy()
end

local function destroyFlyProxy(_: string, proxy: Pair)
	proxy.proxy:Destroy()
end

function VRMirrors.destroy(mirrors: Mirrors)
	for _, glass in mirrors.glasses do
		RearViewMirrorMath.clear(glass.karts, destroyKartProxy)
		RearViewMirrorMath.clear(glass.flyables, destroyFlyProxy)
		glass.gui:Destroy() -- viewport, WorldModel, camera and every stand-in go with it
	end
	table.clear(mirrors.glasses)
	mirrors.scan = nil
	mirrors.folder:Destroy()
end

local function create(count: number, quality: number): Mirrors?
	local player = Players.LocalPlayer
	local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return nil
	end
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartVrMirrors"
	folder.Parent = Workspace
	local glasses = {}
	for which = 1, count do
		table.insert(glasses, buildGlass(folder, playerGui, which, quality))
	end
	return {
		folder = folder,
		glasses = glasses,
		key = "",
		layoutKey = "",
		trackSource = nil,
		trackId = nil,
		scan = nil,
		frame = 0,
	}
end

local function beginScan(mirrors: Mirrors, track: Instance?)
	mirrors.trackSource = track
	mirrors.scan = nil
	for _, glass in mirrors.glasses do
		glass.trackFolder:ClearAllChildren()
		glass.cloned = 0
		applyLighting(glass)
	end
	if track == nil then
		return
	end
	local children: { Instance } = {}
	for _, child in track:GetChildren() do
		if not TRACK_SKIP_CHILDREN[child.Name] then
			table.insert(children, child)
		end
	end
	mirrors.scan = { children = children, childIndex = 1, candidates = {}, sizes = {}, order = nil }
end

-- A slice per frame: first pick the biggest parts (road / driveline first), then clone them into each glass.
local function stepScan(mirrors: Mirrors)
	local scan = mirrors.scan
	if scan == nil then
		return
	end
	local order = scan.order
	if order == nil then
		local budget = RearViewMirrorMath.SCAN_PARTS_PER_SLICE
		while scan.childIndex <= #scan.children and budget > 0 do
			local child = scan.children[scan.childIndex]
			scan.childIndex += 1
			local function consider(inst: Instance)
				if inst:IsA("BasePart") and not inst:IsA("Terrain") then
					local size = inst.Size
					local largest = math.max(size.X, size.Y, size.Z)
					if RearViewMirrorMath.keepTrackPart(inst.Transparency, largest, false) then
						table.insert(scan.candidates, inst)
						table.insert(scan.sizes, largest)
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
		if scan.childIndex > #scan.children then
			scan.order = RearViewMirrorMath.pickLargest(scan.sizes, RearViewMirrorMath.MAX_TRACK_PARTS)
		end
		return
	end
	local budget = RearViewMirrorMath.BUILD_PARTS_PER_SLICE
	for _, glass in mirrors.glasses do
		local last = math.min(glass.cloned + budget, #order, glass.budget)
		for i = glass.cloned + 1, last do
			local src = scan.candidates[order[i]]
			if src.Parent ~= nil then
				makeProxy(src).Parent = glass.trackFolder
			end
		end
		budget -= math.max(0, last - glass.cloned)
		glass.cloned = math.max(glass.cloned, last)
		if budget <= 0 then
			break
		end
	end
end

local function kartProxy(folder: Folder, visual: any): KartProxy
	local model = Instance.new("Folder")
	model.Name = "Kart"
	model.Parent = folder
	local pairs_: { Pair } = {}
	local function add(src: BasePart)
		if src.Transparency >= 0.99 then
			return
		end
		local proxy = makeProxy(src)
		proxy.Parent = model
		table.insert(pairs_, { src = src, proxy = proxy })
	end
	for _, sp in visual.staticParts do
		add(sp.part)
	end
	for _, w in visual.wheels do
		add(w.part)
	end
	return { pairs = pairs_, folder = model }
end

local function sync(pair: Pair)
	pair.proxy.CFrame = pair.src.CFrame
	if pair.proxy.Size ~= pair.src.Size then
		pair.proxy.Size = pair.src.Size
	end
	if pair.proxy.Transparency ~= pair.src.Transparency then
		pair.proxy.Transparency = pair.src.Transparency
	end
	if pair.proxy.Color ~= pair.src.Color then
		pair.proxy.Color = pair.src.Color
	end
end

local function refresh(
	glass: Glass,
	cameraPos: Vector3,
	back: Vector3,
	localKart: any,
	remoteVisuals: { [string]: any },
	flyableInstances: { [number]: any }
)
	local backVec = { x = back.X, y = back.Y, z = back.Z }
	local function inRange(at: Vector3, active: boolean): boolean
		local rel = at - cameraPos
		return RearViewMirrorMath.inRange({ x = rel.X, y = rel.Y, z = rel.Z }, backVec, active)
	end
	local wanted: { [string]: boolean } = {}
	for id, visual in remoteVisuals do
		local model: Model? = visual.model
		if model ~= nil and model.Parent ~= nil and visual.originCf ~= nil then
			if inRange(visual.originCf.Position, glass.karts.entries[id] ~= nil) then
				wanted[id] = true
			end
		end
	end
	-- the side cameras sit at the kart's flanks and see its own rear wheels and bodywork
	if glass.which ~= VRCockpitLayout.CENTRE and localKart ~= nil then
		wanted["@self"] = true
	end
	RearViewMirrorMath.sync(glass.karts, wanted, function(id)
		return kartProxy(glass.dynamicFolder, if id == "@self" then localKart else remoteVisuals[id])
	end, destroyKartProxy, RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH)
	for _, proxy in glass.karts.entries do
		for _, pair in proxy.pairs do
			sync(pair)
		end
	end

	local wantedFly: { [string]: boolean } = {}
	for id, vis in flyableInstances do
		local subpart: BasePart? = vis.subpart
		local key = tostring(id)
		if
			subpart ~= nil
			and subpart.Parent ~= nil
			and inRange(subpart.Position, glass.flyables.entries[key] ~= nil)
		then
			wantedFly[key] = true
		end
	end
	RearViewMirrorMath.sync(glass.flyables, wantedFly, function(key)
		local vis = flyableInstances[tonumber(key) :: number]
		if vis == nil or vis.subpart == nil then
			return nil
		end
		local proxy = makeProxy(vis.subpart)
		proxy.Parent = glass.dynamicFolder
		return { src = vis.subpart, proxy = proxy }
	end, destroyFlyProxy, RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH)
	for _, pair in glass.flyables.entries do
		sync(pair)
	end
end

export type Input = {
	mode: number, -- "Mirrors": 0 off, 1 centre, 2 centre + side
	quality: number,
	rate: number, -- 0 every frame, 1 half rate, 2 alternating
	layout: VRCockpitLayout.MirrorOptions,
	origin: CFrame,
	localKart: any,
	remoteVisuals: { [string]: any },
	flyableInstances: { [number]: any },
}

-- One call per render frame, after the karts were posed. Returns the live mirrors (nil when off).
function VRMirrors.update(mirrors: Mirrors?, input: Input?): Mirrors?
	if input == nil or input.mode <= 0 then
		if mirrors ~= nil then
			VRMirrors.destroy(mirrors)
		end
		return nil
	end
	local count = if input.mode == 1 then 1 else 3
	local quality = math.clamp(input.quality, 0, 2)
	local key = count .. "," .. quality
	local o = input.layout
	if mirrors ~= nil and (mirrors.key ~= key or mirrors.folder.Parent == nil) then
		VRMirrors.destroy(mirrors)
		mirrors = nil
	end
	if mirrors == nil then
		mirrors = create(count, quality)
		if mirrors == nil then
			return nil
		end
		mirrors.key = key
	end
	local live = mirrors :: Mirrors

	local layoutKey = string.format(
		"%.3f,%.3f,%.3f|%.3f|%.3f|%.1f|%.2f|%.2f",
		o.eye.x,
		o.eye.y,
		o.eye.z,
		o.k,
		o.height,
		o.tilt,
		o.kartWidth,
		o.kartLength
	)
	if layoutKey ~= live.layoutKey then
		live.layoutKey = layoutKey
		for _, glass in live.glasses do
			local layout = VRCockpitLayout.mirror(glass.which, o)
			glass.layout = layout
			glass.part.Size = Vector3.new(layout.glass.width, layout.glass.height, 0.002)
			glass.camera.FieldOfView = math.clamp(layout.fovDeg, 1, 120)
			for i, b in layout.housing do
				local existing: Part? = glass.housing[i]
				local part: Part = existing or VRParts.new(live.folder, "Housing" .. glass.which .. "_" .. i, b.color)
				glass.housing[i] = part
				part.Size = VRParts.vec(b.size)
			end
		end
	end

	local track = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	local trackId = TrackEnvironment.getActiveTrackId()
	if track ~= live.trackSource or trackId ~= live.trackId then
		live.trackId = trackId
		beginScan(live, track)
	end
	stepScan(live)

	live.frame += 1
	local parts: { BasePart } = {}
	local cframes: { CFrame } = {}
	for _, glass in live.glasses do
		local layout = glass.layout :: VRCockpitLayout.Mirror
		table.insert(parts, glass.part)
		table.insert(cframes, input.origin * VRParts.planeCFrame(layout.glass))
		for i, b in layout.housing do
			table.insert(parts, glass.housing[i])
			table.insert(cframes, input.origin * VRParts.boxCFrame(b))
		end

		local due = true
		if input.rate == 1 then
			due = live.frame % 2 == 0
		elseif input.rate == 2 and glass.which ~= VRCockpitLayout.CENTRE then
			due = live.frame % 2 == glass.which - VRCockpitLayout.LEFT
		end
		if due then
			local pos = input.origin:PointToWorldSpace(VRParts.vec(layout.cameraPos))
			local dir = input.origin:VectorToWorldSpace(VRParts.vec(layout.cameraDir))
			glass.camera.CFrame = CFrame.lookAt(pos, pos + dir, input.origin.UpVector)
			refresh(glass, pos, dir, input.localKart, input.remoteVisuals, input.flyableInstances)
		end
	end
	Workspace:BulkMoveTo(parts, cframes, Enum.BulkMoveMode.FireCFrameChanged)
	return live
end

return VRMirrors
