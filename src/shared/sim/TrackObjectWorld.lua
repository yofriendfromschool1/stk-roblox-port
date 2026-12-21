--!strict
-- src/shared/sim/TrackObjectWorld.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track_object.cpp:L123-L124, L312-L318, L363-L375, src/physics/physical_object.cpp:L72-L130,
-- L184-L233, L561-L565, L611-L616, L668-L673, L708-L718, src/physics/physics.cpp:L239-L297, L679-L694,
-- src/tracks/track_object_manager.cpp:L68-L101 (STK 1.5)
-- Deterministic stand-in for the part of Bullet that track objects need:
--   * "movers": kinematic bodies animated by IPO curves (trains, gates, rolling cannon balls). Their pose is a pure
--     function of the race tick, so nothing is networked and server, prediction and replay agree by construction.
--   * "movables": dynamic bodies (crates, golf balls, vases) pushed by karts, simulated on server and client and
--     synchronised by `captureSync` / `applySync`.
-- Karts touching a body get pushed out (KartSolver.applyObstacleContact) and, per the object's `explode`, `flatten`
-- and `reset` flags, exploded, squashed or rescued (physics.cpp:L239-L297).
-- See docs/divergences.md: Bullet's 3-D contact solver is replaced by a horizontal footprint test.

local ArenaModeTuning = require("../race/modes/ArenaModeTuning")
local Flyable = require("./Flyable")
local Ipo = require("../track/Ipo")
local KartSolver = require("./KartSolver")
local Math3D = require("./Math3D")
local RaceState = require("./RaceState")
local ThreeDAnimation = require("../track/ThreeDAnimation")
local TrackObjectTuning = require("../track/TrackObjectTuning")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

export type ObjectSpec = {
	id: string,
	kind: string, -- "mover" | "movable" | "visual"
	-- An updraft is a "visual" spec (no contact) with this set, so older code ignores it; it switches off `replaces`.
	updraft: boolean?,
	replaces: string?, -- id of the object the updraft stands in for
	accel: number?, -- updraft: upward acceleration, m/s^2
	riseSpeed: number?, -- updraft: the air stops adding speed here, m/s
	shape: string, -- "box" | "sphere"
	-- Box half extents, or { radius, radius, radius } for a sphere (scaled, STK metres).
	half: { number },
	-- Local-space centre of the mesh bounding box (scaled): body centre = node origin + R * center.
	center: { number },
	pos: { number }, -- node origin
	hpr: { number }, -- Irrlicht XYZ degrees
	scale: { number }?,
	-- Optional parent library transform in STK space (track_object.cpp:L160-L168, L320-L326) for library movers.
	parentPos: { number }?,
	parentHpr: { number }?,
	parentScale: { number }?,
	fps: number?,
	curves: { Ipo.CurveSpec }?,
	explode: boolean?,
	flatten: boolean?,
	reset: boolean?,
	mass: number?,
	friction: number?,
	restitution: number?,
	linearDamping: number?,
	angularDamping: number?,
	resetWhenBelow: number?,
	-- Scene `if=` condition (scripting.as predicate name or "false"); resolved by `evalCondition`.
	ifCond: string?,
	-- Optional compound local AABBs (STK metres) for sparse/multi-part `shape="exact"` movers.
	subBoxes: { { pos: { number }, half: { number } } }?,
	-- `on-kart-collision` script that only teleports the kart (scripting.as `Kart::teleportExact`): the spot's
	-- centre in STK metres. The converter exports it; see `TrackObjectWorld.teleportTrigger` for the touch volume.
	teleportTo: { number }?,
	-- Animations of this object run from the first tick of the race clock instead of from GO (OpenKart divergence,
	-- docs/divergences.md "Spell Lab"). Set by the add-on converter for specific maps.
	runBeforeGo: boolean?,
}

export type SubBox = {
	pos: Vec3,
	half: Vec3,
}

export type Body = {
	index: number,
	id: string,
	kind: string,
	shape: string,
	half: Vec3,
	center: Vec3,
	subBoxes: { SubBox }?,
	-- Radius of the horizontal circle around `pos` that contains the body at any orientation (a sphere's radius,
	-- a box's half diagonal). Derived from `half`; used to reject far-away kart/body pairs exactly.
	boundRadius: number,
	enabled: boolean,
	explode: boolean,
	flatten: boolean,
	reset: boolean,
	-- Body centre pose and kinematic velocity (movers: from the animation, movables: simulated).
	pos: Vec3,
	rot: Quat,
	linVel: Vec3,
	angVel: Vec3,
	-- Node (mesh origin) pose from the scene file, which the converter placed the visuals at.
	basePos: Vec3,
	baseRot: Quat,
	baseScale: Vec3,
	-- Optional parent library transform for library-nested movers.
	parentPos: Vec3?,
	parentRot: Quat?,
	parentScale: Vec3?,
	-- Mover animation
	anim: ThreeDAnimation.Animation?,
	peakUpVel: number,
	isBouncePad: boolean,
	-- Movable state
	mass: number,
	invMass: number,
	friction: number,
	restitution: number,
	linearDamping: number,
	angularDamping: number,
	resetWhenBelow: number?,
	initPos: Vec3,
	initRot: Quat,
	-- Where a kart that touches the teleport volume is put (STK metres), or nil.
	teleportTo: Vec3?,
	-- OpenKart-only: horizontal travel of this animated body is clamped to a disc-radius fraction (Spell Lab discs).
	clampTravel: boolean,
	asleep: boolean,
	restTicks: number,
	grounded: boolean,
	-- Last state sent to clients (`captureSync`).
	sentPos: Vec3?,
	sentVel: Vec3?,
	sentRot: Quat?,
}

-- A box of rising air (add-on `fan`): not a body, it only adds upward speed to what is inside.
export type Updraft = { pos: Vec3, half: Vec3, accel: number, riseSpeed: number }

export type World = {
	updrafts: { Updraft },
	bodies: { Body },
	byId: { [string]: Body },
	moverTick: number,
	gravity: number,
	-- Per-tick work lists, built once by `create` from the bodies that are enabled at load (in `bodies` order).
	-- Objects disabled by `if=false` or by the networking cap (hundreds on a library-heavy track such as
	-- cocoa_temple) cost nothing per tick. Nothing enables a body after `create`.
	collidable: { Body }, -- enabled, not "visual": kart contact
	dynamic: { Body }, -- enabled movables with mass: stepped, synced, reset
	animated: { Body }, -- enabled IPO movers: posed from the race tick
	-- `animated` minus "visual" bodies. Nothing in the simulation reads a visual body's pose (contact, sync and the
	-- presenter use `collidable`, `dynamic` and the time-based `getMoverNodePoseAtTime`), so the per-tick update
	-- skips them. Las Dunas has 126 of them.
	animatedSim: { Body },
	-- Enabled bodies with a `teleportTo` (a kart touching their trigger volume is moved to the spot).
	teleporters: { Body },
	-- Movers animate from tick 0 of the race clock (some spec asked for it) instead of from GO.
	runBeforeGo: boolean,
}

export type SyncEntry = {
	index: number,
	id: string,
	pos: { number },
	rot: { number },
	vel: { number },
	asleep: boolean,
}

export type ContactEvent = {
	body: Body,
	nx: number,
	nz: number,
	depth: number,
	effect: string?, -- "explode" | "flatten" | "reset"
}

local TrackObjectWorld = {}

local PHYSICS_DT = 1 / ThreeDAnimation.PHYSICS_HZ
local UP: Vec3 = { x = 0, y = 1, z = 0 }

local function vec(a: { number }?, d: number?): Vec3
	local v = a or {}
	local def = d or 0
	return { x = v[1] or def, y = v[2] or def, z = v[3] or def }
end

local function clampSpeedDamping(v: number, damping: number, dt: number): number
	-- Bullet: v *= pow(1 - damping, dt) (btRigidBody::applyDamping).
	return v * math.pow(math.max(0, 1 - damping), dt)
end

