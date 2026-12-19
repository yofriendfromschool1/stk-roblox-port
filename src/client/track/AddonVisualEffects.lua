--!strict
-- src/client/track/AddonVisualEffects.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/material.cpp (scene.xml <animated-texture dx dy>; STK 1.5)
-- Client-only effects for hydrated add-on visuals. A flat MeshPart tagged `UvScrollU`/`UvScrollV` (addon_sync.py) is
-- hidden locally and shown through two tiled SurfaceGui images that scroll, so a transparent banner (START) stays
-- clear and moves like in STK. Nothing here replicates; parts keep their server-side look for other systems.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local TrackEnvironmentMath = require(Shared.track.TrackEnvironmentMath)
local TrackRegistry = require(Shared.track.TrackRegistry)
local UvScrollPlan = require(Shared.addons.UvScrollPlan)

type Scroller = {
	plan: UvScrollPlan.Plan,
	guis: { SurfaceGui },
	labels: { ImageLabel },
	assigned: boolean,
	part: BasePart,
}

type TextureScroller = {
	texture: Texture,
	proxy: Part,
	baseOffsetU: number,
	baseOffsetV: number,
	speedU: number,
	speedV: number,
	tileStudsU: number,
	tileStudsV: number,
	part: BasePart,
}

type SkyBeam = {
	part: BasePart,
	a0: Attachment,
	a1: Attachment,
	beam: Beam,
	height: number,
}

local AddonVisualEffects = {}

local scrollers: { Scroller } = {}
local texScrollers: { TextureScroller } = {}
local skyBeams: { SkyBeam } = {}
local runtimeLights: { { pos: Vector3, light: PointLight } } = {}
local waterPlaneFolder: Folder? = nil
local LARGE_WATER_TEXTURE_MIN_STUDS = 100.0
local MAX_RUNTIME_EMISSIVE_LIGHTS = 24
local MIN_RUNTIME_LIGHT_SPACING = 20.0
local watchedModel: Instance? = nil
local watchedConnection: RBXScriptConnection? = nil
local started = false

-- AddonService stamps the resolved Image url on the hydrated mesh (SurfaceAppearance.ColorMap is Plugin-only to read
-- and write at runtime, so the url travels as an attribute).
local function textureUrl(part: BasePart): string
	local url = part:GetAttribute("UvScrollImage")
	if type(url) == "string" then
		return url
	end
	return ""
end

local FACE_IDS: { [string]: Enum.NormalId } = {
	Front = Enum.NormalId.Front,
	Back = Enum.NormalId.Back,
	Top = Enum.NormalId.Top,
	Bottom = Enum.NormalId.Bottom,
	Left = Enum.NormalId.Left,
	Right = Enum.NormalId.Right,
}

