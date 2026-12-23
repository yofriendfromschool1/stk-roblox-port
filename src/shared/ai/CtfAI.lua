--!strict
-- src/shared/ai/CtfAI.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Capture the Flag objectives for the arena AI. NOT a port: STK 1.5 (rev 18627) puts its CTF bots on the flag-blind
-- battle / default arena AI (world.cpp:L501-L620 createKart / loadAIController; no AI file reads a CTF flag).
-- OpenKart gives them roles on purpose (docs/divergences.md); driving and item use stay ArenaAI's
-- (src/karts/controller/arena_ai.cpp).
--
-- A team is planned as a whole: CtfAI.plan hands every bot of one team a role, and CtfAI.findTarget turns a role
-- into the point ArenaAI drives to. Pure: ArenaSession passes the karts and flags in.

local ArenaAI = require("./ArenaAI")
local ArenaGraph = require("../track/ArenaGraph")
local ItemTuning = require("../ItemTuning")
local KartSolver = require("../sim/KartSolver")
local KartTuning = require("../KartTuning")
local Math3D = require("../sim/Math3D")
local SurfaceMaterials = require("../track/SurfaceMaterials")

type Vec3 = Math3D.Vec3

export type Role = "carrier" | "return" | "chase" | "attack" | "defend" | "escort"

export type Kart = {
	id: string,
	pos: Vec3,
	node: number?,
	team: number,
	isBot: boolean,
	speed: number,
}

-- How a bot gets from the navmesh to a flag. STK's navmeshes need not reach the flags (its bots never drive to one),
-- so the last stretch can be off the mesh: `path` leads from node `node` to the flag over real floor (empty when the
-- flag is on the mesh). `reachable` is false when there is no such way, and the bots leave that flag alone.
-- `jump`: the path is a straight run-up over a ramp and a gap.
-- `exit`: the path drops off a ledge, so it cannot be driven backwards; leaving goes by this other way (same order:
-- mesh end first).
export type Approach = {
	node: number?,
	path: { Vec3 },
	length: number,
	reachable: boolean,
	jump: boolean?,
	exit: { node: number, path: { Vec3 } }?,
}

export type Flag = {
	pos: Vec3,
	approach: Approach,
	baseApproach: Approach,
	node: number?,
	base: Vec3,
	baseNode: number?,
	status: string, -- "base" | "dropped" | "held"
	holder: string?,
}

export type Board = {
	karts: { Kart },
	own: Flag, -- this team's flag
	enemy: Flag,
	ring: { number }, -- CtfAI.baseRing around this team's base
	tick: number,
}

-- How sharply each difficulty plays (Novice, Intermediate, Expert, SuperTux). Metres are path distances.
export type Skill = {
	reactionSeconds: number, -- how often the team re-plans (a flag changing hands re-plans at once)
	chasers: number, -- share of the team that goes after our flag's carrier (at least one bot)
	defenders: boolean, -- keep bots back at the base
	returnRange: number, -- go back for our dropped flag only from within this
	threatRange: number, -- a defender engages enemies this close to our base
	itemDetour: number, -- extra path an attacker accepts for a power-up
	cutOff: boolean, -- chase to a point on the carrier's way home instead of at the carrier
}

local CtfAI = {}

CtfAI.SKILL = table.freeze({
	easy = table.freeze({
		reactionSeconds = 3.0,
		chasers = 0.34,
		defenders = false,
		returnRange = 60.0,
		threatRange = 20.0,
		itemDetour = 40.0,
		cutOff = false,
	}),
	medium = table.freeze({
		reactionSeconds = 1.5,
		chasers = 0.5,
		defenders = true,
		returnRange = 150.0,
		threatRange = 30.0,
		itemDetour = 30.0,
		cutOff = false,
	}),
	hard = table.freeze({
		reactionSeconds = 0.75,
		chasers = 0.67,
		defenders = true,
		returnRange = math.huge,
		threatRange = 40.0,
		itemDetour = 20.0,
		cutOff = true,
	}),
	best = table.freeze({
		reactionSeconds = 0.25,
		chasers = 0.67,
		defenders = true,
		returnRange = math.huge,
		threatRange = 50.0,
		itemDetour = 20.0,
		cutOff = true,
	}),
}) :: { [string]: Skill }

-- A carrier waiting for its own flag stays within this of the base.
local HOLD_RADIUS_M = 25.0
-- ... and no closer than this, so that waiting is driving a beat rather than stopping on the flag.
local BEAT_RADIUS_M = 8.0
-- A defender with nothing to do moves to the next point of its beat this often.
local BEAT_TICKS = 3 * 120
-- An escort hangs back this far from its carrier.
local ESCORT_RADIUS_M = 10.0
-- CtfAI.approach: how far off the mesh a flag may be, the flood's cell, the most it may climb or drop from one cell
-- to the next (about 30 degrees), and its size limit.
local MAX_APPROACH_M = 100.0
local APPROACH_CELL_M = 1.5
local APPROACH_CLIMB_M = 1.2
local APPROACH_MAX_CELLS = 8000
-- CtfAI.openGraph: a link is a wall link when steep faces stop the line between the two quads both low and high.
-- The kart collides as a box, so a fence of rails stops it (tall-8: two rails, open between, read from a floor that
-- may be 0.3 m under them), while a kerb is only hit low.
local LINK_PROBE_BANDS_M = { { 0.3, 0.45, 0.65 }, { 0.8, 1.0, 1.2 } }
local LINK_LEVEL_M = 1.5
local WAY_OUT_REACH_M = 12.0 -- a carrier overshoots the flag it just took by this much
local BUMPER_M = 0.45 -- a level ray this far over the floor meets what a kart's body meets first
local DROP_MAX_M = 6.0 -- a ledge a kart takes downwards without harm
local LANDING_CLEAR_M = 2.0 -- a drop lands this far from a reset floor or the void (metal-chaos, beside its platforms)
local WALL_CLEAR_M = 1.2 -- aim points keep this far from walls: a kart is 1 m wide and cuts corners
local STRANDED_M = 4.0 -- a kart this far from every quad looks for a way back from where it is
local STRANDED_REPLAN_M = 8.0 -- ... and keeps to it until it is this far from where it looked
local SUNKEN_REACH_M = 40.0 -- how far from its way out a kart on a sunken platform still takes it
local LEG_BACK, LEG_AHEAD = 2, 6 -- path points searched either side of the last one reached
local MOUTH_LEVEL_M = 1.5 -- kart centre to floor point: further apart and they are on different floors
local FLOAT_MAX_M = 6.0
local FLOAT_REST_M = 0.45
local FLOAT_SAMPLE_INSET = 0.3
local LINK_RAIL_MAX_M = 0.9
local LINK_FLOOR_SAMPLES = { { x = 0.4, z = 0 }, { x = -0.4, z = 0 }, { x = 0, z = 0.4 }, { x = 0, z = -0.4 } }
local LINK_PROBE_OVERSHOOT_M = 0.3
-- A link with a wall this close beside its line has no room for a kart (tall-8: 0.6 m off the end of a rail fence,
-- which caught the corner and pinned the bot): paths take it only when the way round is this many times longer.
local LINK_SIDE_M = 0.7
local LINK_NARROW_COST = 4.0
local SWING_MIN_TURN_COS = -0.2 -- a corner of more than about 100 degrees
local SWING_SIZES_M = { 4.0, 3.0, 2.0 }
local RIM_CLEARANCE_M = 1.2
local RIM_STEP_M = 0.5
local APPROACH_HALF_WIDTH_M = 1.5
local APPROACH_STEP_M = 0.4
local APPROACH_STEPS = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }
-- A kart this close to the path (beyond its length) has started the last leg; it aims this many cells ahead on it.
local FINAL_LEG_SLACK_M = 4.0
local FINAL_LEG_LOOKAHEAD = 4
-- A jump approach: headings tried round the flag, how far each is followed, the widest gap, how much higher than the
-- landing edge the take-off lip must and may be, the run-up kept before the line meets the mesh, and how far ahead on
-- the line a jumping bot aims (in path cells), which holds it to the middle of the ramp.
local JUMP_HEADINGS = 64
local JUMP_SEARCH_M = 90.0
local JUMP_GAP_MIN_M = 6.0
local JUMP_GAP_MAX_M = 30.0
local JUMP_MIN_LIP_M = 0.5
local JUMP_MAX_LIP_M = 8.0
local JUMP_RUNUP_M = 15.0
local JUMP_LOOKAHEAD = 8
-- Lines tried with the kart physics, how long each trial drives, and how near the flag counts.
local JUMP_TRIALS = 4
local JUMP_TRIAL_TICKS = 8 * 120
local JUMP_TRIAL_RADIUS_M = 3.0
-- A chaser with nothing to throw, this close to the thief, goes for the nearest power-up within REARM_RANGE_M.
local REARM_WITHIN_M = 20.0
local REARM_RANGE_M = 60.0
-- A carrier or returner only takes an item that is practically on the way.
local URGENT_DETOUR_M = 8.0

