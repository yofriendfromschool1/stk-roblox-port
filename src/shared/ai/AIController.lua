--!strict
-- src/shared/ai/AIController.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/ai_base_controller.cpp:L86-L216,
-- src/karts/controller/ai_base_lap_controller.cpp:L195-L240,
-- src/karts/controller/ai_properties.cpp:L128-L136, and
-- src/karts/controller/skidding_ai.cpp:L330-L500, L1081-L1741, L1989-L2450, L2695-L3120,
-- src/karts/controller/ai_base_controller.cpp:L234-L285, src/karts/controller/ai_base_lap_controller.cpp:L200-L223,
-- and src/tracks/graph.cpp:L667-L808 (STK 1.5)

local FixedStep = require("../sim/FixedStep")
local ItemTuning = require("../ItemTuning")
local LapDistance = require("../race/LapDistance")
local FtlPace = require("./FtlPace")
local ItemEffectState = require("../sim/ItemEffectState")
local KartSolver = require("../sim/KartSolver")
local KartTuning = require("../KartTuning")
local Math3D = require("../sim/Math3D")
local MaxSpeed = require("../kart/MaxSpeed")
local RaceModeTuning = require("../race/modes/RaceModeTuning")
local Skidding = require("../kart/Skidding")
local ThreeDAnimation = require("../track/ThreeDAnimation")
local TrackObjectWorld = require("../sim/TrackObjectWorld")

type Vec3 = Math3D.Vec3

export type DrivelinePoint = {
	x: number,
	y: number?,
	z: number,
}

export type DrivelineBranch = {
	fromQuad: number,
	toQuad: number,
	points: { DrivelinePoint },
}

export type RouteGraph = {
	mainCount: number,
	totalNodes: number,
	nodes: { DrivelinePoint },
	successors: { { number } },
	isBranch: { boolean },
	branchIdx: { number },
	branchQuadIdx: { number },
	mainEquiv: { number },
	cumDistances: { number },
	totalMainLength: number,
}

export type AIContext = {
	difficulty: string?,
	distToPlayer: number?,
	aiPos: number?,
	numAi: number?,
	nearestAheadDist: number?,
	nearestBehindDist: number?,
	aheadAngleAbs: number?,
	behindAngleAbs: number?,
	aheadInvuln: boolean?,
	behindInvuln: boolean?,
	aheadHasShield: boolean?,
	incomingThreat: boolean?,
	applySpeedCap: boolean?,
	itemWorld: any?,
	trackObjectWorld: TrackObjectWorld.World?,
	lapsRemaining: number?,
	hazards: { { pos: Vec3, radius: number, kind: string } }?,
	-- Follow the Leader (src/modes/follow_the_leader.cpp, skidding_ai.cpp). ftlMode caps the nitro reserve;
	-- ftlLeader forces the best driving; ftlDistanceLeader/ftlInitialPosition drive the "too close" brake.
	ftlMode: boolean?,
	ftlLeader: boolean?,
	ftlDistanceLeader: number?,
	ftlInitialPosition: number?,
	ftlLeaderSpeed: number?,
}

export type AIState = {
	-- Last controls computed outside an animation; replayed while the kart is animated.
	heldInput: KartSolver.KartInput?,
	trackNodeIdx: number,
	lap: number,
	checkpoint: number,
	lapDistance: number,
	totalDistance: number,
	passedMidpoint: boolean,
	prevSteer: number,
	lastLookaheadDistM: number,
	skidProbState: number, -- 0: NOT_YET, 1: SKID, 2: NO_SKID
	timeSinceLastShot: number,
	lastUsedPowerup: number,
	rngState: number,
	curveDir: number, -- -1 left, 0 straight, +1 right
	curveRadius: number,
	curveLastNode: number,
	curveAngleRad: number,
	lateralOffsetM: number,
	plannedShortcut: boolean,
	usedShortcutThisLap: boolean,
	lastRoute: string,
	completedRoutes: { string },
	nextNodeIndex: { number },
	nextNodeChoices: { [number]: number },
	crashTicks: { number }, -- race ticks of recent wall hits (STK m_collision_ticks)
}

export type NetAIState = {
	trackNodeIdx: number,
	lap: number,
	checkpoint: number,
	lapDistance: number,
	totalDistance: number,
	passedMidpoint: boolean,
	prevSteer: number,
	rngState: number,
	lateralOffsetM: number,
	plannedShortcut: boolean,
	usedShortcutThisLap: boolean,
	lastRoute: string,
	nextNodeIndex: { number },
	nextNodeChoices: { [number]: number },
	crashTicks: { number },
}

local SKID_PROBAB_NOT_YET = 0
local SKID_PROBAB_SKID = 1
local SKID_PROBAB_NO_SKID = 2

local DEFAULT_ROAD_HALF_WIDTH_M = 5.5

local AIController = {}

local function nextRand01(ai: AIState, kartState: KartSolver.KartState?): number
	if kartState ~= nil then
		local r = KartSolver.nextRand01(kartState)
		ai.rngState = kartState.rngState
		return r
	end
	ai.rngState = (ai.rngState * 1664525 + 1013904223) % 4294967296
	return ai.rngState / 4294967296
end

local function coerceSeed(seed: number?): number
	if type(seed) ~= "number" or seed ~= seed then
		return 135792468
	end
	local s = math.floor(math.abs(seed)) % 4294967296
	if s == 0 then
		return 135792468
	end
	return s
end

local function normalizeAngle(angle: number): number
	local a = angle % (2.0 * math.pi)
	if a > math.pi then
		a -= 2.0 * math.pi
	elseif a < -math.pi then
		a += 2.0 * math.pi
	end
	return a
end

local function wrapIdx(idx: number, n: number): number
	return ((idx - 1) % n) + 1
end

local function evalPiecewise(points: { { number } }, x: number): number
	local count = #points
	if count == 0 then
		return 1.0
	end
	if x <= points[1][1] then
		return points[1][2]
	end
	for i = 2, count do
		local x0, y0 = points[i - 1][1], points[i - 1][2]
		local x1, y1 = points[i][1], points[i][2]
		if x <= x1 then
			local span = x1 - x0
			if math.abs(span) < 1e-6 then
				return y1
			end
			local t = (x - x0) / span
			return y0 + (y1 - y0) * t
		end
	end
	return points[count][2]
end

local function buildCumDistances(points: { DrivelinePoint }): ({ number }, number)
	local n = #points
	local cum: { number } = table.create(n, 0.0)
	local total = 0.0
	for i = 1, n do
		cum[i] = total
		local p0 = points[i]
		local p1 = points[wrapIdx(i + 1, n)]
		total += math.sqrt((p1.x - p0.x) ^ 2 + (p1.z - p0.z) ^ 2)
	end
	return cum, total
end

function AIController.computeTotalLapLength(points: { DrivelinePoint }): number
	local _, total = buildCumDistances(points)
	return total
end

local graphCache: { [any]: { [any]: RouteGraph } } = {}
local NO_BRANCH_KEY = newproxy(false)

local function buildRouteGraph(points: { DrivelinePoint }, branches: { DrivelineBranch }?): RouteGraph
	local bKey: any = if branches ~= nil then branches else NO_BRANCH_KEY
	local byPts = graphCache[points]
	if byPts ~= nil and byPts[bKey] ~= nil then
		return byPts[bKey]
	end

	local mainCount = #points
	local cum, totalMain = buildCumDistances(points)
	local nodes: { DrivelinePoint } = table.create(mainCount)
	local successors: { { number } } = table.create(mainCount)
	local isBranch: { boolean } = table.create(mainCount)
	local branchIdx: { number } = table.create(mainCount)
	local branchQuadIdx: { number } = table.create(mainCount)
	local mainEquiv: { number } = table.create(mainCount)

	for i = 1, mainCount do
		nodes[i] = points[i]
		isBranch[i] = false
		branchIdx[i] = 0
		branchQuadIdx[i] = i
		mainEquiv[i] = i
		successors[i] = if mainCount > 0 then { wrapIdx(i + 1, mainCount) } else { 1 }
	end

	if branches ~= nil and mainCount >= 2 then
		for bIdx, br in branches do
			local bPts = br.points
			local bLen = #bPts
			if bLen > 0 then
				-- Never clamp off-main sub-branches (fromQuad/toQuad >= mainCount) onto the finish line.
				if br.fromQuad < 0 or br.fromQuad >= mainCount or br.toQuad < 0 or br.toQuad >= mainCount then
					continue
				end
				local fromIdx = br.fromQuad + 1
				local toIdx = br.toQuad + 1
				local spanEquiv = (toIdx - fromIdx) % mainCount
				-- Skip duplicate fromQuad point so forks do not start with a zero-length edge.
				local firstJ = 1
				if bLen > 1 then
					local fPt = nodes[fromIdx]
					local b0 = bPts[1]
					local ddx, ddz = b0.x - fPt.x, b0.z - fPt.z
					if ddx * ddx + ddz * ddz < 0.05 * 0.05 then
						firstJ = 2
					end
				end
				local startNodeIdx = #nodes + 1
				table.insert(successors[fromIdx], startNodeIdx)
				for j = firstJ, bLen do
					local idx = #nodes + 1
					nodes[idx] = bPts[j]
					isBranch[idx] = true
					branchIdx[idx] = bIdx
					branchQuadIdx[idx] = j
					local frac = (j - firstJ + 1) / (bLen - firstJ + 2)
					local eq = fromIdx + spanEquiv * frac
					if eq > mainCount then
						eq = ((eq - 1) % mainCount) + 1
					end
					mainEquiv[idx] = eq
					if j < bLen then
						successors[idx] = { idx + 1 }
					else
						successors[idx] = { toIdx }
					end
				end
			end
		end
	end

	local g: RouteGraph = {
		mainCount = mainCount,
		totalNodes = #nodes,
		nodes = nodes,
		successors = successors,
		isBranch = isBranch,
		branchIdx = branchIdx,
		branchQuadIdx = branchQuadIdx,
		mainEquiv = mainEquiv,
		cumDistances = cum,
		totalMainLength = totalMain,
	}
	if byPts == nil then
		byPts = {}
		graphCache[points] = byPts
	end
	byPts[bKey] = g
	return g