local function attachEmissiveLight(part: BasePart)
	local isEmissiveAttr = part:GetAttribute("Emissive") == true
	local isAdditiveAttr = part:GetAttribute("Additive") == true
	local matAttr = part:GetAttribute("SurfaceMaterial")
	local texAttr = part:GetAttribute("TextureName")
	local texStr = if type(texAttr) == "string" then string.lower(texAttr) else ""
	local nameStr = string.lower(part.Name)
	local isElectric = string.find(texStr, "electric", 1, true) ~= nil
		or string.find(texStr, "arc", 1, true) ~= nil
		or string.find(nameStr, "electric", 1, true) ~= nil
		or string.find(nameStr, "zap", 1, true) ~= nil
	local isBeam = string.find(texStr, "beam", 1, true) ~= nil or string.find(nameStr, "beam", 1, true) ~= nil
	local isEm, col = TrackEnvironmentMath.isEmissiveMaterialName(if type(matAttr) == "string" then matAttr else nil)
	if not isEm then
		isEm, col = TrackEnvironmentMath.isEmissiveMaterialName(if type(texAttr) == "string" then texAttr else nil)
	end
	if not isEm then
		isEm, col = TrackEnvironmentMath.isEmissiveMaterialName(part.Name)
	end
	if not isEmissiveAttr and not isAdditiveAttr and not isElectric and not isBeam and not isEm then
		return
	end
	if isEmissiveAttr or isAdditiveAttr or isElectric or isBeam then
		part.Material = Enum.Material.Neon
		part.CastShadow = false
	end
	if isBeam and isAdditiveAttr and part:GetAttribute("OpenKartBeamReplaced") ~= true then
		local h = math.max(part.Size.Y, 10)
		local terrain = Workspace:FindFirstChildOfClass("Terrain")
		if terrain ~= nil then
			local a0 = Instance.new("Attachment")
			a0.Name = "OpenKartSkyBeamA0_" .. part.Name
			a0.Parent = terrain
			local a1 = Instance.new("Attachment")
			a1.Name = "OpenKartSkyBeamA1_" .. part.Name
			a1.Parent = terrain
			local beam = Instance.new("Beam")
			beam.Name = "OpenKartSkyBeam_" .. part.Name
			beam.Attachment0 = a0
			beam.Attachment1 = a1
			beam.FaceCamera = true
			beam.LightEmission = 1
			beam.LightInfluence = 0
			beam.Segments = 1
			beam.Width0 = math.clamp(math.max(part.Size.X, 3.0), 3.0, 12.0)
			beam.Width1 = math.clamp(math.max(part.Size.X * 6.0, 18.0), 12.0, 40.0)
			local rAttr, gAttr, bAttr =
				part:GetAttribute("BeamR"), part:GetAttribute("BeamG"), part:GetAttribute("BeamB")
			local beamColor = if type(rAttr) == "number"
					and type(gAttr) == "number"
					and type(bAttr) == "number"
				then Color3.fromRGB(rAttr, gAttr, bAttr)
				else Color3.fromRGB(59, 188, 255)
			beam.Color = ColorSequence.new(beamColor)
			beam.Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 0.08),
				NumberSequenceKeypoint.new(0.55, 0.35),
				NumberSequenceKeypoint.new(1, 0.95),
			})
			beam.Parent = terrain
			part:SetAttribute("OpenKartBeamReplaced", true)
			part.LocalTransparencyModifier = 1
			table.insert(skyBeams, {
				part = part,
				a0 = a0,
				a1 = a1,
				beam = beam,
				height = h,
			})
		end
	end
	if isElectric and part:FindFirstChild("OpenKartElectricSparks") == nil then
		local sparks = Instance.new("ParticleEmitter")
		sparks.Name = "OpenKartElectricSparks"
		sparks.Color = ColorSequence.new(Color3.fromRGB(160, 225, 255), Color3.fromRGB(80, 140, 255))
		sparks.LightEmission = 1
		sparks.LightInfluence = 0
		sparks.Rate = 8
		sparks.Speed = NumberRange.new(2, 6)
		sparks.Lifetime = NumberRange.new(0.2, 0.45)
		sparks.Size = NumberSequence.new(0.35, 0)
		sparks.SpreadAngle = Vector2.new(180, 180)
		sparks.Parent = part
	end
	if not isElectric and not isEm then
		return
	end
	if #runtimeLights >= MAX_RUNTIME_EMISSIVE_LIGHTS then
		return
	end
	if part:FindFirstChild("OpenKartEmissiveLight") ~= nil then
		return
	end
	local pos = part.Position
	for _, existing in ipairs(runtimeLights) do
		if (existing.pos - pos).Magnitude < MIN_RUNTIME_LIGHT_SPACING then
			return
		end
	end
	local rgb = if isElectric then { 120, 200, 255 } else (col or { 255, 135, 55 })
	local pl = Instance.new("PointLight")
	pl.Name = "OpenKartEmissiveLight"
	pl.Color = Color3.fromRGB(rgb[1], rgb[2], rgb[3])
	pl.Brightness = if isElectric then 2.0 else 1.6
	pl.Range = 45
	pl.Shadows = false
	pl.Parent = part
	table.insert(runtimeLights, { pos = pos, light = pl })
end