function CtfAI.skillOf(difficulty: string): Skill
	return CtfAI.SKILL[difficulty] or CtfAI.SKILL.hard
end

-- Path metres from a kart's node to a goal. The arena graph is undirected, so the distance table is rooted at the
-- goal: goals (bases, flags, items) are few, kart positions are not.
local function pathDistance(graph: ArenaGraph.Graph, from: number?, goal: number?): number
	return ArenaGraph.distance(graph, goal, from)
end

-- True when the change of height between two floor points is a slope a kart can drive, not an edge to hop: the floor
-- half way between them is half way up.
local function sloped(rays: KartSolver.WorldQuery, a: Vec3, b: Vec3): boolean
	if math.abs(b.y - a.y) <= APPROACH_STEP_M then
		return true
	end
	local mid = rays.raycast(
		{ x = (a.x + b.x) / 2, y = math.max(a.y, b.y) + 0.2, z = (a.z + b.z) / 2 },
		{ x = 0, y = -1, z = 0 },
		math.abs(b.y - a.y) + 0.4
	)
	return mid ~= nil and math.abs(mid.point.y - (a.y + b.y) / 2) <= APPROACH_STEP_M / 2
end

-- True when a kart can drive straight from `a` to `b`: floor under the line and APPROACH_HALF_WIDTH_M to each side of
-- it, climbing no more than the flood does, and nothing standing at bumper height.
local function straight(rays: KartSolver.WorldQuery, a: Vec3, b: Vec3): boolean
	local dx, dz = b.x - a.x, b.z - a.z
	local length = math.sqrt(dx * dx + dz * dz)
	if length < 1e-3 then
		return true
	end
	dx, dz = dx / length, dz / length
	for _, side in { 0, -APPROACH_HALF_WIDTH_M, APPROACH_HALF_WIDTH_M } do
		local y = a.y
		local steps = math.ceil(length / APPROACH_CELL_M)
		for k = 0, steps do
			local t = k / steps
			local x, z = a.x + (b.x - a.x) * t - dz * side, a.z + (b.z - a.z) * t + dx * side
			local floor = rays.raycast(
				{ x = x, y = y + APPROACH_CLIMB_M + 0.2, z = z },
				{ x = 0, y = -1, z = 0 },
				2 * APPROACH_CLIMB_M + 0.4
			)
			if floor == nil or floor.normal.y < 0.7 or SurfaceMaterials.get(floor.materialName).reset then
				return false
			end
			if
				k > 0
				and not sloped(rays, { x = x - dx * length / steps, y = y, z = z - dz * length / steps }, floor.point)
			then
				return false
			end
			if k > 0 then
				local from =
					{ x = x - dx * length / steps, y = math.max(y, floor.point.y) + 0.45, z = z - dz * length / steps }
				local face = rays.raycast(from, { x = dx, y = 0, z = dz }, length / steps)
				if face ~= nil and math.abs(face.normal.y) < 0.5 then
					return false
				end
			end
			y = floor.point.y
		end
		if math.abs(y - b.y) > APPROACH_CLIMB_M then
			return false
		end
	end
	return true
end

local function level(a: Vec3, b: Vec3): Vec3
	local dx, dz = b.x - a.x, b.z - a.z
	local length = math.max(1e-6, math.sqrt(dx * dx + dz * dz))
	return { x = dx / length, y = 0, z = dz / length }
end

