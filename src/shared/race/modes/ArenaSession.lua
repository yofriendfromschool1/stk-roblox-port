--!strict
-- src/shared/race/modes/ArenaSession.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Glue between the pure arena rules (ThreeStrikes, FreeForAll, CaptureTheFlag, SoccerWorld), the soccer ball, the
-- navmesh AI and the server race loop (STK 1.5 rev 18627; rules cited in the mode modules).
-- Pure Luau: the server hands it kart states and a WorldQuery each fixed step and applies the events it returns.
-- Everything is in the STK simulation frame (metres, +Z forward).

local ArenaAI = require("../../ai/ArenaAI")
local ArenaData = require("../../track/ArenaData")
local ArenaGraph = require("../../track/ArenaGraph")
local ArenaModeTuning = require("./ArenaModeTuning")
local BattleAI = require("../../ai/BattleAI")
local BattleSpawn = require("./BattleSpawn")
local CaptureTheFlag = require("./CaptureTheFlag")
local CtfAI = require("../../ai/CtfAI")
local Flyable = require("../../sim/Flyable")
local FreeForAll = require("./FreeForAll")
local ItemEffectState = require("../../sim/ItemEffectState")
local ItemTuning = require("../../ItemTuning")
local KartSolver = require("../../sim/KartSolver")
local KartTuning = require("../../KartTuning")
local Math3D = require("../../sim/Math3D")
local Skidding = require("../../kart/Skidding")
local SoccerAI = require("../../ai/SoccerAI")
local SoccerBall = require("../../sim/SoccerBall")
local SoccerWorld = require("./SoccerWorld")
local SpareTire = require("./SpareTire")
local SurfaceMaterials = require("../../track/SurfaceMaterials")
local ThreeStrikes = require("./ThreeStrikes")

type Vec3 = Math3D.Vec3

export type Config = {
	timeLimit: number?, -- FFA / CTF / soccer time mode (seconds); nil = no time target
	goalTarget: number?, -- soccer goal mode
	hitLimit: number?, -- FFA
	captureLimit: number?, -- CTF
}

export type Options = {
	arena: ArenaData.SimArena,
	raceType: string, -- THREE_STRIKES | FREE_FOR_ALL | CAPTURE_THE_FLAG | SOCCER
	difficulty: string,
	ids: { string }, -- world kart order: AI first, humans last
	humans: { string },
	teams: { [string]: number }?, -- soccer / CTF
	slots: { [string]: number }?, -- soccer / CTF 0-based start index per kart
	config: Config?,
	seed: number?,
	worldQuery: KartSolver.WorldQuery?,
}

export type KartAI = {
	ai: ArenaAI.State,
	memory: SoccerAI.AIMemory,
}

-- Every AI asks for every kart's quad each tick, so the answer is remembered per kart and reused while the kart has
-- not moved (a kart that has is looked up once more, around its last quad).
export type KartNodeMemo = { x: number, y: number, z: number, node: number?, onRoad: boolean }

-- One team's CTF bot roles, re-made on the difficulty's reaction time or when a flag changes hands.
export type CtfPlan = { at: number, flags: string, roles: { [string]: CtfAI.Role } }

export type Session = {
	raceType: string,
	arena: ArenaData.SimArena,
	graph: ArenaGraph.Graph?,
	boundsGraph: ArenaGraph.Graph?, -- the arena's own navmesh when the AI drives on a rebuilt one (ball-out-of-bounds rule)
	boundsBallNode: number?,
	ids: { string },
	index: { [string]: number }, -- sid -> 1-based world kart id (ball hitter ids are numeric)
	humans: { [string]: boolean },
	teams: { [string]: number },
	slots: { [string]: number },
	difficulty: string,
	ts: ThreeStrikes.State?,
	ffa: FreeForAll.State?,
	ctf: CaptureTheFlag.State?,
	soccer: SoccerWorld.State?,
	ball: SoccerBall.Ball?,
	ballHeading: number,
	ballNode: number?,
	tires: { SpareTire.Tire },
	ais: { [string]: KartAI },
	ctfPlans: { [number]: CtfPlan },
	ctfRings: { [number]: { number } }, -- navmesh nodes each team waits on around its base
	ctfRescueStarts: { [string]: any }, -- the start each CTF bot was last rescued to
	ctfApproaches: { [string]: { x: number, y: number, z: number, approach: CtfAI.Approach } }, -- per flag position
	frozen: { [string]: { pos: Vec3, rot: Math3D.Quat } },
	itemNodes: { [number]: number },
	nodeMemo: { [string]: KartNodeMemo }, -- sid -> navmesh quad last found for that exact position
	tick: number,
	rng: number,
	over: boolean,
	dirty: boolean,
	goalPhaseShown: boolean, -- the goal phase flag last put into the mode state (soccer)
	lastEvents: { { [string]: any } },
}

export type Context = {
	getState: (sid: string) -> KartSolver.KartState?,
	query: KartSolver.WorldQuery,
	dt: number,
	active: boolean, -- the race clock is running (after GO)
	itemWorld: any?,
	trackObjectWorld: any?,
}

-- Events returned to the server. `kind` "eliminate" / "finishAll" match ModeDirector.Event so the existing handlers
-- apply them; the rest drive presentation (HUD messages, sounds, snapshots).
export type Event = {
	kind: string,
	id: string?,
	order: { string }?,
	times: { [string]: number }?,
	[string]: any,
}

local ArenaSession = {}

local TPS = ArenaModeTuning.TICKS_PER_SECOND

ArenaSession.RACE_TYPES = table.freeze({
	THREE_STRIKES = true,
	FREE_FOR_ALL = true,
	CAPTURE_THE_FLAG = true,
	SOCCER = true,
})

function ArenaSession.isArenaRaceType(raceType: string?): boolean
	return raceType ~= nil and ArenaSession.RACE_TYPES[raceType] == true
end

local function nextRandom(sess: Session): number
	sess.rng = (sess.rng * 1664525 + 1013904223) % 4294967296
	return sess.rng / 4294967296
end

-- Snap CTF flag base down onto the floor mesh (src/tracks/track.cpp:L2710-L2729).
local function snapFlagBaseToGround(rawPos: Vec3, query: KartSolver.WorldQuery?): Vec3
	if query == nil then
		return { x = rawPos.x, y = rawPos.y, z = rawPos.z }
	end
	local origin = { x = rawPos.x, y = rawPos.y + 0.5, z = rawPos.z }
	local hit = query.raycast(origin, { x = 0, y = -1, z = 0 }, 10000)
	if hit ~= nil then
		return { x = hit.point.x, y = hit.point.y, z = hit.point.z }
	end
	return { x = rawPos.x, y = rawPos.y, z = rawPos.z }
end

