--!strict
-- src/shared/ai/SoccerAI.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/soccer_ai.cpp:L135-L491 (findClosestKart, findTarget,
-- determineBallAimingPosition, isOvertakable, determineOvertakePosition, rotateSlope) and
-- src/modes/soccer_world.cpp:L54-L236 (BallGoalData), L872-L938 (kart distance map, attacker) (STK 1.5 rev 18627)
-- Soccer role of the arena AI: the team's ball chaser drives behind the ball and pushes it at the opponent's
-- goal; the attacker harasses the opposing chaser; everyone else collects items or follows the closest enemy.

local ArenaAI = require("./ArenaAI")
local ArenaGraph = require("../track/ArenaGraph")
local ArenaModeTuning = require("../race/modes/ArenaModeTuning")
local ItemTuning = require("../ItemTuning")
local KartSolver = require("../sim/KartSolver")
local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3

export type Goal = { p1: Vec3, p2: Vec3, firstGoal: boolean }

export type Ball = {
	pos: Vec3,
	heading: number, -- atan2(vx, vz) of the last time it moved (soccer_world.cpp:L792-L800)
	radius: number, -- PhysicalObject::m_radius
	moving: boolean,
	node: number?,
}

export type TeamKart = {
	id: string,
	pos: Vec3,
	team: number,
	isHuman: boolean,
	node: number?,
	eliminated: boolean,
}

export type AIMemory = {
	overtakeBall: boolean,
	forceBrake: boolean,
	chasingBall: boolean,
}

local SoccerAI = {}

function SoccerAI.newMemory(): AIMemory
	return { overtakeBall = false, forceBrake = false, chasingBall = false }
end

-- world frame helpers: rotation about +Y by `theta` takes local (x, z) to world (soccer_world.cpp btQuaternion(Y, heading))
local function rotY(x: number, z: number, theta: number): (number, number)
	local c, s = math.cos(theta), math.sin(theta)
	return x * c + z * s, -x * s + z * c
end

-- BallGoalData: the goals as seen from the ball's heading frame (updateBallAndGoal :L125-L154).
export type BallGoalData = {
	radius: number,
	ballPos: Vec3,
	heading: number,
	red: { g1: Vec3, g2: Vec3, g3: Vec3, slope: number },
	blue: { g1: Vec3, g2: Vec3, g3: Vec3, slope: number },
}

local function goalLocal(ball: Ball, p: Vec3): Vec3
	local x, z = rotY(p.x - ball.pos.x, p.z - ball.pos.z, -ball.heading)
	return { x = x, y = p.y - ball.pos.y, z = z }
end

local function mid(a: Vec3, b: Vec3): Vec3
	return { x = (a.x + b.x) * 0.5, y = (a.y + b.y) * 0.5, z = (a.z + b.z) * 0.5 }
end

-- `blueGoal` is the first_goal line (defended by blue), `redGoal` the other (check_goal.hpp:L72, :L98-L102).
function SoccerAI.ballGoalData(ball: Ball, redGoal: Goal, blueGoal: Goal): BallGoalData
	local function side(g: Goal)
		local g1, g2, g3 = goalLocal(ball, g.p1), goalLocal(ball, mid(g.p1, g.p2)), goalLocal(ball, g.p2)
		return { g1 = g1, g2 = g2, g3 = g3, slope = g2.z / g2.x }
	end
	return {
		radius = ball.radius,
		ballPos = ball.pos,
		heading = ball.heading,
		red = side(redGoal),
		blue = side(blueGoal),
	}
end

local function isApproachingGoal(d: BallGoalData, team: number): boolean
	local s = if team == ArenaModeTuning.TEAM_BLUE then d.blue else d.red
	-- soccer_world.cpp:L156-L176
	return (s.g1.z > 0 or s.g3.z > 0) and ((s.g1.x < 0 and s.g3.x > 0) or (s.g3.x < 0 and s.g1.x > 0))
end