-- A hairpin at the head of a ramp (temple's flag platforms) cannot be driven: where the floor allows, run past the
-- corner and come round in two turns.
local function swingWide(rays: KartSolver.WorldQuery, legs: { Vec3 }): { Vec3 }
	local k = 2
	while k < #legs do
		local u = level(legs[k - 1], legs[k])
		if Math3D.dot(u, level(legs[k], legs[#legs])) < SWING_MIN_TURN_COS then
			local v = level(legs[k], legs[#legs])
			local side = if u.x * v.z - u.z * v.x >= 0 then 1 else -1
			local w = { x = -u.z * side, y = 0, z = u.x * side }
			for _, size in SWING_SIZES_M do
				local p1 = Math3D.add(legs[k], Math3D.scale(u, size))
				local p2 = Math3D.add(p1, Math3D.scale(w, size))
				if straight(rays, legs[k - 1], p1) and straight(rays, p1, p2) then
					local m = #legs
					while m > k and not straight(rays, p2, legs[m]) do
						m -= 1
					end
					if m > k then
						local swung = table.move(legs, 1, k - 1, 1, {})
						table.insert(swung, p1)
						table.insert(swung, p2)
						table.move(legs, m, #legs, #swung + 1, swung)
						return swung
					end
				end
			end
		end
		k += 1
	end
	return legs
end

-- Moves path points in from a drop beside them (electro-station's flag deck): the flood's shortest way hugs the rim,
-- and a kart at speed does not. The flag itself stays put.
local function offTheRim(rays: KartSolver.WorldQuery, path: { Vec3 }): { Vec3 }
	local function floorAt(p: Vec3): boolean
		local hit = rays.raycast({ x = p.x, y = p.y + 0.8, z = p.z }, { x = 0, y = -1, z = 0 }, 1.6)
		return hit ~= nil and not SurfaceMaterials.get(hit.materialName).reset
	end
	local out = table.clone(path)
	for i = 1, #path - 1 do
		local d = level(path[i], path[i + 1])
		local side = { x = -d.z, y = 0, z = d.x }
		local p = path[i]
		for _ = 1, 3 do
			local left = floorAt(Math3D.add(p, Math3D.scale(side, RIM_CLEARANCE_M)))
			local right = floorAt(Math3D.sub(p, Math3D.scale(side, RIM_CLEARANCE_M)))
			if left == right then
				break
			end
			local moved = Math3D.add(p, Math3D.scale(side, if left then RIM_STEP_M else -RIM_STEP_M))
			if not floorAt(moved) then
				break
			end
			p = moved
		end
		out[i] = p
	end
	return out
end

-- Moves a point away from walls closer than WALL_CLEAR_M, to the middle where there are walls on both sides
-- (metal-chaos: a quad centred 0.6 m off the middle block's corner, where karts hung up). Height is kept.
local function offWalls(rays: KartSolver.WorldQuery, p: Vec3): Vec3
	local floor = rays.raycast({ x = p.x, y = p.y + 0.8, z = p.z }, { x = 0, y = -1, z = 0 }, 1.6)
	if floor == nil then
		return p
	end
	local y = floor.point.y + BUMPER_M
	local lowX, highX, lowZ, highZ = 0.0, 0.0, 0.0, 0.0
	for _, step in APPROACH_STEPS do
		local length = math.sqrt(step[1] * step[1] + step[2] * step[2])
		local dx, dz = step[1] / length, step[2] / length
		local hit = rays.raycast({ x = p.x, y = y, z = p.z }, { x = dx, y = 0, z = dz }, WALL_CLEAR_M)
		if hit ~= nil and math.abs(hit.normal.y) < 0.5 then
			local push = WALL_CLEAR_M - hit.distance
			lowX, highX = math.min(lowX, -dx * push), math.max(highX, -dx * push)
			lowZ, highZ = math.min(lowZ, -dz * push), math.max(highZ, -dz * push)
		end
	end
	local moved = { x = p.x + lowX + highX, y = p.y, z = p.z + lowZ + highZ }
	local under = rays.raycast({ x = moved.x, y = p.y + 0.8, z = moved.z }, { x = 0, y = -1, z = 0 }, 1.6)
	if under == nil or SurfaceMaterials.get(under.materialName).reset then
		return p
	end
	return moved
end

-- True when a kart landing at `p` has floor it can use, or a wall, LANDING_CLEAR_M out on every side. Back towards
-- `ledge` (the floor it came from) there may be nothing under the overhang.
local function safeLanding(rays: KartSolver.WorldQuery, p: Vec3, ledge: Vec3): boolean
	local back = level(p, ledge)
	for _, step in LINK_FLOOR_SAMPLES do
		local dir = { x = step.x / 0.4, y = 0, z = step.z / 0.4 }
		if rays.raycast({ x = p.x, y = p.y + BUMPER_M, z = p.z }, dir, LANDING_CLEAR_M) == nil then
			local beside = rays.raycast(
				{ x = p.x + dir.x * LANDING_CLEAR_M, y = p.y + 0.8, z = p.z + dir.z * LANDING_CLEAR_M },
				{ x = 0, y = -1, z = 0 },
				DROP_MAX_M
			)
			local towards = Math3D.dot(dir, back)
			if beside == nil then
				if towards <= 0.5 then
					return false
				end
			elseif SurfaceMaterials.get(beside.materialName).reset and towards <= 0.9 then
				return false
			end
		end
	end
	return true
end

-- The flood's cell-by-cell path as straight legs (temple: up the platform's ramp, then across), re-sampled every
-- APPROACH_CELL_M so that the bots follow it point by point.
local function straighten(rays: KartSolver.WorldQuery, path: { Vec3 }): { Vec3 }
	local legs: { Vec3 } = { path[1] }
	local i = 1
	while i < #path do
		local j = #path
		while j > i + 1 and not straight(rays, path[i], path[j]) do
			j -= 1
		end
		table.insert(legs, path[j])
		i = j
	end
	legs = swingWide(rays, legs)
	local out: { Vec3 } = { legs[1] }
	for n = 2, #legs do
		local a, b = legs[n - 1], legs[n]
		local steps = math.max(1, math.floor(math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2) / APPROACH_CELL_M + 0.5))
		for k = 1, steps do
			table.insert(out, Math3D.add(a, Math3D.scale(Math3D.sub(b, a), k / steps)))
		end
	end
	out = offTheRim(rays, out)
	for n = 2, #out - 1 do
		out[n] = offWalls(rays, out[n])
	end
	return out
end

-- One heading of a jump approach: from the flag outwards over its platform, across a gap, onto a higher take-off lip,
-- down the ramp to the mesh, and on for the run-up. `width` counts the floor probes beside the ramp.
local function jumpLine(
	rays: KartSolver.WorldQuery,
	onMesh: (Vec3) -> number?,
	point: Vec3,
	dx: number,
	dz: number
): ({ Vec3 }?, number?, number)
	local outwards: { Vec3 } = { point }
	local at = point
	local edge: Vec3? = nil -- the near side of the gap, while crossing it
	local jumped, width = false, 0
	local boosted = false -- the take-off ramp carries a zipper: it was built to be jumped from
	local mouthNode: number? = nil
	local runUp = 0.0
	for step = 1, math.floor(JUMP_SEARCH_M / APPROACH_CELL_M) do
		local x, z = point.x + dx * step * APPROACH_CELL_M, point.z + dz * step * APPROACH_CELL_M
		local near = edge
		if near ~= nil then
			local top = near.y + JUMP_MAX_LIP_M
			local lip = rays.raycast(
				{ x = x, y = top, z = z },
				{ x = 0, y = -1, z = 0 },
				JUMP_MAX_LIP_M - JUMP_MIN_LIP_M
			)
			if lip ~= nil and lip.normal.y >= 0.7 then
				-- a narrow "gap" is a ledge's face seen from below, not something to jump
				if math.sqrt((x - near.x) ^ 2 + (z - near.z) ^ 2) < JUMP_GAP_MIN_M then
					break
				end
				-- fill the gap so that a kart in the air is still on the line
				local far = { x = x, y = lip.point.y, z = z }
				local cells = math.floor(math.sqrt((x - near.x) ^ 2 + (z - near.z) ^ 2) / APPROACH_CELL_M + 0.5)
				for k = 1, cells do
					table.insert(outwards, Math3D.add(near, Math3D.scale(Math3D.sub(far, near), k / cells)))
				end
				at, edge, jumped = far, nil, true
			elseif math.sqrt((x - near.x) ^ 2 + (z - near.z) ^ 2) > JUMP_GAP_MAX_M then
				break
			end
			continue
		end
		local floor = rays.raycast(
			{ x = x, y = at.y + APPROACH_CLIMB_M + 0.2, z = z },
			{ x = 0, y = -1, z = 0 },
			2 * APPROACH_CLIMB_M + 0.4
		)
		if floor == nil or floor.point.y < at.y - APPROACH_CLIMB_M then
			if jumped then
				break
			end
			edge = at
			continue
		end
		local height = math.max(at.y, floor.point.y) + 0.45
		local face = rays.raycast({ x = at.x, y = height, z = at.z }, { x = dx, y = 0, z = dz }, APPROACH_CELL_M)
		if floor.normal.y < 0.7 or (face ~= nil and math.abs(face.normal.y) < 0.5) then
			break
		end
		at = { x = x, y = floor.point.y, z = z }
		table.insert(outwards, at)
		if not jumped then
			continue
		end
		boosted = boosted or (SurfaceMaterials.get(floor.materialName).zipperDuration or 0) > 0
		for _, side in { -2.0, 2.0 } do
			local beside = rays.raycast(
				{ x = x - dz * side, y = at.y + 0.6, z = z + dx * side },
				{ x = 0, y = -1, z = 0 },
				1.2
			)
			if beside ~= nil then
				width += 1
			end
		end
		local node = onMesh(at)
		if node ~= nil then
			mouthNode = node
		end
		if mouthNode ~= nil then
			runUp += APPROACH_CELL_M
			if runUp >= JUMP_RUNUP_M then
				break
			end
		end
	end
	if mouthNode == nil or not boosted then
		return nil, nil, 0
	end
	local path: { Vec3 } = {}
	for k = #outwards, 1, -1 do
		table.insert(path, outwards[k])
	end
	return path, mouthNode, width
end

-- Geometry cannot say whether a kart clears a gap: drive the run-up flat out with the kart physics and see that it
-- arrives.
local function lands(rays: KartSolver.WorldQuery, path: { Vec3 }): boolean
	local start, goal = path[1], path[#path]
	local yaw = math.atan2(goal.x - start.x, goal.z - start.z)
	local state = KartSolver.createState(
		KartTuning.buildProfileForKart("tux", "hard"),
		{ x = start.x, y = start.y + 1, z = start.z },
		yaw,
		1
	)
	local input = { accel = 1, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
	for _ = 1, JUMP_TRIAL_TICKS do
		KartSolver.step(state, input, rays, 1 / 120)
		local p = state.pos
		if (p.x - goal.x) ^ 2 + (p.z - goal.z) ^ 2 < JUMP_TRIAL_RADIUS_M ^ 2 and math.abs(p.y - goal.y) < 2 then
			return true
		end
	end
	return false
end

-- A flag only a booster-ramp jump reaches (lasdunasarena's CTF ramps): of the straight lines a kart really makes, the
-- one with the most ramp beside it.
local function jumpApproach(rays: KartSolver.WorldQuery, onMesh: (Vec3) -> number?, point: Vec3): Approach?
	local lines: { { score: number, approach: Approach } } = {}
	for h = 0, JUMP_HEADINGS - 1 do
		local angle = h / JUMP_HEADINGS * 2 * math.pi
		local path, node, width = jumpLine(rays, onMesh, point, math.sin(angle), math.cos(angle))
		if path ~= nil then
			local length = (#path - 1) * APPROACH_CELL_M
			table.insert(lines, {
				score = width - length * 0.01,
				approach = { node = node, path = path, length = length, reachable = true, jump = true },
			})
		end
	end
	table.sort(lines, function(a, b)
		return a.score > b.score
	end)
	for k = 1, math.min(#lines, JUMP_TRIALS) do
		if lands(rays, lines[k].approach.path) then
			return lines[k].approach
		end
	end
	return nil
end

-- Flood fill over the real floor from `point` (APPROACH_CELL_M cells; climbable slopes only, nothing standing 45 cm over the
-- higher floor between two cells) until it reaches the navmesh. Call once per flag position.
-- Flood fill over the real floor from `point` until it meets the mesh. `drop` +1 lets the flood step UP a ledge (a
-- kart coming the other way drops in), -1 lets it step DOWN one (a kart going the same way drops out), 0 neither.
-- The path returned runs from the mesh to `point`. `careful`: only drops with a safeLanding.
local function flood(
	rays: KartSolver.WorldQuery,
	onMesh: (Vec3) -> number?,
	point: Vec3,
	drop: number,
	careful: boolean?
): ({ Vec3 }?, number?, number)
	local cells: { { i: number, j: number, pos: Vec3, from: number } } = { { i = 0, j = 0, pos = point, from = 0 } }
	local seen: { [string]: boolean } = { [`0,0,{math.floor(point.y / 2)}`] = true }
	local head = 1
	while head <= #cells and #cells < APPROACH_MAX_CELLS do
		local cell = cells[head]
		for _, step in APPROACH_STEPS do
			local i, j = cell.i + step[1], cell.j + step[2]
			local x, z = point.x + i * APPROACH_CELL_M, point.z + j * APPROACH_CELL_M
			if (i * APPROACH_CELL_M) ^ 2 + (j * APPROACH_CELL_M) ^ 2 > MAX_APPROACH_M ^ 2 then
				continue
			end
			local at = cell.pos
			local function floorBelow(top: number, depth: number)
				local hit = rays.raycast({ x = x, y = top, z = z }, { x = 0, y = -1, z = 0 }, depth)
				-- a reset floor is a fall, not somewhere to go (metal-chaos, under its platforms)
				return if hit ~= nil
						and hit.normal.y >= 0.7
						and not SurfaceMaterials.get(hit.materialName).reset
					then hit
					else nil
			end
			local floor = floorBelow(at.y + APPROACH_CLIMB_M + 0.2, 2 * APPROACH_CLIMB_M + 0.4)
			local ledge = false
			if floor == nil and drop ~= 0 then
				floor = if drop > 0
					then floorBelow(at.y + DROP_MAX_M, DROP_MAX_M - APPROACH_CLIMB_M)
					else floorBelow(at.y - APPROACH_CLIMB_M, DROP_MAX_M - APPROACH_CLIMB_M)
				ledge = floor ~= nil
			end
			if floor == nil or (not ledge and math.abs(floor.point.y - at.y) > APPROACH_CLIMB_M) then
				continue
			end
			local key = `{i},{j},{math.floor(floor.point.y / 2)}`
			if seen[key] or (not ledge and not sloped(rays, at, { x = x, y = floor.point.y, z = z })) then
				continue
			end
			local dx, dz = x - at.x, z - at.z
			local length = math.sqrt(dx * dx + dz * dz)
			local height = math.max(at.y, floor.point.y) + 0.45
			local face = rays.raycast(
				{ x = at.x, y = height, z = at.z },
				{ x = dx / length, y = 0, z = dz / length },
				length
			)
			if face ~= nil and math.abs(face.normal.y) < 0.5 then
				continue
			end
			-- the kart lands on the lower side of the ledge: `at` when it drops in, the new cell when it drops out
			if ledge and careful then
				local there = { x = x, y = floor.point.y, z = z }
				if not safeLanding(rays, if drop > 0 then at else there, if drop > 0 then there else at) then
					continue
				end
			end
			seen[key] = true
			local pos = { x = x, y = floor.point.y, z = z }
			table.insert(cells, { i = i, j = j, pos = pos, from = head })
			local node = onMesh(pos)
			if node ~= nil then
				-- walk the chain back: the path runs from the mesh to the flag
				local path: { Vec3 } = {}
				local total = 0.0
				local k = #cells
				while k > 0 do
					local c = cells[k]
					if #path > 0 then
						local prev = path[#path]
						total += math.sqrt((c.pos.x - prev.x) ^ 2 + (c.pos.z - prev.z) ^ 2)
					end
					table.insert(path, c.pos)
					k = c.from
				end
				return straighten(rays, path), node, total
			end
		end
		head += 1
	end
	return nil, nil, 0
end

local function meshAt(graph: ArenaGraph.Graph): (Vec3) -> number?
	return function(p: Vec3): number?
		local node = ArenaGraph.findRoadSector(graph, { x = p.x, y = p.y + 0.3, z = p.z }, nil, nil, false)
		-- the quad test accepts a point well above its quad (a kart in the air), but a flag on a raised platform
		-- (temple) is not reached by driving under it
		if node ~= nil and p.y - ArenaGraph.heightAt(graph, node, p) > APPROACH_CLIMB_M then
			return nil
		end
		return node
	end
end

-- A drop out from `point` to the mesh (ledge after ledge downwards), with a safe landing where there is one.
local function dropOut(
	rays: KartSolver.WorldQuery,
	onMesh: (Vec3) -> number?,
	point: Vec3
): ({ Vec3 }?, number?, number)
	local path, node, length = flood(rays, onMesh, point, -1, true)
	if path == nil then
		return flood(rays, onMesh, point, -1)
	end
	return path, node, length
end

function CtfAI.approach(graph: ArenaGraph.Graph, query: KartSolver.WorldQuery?, point: Vec3): Approach
	local onMesh = meshAt(graph)
	local here = onMesh(point)
	if here ~= nil then
		return { node = here, path = {}, length = 0, reachable = true }
	end
	local nearest: number? = if graph.count > 0 then ArenaGraph.findOutOfRoadSector(graph, point, false) else nil
	if query == nil or nearest == nil then
		return { node = nearest, path = {}, length = 0, reachable = true }
	end
	local rays = query :: KartSolver.WorldQuery
	local path, node, length = flood(rays, onMesh, point, 0)
	if path ~= nil then
		return { node = node, path = path, length = length, reachable = true }
	end
	local jumped = jumpApproach(rays, onMesh, point)
	if jumped ~= nil then
		return jumped
	end
	-- metal-chaos: a sunken flag platform, entered by dropping off the floor above and left by dropping to the one below
	local into, intoNode, intoLength = flood(rays, onMesh, point, 1, true)
	if into == nil then
		into, intoNode, intoLength = flood(rays, onMesh, point, 1)
	end
	local out, outNode = dropOut(rays, onMesh, point)
	if into ~= nil and out ~= nil then
		return {
			node = intoNode,
			path = into,
			length = intoLength,
			reachable = true,
			exit = { node = outNode :: number, path = out },
		}
	end
	return { node = nearest, path = {}, length = 0, reachable = false }
end

-- STK's navmeshes cross walls in places (battle-at-the-tall-8 has 190 links through an invisible one): a bot that
-- follows such a link rams the wall until the match ends. This drops them from the graph, unless that would cut the
-- two flag bases off from each other. Call once per match.
function CtfAI.openGraph(
	graph: ArenaGraph.Graph,
	query: KartSolver.WorldQuery?,
	redBase: Vec3,
	blueBase: Vec3
): ArenaGraph.Graph
	if query == nil or graph.count == 0 then
		return graph
	end
	local rays = query :: KartSolver.WorldQuery
	-- tall-8's bridge: the navmesh runs 3.4 m above the deck at its crest, so a kart there reads as off the mesh (and
	-- after 5 s is rescued). A quad whose floor is that far down, everywhere under it, is set down onto it.
	graph = ArenaGraph.lowered(graph, function(n: ArenaGraph.Node): number?
		local highest: number? = nil
		for k = 0, 4 do
			local at = if k == 0 then n.center else Math3D.vecLerp(n.p[k], n.center, FLOAT_SAMPLE_INSET)
			local hit = rays.raycast({ x = at.x, y = at.y + 0.3, z = at.z }, { x = 0, y = -1, z = 0 }, FLOAT_MAX_M)
			if hit == nil or at.y - hit.point.y <= -graph.heightMin then
				return nil
			end
			highest = math.max(highest or hit.point.y, hit.point.y)
		end
		return n.center.y - (highest :: number) - FLOAT_REST_M
	end)
	-- aim points off walls first: the links are judged between the points the bots steer at
	graph = ArenaGraph.recentred(graph, function(n: ArenaGraph.Node): Vec3
		return offWalls(rays, n.center)
	end)
	local function floorAt(i: number): number?
		local c = graph.nodes[i].center
		local function under(dx: number, dz: number): number?
			local hit = rays.raycast({ x = c.x + dx, y = c.y + 0.3, z = c.z + dz }, { x = 0, y = -1, z = 0 }, 2)
			return if hit ~= nil then hit.point.y else nil
		end
		local floorY = under(0, 0)
		if floorY == nil then
			return nil
		end
		-- a quad centred on a rail would read the rail's top as its floor (tall-8): the ground beside it counts
		local lowest = floorY
		for _, offset in LINK_FLOOR_SAMPLES do
			local y = under(offset.x, offset.z)
			if y ~= nil and y < lowest and floorY - y <= LINK_RAIL_MAX_M then
				lowest = y
			end
		end
		return lowest
	end
	local floors: { [number]: number | boolean } = {}
	local function floor(i: number): number?
		local v = floors[i]
		if v == nil then
			v = floorAt(i) or false
			floors[i] = v
		end
		return if type(v) == "number" then v else nil
	end
	-- True when steep faces stop the line between quads `a` and `b`, moved `side` metres off it, at enough heights.
	local function fenced(a: number, b: number, side: number): boolean
		local ya, yb = floor(a), floor(b)
		-- a link between floors far apart is a drop or a ramp, which a level ray cannot judge
		if ya == nil or yb == nil or math.abs(yb - ya) > LINK_LEVEL_M then
			return false
		end
		local p, q = graph.nodes[a].center, graph.nodes[b].center
		local delta = { x = q.x - p.x, y = yb - ya, z = q.z - p.z }
		local length = Math3D.len(delta)
		if length < 1e-3 then
			return false
		end
		-- reach a little past both centres: tall-8's wall runs exactly through one, and no kart can sit that close anyway
		local dir = Math3D.scale(delta, 1 / length)
		local flat = math.max(1e-6, math.sqrt(delta.x * delta.x + delta.z * delta.z))
		local ox, oz = -delta.z / flat * side, delta.x / flat * side
		for _, band in LINK_PROBE_BANDS_M do
			local stopped = false
			for _, height in band do
				local from = Math3D.sub(
					{ x = p.x + ox, y = ya + height, z = p.z + oz },
					Math3D.scale(dir, LINK_PROBE_OVERSHOOT_M)
				)
				local hit = rays.raycast(from, dir, length + 2 * LINK_PROBE_OVERSHOOT_M)
				if hit ~= nil and math.abs(hit.normal.y) < 0.5 then
					stopped = true
					break
				end
			end
			if not stopped then
				return false
			end
		end
		return true
	end
	local open = ArenaGraph.without(graph, function(a: number, b: number): boolean
		return fenced(a, b, 0)
	end)
	local from = ArenaGraph.findOutOfRoadSector(graph, redBase, false)
	local to = ArenaGraph.findOutOfRoadSector(graph, blueBase, false)
	if ArenaGraph.path(open, from, to) == nil or ArenaGraph.path(open, to, from) == nil then
		open = graph
	end
	return ArenaGraph.weighted(open, function(a: number, b: number): number
		return if fenced(a, b, LINK_SIDE_M) or fenced(a, b, -LINK_SIDE_M) then LINK_NARROW_COST else 1
	end)
end

-- The navmesh nodes a team waits on around its base. Computed once per match.
function CtfAI.baseRing(graph: ArenaGraph.Graph, baseNode: number?): { number }
	local ring: { number } = {}
	if baseNode == nil then
		return ring
	end
	for i = 1, graph.count do
		local d = ArenaGraph.distance(graph, baseNode, i)
		if d >= BEAT_RADIUS_M and d <= HOLD_RADIUS_M then
			table.insert(ring, i)
		end
	end
	if #ring == 0 then
		table.insert(ring, baseNode)
	end
	return ring
end

local function byId(board: Board, id: string?): Kart?
	if id == nil then
		return nil
	end
	for _, k in board.karts do
		if k.id == id then
			return k
		end
	end
	return nil
end

-- Remove and return the pool member nearest to `node`; `previous` holders of the role win near-ties so that two bots
-- at similar distance do not keep swapping.
local function takeNearest(
	graph: ArenaGraph.Graph,
	pool: { Kart },
	node: number?,
	role: Role,
	previous: { [string]: Role },
	range: number?
): Kart?
	local best: number? = nil
	local bestCost = math.huge
	for i, k in pool do
		local d = pathDistance(graph, k.node, node)
		if range ~= nil and d > range then
			continue
		end
		local cost = if previous[k.id] == role then d * 0.75 else d
		if cost < bestCost then
			best, bestCost = i, cost
		end
	end
	if best == nil then
		return nil
	end
	return table.remove(pool, best)
end

-- Roles for every bot of `team`.
function CtfAI.plan(
	graph: ArenaGraph.Graph,
	difficulty: string,
	team: number,
	board: Board,
	previous: { [string]: Role }
): { [string]: Role }
	local skill = CtfAI.skillOf(difficulty)
	local plan: { [string]: Role } = {}
	local pool: { Kart } = {}
	local teamSize = 0
	for _, k in board.karts do
		if k.team == team then
			teamSize += 1
			if k.isBot then
				table.insert(pool, k)
			end
		end
	end
	local function give(k: Kart?, role: Role)
		if k ~= nil then
			plan[k.id] = role
		end
	end

	local weCarry = false
	if board.enemy.status == "held" then
		local holder = byId(board, board.enemy.holder)
		if holder ~= nil and holder.team == team then
			weCarry = true
			local at = table.find(pool, holder)
			if at ~= nil then
				table.remove(pool, at)
				plan[holder.id] = "carrier"
			end
		end
	end

	if board.own.status == "dropped" then
		give(takeNearest(graph, pool, board.own.node, "return", previous, skill.returnRange), "return")
	elseif board.own.status == "held" then
		local thief = byId(board, board.own.holder)
		if thief ~= nil then
			-- with both flags out, neither side can score until one comes back: everybody free goes to get ours
			local count = if weCarry then #pool else math.max(1, math.floor(#pool * skill.chasers + 0.5))
			for _ = 1, count do
				give(takeNearest(graph, pool, thief.node, "chase", previous, nil), "chase")
			end
		end
	end

	if weCarry then
		-- the flag is ours to lose: one escort, the rest hold the base so that our own flag is there to score on
		local carrier = byId(board, board.enemy.holder) :: Kart
		give(takeNearest(graph, pool, carrier.node, "escort", previous, nil), "escort")
		for _, k in pool do
			plan[k.id] = if skill.defenders then "defend" else "escort"
		end
		return plan
	end

	if skill.defenders and teamSize >= 2 and #pool >= 2 then
		for _ = 1, math.max(1, math.floor(teamSize / 3)) do
			if #pool >= 2 then
				give(takeNearest(graph, pool, board.own.baseNode, "defend", previous, nil), "defend")
			end
		end
	end
	for _, k in pool do
		plan[k.id] = "attack"
	end
	return plan
end

-- Path node the thief has yet to pass on its way home that we can reach first; the thief itself when there is none.
local function cutOffPoint(graph: ArenaGraph.Graph, me: Kart, thief: Kart, home: number?): (Vec3, number?)
	local from = thief.node
	if from == nil or home == nil or pathDistance(graph, me.node, from) < ESCORT_RADIUS_M * 1.5 then
		return thief.pos, thief.node
	end
	local node: number = from
	local travelled = 0.0
	for _ = 1, graph.count do
		local nextNode = ArenaGraph.nextNode(graph, node, home)
		if nextNode == nil or nextNode == node then
			break
		end
		travelled += pathDistance(graph, node, nextNode)
		node = nextNode
		if pathDistance(graph, me.node, node) <= travelled then
			return graph.nodes[node].center, node
		end
	end
	return thief.pos, thief.node
end

-- An available power-up (never a trap) whose detour on the way to `goal` is at most `detour`.
local function itemOnTheWay(
	graph: ArenaGraph.Graph,
	ai: ArenaAI.State,
	kart: KartSolver.KartState,
	ctx: ArenaAI.Context,
	me: Kart,
	goal: number?,
	detour: number
): ArenaAI.ItemSpot?
	if kart.heldPowerup ~= ItemTuning.POWERUP_NONE or kart.attachmentType == ItemTuning.ATTACHMENT_SWATTER then
		return nil
	end
	local direct = pathDistance(graph, me.node, goal)
	local best: ArenaAI.ItemSpot? = nil
	local bestExtra = detour
	local items: { ArenaAI.ItemSpot } = ctx.items or {}
	for _, it in items do
		if it.available and not it.negative and not it.nitro and it.node ~= ai.skipNode then
			local to = pathDistance(graph, me.node, it.node)
			local extra = to + pathDistance(graph, it.node, goal) - direct
			if extra <= bestExtra and to < direct then
				best, bestExtra = it, extra
			end
		end
	end
	return best
end

-- The node of the base ring that is farthest from every enemy.
local function holdPoint(graph: ArenaGraph.Graph, board: Board, team: number): (Vec3, number?)
	local best: number? = nil
	local bestSafety = -1.0
	for _, i in board.ring do
		local safety = math.huge
		for _, k in board.karts do
			if k.team ~= team then
				safety = math.min(safety, pathDistance(graph, k.node, i))
			end
		end
		if safety > bestSafety then
			best, bestSafety = i, safety
		end
	end
	if best == nil then
		return board.own.base, board.own.baseNode
	end
	return graph.nodes[best].center, best
end

local function nearestEnemy(
	graph: ArenaGraph.Graph,
	board: Board,
	team: number,
	node: number?,
	range: number
): (Kart?, number)
	local best: Kart? = nil
	local bestD = range
	for _, k in board.karts do
		if k.team ~= team then
			local d = pathDistance(graph, node, k.node)
			if d <= bestD then
				best, bestD = k, d
			end
		end
	end
	return best, bestD
end

-- Where one bot drives this tick. The second result is the enemy its items should be aimed at, when the objective
-- singles one out (nil: ArenaAI's closest enemy). A nil target (a flag no kart can drive to) leaves the bot to the
-- battle AI.
function CtfAI.findTarget(
	ai: ArenaAI.State,
	role: Role,
	selfId: string,
	board: Board,
	kart: KartSolver.KartState,
	ctx: ArenaAI.Context
): (ArenaAI.Target?, Kart?)
	local graph = ai.graph
	local skill = CtfAI.skillOf(ai.difficulty)
	local me = byId(board, selfId)
	if me == nil then
		return nil, nil
	end
	local team = me.team
	local thief = if board.own.status == "held" then byId(board, board.own.holder) else nil

	-- A kart off the mesh that no flag leg covers (metal-chaos's second sunken platform, where no flag stands but
	-- karts start and fall): the way back from where it is, walking or else by dropping off.
	local function strandedLeg(at: Vec3): Approach?
		local cached = ai.stranded
		if cached ~= nil and Math3D.len(Math3D.sub(cached.from, at)) < STRANDED_REPLAN_M then
			return cached.leg
		end
		local query = ctx.query
		if query == nil or not kart.isOnGround or graph.count == 0 then
			return nil
		end
		local rays = query :: KartSolver.WorldQuery
		local near = graph.nodes[ArenaGraph.findOutOfRoadSector(graph, at, false)]
		if
			ArenaGraph.distance2ToCenterLine(near, at) < STRANDED_M ^ 2
			and math.abs(near.center.y - at.y) <= APPROACH_CLIMB_M
		then
			return nil -- just over the edge of the mesh
		end
		local floor = rays.raycast({ x = at.x, y = at.y + 0.3, z = at.z }, { x = 0, y = -1, z = 0 }, 2)
		if floor == nil then
			return nil
		end
		local onMesh = meshAt(graph)
		local leg: Approach? = nil
		local path, node, length = flood(rays, onMesh, floor.point, 0)
		if path ~= nil then
			leg = { node = node, path = path, length = length, reachable = true }
		else
			path, node, length = dropOut(rays, onMesh, floor.point)
			if path ~= nil then
				local exit = { node = node :: number, path = path }
				leg = { node = node, path = path, length = length, reachable = true, exit = exit }
			end
		end
		ai.stranded = { from = table.clone(at), leg = leg }
		return leg
	end

	-- A kart out along a leg to a flag, off the mesh, that wants to be somewhere else drives back along the leg: the
	-- quads under or beside it lead nowhere it can get to (alien_signal's blue flag is on a deck above the mesh).
	-- A jump cannot be driven backwards.
	local function wayOut(goal: Vec3, urgent: boolean): ArenaAI.Target?
		local at = (me :: Kart).pos
		local road = ArenaGraph.findRoadSector(graph, at, nil, nil, false)
		if road ~= nil and at.y - ArenaGraph.heightAt(graph, road, at) <= APPROACH_CLIMB_M then
			ai.stranded = nil
			return nil
		end
		local leg: Approach? = nil
		local index, nearest = 0, math.huge
		local onJump = false
		for _, a in { board.own.approach, board.own.baseApproach, board.enemy.approach, board.enemy.baseApproach } do
			if a.jump then
				-- along a jump line a kart is off the mesh on purpose (lasdunasarena): not stranded there
				for _, p in a.path do
					onJump = onJump or (p.x - at.x) ^ 2 + (p.z - at.z) ^ 2 < WAY_OUT_REACH_M ^ 2
				end
				continue
			end
			local way = if a.exit ~= nil then a.exit.path else a.path
			local reach = if a.exit ~= nil then SUNKEN_REACH_M else WAY_OUT_REACH_M
			for i = 2, #way do
				local p = way[i]
				local d = (p.x - at.x) ^ 2 + (p.z - at.z) ^ 2 + (p.y - at.y) ^ 2
				if d < reach ^ 2 and d < nearest and math.abs(p.y - at.y) < MOUTH_LEVEL_M then
					leg, index, nearest = a, i, d
				end
			end
		end
		if leg == nil then
			if onJump then
				return nil
			end
			local found = strandedLeg(at)
			local query = ctx.query
			if found == nil or query == nil then
				return nil
			end
			leg = found
			-- the goal is here too: straight to it, not out and back
			local rays = query :: KartSolver.WorldQuery
			local feet = { x = at.x, y = goal.y, z = at.z }
			if math.abs(goal.y - at.y) < MOUTH_LEVEL_M and straight(rays, feet, goal) then
				return { point = goal, node = found.node, urgent = urgent, precise = true, direct = true }
			end
			local way = if found.exit ~= nil then found.exit.path else found.path
			for i = 1, #way do
				local d = (way[i].x - at.x) ^ 2 + (way[i].z - at.z) ^ 2 + (way[i].y - at.y) ^ 2
				if d < nearest then
					index, nearest = i, d
				end
			end
		end
		local back = leg :: Approach
		local far = back.path[#back.path]
		if (far.x - goal.x) ^ 2 + (far.z - goal.z) ^ 2 + (far.y - goal.y) ^ 2 < FINAL_LEG_SLACK_M ^ 2 * 4 then
			return nil -- on the way there
		end
		local drop = back.exit
		local way = if drop ~= nil then drop.path else back.path
		local aim = way[math.max(1, index - FINAL_LEG_LOOKAHEAD)]
		local node = if drop ~= nil then drop.node else back.node
		return { point = aim, node = node, urgent = urgent, precise = true, direct = true, edges = drop == nil }
	end

	-- A flag or base off the mesh: path to where the straight run starts, then drive straight at it.
	local function place(point: Vec3, approach: Approach, urgent: boolean, detour: number): ArenaAI.Target?
		if not approach.reachable then
			return nil
		end
		local me_ = me :: Kart
		local path = approach.path
		local leave = wayOut(point, urgent)
		if leave ~= nil then
			return leave
		end
		if #path > 0 then
			-- Progress along the leg is remembered: where it loops back past itself (a swung corner), the nearest point
			-- may be on the other side of the loop.
			local from = if ai.legPath == path then math.max(1, (ai.legIndex :: number) - LEG_BACK) else 1
			local to = if ai.legPath == path then math.min(#path, (ai.legIndex :: number) + LEG_AHEAD) else #path
			local best, bestD = 0, math.huge
			for i = from, to do
				local p = path[i]
				local d = (p.x - me_.pos.x) ^ 2 + (p.z - me_.pos.z) ^ 2 + (p.y - me_.pos.y) ^ 2
				if d < bestD and math.abs(p.y - me_.pos.y) < MOUTH_LEVEL_M then
					best, bestD = i, d
				end
			end
			if best > 0 and bestD < FINAL_LEG_SLACK_M ^ 2 then
				ai.legPath, ai.legIndex = path, math.max(best, if ai.legPath == path then ai.legIndex :: number else 1)
				best = ai.legIndex :: number
			else
				ai.legPath, ai.legIndex = nil, nil
			end
			local mouth = path[1]
			-- on the mouth's level: a kart on the floor below it is not there (alien_signal's blue flag)
			local atMouth = (mouth.x - me_.pos.x) ^ 2 + (mouth.z - me_.pos.z) ^ 2 < FINAL_LEG_SLACK_M ^ 2 * 4
				and math.abs(mouth.y - me_.pos.y) < MOUTH_LEVEL_M
			if atMouth or (best > 1 and bestD < FINAL_LEG_SLACK_M ^ 2) then
				local k = best + (if approach.jump then JUMP_LOOKAHEAD else FINAL_LEG_LOOKAHEAD)
				local aim = if k >= #path then point else path[k]
				return {
					point = aim,
					node = approach.node,
					urgent = urgent,
					precise = true,
					direct = true,
					edges = not approach.jump and approach.exit == nil,
					leap = approach.jump,
				}
			end
			-- dropped in beside the leg: the flag is on this floor, so just go to it
			if approach.exit ~= nil and me_.pos.y < mouth.y - MOUTH_LEVEL_M and me_.pos.y - point.y < MOUTH_LEVEL_M then
				return { point = point, node = approach.node, urgent = urgent, precise = true, direct = true }
			end
		end
		local item = itemOnTheWay(graph, ai, kart, ctx, me_, approach.node, detour)
		if item ~= nil then
			return { point = item.pos, node = item.node, urgent = urgent, precise = true }
		end
		return {
			point = if #path > 0 then path[1] else point,
			node = approach.node,
			urgent = urgent,
			precise = true,
		}
	end

	-- `kartTarget`: the point is a kart to run into, not a spot to touch
	local function toward(
		point: Vec3,
		node: number?,
		urgent: boolean,
		detour: number,
		kartTarget: boolean?
	): ArenaAI.Target
		local leave = wayOut(point, urgent)
		if leave ~= nil then
			return leave
		end
		local item = itemOnTheWay(graph, ai, kart, ctx, me :: Kart, node, detour)
		if item ~= nil then
			return { point = item.pos, node = item.node, urgent = urgent, precise = true }
		end
		return { point = point, node = node, urgent = urgent, precise = not kartTarget }
	end

	if role == "carrier" then
		if board.own.status == "base" then
			return place(board.own.base, board.own.baseApproach, true, URGENT_DETOUR_M), nil
		end
		-- nobody else can get our flag back: go and do it, a capture needs it home
		local helper = false
		for _, k in board.karts do
			if k.team == team and k.id ~= selfId then
				helper = true
			end
		end
		if not helper then
			if board.own.status == "dropped" then
				return place(board.own.pos, board.own.approach, true, URGENT_DETOUR_M), nil
			elseif thief ~= nil then
				return toward(thief.pos, thief.node, true, skill.itemDetour, true), thief
			end
		end
		local point, node = holdPoint(graph, board, team)
		return toward(point, node, true, skill.itemDetour), nil
	elseif role == "return" then
		return place(board.own.pos, board.own.approach, true, URGENT_DETOUR_M), nil
	elseif role == "chase" and thief ~= nil then
		local point, node = thief.pos, thief.node
		if skill.cutOff then
			point, node = cutOffPoint(graph, me, thief, board.enemy.baseNode)
		end
		local unarmed = kart.heldPowerup == ItemTuning.POWERUP_NONE
		-- only an item makes a carrier drop the flag, so bumping it unarmed achieves nothing: fetch one first
		if unarmed and pathDistance(graph, me.node, thief.node) < REARM_WITHIN_M then
			local best: ArenaAI.ItemSpot? = nil
			local bestD = REARM_RANGE_M
			local items: { ArenaAI.ItemSpot } = ctx.items or {}
			for _, it in items do
				if it.available and not it.negative and not it.nitro and it.node ~= ai.skipNode then
					local d = pathDistance(graph, me.node, it.node)
					if d <= bestD then
						best, bestD = it, d
					end
				end
			end
			if best ~= nil then
				local item = { point = best.pos, node = best.node, urgent = true, precise = true }
				return wayOut(best.pos, true) or item, thief
			end
		end
		return toward(point, node, true, if unarmed then skill.itemDetour else 0, true), thief
	elseif role == "escort" then
		local carrier = byId(board, board.enemy.holder)
		if carrier ~= nil then
			local threat = nearestEnemy(graph, board, team, carrier.node, skill.threatRange)
			if threat ~= nil and pathDistance(graph, me.node, carrier.node) <= ESCORT_RADIUS_M * 2 then
				return toward(threat.pos, threat.node, false, skill.itemDetour, true), threat
			end
			return toward(carrier.pos, carrier.node, false, skill.itemDetour, true), threat
		end
	elseif role == "defend" then
		local threat = nearestEnemy(graph, board, team, board.own.baseNode, skill.threatRange)
		if threat ~= nil then
			return toward(threat.pos, threat.node, false, URGENT_DETOUR_M, true), threat
		end
		if kart.heldPowerup == ItemTuning.POWERUP_NONE then
			local items: { ArenaAI.ItemSpot } = ctx.items or {}
			local best: ArenaAI.ItemSpot? = nil
			local bestD = skill.threatRange
			for _, it in items do
				if it.available and not it.negative and it.node ~= ai.skipNode then
					local d = pathDistance(graph, board.own.baseNode, it.node)
					if d <= bestD then
						best, bestD = it, d
					end
				end
			end
			if best ~= nil then
				return wayOut(best.pos, false) or { point = best.pos, node = best.node, precise = true }, nil
			end
		end
		-- wait on the move: round the beat by the base
		local ring = board.ring
		if #ring > 0 then
			local node = ring[((board.tick // BEAT_TICKS) * 7) % #ring + 1]
			local spot = graph.nodes[node].center
			return wayOut(spot, false) or { point = spot, node = node }, nil
		end
		return wayOut(board.own.base, false) or { point = board.own.base, node = board.own.baseNode }, nil
	end

	-- attack (and any role whose reason has just gone): the enemy flag, wherever it is
	if board.enemy.status == "held" then
		return toward(board.enemy.pos, board.enemy.node, false, skill.itemDetour, true), nil
	end
	return place(board.enemy.pos, board.enemy.approach, false, skill.itemDetour), nil
end

return table.freeze(CtfAI)