local function evalAtom(tok: string, reversed: boolean, raceType: string?): boolean
	local isBattle = raceType == "THREE_STRIKES" or raceType == "FREE_FOR_ALL" or raceType == "CAPTURE_THE_FLAG"
	local isRace = raceType == "NORMAL_RACE"
		or raceType == "TIME_TRIAL"
		or raceType == "LAP_TRIAL"
		or raceType == "FOLLOW_THE_LEADER"
	if tok == "istrackreverse" or tok == "isreverse" then
		return reversed
	elseif tok == "istracknotreverse" or tok == "isnotreverse" then
		return not reversed
	elseif tok == "iseasteregg" or tok == "egg-hunt" then
		return raceType == "EASTER_EGG_HUNT"
	elseif tok == "isnoteasteregg" then
		return raceType ~= "EASTER_EGG_HUNT"
	elseif tok == "isctf" or tok == "ctf" then
		return raceType == "CAPTURE_THE_FLAG"
	elseif tok == "isnotctf" then
		return raceType ~= "CAPTURE_THE_FLAG"
	elseif tok == "isbattle" or tok == "battle" then
		return isBattle
	elseif tok == "isnotbattle" then
		return not isBattle
	elseif tok == "issoccer" or tok == "soccer" then
		return raceType == "SOCCER"
	elseif tok == "isnotsoccer" then
		return raceType ~= "SOCCER"
	elseif tok == "is3strikes" or tok == "3strikes" then
		return raceType == "THREE_STRIKES"
	elseif tok == "isnot3strikes" then
		return raceType ~= "THREE_STRIKES"
	elseif tok == "isffa" or tok == "ffa" then
		return raceType == "FREE_FOR_ALL"
	elseif tok == "isnotffa" then
		return raceType ~= "FREE_FOR_ALL"
	elseif tok == "during-race" or tok == "isduringrace" then
		return isRace
	elseif tok == "hasflooding" then
		-- tracks/temple/scripting.as disables flooding in CTF and whenever AI karts are present (docs/divergences.md).
		return false
	elseif tok == "hasnoflooding" then
		return true
	elseif tok == "isnotnetworking" or tok == "maybelater" or tok == "false" then
		return false
	elseif tok == "isnetworking" or tok == "true" then
		return true
	elseif tok == "isnetworkingr" or tok == "istreverse" or tok == "istrackreverse" or tok == "isreverse" then
		return reversed
	elseif
		tok == "isnetworkingf"
		or tok == "istforward"
		or tok == "istrackforward"
		or tok == "istracknotreverse"
		or tok == "isnotreverse"
	then
		return not reversed
	end
	return true
end

local function trimStr(s: string): string
	return string.match(s, "^%s*(.-)%s*$") or ""
end

local function splitTopLevel(expr: string, sep: string): { string }?
	local parts: { string } = {}
	local depth = 0
	local start = 1
	local sepLen = #sep
	local i = 1
	while i <= #expr do
		local ch = string.sub(expr, i, i)
		if ch == "(" then
			depth += 1
		elseif ch == ")" then
			depth = math.max(0, depth - 1)
		elseif depth == 0 and string.sub(expr, i, i + sepLen - 1) == sep then
			table.insert(parts, trimStr(string.sub(expr, start, i - 1)))
			start = i + sepLen
			i += sepLen - 1
		end
		i += 1
	end
	if #parts == 0 then
		return nil
	end
	table.insert(parts, trimStr(string.sub(expr, start)))
	return parts
end

-- Scene `if=` predicates of the shipped tracks (scripting.as + track_object.cpp:L141-L148, L387-L443; docs/divergences.md).
-- Supports all STK mode tokens (ctf, battle, soccer, 3strikes, ffa, egg-hunt, during-race), negations (! / not),
-- and compound boolean expressions (&& / and / || / or).
function TrackObjectWorld.evalCondition(cond: string?, reversed: boolean, raceType: string?): boolean
	if cond == nil or cond == "" then
		return true
	end
	local s = trimStr(string.lower(cond))
	if s == "" then
		return true
	end
	while string.sub(s, 1, 1) == "(" and string.sub(s, -1) == ")" do
		local depth = 0
		local balanced = true
		for i = 1, #s - 1 do
			local ch = string.sub(s, i, i)
			if ch == "(" then
				depth += 1
			elseif ch == ")" then
				depth -= 1
				if depth == 0 then
					balanced = false
					break
				end
			end
		end
		if balanced then
			s = trimStr(string.sub(s, 2, -2))
		else
			break
		end
	end

	local orParts = splitTopLevel(s, "||") or splitTopLevel(s, " or ")
	if orParts ~= nil then
		for _, sub in orParts do
			if TrackObjectWorld.evalCondition(sub, reversed, raceType) then
				return true
			end
		end
		return false
	end

	local andParts = splitTopLevel(s, "&&") or splitTopLevel(s, " and ")
	if andParts ~= nil then
		for _, sub in andParts do
			if not TrackObjectWorld.evalCondition(sub, reversed, raceType) then
				return false
			end
		end
		return true
	end

	if string.sub(s, 1, 1) == "!" then
		return not TrackObjectWorld.evalCondition(string.sub(s, 2), reversed, raceType)
	elseif string.sub(s, 1, 4) == "not " then
		return not TrackObjectWorld.evalCondition(string.sub(s, 5), reversed, raceType)
	end

	return evalAtom(s, reversed, raceType)
end