local function ballToWorld(d: BallGoalData, lx: number, lz: number): Vec3
	local x, z = rotY(lx, lz, d.heading)
	return { x = d.ballPos.x + x, y = d.ballPos.y, z = d.ballPos.z + z }
end

-- BallGoalData::getAimPosition (:L178-L226): `team` is the team whose goal is attacked.
function SoccerAI.aimPosition(d: BallGoalData, team: number, reverse: boolean): Vec3
	if isApproachingGoal(d, team) then
		return ballToWorld(d, 0, if reverse then d.radius * 2 else -d.radius * 2)
	end
	local s = if team == ArenaModeTuning.TEAM_BLUE then d.blue else d.red
	local m2 = s.slope * s.slope
	local y = math.sqrt((m2 * d.radius * 2) / (1 + m2))
	if s.g2.x == 0 or (s.g2.x > 0 and s.g2.z > 0) or (s.g2.x < 0 and s.g2.z > 0) then
		y = -y
	end
	local x = y / s.slope
	if x ~= x or y ~= y then
		-- goal centre exactly abeam of the ball heading: the slope is infinite, stand behind the ball instead
		return ballToWorld(d, 0, if reverse then d.radius * 2 else -d.radius * 2)
	end
	if reverse then
		return ballToWorld(d, -x, -y)
	end
	return ballToWorld(d, x, y)
end