end

-- The AI's chosen route as links (STK m_next_node_index). `selected` is false for nodes the route skips.
type PathLinks = {
	nextOf: { number },
	prevOf: { number },
	selected: { boolean },
}

local pathLinkCache: { [any]: PathLinks } = setmetatable({}, { __mode = "k" }) :: any

-- `nextNodeIndex` tables are replaced, never mutated, so their identity keys the cache.
local function getPathLinks(graph: RouteGraph, nextNodeIndex: { number }?): PathLinks
	local total = graph.totalNodes
	local chosen: { number }? = if nextNodeIndex ~= nil and #nextNodeIndex == total then nextNodeIndex else nil
	local key: any = if chosen ~= nil then chosen else graph
	local cached = pathLinkCache[key]
	if cached ~= nil and #cached.nextOf == total then
		return cached
	end
	local nextOf: { number } = table.create(total, 1)
	for i = 1, total do
		nextOf[i] = if chosen ~= nil then chosen[i] else graph.successors[i][1] or i
	end
	local prevOf: { number } = table.create(total, 0)
	local selected: { boolean } = table.create(total, chosen == nil)
	if chosen ~= nil then
		local walk = 1
		while not selected[walk] do
			selected[walk] = true
			prevOf[nextOf[walk]] = walk
			walk = nextOf[walk]
		end
	end
	for i = 1, total do
		for _, succ in graph.successors[i] do
			if prevOf[succ] == 0 then
				prevOf[succ] = i
			end
		end
	end
	for i = 1, total do
		if prevOf[i] == 0 then
			prevOf[i] = i
		end
	end
	local links: PathLinks = { nextOf = nextOf, prevOf = prevOf, selected = selected }
	pathLinkCache[key] = links
	return links
end

-- Unclamped parameter of `pos` along a->b, and the XZ distance to the point clamped into [lo, hi].
local function projectSpan(pos: Vec3, a: DrivelinePoint, b: DrivelinePoint, lo: number, hi: number): (number, number)
	local sx = b.x - a.x
	local sz = b.z - a.z
	local lenSq = sx * sx + sz * sz
	local t = if lenSq > 1e-8 then ((pos.x - a.x) * sx + (pos.z - a.z) * sz) / lenSq else 0.0
	local c = math.clamp(t, lo, hi)
	return t, math.sqrt((pos.x - a.x - sx * c) ^ 2 + (pos.z - a.z - sz * c) ^ 2)
end

-- Vertical window of Quad::pointInside (src/tracks/quad.cpp:L125-L128).
local function heightWithin(pos: Vec3, graph: RouteGraph, links: PathLinks, i: number): boolean
	local node = graph.nodes[i]
	-- An add-on's quad carries its quads.xml <height-testing> window when the track sets one (drive_graph.cpp:L117-L121).
	local window = node :: any
	local y = node.y
	if y == nil then
		return true
	end
	local backY = (y + (graph.nodes[links.prevOf[i]].y or y)) * 0.5
	local frontY = (y + (graph.nodes[links.nextOf[i]].y or y)) * 0.5
	return pos.y - math.min(y, backY, frontY) >= (window.heightMin or KartTuning.ai.roadSectorMinHeightM)
		and pos.y - math.max(y, backY, frontY) <= (window.heightMax or KartTuning.ai.roadSectorMaxHeightM)
end

-- Node i's quad is centred on its driveline point and reaches halfway to each neighbour. Only centres are
-- imported, so a fixed half road width stands in for the quad's side edges (docs/divergences.md).
local function nodeContains(pos: Vec3, graph: RouteGraph, links: PathLinks, i: number): boolean
	if not heightWithin(pos, graph, links, i) then
		return false
	end
	local c = graph.nodes[i]
	local tBack, dBack = projectSpan(pos, graph.nodes[links.prevOf[i]], c, 0.5, 1.0)
	if tBack >= 0.5 and tBack <= 1.0 and dBack <= DEFAULT_ROAD_HALF_WIDTH_M then
		return true
	end
	local tFront, dFront = projectSpan(pos, c, graph.nodes[links.nextOf[i]], 0.0, 0.5)
	if tFront >= 0.0 and tFront < 0.5 and dFront <= DEFAULT_ROAD_HALF_WIDTH_M then
		return true
	end
	-- Outer wedge of a corner, between the two half segments.
	return tBack > 1.0 and tFront < 0.0 and dFront <= DEFAULT_ROAD_HALF_WIDTH_M
end

local function distanceToNodeLine(pos: Vec3, graph: RouteGraph, links: PathLinks, i: number): number
	local c = graph.nodes[i]
	local _, dBack = projectSpan(pos, graph.nodes[links.prevOf[i]], c, 0.5, 1.0)
	local _, dFront = projectSpan(pos, c, graph.nodes[links.nextOf[i]], 0.0, 0.5)
	return math.min(dBack, dFront)
end

-- Ported from Graph::findOutOfRoadSector (src/tracks/graph.cpp:L741-L808).
local function findOutOfRoadNode(pos: Vec3, graph: RouteGraph, links: PathLinks): number
	local best = 0
	local bestDist = math.huge
	for phase = 1, 2 do
		for i = 1, graph.totalNodes do
			local d = distanceToNodeLine(pos, graph, links, i)
			if d < bestDist and (phase == 2 or heightWithin(pos, graph, links, i)) then
				bestDist = d
				best = i
			end
		end
		if best ~= 0 then
			break
		end
	end
	if best == 0 then
		return 1
	end
	-- Neighbouring quads tie where they meet: take the one further along so the target stays ahead.
	for _ = 1, 2 do
		local nxt = links.nextOf[best]
		if distanceToNodeLine(pos, graph, links, nxt) > bestDist + 1e-6 then
			break
		end
		best = nxt
	end
	return best
end

-- Ported from AIBaseLapController::update + Graph::findRoadSector (ai_base_lap_controller.cpp:L200-L223,
-- graph.cpp:L667-L713): stay on the current quad, else look only forward, else search off road.
-- Returns the node and whether `pos` is on that node's quad.
local function findRoadNode(pos: Vec3, graph: RouteGraph, links: PathLinks, hintIdx: number?): (number, boolean)
	if graph.totalNodes == 0 then
		return 1, false
	end
	if hintIdx ~= nil and hintIdx >= 1 and hintIdx <= graph.totalNodes then
		local walk: number = hintIdx
		for _ = 0, KartTuning.ai.roadSectorLookAhead do
			if nodeContains(pos, graph, links, walk) then
				return walk, true
			end
			walk = links.nextOf[walk]
		end
	end
	local found = findOutOfRoadNode(pos, graph, links)
	return found, nodeContains(pos, graph, links, found)
end

-- Choose the fork successor whose route contains `idx`, so a kart pushed onto (or past) the other route keeps
-- driving forward on it instead of turning back to the fork (docs/divergences.md).
local function adoptRoute(ai: AIState, graph: RouteGraph, idx: number)
	local nextMap = table.clone(ai.nextNodeIndex)
	local choices = table.clone(ai.nextNodeChoices)
	local mainN = graph.mainCount
	for fork, succs in graph.successors do
		for choice = 2, #succs do
			local first = succs[choice]
			if graph.isBranch[idx] then
				if graph.branchIdx[idx] == graph.branchIdx[first] then
					nextMap[fork] = first
					choices[fork] = choice
				end
			elseif nextMap[fork] == first then
				local last = first
				while graph.isBranch[graph.successors[last][1]] do
					last = graph.successors[last][1]
				end
				local span = (graph.successors[last][1] - fork) % mainN
				local along = (idx - fork) % mainN
				if along > 0 and along < span then
					nextMap[fork] = succs[1]
					choices[fork] = 1
				end
			end
		end
	end
	ai.nextNodeIndex = nextMap
	ai.nextNodeChoices = choices
	ai.plannedShortcut = false
	for _, choice in choices do
		if choice > 1 then
			ai.plannedShortcut = true
		end
	end