--- Builds the world for one orientation of a track. `specs` is the emitted `trackObjects` list.
function TrackObjectWorld.create(specs: { ObjectSpec }?, reversed: boolean?, raceType: string?): World
	local world: World = {
		updrafts = {},
		bodies = {},
		byId = {},
		moverTick = 0,
		gravity = TrackObjectTuning.object.GRAVITY,
		collidable = {},
		dynamic = {},
		animated = {},
		animatedSim = {},
		teleporters = {},
		runBeforeGo = false,
	}
	local dynamicCount = 0
	local list: { ObjectSpec } = specs or {}
	local replaced: { [string]: boolean } = {}
	for _, spec in list do
		if spec.updraft == true and spec.replaces ~= nil then
			replaced[spec.replaces] = true
		end
	end
	for i, spec in list do
		if spec.updraft == true then
			table.insert(world.updrafts, {
				pos = vec(spec.pos),
				half = vec(spec.half),
				accel = spec.accel or 0,
				riseSpeed = spec.riseSpeed or 0,
			})
			continue
		end
		local center = vec(spec.center)
		local half = vec(spec.half)
		local scale = vec(spec.scale, 1)
		local hprRad = vec(spec.hpr)
		local isMovable = spec.kind == "movable"
		local mass = spec.mass or TrackObjectTuning.object.DEFAULT_MASS
		local dynamic = isMovable and mass > 0
		local enabled = TrackObjectWorld.evalCondition(spec.ifCond, reversed == true, raceType)
			and not replaced[spec.id]
		-- Once more than MAX_MOVEABLE_OBJECTS dynamic objects exist, every later object is disabled
		-- (track_object_manager.cpp:L78-L90).
		if dynamicCount > TrackObjectTuning.object.MAX_MOVEABLE_OBJECTS then
			enabled = false
		elseif dynamic and enabled then
			dynamicCount += 1
		end
		local nodeRot = ThreeDAnimation.quatFromHprDegrees(hprRad.x, hprRad.y, hprRad.z)
		local nodePos = vec(spec.pos)
		local parentPos: Vec3? = nil
		local parentRot: Quat? = nil
		local parentScale: Vec3? = nil
		if spec.parentPos ~= nil then
			parentPos = vec(spec.parentPos)
			local phpr = vec(spec.parentHpr)
			parentRot = ThreeDAnimation.quatFromHprDegrees(phpr.x, phpr.y, phpr.z)
			parentScale = vec(spec.parentScale, 1)
		end
		local anim: ThreeDAnimation.Animation? = nil
		if spec.curves ~= nil and #spec.curves > 0 and not dynamic then
			anim = ThreeDAnimation.new(spec.curves, spec.fps, nodePos, hprRad, scale)
		end
		local worldNodePos = nodePos
		local worldNodeRot = nodeRot
		local worldNodeScale = scale
		if parentPos ~= nil and parentRot ~= nil and parentScale ~= nil then
			local scaled =
				{ x = nodePos.x * parentScale.x, y = nodePos.y * parentScale.y, z = nodePos.z * parentScale.z }
			worldNodePos = Math3D.add(parentPos, Math3D.quatRotateVec(parentRot, scaled))
			worldNodeRot = Math3D.quatMul(parentRot, nodeRot)
			worldNodeScale = { x = scale.x * parentScale.x, y = scale.y * parentScale.y, z = scale.z * parentScale.z }
		end
		local bodyPos = Math3D.add(worldNodePos, Math3D.quatRotateVec(worldNodeRot, center))
		if dynamic then
			-- Dynamic bodies spawn half their height above the object origin (physical_object.cpp:L561-L565).
			bodyPos = Math3D.add(worldNodePos, { x = 0, y = half.y, z = 0 })
		end
		local subBoxes: { SubBox }? = nil
		local boundRadius = if spec.shape == "sphere" or spec.shape == "cylinder"
			then half.x
			else math.sqrt(half.x * half.x + half.y * half.y + half.z * half.z)
		if spec.subBoxes ~= nil and #spec.subBoxes > 0 then
			local listSb: { SubBox } = {}
			local maxR = 0.0
			for _, rawSb in ipairs(spec.subBoxes) do
				local sPos = vec(rawSb.pos)
				local sHalf = vec(rawSb.half)
				table.insert(listSb, { pos = sPos, half = sHalf })
				local offX = math.abs(sPos.x - center.x) + sHalf.x
				local offY = math.abs(sPos.y - center.y) + sHalf.y
				local offZ = math.abs(sPos.z - center.z) + sHalf.z
				maxR = math.max(maxR, math.sqrt(offX * offX + offY * offY + offZ * offZ))
			end
			subBoxes = listSb
			boundRadius = math.max(boundRadius, maxR)
		end
		local body: Body = {
			index = i,
			id = spec.id,
			kind = spec.kind,
			shape = spec.shape,
			half = half,
			center = center,
			subBoxes = subBoxes,
			boundRadius = boundRadius,
			enabled = enabled,
			explode = spec.explode == true,
			flatten = spec.flatten == true,
			reset = spec.reset == true,
			pos = bodyPos,
			rot = worldNodeRot,
			linVel = { x = 0, y = 0, z = 0 },
			angVel = { x = 0, y = 0, z = 0 },
			basePos = worldNodePos,
			baseRot = worldNodeRot,
			baseScale = worldNodeScale,
			parentPos = parentPos,
			parentRot = parentRot,
			parentScale = parentScale,
			anim = anim,
			clampTravel = spec.runBeforeGo == true and anim ~= nil,
			peakUpVel = 0,
			isBouncePad = false,
			mass = if dynamic then mass else 0,
			invMass = if dynamic then 1 / mass else 0,
			friction = spec.friction or TrackObjectTuning.object.DEFAULT_FRICTION,
			restitution = spec.restitution or TrackObjectTuning.object.DEFAULT_RESTITUTION,
			linearDamping = spec.linearDamping or TrackObjectTuning.object.DEFAULT_LINEAR_DAMPING,
			angularDamping = spec.angularDamping or TrackObjectTuning.object.DEFAULT_ANGULAR_DAMPING,
			resetWhenBelow = spec.resetWhenBelow,
			initPos = { x = bodyPos.x, y = bodyPos.y, z = bodyPos.z },
			initRot = nodeRot,
			teleportTo = if spec.teleportTo ~= nil then vec(spec.teleportTo, 0) else nil,
			asleep = false,
			restTicks = 0,
			grounded = false,
		}
		if
			anim ~= nil
			and not dynamic
			and spec.kind ~= "visual"
			and not (body.explode or body.reset or body.flatten)
			and anim.duration > 0.05
			and anim.duration <= 5.0
		then
			local samples = 64
			local stepDt = anim.duration / samples
			local maxUp = 0.0
			local minX, maxX = math.huge, -math.huge
			local minZ, maxZ = math.huge, -math.huge
			local prevP: Vec3? = nil
			for s = 0, samples do
				local pose = ThreeDAnimation.poseAtTime(anim, s * stepDt)
				local p = Math3D.add(pose.pos, Math3D.quatRotateVec(pose.rot, body.center))
				if body.parentPos ~= nil and body.parentRot ~= nil and body.parentScale ~= nil then
					local ps = body.parentScale
					local scaled = { x = pose.pos.x * ps.x, y = pose.pos.y * ps.y, z = pose.pos.z * ps.z }
					local wPos = Math3D.add(body.parentPos, Math3D.quatRotateVec(body.parentRot, scaled))
					local wRot = Math3D.quatMul(body.parentRot, pose.rot)
					p = Math3D.add(wPos, Math3D.quatRotateVec(wRot, body.center))
				end
				minX = math.min(minX, p.x)
				maxX = math.max(maxX, p.x)
				minZ = math.min(minZ, p.z)
				maxZ = math.max(maxZ, p.z)
				if prevP ~= nil then
					local vy = (p.y - prevP.y) / stepDt
					if vy > maxUp then
						maxUp = vy
					end
				end
				prevP = p
			end
			if maxUp >= 5.0 and (maxX - minX) < 0.5 and (maxZ - minZ) < 0.5 then
				body.peakUpVel = maxUp
				body.isBouncePad = true
			end
		end
		table.insert(world.bodies, body)
		world.byId[spec.id] = body
		if enabled then
			if spec.kind ~= "visual" then
				table.insert(world.collidable, body)
			end
			if body.teleportTo ~= nil then
				table.insert(world.teleporters, body)
			end
			if spec.runBeforeGo == true and anim ~= nil then
				world.runBeforeGo = true
			end
			if dynamic then
				table.insert(world.dynamic, body)
			end
			if anim ~= nil then
				table.insert(world.animated, body)
				if spec.kind ~= "visual" then
					table.insert(world.animatedSim, body)
				end
			end
		end
	end
	TrackObjectWorld.setMoverTick(world, 0)
	return world
end

function TrackObjectWorld.isDynamic(body: Body): boolean
	return body.invMass > 0
end

local function composeMoverNodePose(body: Body, timeSec: number): (Vec3, Quat, Vec3)
	local anim = body.anim :: ThreeDAnimation.Animation
	local pose = ThreeDAnimation.poseAtTime(anim, math.max(0, timeSec))
	if body.parentPos ~= nil and body.parentRot ~= nil and body.parentScale ~= nil then
		local ps = body.parentScale
		local scaled = { x = pose.pos.x * ps.x, y = pose.pos.y * ps.y, z = pose.pos.z * ps.z }
		local wPos = Math3D.add(body.parentPos, Math3D.quatRotateVec(body.parentRot, scaled))
		local wRot = Math3D.quatMul(body.parentRot, pose.rot)
		local wScale = { x = pose.scale.x * ps.x, y = pose.scale.y * ps.y, z = pose.scale.z * ps.z }
		return wPos, wRot, wScale
	end
	return pose.pos, pose.rot, pose.scale
end

-- Node (mesh origin) pose of an animated mover at `timeSec`.
local function moverBodyPose(body: Body, timeSec: number): (Vec3, Quat)
	local nodePos, nodeRot = composeMoverNodePose(body, timeSec)
	return Math3D.add(nodePos, Math3D.quatRotateVec(nodeRot, body.center)), nodeRot
end

--- Keeps a clamped mover's horizontal offset from its placed position within a fraction of its own radius, so a
--- disc can never swing past the road edge it was placed inside. Upstream curves for these discs are vertical-only,
--- so this never changes exported data; it guards edited or re-exported curves.
local function clampHorizontalTravel(body: Body, pos: Vec3): Vec3
	local limit = math.max(body.half.x, body.half.z) * TrackObjectTuning.moverClamp.LATERAL_RADIUS_FRACTION
	local dx, dz = pos.x - body.initPos.x, pos.z - body.initPos.z
	local d = math.sqrt(dx * dx + dz * dz)
	if d <= limit or d < 1e-9 then
		return pos
	end
	local k = limit / d
	return { x = body.initPos.x + dx * k, y = pos.y, z = body.initPos.z + dz * k }
end

--- Poses every mover for `ticksSinceGo` (World::getTicksSinceStart: 0 until GO) and derives its velocity from the
--- previous tick, as Bullet does for kinematic bodies (btRigidBody.cpp:L108-L124).
local function poseMovers(world: World, bodies: { Body }, tick: number)
	world.moverTick = tick
	for _, body in bodies do
		if body.anim ~= nil and body.enabled then
			local t = ThreeDAnimation.ticksToTime(tick)
			local pos, rot = moverBodyPose(body, t)
			if body.clampTravel then
				pos = clampHorizontalTravel(body, pos)
			end
			local prevPos, prevRot = pos, rot
			if tick > 0 then
				prevPos, prevRot = moverBodyPose(body, ThreeDAnimation.ticksToTime(tick - 1))
				if body.clampTravel then
					prevPos = clampHorizontalTravel(body, prevPos)
				end
			end
			body.pos = pos
			body.rot = rot
			body.linVel = Math3D.scale(Math3D.sub(pos, prevPos), 1 / PHYSICS_DT)
			-- Angular velocity from the rotation delta: q * conj(prev) = (cos(a/2), axis * sin(a/2)).
			local dq = Math3D.quatMul(rot, Math3D.quatConjugate(prevRot))
			if dq.w < 0 then
				dq = { w = -dq.w, x = -dq.x, y = -dq.y, z = -dq.z }
			end
			local s = math.sqrt(dq.x * dq.x + dq.y * dq.y + dq.z * dq.z)
			if s > 1e-9 then
				local angle = 2 * math.atan2(s, dq.w)
				body.angVel = Math3D.scale({ x = dq.x / s, y = dq.y / s, z = dq.z / s }, angle / PHYSICS_DT)
			else
				body.angVel = { x = 0, y = 0, z = 0 }
			end
		end
	end
end

function TrackObjectWorld.setMoverTick(world: World, ticksSinceGo: number)
	poseMovers(world, world.animated, math.max(0, ticksSinceGo))
end

