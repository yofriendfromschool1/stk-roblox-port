--!strict
-- src/shared/track/ArenaData.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Loads generated arena / soccer / CTF data (arena/<Id>ArenaData.lua, emitted in Roblox studs with
-- S = diag(1, 1, -1) applied) into the simulation frame: STK metres, +Z forward, like the kart solver.
-- Items and eggs follow the same studs -> STK boundary rule (ItemWorld.fromArenaSpec).

local ArenaGraph = require("./ArenaGraph")
local ArenaIndex = require("./arena/ArenaIndex")
local ArenaNavRegrid = require("./ArenaNavRegrid")
local ArenaTypes = require("./ArenaTypes")
local Math3D = require("../sim/Math3D")
local Units = require("../Units")

export type Vec3 = Math3D.Vec3

export type SimPlacement = {
	pos: Vec3,
	yaw: number, -- STK heading; the kart faces (sin yaw, cos yaw) in the STK frame
}

export type SimGoal = {
	p1: Vec3,
	p2: Vec3,
	firstGoal: boolean,
}

export type SimBall = {
	id: string,
	shape: string,
	mass: number,
	friction: number,
	restitution: number,
	linearDamping: number,
	angularDamping: number,
	linearFactor: Vec3,
	angularFactor: Vec3,
	pos: Vec3,
	halfExtents: Vec3, -- collision shape half extents (metres)
	stkRadius: number, -- PhysicalObject::m_radius (soccer AI aiming)
	meshOffset: Vec3, -- visual mesh offset from the body centre (STK frame)
	glow: { number }?, -- scene.xml glow="r g b" (0-255)
	visual: ArenaTypes.BallVisual?, -- own mesh and texture (xr_soccer); nil uses the shared soccer ball
}

export type SimItem = {
	itemType: string,
	pos: Vec3,
	ctfOnly: boolean,
	drop: boolean,
}

export type SimNavmesh = {
	heightMin: number,
	heightMax: number,
	vertices: { Vec3 },
	quads: { { number } }, -- 1-based vertex indices, original STK corner order
	adjacents: { { number } }, -- 1-based quad indices
}

export type SimArena = {
	trackId: string,
	name: string,
	kind: string,
	isCtf: boolean,
	maxPlayers: number,
	battleStarts: { SimPlacement },
	ctfStarts: { SimPlacement },
	redFlag: SimPlacement?,
	blueFlag: SimPlacement?,
	goals: { SimGoal },
	ball: SimBall?,
	items: { SimItem },
	navmesh: SimNavmesh?,
	-- Add-on soccer pitches only: a graph rebuilt from the real collision (AddonService). The AI drives on it; `navmesh`
	-- stays the author's, because upstream's ball-out-of-bounds rule and the minimap read that one.
	aiNavmesh: SimNavmesh?,
	messages: ScriptMessages?,
}

-- Banners a map's scripting.as shows from onStart (add-ons only; tools/stk2rbx parse_script_messages).
export type ScriptMessages = {
	objective: string?, -- GUI::displayStaticMessage: stays for the whole match
	tips: { string }?, -- GUI::displayMessage
}

local ArenaData = {}

-- Roblox studs (S applied) -> STK metres.
function ArenaData.studsToSim(p: { number }): Vec3
	return {
		x = p[1] / Units.STUDS_PER_METER,
		y = p[2] / Units.STUDS_PER_METER,
		z = -p[3] / Units.STUDS_PER_METER,
	}
end

local function placement(raw: ArenaTypes.Placement): SimPlacement
	return { pos = ArenaData.studsToSim(raw.pos), yaw = raw.yawRad }
end

local function placements(list: { ArenaTypes.Placement }): { SimPlacement }
	local out: { SimPlacement } = {}
	for _, p in list do
		table.insert(out, placement(p))
	end
	return out
end

local function convertNavmesh(nav: ArenaTypes.Navmesh): SimNavmesh
	local verts: { Vec3 } = {}
	for _, v in nav.vertices do
		table.insert(verts, ArenaData.studsToSim(v))
	end
	local quads: { { number } } = {}
	for _, q in nav.quads do
		-- navmesh_to_rbx reversed the corner order [a, b, c, d] -> [a, d, c, b] (det S = -1); undo it,
		-- and move from 0-based navmesh.xml indices to 1-based Luau indices.
		table.insert(quads, { q[1] + 1, q[4] + 1, q[3] + 1, q[2] + 1 })
	end
	local adj: { { number } } = {}
	for _, list in nav.adjacents do
		local out: { number } = {}
		for _, a in list do
			table.insert(out, a + 1)
		end
		table.insert(adj, out)
	end
	return { heightMin = nav.heightMin, heightMax = nav.heightMax, vertices = verts, quads = quads, adjacents = adj }
end

local function convertBall(b: ArenaTypes.Ball): SimBall
	local half = b.halfExtentsM or { 0.9, 0.9, 0.9 }
	local off = b.meshOffsetM or { 0, 0, 0 }
	return {
		id = b.id,
		shape = b.shape,
		mass = b.mass,
		friction = b.friction,
		restitution = b.restitution,
		linearDamping = b.linearDamping,
		angularDamping = b.angularDamping,
		linearFactor = { x = b.linearFactor[1], y = b.linearFactor[2], z = b.linearFactor[3] },
		angularFactor = { x = b.angularFactor[1], y = b.angularFactor[2], z = b.angularFactor[3] },
		pos = ArenaData.studsToSim(b.pos),
		halfExtents = { x = half[1], y = half[2], z = half[3] },
		stkRadius = b.stkRadiusM or half[1],
		meshOffset = ArenaData.studsToSim(off),
		glow = b.glow,
		visual = b.visual,
	}