local function attach(part: BasePart)
	attachEmissiveLight(part)
	local du, dv = part:GetAttribute("UvScrollU"), part:GetAttribute("UvScrollV")
	if type(du) ~= "number" or type(dv) ~= "number" or not part:IsA("MeshPart") then
		return
	end
	local spanU = part:GetAttribute("UvSpanU")
	local spanV = part:GetAttribute("UvSpanV")
	local size = part.Size
	local plan = UvScrollPlan.build(
		{ x = size.X, y = size.Y, z = size.Z },
		if type(spanU) == "number" then spanU else 1,
		if type(spanV) == "number" then spanV else 1,
		du,
		dv
	)
	local url = textureUrl(part)
	if plan == nil or url == "" then
		return
	end
	local longestStuds = math.max(size.X, size.Y, size.Z)
	local hasTop = false
	for _, f in plan.faces do
		if f == "Top" then
			hasTop = true
			break
		end
	end
	if hasTop and longestStuds >= LARGE_WATER_TEXTURE_MIN_STUDS then
		-- Large horizontal scrolling planes (e.g. bridge-on-the-sea ocean tiles > 1000 studs from the bridge)
		-- hide the static MeshPart locally and render a native Roblox Texture on a client-only Block proxy Part:
		-- no SurfaceGui 1000-stud MaxDistance pop-out, no MeshPart static TextureID bleed-through, and clean
		-- in-place UV wrapping across the full ocean surface.
		local sU = if type(spanU) == "number" and math.abs(spanU) > 1e-4 then math.abs(spanU) else 1
		local sV = if type(spanV) == "number" and math.abs(spanV) > 1e-4 then math.abs(spanV) else 1
		local tileStudsU = math.max(size.X / sU, 1)
		local tileStudsV = math.max(size.Z / sV, 1)
		local folder = waterPlaneFolder
		if folder == nil or folder.Parent == nil then
			local f = Instance.new("Folder")
			f.Name = "OpenKartClientWaterPlanes"
			f.Parent = Workspace
			waterPlaneFolder = f
			folder = f
		end
		local proxy = Instance.new("Part")
		proxy.Name = "OpenKartUvScrollPlane"
		proxy.Shape = Enum.PartType.Block
		proxy.Anchored = true
		proxy.CanCollide = false
		proxy.CanQuery = false
		proxy.CanTouch = false
		proxy.CastShadow = false
		proxy.Transparency = 1
		proxy.Size = Vector3.new(size.X, math.max(size.Y, 0.05), size.Z)
		proxy.CFrame = part.CFrame
		proxy.Parent = folder
		local cf = proxy.CFrame
		local corner = cf:PointToWorldSpace(Vector3.new(-size.X * 0.5, 0, -size.Z * 0.5))
		local baseOffsetU = -corner:Dot(cf.RightVector)
		local baseOffsetV = -corner:Dot(-cf.LookVector)
		local tex = Instance.new("Texture")
		tex.Name = "OpenKartUvScrollTex"
		tex.Face = Enum.NormalId.Top
		tex.Texture = url
		tex.StudsPerTileU = tileStudsU
		tex.StudsPerTileV = tileStudsV
		tex.Transparency = part.Transparency
		local now = os.clock()
		tex.OffsetStudsU = UvScrollPlan.textureOffset(baseOffsetU, du, tileStudsU, now)
		tex.OffsetStudsV = UvScrollPlan.textureOffset(baseOffsetV, dv, tileStudsV, now)
		tex.Parent = proxy
		part.LocalTransparencyModifier = 1
		table.insert(texScrollers, {
			texture = tex,
			proxy = proxy,
			baseOffsetU = baseOffsetU,
			baseOffsetV = baseOffsetV,
			speedU = du,
			speedV = dv,
			tileStudsU = tileStudsU,
			tileStudsV = tileStudsV,
			part = part :: BasePart,
		})
		return
	end
	local scroller: Scroller = { plan = plan, guis = {}, labels = {}, assigned = false, part = part }
	for _, faceName in plan.faces do
		local gui = Instance.new("SurfaceGui")
		gui.Name = "OpenKartUvScroll"
		gui.Face = FACE_IDS[faceName] or Enum.NormalId.Front
		gui.SizingMode = Enum.SurfaceGuiSizingMode.PixelsPerStud
		gui.PixelsPerStud = math.clamp(1024 / math.max(longestStuds, 1), 4, 50)
		gui.MaxDistance = 0
		gui.LightInfluence = 0
		gui.Brightness = 1.25
		gui.ClipsDescendants = true
		gui.Adornee = part
		local frame = Instance.new("Frame")
		frame.BackgroundTransparency = 1
		frame.Size = UDim2.fromScale(1, 1)
		frame.ClipsDescendants = true
		frame.Parent = gui
		local label = Instance.new("ImageLabel")
		label.BackgroundTransparency = 1
		label.Image = url
		label.ScaleType = Enum.ScaleType.Tile
		label.Size = UDim2.fromScale(3, 3)
		label.Parent = frame
		gui.Parent = part
		table.insert(scroller.guis, gui)
		table.insert(scroller.labels, label)
	end
	-- Local-only: other clients' and the server's copies are untouched.
	part.LocalTransparencyModifier = 1
	table.insert(scrollers, scroller)
end

