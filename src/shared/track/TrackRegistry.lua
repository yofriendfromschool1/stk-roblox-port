--!strict
-- src/shared/track/TrackRegistry.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Registry of playable OpenKart tracks (defaulting to Shifting Sands / sandtrack).
-- A track names its music with `musicId`, a MusicCatalog id (one per upstream .music file); gain and
-- fast music live on that catalog entry, as they do in the .music file.

local CheckCannon = require("../race/CheckCannon")
local CheckTrigger = require("../race/CheckTrigger")
local GreyboxArenaData = require("./GreyboxArenaData")
local Math3D = require("../sim/Math3D")
local RaceGrid = require("../race/RaceGrid")
local SurfaceMaterials = require("./SurfaceMaterials")
local TrackIndex = require("./TrackIndex")
local WeatherMath = require("./WeatherMath")

export type QuadNormal = { x: number, y: number, z: number }

export type DrivelineBranch = {
	fromQuad: number,
	toQuad: number,
	points: { { x: number, y: number?, z: number } },
	-- Road-plane normal per point (Quad::getNormal, src/tracks/drive_node.cpp:L81); nil on data that predates it.
	normals: { QuadNormal }?,
}

export type CheckpointSpec = {
	id: number,
	kind: string,
	otherIds: { number },
	sameGroup: { number },
	p1: { x: number, y: number, z: number },
	p2: { x: number, y: number, z: number },
	overHeight: number?, -- metres of upward reach above the line, when more than STK's 4 m (add-on lap lines)
}

export type PointLightSpec = {
	pos: { number },
	color: { number },
	brightness: number,
	range: number,
	kind: string?,
	dir: { number }?,
	angle: number?,
}

-- Lighting, fog and sky from the track's scene.xml `<sun>` / `<sky-box>` (src/tracks/track.cpp:L2419-L2550, STK 1.5).
-- Colours are 0-255 RGB triples; positions are Roblox studs (STK +Z flipped); sky faces are rbxassetid:// image ids.
export type TrackEnvironment = {
	isDuringDay: boolean,
	ambient: { number }?,
	sunDiffuse: { number }?,
	sunSpecular: { number }?,
	sunPosition: { number }?,
	fog: { color: { number }, startM: number, endM: number, maxFraction: number }?,
	skyColor: { number }?,
	exposureCompensation: number?,
	sunTintStrength: number?, -- 0..1 share of the sun-diffuse hue kept in ColorShift_Top (nil = 1)
	isNight: boolean?,
	headlights: boolean?,
	skyBox: { top: string, bottom: string, left: string, right: string, front: string, back: string }?,
	lightshaft: { color: { number }, opacity: number }?,
	-- Per-track caps on the global post effects (TrackEnvironment.applyPostFx).
	postFx: { sunRaysIntensity: number?, sunRaysSpread: number?, bloomIntensity: number?, bloomThreshold: number? }?,
	pointLights: { PointLightSpec }?,
	weather: WeatherMath.WeatherDef?, -- scene.xml <weather particles> (track.cpp:L2503-L2517)
}

export type SfxEmitterSpec = {
	id: string,
	sound: string,
	pos: { number },
	rolloff: number,
	volume: number,
	maxDist: number,
	playWhenNear: boolean,
	distance: number,
	conditions: string?,
}

export type BillboardSpec = {
	id: string,
	texture: string,
	imageId: string,
	pos: { number },
	width: number,
	height: number,
	fadeout: boolean,
	fadeStart: number,
	fadeEnd: number,
}