end

local function computeLapDistanceAtNode(pos: Vec3, graph: RouteGraph, nodeIdx: number): (number, number)
	local mainN = graph.mainCount
	if mainN == 0 then
		return 0.0, 0.0
	end
	if nodeIdx > mainN then
		local eq = graph.mainEquiv[nodeIdx] or 1.0
		local baseIdx = math.clamp(math.floor(eq), 1, mainN)
		local nextIdx = wrapIdx(baseIdx + 1, mainN)
		local d0 = graph.cumDistances[baseIdx]
		local d1 = if nextIdx > baseIdx then graph.cumDistances[nextIdx] else graph.totalMainLength
		local frac = eq - baseIdx
		return d0 + (d1 - d0) * frac, graph.totalMainLength
	end
	local p0 = graph.nodes[nodeIdx]
	local p1 = graph.nodes[wrapIdx(nodeIdx + 1, mainN)]
	local sx = p1.x - p0.x
	local sz = p1.z - p0.z
	local segLenSq = sx * sx + sz * sz
	local along = 0.0
	if segLenSq > 1e-8 then
		local t = math.clamp(((pos.x - p0.x) * sx + (pos.z - p0.z) * sz) / segLenSq, 0.0, 1.0)
		along = t * math.sqrt(segLenSq)
	end
	return graph.cumDistances[nodeIdx] + along, graph.totalMainLength
end

-- Ported from AIBaseLapController::computePath (src/karts/controller/ai_base_lap_controller.cpp:L141-L192),
-- extended with difficulty-weighted shortcut preference and deterministic per-kart lateral lane offset.
function AIController.computePath(
	ai: AIState,
	kartState: KartSolver.KartState?,
	points: { DrivelinePoint },
	branches: { DrivelineBranch }?,
	difficulty: string?
)
	local graph = buildRouteGraph(points, branches)
	local normDiff =
		KartTuning.normalizeDifficulty(difficulty or (if kartState ~= nil then kartState.profile.difficulty else nil))
	local props = KartTuning.aiByDifficulty[normDiff] or KartTuning.aiByDifficulty.best
	local shortcutProb = props.shortcutProb or 0.5

	local nextIdx: { number } = table.create(graph.totalNodes)
	local choices: { [number]: number } = {}
	local tookShortcut = false
	for i = 1, graph.totalNodes do
		local succs = graph.successors[i]
		if #succs <= 1 then
			nextIdx[i] = succs[1] or i
		else
			local u = nextRand01(ai, kartState)
			local choiceIdx = if u < shortcutProb then 2 else 1
			nextIdx[i] = succs[choiceIdx]
			choices[i] = choiceIdx
			if choiceIdx > 1 then
				tookShortcut = true
			end
		end
	end
	ai.nextNodeIndex = nextIdx
	ai.nextNodeChoices = choices
	ai.plannedShortcut = tookShortcut

	local uLat = nextRand01(ai, kartState)
	ai.lateralOffsetM = (uLat * 2.0 - 1.0) * KartTuning.ai.maxMainLateralOffsetM
end

function AIController.createState(
	points: { DrivelinePoint },
	initialPos: Vec3,
	rngSeed: number?,
	branches: { DrivelineBranch }?,
	difficulty: string?
): AIState
	local graph = buildRouteGraph(points, branches)
	local startIdx = findRoadNode(initialPos, graph, getPathLinks(graph, nil), nil)
	local roundDist, totalLen = computeLapDistanceAtNode(initialPos, graph, startIdx)
	local passed = LapDistance.midRace(roundDist, totalLen)
	local lapDist = LapDistance.signed(roundDist, totalLen, passed)
	local n = math.max(1, graph.mainCount)
	local ai: AIState = {
		trackNodeIdx = startIdx,
		lap = 0,
		checkpoint = math.floor(((startIdx - 1) * 4) / n),
		lapDistance = lapDist,
		totalDistance = lapDist,
		passedMidpoint = passed,
		prevSteer = 0.0,
		lastLookaheadDistM = KartTuning.ai.lookaheadMinM,
		skidProbState = SKID_PROBAB_NOT_YET,
		timeSinceLastShot = 0.0,
		lastUsedPowerup = ItemTuning.POWERUP_NONE,
		rngState = coerceSeed(rngSeed),
		curveDir = 0,
		curveRadius = 1000.0,
		curveLastNode = startIdx,
		curveAngleRad = 0.0,
		lateralOffsetM = 0.0,
		plannedShortcut = false,
		usedShortcutThisLap = false,
		lastRoute = "MAIN",
		completedRoutes = {},
		nextNodeIndex = {},
		nextNodeChoices = {},
		crashTicks = {},
	}
	AIController.computePath(ai, nil, points, branches, difficulty)
	return ai
end

function AIController.captureNet(ai: AIState): NetAIState
	return {
		trackNodeIdx = ai.trackNodeIdx,
		lap = ai.lap,
		checkpoint = ai.checkpoint,
		lapDistance = ai.lapDistance,
		totalDistance = ai.totalDistance,
		passedMidpoint = ai.passedMidpoint,
		prevSteer = ai.prevSteer,
		rngState = ai.rngState,
		lateralOffsetM = ai.lateralOffsetM,
		plannedShortcut = ai.plannedShortcut,
		usedShortcutThisLap = ai.usedShortcutThisLap,
		lastRoute = ai.lastRoute,
		nextNodeIndex = table.clone(ai.nextNodeIndex),
		nextNodeChoices = table.clone(ai.nextNodeChoices),
		crashTicks = table.clone(ai.crashTicks),
	}
end

function AIController.applyNet(ai: AIState, snap: NetAIState)
	ai.trackNodeIdx = snap.trackNodeIdx
	ai.lap = snap.lap
	ai.checkpoint = snap.checkpoint
	ai.lapDistance = snap.lapDistance
	ai.totalDistance = snap.totalDistance
	ai.passedMidpoint = snap.passedMidpoint
	ai.prevSteer = snap.prevSteer
	ai.rngState = coerceSeed(snap.rngState)
	ai.lateralOffsetM = snap.lateralOffsetM
	ai.plannedShortcut = snap.plannedShortcut
	ai.usedShortcutThisLap = snap.usedShortcutThisLap
	ai.lastRoute = snap.lastRoute
	ai.nextNodeIndex = table.clone(snap.nextNodeIndex)
	ai.nextNodeChoices = table.clone(snap.nextNodeChoices)
	ai.crashTicks = table.clone(snap.crashTicks)
end

-- Ported from AIProperties::getSpeedCap (src/karts/controller/ai_properties.cpp:L128-L136).
function AIController.computeSpeedCap(difficulty: string?, distToPlayer: number, aiPos: number, numAi: number): number
	local normDiff = KartTuning.normalizeDifficulty(difficulty)
	local props = KartTuning.aiByDifficulty[normDiff] or KartTuning.aiByDifficulty.best
	local wfirst = 1.0
	if numAi >= 2 then
		wfirst = 1.0 - ((aiPos - 1) / (numAi - 1))
	end
	local firstCap = evalPiecewise(props.firstSpeedCap, distToPlayer)
	local lastCap = evalPiecewise(props.lastSpeedCap, distToPlayer)
	return wfirst * firstCap + (1.0 - wfirst) * lastCap
end