--- Per-tick variant for the simulation loops (client live and replay ticks, server): poses only the movers that
--- kart contact can touch. Visual-only movers keep their last pose; the presenter animates them from the clock.
function TrackObjectWorld.setSimMoverTick(world: World, ticksSinceGo: number)
	poseMovers(world, world.animatedSim, math.max(0, ticksSinceGo))
end

--- Race tick (from tick 0 of the race clock) -> ticks since GO, the clock IPO animations run on.
function TrackObjectWorld.ticksSinceGo(raceTick: number): number
	return math.max(0, raceTick - RaceState.GO_TICK)
end

--- The tick the movers of `world` are posed at for `raceTick`: ticks since GO (World::getTicksSinceStart, which does
--- not count the READY and SET phases), or the plain race tick on a world that asked for movers that run from load.
function TrackObjectWorld.moverTicks(world: World, raceTick: number): number
	if world.runBeforeGo then
		return math.max(0, raceTick)
	end
	return TrackObjectWorld.ticksSinceGo(raceTick)
end

--- The touch volume of a teleporter body: a vertical cylinder around where the object was placed (a pushed-away
--- movable does not take its trigger along). It is much larger than the mesh so that any approach, including a kart
--- that is airborne off a ramp, reaches it, yet short enough not to catch a road that passes far above.
function TrackObjectWorld.teleportTrigger(body: Body): (Vec3, number, number, number)
	local tune = TrackObjectTuning.teleport
	local radius = math.max(body.half.x, body.half.z) + tune.PAD_RADIUS_M
	local baseY = body.initPos.y - body.half.y
	local lowY = baseY - tune.REACH_BELOW_M
	local highY = baseY + 2 * body.half.y + tune.REACH_ABOVE_M
	return body.initPos, radius, lowY, highY
end

--- True when a kart origin at `pos` is inside the teleporter's trigger volume.
function TrackObjectWorld.inTeleportTrigger(body: Body, pos: Vec3): boolean
	local centre, radius, lowY, highY = TrackObjectWorld.teleportTrigger(body)
	local dx, dz = pos.x - centre.x, pos.z - centre.z
	return dx * dx + dz * dz <= radius * radius and pos.y >= lowY and pos.y <= highY
end

--- Pose of the mesh origin of a body (for visuals), given its body-centre pose.
function TrackObjectWorld.getNodePose(body: Body): (Vec3, Quat)
	return Math3D.sub(body.pos, Math3D.quatRotateVec(body.rot, body.center)), body.rot
end

--- Mover node pose and scale at a continuous time (rendering between physics ticks).
function TrackObjectWorld.getMoverNodePoseAtTime(body: Body, timeSec: number): (Vec3?, Quat?, Vec3?)
	if body.anim == nil then
		return nil, nil, nil
	end
	return composeMoverNodePose(body, timeSec)
end

-- ---------------------------------------------------------------------------------------------
-- Kart contact
-- ---------------------------------------------------------------------------------------------

type Pt = { x: number, z: number }

local function cross2(o: Pt, a: Pt, b: Pt): number
	return (a.x - o.x) * (b.z - o.z) - (a.z - o.z) * (b.x - o.x)
end

-- Andrew's monotone chain; returns the hull in counter-clockwise order.
local function convexHull(points: { Pt }): { Pt }
	local pts = table.clone(points)
	table.sort(pts, function(a, b)
		if a.x ~= b.x then
			return a.x < b.x
		end
		return a.z < b.z
	end)
	local n = #pts
	if n < 3 then
		return pts
	end
	local hull: { Pt } = {}
	for i = 1, n do
		while #hull >= 2 and cross2(hull[#hull - 1], hull[#hull], pts[i]) <= 0 do
			table.remove(hull)
		end
		table.insert(hull, pts[i])
	end
	local lower = #hull + 1
	for i = n - 1, 1, -1 do
		while #hull >= lower and cross2(hull[#hull - 1], hull[#hull], pts[i]) <= 0 do
			table.remove(hull)
		end
		table.insert(hull, pts[i])
	end
	table.remove(hull)
	return hull
end

-- Vertical extent and horizontal outline of a body in world space.
local function bodyOutline(body: Body): ({ Pt }?, number, number)
	if body.shape == "sphere" then
		return nil, body.pos.y - body.half.x, body.pos.y + body.half.x
	end
	if body.shape == "cylinder" then
		return nil, body.pos.y - body.half.y, body.pos.y + body.half.y
	end
	local right, up, fwd = Math3D.quatBasis(body.rot)
	local corners: { Pt } = {}
	local minY, maxY = math.huge, -math.huge
	for _, sx in { -1, 1 } do
		for _, sy in { -1, 1 } do
			for _, sz in { -1, 1 } do
				local c = Math3D.add(
					body.pos,
					Math3D.add(
						Math3D.scale(right, sx * body.half.x),
						Math3D.add(Math3D.scale(up, sy * body.half.y), Math3D.scale(fwd, sz * body.half.z))
					)
				)
				table.insert(corners, { x = c.x, z = c.z })
				minY = math.min(minY, c.y)
				maxY = math.max(maxY, c.y)
			end
		end
	end
	return convexHull(corners), minY, maxY
end

local function project(points: { Pt }, ax: number, az: number): (number, number)
	local lo, hi = math.huge, -math.huge
	for _, p in points do
		local d = p.x * ax + p.z * az
		lo = math.min(lo, d)
		hi = math.max(hi, d)
	end
	return lo, hi
end

-- SAT between two convex polygons. Returns depth and the normal pointing from `obstacle` toward `kart`.
local function polygonContact(kart: { Pt }, obstacle: { Pt }): (number?, number?, number?)
	local bestDepth, bestX, bestZ = math.huge, 0.0, 0.0
	for _, poly in { kart, obstacle } do
		local n = #poly
		for i = 1, n do
			local a, b = poly[i], poly[i % n + 1]
			local ex, ez = b.x - a.x, b.z - a.z
			local len = math.sqrt(ex * ex + ez * ez)
			if len > 1e-9 then
				local ax, az = ez / len, -ex / len
				local k0, k1 = project(kart, ax, az)
				local o0, o1 = project(obstacle, ax, az)
				local overlap = math.min(k1, o1) - math.max(k0, o0)
				if overlap <= 0 then
					return nil
				end
				if overlap < bestDepth then
					bestDepth, bestX, bestZ = overlap, ax, az
				end
			end
		end
	end
	if bestDepth == math.huge then
		return nil
	end
	local kc, oc = { x = 0.0, z = 0.0 }, { x = 0.0, z = 0.0 }
	for _, p in kart do
		kc.x += p.x / #kart
		kc.z += p.z / #kart
	end
	for _, p in obstacle do
		oc.x += p.x / #obstacle
		oc.z += p.z / #obstacle
	end
	if (kc.x - oc.x) * bestX + (kc.z - oc.z) * bestZ < 0 then
		bestX, bestZ = -bestX, -bestZ
	end
	return bestDepth, bestX, bestZ
end

-- Circle (sphere) against the kart rectangle; normal points from the circle toward the kart.
local function circleContact(
	rightX: number,
	rightZ: number,
	fwdX: number,
	fwdZ: number,
	cx: number,
	cz: number,
	kartCx: number,
	kartCz: number,
	hw: number,
	hl: number,
	radius: number
): (number?, number?, number?)
	local dx, dz = cx - kartCx, cz - kartCz
	local u = dx * rightX + dz * rightZ
	local w = dx * fwdX + dz * fwdZ
	local qu, qw = math.clamp(u, -hw, hw), math.clamp(w, -hl, hl)
	local ex, ez = u - qu, w - qw
	local dist = math.sqrt(ex * ex + ez * ez)
	if dist > radius then
		return nil
	end
	if dist > 1e-6 then
		-- Direction from the circle centre to the closest rectangle point, in world space.
		local lx, lz = -ex / dist, -ez / dist
		return radius - dist, lx * rightX + lz * fwdX, lx * rightZ + lz * fwdZ
	end
	-- Centre inside the rectangle: leave through the nearest side.
	local pu, pw = hw - math.abs(u), hl - math.abs(w)
	if pu < pw then
		local s = if u >= 0 then -1 else 1
		return radius + pu, s * rightX, s * rightZ
	end
	local s = if w >= 0 then -1 else 1
	return radius + pw, s * fwdX, s * fwdZ
end

local function kartFootprint(state: KartSolver.KartState): ({ Pt }, Vec3, Vec3)
	local right, _, fwd = Math3D.quatBasis(state.rot)
	local rl = math.sqrt(right.x * right.x + right.z * right.z)
	local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
	local r = if rl > 1e-6 then { x = right.x / rl, y = 0, z = right.z / rl } else { x = 1, y = 0, z = 0 }
	local f = if fl > 1e-6 then { x = fwd.x / fl, y = 0, z = fwd.z / fl } else { x = 0, y = 0, z = 1 }
	local hw, hl = 0.5 * state.profile.width, 0.5 * state.profile.length
	local poly: { Pt } = {}
	for _, p in { { -1, -1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } } do
		table.insert(poly, {
			x = state.pos.x + r.x * hw * p[1] + f.x * hl * p[2],
			z = state.pos.z + r.z * hw * p[1] + f.z * hl * p[2],
		})
	end
	return poly, r, f
