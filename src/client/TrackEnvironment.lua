--!strict
-- src/client/TrackEnvironment.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track.cpp:L2224-L2240, L2419-L2550 (scene.xml <sun>, <sky-box>, fog; STK 1.5)
-- Applies a track's lighting, fog and sky box to this client's Lighting, and restores the place's own
-- authored values when the track has none or the race switches tracks (client writes never replicate).

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local TrackEnvironmentMath = require(Shared.track.TrackEnvironmentMath)
local TrackRegistry = require(Shared.track.TrackRegistry)
local WeatherParticles = require("./WeatherParticles")

local SKY_NAME = "OpenKartTrackSky"
local LIGHTS_FOLDER_NAME = "OpenKartTrackLights"
local LIGHTING_PROPS = {
	"Ambient",
	"OutdoorAmbient",
	"Brightness",
	"ExposureCompensation",
	"ClockTime",
	"GeographicLatitude",
	"ColorShift_Top",
	"ColorShift_Bottom",
	"FogColor",
	"FogStart",
	"FogEnd",
}
local ATMOSPHERE_PROPS = { "Density", "Offset", "Color", "Decay", "Glare", "Haze" }

type Snapshot = {
	lighting: { [string]: any },
	atmosphere: { [string]: any },
	atmosphereInstance: Atmosphere?,
	skies: { Sky },
}

local TrackEnvironment = {}

local baseline: Snapshot? = nil
local activeEnvironment: TrackRegistry.TrackEnvironment? = nil
local activeTrackId: string? = nil
local lightScatterEnabled = true
local shadowsEnabled = false
-- Bloom / SunRays values as SettingsApplier wrote them, captured the first time a track overrides them.
local postFxOriginals: { [string]: number }? = nil
local activePointLightNodes: { { spec: TrackRegistry.PointLightSpec, light: Light } } = {}
local lightCullConn: RBXScriptConnection? = nil
local lastCullAtSec = 0.0

local function rgb(c: { number }): Color3
	return Color3.fromRGB(math.clamp(c[1], 0, 255), math.clamp(c[2], 0, 255), math.clamp(c[3], 0, 255))
end

local function findAtmosphere(): Atmosphere?
	return Lighting:FindFirstChildWhichIsA("Atmosphere")
end

local function ensureBaseline(): Snapshot
	if baseline ~= nil then
		return baseline
	end
	local lighting: { [string]: any } = {}
	for _, prop in LIGHTING_PROPS do
		lighting[prop] = (Lighting :: any)[prop]
	end
	local atmosphere: { [string]: any } = {}
	local atmo = findAtmosphere()
	if atmo ~= nil then
		for _, prop in ATMOSPHERE_PROPS do
			atmosphere[prop] = (atmo :: any)[prop]
		end
	end
	local skies: { Sky } = {}
	for _, child in Lighting:GetChildren() do
		if child:IsA("Sky") and child.Name ~= SKY_NAME then
			table.insert(skies, child)
		end
	end
	local snap: Snapshot = { lighting = lighting, atmosphere = atmosphere, atmosphereInstance = atmo, skies = skies }
	baseline = snap
	return snap
end

local function destroyTrackSky()
	for _, child in Lighting:GetChildren() do
		if child.Name == SKY_NAME then
			child:Destroy()
		end
	end
end

local function destroyTrackLights()
	if lightCullConn ~= nil then
		lightCullConn:Disconnect()
		lightCullConn = nil
	end
	table.clear(activePointLightNodes)
	local existing = Workspace:FindFirstChild(LIGHTS_FOLDER_NAME)
	if existing ~= nil then
		existing:Destroy()
	end
end

local function restorePostFx()
	local saved = postFxOriginals
	if saved == nil then
		return
	end
	postFxOriginals = nil
	local bloom = Lighting:FindFirstChildWhichIsA("BloomEffect")
	local rays = Lighting:FindFirstChildWhichIsA("SunRaysEffect")
	if bloom ~= nil then
		bloom.Intensity = saved.bloomIntensity
		bloom.Threshold = saved.bloomThreshold
	end
	if rays ~= nil then
		rays.Intensity = saved.sunRaysIntensity
		rays.Spread = saved.sunRaysSpread
	end