export type TrackConfig = {
	trackId: string,
	name: string,
	defaultLaps: number?,
	environment: TrackEnvironment?,
	musicId: string?,
	voidResetYMeters: number,
	startPos: Math3D.Vec3,
	startYawRad: number,
	-- dy per metre behind slot 0 (converter slot heights), see RaceGrid.gradientFromSlots; nil = flat.
	startGradient: number?,
	dummyStartPos: Math3D.Vec3,
	dummyStartYawRad: number,
	drivelineQuadCenters: { { x: number, y: number?, z: number } },
	-- Road-plane normal per main-loop quad, parallel to drivelineQuadCenters (rescue pose tilt,
	-- src/modes/linear_world.cpp:L854-L868); nil on data that predates it (rescues then use world up).
	drivelineQuadNormals: { QuadNormal }?,
	drivelineBranches: { DrivelineBranch }?,
	checkpoints: { CheckpointSpec },
	-- Emitted cannon data (STK metres) and the runtime cannons built for this orientation; a reversed race
	-- swaps start and target lines and reads each curve backwards (check_cannon.cpp:L42-L57).
	cannonData: { CheckCannon.CannonData },
	cannons: { CheckCannon.Cannon },
	-- Emitted movers / movables (TrackObjectWorld.ObjectSpec); `if=` conditions resolve against `reversed`.
	trackObjects: { any },
	actionTriggers: { CheckTrigger.TriggerSpec },
	sfxEmitters: { SfxEmitterSpec },
	billboards: { BillboardSpec },
	reversed: boolean,
	minimapBounds: { minX: number, maxX: number, minZ: number, maxZ: number, range: number },
	items: { GreyboxArenaData.ArenaItemSpec },
	-- Fixed rescue poses (STK metres); the tutorial rescues to the nearest one (tutorial_world.cpp:L33-L59).
	rescuePoints: { { x: number, y: number, z: number, yawRad: number } }?,
	-- Never rescue in mid-air over a reset floor: the kart must touch it first (kart.cpp:L1696-L1713); see EdgeRescue.
	edgeRescueDefersToReset: boolean?,
	-- Each rescue goes one driveline point further back than the last valid one (track_sector.cpp:L144-L159).
	rescueStepsBack: boolean?,
}

local TrackRegistry = {}

TrackRegistry.DEFAULT_TRACK_ID = "sandtrack"
TrackRegistry.ACTIVE_TRACK_MODEL_NAME = "OpenKartActiveTrack"

-- Fields the committed SandtrackData predates (newer generated data carries them itself, e.g. ZengardenData).
local DATA_FALLBACKS: { [string]: { musicId: string?, defaultLaps: number? } } = {
	-- stk-assets/tracks/sandtrack/track.xml:L7 (egypt.music), default-number-of-laps
	sandtrack = { musicId = "egypt", defaultLaps = 5 },
}

local function configFromData(data: any): TrackConfig
	local fallback = DATA_FALLBACKS[data.trackId]
	local slot0 = data.startTransforms[1]
	local slot1 = data.startTransforms[2]
	return {
		trackId = data.trackId,
		name = data.name,
		defaultLaps = data.defaultLaps or (fallback and fallback.defaultLaps),
		environment = data.environment,
		musicId = data.musicId or (fallback and fallback.musicId), -- track.xml `music` stem, a MusicCatalog id
		voidResetYMeters = data.voidResetYMeters,
		startPos = { x = slot0.pos.x, y = slot0.pos.y, z = slot0.pos.z },
		startYawRad = slot0.yawRad,
		startGradient = RaceGrid.gradientFromSlots(data.startTransforms),
		dummyStartPos = { x = slot1.pos.x, y = slot1.pos.y, z = slot1.pos.z },
		dummyStartYawRad = slot1.yawRad,
		drivelineQuadCenters = data.drivelineQuadCenters,
		drivelineQuadNormals = data.drivelineQuadNormals,
		drivelineBranches = data.drivelineBranches,
		checkpoints = data.checkpoints,
		cannonData = data.cannons or {},
		cannons = CheckCannon.buildAll(data.cannons, false),
		trackObjects = data.trackObjects or {},
		actionTriggers = data.actionTriggers or {},
		sfxEmitters = data.sfxEmitters or {},
		billboards = data.billboards or {},
		reversed = false,
		minimapBounds = data.minimapBounds,
		items = data.items,
		rescuePoints = data.rescuePoints,
		edgeRescueDefersToReset = data.edgeRescueDefersToReset == true,
		rescueStepsBack = data.rescueStepsBack == true,
	}
end