end

--- Horizontal contact between one kart and one body: depth > 0 and the normal pointing at the kart.
local function boxOutlineAndY(worldCenter: Vec3, rot: Quat, half: Vec3): ({ Pt }, number, number)
	local right, up, fwd = Math3D.quatBasis(rot)
	local corners: { Pt } = {}
	local minY, maxY = math.huge, -math.huge
	for _, sx in { -1, 1 } do
		for _, sy in { -1, 1 } do
			for _, sz in { -1, 1 } do
				local c = Math3D.add(
					worldCenter,
					Math3D.add(
						Math3D.scale(right, sx * half.x),
						Math3D.add(Math3D.scale(up, sy * half.y), Math3D.scale(fwd, sz * half.z))
					)
				)
				table.insert(corners, { x = c.x, z = c.z })
				minY = math.min(minY, c.y)
				maxY = math.max(maxY, c.y)
			end
		end
	end
	return convexHull(corners), minY, maxY
end

function TrackObjectWorld.testContact(body: Body, state: KartSolver.KartState): (number?, number?, number?)
	if not body.enabled or body.kind == "visual" then
		return nil
	end
	local kartBottom = state.pos.y
	local kartTop = state.pos.y + state.profile.collisionHeight
	local tuning = TrackObjectTuning.object
	local poly, r, f = kartFootprint(state)
	if body.subBoxes ~= nil and #body.subBoxes > 0 then
		local nodePos, nodeRot = TrackObjectWorld.getNodePose(body)
		local bestDepth: number? = nil
		local bestNx: number? = nil
		local bestNz: number? = nil
		for _, sb in ipairs(body.subBoxes) do
			local sbWorld = Math3D.add(nodePos, Math3D.quatRotateVec(nodeRot, sb.pos))
			local outline, minY, maxY = boxOutlineAndY(sbWorld, nodeRot, sb.half)
			if
				kartBottom < maxY - tuning.STEP_OVER_CLEARANCE_M
				and math.min(kartTop, maxY) - math.max(kartBottom, minY) >= tuning.MIN_VERTICAL_OVERLAP_M
			then
				local d, nx, nz = polygonContact(poly, outline)
				if d ~= nil and (bestDepth == nil or d > bestDepth) then
					bestDepth, bestNx, bestNz = d, nx, nz
				end
			end
		end
		return bestDepth, bestNx, bestNz
	end
	local outline, minY, maxY = bodyOutline(body)
	-- Driving over a low object rather than into it.
	if kartBottom >= maxY - tuning.STEP_OVER_CLEARANCE_M then
		return nil
	end
	if math.min(kartTop, maxY) - math.max(kartBottom, minY) < tuning.MIN_VERTICAL_OVERLAP_M then
		return nil
	end
	if outline == nil then
		return circleContact(
			r.x,
			r.z,
			f.x,
			f.z,
			body.pos.x,
			body.pos.z,
			state.pos.x,
			state.pos.z,
			0.5 * state.profile.width,
			0.5 * state.profile.length,
			body.half.x
		)
	end
	return polygonContact(poly, outline)
end

