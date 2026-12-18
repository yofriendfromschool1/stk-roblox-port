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

local AddonVisualEffects = {}

local scrollers: { Scroller } = {}
local runtimeLights: { { pos: Vector3, light: PointLight } } = {}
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
	local scroller: Scroller = { plan = plan, guis = {}, labels = {}, assigned = false, part = part }
	local longestStuds = math.max(size.X, size.Y, size.Z)
	for _, faceName in plan.faces do
		local gui = Instance.new("SurfaceGui")
		gui.Name = "OpenKartUvScroll"
		gui.Face = FACE_IDS[faceName] or Enum.NormalId.Front
		gui.SizingMode = Enum.SurfaceGuiSizingMode.PixelsPerStud
		gui.PixelsPerStud = math.clamp(1024 / math.max(longestStuds, 1), 4, 50)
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
end

local function watch(model: Instance)
	if watchedConnection ~= nil then
		watchedConnection:Disconnect()
	end
	table.clear(scrollers)
	for _, rl in ipairs(runtimeLights) do
		if rl.light.Parent ~= nil then
			rl.light:Destroy()
		end
	end
	table.clear(runtimeLights)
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
			table.clear(scrollers)
			for _, rl in ipairs(runtimeLights) do
				if rl.light.Parent ~= nil then
					rl.light:Destroy()
				end
			end
			table.clear(runtimeLights)
		end
		if #scrollers > 0 then
			step(os.clock())
		end
	end)
end

return AddonVisualEffects
