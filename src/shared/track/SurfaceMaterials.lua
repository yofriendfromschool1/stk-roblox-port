--!strict
-- src/shared/track/SurfaceMaterials.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/material.cpp:L100-L187, L502-L541,
-- src/karts/kart.cpp:L1709-L1737, L2414-L2464 (STK 1.5)
-- Pure-Luau track surface material lookup (zero Roblox API dependencies).

export type CollisionReaction = "normal" | "reset" | "push" | "push-soccer"

export type SurfaceMaterial = {
	name: string,
	maxSpeedFraction: number,
	slowdownTime: number,
	highTireAdhesion: boolean,
	hasGravity: boolean,
	isZipper: boolean,
	zipperDuration: number,
	zipperMaxSpeedIncrease: number,
	zipperFadeOutTime: number,
	zipperSpeedGain: number,
	zipperEngineForce: number,
	zipperMinSpeed: number,
	ignore: boolean,
	reset: boolean,
	fallingEffect: boolean,
	surface: boolean,
	belowSurface: boolean,
	collisionDetect: boolean,
	collisionReaction: CollisionReaction,
	friction: number,
	-- Lowest wheel normal . up that keeps full grip on this surface; nil = upstream's 0.85 (kart.cpp:L2940).
	slopeGripMinDot: number?,
}

export type MaterialOverrides = {
	maxSpeedFraction: number?,
	slowdownTime: number?,
	highTireAdhesion: boolean?,
	hasGravity: boolean?,
	isZipper: boolean?,
	zipperDuration: number?,
	zipperMaxSpeedIncrease: number?,
	zipperFadeOutTime: number?,
	zipperSpeedGain: number?,
	zipperEngineForce: number?,
	zipperMinSpeed: number?,
	ignore: boolean?,
	reset: boolean?,
	fallingEffect: boolean?,
	surface: boolean?,
	belowSurface: boolean?,
	collisionDetect: boolean?,
	collisionReaction: CollisionReaction?,
	friction: number?,
	slopeGripMinDot: number?,
}

local function makeMaterial(name: string, overrides: MaterialOverrides?): SurfaceMaterial
	local o: MaterialOverrides = overrides or {}
	local falling = o.fallingEffect == true
	-- src/graphics/material.cpp:L159-L160: falling-effect forces m_drive_reset = true
	local reset = (o.reset == true) or falling
	-- src/graphics/material.cpp:L397-L398: has-gravity forces m_high_tire_adhesion = true
	local hasGravity = o.hasGravity == true
	local highTireAdhesion = (o.highTireAdhesion == true) or hasGravity
	return table.freeze({
		name = name,
		maxSpeedFraction = o.maxSpeedFraction or 1.0,
		slowdownTime = o.slowdownTime or 1.0,
		highTireAdhesion = highTireAdhesion,
		hasGravity = hasGravity,
		isZipper = o.isZipper == true,
		zipperDuration = o.zipperDuration or 3.5,
		zipperMaxSpeedIncrease = o.zipperMaxSpeedIncrease or 15.0,
		zipperFadeOutTime = o.zipperFadeOutTime or 3.0,
		zipperSpeedGain = o.zipperSpeedGain or 4.5,
		zipperEngineForce = o.zipperEngineForce or 250.0,
		zipperMinSpeed = o.zipperMinSpeed or -1.0,
		ignore = o.ignore == true,
		reset = reset,
		fallingEffect = falling,
		surface = o.surface == true,
		belowSurface = o.belowSurface == true,
		collisionDetect = o.collisionDetect == true,
		collisionReaction = o.collisionReaction or ("normal" :: CollisionReaction),
		friction = o.friction or 1.0,
		slopeGripMinDot = o.slopeGripMinDot,
	})
end

local DEFAULT_MATERIAL = makeMaterial("default")

-- Transcribed from stk-assets/tracks/sandtrack/materials.xml:L3-L13 (rev 18627)
local SANDTRACK_ENTRIES: { SurfaceMaterial } = {
	-- <material name="oasis-water.png" shader="displace" ignore="Y"/> (L4)
	makeMaterial("oasis-water.png", { ignore = true }),
	-- <material name="pyramidwall.jpg" high-adhesion="Y"/> (L5)
	makeMaterial("pyramidwall.jpg", { highTireAdhesion = true }),
	-- <material name="road.jpg" normal-map="road_nm.png"/> (L6)
	makeMaterial("road.jpg"),
	-- <material name="sand.png" slowdown-time="1.50" max-speed="0.50" normal-map="sand_nm.png"/> (L7)
	makeMaterial("sand.png", { maxSpeedFraction = 0.50, slowdownTime = 1.50 }),
	-- <material name="seabed.jpg" reset="Y"/> (L8)
	makeMaterial("seabed.jpg", { reset = true }),
	-- <material name="transparence2.png" shader="alphatest" collision-detect="Y" collision-reaction="reset"/> (L9)
	makeMaterial("transparence2.png", { collisionDetect = true, collisionReaction = "reset" }),
	-- <material name="water_light.png" surface="Y" falling-effect="Y" water-splash="Y"> (L10)
	makeMaterial("water_light.png", { surface = true, fallingEffect = true }),
}

local SANDTRACK_TABLE: { [string]: SurfaceMaterial } = {}
for _, mat in SANDTRACK_ENTRIES do
	SANDTRACK_TABLE[string.lower(mat.name)] = mat
end
table.freeze(SANDTRACK_TABLE)

local SurfaceMaterials = {}
SurfaceMaterials.DEFAULT = DEFAULT_MATERIAL
SurfaceMaterials.SANDTRACK = SANDTRACK_TABLE

-- Per-track tables generated from each track's materials.xml (`<Id>Data.materials`, tools/stk2rbx), keyed by track id.
local trackTables: { [string]: { [string]: SurfaceMaterial } } = { sandtrack = SANDTRACK_TABLE }
local activeTable: { [string]: SurfaceMaterial } = SANDTRACK_TABLE
local activeTrackId = "sandtrack"

-- Registers a track's gameplay-relevant materials (texture name -> overrides); anything absent is the default
-- material, exactly as STK treats a texture without a <material> entry.
function SurfaceMaterials.register(trackId: string, entries: { [string]: MaterialOverrides })
	local built: { [string]: SurfaceMaterial } = {}
	for name, overrides in entries do
		built[string.lower(name)] = makeMaterial(name, overrides)
	end
	trackTables[trackId] = table.freeze(built)
	if trackId == activeTrackId then
		activeTable = trackTables[trackId]
	end
end

-- Selects the table `get` consults; called by the server and client whenever the active track changes.
function SurfaceMaterials.setActive(trackId: string)
	activeTrackId = trackId
	activeTable = trackTables[trackId] or table.freeze({})
end

function SurfaceMaterials.getActiveTrackId(): string
	return activeTrackId
end

function SurfaceMaterials.get(name: string?, overrides: { [string]: SurfaceMaterial }?): SurfaceMaterial
	if name == nil or name == "" then
		return DEFAULT_MATERIAL
	end
	local key = string.lower(name)
	if overrides ~= nil then
		local found = overrides[key] or overrides[name]
		if found ~= nil then
			return found
		end
	end
	return activeTable[key] or DEFAULT_MATERIAL
end

return table.freeze(SurfaceMaterials)