local function step(timeSec: number)
	for index = #scrollers, 1, -1 do
		local s = scrollers[index]
		if s.part.Parent == nil then
			table.remove(scrollers, index)
			continue
		end
		for i, gui in s.guis do
			local label = s.labels[i]
			local abs = gui.AbsoluteSize
			if abs.X <= 0 or abs.Y <= 0 then
				continue
			end
			-- The gui axis that is physically longer carries the long-axis tiling and speed.
			local xIsLong = abs.X >= abs.Y
			local tilesX = if xIsLong then s.plan.tilesLong else s.plan.tilesShort
			local tilesY = if xIsLong then s.plan.tilesShort else s.plan.tilesLong
			local speedX = if xIsLong then s.plan.speedLong else s.plan.speedShort
			local speedY = if xIsLong then s.plan.speedShort else s.plan.speedLong
			-- Label is 3 frames wide, so one image tile is 1 / (3 * tiles) of the label.
			label.TileSize = UDim2.fromScale(1 / (3 * tilesX), 1 / (3 * tilesY))
			label.Position = UDim2.fromScale(
				UvScrollPlan.labelOffset(speedX, tilesX, timeSec),
				UvScrollPlan.labelOffset(speedY, tilesY, timeSec)
			)
		end
	end
	for index = #texScrollers, 1, -1 do
		local ts = texScrollers[index]
		if ts.part.Parent == nil or ts.proxy.Parent == nil or ts.texture.Parent == nil then
			if ts.proxy.Parent ~= nil then
				ts.proxy:Destroy()
			end
			table.remove(texScrollers, index)
			continue
		end
		ts.texture.OffsetStudsU = UvScrollPlan.textureOffset(ts.baseOffsetU, ts.speedU, ts.tileStudsU, timeSec)
		ts.texture.OffsetStudsV = UvScrollPlan.textureOffset(ts.baseOffsetV, ts.speedV, ts.tileStudsV, timeSec)
	end
	for index = #skyBeams, 1, -1 do
		local sb = skyBeams[index]
		if sb.part.Parent == nil then
			sb.beam:Destroy()
			sb.a0:Destroy()
			sb.a1:Destroy()
			table.remove(skyBeams, index)
			continue
		end
		local cf = sb.part.CFrame
		local up = cf.UpVector
		local halfH = 0.5 * sb.height
		local basePos = cf.Position - up * halfH
		local tipOffset = up * sb.height
		local psY = sb.part:GetAttribute("ParentScaleY")
		if type(psY) == "number" and psY > 1.05 and math.abs(tipOffset.Y) > 1e-3 then
			-- Irrlicht applies non-uniform parentScale=(1, sy, 1) *outside* child rotation,
			-- keeping steep sky beams near vertical instead of pitching 50 deg downrange.
			tipOffset = Vector3.new(tipOffset.X / psY, tipOffset.Y, tipOffset.Z / psY)
		end
		sb.a0.WorldPosition = basePos
		sb.a1.WorldPosition = basePos + tipOffset
	end
end

local function clearEffects()
	if watchedConnection ~= nil then
		watchedConnection:Disconnect()
		watchedConnection = nil
	end
	table.clear(scrollers)
	for _, ts in ipairs(texScrollers) do
		if ts.proxy.Parent ~= nil then
			ts.proxy:Destroy()
		end
		if ts.part.Parent ~= nil then
			ts.part.LocalTransparencyModifier = 0
		end
	end
	table.clear(texScrollers)
	if waterPlaneFolder ~= nil then
		waterPlaneFolder:Destroy()
		waterPlaneFolder = nil
	end
	for _, sb in ipairs(skyBeams) do
		sb.beam:Destroy()
		sb.a0:Destroy()
		sb.a1:Destroy()
	end
	table.clear(skyBeams)
	for _, rl in ipairs(runtimeLights) do
		if rl.light.Parent ~= nil then
			rl.light:Destroy()
		end
	end
	table.clear(runtimeLights)
end

local function watch(model: Instance)
	clearEffects()
	watchedModel = model
	for _, desc in model:GetDescendants() do
		if desc:IsA("BasePart") then
			attach(desc)
		end
	end
	watchedConnection = model.DescendantAdded:Connect(function(desc)
		if desc:IsA("BasePart") then
			attach(desc)
		end
	end)
end

-- Idempotent: call once from the client entry script.
function AddonVisualEffects.start()
	if started then
		return
	end
	started = true
	RunService.RenderStepped:Connect(function()
		local model = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
		if model ~= nil and model ~= watchedModel then
			watch(model)
		elseif model == nil and watchedModel ~= nil then
			watchedModel = nil
			clearEffects()
		end
		if #scrollers > 0 or #texScrollers > 0 or #skyBeams > 0 then
			step(os.clock())
		end
	end)
end

return AddonVisualEffects
