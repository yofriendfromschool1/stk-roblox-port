--!strict
-- tests/FlyableBall.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Projectiles vs the soccer ball / hockey puck (physics.cpp:L342-L367, physical_object.cpp:L721-L748,
-- bowling.cpp:L155-L171, cake.cpp:L62-L76, plunger.cpp:L194-L243): a bowling ball or cake that reaches the ball is
-- destroyed and shoves it; a plunger hooks onto it; nothing passes through any more.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local BallWorld = require("./support/BallWorld")
local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local SoccerBall = require("../src/shared/sim/SoccerBall")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function near(a: number, b: number, tol: number, msg: string)
	check(math.abs(a - b) <= tol, string.format("%s: %.5f vs %.5f", msg, a, b))
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local WORLD = BallWorld.pitch(60, 90, 8)
local DT = FixedStep.FIXED_DT
-- stk_config.xml:L252 impulse-objects 500 on the 20 kg ball / puck: +25 m/s along world +Z
local DIRECT_DV = ItemTuning.EXPLOSION_IMPULSE_OBJECTS / 20

local function sphereSpec(x: number, y: number, z: number): SoccerBall.Spec
	return {
		id = "soccer_ball",
		shape = "sphere",
		mass = 20,
		friction = 0.5,
		restitution = 0.6,
		linearDamping = 0.0,
		angularDamping = 0.5,
		linearFactor = { x = 1, y = 1, z = 1 },
		angularFactor = { x = 1, y = 1, z = 1 },
		pos = { x = x, y = y, z = z },
		halfExtents = { x = 0.919, y = 0.919, z = 0.919 },
	}
end

local function puckSpec(x: number, y: number, z: number): SoccerBall.Spec
	return {
		id = "Puck",
		shape = "cylinderY",
		mass = 20,
		friction = 0.5,
		restitution = 0.6,
		linearDamping = 0.0,
		angularDamping = 0.9,
		linearFactor = { x = 1, y = 1, z = 1 },
		angularFactor = { x = 0, y = 1, z = 0 },
		pos = { x = x, y = y, z = z },
		halfExtents = { x = 0.894, y = 0.359, z = 0.896 },
	}
end

local function newOwner(): Flyable.KartProxy
	local profile = KartTuning.buildProfile("medium", "best")
	local shooter = KartSolver.createState(profile, { x = 0, y = 0.291, z = -30 }, 0)
	return KartSolver.makeFlyableProxy(1, shooter, 1, "best")
end

local function enabledBall(spec: SoccerBall.Spec): SoccerBall.Ball
	local ball = SoccerBall.create(spec)
	SoccerBall.setEnabled(ball, true)
	return ball
end

-- A proxy that records the hitter and routes explosions into the ball, like ArenaSession.flyableObjects.
local function objectFor(ball: SoccerBall.Ball, hits: { number }): Flyable.ObjectProxy
	return {
		pos = ball.pos,
		prevPos = ball.prevPos,
		radius = ball.radius,
		halfHeight = ball.halfHeight,
		isSphere = ball.isSphere,
		onHit = function(ownerId: number)
			table.insert(hits, ownerId)
		end,
		onExplosion = function(centre: any, directHit: boolean)
			SoccerBall.handleExplosion(ball, centre, directHit)
		end,
	}
end

local function fly(
	world: Flyable.FlyableWorldState,
	owner: Flyable.KartProxy,
	objects: { Flyable.ObjectProxy }?,
	ticks: number
)
	for t = 1, ticks do
		Flyable.step(world, { owner }, WORLD, DT, nil, t, objects)
	end
end

local function shootBowling(
	world: Flyable.FlyableWorldState,
	owner: Flyable.KartProxy,
	fromZ: number
): Flyable.FlyableEntry
	local bowl = Flyable.spawnBowling(world, owner, false)
	bowl.pos = { x = 0, y = ItemTuning.bowling.RADIUS, z = fromZ }
	bowl.vel = { x = 0, y = 0, z = 40 }
	return bowl
end

local function newSoccerSession(): ArenaSession.Session
	local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
	return ArenaSession.new({
		arena = arena,
		raceType = "SOCCER",
		difficulty = "hard",
		ids = { "a1", "a2" },
		humans = {},
		teams = { a1 = ArenaModeTuning.TEAM_BLUE, a2 = ArenaModeTuning.TEAM_RED },
		slots = { a1 = 0, a2 = 1 },
	})
