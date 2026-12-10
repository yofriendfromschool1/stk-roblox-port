--!strict
-- src/shared/track/ArenaTypes.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Types for the generated arena / soccer / CTF track data (tools/stk2rbx/arena_emit_data.py).
-- Positions are Roblox studs (S = diag(1, 1, -1) already applied). `yawRad` is the STK heading in
-- radians, the same convention as `startTransforms[i].yawRad` in the racing `<Id>Data.lua` files.

export type Vec3 = { number }

export type Placement = {
	pos: Vec3,
	yawRad: number,
}

export type Goal = {
	p1: Vec3,
	p2: Vec3,
	-- check_goal.hpp:L72: `first_goal="true"` marks the goal line that the RED team attacks
	-- (soccer_world.cpp:L552-L554).
	firstGoal: boolean,
}

export type BallVisual = {
	meshId: string,
	textureId: string,
	meshSize: { number },
}

export type Ball = {
	id: string,
	shape: string, -- "sphere" | "cylinderY"
	model: string,
	mass: number,
	friction: number,
	restitution: number,
	linearDamping: number,
	angularDamping: number,
	linearFactor: Vec3,
	angularFactor: Vec3,
	pos: Vec3,
	-- Half extents of the collision shape in metres (physical_object.cpp:L300-L362).
	halfExtentsM: Vec3?,
	-- PhysicalObject::m_radius, only used by the soccer AI (soccer_world.cpp:L309-L315).
	stkRadiusM: number?,
	-- Visual mesh offset from the physics body centre (physical_object.cpp:L300).
	meshOffsetM: Vec3?,
	-- scene.xml glow="r g b" (0-255): the ball emits this colour (xr_soccer).
	glow: { number }?,
	-- The uploaded mesh and texture when the ball does not use the shared soccer ball (xr_soccer).
	visual: BallVisual?,
}

export type ArenaItem = {
	itemType: string,
	pos: Vec3,
	ctfOnly: boolean,
	drop: boolean,
}

export type Navmesh = {
	heightMin: number,
	heightMax: number,
	vertices: { Vec3 },
	-- Four vertex indices per quad (1-based Luau arrays, 0-based vertex indices as in navmesh.xml).
	quads: { { number } },
	-- Neighbouring quad indices (0-based, as in navmesh.xml).
	adjacents: { { number } },
}

export type MinimapBounds = {
	minX: number,
	maxX: number,
	minZ: number,
	maxZ: number,
}

export type ArenaData = {
	trackId: string,
	name: string,
	kind: string, -- "battle" | "soccer" | "ctf"
	isCtf: boolean,
	maxPlayers: number?,
	battleStarts: { Placement },
	ctfStarts: { Placement },
	flags: { red: Placement?, blue: Placement? },
	goals: { Goal },
	ball: Ball?,
	items: { ArenaItem },
	navmesh: Navmesh?,
	minimapBounds: MinimapBounds,
}

return {}