-- Update sector index, checkpoint, and wrap-around lap counter along the branching driveline
-- (src/karts/controller/ai_base_lap_controller.cpp:L124-L130, L200-L220).
function AIController.updateProgress(
	ai: AIState,
	pos: Vec3,
	points: { DrivelinePoint },
	branches: { DrivelineBranch }?,
	difficulty: string?,
	kartState: KartSolver.KartState?
)
	local graph = buildRouteGraph(points, branches)
	local n = graph.mainCount
	if n < 2 then
		return
	end
	if #ai.nextNodeIndex ~= graph.totalNodes then
		AIController.computePath(ai, kartState, points, branches, difficulty)
	end

	local prevIdx = ai.trackNodeIdx
	local links = getPathLinks(graph, ai.nextNodeIndex)
	local nextIdx, onRoad = findRoadNode(pos, graph, links, prevIdx)
	if not links.selected[nextIdx] then
		if onRoad then
			adoptRoute(ai, graph, nextIdx)
		else
			nextIdx = prevIdx -- off the chosen route and off road: keep the old node (L219-L222)
		end
	end
	ai.trackNodeIdx = nextIdx
	if nextIdx > n then
		ai.usedShortcutThisLap = true
	end

	local prevEquiv = graph.mainEquiv[prevIdx] or 1
	local nextEquiv = graph.mainEquiv[nextIdx] or 1
	local midLo = math.floor(n * 0.35)
	local midHi = math.floor(n * 0.75)
	if nextEquiv >= midLo and nextEquiv <= midHi then
		ai.passedMidpoint = true
	end
	if prevEquiv > math.floor(n * 0.75) and nextEquiv <= math.max(2, math.floor(n * 0.25)) and ai.passedMidpoint then
		local routeTag = if ai.usedShortcutThisLap then "SHORTCUT" else "MAIN"
		ai.lastRoute = routeTag
		table.insert(ai.completedRoutes, routeTag)
		ai.usedShortcutThisLap = false
		ai.lap += 1
		ai.passedMidpoint = false
		AIController.computePath(ai, kartState, points, branches, difficulty)
	end

	local lapDist, totalLen = computeLapDistanceAtNode(pos, graph, nextIdx)
	ai.lapDistance = LapDistance.signed(lapDist, totalLen, ai.passedMidpoint)
	ai.checkpoint = math.floor(((math.floor(nextEquiv) - 1) * 4) / n)
	ai.totalDistance = ai.lap * totalLen + ai.lapDistance
end

-- Stateless track progress lookup for any racer (player or remote) on the closed loop. The distance runs 0 to the
-- lap length; a caller that knows the kart is behind the start line passes it through LapDistance.signed.
function AIController.computeTrackProgress(pos: Vec3, points: { DrivelinePoint }): (number, number, number)
	local graph = buildRouteGraph(points, nil)
	local nodeIdx = findRoadNode(pos, graph, getPathLinks(graph, nil), nil)
	local lapDist, totalLen = computeLapDistanceAtNode(pos, graph, nodeIdx)
	return nodeIdx, lapDist, totalLen
end

local function lateralDistToSegment(px: number, pz: number, a: DrivelinePoint, b: DrivelinePoint): number
	local sx = b.x - a.x
	local sz = b.z - a.z
	local lenSq = sx * sx + sz * sz
	if lenSq < 1e-8 then
		return math.sqrt((px - a.x) ^ 2 + (pz - a.z) ^ 2)
	end
	local t = math.clamp(((px - a.x) * sx + (pz - a.z) * sz) / lenSq, 0.0, 1.0)
	local cx = a.x + sx * t
	local cz = a.z + sz * t
	return math.sqrt((px - cx) ^ 2 + (pz - cz) ^ 2)
end

local function offsetPointLaterally(
	px: number,
	pz: number,
	dirX: number,
	dirZ: number,
	offsetM: number
): (number, number)
	local len = math.sqrt(dirX * dirX + dirZ * dirZ)
	if len < 1e-6 or math.abs(offsetM) < 1e-4 then
		return px, pz
	end
	-- Right-hand normal to (dirX, dirZ) in XZ
	local rx = dirZ / len
	local rz = -dirX / len
	return px + rx * offsetM, pz + rz * offsetM
end

-- Ported from SkiddingAI::findNonCrashingPoint + collectItems (src/karts/controller/skidding_ai.cpp:L625-L710, L2695-L2774).
function AIController.selectLookaheadPoint(
	ai: AIState,
	kartState: KartSolver.KartState,
	points: { DrivelinePoint },
	branches: { DrivelineBranch }?,
	ctx: AIContext?
): Vec3
	local graph = buildRouteGraph(points, branches)
	local n = graph.mainCount
	if n == 0 then
		return { x = kartState.pos.x, y = kartState.pos.y, z = kartState.pos.z + 10.0 }
	end
	if #ai.nextNodeIndex ~= graph.totalNodes then
		AIController.computePath(ai, kartState, points, branches, kartState.profile.difficulty)
	end
	local nodes = graph.nodes
	local nextMap = ai.nextNodeIndex
	local function nextOf(idx: number): number
		return nextMap[idx] or wrapIdx(idx + 1, n)
	end

	local cfg = KartTuning.ai
	local currIdx = math.clamp(ai.trackNodeIdx, 1, graph.totalNodes)
	local lastNode = nextOf(currIdx)
	local pCurr = nodes[currIdx]
	local pNext = nodes[lastNode]
	local baseAngle = math.atan2(pNext.x - pCurr.x, pNext.z - pCurr.z)

	local maxLane = if graph.isBranch[currIdx] then cfg.maxBranchLateralOffsetM else cfg.maxMainLateralOffsetM
	local curveAtten = math.clamp(1.0 - math.abs(ai.curveAngleRad) / 1.2, 0.25, 1.0)
	local laneOffset = math.clamp(ai.lateralOffsetM, -maxLane, maxLane) * curveAtten

	-- Off-road recovery: steer directly toward next driveline center (skidding_ai.cpp:L413-L417)
	local sideDist = lateralDistToSegment(kartState.pos.x, kartState.pos.z, pCurr, pNext)
	if sideDist > DEFAULT_ROAD_HALF_WIDTH_M + 0.5 then
		ai.lastLookaheadDistM = math.sqrt((pNext.x - kartState.pos.x) ^ 2 + (pNext.z - kartState.pos.z) ^ 2)
		return { x = pNext.x, y = kartState.pos.y, z = pNext.z }
	end

	-- Seek nitro containers safely on-road (skidding_ai.cpp:L625-L710)
	local normDiff = KartTuning.normalizeDifficulty(
		if ctx ~= nil and ctx.difficulty ~= nil then ctx.difficulty else kartState.profile.difficulty
	)
	local aiProps = KartTuning.aiByDifficulty[normDiff] or KartTuning.aiByDifficulty.best
	if
		ctx ~= nil
		and ctx.itemWorld ~= nil
		and type(ctx.itemWorld.items) == "table"
		and aiProps.nitroUsage >= 1
		and kartState.nitro.energy < kartState.profile.nitro.max * 0.9
		and math.abs(ai.curveAngleRad) < 0.55
	then
		local invRot = Math3D.quatConjugate(kartState.rot)
		local bestItemPos: Vec3? = nil
		local bestScore = math.huge
		for _, entry in ipairs(ctx.itemWorld.items) do
			-- STK only collects items on upcoming quads, never behind along the track
			-- (skidding_ai.cpp:L625-L710).
			local aheadOnTrack = (entry.pos.x - kartState.pos.x) * (pNext.x - pCurr.x)
				+ (entry.pos.z - kartState.pos.z) * (pNext.z - pCurr.z)
			if
				aheadOnTrack > 0.0
				and (entry.itemType == "big-nitro" or entry.itemType == "small-nitro")
				and (entry.ticksTillReturn or 0) <= 0
				and (entry.deactiveTicks or 0) <= 0
			then
				local lc = Math3D.quatRotateVec(invRot, Math3D.sub(entry.pos, kartState.pos))
				if lc.z >= 3.0 and lc.z <= 28.0 and math.abs(lc.x) <= 4.5 and math.abs(lc.y) <= 2.5 then
					local roadDist = lateralDistToSegment(entry.pos.x, entry.pos.z, pCurr, pNext)
					if roadDist <= DEFAULT_ROAD_HALF_WIDTH_M - 0.8 then
						local score = lc.z - (if entry.itemType == "big-nitro" then 6.0 else 0.0)
						if score < bestScore then
							bestScore = score
							bestItemPos = entry.pos
						end
					end
				end
			end
		end
		if bestItemPos ~= nil then
			ai.lastLookaheadDistM =
				math.sqrt((bestItemPos.x - kartState.pos.x) ^ 2 + (bestItemPos.z - kartState.pos.z) ^ 2)
			return { x = bestItemPos.x, y = kartState.pos.y, z = bestItemPos.z }
		end
	end

	local kartLength = math.max(1.2, kartState.profile.length)
	local halfWidth = kartState.profile.width * 0.5
	local maxSafeHalfRoad = DEFAULT_ROAD_HALF_WIDTH_M - halfWidth
	local speedLookaheadMax =
		math.clamp(math.abs(kartState.speed) * cfg.lookaheadTimeSec, cfg.lookaheadMinM, cfg.lookaheadMaxM)
	ai.lastLookaheadDistM = speedLookaheadMax
	local maxIter = math.min(18, math.max(2, graph.totalNodes - 2))
	local walkNode = currIdx
	-- Project kart position onto current segment so lookahead is measured from the kart, not behind it at nodes[currIdx].
	local startNext = nextOf(currIdx)
	local pA0, pB0 = nodes[currIdx], nodes[startNext]
	local s0x, s0z = pB0.x - pA0.x, pB0.z - pA0.z
	local s0LenSq = s0x * s0x + s0z * s0z
	local accum = 0.0
	if s0LenSq > 1e-4 then
		local projT =
			math.clamp(((kartState.pos.x - pA0.x) * s0x + (kartState.pos.z - pA0.z) * s0z) / s0LenSq, 0.0, 1.0)
		accum = -projT * math.sqrt(s0LenSq)
	end

	for _ = 1, maxIter do
		local targetSector = nextOf(walkNode)
		local b = nodes[walkNode]
		local c = nodes[targetSector]
		local segLen = math.sqrt((c.x - b.x) ^ 2 + (c.z - b.z) ^ 2)
		local nextAngle = math.atan2(c.x - b.x, c.z - b.z)
		if math.abs(normalizeAngle(nextAngle - baseAngle)) > cfg.sharpCurveAngleRad then
			local ox, oz = offsetPointLaterally(c.x, c.z, c.x - b.x, c.z - b.z, laneOffset * 0.5)
			return { x = ox, y = kartState.pos.y, z = oz }
		end

		if accum + segLen >= speedLookaheadMax and segLen > 1e-6 then
			local frac = math.clamp((speedLookaheadMax - accum) / segLen, 0.0, 1.0)
			local px = b.x + (c.x - b.x) * frac
			local pz = b.z + (c.z - b.z) * frac
			local ox, oz = offsetPointLaterally(px, pz, c.x - b.x, c.z - b.z, laneOffset)
			return {
				x = ox,
				y = kartState.pos.y,
				z = oz,
			}
		end

		-- Chord road-width safety check (skidding_ai.cpp:L2752-L2768)
		local dx = c.x - kartState.pos.x
		local dz = c.z - kartState.pos.z
		local len = math.sqrt(dx * dx + dz * dz)
		local steps = math.clamp(math.floor(len / kartLength), 3, 40)
		if len > 1e-4 then
			local dirX = dx / len
			local dirZ = dz / len
			for stepIdx = 2, steps do
				local sx = kartState.pos.x + dirX * kartLength * stepIdx
				local sz = kartState.pos.z + dirZ * kartLength * stepIdx
				local minSegDist = math.huge
				local checkIdx = currIdx
				for _ = 1, maxIter do
					local nextCheck = nextOf(checkIdx)
					local d = lateralDistToSegment(sx, sz, nodes[checkIdx], nodes[nextCheck])
					if d < minSegDist then
						minSegDist = d
					end
					if nextCheck == targetSector then
						break
					end
					checkIdx = nextCheck
				end
				if minSegDist > maxSafeHalfRoad then
					-- Never fall back behind the next node: upstream's earliest candidate is
					-- m_next_node_index[m_track_node] (skidding_ai.cpp:L2704, L2761-L2767).
					local safe = if walkNode == currIdx then c else b
					local ox, oz = offsetPointLaterally(safe.x, safe.z, c.x - b.x, c.z - b.z, laneOffset * 0.5)
					return { x = ox, y = kartState.pos.y, z = oz }
				end
			end
		end

		accum += segLen
		baseAngle = nextAngle
		walkNode = targetSector
	end

	local fallback = nodes[walkNode]
	return { x = fallback.x, y = kartState.pos.y, z = fallback.z }