-- How to drive to a flag position (CtfAI.approach), remembered until the position changes. Found for the two bases
-- while the match loads; a dropped flag costs one search when it lands.
local function flagApproach(
	sess: Session,
	graph: ArenaGraph.Graph,
	query: KartSolver.WorldQuery?,
	key: string,
	pos: Vec3
): CtfAI.Approach
	local m = sess.ctfApproaches[key]
	if m == nil or m.x ~= pos.x or m.y ~= pos.y or m.z ~= pos.z then
		m = { x = pos.x, y = pos.y, z = pos.z, approach = CtfAI.approach(graph, query, pos) }
		sess.ctfApproaches[key] = m
	end
	return (m :: any).approach
end

function ArenaSession.new(opts: Options): Session
	local arena = opts.arena
	local cfg: Config = opts.config or {}
	local aiMesh = arena.aiNavmesh or arena.navmesh
	local graph = if aiMesh ~= nil then ArenaGraph.new(aiMesh :: any) else nil
	local boundsGraph = if arena.aiNavmesh ~= nil and arena.navmesh ~= nil
		then ArenaGraph.new(arena.navmesh :: any)
		else nil
	local index: { [string]: number } = {}
	for i, id in opts.ids do
		index[id] = i
	end
	local humans: { [string]: boolean } = {}
	for _, id in opts.humans do
		humans[id] = true
	end
	local sess: Session = {
		raceType = opts.raceType,
		arena = arena,
		graph = graph,
		boundsGraph = boundsGraph,
		boundsBallNode = nil,
		ids = table.clone(opts.ids),
		index = index,
		humans = humans,
		teams = opts.teams or {},
		slots = opts.slots or {},
		difficulty = opts.difficulty,
		ts = nil,
		ffa = nil,
		ctf = nil,
		soccer = nil,
		ball = nil,
		ballHeading = 0,
		ballNode = nil,
		tires = {},
		ais = {},
		ctfPlans = {},
		ctfRings = {},
		ctfRescueStarts = {},
		ctfApproaches = {},
		frozen = {},
		itemNodes = {},
		nodeMemo = {},
		tick = 0,
		rng = (opts.seed or 24681357) % 4294967296,
		over = false,
		dirty = true,
		goalPhaseShown = false,
		lastEvents = {},
	}
	local rt = opts.raceType
	if rt == "THREE_STRIKES" then
		local ts = ThreeStrikes.create(opts.ids, opts.humans, {
			difficulty = opts.difficulty,
			navNodeCount = if graph ~= nil then graph.count else 0,
		})
		sess.ts = ts
		if graph ~= nil and ts.sta.enabled then
			for i = 1, ts.sta.poolSize do
				table.insert(sess.tires, SpareTire.new(graph, i - 1))
			end
		end
	elseif rt == "FREE_FOR_ALL" then
		sess.ffa = FreeForAll.create(opts.ids, opts.humans, {
			timeLimit = cfg.timeLimit or ArenaModeTuning.FFA_TIME_LIMIT_OFFLINE,
			hitLimit = if cfg.hitLimit ~= nil then cfg.hitLimit else 0,
		})
	elseif rt == "CAPTURE_THE_FLAG" then
		local red, blue = arena.redFlag, arena.blueFlag
		assert(red ~= nil and blue ~= nil, arena.trackId .. " has no CTF flag bases")
		local redBase = snapFlagBaseToGround(red.pos, opts.worldQuery)
		local blueBase = snapFlagBaseToGround(blue.pos, opts.worldQuery)
		sess.ctf = CaptureTheFlag.create(opts.ids, sess.teams, redBase, blueBase, {
			timeLimit = cfg.timeLimit,
			captureLimit = cfg.captureLimit,
		})
		if graph ~= nil then
			sess.graph = CtfAI.openGraph(graph, opts.worldQuery, redBase, blueBase)
			local open = sess.graph :: ArenaGraph.Graph
			flagApproach(sess, open, opts.worldQuery, "base:red", redBase)
			flagApproach(sess, open, opts.worldQuery, "base:blue", blueBase)
		end
	elseif rt == "SOCCER" then
		assert(arena.ball ~= nil, arena.trackId .. " has no soccer ball")
		local goals: { SoccerWorld.Goal } = {}
		for _, g in arena.goals do
			table.insert(goals, { p1 = g.p1, p2 = g.p2, firstGoal = g.firstGoal })
		end
		local soccerCfg: SoccerWorld.Config = if cfg.timeLimit ~= nil
			then { timeLimit = cfg.timeLimit }
			else { goalTarget = cfg.goalTarget or ArenaModeTuning.SOCCER_GOALS_TO_WIN }
		sess.soccer = SoccerWorld.create(soccerCfg, goals, sess.teams)
		sess.ball = SoccerBall.create(arena.ball :: any)
	else
		error("not an arena race type: " .. tostring(rt))
	end
	return sess
end

-- ===== Spawn poses =====

