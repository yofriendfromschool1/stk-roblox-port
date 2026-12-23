--!strict
-- src/shared/ai/ArenaAI.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/arena_ai.cpp:L60-L720 (STK 1.5 rev 18627)
-- Navmesh driver shared by the battle and soccer AIs. A role module (BattleAI / SoccerAI) picks the target each
-- tick; this module follows the quad graph to it (no drivelines), brakes for corners, reverses out of dead ends
-- and fires items. It produces a KartSolver.KartInput like AIController.computeInput.
--
-- Port notes: determinePath keeps upstream's loop shape on purpose (arena_ai.cpp:L683-L711): the "no valid adjacent
-- node" abort runs inside the adjacency loop, so avoidance of bad items gives up as soon as the FIRST adjacent
-- node is not in front of the kart. gettingUnstuck does not reverse, it only brakes with straight steering for
-- 1 s (L393-L416).

local AIController = require("./AIController")
local ArenaGraph = require("../track/ArenaGraph")
local ArenaModeTuning = require("../race/modes/ArenaModeTuning")
local ItemTuning = require("../ItemTuning")
local KartSolver = require("../sim/KartSolver")
local KartTuning = require("../KartTuning")
local Math3D = require("../sim/Math3D")
local SurfaceMaterials = require("../track/SurfaceMaterials")

type Vec3 = Math3D.Vec3

export type ItemSpot = {
	node: number, -- navmesh quad the item lies on
	pos: Vec3,
	available: boolean,
	negative: boolean, -- banana / bubblegum: avoided, not collected
	nitro: boolean,
}

export type ClosestKart = {
	pos: Vec3,
	node: number?,
	invulnerable: boolean,
	hasSwatter: boolean,
	squashed: boolean,
	speed: number,
	distance: number, -- graph distance (arena_ai.cpp getKartDistance)
}

export type Target = {
	point: Vec3,
	node: number?,
	ignorePath: boolean?, -- steer straight at the point (soccer ball chase, arena_ai.cpp:L257-L275)
	direct: boolean?, -- the last stretch to a flag off the navmesh: steer straight, at a speed that can still turn
	forceBrake: boolean?,
	precise: boolean?, -- a spot the kart has to touch (item, flag, base), not a kart to run into
	edges: boolean?, -- on a leg over a raised platform: never back or drive off it
	leap: boolean?, -- on the run of a jump: the gap ahead is meant to be crossed
	urgent: boolean?, -- spend nitro on the way (CTF objectives)
}

export type Context = {
	waiting: boolean?, -- start countdown
	animating: boolean?, -- in an explosion / rescue / cannon animation
	items: { ItemSpot }?,
	closest: ClosestKart?,
	projectileClose: boolean?,
	query: KartSolver.WorldQuery?, -- the real floor, for Target.edges
}

export type State = {
	graph: ArenaGraph.Graph,
	difficulty: string,
	soccer: boolean, -- soccer keeps the navigation it was tuned with: none of the recovery additions below
	currentNode: number?, -- the quad under the kart, or the nearest one while it is off the navmesh (not in soccer)
	onRoad: boolean,
	crashTicks: { number }, -- wall hits (ai_base_controller.cpp:L234-L285)
	ticks: number,
	backupTicks: number, -- reversing to open up a target inside the turning circle
	backupCooldown: number,
	orbitTicks: number, -- how long the aim point has stayed inside the turning circle
	forwardNode: number?,
	targetNode: number?,
	targetPoint: Vec3?,
	isStuck: boolean,
	isUturn: boolean,
	reversePoint: Vec3?,
	timeSinceDriving: number,
	onNodes: { [number]: boolean },
	onNodeCount: number,
	uturnTime: number,
	reverseTicks: number,
	offRoadTicks: number,
	edges: boolean, -- Target.edges of the current target (ArenaAI.keepOffEdges)
	ctf: boolean, -- CTF: never back or drive onto a reset floor or into the void (ArenaAI.keepOffEdges)
	leap: boolean, -- Target.leap of the current target
	stranded: { from: Vec3, leg: any }?, -- CTF: the way back found from off the mesh (CtfAI)
	pinEscape: number, -- CTF: ticks left of the straight drive out (ArenaAI.freePinned), below 0 the ticks since
	pinBack: boolean, -- which way that drive goes
	legPath: { Vec3 }?, -- CTF: the flag leg being driven, and how far along it
	legIndex: number?,
	anchor: Vec3?, -- where the no-progress clock was last reset
	anchorTicks: number,
	skipNode: number?, -- item quad this kart last got stuck going for
	turnRadius: number,
	steeringAngle: number,
	prevSteer: number,
	miniSkid: boolean,
	timeSinceLastShot: number,
	heldInput: KartSolver.KartInput?,
}