end

-- Unsigned angle between the driveline direction and the kart's velocity (not its heading); 0 when stationary.
-- Ported from SkiddingAI::determineTrackDirection (src/karts/controller/skidding_ai.cpp:L2786-L2796).
local function velocityAngleToTrack(vel: Vec3, p0: DrivelinePoint, p1: DrivelinePoint): number
	local y0, y1 = p0.y, p1.y
	local tx = p1.x - p0.x
	local ty = 0.0
	local vy = 0.0
	if y0 ~= nil and y1 ~= nil then
		ty = y1 - y0
		vy = vel.y
	end
	local tz = p1.z - p0.z
	local trackLen = math.sqrt(tx * tx + ty * ty + tz * tz)
	local velLen = math.sqrt(vel.x * vel.x + vy * vy + vel.z * vel.z)
	if trackLen < 1e-6 or velLen < 1e-4 then
		return 0.0
	end
	local cosAngle = (tx * vel.x + ty * vy + tz * vel.z) / (trackLen * velLen)
	return math.acos(math.clamp(cosAngle, -1.0, 1.0))
end

-- Ported from SkiddingAI::determineTrackDirection + handleCurve (skidding_ai.cpp:L2780-L2891).
local function updateTrackCurve(
	ai: AIState,
	kartState: KartSolver.KartState,
	points: { DrivelinePoint },
	branches: { DrivelineBranch }?
): number
	local graph = buildRouteGraph(points, branches)
	local n = graph.mainCount
	if n < 4 then
		ai.curveDir = 0
		ai.curveRadius = 1000.0
		ai.curveAngleRad = 0.0
		return 0.0
	end
	local nodes = graph.nodes
	local nextMap = ai.nextNodeIndex
	local function nextOf(idx: number): number
		return nextMap[idx] or wrapIdx(idx + 1, n)
	end

	local currIdx = math.clamp(ai.trackNodeIdx, 1, graph.totalNodes)
	local nextIdx = nextOf(currIdx)
	local p0 = nodes[currIdx]
	local p1 = nodes[nextIdx]
	local segAngle = math.atan2(p1.x - p0.x, p1.z - p0.z)

	local angleToTrack = velocityAngleToTrack(kartState.linVel, p0, p1)
	if angleToTrack > KartTuning.ai.notAlignedAngleRad then
		-- DIR_UNDEFINED: no curve handling and no skid (skidding_ai.cpp:L2806-L2810, L2926-L2928).
		ai.curveDir = 0
		ai.curveRadius = 1000.0
		ai.curveAngleRad = 0.0
		ai.curveLastNode = nextIdx
		return angleToTrack
	end

	-- Sum upcoming turn angles along the next ~18 segments to detect sustained left/right curve
	local totalTurn = 0.0
	local arcLen = 0.0
	local prevAng = segAngle
	local idx = nextIdx
	local firstSign = 0
	local lastCurveNode = nextIdx
	local straightGap = 0
	local pendingStraightLen = 0.0
	for _ = 1, math.min(18, math.max(2, graph.totalNodes - 2)) do
		local nIdx = nextOf(idx)
		local a = nodes[idx]
		local b = nodes[nIdx]
		local ang = math.atan2(b.x - a.x, b.z - a.z)
		local delta = normalizeAngle(ang - prevAng)
		local seg = math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
		if math.abs(delta) > 0.015 then
			local sign = if delta > 0 then 1 else -1
			if firstSign == 0 then
				firstSign = sign
			end
			if sign == firstSign then
				totalTurn += delta
				arcLen += pendingStraightLen + seg
				pendingStraightLen = 0.0
				lastCurveNode = nIdx
				straightGap = 0
			else
				break
			end
		elseif firstSign ~= 0 then
			straightGap += 1
			pendingStraightLen += seg
			if straightGap > 2 then
				break
			end
		end
		prevAng = ang
		idx = nIdx
	end

	if firstSign == 0 or math.abs(totalTurn) < 0.22 then
		ai.curveDir = 0
		ai.curveRadius = 1000.0
		ai.curveAngleRad = 0.0
		ai.curveLastNode = nextIdx
	else
		ai.curveDir = firstSign
		ai.curveAngleRad = math.abs(totalTurn)
		ai.curveRadius = math.max(4.0, arcLen / math.max(0.1, ai.curveAngleRad))
		ai.curveLastNode = lastCurveNode
	end
	return angleToTrack
end

-- Ported from SkiddingAI::canSkid (src/karts/controller/skidding_ai.cpp:L2899-L3014).
local function canSkid(
	ai: AIState,
	kartState: KartSolver.KartState,
	steerFraction: number,
	wasSkidding: boolean
): boolean
	if math.abs(steerFraction) > 1.5 then
		if wasSkidding then
			return math.abs(steerFraction) < 2.5
		end
		return false
	end
	if ai.curveDir == 0 then
		return false
	end
	local speed = math.abs(kartState.speed)
	if speed < KartTuning.skid.minSpeed then
		return false
	end
	-- Estimated duration of the curve with STK's 1.5x heuristic (skidding_ai.cpp:L2964)
	local duration = 1.5 * (ai.curveRadius * ai.curveAngleRad) / math.max(speed, 1.0)
	if wasSkidding and duration < 0.65 then
		return false
	end
	if (steerFraction > 0.0 and ai.curveDir < 0) or (steerFraction < 0.0 and ai.curveDir > 0) then
		return false
	end
	return duration > KartTuning.skid.timeTillBonus[1]
end