end

-- Caps the global bloom / sun-rays of tracks whose horizon glare blinds the road (never raises a value).
local function applyPostFx(env: TrackRegistry.TrackEnvironment)
	local fx = env.postFx
	if fx == nil then
		return
	end
	local bloom = Lighting:FindFirstChildWhichIsA("BloomEffect")
	local rays = Lighting:FindFirstChildWhichIsA("SunRaysEffect")
	if postFxOriginals == nil then
		postFxOriginals = {
			bloomIntensity = if bloom ~= nil then bloom.Intensity else 0,
			bloomThreshold = if bloom ~= nil then bloom.Threshold else 0.95,
			sunRaysIntensity = if rays ~= nil then rays.Intensity else 0,
			sunRaysSpread = if rays ~= nil then rays.Spread else 0.65,
		}
	end
	if bloom ~= nil then
		if fx.bloomIntensity ~= nil then
			bloom.Intensity = math.min(bloom.Intensity, fx.bloomIntensity)
		end
		if fx.bloomThreshold ~= nil then
			bloom.Threshold = math.max(bloom.Threshold, fx.bloomThreshold)
		end
	end
	if rays ~= nil then
		if fx.sunRaysIntensity ~= nil then
			rays.Intensity = math.min(rays.Intensity, fx.sunRaysIntensity)
		end
		if fx.sunRaysSpread ~= nil then
			rays.Spread = math.min(rays.Spread, fx.sunRaysSpread)
		end
	end
end

-- Back to exactly what the place authored: Lighting fields, Atmosphere fields, and its own Sky instances.
local function restoreBaseline()
	restorePostFx()
	local snap = baseline
	if snap == nil then
		return
	end
	destroyTrackSky()
	destroyTrackLights()
	for prop, value in snap.lighting do
		(Lighting :: any)[prop] = value
	end
	local atmo = snap.atmosphereInstance
	if atmo ~= nil and atmo.Parent ~= nil then
		for prop, value in snap.atmosphere do
			(atmo :: any)[prop] = value
		end
	end
	for _, sky in snap.skies do
		sky.Parent = Lighting
	end
end

-- Picks ClockTime / GeographicLatitude so Lighting:GetSunDirection() points at the STK sun (Roblox can only
-- aim its sun through those two properties).
local function aimSun(dx: number, dy: number, dz: number)
	local target = Vector3.new(dx, dy, dz)
	local bestScore, bestClock, bestLat = -2, Lighting.ClockTime, Lighting.GeographicLatitude
	local function trial(clock: number, lat: number)
		Lighting.ClockTime = clock
		Lighting.GeographicLatitude = lat
		local score = Lighting:GetSunDirection():Dot(target)
		if score > bestScore then
			bestScore, bestClock, bestLat = score, clock, lat
		end
	end
	for lat = 0, 90, 10 do
		for clock = 0, 23.5, 0.5 do
			trial(clock, lat)
		end
	end
	local coarseClock, coarseLat = bestClock, bestLat
	for dLat = -10, 10, 2 do
		for dClock = -0.5, 0.5, 0.05 do
			trial((coarseClock + dClock) % 24, math.clamp(coarseLat + dLat, 0, 90))
		end
	end
	Lighting.ClockTime = bestClock
	Lighting.GeographicLatitude = bestLat
end

local function applySky(env: TrackRegistry.TrackEnvironment)
	local box = env.skyBox
	if box == nil then
		return
	end
	local snap = ensureBaseline()
	for _, sky in snap.skies do
		sky.Parent = nil
	end
	local sky = Instance.new("Sky")
	sky.Name = SKY_NAME
	sky.SkyboxUp = box.top
	sky.SkyboxDn = box.bottom
	sky.SkyboxLf = box.left
	sky.SkyboxRt = box.right
	sky.SkyboxFt = box.front
	sky.SkyboxBk = box.back
	sky.CelestialBodiesShown = false
	sky.StarCount = 0
	sky.Parent = Lighting