end

-- `regridSliverNavmesh`: add-on arenas only (ArenaNavRegrid): sliver navmeshes become a grid; the generated official arenas keep upstream's navmesh as is.
function ArenaData.toSim(data: ArenaTypes.ArenaData, regridSliverNavmesh: boolean?): SimArena
	local goals: { SimGoal } = {}
	for _, g in data.goals do
		table.insert(
			goals,
			{ p1 = ArenaData.studsToSim(g.p1), p2 = ArenaData.studsToSim(g.p2), firstGoal = g.firstGoal }
		)
	end
	local items: { SimItem } = {}
	for _, it in data.items do
		table.insert(items, {
			itemType = it.itemType,
			pos = ArenaData.studsToSim(it.pos),
			ctfOnly = it.ctfOnly,
			drop = it.drop,
		})
	end
	return {
		trackId = data.trackId,
		name = data.name,
		kind = data.kind,
		isCtf = data.isCtf,
		maxPlayers = data.maxPlayers or 8,
		battleStarts = placements(data.battleStarts),
		ctfStarts = placements(data.ctfStarts),
		redFlag = if data.flags.red then placement(data.flags.red) else nil,
		blueFlag = if data.flags.blue then placement(data.flags.blue) else nil,
		goals = goals,
		ball = if data.ball then convertBall(data.ball) else nil,
		items = items,
		navmesh = if data.navmesh
			then (if regridSliverNavmesh == true
				then ArenaNavRegrid.normalize(convertNavmesh(data.navmesh))
				else convertNavmesh(data.navmesh))
			else nil,
		messages = (data :: any).messages,
	}
end

-- True when an add-on's shipped navmesh is mostly slivers (ArenaNavRegrid.isSliverMesh): the server rebuilds it from the
-- real collision instead (AddonService), because the strips also cover floor that does not exist.
function ArenaData.hasSliverNavmesh(data: ArenaTypes.ArenaData): boolean
	if data.navmesh == nil then
		return false
	end
	return ArenaNavRegrid.isSliverMesh(convertNavmesh(data.navmesh))
end

-- True when an add-on navmesh cannot serve its own arena, so the AI would have nowhere to drive: no route between the
-- two flag bases (metal-chaos), or most start points nowhere on it (pipe-arena, whose quads float 80 m over the floor).
-- The server then builds one from the real collision (AddonService; docs/divergences.md).
function ArenaData.hasBrokenNavmesh(data: ArenaTypes.ArenaData): boolean
	if data.navmesh == nil then
		return false
	end
	local sim = ArenaData.toSim(data, true)
	local graph = ArenaGraph.new(sim.navmesh :: any)
	local red, blue = sim.redFlag, sim.blueFlag
	if red ~= nil and blue ~= nil then
		local from = ArenaGraph.findOutOfRoadSector(graph, red.pos, false)
		local to = ArenaGraph.findOutOfRoadSector(graph, blue.pos, false)
		if ArenaGraph.path(graph, from, to) == nil or ArenaGraph.path(graph, to, from) == nil then
			return true
		end
	end
	local starts: { any } = if #sim.ctfStarts > 0 then sim.ctfStarts else sim.battleStarts
	local on = 0
	for _, s in starts do
		if ArenaGraph.findRoadSector(graph, s.pos, nil, nil, false) ~= nil then
			on += 1
		end
	end
	return #starts > 0 and on * 2 < #starts
end

local cache: { [string]: SimArena } = {}

-- Add-on arenas / soccer fields (src/server/AddonService.lua) register their generated-format data at runtime.
local dynamicArenas: { [string]: any } = {}
local aiNavmeshes: { [string]: any } = {} -- raw-format navmeshes built from collision, server only

function ArenaData.registerDynamic(trackId: string, raw: any): boolean
	if (ArenaIndex.data :: any)[trackId] ~= nil or type(raw) ~= "table" then
		return false
	end
	dynamicArenas[trackId] = raw
	cache[trackId] = nil
	return true
end

function ArenaData.unregisterDynamic(trackId: string)
	dynamicArenas[trackId] = nil
	aiNavmeshes[trackId] = nil
	cache[trackId] = nil
end

-- Raw-format navmesh (tools/stk2rbx layout, studs) the AI uses instead of the arena's own; nil clears it.
function ArenaData.registerAiNavmesh(trackId: string, raw: ArenaTypes.Navmesh?)
	aiNavmeshes[trackId] = raw
	cache[trackId] = nil
end

function ArenaData.has(trackId: string): boolean
	return (ArenaIndex.data :: any)[trackId] ~= nil or dynamicArenas[trackId] ~= nil
end

function ArenaData.ids(): { string }
	return ArenaIndex.order
end

-- nil when the track has no generated arena data.
function ArenaData.get(trackId: string): SimArena?
	local hit = cache[trackId]
	if hit ~= nil then
		return hit
	end
	local builtIn = (ArenaIndex.data :: any)[trackId]
	local raw = builtIn or dynamicArenas[trackId]
	if raw == nil then
		return nil
	end
	local sim = ArenaData.toSim(raw, builtIn == nil)
	local aiRaw = aiNavmeshes[trackId]
	if aiRaw ~= nil then
		sim.aiNavmesh = convertNavmesh(aiRaw)
	end
	cache[trackId] = sim
	return sim
end

return ArenaData