-- Ported from AIBaseController::steerToPoint (src/karts/controller/ai_base_controller.cpp:L86-L150).
function AIController.steerToPoint(
	kartState: KartSolver.KartState,
	aimPoint: Vec3,
	skiddingThreshold: number?,
	prevSteer: number?
): number
	local cfg = KartTuning.ai
	local thresh = skiddingThreshold or cfg.skiddingThreshold
	local maxSteer = KartSolver.getMaxSteerAngle(kartState.profile, math.abs(kartState.speed))
	local lc = Math3D.quatRotateVec(Math3D.quatConjugate(kartState.rot), Math3D.sub(aimPoint, kartState.pos))

	if math.abs(lc.x) > math.abs(lc.z) or lc.z <= 0.0 then
		local sign = if lc.x >= 0.0 then 1.0 else -1.0
		-- Port divergence: a target (almost) straight behind keeps the current turn direction instead of
		-- flipping on the sign of a near-zero lateral offset (docs/divergences.md).
		if lc.z <= 0.0 and math.abs(lc.x) < cfg.behindSteerDeadbandM then
			if prevSteer ~= nil and prevSteer ~= 0.0 then
				sign = math.sign(prevSteer)
			end
		end
		return sign * (maxSteer * thresh + 0.1)
	end
	if math.abs(lc.x) < 1e-6 then
		return 0.0
	end

	local radius = (lc.x * lc.x + lc.z * lc.z) / (2.0 * lc.x)
	local sinSteer = kartState.profile.wheelBase / radius
	if sinSteer <= -1.0 then
		return -maxSteer * thresh - 0.1
	elseif sinSteer >= 1.0 then
		return maxSteer * thresh + 0.1
	end
	return math.asin(sinSteer) * cfg.oversteerFactor
end

-- Ported from SkiddingAI::handleItems (src/karts/controller/skidding_ai.cpp:L1081-L1284, L1600-L1671).
local function decideItemFire(
	ai: AIState,
	kartState: KartSolver.KartState,
	dt: number,
	itemSkill: number,
	ctx: AIContext
): (boolean, boolean)
	local ptype = kartState.heldPowerup
	if ptype == ItemTuning.POWERUP_NONE or kartState.itemEffect.effectType == 1 then
		return false, false
	end

	ai.timeSinceLastShot += dt
	if ptype ~= ai.lastUsedPowerup then
		ai.timeSinceLastShot = 50.0
	end

	if itemSkill <= 0 then
		return false, false
	elseif itemSkill == 1 then
		local waitSec = 5.0 + nextRand01(ai, kartState) * 5.0
		if ai.timeSinceLastShot > waitSec then
			ai.timeSinceLastShot = 0.0
			ai.lastUsedPowerup = ptype
			return true, false
		end
		return false, false
	end

	local shieldTicks = kartState.attachmentTicksLeft
	local hasShield = kartState.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD and shieldTicks > 240
	local aheadDist = ctx.nearestAheadDist or 999.0
	local behindDist = ctx.nearestBehindDist or 999.0
	local aheadAng = ctx.aheadAngleAbs or 3.14
	local behindAng = ctx.behindAngleAbs or 3.14
	local fire = false
	local lookBack = false

	if ptype == ItemTuning.POWERUP_BUBBLEGUM then
		if itemSkill == 2 or ctx.incomingThreat or behindDist < 12.0 then
			fire = ai.timeSinceLastShot > 1.5
		end
	elseif ptype == ItemTuning.POWERUP_CAKE then
		if not hasShield and ((aheadDist < 45.0 and aheadAng < 0.35) or (behindDist < 20.0 and behindAng < 0.35)) then
			fire = ai.timeSinceLastShot > 2.5
			lookBack = behindDist < aheadDist and behindAng < 0.35
		end
	elseif ptype == ItemTuning.POWERUP_BOWLING then
		local delay = if itemSkill == 2 then 5.0 else 3.0
		if not hasShield and ai.timeSinceLastShot >= delay then
			local straightAhead = aheadAng < 0.2 and aheadDist < 10.0 and not (ctx.aheadInvuln == true)
			local straightBehind = behindAng < 0.2 and behindDist < 30.0 and not (ctx.behindInvuln == true)
			if itemSkill >= 4 and ctx.aheadHasShield then
				straightAhead = false
			end
			if straightAhead or straightBehind then
				fire = true
				lookBack = straightBehind and (not straightAhead or behindDist < aheadDist)
			end
		end
	elseif ptype == ItemTuning.POWERUP_PLUNGER then
		if not hasShield and ai.timeSinceLastShot >= 5.0 then
			local fb = (behindDist < aheadDist and behindDist < 30.0) or aheadDist > 120.0
			local dist = if fb then behindDist else aheadDist
			if dist < 30.0 or ai.timeSinceLastShot > 10.0 then
				fire = true
				lookBack = fb
			end
		end
	elseif ptype == ItemTuning.POWERUP_ZIPPER then
		-- an FTL follower close behind the leader would only zip past it (and be eliminated)
		local nearLeader = ctx.ftlLeader ~= true
			and ctx.ftlDistanceLeader ~= nil
			and FtlPace.isNearLeader(ctx.ftlDistanceLeader)
		fire = not nearLeader and kartState.isOnGround and math.abs(ai.prevSteer) < 0.4 and ai.timeSinceLastShot > 1.0
	elseif ptype == ItemTuning.POWERUP_SWITCH then
		fire = ai.timeSinceLastShot > 3.0
	elseif ptype == ItemTuning.POWERUP_PARACHUTE then
		fire = ai.timeSinceLastShot > 3.5
	elseif ptype == ItemTuning.POWERUP_SWATTER then
		if not hasShield and (itemSkill == 2 or aheadDist < 8.0 or behindDist < 8.0) then
			fire = ai.timeSinceLastShot > 1.5
		end
	elseif ptype == ItemTuning.POWERUP_RUBBERBALL then
		if not hasShield and aheadDist < 180.0 then
			fire = ai.timeSinceLastShot > 2.0
		end
	end

	if fire then
		ai.timeSinceLastShot = 0.0
		ai.lastUsedPowerup = ptype
	end
	return fire, lookBack
end

local function applyHazardAvoidance(
	kartState: KartSolver.KartState,
	aimPoint: Vec3,
	hazards: { { pos: Vec3, radius: number, kind: string } }?
): Vec3
	if hazards == nil or #hazards == 0 then
		return aimPoint
	end
	local dx = aimPoint.x - kartState.pos.x
	local dz = aimPoint.z - kartState.pos.z
	local segLen = math.sqrt(dx * dx + dz * dz)
	if segLen < 0.5 then
		return aimPoint
	end
	local fwdX, fwdZ = dx / segLen, dz / segLen
	-- Right vector in STK XZ plane (forward = +Z, right = -X or +X perpendicular).
	local rightX, rightZ = fwdZ, -fwdX
	local bestDist = 22.0
	local bestSide = 0.0
	local bestClearance = 0.0
	for _, h in hazards do
		if math.abs(h.pos.y - kartState.pos.y) <= 4.0 then
			local hx = h.pos.x - kartState.pos.x
			local hz = h.pos.z - kartState.pos.z
			local along = hx * fwdX + hz * fwdZ
			if along > 0.5 and along < bestDist then
				local lateral = hx * rightX + hz * rightZ
				local clearance = h.radius + 1.5
				if math.abs(lateral) < clearance then
					bestDist = along
					-- Dodge away from the hazard's lateral side (if dead-center, dodge right).
					bestSide = if lateral >= 0.0 then -1.0 else 1.0
					bestClearance = math.min(clearance + 0.5, KartTuning.ai.maxMainLateralOffsetM)
				end
			end
		end
	end
	if bestSide == 0.0 then
		return aimPoint
	end
	return {
		x = aimPoint.x + rightX * bestSide * bestClearance,
		y = aimPoint.y,
		z = aimPoint.z + rightZ * bestSide * bestClearance,
	}
end

local function isBranchBlockedByWorld(
	world: TrackObjectWorld.World,
	graph: RouteGraph,
	forkNode: number,
	firstSucc: number,
	tNow: number,
	tArrival: number
): boolean
	local prevIdx = forkNode
	local currIdx = firstSucc
	local walked = 0.0
	for _ = 1, 10 do
		local a = graph.nodes[prevIdx]
		local b = graph.nodes[currIdx]
		if a == nil or b == nil then
			break
		end
		local pA: Vec3 = { x = a.x, y = a.y or 0, z = a.z }
		local pB: Vec3 = { x = b.x, y = b.y or 0, z = b.z }
		local segLen = math.sqrt((pB.x - pA.x) ^ 2 + (pB.z - pA.z) ^ 2)
		if
			TrackObjectWorld.isSegmentBlockedByMover(world, pA, pB, 0.85, 1.0, tNow)
			or TrackObjectWorld.isSegmentBlockedByMover(world, pA, pB, 0.85, 1.0, tArrival)
			or TrackObjectWorld.isBridgeDeckDropped(world, pB, tNow, 2.0)
			or TrackObjectWorld.isBridgeDeckDropped(world, pB, tArrival, 2.0)
		then
			return true
		end
		walked += segLen
		if walked >= 28.0 then
			break
		end
		local succs = graph.successors[currIdx]
		if succs == nil or #succs == 0 then
			break
		end
		prevIdx = currIdx
		currIdx = succs[1]
	end
	return false