end

local function applyAtmosphere(env: TrackRegistry.TrackEnvironment)
	local atmo = findAtmosphere()
	if atmo == nil then
		return
	end
	local flat = TrackEnvironmentMath.flatSkyColor(env.skyColor, env.skyBox :: any)
	if flat ~= nil and env.fog == nil then
		-- With the one-colour box the air stays clear so the sky keeps its exact colour; an add-on published without
		-- that box can only be tinted through the haze (docs/divergences.md "Flat sky colour").
		local hazed = env.skyBox == nil and lightScatterEnabled
		atmo.Density = if hazed then 0.3 else 0
		atmo.Offset = 0
		atmo.Haze = if hazed then 10 else 0
		atmo.Glare = 0
		atmo.Color = rgb(flat)
		atmo.Decay = rgb(flat)
		return
	end
	if not env.isDuringDay then
		-- A bright day atmosphere over a night track would wash out distant geometry and sky beams.
		if env.fog ~= nil then
			atmo.Density = if lightScatterEnabled then 0.08 else 0
			atmo.Color = rgb(env.fog.color)
			atmo.Decay = rgb(env.fog.color)
		else
			atmo.Density = 0
		end
		atmo.Offset = 0
		atmo.Haze = 0
		atmo.Glare = 0
	end
end