local TRACKS: { [string]: TrackConfig } = {
	openkart_arena = {
		trackId = "openkart_arena",
		name = "OpenKart Greybox Arena",
		voidResetYMeters = -20.0,
		startPos = { x = 0.0, y = 0.35, z = 0.0 },
		startYawRad = 0.0,
		dummyStartPos = { x = 0.0, y = 0.35, z = 6.0 },
		dummyStartYawRad = math.pi * 0.5,
		drivelineQuadCenters = GreyboxArenaData.drivelineQuadCenters,
		drivelineBranches = {},
		checkpoints = {
			{
				id = 0,
				kind = "lap",
				otherIds = { 1 },
				sameGroup = { 0 },
				p1 = { x = 0.0, y = 0.0, z = -6.0 },
				p2 = { x = 0.0, y = 0.0, z = 18.0 },
			},
			{
				id = 1,
				kind = "activate",
				otherIds = { 2 },
				sameGroup = { 1 },
				p1 = { x = 100.0, y = 0.0, z = -49.0 },
				p2 = { x = 130.0, y = 0.0, z = -49.0 },
			},
			{
				id = 2,
				kind = "activate",
				otherIds = { 3 },
				sameGroup = { 2 },
				p1 = { x = 0.0, y = 0.0, z = -116.0 },
				p2 = { x = 0.0, y = 0.0, z = -92.0 },
			},
			{
				id = 3,
				kind = "activate",
				otherIds = { 0 },
				sameGroup = { 3 },
				p1 = { x = -130.0, y = 0.0, z = -49.0 },
				p2 = { x = -100.0, y = 0.0, z = -49.0 },
			},
		},
		cannonData = {},
		cannons = {},
		trackObjects = {},
		actionTriggers = {},
		sfxEmitters = {},
		billboards = {},
		reversed = false,
		minimapBounds = GreyboxArenaData.minimapBounds,
		items = GreyboxArenaData.items,
	},
}

local function registerConverted(id: string, data: any)
	TRACKS[id] = configFromData(data)
	if data.materials ~= nil then
		SurfaceMaterials.register(id, data.materials)
	end
end

-- Converted STK tracks come from the generated TrackIndex, in menu order; hidden ones load by id only.
for _, id in TrackIndex.order do
	registerConverted(id, TrackIndex.data[id])
end
for id, data in TrackIndex.hidden :: { [string]: any } do
	registerConverted(id, data)
end

function TrackRegistry.trackIds(): { string }
	return table.clone(TrackIndex.order :: any)
end

-- Add-on tracks (src/shared/addons) are registered at runtime from the hydrated Model metadata; they never
-- shadow a base STK 1.5 track id.
local dynamicIds: { [string]: boolean } = {}

function TrackRegistry.registerDynamic(data: any): boolean
	if type(data) ~= "table" or type(data.trackId) ~= "string" or type(data.name) ~= "string" then
		return false
	end
	if TRACKS[data.trackId] ~= nil and not dynamicIds[data.trackId] then
		return false
	end
	if type(data.startTransforms) ~= "table" or data.startTransforms[1] == nil or data.startTransforms[2] == nil then
		return false
	end
	if type(data.drivelineQuadCenters) ~= "table" or type(data.checkpoints) ~= "table" then
		return false
	end
	if
		type(data.minimapBounds) ~= "table"
		or type(data.items) ~= "table"
		or type(data.voidResetYMeters) ~= "number"
	then
		return false
	end
	TRACKS[data.trackId] = configFromData(data)
	dynamicIds[data.trackId] = true
	if data.materials ~= nil then
		SurfaceMaterials.register(data.trackId, data.materials)
	end
	return true
end

function TrackRegistry.unregisterDynamic(trackId: string)
	if dynamicIds[trackId] then
		dynamicIds[trackId] = nil
		TRACKS[trackId] = nil
	end
end

function TrackRegistry.isDynamic(trackId: string?): boolean
	return type(trackId) == "string" and dynamicIds[trackId] == true
end

function TrackRegistry.has(trackId: string?): boolean
	return type(trackId) == "string" and TRACKS[trackId] ~= nil
end

function TrackRegistry.get(trackId: string?): TrackConfig
	if type(trackId) ~= "string" or TRACKS[trackId] == nil then
		if trackId ~= nil then
			warn(
				string.format(
					"[OpenKart] Unknown track '%s'; using %s",
					tostring(trackId),
					TrackRegistry.DEFAULT_TRACK_ID
				)
			)
		end
		return TRACKS[TrackRegistry.DEFAULT_TRACK_ID]
	end
	return TRACKS[trackId]
end

local function wrapPi(a: number): number
	return ((a + math.pi) % (2.0 * math.pi)) - math.pi
end