end

-- Dynamically re-evaluates upcoming forks (e.g. xuniav Door / Elevator) against animated mover state.
-- If the chosen branch is blocked and an alternate is open, switch atomically to the open branch.
-- If all branches are open, preserve the bot's RNG choice so bots naturally split across paths.
local function refreshDynamicBranchChoice(
	ai: AIState,
	kartState: KartSolver.KartState,
	points: { DrivelinePoint },
	branches: { DrivelineBranch }?,
	world: TrackObjectWorld.World?
)
	if world == nil or branches == nil or #branches == 0 then
		return
	end
	local graph = buildRouteGraph(points, branches)
	local curr = ai.trackNodeIdx
	local distToFork = 0.0
	local tNow = ThreeDAnimation.ticksToTime(world.moverTick)
	for _ = 1, 6 do
		local succs = graph.successors[curr]
		if succs == nil or #succs == 0 then
			break
		end
		if #succs > 1 then
			local chosenIdx = ai.nextNodeChoices[curr] or 1
			local chosenSucc = ai.nextNodeIndex[curr] or succs[chosenIdx] or succs[1]
			local tArrival = tNow + distToFork / math.max(math.abs(kartState.speed), 10.0)
			if isBranchBlockedByWorld(world, graph, curr, chosenSucc, tNow, tArrival) then
				for altIdx, altSucc in succs do
					if
						altSucc ~= chosenSucc
						and not isBranchBlockedByWorld(world, graph, curr, altSucc, tNow, tArrival)
					then
						local newNext = table.clone(ai.nextNodeIndex)
						local newChoices = table.clone(ai.nextNodeChoices)
						newNext[curr] = altSucc
						newChoices[curr] = altIdx
						ai.nextNodeIndex = newNext
						ai.nextNodeChoices = newChoices
						return
					end
				end
			end
			return
		end
		local nxt = succs[1]
		local a, b = graph.nodes[curr], graph.nodes[nxt]
		if a ~= nil and b ~= nil then
			distToFork += math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
			if distToFork > 38.0 then
				break
			end
		end
		curr = nxt
	end
end

-- Ported from SkiddingAI::handleSteering + handleAccelerationAndBraking + setSteering
-- (skidding_ai.cpp:L330-L500, L1989-L2068, L3029-L3120).
function AIController.computeInput(
	ai: AIState,
	kartState: KartSolver.KartState,
	points: { DrivelinePoint },
	dt: number,
	targetSpeedMps: number?,
	context: AIContext?,
	branches: { DrivelineBranch }?
): KartSolver.KartInput
	local ctx: AIContext = context or {}
	-- Do nothing while a kart animation is shown (skidding_ai.cpp:L243-L245): steer, throttle and brake keep their
	-- last value, so a kart in a cannon keeps shifting along the line with its stale steering
	-- (cannon_animation.cpp:L327-L329). Nitro, look-back and fire are cleared (L238-L241); progress is not updated.
	if ItemEffectState.isDriverInputSuppressed(kartState.itemEffect) and ai.heldInput ~= nil then
		local held = ai.heldInput :: KartSolver.KartInput
		return {
			accel = held.accel,
			brake = held.brake,
			steer = held.steer,
			drift = held.drift,
			skidControl = held.skidControl,
			nitro = false,
			fire = false,
			lookBack = false,
		}
	end
	local normDiff = KartTuning.normalizeDifficulty(ctx.difficulty or kartState.profile.difficulty)
	local props = KartTuning.aiByDifficulty[normDiff] or KartTuning.aiByDifficulty.best

	if ctx.applySpeedCap ~= false and targetSpeedMps == nil then
		-- FTL leader: distance to player = own - 999999.9 (skidding_ai.cpp:L1945-L1948, L1985), so it reads as far
		-- behind and uncapped; boosted-AI position 1 (L335-L337).
		local capDist = if ctx.ftlLeader == true
			then -RaceModeTuning.FTL_LEADER_TARGET_DISTANCE
			else (ctx.distToPlayer or 0.0)
		local capPos = if ctx.ftlLeader == true then 1 else (ctx.aiPos or 1)
		local speedCap = AIController.computeSpeedCap(normDiff, capDist, capPos, ctx.numAi or 1)
		MaxSpeed.setSlowdown(kartState.maxSpeedState, "AI", speedCap, 0, -1)
	end

	AIController.updateProgress(ai, kartState.pos, points, branches, normDiff, kartState)
	refreshDynamicBranchChoice(ai, kartState, points, branches, ctx.trackObjectWorld)
	local angleToTrack = updateTrackCurve(ai, kartState, points, branches)
	local aimPoint = AIController.selectLookaheadPoint(ai, kartState, points, branches, ctx)
	aimPoint = applyHazardAvoidance(kartState, aimPoint, ctx.hazards)
	local rawAngle = AIController.steerToPoint(kartState, aimPoint, props.skiddingThreshold, ai.prevSteer)

	local maxSteer = math.max(1e-4, KartSolver.getMaxSteerAngle(kartState.profile, math.abs(kartState.speed)))
	local steerFraction = rawAngle / maxSteer

	-- Skid probability FSM (skidding_ai.cpp:L3036-L3064)
	local wasSkidding = kartState.latchedSkidControl ~= "NONE"
	local skidCtrl: KartSolver.SkidControl = "NONE"
	if not canSkid(ai, kartState, steerFraction, wasSkidding) then
		ai.skidProbState = SKID_PROBAB_NOT_YET
		skidCtrl = "NONE"
	else
		local dirCtrl: KartSolver.SkidControl = if steerFraction > 0.0 then "RIGHT" else "LEFT"
		if ai.skidProbState == SKID_PROBAB_NOT_YET then
			local prob = evalPiecewise(props.rbSkidProb, ctx.distToPlayer or 0.0)
			if nextRand01(ai, kartState) < prob then
				ai.skidProbState = SKID_PROBAB_SKID
			else
				ai.skidProbState = SKID_PROBAB_NO_SKID
			end
		end
		skidCtrl = if ai.skidProbState == SKID_PROBAB_SKID then dirCtrl else "NONE"
	end

	steerFraction = math.clamp(steerFraction, -1.0, 1.0)
	if kartState.itemEffect.plungerFaceTicks > 0 then
		local cap = math.clamp(0.35 + props.itemSkill * 0.10, 0.35, 0.90)
		steerFraction = math.clamp(steerFraction, -cap, cap)
	end

	-- Cancel skid if steering opposes active skid direction (skidding_ai.cpp:L3101-L3112)
	local ss = kartState.skid.state
	local skidCancel = KartTuning.ai.skidCancelSteer
	if
		(ss == "SKID_ACCUMULATE_LEFT" and steerFraction > skidCancel)
		or (ss == "SKID_ACCUMULATE_RIGHT" and steerFraction < -skidCancel)
	then
		skidCtrl = "NONE"
	end
	if skidCtrl ~= "NONE" and (ss == "SKID_ACCUMULATE_LEFT" or ss == "SKID_ACCUMULATE_RIGHT") then
		steerFraction = Skidding.getSteeringWhenSkidding(kartState.skid, steerFraction)
		-- Steering the skid cannot reach the wanted direction: stop skidding (skidding_ai.cpp:L3120-L3129)
		if math.abs(steerFraction) > KartTuning.ai.skidOversteerCancel then
			skidCtrl = "NONE"
		end
		steerFraction = math.clamp(steerFraction, -1.0, 1.0)
	end

	local maxChange = dt / math.max(0.01, props.timeFullSteer)
	local nextSteer: number
	if ai.prevSteer < steerFraction then
		nextSteer = math.min(steerFraction, ai.prevSteer + maxChange)
	else
		nextSteer = math.max(steerFraction, ai.prevSteer - maxChange)
	end
	ai.prevSteer = nextSteer

	-- Acceleration & Braking (skidding_ai.cpp:L1989-L2068)
	local accel = KartTuning.ai.acceleration
	local brake = false
	-- Brake to re-align only while driving forwards faster than MIN_SPEED: the speed is signed, because brake
	-- at or below zero speed is reverse thrust (skidding_ai.cpp:L2009-L2015, L2092-L2095).
	local drivingForward = kartState.speed > KartTuning.ai.brakeMinSpeedMps
	local notAligned = angleToTrack > KartTuning.ai.notAlignedAngleRad
	-- Wall-scrape unwedge: avoid grinding along outer stone walls in the 2..5 m/s deadzone.
	local wallScraping = kartState.wallCrashed
		and kartState.speed >= 0.5
		and kartState.speed < 6.0
		and angleToTrack > 0.35
	-- Too fast for the curve while at full lock (skidding_ai.cpp:L2005-L2006, L2105-L2121)
	local tooFastForCurve = ai.curveDir ~= 0
		and math.abs(nextSteer) > KartTuning.ai.curveBrakeSteerThreshold
		and kartState.speed
			> KartSolver.getSpeedForTurnRadius(kartState.profile, ai.curveRadius) * KartTuning.ai.maxTurnSpeedFactor
	-- FTL: hold back behind the leader, unless this kart started in front (skidding_ai.cpp:L2069-L2090)
	local pace: FtlPace.Pace = "race"
	if ctx.ftlDistanceLeader ~= nil and ctx.ftlLeader ~= true and (ctx.ftlInitialPosition or 1) > 1 then
		pace = FtlPace.pace(ctx.ftlDistanceLeader, kartState.speed, ctx.ftlLeaderSpeed or 0)
		-- holding behind a stopped leader is not being stuck (see stepStuckWatchdog)
		if ctx.ftlDistanceLeader < RaceModeTuning.FTL_FOLLOW.noBoostGapMeters and pace ~= "race" then
			kartState.aiStuckTicks = 0
		end
	end
	if pace == "brake" or wallScraping or (drivingForward and (notAligned or tooFastForCurve)) then
		brake = true
		accel = 0.0
	elseif pace == "coast" or (targetSpeedMps ~= nil and kartState.speed > targetSpeedMps) then
		accel = 0.0
	end
	if not brake and kartState.itemEffect.plungerFaceTicks > 0 then
		local thresh = math.clamp(0.3 + props.itemSkill * 0.15, 0.3, 1.0)
		if kartState.speed > kartState.maxSpeedState.currentMaxSpeed * thresh then
			accel = 0.0
		end
	end

	-- Nitro usage (skidding_ai.cpp:L2193-L2364)
	local nitro = false
	local hasSlowdownAttachment = kartState.attachmentType == ItemTuning.ATTACHMENT_PARACHUTE
		or kartState.attachmentType == ItemTuning.ATTACHMENT_ANVIL
	if
		not brake
		and pace == "race"
		and not (ctx.ftlLeader ~= true and ctx.ftlDistanceLeader ~= nil and FtlPace.isNearLeader(ctx.ftlDistanceLeader))
		and kartState.isOnGround
		and not kartState.race.raceFinished
		and not hasSlowdownAttachment
		and kartState.nitro.energy > 0.0
	then
		local nSkill = props.nitroUsage
		if nSkill >= 1 then
			local reserve = if nSkill == 2 then 4.0 elseif nSkill >= 3 then 8.0 else 0.0
			local numAi = ctx.numAi or 1
			local aiPos = ctx.aiPos or 1
			if nSkill >= 2 and numAi > 1 and aiPos >= numAi then
				reserve = math.min(reserve, 2.0)
			end
			-- No point building a big nitro reserve in FTL (skidding_ai.cpp:L2232-L2236)
			if ctx.ftlMode == true then
				reserve = math.min(RaceModeTuning.FTL_NITRO_RESERVE_CAP, reserve)
			end
			-- Near-finish reserve drain (skidding_ai.cpp:L2296-L2318)
			if nSkill >= 2 and reserve > 0.0 then
				local graph = buildRouteGraph(points, branches)
				local lapsRem = math.max(1, ctx.lapsRemaining or 1)
				local remDist = math.max(0.0, graph.totalMainLength * lapsRem - ai.lapDistance)
				local estFinishSec = remDist / math.max(12.0, kartState.profile.maxSpeed * 0.85)
				local nitroActiveSec = kartState.profile.nitro.duration
				local nitroFadeSec = kartState.profile.nitro.fadeOutTime
				local nitroCons = math.max(0.1, kartState.profile.nitro.consumptionPerTick * 120.0)
				local maxTimeEffect = ((nitroActiveSec + nitroFadeSec) / nitroCons) * kartState.nitro.energy * 2.0
				if 2.5 * maxTimeEffect >= estFinishSec then
					local scaled = estFinishSec / (2.5 * maxTimeEffect / math.max(0.1, kartState.nitro.energy)) - 0.5
					reserve = math.max(0.0, math.min(reserve, scaled))
				end
			end
			if kartState.attachmentType == ItemTuning.ATTACHMENT_BOMB and nSkill >= 2 then
				reserve = 0.0
			end
			local canBurst = (nSkill == 1)
				or (kartState.speed > 0.90 * kartState.maxSpeedState.currentMaxSpeed)
				or (kartState.speed > 2.0 and kartState.speed < 5.0)
			if
				(kartState.nitro.energy > reserve or kartState.nitro.energy >= 4.0)
				and canBurst
				and math.abs(nextSteer) < 0.65
			then
				nitro = true
			end
		end
	end

	local fire, lookBack = decideItemFire(ai, kartState, dt, props.itemSkill, ctx)

	local result: KartSolver.KartInput = {
		accel = accel,
		brake = brake,
		steer = nextSteer,
		drift = skidCtrl ~= "NONE",
		skidControl = skidCtrl,
		nitro = nitro,
		fire = fire,
		lookBack = lookBack,
	}
	ai.heldInput = result
	return result