local ArenaAI = {}

local TPS = ArenaModeTuning.TICKS_PER_SECOND

function ArenaAI.create(graph: ArenaGraph.Graph, difficulty: string?): State
	return {
		graph = graph,
		difficulty = KartTuning.normalizeDifficulty(difficulty or "hard"),
		soccer = false,
		currentNode = nil,
		onRoad = false,
		crashTicks = {},
		ticks = 0,
		backupTicks = 0,
		backupCooldown = 0,
		orbitTicks = 0,
		forwardNode = nil,
		targetNode = nil,
		targetPoint = nil,
		isStuck = false,
		isUturn = false,
		reversePoint = nil,
		timeSinceDriving = 0,
		onNodes = {},
		onNodeCount = 0,
		uturnTime = 0,
		reverseTicks = 0,
		offRoadTicks = 0,
		edges = false,
		ctf = false,
		leap = false,
		stranded = nil,
		pinEscape = 0,
		pinBack = false,
		anchor = nil,
		anchorTicks = 0,
		skipNode = nil,
		turnRadius = 0,
		steeringAngle = 0,
		prevSteer = 0,
		miniSkid = false,
		timeSinceLastShot = 0,
		heldInput = nil,
	}
end

-- World kart sector (track_sector.cpp:L54-L77): the quad under the kart (height tested), looked for around the last
-- one first; off the navmesh, the nearest of the quads around the last one. A kart always has a sector, so it can
-- always path back; the second result says whether it is on the road.
function ArenaAI.locate(graph: ArenaGraph.Graph, pos: Vec3, previous: number?, wasOnRoad: boolean?): (number?, boolean)
	local nearby = if previous ~= nil then ArenaGraph.nearbyNodes(graph, previous) else nil
	local hit: number? = nil
	if previous ~= nil and wasOnRoad ~= false then
		hit = ArenaGraph.findRoadSector(graph, pos, previous, nearby, false)
	end
	if hit == nil then
		hit = ArenaGraph.findRoadSector(graph, pos, nil, nil, false)
	end
	if hit ~= nil then
		return hit, true
	end
	if graph.count == 0 then
		return nil, false
	end
	return ArenaGraph.findOutOfRoadSector(graph, pos, false, nearby), false
end

local function toLocal(kart: KartSolver.KartState, p: Vec3): Vec3
	return Math3D.quatRotateVec(Math3D.quatConjugate(kart.rot), Math3D.sub(p, kart.pos))
end

local function toWorldForward(kart: KartSolver.KartState, distance: number): Vec3
	local _, _, fwd = Math3D.quatBasis(kart.rot)
	return { x = kart.pos.x + fwd.x * distance, y = kart.pos.y + fwd.y * distance, z = kart.pos.z + fwd.z * distance }
end

local function dist3(a: Vec3, b: Vec3): number
	local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
	return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- arena_ai.cpp:L173-L244 / graph determineTurnRadius: radius of the circle through the kart and the target,
-- 100 m when (almost) straight ahead.
local function turnRadiusTo(kart: KartSolver.KartState, point: Vec3): number
	local lc = toLocal(kart, point)
	if math.abs(lc.x) < 1e-3 or lc.z <= 0 then
		return 100.0
	end
	return math.max(1.0, (lc.x * lc.x + lc.z * lc.z) / (2.0 * math.abs(lc.x)))
end

local function itemInNode(items: { ItemSpot }?, node: number): ItemSpot?
	if items == nil then
		return nil
	end
	for _, it in items do
		if it.node == node then
			return it
		end
	end
	return nil
end

-- arena_ai.cpp:L581-L633 tryCollectItem. Returns the aim point and quad.
function ArenaAI.tryCollectItem(
	ai: State,
	kart: KartSolver.KartState,
	ctx: Context,
	currentTarget: number?
): (Vec3?, number?)
	local items = ctx.items
	if currentTarget ~= nil and currentTarget ~= ai.skipNode then
		local selected = itemInNode(items, currentTarget)
		-- keep the item until it is collected or swapped
		if selected ~= nil and selected.available and not selected.negative then
			return selected.pos, currentTarget
		end
	end
	local best: ItemSpot? = nil
	local bestDist = 999999.9
	local itemList: { ItemSpot } = items or {}
	for _, it in itemList do
		if it.available and not it.negative and it.node ~= ai.skipNode then
			if it.nitro and kart.nitro.energy > KartTuning.nitro.smallContainer then
				continue -- ignore nitro when the kart already has some
			end
			local d = ArenaGraph.distance(ai.graph, it.node, ai.currentNode)
			if d <= bestDist then
				best, bestDist = it, d
			end
		end
	end
	if best ~= nil then
		return best.pos, best.node
	end
	local closest = ctx.closest
	if closest ~= nil then
		return closest.pos, closest.node
	end
	return nil, nil