local function refreshCulledLights()
	if #activePointLightNodes <= TrackEnvironmentMath.MAX_ACTIVE_LIGHTS then
		return
	end
	local cam = Workspace.CurrentCamera
	local focusPos = if cam ~= nil then cam.CFrame.Position else Vector3.zero
	local specs: { TrackEnvironmentMath.LightSpecLike } = table.create(#activePointLightNodes)
	for i, entry in ipairs(activePointLightNodes) do
		specs[i] = entry.spec :: any
	end
	local active = TrackEnvironmentMath.selectActiveLightIndices(
		specs,
		{ focusPos.X, focusPos.Y, focusPos.Z },
		TrackEnvironmentMath.MAX_ACTIVE_LIGHTS
	)
	for i, entry in ipairs(activePointLightNodes) do
		entry.light.Enabled = active[i] == true
	end
end

local function applyPointLights(env: TrackRegistry.TrackEnvironment)
	destroyTrackLights()
	local lights = env.pointLights
	if lights == nil or #lights == 0 then
		return
	end
	local folder = Instance.new("Folder")
	folder.Name = LIGHTS_FOLDER_NAME
	for i, spec in lights do
		local holder = Instance.new("Part")
		holder.Name = "TunnelLight_" .. tostring(i)
		holder.Size = Vector3.new(0.2, 0.2, 0.2)
		local pos = Vector3.new(spec.pos[1], spec.pos[2], spec.pos[3])
		if spec.kind == "spot" and spec.dir ~= nil then
			local d = Vector3.new(spec.dir[1], spec.dir[2], spec.dir[3])
			holder.CFrame = CFrame.lookAt(pos, pos + (if d.Magnitude > 1e-4 then d.Unit else Vector3.new(0, -1, 0)))
		else
			holder.Position = pos
		end
		holder.Anchored = true
		holder.CanCollide = false
		holder.CanQuery = false
		holder.CanTouch = false
		holder.CastShadow = false
		holder.Transparency = 1
		local lightObj: Light
		if spec.kind == "spot" then
			local sl = Instance.new("SpotLight")
			sl.Face = Enum.NormalId.Front
			sl.Angle = math.clamp(spec.angle or 60, 10, 180)
			sl.Color = rgb(spec.color)
			sl.Brightness = spec.brightness
			sl.Range = spec.range
			sl.Shadows = false
			sl.Parent = holder
			lightObj = sl
		else
			local pl = Instance.new("PointLight")
			pl.Color = rgb(spec.color)
			pl.Brightness = spec.brightness
			pl.Range = spec.range
			pl.Shadows = false
			pl.Parent = holder
			lightObj = pl
		end
		holder.Parent = folder
		table.insert(activePointLightNodes, { spec = spec, light = lightObj })
	end
	folder.Parent = Workspace
	if #activePointLightNodes > TrackEnvironmentMath.MAX_ACTIVE_LIGHTS then
		lastCullAtSec = 0.0
		refreshCulledLights()
		lightCullConn = RunService.RenderStepped:Connect(function()
			local now = os.clock()
			if now - lastCullAtSec >= 0.2 then
				lastCullAtSec = now
				refreshCulledLights()
			end
		end)
	end
end

local function applyEnvironment(env: TrackRegistry.TrackEnvironment)
	if env.ambient ~= nil then
		local ambient = TrackEnvironmentMath.shadowAmbient(env.ambient, shadowsEnabled)
		Lighting.Ambient = rgb(ambient)
		Lighting.OutdoorAmbient = rgb(ambient)
	end
	if env.sunDiffuse ~= nil then
		Lighting.Brightness = TrackEnvironmentMath.brightnessFromDiffuse(env.sunDiffuse)
		Lighting.ColorShift_Top = rgb(TrackEnvironmentMath.normalisedTint(env.sunDiffuse, env.sunTintStrength))
	end
	if env.exposureCompensation ~= nil then
		Lighting.ExposureCompensation = env.exposureCompensation
	end
	if env.sunPosition ~= nil then
		local dx, dy, dz = TrackEnvironmentMath.sunDirection(env.sunPosition)
		aimSun(dx, dy, dz)
	end
	if env.fog ~= nil then
		Lighting.FogColor = rgb(env.fog.color)
		Lighting.FogStart = env.fog.startM
		Lighting.FogEnd = TrackEnvironmentMath.fogEndStuds(env.fog.startM, env.fog.endM, env.fog.maxFraction)
	end
	applySky(env)
	applyAtmosphere(env)
	applyPointLights(env)
	applyPostFx(env)
end

-- Applies `trackId`'s environment, or the place's authored lighting when the track defines none.
function TrackEnvironment.apply(trackId: string)
	ensureBaseline()
	restoreBaseline()
	activeTrackId = trackId
	local env = TrackRegistry.get(trackId).environment
	activeEnvironment = env
	WeatherParticles.setWeather(if env then env.weather else nil) -- nil removes the last track's
	if env ~= nil then
		applyEnvironment(env)
	end
end

-- SettingsApplier calls this when real-time shadows are switched: the track's ambient is dimmed so shadows stay visible.
function TrackEnvironment.setShadows(enabled: boolean)
	shadowsEnabled = enabled
	local env = activeEnvironment
	if env ~= nil and env.ambient ~= nil then
		local ambient = TrackEnvironmentMath.shadowAmbient(env.ambient, enabled)
		Lighting.Ambient = rgb(ambient)
		Lighting.OutdoorAmbient = rgb(ambient)
	end
end

-- SettingsApplier calls this after it rewrites Atmosphere for the graphics level, so the track veil survives.
function TrackEnvironment.setLightScatter(enabled: boolean)
	lightScatterEnabled = enabled
	local env = activeEnvironment
	if env ~= nil then
		applyAtmosphere(env)
	end
end

-- SettingsApplier calls this right after it rewrote Bloom / SunRays for the graphics level: those writes replaced
-- the captured values, so the track's caps are captured and applied again.
function TrackEnvironment.refreshPostFx()
	postFxOriginals = nil
	local env = activeEnvironment
	if env ~= nil then
		applyPostFx(env)
	end
end

function TrackEnvironment.getActiveTrackId(): string?
	return activeTrackId
end

function TrackEnvironment.getActiveEnvironment(): TrackRegistry.TrackEnvironment?
	return activeEnvironment
end

return TrackEnvironment
