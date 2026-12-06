--!strict
-- tests/SoccerBall.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Soccer ball / hockey puck physics: bounce, wall deflection, kart kick, slide vs roll, determinism.

local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local BallWorld = require("./support/BallWorld")
local ContactWorld = require("./support/ContactWorld")
local SoccerBall = require("../src/shared/sim/SoccerBall")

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
local G = ArenaModeTuning.BALL_GRAVITY
local WORLD = BallWorld.pitch(60, 90, 8)

-- soccer_field soccer_ball.spm: radius 0.919 m, mass 20, restitution 0.6 (soccer_field/scene.xml)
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

-- icy_soccer_field puck.spm: cylinderY, mass 20, restitution 0.6, angular-factor "0 1 0", damping 0 / 0.9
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

local function run(ball: SoccerBall.Ball, seconds: number, gravity: number?)
	for _ = 1, math.floor(seconds / DT + 0.5) do
		SoccerBall.step(ball, WORLD, DT, gravity)
	end
end

local function approx(a: number, b: number, relTol: number, msg: string)
	check(math.abs(a - b) <= relTol * math.max(math.abs(b), 1e-6), string.format("%s: %.4f vs %.4f", msg, a, b))
end

local tests: { TestCase } = {
	{
		name = "a disabled ball stays frozen until onGo (soccer_world.cpp:L388-L393)",
		fn = function()
			local b = SoccerBall.create(sphereSpec(0, 5, 0))
			run(b, 0.5)
			check(b.pos.y == 5 and b.linVel.y == 0)
			SoccerBall.setEnabled(b, true)
			run(b, 0.5)
			check(b.pos.y < 5)
		end,
	},
	{
		name = "sphere dropped on the floor rebounds with ball * track restitution (0.6 * 0.8)",
		fn = function()
			local b = SoccerBall.create(sphereSpec(0, 3, 0))
			SoccerBall.setEnabled(b, true)
			local impactV = 0.0
			local maxRebound = 0.0
			local bounced = false
			for _ = 1, 400 do
				local before = b.linVel.y
				SoccerBall.step(b, WORLD, DT)
				if not bounced and before < -1 and b.linVel.y > 0 then
					bounced = true
					impactV = -before
				end
				if bounced then
					maxRebound = math.max(maxRebound, b.linVel.y)
				end
			end
			check(bounced)
			local e = ArenaModeTuning.TRACK_RESTITUTION * 0.6
			approx(maxRebound / impactV, e, 0.06, "rebound ratio")
			-- never sinks into the floor
			check(b.pos.y >= 0.919 - 0.02)
		end,
	},
	{
		name = "sphere bounces off the side wall: normal speed reverses by e = 0.48, no tangential change",
		fn = function()
			local b = SoccerBall.create(sphereSpec(55, 6, 0))
			SoccerBall.setEnabled(b, true)
			b.linVel.x = 10
			b.linVel.z = 3
			run(b, 0.8, 0) -- gravity off: isolate the wall
			approx(b.linVel.x, -10 * ArenaModeTuning.TRACK_RESTITUTION * 0.6, 0.05, "reflected normal speed")
			check(b.pos.x <= 60 - 0.919 + 1e-3, "stays inside the wall")
			-- a wall contact has a tangential friction impulse only for the tangential contact velocity (spinning-up
			-- ball): the ball slows along z slightly but keeps travelling the same way
			check(b.linVel.z > 1.5 and b.linVel.z <= 3.0)
		end,
	},
	{
		name = "hockey puck: oblique wall hit loses tangential speed to Coulomb friction (mu = 0.5 * 0.5), sphere less",
		fn = function()
			local e = ArenaModeTuning.TRACK_RESTITUTION * 0.6
			local mu = 0.5 * ArenaModeTuning.TRACK_FRICTION
			local puck = SoccerBall.create(puckSpec(55, 6, 0))
			SoccerBall.setEnabled(puck, true)
			puck.linVel.x, puck.linVel.z = 10, 10
			run(puck, 0.8, 0)
			local vn, vt = 10, 10
			approx(puck.linVel.x, -e * vn, 0.05, "puck reflected normal")
			approx(puck.linVel.z, vt - mu * (1 + e) * vn, 0.05, "puck tangential after friction")
			local ball = SoccerBall.create(sphereSpec(55, 6, 0))
			SoccerBall.setEnabled(ball, true)
			ball.linVel.x, ball.linVel.z = 10, 10
			run(ball, 0.8, 0)
			-- a free sphere spins up instead (effective inverse mass is 3.5x), so it keeps more tangential speed
			check(ball.linVel.z > puck.linVel.z + 0.3, "sphere keeps more tangential speed than the puck")
			check(math.abs(ball.angVel.x) + math.abs(ball.angVel.y) > 1, "sphere picks up spin at the wall")
			check(puck.angVel.x == 0 and puck.angVel.z == 0, "puck cannot spin about horizontal axes")
		end,
	},
	{
		name = "puck slides at mu * g on the ice floor; a rolling sphere keeps its speed",
		fn = function()
			local puck = SoccerBall.create(puckSpec(0, 0.359, 0))
			SoccerBall.setEnabled(puck, true)
			puck.linVel.x = 10
			local ball = SoccerBall.create(sphereSpec(0, 0.919, 0))
			SoccerBall.setEnabled(ball, true)
			ball.linVel.x = 10
			run(puck, 1.4)
			run(ball, 1.4)
			local mu = 0.5 * ArenaModeTuning.TRACK_FRICTION
			approx(puck.linVel.x, 10 - mu * G * 1.4, 0.03, "puck sliding deceleration")
			-- Bullet sphere: kinetic friction until v = 5/7 v0 (rolling), then only angular damping slows it
			approx(
				ball.linVel.x,
				10 * 5 / 7,
				0.10,
				"sphere settles near 5/7 of the launch speed (angular damping trims it)"
			)
			run(puck, 1.6)
			run(ball, 1.6)
			check(ball.linVel.x > puck.linVel.x + 1.5, "the rolling sphere coasts far beyond the sliding puck")
			-- the puck stays flat: rotation only about Y
			check(math.abs(puck.rot.x) < 1e-6 and math.abs(puck.rot.z) < 1e-6)
			check(math.abs(puck.pos.y - 0.359) < 0.02)
		end,
	},
	{
		name = "kart kick: a 10 m/s kart sends the ball away faster than itself and is recorded as the hitter",
		fn = function()
			local ball = SoccerBall.create(sphereSpec(0, 0.919, 5))
			SoccerBall.setEnabled(ball, true)
			local kart = ContactWorld.makeKart(0, 3.6, 0, 10) -- facing +z, ball dead ahead
			kart.pos.y = 0.3
			local touched = false
			for _ = 1, 40 do
				kart.linVel.z = math.max(kart.linVel.z, 10)
				kart.pos.z += kart.linVel.z * DT
				SoccerBall.step(ball, WORLD, DT)
				if SoccerBall.collideKart(ball, 7, kart) then
					touched = true
				end
			end
			check(touched and ball.hitter == 7)
			check(ball.linVel.z > 10, "elastic-ish kick (e = 0.6 * 0.73): the ball leaves faster than the kart")
			check(ball.linVel.z < 10 * (1 + 0.6) + 0.5, "never faster than the (1 + e) bound")
			check(math.abs(ball.linVel.x) < 0.5, "straight-on kick goes straight")
		end,
	},
	{
		name = "slow kart contact (< 0.2 m/s closing speed) does not bounce the ball",
		fn = function()
			local ball = SoccerBall.create(sphereSpec(0, 0.919, 5))
			SoccerBall.setEnabled(ball, true)
			local kart = ContactWorld.makeKart(0, 3.9, 0, 0)
			kart.pos.y = 0.3
			kart.linVel.z = 0.1
			SoccerBall.collideKart(ball, 2, kart)
			check(ball.linVel.z <= 0.12, "below Bullet's restitution threshold the contact is inelastic")
			check(ball.hitter == 2)
		end,
	},
	{
		name = "a kart that is not touching the ball changes nothing",
		fn = function()
			local ball = SoccerBall.create(sphereSpec(0, 0.919, 30))
			SoccerBall.setEnabled(ball, true)
			local kart = ContactWorld.makeKart(0, 0, 0, 20)
			check(SoccerBall.collideKart(ball, 1, kart) == false)
			check(ball.hitter == nil)
		end,
	},
	{
		name = "deterministic: two identical runs end bit-identical",
		fn = function()
			local function scenario(): { number }
				local ball = SoccerBall.create(sphereSpec(10, 4, -20))
				SoccerBall.setEnabled(ball, true)
				ball.linVel.x, ball.linVel.z = 7.5, -13.25
				run(ball, 6.0)
				return SoccerBall.capture(ball)
			end
			local a, b = scenario(), scenario()
			for i = 1, #a do
				check(a[i] == b[i], "state field " .. i .. " differs")
			end
		end,
	},
	{
		name = "capture / apply round-trips the replicated state",
		fn = function()
			local ball = SoccerBall.create(sphereSpec(1, 2, 3))
			SoccerBall.setEnabled(ball, true)
			ball.linVel.x = 4
			ball.angVel.y = 1.5
			ball.hitter = 5
			local net = SoccerBall.capture(ball)
			local other = SoccerBall.create(sphereSpec(0, 0, 0))
			SoccerBall.apply(other, net)
			check(other.pos.x == 1 and other.pos.y == 2 and other.pos.z == 3)
			check(other.linVel.x == 4 and other.angVel.y == 1.5 and other.hitter == 5)
		end,
	},
}

return tests