end

-- arena_ai.cpp:L657-L716 determinePath: avoid bad items on the first 6 nodes, then find the first corner for the
-- turn radius. `path` is the node chain after `forward`; it may be edited in place.
local function determinePath(ai: State, kart: KartSolver.KartState, forward: number, path: { number }, ctx: Context)
	local graph = ai.graph
	local limit = ArenaModeTuning.AI_PATH_LOOKAHEAD_NODES
	local bad: { number } = {}
	for i = 1, math.min(#path, limit) do
		local it = itemInNode(ctx.items, path[i])
		if it ~= nil and it.available and it.negative then
			table.insert(bad, path[i])
		end
	end
	if #bad > 0 then
		local failed = false
		for i = 1, math.min(#path, limit) do
			if failed then
				break
			end
			local cur = graph.nodes[if i == 1 then forward else path[i - 1]]
			local dist = 99999.9
			local chosen: number? = nil
			for _, adj in cur.adjacents do
				if table.find(bad, adj) ~= nil then
					continue
				end
				local lc = toLocal(kart, graph.nodes[adj].center)
				local d = ArenaGraph.distance(graph, adj, ai.targetNode)
				if lc.z > 0 and dist > d then
					chosen, dist = adj, d
				end
				-- upstream (arena_ai.cpp:L698-L709): this check sits INSIDE the adjacency loop
				if chosen == nil then
					failed = true
					break
				end
				path[i] = chosen
			end
		end
	end
	-- first turning corner (triangle test, tolerance 0.1)
	for i = 1, #path - 1 do
		local p1 = kart.pos
		local p2 = graph.nodes[path[i]].center
		local p3 = graph.nodes[path[i + 1]].center
		local e1, e2, toTarget = dist3(p1, p2), dist3(p2, p3), dist3(p1, p3)
		if math.abs(e1 + e2 - toTarget) > ArenaModeTuning.AI_TURN_TRIANGLE_TOLERANCE then
			ai.turnRadius = turnRadiusTo(kart, p3)
			return
		end
	end
	ai.turnRadius = turnRadiusTo(kart, ai.targetPoint :: Vec3)
end

-- CTF: true when no wall stands close ahead between the kart and `point`, at rail height. The centre line only: rays
-- at the kart's sides caught every corner and made bots worse.
local SIGHT_HEIGHT_M = 0.2 -- above the kart's origin, which rests about 0.25 m over the floor
local SIGHT_NEAR_M = 2.0 -- a wall further off is one the steering has room to round

local function clearLine(query: KartSolver.WorldQuery, from: Vec3, point: Vec3): boolean
	local dx, dz = point.x - from.x, point.z - from.z
	local length = math.sqrt(dx * dx + dz * dz)
	if length < 1e-3 then
		return true
	end
	local origin = { x = from.x, y = from.y + SIGHT_HEIGHT_M, z = from.z }
	local hit = query.raycast(origin, { x = dx / length, y = 0, z = dz / length }, math.min(length, SIGHT_NEAR_M))
	return hit == nil or math.abs(hit.normal.y) >= 0.5
end

-- arena_ai.cpp:L173-L244 updateAimingPosition. Returns the point to steer at, or nil when no path exists.
local function updateAimingPosition(ai: State, kart: KartSolver.KartState, ctx: Context): Vec3?
	local graph = ai.graph
	ai.turnRadius = 0
	local forwardPoint = toWorldForward(kart, kart.profile.length * 0.5)
	local candidates = if ai.forwardNode ~= nil then ArenaGraph.nearbyNodes(graph, ai.forwardNode) else nil
	ai.forwardNode = ArenaGraph.findRoadSector(graph, forwardPoint, ai.forwardNode, candidates, false)
	-- not in soccer or FFA, whose graphs have no links cut: the point ahead of the nose can be across a fence that
	-- CtfAI.openGraph cut the link through (tall-8), and the path from that side leads into the rails
	local across = ai.forwardNode ~= nil
		and ai.currentNode ~= nil
		and ArenaGraph.isCut(graph, ai.currentNode :: number, ai.forwardNode :: number)
	local forward: number? = if ai.forwardNode == nil
			or across
			or ai.forwardNode == ai.targetNode
			or ai.currentNode == ai.targetNode
		then ai.currentNode
		else ai.forwardNode
	if forward == nil or ai.targetNode == nil then
		return nil
	end
	if forward == ai.targetNode then
		ai.turnRadius = turnRadiusTo(kart, ai.targetPoint :: Vec3)
		return ai.targetPoint
	end
	local nextNode = ArenaGraph.nextNode(graph, forward, ai.targetNode)
	if nextNode == nil then
		return nil
	end
	local path: { number } = { nextNode }
	local guard = graph.count
	while nextNode ~= ai.targetNode and guard > 0 do
		local n = ArenaGraph.nextNode(graph, nextNode, ai.targetNode)
		if n == nil then
			return nil
		end
		nextNode = n
		table.insert(path, nextNode)
		guard -= 1
	end
	determinePath(ai, kart, forward, path, ctx)
	local aim = graph.nodes[path[1]].center
	-- not in STK: beside the end of a fence the straight line to the next quad runs through it, and a kart wedges
	-- there (tall-8, between a rail and a post); steer for the quad it came by instead
	local query = ctx.query
	if ai.ctf and query ~= nil and not clearLine(query, kart.pos, aim) then
		local here = ai.currentNode
		for _, n in { forward, here :: number } do
			local point = graph.nodes[n].center
			local lc = toLocal(kart, point)
			if lc.z > 0 and lc.x * lc.x + lc.z * lc.z > 1 and clearLine(query, kart.pos, point) then
				return point
			end
		end
	end
	return aim
end

local function steerFraction(kart: KartSolver.KartState, point: Vec3, prevSteer: number): number
	local angle = AIController.steerToPoint(kart, point, nil, prevSteer)
	local maxSteer = KartSolver.getMaxSteerAngle(kart.profile, math.abs(kart.speed))
	return math.clamp(angle / math.max(1e-6, maxSteer), -1, 1)
end

-- arena_ai.cpp:L419-L580 useItems
local function useItems(ai: State, kart: KartSolver.KartState, dt: number, ctx: Context): (boolean, boolean)
	local ptype = kart.heldPowerup
	local closest = ctx.closest
	if ptype == ItemTuning.POWERUP_NONE or closest == nil or ctx.animating == true then
		return false, false
	end
	ai.timeSinceLastShot += dt
	local lc = toLocal(kart, closest.pos)
	local easyOrMedium = ai.difficulty == "easy" or ai.difficulty == "medium"
	local fireBehind = lc.z < 0 and not easyOrMedium
	local absAngle = math.atan2(math.abs(lc.x), math.abs(lc.z))
	local perfectAim = absAngle < ArenaModeTuning.AI_PERFECT_AIM_ANGLE
	local dist = closest.distance * ArenaModeTuning.AI_ITEM_DISTANCE_SCALE
	local shielded = kart.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
		and kart.attachmentTicksLeft > ArenaModeTuning.AI_MIN_BUBBLE_TIME * TPS
	local fire, lookBack = false, false

	if ptype == ItemTuning.POWERUP_BUBBLEGUM then
		if kart.attachmentType ~= ItemTuning.ATTACHMENT_SWATTER then
			if
				(not KartSolver.isShielded(kart) and ctx.projectileClose == true) or (dist < 15 and closest.hasSwatter)
			then
				fire, lookBack = true, false
			elseif ai.timeSinceLastShot >= 3.0 and (dist < 15 or ai.timeSinceLastShot > 15) then
				fire, lookBack = true, true
			end
		end
	elseif ptype == ItemTuning.POWERUP_CAKE then
		if not shielded and ai.timeSinceLastShot >= 1.0 and dist < 25 and not closest.invulnerable then
			fire, lookBack = true, fireBehind
		end
	elseif ptype == ItemTuning.POWERUP_BOWLING then
		if
			not shielded
			and ai.timeSinceLastShot >= 1.0
			and dist < 6
			and (easyOrMedium or perfectAim)
			and not closest.invulnerable
		then
			fire, lookBack = true, fireBehind
		end
	elseif ptype == ItemTuning.POWERUP_SWATTER then
		if
			not shielded
			and not closest.squashed
			and dist * dist < ItemTuning.swatter.DISTANCE_SQUARED
			and closest.speed < kart.speed
		then
			fire = true
		end
	elseif ptype == ItemTuning.POWERUP_SWITCH then
		fire = true -- "use it no matter what" (arena_ai.cpp:L561-L562)
	end
	if fire then
		ai.timeSinceLastShot = 0
	end
	return fire, lookBack
end

local function stuckSeconds(ai: State): number
	return if ai.difficulty == "easy" then ArenaModeTuning.AI_STUCK_SECONDS_EASY else ArenaModeTuning.AI_STUCK_SECONDS
end

-- arena_ai.cpp:L305-L339 checkIfStuck
local function checkIfStuck(ai: State, kart: KartSolver.KartState, dt: number, waiting: boolean, animating: boolean)
	if ai.isStuck then
		return
	end
	if animating or waiting then
		ai.onNodes, ai.onNodeCount = {}, 0
		ai.timeSinceDriving = 0
	end
	if ai.currentNode ~= nil and not ai.onNodes[ai.currentNode] then
		ai.onNodes[ai.currentNode] = true
		ai.onNodeCount += 1
	end
	ai.timeSinceDriving += dt
	local limit = stuckSeconds(ai)
	-- isStuck(): the kart keeps hitting walls (AIBaseController::crashed)
	local crashing = not ai.soccer and not waiting and kart.wallCrashed and AIController.recordWallCrash(ai, ai.ticks)
	if crashing then
		table.clear(ai.crashTicks)
	end
	if
		crashing
		or (
			ai.timeSinceDriving >= limit
			and ai.onNodeCount < 2
			and not ai.isUturn
			and math.abs(kart.speed) < ArenaModeTuning.AI_STUCK_SPEED_MPS
		)
	then
		ai.onNodes, ai.onNodeCount = {}, 0
		ai.timeSinceDriving = 0
		ai.isStuck = true
	elseif ai.timeSinceDriving >= limit then
		ai.onNodes, ai.onNodeCount = {}, 0
		ai.timeSinceDriving = 0
	end
end

-- Target.edges: how far ahead of (or behind) the kart the floor is checked, and how far down counts as a drop.
local EDGE_REACH_M = 1.2
local EDGE_REACH_SECONDS = 0.2
local EDGE_DROP_M = 2.0
local EDGE_CREEP_MPS = 3.0
-- ai.pits: a floor further down than this is the void, and it is looked for this much further ahead the faster the
-- kart goes (metal-chaos: a kart at 12 m/s leaves the top of a ramp and lands beside it)
local PIT_DEPTH_M = 30.0
local PIT_REACH_SECONDS = 0.2
-- ... and above this speed it brakes when the line ahead runs this close beside one (ramps without rails)
local PIT_SIDE_SPEED_MPS = 9.0
local PIT_SIDE_M = 2.0
local PIT_SIDE_SECONDS = 0.5

local function limitSteer(ai: State, wanted: number, dt: number): number
	local props = KartTuning.aiByDifficulty[ai.difficulty] or KartTuning.aiByDifficulty.best
	local maxChange = dt / math.max(0.01, props.timeFullSteer)
	local nextSteer
	if ai.prevSteer < wanted then
		nextSteer = math.min(wanted, ai.prevSteer + maxChange)
	else
		nextSteer = math.max(wanted, ai.prevSteer - maxChange)
	end
	ai.prevSteer = nextSteer
	return nextSteer
end

local function input(accel: number, brake: boolean, steer: number): KartSolver.KartInput
	return { accel = accel, brake = brake, steer = steer, drift = false, nitro = false, fire = false, lookBack = false }
end

local backUp: (State, KartSolver.KartState, Vec3, number, boolean) -> KartSolver.KartInput?

-- Brake, then reverse with opposite lock, while the aim point lies inside the turning circle ahead.
backUp = function(ai: State, kart: KartSolver.KartState, lc: Vec3, dt: number, precise: boolean): KartSolver.KartInput?
	if ai.backupCooldown > 0 then
		ai.backupCooldown -= 1
		return nil
	end
	local speed = math.max(math.abs(kart.speed), ArenaModeTuning.AI_BACKUP_SPEED_MPS)
	local tightest = kart.profile.wheelBase / math.sin(math.max(0.05, KartSolver.getMaxSteerAngle(kart.profile, speed)))
	local side = math.abs(lc.x)
	local needed = if side < 1e-3 then math.huge else (lc.x * lc.x + lc.z * lc.z) / (2 * side)
	if ai.backupTicks == 0 then
		local inside = needed < tightest and side * side + lc.z * lc.z < (3 * tightest) ^ 2
		ai.orbitTicks = if inside then ai.orbitTicks + 1 else math.max(0, ai.orbitTicks - 1)
		-- A spot to touch is backed up for at once; a kart is only backed away from once the two are clearly circling,
		-- since driving on into it is often a hit.
		local wait = if precise then 0 else ArenaModeTuning.AI_BACKUP_ORBIT_SECONDS
		if ai.orbitTicks < wait * TPS then
			return nil
		end
		if wait == 0 and (lc.z <= 0 or needed >= tightest) then
			return nil
		end
		ai.orbitTicks = 0
	elseif needed >= tightest * ArenaModeTuning.AI_BACKUP_CLEAR_FACTOR and lc.z > 0 then
		ai.backupTicks = 0
		ai.backupCooldown = ArenaModeTuning.AI_BACKUP_COOLDOWN_SECONDS * TPS
		return nil
	end
	ai.backupTicks += 1
	if ai.backupTicks >= ArenaModeTuning.AI_BACKUP_MAX_SECONDS * TPS then
		ai.backupTicks = 0
		ai.backupCooldown = ArenaModeTuning.AI_BACKUP_COOLDOWN_SECONDS * TPS
	end
	-- braking turns into reverse once the kart has stopped
	return input(0, true, limitSteer(ai, if lc.x >= 0 then -1 else 1, dt))
end

-- One AI update (arena_ai.cpp:L78-L140 update). Returns the controls and whether the AI asks for a rescue
-- (off the navmesh for 5 s: RescueAnimation::create, a hit in 3-Strikes).
function ArenaAI.computeInput(
	ai: State,
	kart: KartSolver.KartState,
	dt: number,
	target: Target?,
	ctx: Context
): (KartSolver.KartInput, boolean)
	if ctx.animating == true then
		-- "resetAfterStop": nothing happens during a kart animation
		ai.heldInput = ai.heldInput or input(0, false, 0)
		return input(0, false, ai.prevSteer), false
	end
	ai.miniSkid = false
	ai.ticks += 1
	ai.currentNode, ai.onRoad = ArenaAI.locate(ai.graph, kart.pos, ai.currentNode, ai.onRoad)
	if ai.soccer and not ai.onRoad then
		ai.currentNode = nil
	end

	-- :L99-L115 off-road for 5 s while on the ground -> rescue
	if not ai.onRoad and kart.isOnGround then
		ai.offRoadTicks += 1
	else
		ai.offRoadTicks = 0
	end
	if target ~= nil and target.direct == true then
		ai.offRoadTicks = 0 -- off the mesh on purpose; the no-progress rescue still applies
	end
	if ai.offRoadTicks > ArenaModeTuning.AI_OFFROAD_RESCUE_SECONDS * TPS and kart.isOnGround then
		ai.offRoadTicks = 0
		return input(0, false, 0), true
	end
	if ctx.waiting == true then
		return input(0, false, 0), false
	end

	-- Wedged under an overhang, or pushing at something it cannot climb: braking does not free a kart whose chassis is
	-- caught, and upstream only rescues karts that leave the navmesh.
	local anchor = ai.anchor
	if target == nil or target.forceBrake == true then
		ai.anchor = nil -- standing still on purpose
	elseif
		anchor == nil
		or (kart.pos.x - anchor.x) ^ 2 + (kart.pos.z - anchor.z) ^ 2 > ArenaModeTuning.AI_NO_PROGRESS_RADIUS_M ^ 2
	then
		ai.anchor, ai.anchorTicks = { x = kart.pos.x, y = kart.pos.y, z = kart.pos.z }, 0
	else
		ai.anchorTicks += 1
		if ai.anchorTicks >= ArenaModeTuning.AI_NO_PROGRESS_SECONDS * TPS then
			ai.anchor, ai.anchorTicks = nil, 0
			ai.skipNode = ai.targetNode
			return input(0, false, 0), true
		end
	end

	checkIfStuck(ai, kart, dt, ctx.waiting == true, false)
	-- :L393-L416 gettingUnstuck: brake (reverse) for 1 s. Upstream steers straight and drives back into the same wall;
	-- here the reverse turns the nose towards the target (docs/divergences.md).
	if ai.isStuck and not ai.isUturn then
		ai.reverseTicks += 1
		if ai.reverseTicks >= ArenaModeTuning.AI_UNSTUCK_BRAKE_SECONDS * TPS then
			ai.isStuck = false
			ai.reverseTicks = 0
		end
		local turn = 0.0
		local toward = ai.targetPoint
		if toward ~= nil and not ai.soccer then
			turn = if toLocal(kart, toward).x >= 0 then -1.0 else 1.0
		end
		return input(0, true, limitSteer(ai, turn, dt)), false
	end

	if target == nil then
		return input(0, false, limitSteer(ai, 0, dt)), false
	end
	ai.targetPoint = target.point
	ai.targetNode = target.node
	ai.edges = target.edges == true
	ai.leap = target.leap == true

	local tlc = toLocal(kart, target.point)
	ai.steeringAngle = 0
	if not ai.isUturn then
		-- configSteering
		local aim: Vec3? = nil
		if target.direct == true then
			ai.turnRadius = turnRadiusTo(kart, target.point)
			aim = target.point
		elseif target.ignorePath == true then
			ai.turnRadius = 100.0
			aim = target.point
		else
			aim = updateAimingPosition(ai, kart, ctx)
		end
		if aim ~= nil then
			tlc = toLocal(kart, aim)
			-- Not in STK: a point inside the tightest circle the kart can turn cannot be driven to, only orbited.
			-- a CTF bot backs up at once only for the spot itself, not for each quad on the way to it
			local precise = target.precise == true and not (ai.ctf and aim ~= target.point)
			local backing = if ai.soccer then nil else backUp(ai, kart, tlc, dt, precise)
			if backing ~= nil then
				return backing, false
			end
			if tlc.z < 0 then
				ai.isUturn = true
				ai.reversePoint = aim
			else
				ai.steeringAngle = steerFraction(kart, aim, ai.prevSteer)
			end
		end
		-- doSkiddingTest (:L635-L650): hard and best only
		local absAngle = math.atan2(math.abs(tlc.x), math.abs(tlc.z))
		if
			(ai.difficulty == "hard" or ai.difficulty == "best")
			and tlc.z > 0
			and absAngle > ArenaModeTuning.AI_SKID_MIN_ANGLE
			and math.sqrt(tlc.x * tlc.x + tlc.y * tlc.y + tlc.z * tlc.z) < ArenaModeTuning.AI_SKID_MAX_DISTANCE
			and ((ai.steeringAngle < 0 and tlc.x < 0) or (ai.steeringAngle > 0 and tlc.x > 0))
		then
			ai.miniSkid = true
		end
	elseif ai.reversePoint ~= nil then
		tlc = toLocal(kart, ai.reversePoint)
	end

	local fire, lookBack = useItems(ai, kart, dt, ctx)
	local urgent = target.urgent == true -- a CTF bot with a flag to reach or stop spends nitro sooner
	local nitro = kart.speed
			> (if urgent then ArenaModeTuning.AI_URGENT_NITRO_MIN_SPEED else ArenaModeTuning.AI_NITRO_MIN_SPEED)
		and not ai.isUturn
		and ai.turnRadius > (if urgent
			then ArenaModeTuning.AI_URGENT_NITRO_MIN_TURN_RADIUS
			else ArenaModeTuning.AI_NITRO_MIN_TURN_RADIUS)
		and target.ignorePath ~= true

	local out: KartSolver.KartInput
	if ai.isUturn then
		-- :L367-L390 doUTurn: reverse (brake) with opposite lock until the target is ahead within 0.2 rad
		local turnAngle = math.atan2(tlc.x, math.abs(tlc.z))
		ai.uturnTime += dt
		out = input(0, true, limitSteer(ai, if turnAngle > 0 then -1 else 1, dt))
		if
			(tlc.z > 0 and math.abs(turnAngle) < ArenaModeTuning.AI_UTURN_END_ANGLE)
			or ai.uturnTime > ArenaModeTuning.AI_UTURN_MAX_SECONDS
		then
			ai.isUturn = false
			ai.uturnTime = 0
			ai.timeSinceDriving = 0
			ai.reversePoint = nil
		end
	else
		-- :L341-L364 configSpeed
		local handicap = if ai.difficulty == "easy" then ArenaModeTuning.AI_EASY_HANDICAP else 1.0
		local maxTurnSpeed = KartSolver.getSpeedForTurnRadius(kart.profile, ai.turnRadius)
		local accel, brake = 0.0, false
		if
			(kart.speed > maxTurnSpeed or target.forceBrake == true)
			and kart.speed > ArenaModeTuning.AI_BRAKE_MIN_SPEED * handicap
		then
			brake = true
		else
			accel = KartTuning.ai.acceleration * handicap
		end
		out = input(accel, brake, limitSteer(ai, ai.steeringAngle, dt))
	end
	if target.edges == true then
		nitro = false
	end
	out.nitro = nitro
	out.fire = fire
	out.lookBack = lookBack
	if ai.miniSkid and not ai.isUturn then
		out.skidControl = if out.steer > 0 then "RIGHT" else "LEFT"
		out.drift = true
	end
	ai.heldInput = out
	return out, false
end

local PIN_CAUGHT_TICKS = 30 -- the solver has put the kart back this many ticks running (KartState.stuckTicks)
local PIN_ESCAPE_TICKS = math.floor(0.75 * TPS)
local PIN_AGAIN_TICKS = math.floor(2 * TPS) -- caught again this soon after: the other way

-- Not in STK: a kart caught on a post or a rail has every turning move taken back by the solver's overlap guard, and
-- driving on into it never gets out (tall-8), so a CTF bot held by that guard drives straight back for a moment, or
-- straight on if going back got it caught again. Only that guard counts: a bot that is merely slow, waiting or turning
-- on the spot has its own recoveries, which this would undo (temple, alien_signal).
function ArenaAI.freePinned(ai: State, kart: KartSolver.KartState, out: KartSolver.KartInput): KartSolver.KartInput
	if not ai.ctf then
		return out
	end
	if ai.pinEscape <= 0 then
		if kart.stuckTicks < PIN_CAUGHT_TICKS then
			ai.pinEscape = math.max(ai.pinEscape - 1, -PIN_AGAIN_TICKS)
			return out
		end
		ai.pinBack = ai.pinEscape <= -PIN_AGAIN_TICKS or not ai.pinBack
		ai.pinEscape = PIN_ESCAPE_TICKS
	end
	ai.pinEscape -= 1
	local straight = table.clone(out)
	straight.steer, straight.drift, straight.nitro, straight.skidControl = 0, false, false, nil
	straight.accel, straight.brake = if ai.pinBack then 0 else KartTuning.ai.acceleration, ai.pinBack
	ai.prevSteer = 0
	return straight
end

-- Not in STK (its bots never leave the navmesh): temple's flag platforms have no rails, and a three-point turn or a
-- stuck recovery there goes over the side. Applied to whatever the bot decided, while its target is on such a leg; a
-- CTF bot (ai.ctf) also keeps off reset floors and the void everywhere but on a jump (metal-chaos, between its decks).
function ArenaAI.keepOffEdges(
	ai: State,
	kart: KartSolver.KartState,
	out: KartSolver.KartInput,
	rays: KartSolver.WorldQuery
): KartSolver.KartInput
	local pits = ai.ctf and not ai.leap and kart.isOnGround
	if not ai.edges and not pits then
		return out
	end
	local depth = if ai.edges then EDGE_DROP_M else PIT_DEPTH_M
	local function floorUnder(p: Vec3): boolean
		local hit = rays.raycast({ x = p.x, y = kart.pos.y + 0.5, z = p.z }, { x = 0, y = -1, z = 0 }, depth)
		return hit ~= nil and not SurfaceMaterials.get(hit.materialName).reset
	end
	local reach = EDGE_REACH_M + math.abs(kart.speed) * (if ai.edges then EDGE_REACH_SECONDS else PIT_REACH_SECONDS)
	local ahead, behind = floorUnder(toWorldForward(kart, reach)), floorUnder(toWorldForward(kart, -reach))
	-- a sliding kart goes where its velocity points, not where its nose does
	local flat = math.sqrt(kart.linVel.x ^ 2 + kart.linVel.z ^ 2)
	if flat > EDGE_CREEP_MPS then
		local along = {
			x = kart.pos.x + kart.linVel.x / flat * reach,
			y = kart.pos.y,
			z = kart.pos.z + kart.linVel.z / flat * reach,
		}
		if not floorUnder(along) then
			if kart.speed >= 0 then
				ahead = false
			else
				behind = false
			end
		end
	end
	local reversing = out.brake and kart.speed < 1
	if pits and ahead and kart.speed > PIT_SIDE_SPEED_MPS and flat > EDGE_CREEP_MPS then
		local dx, dz = kart.linVel.x / flat, kart.linVel.z / flat
		local far = kart.speed * PIT_SIDE_SECONDS
		for _, side in { -PIT_SIDE_M, PIT_SIDE_M } do
			local beside = {
				x = kart.pos.x + dx * far - dz * side,
				y = kart.pos.y,
				z = kart.pos.z + dz * far + dx * side,
			}
			if not floorUnder(beside) then
				local slow = table.clone(out)
				slow.accel, slow.brake, slow.nitro = 0, true, false
				return slow
			end
		end
	end
	if not ahead and not behind then
		-- on a tip with a drop both ways: it has to turn somehow, slowly
		return if math.abs(kart.speed) > EDGE_CREEP_MPS then input(0, kart.speed > 0, out.steer) else out
	elseif reversing and not behind then
		ai.isUturn, ai.reversePoint, ai.uturnTime = false, nil, 0
		ai.backupTicks, ai.backupCooldown = 0, ArenaModeTuning.AI_BACKUP_COOLDOWN_SECONDS * TPS
		return input(KartTuning.ai.acceleration, false, out.steer)
	elseif not ahead and not reversing then
		-- stop short of the drop, then back away on the opposite lock: a three-point turn
		return input(0, true, if kart.speed > 1 then out.steer else -out.steer)
	end
	return out
end

return ArenaAI