end

function AIController.getCurrentBranchAndNode(
	ai: AIState,
	points: { DrivelinePoint },
	branches: { DrivelineBranch }?
): (number, number)
	local g = buildRouteGraph(points, branches)
	local nodeIdx = ai.trackNodeIdx
	local bIdx = g.branchIdx[nodeIdx] or 0
	local qIdx = g.branchQuadIdx[nodeIdx] or math.clamp(nodeIdx, 1, math.max(1, g.mainCount))
	return bIdx, qIdx
end

-- Ported from AIBaseController::crashed (src/karts/controller/ai_base_controller.cpp:L234-L285).
function AIController.recordWallCrash(ai: { crashTicks: { number } }, raceTick: number): boolean
	local cfg = KartTuning.ai
	local ticks = ai.crashTicks
	if #ticks == 0 then
		table.insert(ticks, raceTick)
		return false
	end
	if raceTick - ticks[#ticks] < FixedStep.timeToTicks(cfg.crashDebounceSec) then
		return false
	end
	local window = FixedStep.timeToTicks(cfg.crashRescueWindowSec)
	local maxAge = FixedStep.timeToTicks(cfg.crashPurgeExtraSec) + window
	while #ticks > 0 and raceTick - ticks[1] > maxAge do
		table.remove(ticks, 1)
	end
	table.insert(ticks, raceTick)
	return raceTick - ticks[1] > window and #ticks >= cfg.crashRescueCount
end

-- True when the AI kart must be rescued: slower than 2 m/s (signed, so reversing counts) for over 2 s
-- (SkiddingAI::handleRescue, skidding_ai.cpp:L2167-L2187), or repeatedly hitting the terrain.
-- Call once per tick; `kartState.wallCrashed` is the output of the kart's previous step.
function AIController.stepStuckWatchdog(
	ai: AIState,
	kartState: KartSolver.KartState,
	isDrivingPhase: boolean,
	animSuppressed: boolean,
	raceTick: number
): boolean
	if
		not isDrivingPhase
		or kartState.race.raceFinished
		or animSuppressed
		or kartState.itemEffect.effectType == 2
		or KartSolver.isRescuing(kartState)
	then
		kartState.aiStuckTicks = 0
		return false
	end

	local cfg = KartTuning.ai
	if kartState.speed < cfg.rescueStuckSpeedMps then
		kartState.aiStuckTicks += 1
	else
		kartState.aiStuckTicks = 0
	end
	local stuck = kartState.aiStuckTicks > FixedStep.timeToTicks(cfg.rescueStuckTimeSec)
	if kartState.wallCrashed and AIController.recordWallCrash(ai, raceTick) then
		stuck = true
	end

	if stuck then
		kartState.aiStuckTicks = 0
		table.clear(ai.crashTicks)
	end
	return stuck
end

-- Post-finish coasting: follow driveline lookahead steering at zero throttle/brake (no freeze/despawn).
function AIController.computeCoastInput(
	ai: AIState,
	kartState: KartSolver.KartState,
	points: { DrivelinePoint },
	dt: number,
	branches: { DrivelineBranch }?
): KartSolver.KartInput
	local steered = AIController.computeInput(ai, kartState, points, dt, 0.0, { applySpeedCap = false }, branches)
	return {
		accel = 0.0,
		brake = false,
		steer = steered.steer,
		drift = false,
		skidControl = "NONE",
		nitro = false,
		fire = false,
		lookBack = false,
	}
end

return table.freeze(AIController)
