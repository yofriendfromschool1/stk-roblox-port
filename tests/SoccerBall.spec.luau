--!strict
-- tests/SoccerBall.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Soccer ball / hockey puck physics: bounce, wall deflection, kart kick, slide vs roll, determinism.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local BallWorld = require("./support/BallWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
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

-- The pitch with a raised right half: a floor that steps up by `step` metres at x = 0 (tile seam).
local function steppedFloor(step: number): KartSolver.WorldQuery
	local base = BallWorld.pitch(60, 90, 8)
	return {
		raycast = function(origin: any, dir: any, length: number): any
			local best: any = base.raycast(origin, dir, length)
			if dir.y < -1e-9 then
				local t = (step - origin.y) / dir.y
				if t >= 0 and t <= length then
					local hx = origin.x + dir.x * t
					if hx >= 0 and hx <= 60 and (best == nil or t < best.distance) then
						return {
							distance = t,
							point = { x = hx, y = step, z = origin.z + dir.z * t },
							normal = { x = 0, y = 1, z = 0 },
							materialName = "road.jpg",
						}
					end
				end
			end
			return best
		end,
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
		name = "per-track restitution drives the bounce: xr_soccer rebounds like oasis (0.6), lasdunassoccer (0.3) lower",
		fn = function()
			-- the scene.xml restitution of each sphere field flows through ArenaData into the 120 Hz solver
			local function reboundSpeed(trackId: string): (number, number)
				local arena = ArenaData.get(trackId)
				check(arena ~= nil and arena.ball ~= nil, trackId .. " has a ball")
				local spec: any = table.clone((arena :: any).ball)
				spec.pos = { x = 0, y = 3, z = 0 }
				local b = SoccerBall.create(spec)
				SoccerBall.setEnabled(b, true)
				local impactV, rebound, bounced = 0.0, 0.0, false
				for _ = 1, 400 do
					local before = b.linVel.y
					SoccerBall.step(b, WORLD, DT)
					if not bounced and before < -1 and b.linVel.y > 0 then
						bounced = true
						impactV = -before
					end
					if bounced then
						rebound = math.max(rebound, b.linVel.y)
					end
				end
				check(bounced, trackId .. " bounces")
				return rebound / impactV, spec.restitution
			end
			local xr, xrRest = reboundSpeed("xr_soccer")
			local oasis, oasisRest = reboundSpeed("oasis")
			local dunas, dunasRest = reboundSpeed("lasdunassoccer")
			-- STK 1.5 rev 18627 stk-assets/tracks/xr_soccer/scene.xml:L5, oasis/scene.xml:L18, lasdunassoccer/scene.xml:L12
			check(xrRest == 0.6 and oasisRest == 0.6 and dunasRest == 0.3, "exported restitutions")
			approx(xr, oasis, 0.01, "xr_soccer rebounds like oasis")
			check(
				xr > dunas * 1.5,
				string.format("xr_soccer %.3f must clearly out-bounce lasdunassoccer %.3f", xr, dunas)
			)
		end,
	},
	{
		name = "xr_soccer ball carries its own mesh, texture and green glow; stock soccer balls and the puck do not",
		fn = function()
			local xr: any = (ArenaData.get("xr_soccer") :: any).ball
			check(xr.visual ~= nil and xr.visual.meshId == "rbxassetid://134892108288272", "own mesh")
			check(xr.visual.textureId == "rbxassetid://105820366213831", "own texture")
			check(xr.glow ~= nil and xr.glow[1] == 18 and xr.glow[2] == 255 and xr.glow[3] == 0, "glow 18 255 0")
			for _, id in { "oasis", "lasdunassoccer", "icy_soccer_field", "hole_drop" } do
				local ball: any = (ArenaData.get(id) :: any).ball
				check(ball.visual == nil and ball.glow == nil, id .. " keeps the stock look")
			end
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
			-- Coulomb limit mu * (1 + e) * vn = 3.7 m/s, but the rim contact's effective inverse mass includes the puck's
			-- yaw inertia (m^-1 + r^2 / (m r^2 / 2) = 3 m^-1), so the contact sticks first: dv = vt / 3 = 3.33 m/s
			-- (Bullet's friction row uses the same jacobian) and the puck leaves spinning about Y.
			local coulomb = mu * (1 + e) * vn
			local grip = vt / 3
			approx(puck.linVel.z, vt - math.min(coulomb, grip), 0.05, "puck tangential after friction")
			check(math.abs(puck.angVel.y) > 1.5, "puck picks up yaw spin from the wall friction")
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
		name = "puck glides over a floor seam without snagging: friction only, flat, no hop",
		fn = function()
			-- two almost coplanar tiles: the right one sits 3 mm higher (a triangle-mesh seam on the ice)
			local seam = steppedFloor(0.003)
			local mu = 0.5 * ArenaModeTuning.TRACK_FRICTION
			local puck = SoccerBall.create(puckSpec(-10, 0.359, 0))
			SoccerBall.setEnabled(puck, true)
			puck.linVel.x = 12
			local maxLift, minSpeed = 0.0, math.huge
			for _ = 1, math.floor(2.0 / DT + 0.5) do
				SoccerBall.step(puck, seam, DT)
				maxLift = math.max(maxLift, math.abs(puck.pos.y - 0.359))
				minSpeed = math.min(minSpeed, puck.linVel.x)
			end
			check(puck.pos.x > 0, "the puck crossed the seam, x = " .. puck.pos.x)
			approx(puck.linVel.x, 12 - mu * G * 2.0, 0.05, "speed after the seam is the plain friction slow-down")
			check(minSpeed > 12 - mu * G * 2.0 - 0.3, "the seam never stole speed")
			check(maxLift < 0.01, "no hop over a 3 mm seam, lift = " .. maxLift)
			check(math.abs(puck.linVel.z) < 1e-6, "no sideways kick")
			check(math.abs(puck.rot.x) < 1e-6 and math.abs(puck.rot.z) < 1e-6, "stays flat")
			check(puck.onGround, "still resting on the ice")
		end,
	},
	{
		name = "puck rebounds out of a corner cleanly: stays flat, stays inside the walls, ends moving away",
		fn = function()
			local puck = SoccerBall.create(puckSpec(52, 0.359, 80))
			SoccerBall.setEnabled(puck, true)
			puck.linVel.x, puck.linVel.z = 12, 14
			local lift = 0.0
			for _ = 1, math.floor(1.5 / DT + 0.5) do
				SoccerBall.step(puck, WORLD, DT)
				lift = math.max(lift, math.abs(puck.pos.y - 0.359))
				check(puck.pos.x <= 60 + 0.01 and puck.pos.z <= 90 + 0.01, "centre never leaves the pitch")
			end
			check(puck.linVel.x < 0 and puck.linVel.z < 0, "leaves the corner moving away from both walls")
			check(lift < 0.01, "stays on the ice, lift = " .. lift)
			check(puck.angVel.x == 0 and puck.angVel.z == 0, "only yaw spin")
			check(math.abs(puck.rot.x) < 1e-6 and math.abs(puck.rot.z) < 1e-6, "never tips onto its edge")
		end,
	},
	{
		name = "explosions push the ball forward on direct hit with impactVel, else away from the centre",
		fn = function()
			local puck = SoccerBall.create(puckSpec(0, 0.359, 0))
			SoccerBall.setEnabled(puck, true)
			SoccerBall.handleExplosion(puck, { x = 0, y = 0.359, z = 1.3 }, true, { x = 0, y = 0, z = -40 })
			-- direct hit from +Z moving toward -Z: launches -25 m/s along -Z, never backwards
			approx(puck.linVel.z, -25, 1e-6, "direct hit dv along -Z")
			check(puck.linVel.x == 0 and puck.linVel.y == 0, "direct hit has no other component")

			local puckFallback = SoccerBall.create(puckSpec(0, 0.359, 0))
			SoccerBall.setEnabled(puckFallback, true)
			SoccerBall.handleExplosion(puckFallback, { x = 0, y = 0, z = -1 }, true)
			approx(puckFallback.linVel.z, 25, 1e-6, "direct hit fallback along hit normal +Z")

			local ball = SoccerBall.create(sphereSpec(0, 0.919, 0))
			SoccerBall.setEnabled(ball, true)
			SoccerBall.handleExplosion(ball, { x = -10, y = 0.919, z = 0 }, false)
			-- diff = (10, 0, 0), len2 = 100: impulse = diff * 500 / 100 = (50, 0, 0) -> +2.5 m/s
			approx(ball.linVel.x, 2.5, 1e-6, "distant explosion pushes away from the centre")
			check(ball.linVel.z == 0, "no sideways component")

			local frozen = SoccerBall.create(puckSpec(0, 0.359, 0))
			SoccerBall.handleExplosion(frozen, { x = 0, y = 0, z = 0 }, true, { x = 0, y = 0, z = 40 })
			check(frozen.linVel.z == 0, "a disabled ball is not pushed")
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
	{
		name = "thin kinematic pusher mover sweeps a cylinderY puck along +Z",
		fn = function()
			local puck = SoccerBall.create(puckSpec(0, -5, 44))
			SoccerBall.setEnabled(puck, true)
			local pusherPos = { x = 0, y = -5, z = 41.5 }
			local pusherHalf = { x = 20, y = 3, z = 0 }
			local pusherVel = { x = 0, y = 0, z = 40 }
			for _ = 1, 15 do
				pusherPos.z += pusherVel.z * DT
				SoccerBall.step(puck, WORLD, DT)
				SoccerBall.collideMover(puck, pusherPos, pusherHalf, pusherVel)
			end
			check(puck.pos.z > 46, "expected puck pushed past z=46, got " .. tostring(puck.pos.z))
			check(puck.linVel.z > 0, "expected positive Z velocity from pusher")
		end,
	},
	{
		name = "collideMover ignores cyclic IPO wrap-teleport velocity while depenetrating",
		fn = function()
			local puck = SoccerBall.create(puckSpec(0, -4.6, 44))
			SoccerBall.setEnabled(puck, true)
			local wrapped = SoccerBall.collideMover(puck, { x = 0, y = -5, z = 43.2 }, { x = 20, y = 3, z = 0 }, {
				x = 0,
				y = 0,
				z = -4020,
			})
			check(wrapped, "expected depenetration contact")
			check(puck.pos.z > 44, "expected puck depenetrated forward")
			check(
				math.abs(puck.linVel.z) < 1e-6,
				"expected no wrap-teleport velocity spike, got " .. tostring(puck.linVel.z)
			)
		end,
	},
	{
		name = "hole_drop cylinderY puck drops cleanly through recessed pit opening under gravity",
		fn = function()
			-- hole_drop/scene.xml:L14-L15 puck, deck at Y=-0.01 with r=5.65m pit at (11.33, 47.73) over trench Y=-5.00
			local holeQuery: KartSolver.WorldQuery = {
				raycast = function(origin: any, dir: any, length: number): any
					if dir.y >= -1e-9 then
						return nil
					end
					local function tryPlane(yPlane: number, mat: string, inHoleCheck: boolean): any
						local t = (yPlane - origin.y) / dir.y
						if t < 0 or t > length then
							return nil
						end
						local hx = origin.x + dir.x * t
						local hz = origin.z + dir.z * t
						if inHoleCheck then
							local dx, dz = hx - 11.33, hz - 47.73
							if dx * dx + dz * dz < 5.65 * 5.65 then
								return nil
							end
						end
						return {
							distance = t,
							point = { x = hx, y = yPlane, z = hz },
							normal = { x = 0, y = 1, z = 0 },
							materialName = mat,
						}
					end
					local deckHit = tryPlane(-0.01, "stk_genericMetal_a_light.png", true)
					if deckHit ~= nil then
						return deckHit
					end
					return tryPlane(-5.0, "stk_lightGrayMetal_a_reset.png", false)
				end,
			}
			local hdPuck = SoccerBall.create({
				id = "Puck",
				shape = "cylinderY",
				mass = 20,
				friction = 0.5,
				restitution = 0.6,
				linearDamping = 0,
				angularDamping = 0.9,
				linearFactor = { x = 1, y = 1, z = 1 },
				angularFactor = { x = 0, y = 1, z = 0 },
				pos = { x = 11.33, y = 0.368, z = 39.0 },
				halfExtents = { x = 0.893745, y = 0.377799, z = 0.893745 },
			})
			SoccerBall.setEnabled(hdPuck, true)
			hdPuck.linVel.z = 12.0
			for _ = 1, math.floor(4.5 / DT + 0.5) do
				SoccerBall.step(hdPuck, holeQuery, DT)
			end
			check(hdPuck.pos.y < -4.0, "expected puck to drop below deck into trench, got Y=" .. tostring(hdPuck.pos.y))
			approx(hdPuck.pos.y, -5.0 + 0.377799, 0.02, "puck settled on trench floor")
		end,
	},
}

return tests
