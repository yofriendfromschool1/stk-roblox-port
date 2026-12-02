--!strict
-- src/client/TrackEnvironment.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track.cpp:L2224-L2240, L2419-L2550 (scene.xml <sun>, <sky-box>, fog; STK 1.5)
-- Applies a track's lighting, fog and sky box to this client's Lighting, and restores the place's own
-- authored values when the track has none or the race switches tracks (client writes never replicate).

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local TrackEnvironmentMath = require(Shared.track.TrackEnvironmentMath)
local TrackRegistry = require(Shared.track.TrackRegistry)

local SKY_NAME = "OpenKartTrackSky"
local LIGHTING_PROPS = {
	"Ambient",
	"OutdoorAmbient",
	"Brightness",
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

-- Back to exactly what the place authored: Lighting fields, Atmosphere fields, and its own Sky instances.
local function restoreBaseline()
	local snap = baseline
	if snap == nil then
		return
	end
	destroyTrackSky()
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
	if not env.isDuringDay and env.fog ~= nil then
		-- A bright day atmosphere over a night track would wash it out; keep a faint fog-coloured veil.
		atmo.Density = if lightScatterEnabled then 0.08 else 0
		atmo.Offset = 0
		atmo.Haze = 0
		atmo.Glare = 0
		atmo.Color = rgb(env.fog.color)
		atmo.Decay = rgb(env.fog.color)
	end
end

local function applyEnvironment(env: TrackRegistry.TrackEnvironment)
	if env.ambient ~= nil then
		Lighting.Ambient = rgb(env.ambient)
		Lighting.OutdoorAmbient = rgb(env.ambient)
	end
	if env.sunDiffuse ~= nil then
		Lighting.Brightness = TrackEnvironmentMath.brightnessFromDiffuse(env.sunDiffuse)
		Lighting.ColorShift_Top = rgb(TrackEnvironmentMath.normalisedTint(env.sunDiffuse))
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
end

-- Applies `trackId`'s environment, or the place's authored lighting when the track defines none.
function TrackEnvironment.apply(trackId: string)
	ensureBaseline()
	restoreBaseline()
	activeTrackId = trackId
	local env = TrackRegistry.get(trackId).environment
	activeEnvironment = env
	if env ~= nil then
		applyEnvironment(env)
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

function TrackEnvironment.getActiveTrackId(): string?
	return activeTrackId
end

return TrackEnvironment
