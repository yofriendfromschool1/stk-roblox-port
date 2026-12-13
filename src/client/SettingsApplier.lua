--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/options/options_screen_video.cpp:L606-L637 &
-- src/states_screens/dialogs/custom_video_settings.cpp:L180-L260 (STK 1.5)
-- Applies UserSettings on this client only. The place's own Lighting properties and effects are
-- adopted and overridden locally (client writes never replicate); see docs/decisions.md §16.

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local TrackEnvironment = require("./TrackEnvironment")
local WeatherParticles = require("./WeatherParticles")
local TrackRegistry = require(Shared.track.TrackRegistry)

local SettingsApplier = {}

local CLIENT_PREFIX = "OpenKartClient"

-- Roblox ShadowSoftness stands in for STK shadow-map resolution / PCSS (docs/divergences.md).
-- 0.2 is the place's authored value.
local SHADOW_SOFTNESS: { [number]: number } = { [1] = 0.35, [2] = 0.2, [3] = 0.1, [4] = 0.6 }
-- Environment light scales used when STK "degraded IBL" is selected
local DEGRADED_SPECULAR_SCALE = 0.0
local DEGRADED_DIFFUSE_FACTOR = 0.5

local ORIG_SPECULAR = "OpenKartOrigSpecularScale"
local ORIG_DIFFUSE = "OpenKartOrigDiffuseScale"
local ORIG_DENSITY = "OpenKartOrigDensity"
local ORIG_OFFSET = "OpenKartOrigOffset"
local ORIG_HAZE = "OpenKartOrigHaze"
local ORIG_GLARE = "OpenKartOrigGlare"

