--!strict
-- tests/ArenaAI.spec.luau
-- Arena navmesh AI: drives a real KartSolver kart across a navmesh with no driveline, reverses out of a dead end,
-- picks battle targets, and aims at a ball (soccer overtaking tangent, ball chaser / attacker roles).

local ArenaAI = require("../src/shared/ai/ArenaAI")
local ArenaFixtures = require("./support/ArenaFixtures")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local BattleAI = require("../src/shared/ai/BattleAI")
local ContactWorld = require("./support/ContactWorld")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local SoccerAI = require("../src/shared/ai/SoccerAI")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local DT = 1 / ArenaModeTuning.TICKS_PER_SECOND
local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE

local function newKart(x: number, z: number, yaw: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	local k = KartSolver.createState(prof, { x = x, y = 0.30, z = z }, yaw)
	return k
end

local function drive(
	ai: ArenaAI.State,
	kart: KartSolver.KartState,
	seconds: number,
	target: ArenaAI.Target?,
	ctx: ArenaAI.Context?
): number
	local rescues = 0
	for _ = 1, seconds / DT do
		local input, rescue = ArenaAI.computeInput(ai, kart, DT, target, ctx or {})
		if rescue then
			rescues += 1
		end
		KartSolver.step(kart, input, ContactWorld.query, DT)
	end
	return rescues
end

local function dist2d(a: { x: number, z: number }, b: { x: number, z: number }): number
	return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local tests: { TestCase } = {
	{
		name = "ArenaAI drives to a target across an open navmesh with no driveline",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(14, 14, 8, nil))
			local ai = ArenaAI.create(g, "hard")
			local kart = newKart(20, 20, 0)
			local target = { x = 90, y = 0, z = 90 }
			local node = ArenaGraph.findRoadSector(g, target, nil, nil, true)
			for _ = 1, 25 / DT do
				local input = ArenaAI.computeInput(ai, kart, DT, { point = target, node = node }, {})
				KartSolver.step(kart, input, ContactWorld.query, DT)
				if dist2d(kart.pos, target) < 6 then
					break
				end
			end
			check(dist2d(kart.pos, target) < 12, "kart reached the far corner, at " .. kart.pos.x .. "," .. kart.pos.z)
			check(ai.currentNode ~= nil)
		end,
	},
	{
		name = "ArenaAI goes around a wall using the shortest navmesh path",
		fn = function()
			-- 12 x 12 cells of 8 m, wall across the middle with one gap at the far right
			local blocked: { [string]: boolean } = {}
			for c = 0, 9 do
				blocked[c .. ",6"] = true
			end
			local g = ArenaGraph.new(ArenaFixtures.grid(12, 12, 8, blocked))
			local ai = ArenaAI.create(g, "hard")
			local kart = newKart(20, 20, 0)
			local target = { x = 20, y = 0, z = 80 }
			local node = ArenaGraph.findRoadSector(g, target, nil, nil, true)
			local maxX = 0.0
			for _ = 1, 40 / DT do
				local input = ArenaAI.computeInput(ai, kart, DT, { point = target, node = node }, {})
				KartSolver.step(kart, input, ContactWorld.query, DT)
				maxX = math.max(maxX, kart.pos.x)
				if dist2d(kart.pos, target) < 6 then
					break
				end
			end
			check(maxX > 70, "the AI detoured through the gap on the right (max x " .. maxX .. ")")
			check(dist2d(kart.pos, target) < 15, "and came back to the target")
		end,
	},
	{
		name = "ArenaAI reverses (U-turn) when the target is behind the kart, then drives to it",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(12, 12, 8, nil))
			local ai = ArenaAI.create(g, "hard")
			local kart = newKart(48, 48, 0) -- facing +z
			local target = { x = 48, y = 0, z = 14 } -- straight behind
			local node = ArenaGraph.findRoadSector(g, target, nil, nil, true)
			local sawUturn = false
			for _ = 1, 20 / DT do
				local input = ArenaAI.computeInput(ai, kart, DT, { point = target, node = node }, {})
				sawUturn = sawUturn or ai.isUturn
				KartSolver.step(kart, input, ContactWorld.query, DT)
				if dist2d(kart.pos, target) < 6 then
					break
				end
			end
			check(sawUturn, "a U-turn was started")
			check(dist2d(kart.pos, target) < 14)
		end,
	},
	{
		name = "ArenaAI asks for a rescue after 5 s off the navmesh, and a kart that is stuck brakes for 1 s then retries",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(4, 4, 8, nil))
			local ai = ArenaAI.create(g, "hard")
			local kart = newKart(200, 200, 0) -- far outside every quad
			local rescues = drive(ai, kart, 5.2, { point = { x = 10, y = 0, z = 10 }, node = 1 }, {})
			check(rescues == 1, "exactly one rescue request in 5.2 s, got " .. rescues)
			-- stuck: parked on one node (speed 0) for 1.5 s flips isStuck
			local ai2 = ArenaAI.create(g, "hard")
			local still = newKart(4, 4, 0)
			still.maxSpeedState.currentMaxSpeed = 0
			local sawStuck = false
			for _ = 1, 2.0 / DT do
				ArenaAI.computeInput(ai2, still, DT, { point = { x = 28, y = 0, z = 28 }, node = 16 }, {})
				sawStuck = sawStuck or ai2.isStuck
			end
			check(sawStuck, "AI recognised it was stuck on a single node")
		end,
	},
	{
		name = "ArenaAI rescues a bot that has somewhere to go but makes no progress for 6 s, not one standing on purpose",
		fn = function()
			local graph = ArenaGraph.new(ArenaFixtures.grid(10, 10, 8, nil))
			local ai = ArenaAI.create(graph, "hard")
			local kart = newKart(40, 40, 0) -- never stepped: wedged
			local target: ArenaAI.Target = { point = { x = 40, y = 0.3, z = 60 }, node = 7 }
			local function run(seconds: number, t: ArenaAI.Target?): number
				local rescues = 0
				for _ = 1, seconds / DT do
					local _, rescue = ArenaAI.computeInput(ai, kart, DT, t, {})
					if rescue then
						rescues += 1
					end
				end
				return rescues
			end
			check(run(20, nil) == 0, "no target, no rescue")
			check(run(20, { point = target.point, node = 7, forceBrake = true }) == 0, "braking on purpose")
			check(run(5.9, target) == 0, "not yet")
			check(run(0.2, target) == 1, "rescued after 6 s")
			check(ai.skipNode == 7, "the unreachable target is remembered")
			local ctx: ArenaAI.Context = {
				items = {
					{ node = 7, pos = { x = 0, y = 0.3, z = 20 }, available = true, negative = false, nitro = false },
					{ node = 9, pos = { x = 9, y = 0.3, z = 9 }, available = true, negative = false, nitro = false },
				},
			}
			local _, node = ArenaAI.tryCollectItem(ai, kart, ctx, 7)
			check(node == 9, "and not picked again, got " .. tostring(node))
		end,
	},
	{
		name = "ArenaAI does nothing during the start countdown or a kart animation",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(4, 4, 8, nil))
			local ai = ArenaAI.create(g, "hard")
			local kart = newKart(10, 10, 0)
			local input = ArenaAI.computeInput(
				ai,
				kart,
				DT,
				{ point = { x = 28, y = 0, z = 28 }, node = 16 },
				{ waiting = true }
			)
			check(input.accel == 0 and not input.brake)
			local anim = ArenaAI.computeInput(
				ai,
				kart,
				DT,
				{ point = { x = 28, y = 0, z = 28 }, node = 16 },
				{ animating = true }
			)
			check(anim.accel == 0 and not anim.fire)
		end,
	},
	{
		name = "ArenaAI fires a cake only inside 25 m of a non-invulnerable closest kart (arena_ai.cpp:L486-L503)",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(10, 10, 8, nil))
			local kart = newKart(10, 10, 0)
			kart.heldPowerup = ItemTuning.POWERUP_CAKE
			kart.heldPowerupCount = 1
			local ai = ArenaAI.create(g, "hard")
			ai.timeSinceLastShot = 5
			local near = {
				pos = { x = 10, y = 0, z = 30 },
				node = 1,
				invulnerable = false,
				hasSwatter = false,
				squashed = false,
				speed = 5,
				distance = 20,
			}
			local input = ArenaAI.computeInput(ai, kart, DT, { point = near.pos, node = 1 }, { closest = near })
			check(input.fire, "20 m * 0.8 = 16 m < 25 m")
			local ai2 = ArenaAI.create(g, "hard")
			ai2.timeSinceLastShot = 5
			local far = {
				pos = near.pos,
				node = 1,
				invulnerable = false,
				hasSwatter = false,
				squashed = false,
				speed = 5,
				distance = 60,
			}
			check(not ArenaAI.computeInput(ai2, kart, DT, { point = far.pos, node = 1 }, { closest = far }).fire)
			local ai3 = ArenaAI.create(g, "hard")
			ai3.timeSinceLastShot = 5
			local inv = {
				pos = near.pos,
				node = 1,
				invulnerable = true,
				hasSwatter = false,
				squashed = false,
				speed = 5,
				distance = 20,
			}
			check(not ArenaAI.computeInput(ai3, kart, DT, { point = inv.pos, node = 1 }, { closest = inv }).fire)
		end,
	},
	{
		name = "BattleAI collects an item while empty-handed and hunts the closest kart otherwise (battle_ai.cpp:L139-L181)",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(10, 10, 8, nil))
			local ai = ArenaAI.create(g, "hard")
			ai.currentNode = 1
			local kart = newKart(4, 4, 0)
			local others: { BattleAI.Other } = {
				{ id = "far", pos = { x = 76, y = 0, z = 76 }, node = 100, isHuman = true, eliminated = false },
				{ id = "near", pos = { x = 20, y = 0, z = 20 }, node = 13, isHuman = true, eliminated = false },
				{ id = "dead", pos = { x = 6, y = 0, z = 6 }, node = 1, isHuman = true, eliminated = true },
			}
			local items: { ArenaAI.ItemSpot } = {
				{ node = 45, pos = { x = 36, y = 0, z = 36 }, available = true, negative = false, nitro = false },
				{ node = 88, pos = { x = 60, y = 0, z = 70 }, available = true, negative = true, nitro = false },
			}
			local ctx: ArenaAI.Context = {
				items = items,
				closest = {
					pos = others[2].pos,
					node = 13,
					invulnerable = false,
					hasSwatter = false,
					squashed = false,
					speed = 0,
					distance = 1,
				},
			}
			local t = BattleAI.findTarget(ai, "me", kart.pos, others, ctx, {}, kart)
			check(t ~= nil and t.node == 45, "no powerup: go for the (positive) item, not the banana")
			kart.heldPowerup = ItemTuning.POWERUP_CAKE
			local t2 = BattleAI.findTarget(ai, "me", kart.pos, others, ctx, {}, kart)
			check(t2 ~= nil and t2.node == 13, "holding a powerup: hunt the closest alive kart")
			-- supertux (best) only hunts human players; an AI-only target set yields no target
			local best = ArenaAI.create(g, "best")
			best.currentNode = 1
			local aiOnly: { BattleAI.Other } =
				{ { id = "bot", pos = { x = 20, y = 0, z = 20 }, node = 13, isHuman = false, eliminated = false } }
			local t3 = BattleAI.findTarget(best, "me", kart.pos, aiOnly, ctx, {}, kart)
			check(t3 == nil)
		end,
	},
	{
		name = "BattleAI chases a spawned spare tire only when low on lives (easy/medium: 1 life; hard/best: not 3)",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(10, 10, 8, nil))
			local kart = newKart(4, 4, 0)
			kart.heldPowerup = ItemTuning.POWERUP_CAKE
			local others: { BattleAI.Other } =
				{ { id = "e", pos = { x = 20, y = 0, z = 20 }, node = 13, isHuman = true, eliminated = false } }
			local tires: { BattleAI.Other } = {
				{
					id = "sta1",
					pos = { x = 70, y = 0, z = 70 },
					node = 100,
					isHuman = false,
					eliminated = false,
					isSpareTire = true,
				},
			}
			local ctx: ArenaAI.Context = {}
			local medium = ArenaAI.create(g, "medium")
			medium.currentNode = 1
			check(
				(
					BattleAI.findTarget(
						medium,
						"me",
						kart.pos,
						others,
						ctx,
						{ lives = 2, tires = tires },
						kart
					) :: ArenaAI.Target
				).node == 13
			)
			check(
				(
					BattleAI.findTarget(
						medium,
						"me",
						kart.pos,
						others,
						ctx,
						{ lives = 1, tires = tires },
						kart
					) :: ArenaAI.Target
				).node == 100
			)
			local hard = ArenaAI.create(g, "hard")
			hard.currentNode = 1
			check(
				(
					BattleAI.findTarget(
						hard,
						"me",
						kart.pos,
						others,
						ctx,
						{ lives = 2, tires = tires },
						kart
					) :: ArenaAI.Target
				).node == 100
			)
			check(
				(
					BattleAI.findTarget(
						hard,
						"me",
						kart.pos,
						others,
						ctx,
						{ lives = 3, tires = tires },
						kart
					) :: ArenaAI.Target
				).node == 13
			)
		end,
	},
	{
		name = "SoccerAI: roles. the closest kart to the ball chases it, the next closest AI attacks, humans never attack",
		fn = function()
			local ball: SoccerAI.Ball =
				{ pos = { x = 0, y = 0.9, z = 0 }, heading = 0, radius = 0.919, moving = false, node = nil }
			local karts: { SoccerAI.TeamKart } = {
				{ id = "r1", pos = { x = 3, y = 0, z = 0 }, team = RED, isHuman = false, eliminated = false },
				{ id = "r2", pos = { x = 9, y = 0, z = 0 }, team = RED, isHuman = true, eliminated = false },
				{ id = "r3", pos = { x = 15, y = 0, z = 0 }, team = RED, isHuman = false, eliminated = false },
				{ id = "b1", pos = { x = -4, y = 0, z = 0 }, team = BLUE, isHuman = false, eliminated = false },
			}
			local red = SoccerAI.distanceMap(karts, ball, RED)
			check(SoccerAI.ballChaser(red) == "r1")
			check(SoccerAI.attacker(red) == "r3", "r2 is a human: skipped (soccer_world.cpp:L912-L938)")
			check(SoccerAI.attacker(SoccerAI.distanceMap(karts, ball, BLUE)) == nil, "a lone blue kart has no attacker")
		end,
	},
	{
		name = "SoccerAI: aim point is 2 r behind a ball that is already heading for the goal, else on the goal line through the ball",
		fn = function()
			local redGoal = { p1 = { x = -10, y = 0, z = -60 }, p2 = { x = 10, y = 0, z = -60 }, firstGoal = false }
			local blueGoal = { p1 = { x = 10, y = 0, z = 60 }, p2 = { x = -10, y = 0, z = 60 }, firstGoal = true }
			-- ball at the center rolling toward +z (heading 0): the blue goal is straight ahead -> approaching
			local ball: SoccerAI.Ball =
				{ pos = { x = 0, y = 0.9, z = 0 }, heading = 0, radius = 1, moving = true, node = nil }
			local data = SoccerAI.ballGoalData(ball, redGoal, blueGoal)
			local aim = SoccerAI.aimPosition(data, BLUE, false)
			check(math.abs(aim.x) < 1e-6 and math.abs(aim.z - -2) < 1e-6, "2 r behind the ball along its heading")
			local rev = SoccerAI.aimPosition(data, BLUE, true)
			check(math.abs(rev.z - 2) < 1e-6, "reverse: 2 r in front")
			-- ball off to the side and not heading at the goal: aim is behind it on the ball -> goal line
			local side: SoccerAI.Ball =
				{ pos = { x = 30, y = 0.9, z = 0 }, heading = math.pi / 2, radius = 1, moving = true, node = nil }
			local d2 = SoccerAI.ballGoalData(side, redGoal, blueGoal)
			local a2 = SoccerAI.aimPosition(d2, BLUE, false)
			local toGoalX, toGoalZ = 0 - side.pos.x, 60 - side.pos.z
			local len = math.sqrt(toGoalX ^ 2 + toGoalZ ^ 2)
			local backX, backZ = side.pos.x - a2.x, side.pos.z - a2.z
			local backLen = math.sqrt(backX ^ 2 + backZ ^ 2)
			-- soccer_world.cpp:L214-L217: y = sqrt(m^2 * 2r / (1 + m^2)) puts the point sqrt(2 r) from the ball (the
			-- comment says 2 r; the code is what ships, so that is what is ported)
			check(
				math.abs(backLen - math.sqrt(2 * side.radius)) < 0.02,
				"aim point is sqrt(2 r) from the ball (" .. backLen .. ")"
			)
			-- the aim point lies on the far side of the ball from the goal: pushing from there drives the ball at the goal
			local dot = (backX * toGoalX + backZ * toGoalZ) / (backLen * len)
			check(dot > 0.9, "ball is between the aim point and the goal (dot " .. dot .. ")")
		end,
	},
	{
		name = "SoccerAI: the ball chaser aims at a point behind the ball; with the ball ahead it overtakes on a tangent",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(14, 14, 8, nil))
			local redGoal = { p1 = { x = 42, y = 0, z = 5 }, p2 = { x = 70, y = 0, z = 5 }, firstGoal = false }
			local blueGoal = { p1 = { x = 70, y = 0, z = 107 }, p2 = { x = 42, y = 0, z = 107 }, firstGoal = true }
			local ball: SoccerAI.Ball = {
				pos = { x = 56, y = 0.9, z = 56 },
				heading = 0,
				radius = 0.919,
				moving = false,
				node = ArenaGraph.findRoadSector(g, { x = 56, y = 0, z = 56 }, nil, nil, true),
			}
			local data = SoccerAI.ballGoalData(ball, redGoal, blueGoal)
			-- kart just behind the ball, facing +z toward the blue goal: chasing, drives straight at the aim point
			local kart = newKart(56, 50, 0)
			local ai = ArenaAI.create(g, "hard")
			ai.currentNode = ArenaGraph.findRoadSector(g, kart.pos, nil, nil, true)
			local mem = SoccerAI.newMemory()
			local karts: { SoccerAI.TeamKart } = {
				{ id = "me", pos = kart.pos, team = RED, isHuman = false, eliminated = false, node = ai.currentNode },
			}
			local target = SoccerAI.findTarget(ai, mem, "me", kart, RED, karts, ball, data, {}) :: ArenaAI.Target
			check(target ~= nil)
			check(target.point.z < ball.pos.z, "aim point is on the kart's side of the ball")
			check(mem.chasingBall and target.ignorePath == true, "close and lined up: steer straight at it")
			-- kart on the goal side of the ball, facing it: the aim point lies behind the ball, so it overtakes
			local facing = newKart(56, 62, math.pi)
			local ai2 = ArenaAI.create(g, "hard")
			ai2.currentNode = ArenaGraph.findRoadSector(g, facing.pos, nil, nil, true)
			local mem2 = SoccerAI.newMemory()
			local karts2: { SoccerAI.TeamKart } = {
				{
					id = "me",
					pos = facing.pos,
					team = RED,
					isHuman = false,
					eliminated = false,
					node = ai2.currentNode,
				},
			}
			SoccerAI.findTarget(ai2, mem2, "me", facing, RED, karts2, ball, data, {})
			check(mem2.overtakeBall, "the ball is between the kart and its aim point: overtake it")
			local t2 = SoccerAI.findTarget(ai2, mem2, "me", facing, RED, karts2, ball, data, {}) :: ArenaAI.Target
			check(t2 ~= nil and t2.ignorePath == true)
			check(
				math.abs(t2.point.x - ball.pos.x) > 0.3,
				"the overtake point swings wide of the ball (x " .. t2.point.x .. ")"
			)
		end,
	},
}

return tests