-- kart-front frame (m_front_transform: the front bumper position with the kart's basis)
local function frontLocal(kart: KartSolver.KartState, p: Vec3): Vec3
	local _, _, fwd = Math3D.quatBasis(kart.rot)
	local front = {
		x = kart.pos.x + fwd.x * kart.profile.length * 0.5,
		y = kart.pos.y + fwd.y * kart.profile.length * 0.5,
		z = kart.pos.z + fwd.z * kart.profile.length * 0.5,
	}
	return Math3D.quatRotateVec(Math3D.quatConjugate(kart.rot), Math3D.sub(p, front))
end

local function frontWorld(kart: KartSolver.KartState, lc: Vec3): Vec3
	local _, _, fwd = Math3D.quatBasis(kart.rot)
	local front = {
		x = kart.pos.x + fwd.x * kart.profile.length * 0.5,
		y = kart.pos.y + fwd.y * kart.profile.length * 0.5,
		z = kart.pos.z + fwd.z * kart.profile.length * 0.5,
	}
	return Math3D.add(front, Math3D.quatRotateVec(kart.rot, lc))
end

local function len2d(x: number, z: number): number
	return math.sqrt(x * x + z * z)
end

-- soccer_ai.cpp:L305-L330
local function isOvertakable(ballLc: Vec3): boolean
	if ballLc.z < 0 then
		return false
	end
	local r = len2d(ballLc.x, ballLc.z) / 2
	local test2 = ballLc.x * ballLc.x + ballLc.z * ballLc.z - 0.1
	return not (test2 < r * r)
end

-- soccer_ai.cpp:L476-L491
local function rotateSlope(oldSlope: number, rotateUp: boolean): number
	local theta = math.atan(oldSlope) + (if oldSlope < 0 then math.pi else 0)
	local newTheta = theta
		+ (
			if rotateUp
				then ArenaModeTuning.SOCCER_AI_ROTATE_SLOPE_STEP
				else -ArenaModeTuning.SOCCER_AI_ROTATE_SLOPE_STEP
		)
	if newTheta > (math.pi / 2) - 0.02 and newTheta < (math.pi / 2) + 0.02 then
		newTheta = (math.pi / 2) - 0.02
	end
	if newTheta > math.pi then
		newTheta = math.pi - 0.1
	elseif newTheta < 0 then
		newTheta = 0.1
	end
	return math.tan(newTheta)
end

-- soccer_ai.cpp:L334-L470 determineOvertakePosition: tangent from the kart to the circle centred on the ball
-- (diameter = kart -> ball distance). Returns the overtake point in the kart-front frame, or nil.
local function overtakePosition(ballLc: Vec3, aimLc: Vec3, ballDiameter: number): Vec3?
	if not isOvertakable(ballLc) then
		return nil
	end
	local r = len2d(ballLc.x, ballLc.z) / 2
	local r2 = r * r
	local a, b = ballLc.x, ballLc.z
	local d, e = -2 * a, -2 * b
	local f = (d * d / 4) + (e * e / 4) - r2
	local discriminant = (2 * 2 * d * d * e * e) - (4 * ((e * e) - (4 * f)) * ((d * d) - (4 * f)))
	if discriminant <= 0 then
		return nil
	end
	local denom = 2 * ((e * e) - (4 * f))
	local t1 = (-(2 * d * e) + math.sqrt(discriminant)) / denom
	local t2 = (-(2 * d * e) - math.sqrt(discriminant)) / denom
	if t1 ~= t1 or t2 ~= t2 then
		return nil
	end
	local slope1, slope2
	if (t1 > 0 and t2 > 0) or (t1 < 0 and t2 < 0) then
		if t1 > t2 then
			slope1, slope2 = t1, t2
		else
			slope1, slope2 = t2, t1
		end
	else
		if t1 > t2 then
			slope1, slope2 = t2, t1
		else
			slope1, slope2 = t1, t2
		end
	end
	local x1 = -(d + (e * slope1)) / (2 * (1 + (slope1 * slope1)))
	local x2 = -(d + (e * slope2)) / (2 * (1 + (slope2 * slope2)))
	local y1, y2 = slope1 * x1, slope2 * x2
	local d1 = len2d(x1 - aimLc.x, y1 - aimLc.z)
	local d2 = len2d(x2 - aimLc.x, y2 - aimLc.z)
	local useOne = d1 < d2
	if r < ballDiameter then
		local m
		if y1 < 0 or y2 < 0 then
			m = if useOne then rotateSlope(slope1, false) else rotateSlope(slope2, true)
		else
			m = if useOne then rotateSlope(slope1, true) else rotateSlope(slope2, false)
		end
		local px, py = if useOne then x1 else x2, if useOne then y1 else y2
		local dist = len2d(px, py) * 2
		local y = math.sqrt((m * m * dist * dist) / (1 + (m * m)))
		return { x = y / m, y = 0, z = y }
	end
	return if useOne then { x = x1, y = 0, z = y1 } else { x = x2, y = 0, z = y2 }
end

-- soccer_world.cpp:L872-L938: karts of one team sorted by 2-D distance to the ball. [1] chases the ball, [2..] with
-- AI controllers can attack.
function SoccerAI.distanceMap(karts: { TeamKart }, ball: Ball, team: number): { TeamKart }
	local list: { TeamKart } = {}
	for _, k in karts do
		if k.team == team and not k.eliminated then
			table.insert(list, k)
		end
	end
	table.sort(list, function(a: TeamKart, b: TeamKart): boolean
		local da = len2d(a.pos.x - ball.pos.x, a.pos.z - ball.pos.z)
		local db = len2d(b.pos.x - ball.pos.x, b.pos.z - ball.pos.z)
		if da ~= db then
			return da < db
		end
		return a.id < b.id
	end)
	return list
end

function SoccerAI.ballChaser(map: { TeamKart }): string?
	return if map[1] ~= nil then map[1].id else nil
end

-- :L912-L938 getAttacker: the next-closest AI-driven kart
function SoccerAI.attacker(map: { TeamKart }): string?
	for i = 2, #map do
		if not map[i].isHuman then
			return map[i].id
		end
	end
	return nil
end

-- soccer_ai.cpp:L225-L300 determineBallAimingPosition
local function ballAimingPosition(
	mem: AIMemory,
	kart: KartSolver.KartState,
	ball: Ball,
	data: BallGoalData,
	oppTeam: number
): Vec3
	local aimPos = SoccerAI.aimPosition(data, oppTeam, false)
	local ballLc = frontLocal(kart, ball.pos)
	local aimLc = frontLocal(kart, aimPos)
	if len2d(aimLc.x, aimLc.z) > ArenaModeTuning.SOCCER_AI_PATH_DISTANCE then
		return aimPos
	end
	if mem.overtakeBall then
		local ot = overtakePosition(ballLc, aimLc, ball.radius * 2)
		if ot == nil then
			mem.overtakeBall = false
			return aimPos
		end
		return frontWorld(kart, ot)
	end
	-- the aim point is behind the ball while the ball is in front: overtake it, or wait
	if aimLc.z > 0 and aimLc.z > ballLc.z then
		if isOvertakable(ballLc) then
			mem.overtakeBall = true
			return aimPos
		end
		if ball.moving then
			mem.forceBrake = true
		end
		return aimPos
	end
	mem.chasingBall = true
	if aimLc.z < 0 and ballLc.z > 0 then
		return SoccerAI.aimPosition(data, oppTeam, true)
	end
	return aimPos
end

-- soccer_ai.cpp:L182-L222 findTarget. `myTeam` is this kart's team. Returns the target for ArenaAI and the
-- closest enemy for item use.
function SoccerAI.findTarget(
	ai: ArenaAI.State,
	mem: AIMemory,
	selfId: string,
	kart: KartSolver.KartState,
	myTeam: number,
	karts: { TeamKart },
	ball: Ball,
	data: BallGoalData,
	ctx: ArenaAI.Context
): (ArenaAI.Target?, ArenaAI.ClosestKart?)
	mem.forceBrake = false
	mem.chasingBall = false
	local oppTeam = if myTeam == ArenaModeTuning.TEAM_BLUE then ArenaModeTuning.TEAM_RED else ArenaModeTuning.TEAM_BLUE
	-- closest enemy by 2-D distance (never a teammate)
	local closest: TeamKart? = nil
	local bestD = 99999.9
	for _, k in karts do
		if k.id ~= selfId and k.team ~= myTeam and not k.eliminated then
			local d = len2d(k.pos.x - kart.pos.x, k.pos.z - kart.pos.z)
			if d <= bestD then
				closest, bestD = k, d
			end
		end
	end
	local closestInfo: ArenaAI.ClosestKart? = ctx.closest
	if closest ~= nil and closestInfo ~= nil then
		closestInfo = {
			pos = closest.pos,
			node = closest.node,
			invulnerable = closestInfo.invulnerable,
			hasSwatter = closestInfo.hasSwatter,
			squashed = closestInfo.squashed,
			speed = closestInfo.speed,
			distance = ArenaGraph.distance(ai.graph, ai.currentNode, closest.node),
		}
	end

	local myMap = SoccerAI.distanceMap(karts, ball, myTeam)
	if SoccerAI.ballChaser(myMap) == selfId then
		local point = ballAimingPosition(mem, kart, ball, data, oppTeam)
		return {
			point = point,
			node = ball.node,
			-- ignorePathFinding(): steer directly while overtaking or chasing (soccer_ai.hpp:L92-L93)
			ignorePath = mem.overtakeBall or mem.chasingBall,
			forceBrake = mem.forceBrake,
		},
			closestInfo
	end
	mem.overtakeBall = false

	if kart.heldPowerup == ItemTuning.POWERUP_NONE and kart.attachmentType ~= ItemTuning.ATTACHMENT_SWATTER then
		local p, n = ArenaAI.tryCollectItem(ai, kart, ctx, ai.targetNode)
		if p ~= nil then
			return { point = p, node = n }, closestInfo
		end
	elseif SoccerAI.attacker(myMap) == selfId then
		local oppChaser = SoccerAI.ballChaser(SoccerAI.distanceMap(karts, ball, oppTeam))
		for _, k in karts do
			if k.id == oppChaser then
				return { point = k.pos, node = k.node }, closestInfo
			end
		end
	end
	if closest ~= nil then
		return { point = closest.pos, node = closest.node }, closestInfo
	end
	return nil, closestInfo
end

return SoccerAI