-- Start position and heading of a kart (STK frame). Battle: the kart's world index; CTF / soccer: its team slot.
function ArenaSession.startPose(sess: Session, sid: string): (Vec3, number)
	local arena = sess.arena
	local list = if sess.raceType == "CAPTURE_THE_FLAG" then arena.ctfStarts else arena.battleStarts
	local slot = sess.slots[sid]
	local idx = if slot ~= nil then slot + 1 else (sess.index[sid] or 1)
	idx = ((idx - 1) % math.max(1, #list)) + 1
	local s = list[idx]
	return { x = s.pos.x, y = s.pos.y, z = s.pos.z }, s.yaw
end

-- Resolves a safe kickoff/respawn position anchored to the arena's scene.xml start point.
-- Raycasts downward from just above rawPos.y (never from high above an arena dome/roof) and skips
-- ignored helper planes or non-floor normals so karts never spawn on top of the ceiling barrier.
function ArenaSession.resolveSafeSpawnPos(rawPos: Vec3, query: KartSolver.WorldQuery?, kartHeight: number?): Vec3
	local restY = KartTuning.suspension.rest
	if query == nil then
		return { x = rawPos.x, y = rawPos.y + restY, z = rawPos.z }
	end
	local probeUp = math.clamp((kartHeight or 0.8) * 0.5 + 0.5, 0.75, 1.25)
	local probeDown = 4.0
	local curY = rawPos.y + probeUp
	local remaining = probeUp + probeDown
	for _ = 1, 4 do
		if remaining <= 0.05 then
			break
		end
		local hit = query.raycast({ x = rawPos.x, y = curY, z = rawPos.z }, { x = 0, y = -1, z = 0 }, remaining)
		if hit == nil then
			break
		end
		local mat = SurfaceMaterials.get(hit.materialName)
		if not mat.ignore and hit.normal.y >= 0.35 and hit.point.y <= rawPos.y + probeUp - 0.05 then
			return { x = rawPos.x, y = hit.point.y + restY, z = rawPos.z }
		end
		local step = math.max(hit.distance, 0.05) + 0.02
		curY -= step
		remaining -= step
	end
	return { x = rawPos.x, y = rawPos.y + restY, z = rawPos.z }
end

-- Where a rescued kart is put down: soccer karts at their own start slot, the others at the battle start farthest from
-- every other kart (world_with_rank.cpp:L175-L215). Either way on the floor under the start, as World::moveKartTo does
-- (world.cpp:L933-L954, findGround): scene.xml starts need not sit on the floor (the-plains: y 0 over a floor at -0.1,
-- so a battle kart came back 0.2 m inside the ground).
function ArenaSession.rescuePose(
	sess: Session,
	sid: string,
	others: { Vec3 },
	query: KartSolver.WorldQuery?,
	kartHeight: number?
): (Vec3, number)
	local rawPos: Vec3, yaw: number
	if sess.raceType == "SOCCER" then
		rawPos, yaw = ArenaSession.startPose(sess, sid)
	else
		-- a CTF bot on a floor the flags are not on (pipe-arena's top tube) could never play again: bring it to theirs
		local pool = sess.arena.battleStarts
		local red, blue = sess.arena.redFlag, sess.arena.blueFlag
		if sess.ctf ~= nil and sess.ais[sid] ~= nil and red ~= nil and blue ~= nil then
			local low = math.min(red.pos.y, blue.pos.y) - ArenaModeTuning.CTF_AI_RESCUE_LEVEL_M
			local high = math.max(red.pos.y, blue.pos.y) + ArenaModeTuning.CTF_AI_RESCUE_LEVEL_M
			local level = {}
			for _, s in pool do
				if s.pos.y >= low and s.pos.y <= high then
					table.insert(level, s)
				end
			end
			if #level > 0 then
				pool = level
			end
			-- nor from a start the mesh does not cover (metal-chaos's sunken platforms: the same rescue over and over)
			local graph = sess.graph
			-- and not the start it was last rescued to: whatever sent it off from there would do so again
			if graph ~= nil then
				local covered = {}
				for _, s in pool do
					if
						s ~= sess.ctfRescueStarts[sid]
						and ArenaGraph.findRoadSector(graph, s.pos, nil, nil, false) ~= nil
					then
						table.insert(covered, s)
					end
				end
				if #covered > 0 then
					pool = covered
				end
			end
		end
		local starts: { Vec3 } = {}
		for i, s in pool do
			starts[i] = s.pos
		end
		local start = pool[BattleSpawn.farthestStart(starts, others)]
		if sess.ctf ~= nil and sess.ais[sid] ~= nil then
			sess.ctfRescueStarts[sid] = start
		end
		rawPos, yaw = start.pos, start.yaw
	end
	return ArenaSession.resolveSafeSpawnPos(rawPos, query, kartHeight), yaw
end

-- Teleport a kart (World::moveKartTo + SoccerWorld::resetKartsToSelfGoals): pose, zero velocity, clear animations.
function ArenaSession.placeKart(state: KartSolver.KartState, pos: Vec3, yaw: number, query: KartSolver.WorldQuery?)
	local safePos = ArenaSession.resolveSafeSpawnPos(pos, query, state.profile.collisionHeight)
	local targetRot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw)
	state.pos = { x = safePos.x, y = safePos.y, z = safePos.z }
	state.prevPos = { x = safePos.x, y = safePos.y, z = safePos.z }
	state.lastSafePos = { x = safePos.x, y = safePos.y, z = safePos.z }
	state.rot = targetRot
	state.lastSafeRot = { w = targetRot.w, x = targetRot.x, y = targetRot.y, z = targetRot.z }
	state.linVel = { x = 0, y = 0, z = 0 }
	state.angVel = { x = 0, y = 0, z = 0 }
	state.speed = 0
	state.steer = 0
	state.latchedSkidControl = "NONE"
	state.timedImpulseTicks = 0
	state.timedImpulsePerSec = { x = 0, y = 0, z = 0 }
	state.timedRotationTicks = 0
	state.timedRotationRate = 0
	state.stuckTicks = 0
	state.airborneDescentTicks = 0
	state.resetTriggered = false
	state.bounceBackTicks = 0
	state.rescueTicks = 0
	ItemEffectState.clear(state.itemEffect)
	Skidding.reset(state.skid)
end

-- ===== AI =====

function ArenaSession.addAi(sess: Session, sid: string)
	if sess.graph == nil then
		return
	end
	local ai = ArenaAI.create(sess.graph, sess.difficulty)
	ai.soccer = sess.soccer ~= nil
	ai.ctf = sess.ctf ~= nil
	sess.ais[sid] = { ai = ai, memory = SoccerAI.newMemory() }
end

local function itemSpots(sess: Session, itemWorld: any?): { ArenaAI.ItemSpot }
	local out: { ArenaAI.ItemSpot } = {}
	local graph = sess.graph
	if itemWorld == nil or graph == nil then
		return out
	end
	for _, it in itemWorld.items do
		local node = sess.itemNodes[it.id]
		if node == nil then
			-- Height tested (item.cpp:L309): an item high above a quad is not on it, and no kart can drive to it.
			node = ArenaGraph.findRoadSector(graph, it.pos, nil, nil, false) or 0
			sess.itemNodes[it.id] = node
		end
		if node ~= 0 then
			local t = it.itemType
			table.insert(out, {
				node = node,
				pos = it.pos,
				available = it.deactiveTicks == 0 and it.ticksTillReturn == 0,
				negative = t == "banana" or t == "bubblegum",
				nitro = t == "small-nitro" or t == "big-nitro",
			})
		end
	end
	return out
end

local function aliveIds(sess: Session): { string }
	local out: { string } = {}
	for _, id in sess.ids do
		local ts = sess.ts
		if ts == nil or not ts.eliminated[id] then
			table.insert(out, id)
		end
	end
	return out
end

-- World kart sector of any kart (world_with_rank.cpp:L255-L268), memoised on the exact position.
local function kartNode(sess: Session, graph: ArenaGraph.Graph, sid: string, pos: Vec3): number?
	local m = sess.nodeMemo[sid]
	if m ~= nil and m.x == pos.x and m.y == pos.y and m.z == pos.z then
		return m.node
	end
	local node: number?, onRoad: boolean
	if sess.soccer ~= nil then
		-- a pitch has one floor: keep the plain lookup, height ignored
		node = ArenaGraph.findRoadSector(graph, pos, nil, nil, true)
		onRoad = node ~= nil
	else
		node, onRoad = ArenaAI.locate(graph, pos, if m ~= nil then m.node else nil, if m ~= nil then m.onRoad else nil)
	end
	sess.nodeMemo[sid] = { x = pos.x, y = pos.y, z = pos.z, node = node, onRoad = onRoad }
	return node
end

local function dist2(a: Vec3, b: Vec3): number
	return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function closestInfo(ks: KartSolver.KartState, node: number?, distance: number): ArenaAI.ClosestKart
	return {
		pos = ks.pos,
		node = node,
		invulnerable = ks.itemEffect.invulnerableTicks > 0,
		hasSwatter = ks.attachmentType == ItemTuning.ATTACHMENT_SWATTER,
		squashed = KartSolver.getTelemetry(ks).isSquashed,
		speed = ks.speed,
		distance = distance,
	}
end

-- The flag objective of one CTF bot (CtfAI). Also points its items at the enemy the objective singles out.
local function ctfTarget(
	sess: Session,
	graph: ArenaGraph.Graph,
	sid: string,
	state: KartSolver.KartState,
	ctx: Context,
	arenaCtx: ArenaAI.Context,
	ai: ArenaAI.State
): ArenaAI.Target?
	local ctf = sess.ctf :: CaptureTheFlag.State
	local team = sess.teams[sid]
	if team == nil then
		return nil
	end
	local karts: { CtfAI.Kart } = {}
	for _, id in sess.ids do
		local ks = ctx.getState(id)
		if ks ~= nil then
			table.insert(karts, {
				id = id,
				pos = ks.pos,
				node = kartNode(sess, graph, id, ks.pos),
				team = sess.teams[id] or ArenaModeTuning.TEAM_NONE,
				isBot = sess.ais[id] ~= nil,
				speed = ks.speed,
			})
		end
	end
	local function flag(f: CaptureTheFlag.Flag): CtfAI.Flag
		local home = flagApproach(sess, graph, ctx.query, "base:" .. f.color, f.base)
		local at = if f.status == "dropped"
			then flagApproach(sess, graph, ctx.query, "flag:" .. f.color, f.pos)
			else home
		return {
			pos = f.pos,
			approach = at,
			baseApproach = home,
			node = if f.status == "held" then kartNode(sess, graph, "flag:" .. f.color, f.pos) else at.node,
			base = f.base,
			baseNode = home.node,
			status = f.status,
			holder = f.holder,
		}
	end
	local red, blue = flag(ctf.red), flag(ctf.blue)
	local own = if team == ArenaModeTuning.TEAM_RED then red else blue
	local ring = sess.ctfRings[team]
	if ring == nil then
		ring = CtfAI.baseRing(graph, own.baseNode)
		sess.ctfRings[team] = ring
	end
	local board: CtfAI.Board = {
		karts = karts,
		own = own,
		enemy = if team == ArenaModeTuning.TEAM_RED then blue else red,
		ring = ring,
		tick = sess.tick,
	}

	local key = `{red.status}:{red.holder or ""}/{blue.status}:{blue.holder or ""}`
	local plan = sess.ctfPlans[team]
	local reaction = CtfAI.skillOf(sess.difficulty).reactionSeconds * TPS
	if plan == nil or plan.flags ~= key or sess.tick - plan.at >= reaction or plan.roles[sid] == nil then
		local previous: { [string]: CtfAI.Role } = if plan ~= nil then plan.roles else {}
		plan = { at = sess.tick, flags = key, roles = CtfAI.plan(graph, ai.difficulty, team, board, previous) }
		sess.ctfPlans[team] = plan :: CtfPlan
	end
	local role = (plan :: CtfPlan).roles[sid]
	if role == nil then
		return nil
	end
	local target, enemy = CtfAI.findTarget(ai, role :: CtfAI.Role, sid, board, state, arenaCtx)
	if enemy ~= nil then
		local ks = ctx.getState(enemy.id)
		if ks ~= nil then
			arenaCtx.closest = closestInfo(ks, enemy.node, ArenaGraph.distance(graph, ai.currentNode, enemy.node))
		end
	end
	return target
end

-- One AI step. Returns the controls and whether the AI asks for a rescue.
function ArenaSession.aiInput(
	sess: Session,
	sid: string,
	state: KartSolver.KartState,
	ctx: Context
): (KartSolver.KartInput, boolean)
	local ka = sess.ais[sid]
	if ka == nil or sess.graph == nil then
		return { accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false },
			false
	end
	local ai = ka.ai
	local graph = sess.graph
	ai.currentNode, ai.onRoad = ArenaAI.locate(graph, state.pos, ai.currentNode, ai.onRoad)
	local animating = ItemEffectState.isDriverInputSuppressed(state.itemEffect)
	local arenaCtx: ArenaAI.Context = {
		waiting = not ctx.active,
		animating = animating,
		items = itemSpots(sess, ctx.itemWorld),
		query = ctx.query,
	}

	-- every other kart, as the role modules see them
	local others: { BattleAI.Other } = {}
	local teamKarts: { SoccerAI.TeamKart } = {}
	local closestKart: KartSolver.KartState? = nil
	local closestId: string? = nil
	local closestD = 99999.0
	local myTeam = sess.teams[sid]
	for _, id in sess.ids do
		local ks = ctx.getState(id)
		if ks ~= nil then
			local eliminated = sess.ts ~= nil and sess.ts.eliminated[id] == true
			local node = kartNode(sess, graph, id, ks.pos)
			table.insert(
				others,
				{ id = id, pos = ks.pos, node = node, isHuman = sess.humans[id] == true, eliminated = eliminated }
			)
			table.insert(teamKarts, {
				id = id,
				pos = ks.pos,
				team = sess.teams[id] or ArenaModeTuning.TEAM_NONE,
				isHuman = sess.humans[id] == true,
				node = node,
				eliminated = eliminated,
			})
			local isEnemy = id ~= sid and not eliminated and (myTeam == nil or sess.teams[id] ~= myTeam)
			if isEnemy then
				local d = dist2(ks.pos, state.pos)
				if d < closestD then
					closestD, closestKart, closestId = d, ks, id
				end
			end
		end
	end
	if closestKart ~= nil and closestId ~= nil then
		local closestNode = kartNode(sess, graph, closestId, closestKart.pos)
		arenaCtx.closest =
			closestInfo(closestKart, closestNode, ArenaGraph.distance(graph, ai.currentNode, closestNode))
	end

	local target: ArenaAI.Target? = nil
	if sess.raceType == "SOCCER" and sess.ball ~= nil and sess.soccer ~= nil then
		-- during the goal phase the AI stands still (soccer_ai.cpp:L110-L130)
		if SoccerWorld.isGoalPhase(sess.soccer) then
			return { accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false },
				false
		end
		local red, blue
		for _, g in sess.arena.goals do
			if g.firstGoal then
				blue = g -- first_goal is the blue team's goal (check_goal.hpp:L72)
			else
				red = g
			end
		end
		local ball = sess.ball
		local ballInfo: SoccerAI.Ball = {
			pos = ball.pos,
			heading = sess.ballHeading,
			radius = (ball.spec :: any).stkRadius or ball.radius,
			moving = math.sqrt(ball.linVel.x ^ 2 + ball.linVel.z ^ 2) >= ArenaModeTuning.BALL_REST_SPEED,
			node = sess.ballNode,
		}
		local data = SoccerAI.ballGoalData(ballInfo, red :: any, blue :: any)
		target = SoccerAI.findTarget(
			ai,
			ka.memory,
			sid,
			state,
			myTeam or ArenaModeTuning.TEAM_RED,
			teamKarts,
			ballInfo,
			data,
			arenaCtx
		)
	else
		local lives: number? = if sess.ts ~= nil then sess.ts.lives[sid] else nil
		local tires: { BattleAI.Other } = {}
		for i, t in sess.tires do
			if t.active then
				table.insert(tires, {
					id = "sta" .. i,
					pos = t.pos,
					node = t.node,
					isHuman = false,
					eliminated = false,
					isSpareTire = true,
				})
			end
		end
		if sess.ctf ~= nil then
			-- Not in STK, whose CTF bots run the flag-blind battle AI (docs/divergences.md)
			target = ctfTarget(sess, graph, sid, state, ctx, arenaCtx, ai)
		end
		if target == nil then
			target = BattleAI.findTarget(ai, sid, state.pos, others, arenaCtx, { lives = lives, tires = tires }, state)
		end
	end
	local input, rescue = ArenaAI.computeInput(ai, state, ctx.dt, target, arenaCtx)
	if ctx.active and not animating then
		input = ArenaAI.freePinned(ai, state, input)
	end
	input = ArenaAI.keepOffEdges(ai, state, input, ctx.query)
	if target ~= nil and target.forceBrake == true then
		ka.memory.forceBrake = true
	end
	return input, rescue
end

-- ===== Hits =====

local function convertModeEvents(sess: Session, events: { { [string]: any } }, out: { Event })
	for _, e in events do
		table.insert(out, e)
		sess.dirty = true
	end
end

-- Ground point below a kart (capture_the_flag.cpp:L427-L447 getDroppedFlagTrans): 1 m above, ray 10 km down.
local function groundBelow(state: KartSolver.KartState, query: KartSolver.WorldQuery): Vec3?
	local origin = { x = state.pos.x, y = state.pos.y + ArenaModeTuning.CTF_DROP_RAY_UP_M, z = state.pos.z }
	local hit = query.raycast(origin, { x = 0, y = -1, z = 0 }, 10000)
	if hit == nil then
		return nil
	end
	return hit.point
end

local finishIfOver: (Session, { Event }) -> ()

-- World::kartHit (explosion, squash, flyable, swatter, bomb, manual rescue). `hitterSid` nil = unknown / self.
function ArenaSession.kartHit(sess: Session, victimSid: string, hitterSid: string?, ctx: Context): { Event }
	local out: { Event } = {}
	if sess.over then
		return out
	end
	if sess.ts ~= nil then
		convertModeEvents(sess, ThreeStrikes.kartHit(sess.ts, victimSid) :: any, out)
	elseif sess.ffa ~= nil then
		convertModeEvents(sess, FreeForAll.kartHit(sess.ffa, victimSid, hitterSid) :: any, out)
	elseif sess.ctf ~= nil then
		local st = ctx.getState(victimSid)
		local drop = if st ~= nil then groundBelow(st, ctx.query) else nil
		convertModeEvents(sess, CaptureTheFlag.kartHit(sess.ctf, victimSid, hitterSid, drop) :: any, out)
	end
	finishIfOver(sess, out)
	return out
end

-- ===== Tick =====

local function finishOrder(sess: Session): { string }
	if sess.ts ~= nil then
		return ThreeStrikes.ranking(sess.ts)
	elseif sess.ffa ~= nil then
		return FreeForAll.ranking(sess.ffa)
	elseif sess.ctf ~= nil then
		-- winning team first, then by kart points
		local order = table.clone(sess.ids)
		local winner = sess.ctf.winner
		table.sort(order, function(a: string, b: string): boolean
			local wa = if winner ~= nil and sess.teams[a] == winner then 1 else 0
			local wb = if winner ~= nil and sess.teams[b] == winner then 1 else 0
			if wa ~= wb then
				return wa > wb
			end
			local sa, sb = sess.ctf.scores[a] or 0, sess.ctf.scores[b] or 0
			if sa ~= sb then
				return sa > sb
			end
			return sess.index[a] < sess.index[b]
		end)
		return order
	elseif sess.soccer ~= nil then
		local order = table.clone(sess.ids)
		table.sort(order, function(a: string, b: string): boolean
			local wa = if SoccerWorld.kartWon(sess.soccer :: SoccerWorld.State, a) then 1 else 0
			local wb = if SoccerWorld.kartWon(sess.soccer :: SoccerWorld.State, b) then 1 else 0
			if wa ~= wb then
				return wa > wb
			end
			return sess.index[a] < sess.index[b]
		end)
		return order
	end
	return table.clone(sess.ids)
end

local function endMatch(sess: Session, out: { Event })
	if sess.over then
		return
	end
	sess.over = true
	sess.dirty = true
	local order = finishOrder(sess)
	local times: { [string]: number } = {}
	for i, id in order do
		times[id] = sess.tick / TPS + i * 0.001
	end
	table.insert(out, { kind = "finishAll", order = order, times = times })
end

-- A mode module reported raceOver: finish the match (idempotent).
function finishIfOver(sess: Session, out: { Event })
	for _, e in out do
		if e.kind == "raceOver" then
			endMatch(sess, out)
			return
		end
	end
end

local function freezeKarts(sess: Session, ctx: Context)
	for sid, f in sess.frozen do
		local st = ctx.getState(sid)
		if st ~= nil then
			st.pos = { x = f.pos.x, y = f.pos.y, z = f.pos.z }
			st.rot = f.rot
			st.linVel = { x = 0, y = 0, z = 0 }
			st.angVel = { x = 0, y = 0, z = 0 }
			st.speed = 0
		end
	end
end

local function resetKartsToStarts(sess: Session, ctx: Context, out: { Event })
	sess.frozen = {}
	for _, sid in sess.ids do
		local st = ctx.getState(sid)
		if st ~= nil then
			local pos, yaw = ArenaSession.startPose(sess, sid)
			ArenaSession.placeKart(st, pos, yaw, ctx.query)
			table.insert(out, { kind = "place", id = sid })
		end
	end
	if sess.ball ~= nil then
		SoccerBall.reset(sess.ball)
		SoccerBall.setEnabled(sess.ball, true)
	end
end

local function stepSoccer(sess: Session, ctx: Context, out: { Event })
	local ball, world = sess.ball :: SoccerBall.Ball, sess.soccer :: SoccerWorld.State
	if not ball.enabled and not SoccerWorld.isGoalPhase(world) then
		SoccerBall.setEnabled(ball, true) -- onGo (soccer_world.cpp:L388-L393)
	end
	SoccerBall.step(ball, ctx.query, ctx.dt)
	if ctx.trackObjectWorld ~= nil and ctx.trackObjectWorld.collidable ~= nil then
		for _, body in ctx.trackObjectWorld.collidable do
			if body.kind == "mover" then
				SoccerBall.collideMover(ball, body.pos, body.half, body.linVel)
			end
		end
	end
	for _, sid in sess.ids do
		local st = ctx.getState(sid)
		if st ~= nil and SoccerBall.collideKart(ball, sess.index[sid], st, ctx.query) then
			SoccerWorld.setBallHitter(world, sid)
		end
	end
	local speedH = math.sqrt(ball.linVel.x ^ 2 + ball.linVel.z ^ 2)
	if speedH >= ArenaModeTuning.BALL_REST_SPEED then
		sess.ballHeading = math.atan2(ball.linVel.x, ball.linVel.z)
	end
	local onNavmesh = true
	if sess.graph ~= nil then
		sess.ballNode = ArenaGraph.findRoadSector(sess.graph, ball.pos, sess.ballNode, nil, true)
		onNavmesh = sess.ballNode ~= nil
		local bounds = sess.boundsGraph
		if bounds ~= nil then
			-- The AI's graph only covers floor a kart can drive on; the match's play area is still the author's navmesh.
			sess.boundsBallNode = ArenaGraph.findRoadSector(bounds, ball.pos, sess.boundsBallNode, nil, true)
			onNavmesh = sess.boundsBallNode ~= nil
			if sess.ballNode == nil and onNavmesh then
				-- Ball on a bank or ledge the AI graph skips: aim at the nearest drivable quad instead of nothing.
				sess.ballNode = ArenaGraph.nearestNode(sess.graph, ball.pos)
			end
		end
	end
	for _, e in SoccerWorld.step(world, ball.prevPos, ball.pos, onNavmesh) do
		if e.kind == "ballReset" then
			SoccerBall.reset(ball)
			SoccerBall.setEnabled(ball, false)
			sess.dirty = true
			if e.reason == "goal" then
				sess.frozen = {}
				for _, sid in sess.ids do
					local st = ctx.getState(sid)
					if st ~= nil then
						sess.frozen[sid] = { pos = { x = st.pos.x, y = st.pos.y, z = st.pos.z }, rot = st.rot }
					end
				end
			end
		elseif e.kind == "kartsReset" then
			resetKartsToStarts(sess, ctx, out)
			sess.ballNode = nil
		end
		table.insert(out, table.clone(e :: any))
		sess.dirty = true
		if e.kind == "raceOver" then
			endMatch(sess, out)
		end
	end
	local inGoalPhase = SoccerWorld.isGoalPhase(world)
	if inGoalPhase then
		freezeKarts(sess, ctx)
	end
	-- The phase ends on a tick with no event of its own; without this the clients' mode state kept saying "goal
	-- phase" until the periodic refresh, up to half a second after the karts were already racing again.
	if inGoalPhase ~= sess.goalPhaseShown then
		sess.goalPhaseShown = inGoalPhase
		sess.dirty = true
	end
end

local function stepSpareTires(sess: Session, ctx: Context, out: { Event })
	local ts = sess.ts :: ThreeStrikes.State
	local events, count, lifespan = ThreeStrikes.step(ts)
	convertModeEvents(sess, events :: any, out)
	if count > 0 then
		local started = 0
		for _, t in sess.tires do
			if started >= count then
				break
			end
			if not t.active then
				SpareTire.spawn(
					t,
					sess.graph :: ArenaGraph.Graph,
					ts.tick,
					lifespan,
					1 + math.floor(nextRandom(sess) * #t.targets)
				)
				started += 1
			end
		end
	end
	local graph = sess.graph
	if graph == nil then
		return
	end
	-- the spare tire cruises at half the AI speed (spare_tire_ai.cpp:L73)
	local speed = KartTuning.ai.defaultCruiseSpeedMps * ArenaModeTuning.STA_SPEED_FRACTION
	for _, t in sess.tires do
		if t.active then
			SpareTire.step(t, graph, ts.tick, ctx.dt, speed)
			for _, sid in aliveIds(sess) do
				local st = ctx.getState(sid)
				if st ~= nil and SpareTire.touches(t, st.pos) then
					local gained, evs = ThreeStrikes.addLife(ts, sid)
					convertModeEvents(sess, evs :: any, out)
					SpareTire.unspawn(t) -- crashed() unspawns even at 3 lives
					sess.dirty = true
					if not gained then
						table.insert(out, { kind = "message", id = sid, text = "lifeMax" })
					end
					break
				end
			end
		end
	end
end

function ArenaSession.step(sess: Session, ctx: Context): { Event }
	local out: { Event } = {}
	if sess.over or not ctx.active then
		return out
	end
	sess.tick += 1
	if sess.soccer ~= nil then
		stepSoccer(sess, ctx, out)
	elseif sess.ts ~= nil then
		stepSpareTires(sess, ctx, out)
	elseif sess.ffa ~= nil then
		convertModeEvents(sess, FreeForAll.step(sess.ffa) :: any, out)
	elseif sess.ctf ~= nil then
		local karts: { [string]: CaptureTheFlag.KartInfo } = {}
		for _, sid in sess.ids do
			local st = ctx.getState(sid)
			if st ~= nil then
				local off = ArenaModeTuning.CTF_KART_FLAG_OFFSET
				-- g_kart_flag_offset in the kart frame (x, y, z) -> world
				local carry = Math3D.add(st.pos, Math3D.quatRotateVec(st.rot, { x = off[1], y = off[2], z = off[3] }))
				karts[sid] = {
					pos = st.pos,
					carryPos = carry,
					busy = ItemEffectState.isDriverInputSuppressed(st.itemEffect),
				}
			end
		end
		convertModeEvents(sess, CaptureTheFlag.step(sess.ctf, karts) :: any, out)
		if (sess.ctf.red.status == "held" or sess.ctf.blue.status == "held") and (sess.tick % 12 == 0) then
			sess.dirty = true
		end
	end
	finishIfOver(sess, out)
	return out
end

-- ===== Live join =====

-- A player joins a running match (WorldWithRank::addReservedKart, world.hpp:L365-L370; FFA score reset to 0,
-- free_for_all.hpp:L82-L87). Only the modes STK allows live joining in (LiveJoinPolicy.supportsLiveJoining).
-- STK reserves placeholder karts when the race starts (server_lobby.cpp:L4118-L4164); OpenKart appends the kart on
-- join instead (docs/divergences.md). `team` / `slot` are required for soccer and CTF.
function ArenaSession.addLiveKart(sess: Session, sid: string, team: number?, slot: number?): boolean
	local rt = sess.raceType
	if rt ~= "SOCCER" and rt ~= "CAPTURE_THE_FLAG" and rt ~= "FREE_FOR_ALL" then
		return false
	end
	if table.find(sess.ids, sid) ~= nil then
		-- A player who left and came back: the same kart slot and team, with the score of a fresh reserved kart
		-- (free_for_all.hpp:L82-L87). Nothing is registered twice.
		if sess.ffa ~= nil then
			sess.ffa.scores[sid] = 0
		end
		sess.dirty = true
		return true
	end
	if rt ~= "FREE_FOR_ALL" and (team == nil or slot == nil) then
		return false
	end
	table.insert(sess.ids, sid)
	-- A removed kart keeps its world index, and a new one never reuses another kart's.
	if sess.index[sid] == nil then
		local highest = 0
		for _, i in sess.index do
			highest = math.max(highest, i)
		end
		sess.index[sid] = highest + 1
	end
	sess.humans[sid] = true
	if team ~= nil then
		sess.teams[sid] = team
	end
	if slot ~= nil then
		sess.slots[sid] = slot
	end
	local ffa = sess.ffa
	if ffa ~= nil then
		table.insert(ffa.ids, sid)
		ffa.scores[sid] = 0
		ffa.humans[sid] = true
	end
	local ctf = sess.ctf
	if ctf ~= nil then
		table.insert(ctf.ids, sid)
		ctf.scores[sid] = 0
		ctf.captures[sid] = 0
		ctf.returns[sid] = 0
		ctf.tags[sid] = 0
	end
	sess.dirty = true
	return true
end

local function removeFrom(list: { string }, sid: string)
	local at = table.find(list, sid)
	if at ~= nil then
		table.remove(list, at)
	end
end

-- A human kart is taken out of the running match (online AFK check): it stops scoring, being targeted and counting
-- towards the end conditions, and a flag it carried goes back to base. Its team, start slot and world index are kept
-- for a live join back. Returns the events to apply (the match may be over now).
function ArenaSession.removeKart(sess: Session, sid: string): { Event }
	local out: { Event } = {}
	if table.find(sess.ids, sid) == nil then
		return out
	end
	local ctf = sess.ctf
	if ctf ~= nil then
		convertModeEvents(sess, CaptureTheFlag.loseFlagForKart(ctf, sid, nil) :: any, out)
		removeFrom(ctf.ids, sid)
	end
	removeFrom(sess.ids, sid)
	sess.humans[sid] = nil
	sess.frozen[sid] = nil
	sess.ais[sid] = nil
	local ffa = sess.ffa
	if ffa ~= nil then
		removeFrom(ffa.ids, sid)
		ffa.humans[sid] = nil
	end
	local ts = sess.ts
	if ts ~= nil then
		convertModeEvents(sess, ThreeStrikes.removeKart(ts, sid) :: any, out)
	end
	sess.dirty = true
	finishIfOver(sess, out)
	return out
end

-- ===== Queries for the server / HUD =====

function ArenaSession.isEliminated(sess: Session, sid: string): boolean
	return sess.ts ~= nil and sess.ts.eliminated[sid] == true
end

-- Free For All style scores / lives for the HUD (sid -> number)
function ArenaSession.kartValues(sess: Session): { [string]: number }
	if sess.ts ~= nil then
		return table.clone(sess.ts.lives)
	elseif sess.ffa ~= nil then
		return table.clone(sess.ffa.scores)
	elseif sess.ctf ~= nil then
		return table.clone(sess.ctf.scores)
	elseif sess.soccer ~= nil then
		return {}
	end
	return {}
end

-- Serializable HUD state for the ModeState remote.
function ArenaSession.snapshot(sess: Session): { [string]: any }
	local out: { [string]: any } = {
		kind = sess.raceType,
		trackId = sess.arena.trackId,
		ids = table.clone(sess.ids),
		matchDuration = sess.tick / TPS,
		values = ArenaSession.kartValues(sess),
		teams = sess.teams,
		over = sess.over,
	}
	if sess.ts ~= nil then
		local tires: { { number } } = {}
		for _, t in sess.tires do
			if t.active then
				table.insert(tires, { t.pos.x, t.pos.y, t.pos.z })
			end
		end
		local elimTimes: { [string]: number } = {}
		for sid, elimTick in sess.ts.elimTick do
			elimTimes[sid] = elimTick / TPS
		end
		out.tires = tires
		out.eliminated = sess.ts.eliminated
		out.elimTimes = elimTimes
		out.order = ThreeStrikes.ranking(sess.ts)
		out.fastMusic = sess.ts.fastMusic
	elseif sess.ffa ~= nil then
		out.clock = FreeForAll.clock(sess.ffa)
		out.timed = sess.ffa.config.timeLimit ~= nil
		out.hitLimit = sess.ffa.config.hitLimit
		out.order = FreeForAll.ranking(sess.ffa)
	elseif sess.ctf ~= nil then
		local c = sess.ctf
		out.clock = CaptureTheFlag.clock(c)
		out.timed = c.config.timeLimit ~= nil
		out.redScore, out.blueScore = c.redScore, c.blueScore
		out.winner = c.winner
		out.captures = table.clone(c.captures)
		out.returns = table.clone(c.returns)
		out.tags = table.clone(c.tags)
		out.captureLimit = c.config.captureLimit
		local function flag(f: CaptureTheFlag.Flag): { [string]: any }
			return {
				status = f.status,
				holder = f.holder,
				pos = { f.pos.x, f.pos.y, f.pos.z },
				base = { f.base.x, f.base.y, f.base.z },
				deactivated = f.deactivatedTicks > 0,
			}
		end
		out.red, out.blue = flag(c.red), flag(c.blue)
	elseif sess.soccer ~= nil then
		local w = sess.soccer
		out.clock = SoccerWorld.clock(w)
		out.timed = w.config.timeLimit ~= nil
		out.goalTarget = w.config.goalTarget
		out.redScore, out.blueScore =
			SoccerWorld.score(w, ArenaModeTuning.TEAM_RED), SoccerWorld.score(w, ArenaModeTuning.TEAM_BLUE)
		out.goalPhase = SoccerWorld.isGoalPhase(w)
		out.winner = w.winner
		local scorers: { { [string]: any } } = {}
		for _, s in w.redScorers do
			table.insert(
				scorers,
				{ id = s.id, team = ArenaModeTuning.TEAM_RED, correct = s.correctGoal, time = s.time }
			)
		end
		for _, s in w.blueScorers do
			table.insert(
				scorers,
				{ id = s.id, team = ArenaModeTuning.TEAM_BLUE, correct = s.correctGoal, time = s.time }
			)
		end
		out.scorers = scorers
	end
	sess.dirty = false
	return out
end

-- Studio-only test helper: force-finishes the active arena session with deterministic scores so results UI can be
-- verified without playing a full match.
function ArenaSession.forceFinishForTest(sess: Session, redOrTopScore: number?, blueOrSecondScore: number?): { Event }
	local out: { Event } = {}
	local a = math.max(0, math.floor(redOrTopScore or 0))
	local b = math.max(0, math.floor(blueOrSecondScore or 0))
	if sess.soccer ~= nil then
		local w = sess.soccer
		table.clear(w.redScorers)
		table.clear(w.blueScorers)
		local redPlayer: string? = nil
		local bluePlayer: string? = nil
		for _, sid in sess.ids do
			if sess.teams[sid] == ArenaModeTuning.TEAM_RED and redPlayer == nil then
				redPlayer = sid
			elseif sess.teams[sid] == ArenaModeTuning.TEAM_BLUE and bluePlayer == nil then
				bluePlayer = sid
			end
		end
		local rId = redPlayer or sess.ids[1] or "1"
		local bId = bluePlayer or sess.ids[2] or rId
		for i = 1, a do
			table.insert(w.redScorers, { id = rId, correctGoal = true, time = i * 12.5 })
		end
		for i = 1, b do
			table.insert(w.blueScorers, { id = bId, correctGoal = true, time = i * 14.0 })
		end
		w.raceOver = true
		w.winner = if a > b then ArenaModeTuning.TEAM_RED elseif b > a then ArenaModeTuning.TEAM_BLUE else nil
		sess.over = false
		endMatch(sess, out)
	elseif sess.ctf ~= nil then
		local c = sess.ctf
		c.redScore = a
		c.blueScore = b
		local redTeam: { string } = {}
		local blueTeam: { string } = {}
		for _, sid in sess.ids do
			c.captures[sid] = 0
			c.returns[sid] = 0
			c.tags[sid] = 0
			c.scores[sid] = 0
			if sess.teams[sid] == ArenaModeTuning.TEAM_RED then
				table.insert(redTeam, sid)
			else
				table.insert(blueTeam, sid)
			end
		end
		if #redTeam > 0 then
			c.captures[redTeam[1]] = a
			c.scores[redTeam[1]] = a * ArenaModeTuning.CTF_CAPTURED_SCORE
			c.returns[redTeam[1]] = if a > 0 then 1 else 0
		end
		if #blueTeam > 0 then
			c.captures[blueTeam[1]] = b
			c.scores[blueTeam[1]] = b * ArenaModeTuning.CTF_CAPTURED_SCORE + 2
			c.tags[blueTeam[1]] = 2
		end
		c.raceOver = true
		c.winner = if a > b then ArenaModeTuning.TEAM_RED elseif b > a then ArenaModeTuning.TEAM_BLUE else nil
		sess.over = false
		endMatch(sess, out)
	elseif sess.ffa ~= nil then
		local f = sess.ffa
		local humanSid: string? = nil
		for sid in sess.humans do
			humanSid = sid
			break
		end
		local firstSid = humanSid or sess.ids[1]
		for _, sid in sess.ids do
			f.scores[sid] = if sid == firstSid then a else b
		end
		f.raceOver = true
		sess.over = false
		endMatch(sess, out)
	elseif sess.ts ~= nil then
		local t = sess.ts
		local humanSid: string? = nil
		for sid in sess.humans do
			humanSid = sid
			break
		end
		local survivor = humanSid or sess.ids[1]
		local elimIdx = 1
		for _, sid in sess.ids do
			if sid == survivor then
				t.lives[sid] = 2
				t.eliminated[sid] = false
				t.elimTick[sid] = nil
			else
				t.lives[sid] = 0
				t.eliminated[sid] = true
				t.elimTick[sid] = 120 * (10 + elimIdx * 5)
				elimIdx += 1
			end
		end
		t.raceOver = true
		sess.over = false
		endMatch(sess, out)
	end
	return out
end

-- Replicated ball state (SoccerBall.capture) or nil without a ball.
function ArenaSession.ballNet(sess: Session): { number }?
	if sess.ball == nil then
		return nil
	end
	return SoccerBall.capture(sess.ball)
end

type ObjectEntry = {
	proxy: Flyable.ObjectProxy,
	list: { Flyable.ObjectProxy },
	holder: { sidOf: (number) -> string? },
}
local NO_OBJECTS: { Flyable.ObjectProxy } = table.freeze({}) :: any
local objectCache: { [Session]: ObjectEntry } = setmetatable({}, { __mode = "k" }) :: any

-- The soccer ball / puck as a target for projectiles (physics.cpp:L342-L367): bowling balls, cakes, basketballs and
-- plungers hit it, explosions push it (SoccerBall.handleExplosion) and the projectile's owner becomes the ball hitter.
-- `sidOfKartId` maps a flyable owner's kart id to its match session id. While the ball is out of play (goal phase,
-- soccer_world.cpp:L495-L496 disables its body) nothing can hit it. Call once per tick, after the ball has stepped.
function ArenaSession.flyableObjects(sess: Session, sidOfKartId: (number) -> string?): { Flyable.ObjectProxy }
	local ball, world = sess.ball, sess.soccer
	if ball == nil or world == nil or not ball.enabled then
		return NO_OBJECTS
	end
	local entry = objectCache[sess]
	if entry == nil then
		local holder = { sidOf = sidOfKartId }
		local proxy: Flyable.ObjectProxy = {
			pos = ball.pos,
			prevPos = ball.prevPos,
			radius = ball.radius,
			halfHeight = ball.halfHeight,
			isSphere = ball.isSphere,
			onHit = function(ownerId: number)
				local sid = holder.sidOf(ownerId)
				if sid ~= nil and sess.index[sid] ~= nil then
					ball.hitter = sess.index[sid]
					ball.lastKartContactTick = ball.tick
					SoccerWorld.setBallHitter(world, sid)
				end
			end,
			onExplosion = function(centre: Vec3, directHit: boolean, impactVel: Vec3?)
				SoccerBall.handleExplosion(ball, centre, directHit, impactVel)
			end,
		}
		entry = { proxy = proxy, list = { proxy }, holder = holder }
		objectCache[sess] = entry
	end
	local cached = entry :: ObjectEntry
	cached.holder.sidOf = sidOfKartId
	-- SoccerBall.step / reset replace these tables, so refresh them every tick
	cached.proxy.pos = ball.pos
	cached.proxy.prevPos = ball.prevPos
	return cached.list
end

return ArenaSession