-- Returns TrackConfig oriented forward or reversed (src/tracks/drive_graph.cpp:L53-L56, check_manager.cpp:L88-L91).
function TrackRegistry.getOriented(trackId: string?, reverse: boolean?): TrackConfig
	local base = TrackRegistry.get(trackId)
	if reverse ~= true then
		return base
	end

	-- Reverse driveline loop keeping index 1 at start line: [1, N, N-1, ..., 2]
	local origCenters = base.drivelineQuadCenters
	local revCenters: { { x: number, y: number?, z: number } } = {}
	local origNormals = base.drivelineQuadNormals
	local revNormals: { QuadNormal }? = if origNormals ~= nil then {} else nil
	if #origCenters > 0 then
		table.insert(revCenters, table.clone(origCenters[1]))
		for i = #origCenters, 2, -1 do
			table.insert(revCenters, table.clone(origCenters[i]))
		end
		if origNormals ~= nil and revNormals ~= nil and #origNormals == #origCenters then
			table.insert(revNormals, origNormals[1])
			for i = #origNormals, 2, -1 do
				table.insert(revNormals, origNormals[i])
			end
		end
	end

	-- Reverse checkpoint graph edges (A -> B becomes B -> A)
	local revOtherMap: { [number]: { number } } = {}
	for _, chk in ipairs(base.checkpoints) do
		revOtherMap[chk.id] = {}
	end
	for _, chk in ipairs(base.checkpoints) do
		for _, targetId in ipairs(chk.otherIds) do
			local list = revOtherMap[targetId]
			if list ~= nil then
				table.insert(list, chk.id)
			end
		end
	end
	local revCheckpoints: { CheckpointSpec } = {}
	for _, chk in ipairs(base.checkpoints) do
		table.insert(revCheckpoints, {
			id = chk.id,
			kind = chk.kind,
			otherIds = revOtherMap[chk.id] or {},
			sameGroup = table.clone(chk.sameGroup),
			p1 = { x = chk.p1.x, y = chk.p1.y, z = chk.p1.z },
			p2 = { x = chk.p2.x, y = chk.p2.y, z = chk.p2.z },
		})
	end

	local revBranches: { DrivelineBranch } = {}
	if base.drivelineBranches ~= nil then
		for _, br in ipairs(base.drivelineBranches) do
			local pts: { { x: number, y: number?, z: number } } = {}
			local nrms: { QuadNormal }? = if br.normals ~= nil then {} else nil
			for i = #br.points, 1, -1 do
				local pt = br.points[i]
				table.insert(pts, table.clone(pt))
				if nrms ~= nil and br.normals ~= nil and br.normals[i] ~= nil then
					table.insert(nrms, br.normals[i])
				end
			end
			table.insert(revBranches, {
				fromQuad = br.toQuad,
				toQuad = br.fromQuad,
				points = pts,
				normals = nrms,
			})
		end
	end

	-- Flip start yaw 180 deg and place behind lap line along reversed heading
	local revStartYaw = wrapPi(base.startYawRad + math.pi)
	local revDummyYaw = wrapPi(base.dummyStartYawRad + math.pi)
	local fwdX = math.sin(revStartYaw)
	local fwdZ = math.cos(revStartYaw)
	local startGradient = base.startGradient or 0.0

	return {
		trackId = base.trackId,
		name = base.name,
		defaultLaps = base.defaultLaps,
		environment = base.environment,
		musicId = base.musicId,
		voidResetYMeters = base.voidResetYMeters,
		-- The start moves 4 m along the original heading, so its height follows the original slope (dy per metre
		-- behind the start flips sign once the heading is reversed).
		startPos = {
			x = base.startPos.x - fwdX * 4.0,
			y = base.startPos.y - startGradient * 4.0,
			z = base.startPos.z - fwdZ * 4.0,
		},
		startYawRad = revStartYaw,
		startGradient = -startGradient,
		dummyStartPos = {
			x = base.dummyStartPos.x - fwdX * 4.0,
			y = base.dummyStartPos.y - startGradient * 4.0,
			z = base.dummyStartPos.z - fwdZ * 4.0,
		},
		dummyStartYawRad = revDummyYaw,
		drivelineQuadCenters = revCenters,
		drivelineQuadNormals = revNormals,
		drivelineBranches = revBranches,
		checkpoints = revCheckpoints,
		cannonData = base.cannonData,
		cannons = CheckCannon.buildAll(base.cannonData, true),
		trackObjects = base.trackObjects,
		actionTriggers = base.actionTriggers,
		sfxEmitters = base.sfxEmitters,
		billboards = base.billboards,
		reversed = true,
		minimapBounds = base.minimapBounds,
		items = base.items,
		edgeRescueDefersToReset = base.edgeRescueDefersToReset,
		rescueStepsBack = base.rescueStepsBack,
	}
end

return table.freeze(TrackRegistry)