end

local tests: { TestCase } = {
	{
		name = "control: without the ball a bowling ball rolls straight through the spot where it stands",
		fn = function()
			local ball = enabledBall(sphereSpec(0, 0.919, 0))
			local owner = newOwner()
			local world = Flyable.createWorld()
			shootBowling(world, owner, -6)
			fly(world, owner, nil, 40)
			check(#world.entries == 1 and world.entries[1].pos.z > 3, "passes through when no object is given")
			check(ball.linVel.z == 0, "and the ball is untouched")
		end,
	},
	{
		name = "bowling ball hits a resting soccer ball: destroyed, ball pushed +25 m/s along Z, owner is the hitter",
		fn = function()
			local ball = enabledBall(sphereSpec(0, 0.919, 0))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local hits: { number } = {}
			shootBowling(world, owner, -6)
			fly(world, owner, { objectFor(ball, hits) }, 40)
			check(#world.entries == 0, "the bowling ball explodes on the soccer ball")
			near(ball.linVel.z, DIRECT_DV, 1e-9, "direct hit impulse (0, 0, 500) / 20 kg")
			check(ball.linVel.x == 0 and ball.linVel.y == 0, "no other component")
			check(#hits == 1 and hits[1] == 1, "the owner is recorded as the ball hitter")
		end,
	},
	{
		name = "bowling ball hits the hockey puck: destroyed, puck pushed +25 m/s along Z",
		fn = function()
			local puck = enabledBall(puckSpec(0, 0.359, 0))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local hits: { number } = {}
			shootBowling(world, owner, -6)
			fly(world, owner, { objectFor(puck, hits) }, 40)
			check(#world.entries == 0, "the bowling ball explodes on the puck")
			near(puck.linVel.z, DIRECT_DV, 1e-9, "direct hit impulse")
			check(#hits == 1, "hitter recorded")
		end,
	},
	{
		name = "the direct push is always +Z: a bowling ball coming from +Z still sends the puck toward +Z",
		fn = function()
			local puck = enabledBall(puckSpec(0, 0.359, 0))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local bowl = Flyable.spawnBowling(world, owner, false)
			bowl.pos = { x = 0, y = ItemTuning.bowling.RADIUS, z = 6 }
			bowl.vel = { x = 0, y = 0, z = -40 }
			fly(world, owner, { objectFor(puck, {}) }, 40)
			check(#world.entries == 0, "hit")
			near(puck.linVel.z, DIRECT_DV, 1e-9, "physical_object.cpp:L724-L727 ignores the hit direction")
		end,
	},
	{
		name = "a fast bowling ball cannot tunnel through the thin puck (swept test)",
		fn = function()
			local puck = enabledBall(puckSpec(0, 0.359, 0))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local bowl = Flyable.spawnBowling(world, owner, false)
			bowl.pos = { x = 0, y = ItemTuning.bowling.RADIUS, z = -2.5 }
			bowl.vel = { x = 0, y = 0, z = 400 } -- 3.3 m per tick: starts before the puck, ends beyond it
			fly(world, owner, { objectFor(puck, {}) }, 3)
			check(#world.entries == 0 and puck.linVel.z > 20, "the puck was hit, not skipped")
		end,
	},
	{
		name = "a bowling ball that misses (passes beside the puck) is untouched and the puck stays still",
		fn = function()
			local puck = enabledBall(puckSpec(0, 0.359, 0))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local bowl = shootBowling(world, owner, -6)
			bowl.pos.x = 3.0
			fly(world, owner, { objectFor(puck, {}) }, 40)
			check(#world.entries == 1, "still rolling")
			check(puck.linVel.z == 0, "puck not pushed")
		end,
	},
	{
		name = "cake hits the ball: destroyed, direct impulse applied",
		fn = function()
			local ball = enabledBall(sphereSpec(0, 0.919, 10))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local hits: { number } = {}
			local cake = Flyable.spawnCake(world, owner, { owner }, false)
			cake.pos = { x = 0, y = 0.8, z = 8.0 }
			cake.vel = { x = 0, y = 0, z = 50 }
			cake.gravity = 0
			fly(world, owner, { objectFor(ball, hits) }, 6)
			check(#world.entries == 0, "the cake explodes on the ball")
			near(ball.linVel.z, DIRECT_DV, 1e-9, "direct hit impulse")
			check(#hits == 1, "hitter recorded")
		end,
	},
	{
		name = "a cake exploding on the ground 5 m away pushes the ball away from the blast (impulse * diff / len^2)",
		fn = function()
			local ball = enabledBall(sphereSpec(0, 0.919, 0))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local hits: { number } = {}
			local cake = Flyable.spawnCake(world, owner, { owner }, false)
			cake.pos = { x = 5, y = 0.6, z = 0 }
			cake.vel = { x = 0, y = -30, z = 0 }
			fly(world, owner, { objectFor(ball, hits) }, 6)
			check(#world.entries == 0, "the cake exploded on the floor")
			local dx, dy = -5, 0.919 - cake.pos.y
			local len2 = dx * dx + dy * dy
			near(ball.linVel.x, dx * 500 / len2 / 20, 0.6, "pushed away from the blast along -X")
			check(ball.linVel.x < -3, "clearly moved")
			check(#hits == 0, "an indirect blast does not make the owner the hitter")
		end,
	},
	{
		name = "plunger hooks the ball: the band anchors at the ball's origin, the ball is not pushed, owner is the hitter",
		fn = function()
			local ball = enabledBall(sphereSpec(0, 0.919, 10))
			local owner = newOwner()
			local world = Flyable.createWorld()
			local hits: { number } = {}
			local plunger = Flyable.spawnPlunger(world, owner, { owner }, false, false)
			plunger.pos = { x = 0, y = 0.9, z = 7.0 }
			plunger.vel = { x = 0, y = 0, z = 35 }
			plunger.gravity = 0
			fly(world, owner, { objectFor(ball, hits) }, 12)
			check(plunger.movedToInfinity, "the plunger is spent")
			check(plunger.bandState == 3, "rubber band attached to a fixed point (RB_TO_TRACK)")
			near(plunger.bandAnchorPos.z, ball.pos.z, 1e-9, "anchored at the ball origin (plunger.cpp:L226-L229)")
			check(ball.linVel.z == 0 and ball.linVel.x == 0, "a plunger does not push the ball")
			check(#hits == 1, "hitter recorded")
		end,
	},
	{
		name = "integration: ArenaSession.flyableObjects wires the real puck, the hitter and the soccer match state",
		fn = function()
			local sess = newSoccerSession()
			local puck = sess.ball :: SoccerBall.Ball
			SoccerBall.setEnabled(puck, true)
			SoccerBall.reset(puck)
			puck.pos = { x = 0, y = 0.359, z = 0 }
			puck.prevPos = { x = 0, y = 0.359, z = 0 }
			local owner = newOwner()
			local world = Flyable.createWorld()
			local function sidOf(kartId: number): string?
				return if kartId == 1 then "a1" else nil
			end
			shootBowling(world, owner, -6)
			for t = 1, 40 do
				Flyable.step(world, { owner }, WORLD, DT, nil, t, ArenaSession.flyableObjects(sess, sidOf))
			end
			check(#world.entries == 0, "bowling ball destroyed on the real puck")
			near(puck.linVel.z, DIRECT_DV, 1e-9, "puck pushed")
			check((sess.soccer :: any).ballHitter == "a1", "SoccerWorld records the shooter as the ball hitter")
			check(puck.hitter == sess.index["a1"], "the ball stores the shooter's world kart id")
		end,
	},
	{
		name = "integration: a disabled ball (goal phase) cannot be hit",
		fn = function()
			local sess = newSoccerSession()
			local puck = sess.ball :: SoccerBall.Ball
			puck.pos = { x = 0, y = 0.359, z = 0 }
			puck.prevPos = { x = 0, y = 0.359, z = 0 }
			SoccerBall.setEnabled(puck, false)
			local owner = newOwner()
			local world = Flyable.createWorld()
			shootBowling(world, owner, -6)
			for t = 1, 40 do
				Flyable.step(
					world,
					{ owner },
					WORLD,
					DT,
					nil,
					t,
					ArenaSession.flyableObjects(sess, function()
						return "a1"
					end)
				)
			end
			check(#world.entries == 1 and world.entries[1].pos.z > 3, "passes through a disabled puck")
			check(puck.linVel.z == 0, "not pushed")
		end,
	},
}

return tests