-- Returns the place's own instance of a class, creating a client-owned one only if it has none
local function adoptLightingChild(className: string, fallbackName: string): (Instance, boolean)
	for _, child in Lighting:GetChildren() do
		if child.ClassName == className and string.sub(child.Name, 1, #CLIENT_PREFIX) ~= CLIENT_PREFIX then
			return child, false
		end
	end
	local name = CLIENT_PREFIX .. fallbackName
	local existing = Lighting:FindFirstChild(name)
	if existing and existing.ClassName == className then
		return existing, false
	end
	local created = Instance.new(className :: any) :: Instance
	created.Name = name
	created.Parent = Lighting
	return created, true
end

-- Remembers the authored value the first time an instance is touched
local function original(inst: Instance, attribute: string, current: number): number
	local stored = inst:GetAttribute(attribute)
	if typeof(stored) == "number" then
		return stored
	end
	inst:SetAttribute(attribute, current)
	return current
end

function SettingsApplier.applyLighting(graphics: SettingsSchema.GraphicsSettings): ()
	local bloom = adoptLightingChild("BloomEffect", "Bloom") :: BloomEffect
	bloom.Intensity = 0.65
	bloom.Size = 24
	bloom.Threshold = 0.95
	bloom.Enabled = graphics.bloom

	local sunRays = adoptLightingChild("SunRaysEffect", "SunRays") :: SunRaysEffect
	sunRays.Intensity = 0.25
	sunRays.Spread = 0.65
	sunRays.Enabled = graphics.lightShaft
	TrackEnvironment.refreshPostFx()

	local dof = adoptLightingChild("DepthOfFieldEffect", "DepthOfField") :: DepthOfFieldEffect
	dof.FocusDistance = 28
	dof.InFocusRadius = 38
	dof.FarIntensity = 0.45
	dof.NearIntensity = 0
	dof.Enabled = graphics.depthOfField

	local colorCorrection = adoptLightingChild("ColorCorrectionEffect", "ColorCorrection") :: ColorCorrectionEffect
	colorCorrection.Brightness = 0.05
	colorCorrection.Contrast = 0.18
	colorCorrection.Saturation = 0.25
	colorCorrection.TintColor = Color3.fromRGB(255, 246, 230)
	colorCorrection.Enabled = graphics.dynamicLights

	local atmosphereInst, created = adoptLightingChild("Atmosphere", "Atmosphere")
	local atmosphere = atmosphereInst :: Atmosphere
	if created then
		atmosphere.Density = 0.3
		atmosphere.Offset = 0.25
	end
	local density = original(atmosphere, ORIG_DENSITY, atmosphere.Density)
	local offset = original(atmosphere, ORIG_OFFSET, atmosphere.Offset)
	local haze = original(atmosphere, ORIG_HAZE, atmosphere.Haze)
	local glare = original(atmosphere, ORIG_GLARE, atmosphere.Glare)
	atmosphere.Density = if graphics.lightScatter then density else 0
	atmosphere.Offset = if graphics.lightScatter then offset else 0
	atmosphere.Haze = if graphics.lightScatter then haze else 0
	atmosphere.Glare = if graphics.lightScatter then glare else 0
	TrackEnvironment.setLightScatter(graphics.lightScatter)

	local specular = original(Lighting, ORIG_SPECULAR, Lighting.EnvironmentSpecularScale)
	local diffuse = original(Lighting, ORIG_DIFFUSE, Lighting.EnvironmentDiffuseScale)
	Lighting.EnvironmentSpecularScale = if graphics.ibl then specular else DEGRADED_SPECULAR_SCALE
	Lighting.EnvironmentDiffuseScale = if graphics.ibl then diffuse else diffuse * DEGRADED_DIFFUSE_FACTOR

	Lighting.GlobalShadows = graphics.shadows > 0
	TrackEnvironment.setShadows(graphics.shadows > 0)
	WeatherParticles.setParticlesLevel(graphics.particles)
	local softness = SHADOW_SOFTNESS[graphics.shadows]
	if softness ~= nil then
		Lighting.ShadowSoftness = softness
	end
end

local currentGeometryDetail = 5
local watchedProps: Instance? = nil
local watchedConnection: RBXScriptConnection? = nil
local reapplyQueued = false
local trackWatcher: RBXScriptConnection? = nil

local function cullProps(propsFolder: Instance): ()
	-- A prop instance is several submesh parts: size the group, so no tree loses half its leaves
	local groupSize: { [string]: number } = {}
	local parts: { BasePart } = {}
	for _, desc in propsFolder:GetDescendants() do
		if desc:IsA("BasePart") then
			table.insert(parts, desc)
			local key = SettingsSchema.getPropGroupKey(desc.Name)
			groupSize[key] = math.max(groupSize[key] or 0, desc.Size.Magnitude)
		end
	end
	local threshold = SettingsSchema.getPropCullThresholdStuds(currentGeometryDetail)
	for _, part in parts do
		local size = groupSize[SettingsSchema.getPropGroupKey(part.Name)] or 0
		part.LocalTransparencyModifier = if size >= threshold then 0 else 1
	end
end

local function queueReapply(): ()
	if reapplyQueued then
		return
	end
	reapplyQueued = true
	task.delay(0.25, function()
		reapplyQueued = false
		SettingsApplier.applyTrackDetail(currentGeometryDetail)
	end)
end

function SettingsApplier.applyTrackDetail(geometryDetail: number): ()
	currentGeometryDetail = geometryDetail
	if trackWatcher == nil then
		-- The server clones tracks in at runtime; props can arrive after this call
		trackWatcher = Workspace.ChildAdded:Connect(function(child)
			if child.Name == TrackRegistry.ACTIVE_TRACK_MODEL_NAME then
				queueReapply()
			end
		end)
	end
	local activeTrack = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	if not activeTrack then
		return
	end
	if watchedProps ~= activeTrack then
		if watchedConnection then
			watchedConnection:Disconnect()
		end
		watchedProps = activeTrack
		watchedConnection = activeTrack.DescendantAdded:Connect(function(desc)
			if desc:IsA("BasePart") and desc:FindFirstAncestor("Props") then
				queueReapply()
			end
		end)
	end
	local propsFolder = activeTrack:FindFirstChild("Props")
	if propsFolder then
		cullProps(propsFolder)
	end
end

function SettingsApplier.applyGraphicsToWorkspace(
	settings: SettingsSchema.UserSettings,
	visualKarts: { [string]: any },
	kartPresentationModule: any
): ()
	local graphics = settings.graphics
	SettingsApplier.applyLighting(graphics)
	SettingsApplier.applyTrackDetail(graphics.geometryDetail)
	for _, visual in pairs(visualKarts) do
		kartPresentationModule.applyVisualSettings(visual, graphics)
	end
end

return SettingsApplier