--- Resolves one kart against every enabled body (physics.cpp:L239-L297, L679-L694). Call after the kart's step.
--- Karts in an animation are out of the physics world and skipped (abstract_kart_animation.cpp:L67).
function TrackObjectWorld.collideKart(world: World, state: KartSolver.KartState, worldTicks: number): { ContactEvent }
	local events: { ContactEvent } = {}
	if KartSolver.isCountdownHold(state) or KartSolver.isDriverInputSuppressed(state) then
		return events
	end
	TrackObjectWorld.carryKart(world, state)
	-- Teleporters (scripting.as `Kart::teleportExact`): the kart is put on the spot, keeping heading and speed. Their
	-- volume is wider than the mesh, so they are tested before the mesh pre-reject below and never pushed by.
	for _, body in world.teleporters do
		if body.enabled and body.teleportTo ~= nil and TrackObjectWorld.inTeleportTrigger(body, state.pos) then
			local spot = body.teleportTo :: Vec3
			state.pos = { x = spot.x, y = spot.y, z = spot.z }
			state.isOnGround = false
			table.insert(events, { body = body, nx = 0, nz = 0, depth = 0, effect = "teleport" })
			return events
		end
	end
	-- Exact horizontal pre-reject: the kart footprint is a rectangle centred on `state.pos` (circumradius
	-- reach) and the body's outline lies within `boundRadius` of `body.pos`, so shapes that overlap have centres
	-- no further apart than the sum. Pairs beyond it skip `testContact` (and its per-call outline / hull
	-- allocation) without changing any result.
	local kartX, kartZ = state.pos.x, state.pos.z
	local halfW, halfL = 0.5 * state.profile.width, 0.5 * state.profile.length
	local reach = math.sqrt(halfW * halfW + halfL * halfL)
	for _, body in world.collidable do
		if not body.enabled or body.kind == "visual" then
			continue
		end
		local dx, dz = body.pos.x - kartX, body.pos.z - kartZ
		local maxDist = reach + body.boundRadius
		if dx * dx + dz * dz > maxDist * maxDist then
			continue
		end
		-- Bounce pads (e.g. bouncy-plungers PlungerBoing*) MUST be handled before testContact:
		-- grounded karts riding on top (pos.y ≈ bodyMaxY + 0.29) are above STEP_OVER_CLEARANCE_M so
		-- testContact returns nil, and non-rising ticks would otherwise shove karts sideways off the pad.
		if body.isBouncePad then
			local _, bodyMinY, bodyMaxY = bodyOutline(body)
			local insidePad = false
			if body.shape == "cylinder" or body.shape == "sphere" then
				local rPad = body.half.x + reach
				insidePad = (dx * dx + dz * dz) <= rPad * rPad
			else
				local rel = Math3D.quatRotateVec(
					Math3D.quatConjugate(body.rot),
					{ x = kartX - body.pos.x, y = 0, z = kartZ - body.pos.z }
				)
				insidePad = math.abs(rel.x) <= (body.half.x + halfW) and math.abs(rel.z) <= (body.half.z + halfL)
			end
			if insidePad and state.pos.y >= bodyMinY - 0.5 and state.pos.y <= bodyMaxY + 1.2 then
				if body.linVel.y > 0.5 then
					local launchVy = math.clamp(body.peakUpVel * 1.45 + 3.0, 18.0, 23.0)
					if state.linVel.y < launchVy * 0.75 then
						state.pos.y = math.max(state.pos.y, bodyMaxY + 0.12)
						state.linVel.y = math.max(state.linVel.y, launchVy)
						state.isOnGround = false
						table.insert(events, { body = body, nx = 0, nz = 0, depth = 0, effect = "bounce" })
					end
				end
				continue
			end
		end
		local depth, nx, nz = TrackObjectWorld.testContact(body, state)
		if depth == nil then
			continue
		end
		local nxN, nzN = nx :: number, nz :: number
		local effect: string? = nil
		-- reset > explode > flatten (physics.cpp:L257-L289).
		if body.reset then
			effect = "reset"
			state.resetTriggered = true
		elseif body.explode then
			effect = "explode"
			KartSolver.triggerExplosion(state, worldTicks, true)
		elseif body.flatten then
			effect = "flatten"
			KartSolver.applySquashHit(state, nil, nil, worldTicks)
		end
		-- The kart may have just been exploded (it then leaves physics): no push on this tick.
		if not KartSolver.isDriverInputSuppressed(state) then
			-- Legacy fallback for rising non-periodic kinematic pads without precomputed peakUpVel.
			local _, _, bodyMaxY = bodyOutline(body)
			local isRisingPad = body.invMass == 0
				and body.linVel.y > 1.5
				and (state.pos.y >= bodyMaxY - 1.2 or body.half.y <= 1.5)
			if isRisingPad then
				local launchVy = math.clamp(body.linVel.y * 1.45 + 6.0, 18.0, 23.0)
				state.pos.y = math.max(state.pos.y, bodyMaxY + 0.08)
				state.linVel.y = math.max(state.linVel.y, launchVy)
				state.isOnGround = false
				table.insert(events, { body = body, nx = 0, nz = 0, depth = depth, effect = "bounce" })
				continue
			end
			local r = Math3D.sub(state.pos, body.pos)
			-- A rolling dynamic sphere's spin (w = up x v / r) cancels its linear speed at ground height, so the
			-- surface velocity at the kart origin read as zero and every tick re-applied the full impulse
			-- (ball speed ~2x the kart's). Its contact velocity is its linear velocity; spin matters only for movers.
			local vel = if body.shape == "sphere" and body.invMass > 0
				then body.linVel
				else Math3D.add(body.linVel, Math3D.cross(body.angVel, r))
			local impulse = KartSolver.applyObstacleContact(state, nxN, nzN, depth, vel.x, vel.z, body.invMass)
			if impulse > 0 and body.invMass > 0 then
				-- Equal and opposite impulse on the object, which wakes up.
				body.linVel = {
					x = body.linVel.x - nxN * impulse * body.invMass,
					y = body.linVel.y,
					z = body.linVel.z - nzN * impulse * body.invMass,
				}
				-- Cap the speed a kart hit can impart (OpenKart divergence, see TrackObjectTuning.object).
				local maxSpeed = TrackObjectTuning.object.MAX_IMPACT_SPEED_MPS
				local hSpeed = math.sqrt(body.linVel.x * body.linVel.x + body.linVel.z * body.linVel.z)
				-- Light bodies (mass <= LIGHT_BODY_MAX_MASS_KG) take the full mass-ratio impulse, uncapped.
				local isLight = body.invMass * TrackObjectTuning.object.LIGHT_BODY_MAX_MASS_KG >= 1.0
				if not isLight and hSpeed > maxSpeed then
					local k = maxSpeed / hSpeed
					body.linVel = { x = body.linVel.x * k, y = body.linVel.y, z = body.linVel.z * k }
				end
				body.asleep = false
				body.restTicks = 0
			end
		end
		table.insert(events, { body = body, nx = nxN, nz = nzN, depth = depth, effect = effect })
	end
	return events
end

-- ---------------------------------------------------------------------------------------------
-- Projectiles
-- ---------------------------------------------------------------------------------------------

-- PhysicalObject::handleExplosion (physical_object.cpp:L719-L751): a direct hit pushes along +Z, a nearby blast
-- away from its centre with impulse / distance.
function TrackObjectWorld.applyExplosion(body: Body, centre: Vec3, directHit: boolean)
	if body.invMass <= 0 then
		return
	end
	local impulse: Vec3
	if directHit then
		impulse = { x = 0, y = 0, z = TrackObjectTuning.object.EXPLOSION_IMPULSE }
	else
		local diff = Math3D.sub(body.pos, centre)
		local lenSq = math.max(Math3D.lenSq(diff), 1.0)
		impulse = Math3D.scale(diff, TrackObjectTuning.object.EXPLOSION_IMPULSE / lenSq)
	end
	body.linVel = Math3D.add(body.linVel, Math3D.scale(impulse, body.invMass))
	body.asleep = false
	body.restTicks = 0
end

local proxyCache: { [World]: { { body: Body, proxy: Flyable.ObjectProxy } } } = setmetatable({}, { __mode = "k" }) :: any

-- The movables as `Flyable.step` objects (physics.cpp:L342-L367). Call once per tick, before stepping them.
function TrackObjectWorld.flyableObjects(world: World): { Flyable.ObjectProxy }
	local cached = proxyCache[world]
	if cached == nil then
		cached = {}
		for _, body in world.dynamic do
			local isSphere = body.shape == "sphere"
			local proxy: Flyable.ObjectProxy = {
				pos = body.pos,
				prevPos = body.pos,
				radius = if isSphere then body.half.x else math.max(body.half.x, body.half.z),
				halfHeight = body.half.y,
				isSphere = isSphere,
				onHit = function(_ownerId: number) end,
				onExplosion = function(centre: Vec3, directHit: boolean)
					TrackObjectWorld.applyExplosion(body, centre, directHit)
				end,
			}
			table.insert(cached, { body = body, proxy = proxy })
		end
		proxyCache[world] = cached
	end
	local out: { Flyable.ObjectProxy } = {}
	for _, entry in cached do
		entry.proxy.prevPos = entry.proxy.pos
		entry.proxy.pos = entry.body.pos
		table.insert(out, entry.proxy)
	end
	return out
end

-- Everything a projectile can hit besides karts: the movables plus `extra` (the soccer ball / puck). Upstream's
-- flyables collide with every physical object in every mode (physics.cpp:L342-L367). A new list on every call.
function TrackObjectWorld.flyableObjectsWith(world: World, extra: { Flyable.ObjectProxy }?): { Flyable.ObjectProxy }
	local out = TrackObjectWorld.flyableObjects(world)
	if extra ~= nil then
		table.move(extra, 1, #extra, #out + 1, out)
	end
	return out
end

-- ---------------------------------------------------------------------------------------------
-- Moving decks
-- ---------------------------------------------------------------------------------------------

-- Upstream adds every kinematic mover to the Bullet world, so wheel rays hit it and the contact carries the kart
-- (btKart.cpp:L366-L409 rays, physical_object.cpp:L668-L673). Here the wheels only see the track surfaces, so an
-- animated box that only pushes (no explode / reset / flatten) also offers its top face to the rays and carries
-- a kart standing on it (docs/divergences.md).
local function isDeck(body: Body): boolean
	return body.enabled
		and body.anim ~= nil
		and body.kind ~= "visual"
		and body.shape ~= "sphere"
		and not (body.explode or body.reset or body.flatten)
end

local function toBodyFrame(pos: Vec3, rot: Quat, p: Vec3): Vec3
	return Math3D.quatRotateVec(Math3D.quatConjugate(rot), Math3D.sub(p, pos))
end

--- Nearest deck top face crossed by a downward ray, or nil. `dir` is a unit vector.
function TrackObjectWorld.raycastDecks(world: World, origin: Vec3, dir: Vec3, length: number): KartSolver.RayHit?
	if dir.y >= -1e-3 then
		return nil
	end
	local best: KartSolver.RayHit? = nil
	for _, body in world.collidable do
		if not isDeck(body) then
			continue
		end
		local dx, dz = body.pos.x - origin.x, body.pos.z - origin.z
		local reach = body.boundRadius + length
		if dx * dx + dz * dz > reach * reach then
			continue
		end
		local o = toBodyFrame(body.pos, body.rot, origin)
		local d = Math3D.quatRotateVec(Math3D.quatConjugate(body.rot), dir)
		-- Only the local +Y face: a ray starting below it is inside or beside the box and hits nothing.
		if d.y >= -1e-6 or o.y < body.half.y then
			continue
		end
		local t = (body.half.y - o.y) / d.y
		if t > length or (best ~= nil and t >= best.distance) then
			continue
		end
		local hx, hz = o.x + d.x * t, o.z + d.z * t
		local inside = if body.shape == "cylinder"
			then hx * hx + hz * hz <= body.half.x * body.half.x
			else math.abs(hx) <= body.half.x and math.abs(hz) <= body.half.z
		if inside then
			best = {
				distance = t,
				point = { x = origin.x + dir.x * t, y = origin.y + dir.y * t, z = origin.z + dir.z * t },
				normal = Math3D.quatRotateVec(body.rot, { x = 0, y = 1, z = 0 }),
			}
		end
	end
	return best
end

--- Rising air at `pos`: adds upward speed to `vel` until it rises at the zone's speed. Horizontal momentum is
--- untouched and gravity brings the body down again above the zone.
function TrackObjectWorld.applyUpdraft(world: World, pos: Vec3, vel: Vec3, dt: number)
	for _, zone in world.updrafts do
		if
			vel.y < zone.riseSpeed
			and math.abs(pos.x - zone.pos.x) <= zone.half.x
			and math.abs(pos.y - zone.pos.y) <= zone.half.y
			and math.abs(pos.z - zone.pos.z) <= zone.half.z
		then
			vel.y = math.min(vel.y + zone.accel * dt, zone.riseSpeed)
		end
	end
end

--- `base` with the moving decks of `getWorld()` added to its raycast and its updrafts to the kart and ball step. The getter is read on every ray because a
--- race restart builds a new world.
function TrackObjectWorld.wrapQuery(base: KartSolver.WorldQuery, getWorld: () -> World): KartSolver.WorldQuery
	local wrapped = table.clone(base) :: any
	wrapped.raycast = function(origin: Vec3, dir: Vec3, length: number): KartSolver.RayHit?
		local hit = base.raycast(origin, dir, length)
		local deck = TrackObjectWorld.raycastDecks(getWorld(), origin, dir, if hit ~= nil then hit.distance else length)
		return deck or hit
	end
	wrapped.updraft = function(pos: Vec3, vel: Vec3, dt: number)
		TrackObjectWorld.applyUpdraft(getWorld(), pos, vel, dt)
	end
	return wrapped
end

--- Moves a grounded kart standing on a deck by the deck's motion since the previous tick. A pure function of the
--- kart pose and the mover tick, so client prediction and server agree without extra state.
function TrackObjectWorld.carryKart(world: World, state: KartSolver.KartState)
	local tick = world.moverTick
	if tick <= 0 or not state.isOnGround then
		return
	end
	local tuning = TrackObjectTuning.object
	for _, body in world.collidable do
		if not isDeck(body) then
			continue
		end
		local dx, dz = body.pos.x - state.pos.x, body.pos.z - state.pos.z
		local reach = body.boundRadius + tuning.DECK_CARRY_REACH_M
		if dx * dx + dz * dz > reach * reach then
			continue
		end
		local prevPos, prevRot = moverBodyPose(body, ThreeDAnimation.ticksToTime(tick - 1))
		local at = toBodyFrame(prevPos, prevRot, state.pos)
		local height = at.y - body.half.y
		local inside = if body.shape == "cylinder"
			then at.x * at.x + at.z * at.z <= body.half.x * body.half.x
			else math.abs(at.x) <= body.half.x and math.abs(at.z) <= body.half.z
		if inside and height >= -tuning.DECK_CARRY_BELOW_M and height <= tuning.DECK_CARRY_ABOVE_M then
			local turn = Math3D.quatMul(body.rot, Math3D.quatConjugate(prevRot))
			state.pos = Math3D.add(body.pos, Math3D.quatRotateVec(body.rot, at))
			state.rot = Math3D.quatNormalize(Math3D.quatMul(turn, state.rot))
			return
		end
	end
end

-- ---------------------------------------------------------------------------------------------
-- Movable dynamics
-- ---------------------------------------------------------------------------------------------

local function resetBody(body: Body)
	body.pos = { x = body.initPos.x, y = body.initPos.y, z = body.initPos.z }
	body.rot = body.initRot
	body.linVel = { x = 0, y = 0, z = 0 }
	body.angVel = { x = 0, y = 0, z = 0 }
	body.asleep = false
	body.restTicks = 0
	body.grounded = false
end

--- Back to the start-of-race state (PhysicalObject::reset, physical_object.cpp:L708-L718).
function TrackObjectWorld.reset(world: World)
	for _, body in world.dynamic do
		if TrackObjectWorld.isDynamic(body) then
			resetBody(body)
			body.sentPos, body.sentVel, body.sentRot = nil, nil, nil
		end
	end
	TrackObjectWorld.setMoverTick(world, 0)
end

local WALL_DIRS: { Vec3 } = {}
for k = 0, 7 do
	local a = k * math.pi / 4
	table.insert(WALL_DIRS, { x = math.cos(a), y = 0, z = math.sin(a) })
end

--- Static walls vs a movable: Bullet collides every dynamic `PhysicalObject` with the track's triangle mesh
--- (physics.cpp:L239-L297 world; triangle_mesh.cpp:L199 restitution 0.8), including `physics-only` static objects
--- (track.cpp:L882-L903). A fan of horizontal rays plus a sweep along the step stands in for the contact manifold
--- (same approach as SoccerBall.gatherPlanes). Only steep surfaces (|ny| < 0.7): the floor is the ground ray's job.
local function collideWalls(body: Body, worldQuery: KartSolver.WorldQuery, prev: Vec3, pos: Vec3, v: Vec3)
	local radius = if body.shape == "sphere" or body.shape == "cylinder"
		then body.half.x
		else math.max(body.half.x, body.half.z)
	local margin = ArenaModeTuning.BALL_RAY_MARGIN_M
	local reach = radius + margin
	local planes: { { px: number, py: number, pz: number, nx: number, nz: number } } = {}
	local function cast(origin: Vec3, dir: Vec3, length: number)
		local hit = worldQuery.raycast(origin, dir, length)
		if hit == nil or math.abs(hit.normal.y) >= 0.7 then
			return
		end
		local nx, nz = hit.normal.x, hit.normal.z
		if nx * dir.x + nz * dir.z > 0 then
			nx, nz = -nx, -nz -- two-sided: face the ray origin (invisible_wall.spm is a zero-thickness shell)
		end
		local nl = math.sqrt(nx * nx + nz * nz)
		if nl < 1e-6 then
			return
		end
		nx, nz = nx / nl, nz / nl
		for _, e in planes do
			if
				e.nx * nx + e.nz * nz > 0.9994
				and math.abs((hit.point.x - e.px) * e.nx + (hit.point.z - e.pz) * e.nz) < 0.01
			then
				return
			end
		end
		table.insert(planes, { px = hit.point.x, py = hit.point.y, pz = hit.point.z, nx = nx, nz = nz })
	end
	for _, d in WALL_DIRS do
		cast(pos, d, reach)
	end
	local dx, dz = pos.x - prev.x, pos.z - prev.z
	local dl = math.sqrt(dx * dx + dz * dz)
	if dl > 1e-6 then
		cast(prev, { x = dx / dl, y = 0, z = dz / dl }, dl + reach)
	end
	local e = body.restitution * ArenaModeTuning.TRACK_RESTITUTION
	for _ = 1, ArenaModeTuning.BALL_STEP_ITERATIONS do
		local moved = false
		for _, pl in planes do
			local pen = radius - ((pos.x - pl.px) * pl.nx + (pos.z - pl.pz) * pl.nz)
			if pen > 0 then
				pos.x += pl.nx * pen
				pos.z += pl.nz * pen
				moved = true
				local vn = v.x * pl.nx + v.z * pl.nz
				if vn < 0 then
					local bounce = if vn < -ArenaModeTuning.RESTITUTION_VELOCITY_THRESHOLD then e else 0
					v.x -= (1 + bounce) * vn * pl.nx
					v.z -= (1 + bounce) * vn * pl.nz
				end
			end
		end
		if not moved then
			break
		end
	end
end

--- One physics tick of every awake movable: gravity, damping, ground contact, rolling, sleep and
--- `reset-when-below` (physical_object.cpp:L668-L673). Boxes keep their orientation (they slide); spheres roll.
function TrackObjectWorld.stepMovables(world: World, worldQuery: KartSolver.WorldQuery, dt: number)
	local tuning = TrackObjectTuning.object
	for _, body in world.dynamic do
		if not body.enabled or body.invMass <= 0 or body.asleep then
			continue
		end
		local isSphere = body.shape == "sphere"
		local halfY = body.half.y
		local v = body.linVel
		v = { x = v.x, y = v.y - world.gravity * dt, z = v.z }
		v = {
			x = clampSpeedDamping(v.x, body.linearDamping, dt),
			y = clampSpeedDamping(v.y, body.linearDamping, dt),
			z = clampSpeedDamping(v.z, body.linearDamping, dt),
		}
		local prev = body.pos
		local pos = { x = body.pos.x + v.x * dt, y = body.pos.y + v.y * dt, z = body.pos.z + v.z * dt }
		if v.x * v.x + v.z * v.z > 1e-4 then
			collideWalls(body, worldQuery, prev, pos, v)
		end
		body.grounded = false
		local hit = worldQuery.raycast(
			{ x = pos.x, y = pos.y + tuning.GROUND_RAY_MARGIN_M, z = pos.z },
			{ x = 0, y = -1, z = 0 },
			halfY + 2 * tuning.GROUND_RAY_MARGIN_M
		)
		if hit ~= nil and hit.point.y + halfY >= pos.y - 1e-6 and v.y <= 0 then
			pos.y = hit.point.y + halfY
			v.y = 0
			body.grounded = true
			local speed = math.sqrt(v.x * v.x + v.z * v.z)
			if speed > 0 then
				local newSpeed
				if isSphere then
					-- Rolling: angular damping slows the roll (physical_object.cpp:L128 comment: "cones stop rolling").
					newSpeed = clampSpeedDamping(speed, body.angularDamping, dt)
					newSpeed = math.max(0, newSpeed - tuning.SPHERE_ROLL_DECEL_MPS2 * dt)
				else
					if body.friction < 0 then
						-- Negative friction (icy-racing-maze pucks, -0.5): Bullet's friction impulse points along the
						-- motion; SoccerBall.solvePlaneVelocity guards it (0.05..25 m/s) and so does this.
						newSpeed = speed
						if
							speed > ArenaModeTuning.NEGATIVE_FRICTION_MIN_SPEED
							and speed < ArenaModeTuning.NEGATIVE_FRICTION_MAX_SPEED
						then
							newSpeed = speed - body.friction * ArenaModeTuning.TRACK_FRICTION * world.gravity * dt
						end
					else
						newSpeed =
							math.max(0, speed - body.friction * tuning.BOX_DRAG_FRICTION_MULT * world.gravity * dt)
					end
				end
				v.x *= newSpeed / speed
				v.z *= newSpeed / speed
			end
		end
		body.pos = pos
		body.linVel = v
		if isSphere and body.grounded then
			-- Rolling without slipping: w = (up x v) / r.
			local w = Math3D.scale(Math3D.cross(UP, v), 1 / math.max(body.half.x, 1e-6))
			body.angVel = w
		else
			body.angVel = { x = 0, y = 0, z = 0 }
		end
		if isSphere and (body.angVel.x ~= 0 or body.angVel.z ~= 0) then
			body.rot = Math3D.quatIntegrateAngVel(body.rot, body.angVel, dt)
		end
		if body.resetWhenBelow ~= nil and pos.y < body.resetWhenBelow then
			resetBody(body)
			continue
		end
		local speedSq = v.x * v.x + v.y * v.y + v.z * v.z
		if
			body.grounded
			and speedSq < tuning.LINEAR_SLEEP_SPEED * tuning.LINEAR_SLEEP_SPEED * tuning.SLEEP_SPEED_SQ_FACTOR
		then
			body.restTicks += 1
			if body.restTicks >= tuning.SLEEP_TICKS then
				body.asleep = true
				body.linVel = { x = 0, y = 0, z = 0 }
				body.angVel = { x = 0, y = 0, z = 0 }
			end
		else
			body.restTicks = 0
		end
	end
end

-- ---------------------------------------------------------------------------------------------
-- Network sync (movables only; movers are a function of the tick)
-- ---------------------------------------------------------------------------------------------

local function changed(a: Vec3?, b: Vec3, eps: number): boolean
	return a == nil or math.abs(a.x - b.x) > eps or math.abs(a.y - b.y) > eps or math.abs(a.z - b.z) > eps
end

--- Entries for movables whose position, velocity or orientation changed by more than 0.01 since the last send
--- (physical_object.cpp:L841-L871). `force` sends every enabled movable (late join / reset).
function TrackObjectWorld.captureSync(world: World, force: boolean?): { SyncEntry }
	local out: { SyncEntry } = {}
	local eps = TrackObjectTuning.object.NET_SEND_EPSILON
	for _, body in world.dynamic do
		if not body.enabled or body.invMass <= 0 then
			continue
		end
		local rotChanged = body.sentRot == nil
			or math.abs(body.sentRot.w - body.rot.w) > eps
			or math.abs(body.sentRot.x - body.rot.x) > eps
			or math.abs(body.sentRot.y - body.rot.y) > eps
			or math.abs(body.sentRot.z - body.rot.z) > eps
		if
			force == true
			or changed(body.sentPos, body.pos, eps)
			or changed(body.sentVel, body.linVel, eps)
			or rotChanged
		then
			table.insert(out, {
				index = body.index,
				id = body.id,
				pos = { body.pos.x, body.pos.y, body.pos.z },
				rot = { body.rot.w, body.rot.x, body.rot.y, body.rot.z },
				vel = { body.linVel.x, body.linVel.y, body.linVel.z },
				asleep = body.asleep,
			})
			body.sentPos = { x = body.pos.x, y = body.pos.y, z = body.pos.z }
			body.sentVel = { x = body.linVel.x, y = body.linVel.y, z = body.linVel.z }
			body.sentRot = { w = body.rot.w, x = body.rot.x, y = body.rot.y, z = body.rot.z }
		end
	end
	return out
end

--- Authoritative state from the server. Entries whose index is unknown, or whose id differs from the body at that
--- index (a late packet from the previous track), are ignored.
function TrackObjectWorld.applySync(world: World, entries: { SyncEntry })
	for _, e in entries do
		local body = world.bodies[e.index]
		if body ~= nil and body.id == e.id and body.invMass > 0 then
			body.pos = { x = e.pos[1], y = e.pos[2], z = e.pos[3] }
			body.rot = Math3D.quatNormalize({ w = e.rot[1], x = e.rot[2], y = e.rot[3], z = e.rot[4] })
			body.linVel = { x = e.vel[1], y = e.vel[2], z = e.vel[3] }
			body.asleep = e.asleep
			body.restTicks = 0
		end
	end
end

export type HazardInfo = {
	pos: Vec3,
	radius: number,
	kind: string, -- "explode" | "reset" | "flatten"
}

--- Active hazard bodies (explode / reset / flatten) in world STK metres for AI lateral avoidance.
function TrackObjectWorld.getActiveHazardPositions(world: World): { HazardInfo }
	local out: { HazardInfo } = {}
	for _, body in world.collidable do
		if body.enabled and (body.explode or body.reset or body.flatten) then
			local kind = if body.explode then "explode" elseif body.reset then "reset" else "flatten"
			local radius = math.max(body.half.x, body.half.z)
			table.insert(out, {
				pos = { x = body.pos.x, y = body.pos.y, z = body.pos.z },
				radius = radius,
				kind = kind,
			})
		end
	end
	return out
end

--- Exact Irrlicht parent-scale * child-rotation evaluation for non-uniformly scaled animated library nodes
--- (e.g. `stklib_skyBeam_a` where `parentScale = (1, 15, 1)` stretches the rotated child cone steeply upward).
function TrackObjectWorld.getScaledMoverPointAtTime(body: Body, localPoint: Vec3, timeSec: number): Vec3
	local anim = body.anim
	if anim == nil then
		return Math3D.add(body.pos, Math3D.quatRotateVec(body.rot, localPoint))
	end
	local pose = ThreeDAnimation.poseAtTime(anim, math.max(0, timeSec))
	local inParent = Math3D.add(pose.pos, Math3D.quatRotateVec(pose.rot, localPoint))
	if body.parentPos ~= nil and body.parentRot ~= nil and body.parentScale ~= nil then
		local ps = body.parentScale
		local scaled = { x = inParent.x * ps.x, y = inParent.y * ps.y, z = inParent.z * ps.z }
		return Math3D.add(body.parentPos, Math3D.quatRotateVec(body.parentRot, scaled))
	end
	return inParent
end

--- Tests whether the line segment `pA -> pB` (expanded by `kartRadius` and `kartHeight`) hits any enabled
--- non-visual collidable mover at `timeSec` (skipping drivable decks at/below road height).
function TrackObjectWorld.isSegmentBlockedByMover(
	world: World,
	pA: Vec3,
	pB: Vec3,
	kartRadius: number,
	kartHeight: number,
	timeSec: number
): boolean
	local segDx, segDy, segDz = pB.x - pA.x, pB.y - pA.y, pB.z - pA.z
	local segLen = math.sqrt(segDx * segDx + segDy * segDy + segDz * segDz)
	local steps = math.max(2, math.ceil(segLen / 1.0))
	local tuning = TrackObjectTuning.object
	for _, body in world.collidable do
		if not body.enabled or body.kind == "visual" or body.anim == nil or body.isBouncePad then
			continue
		end
		local pos, rot = moverBodyPose(body, timeSec)
		local invRot = Math3D.quatConjugate(rot)
		local hx = body.half.x + kartRadius
		local hy = body.half.y
		local hz = body.half.z + kartRadius
		for s = 0, steps do
			local frac = s / steps
			local wx = pA.x + segDx * frac
			local wy = pA.y + segDy * frac
			local wz = pA.z + segDz * frac
			local rel = Math3D.quatRotateVec(invRot, { x = wx - pos.x, y = wy - pos.y, z = wz - pos.z })
			-- Skip floor decks whose top face sits at/below the kart's driving height.
			local isOverDeck = isDeck(body) and (rel.y >= hy - tuning.STEP_OVER_CLEARANCE_M)
			if
				not isOverDeck
				and math.abs(rel.x) <= hx
				and math.abs(rel.z) <= hz
				and (rel.y + kartHeight) >= -hy
				and rel.y <= hy
			then
				return true
			end
		end
	end
	return false
end

--- Returns true if an animated drivable deck (e.g. `xuniav` `Elevator`) overlaps `p` in XZ at its base or
--- current pose AND its top deck surface sits more than `dropThresholdM` (default 2.0 m) below `p.y`.
function TrackObjectWorld.isBridgeDeckDropped(world: World, p: Vec3, timeSec: number, dropThresholdM: number?): boolean
	local thresh = dropThresholdM or 2.0
	for _, body in world.collidable do
		if not isDeck(body) or body.isBouncePad or body.anim == nil then
			continue
		end
		local pos, rot = moverBodyPose(body, timeSec)
		local invRot = Math3D.quatConjugate(rot)
		local rel = Math3D.quatRotateVec(invRot, { x = p.x - pos.x, y = p.y - pos.y, z = p.z - pos.z })
		if math.abs(rel.x) <= body.half.x and math.abs(rel.z) <= body.half.z then
			local topY = pos.y + body.half.y
			if p.y - topY > thresh then
				return true
			end
		end
	end
	return false
end

--- Number of enabled bodies (HUD/debug and tests).
function TrackObjectWorld.countEnabled(world: World): number
	local n = 0
	for _, body in world.bodies do
		if body.enabled then
			n += 1
		end
	end
	return n
end

return TrackObjectWorld
