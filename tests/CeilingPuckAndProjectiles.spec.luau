--!strict
-- tests/CeilingPuckAndProjectiles.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Upside-down roads (hop, rescue), the negative-friction puck and its banners, wall-riding ball contact, and
-- projectiles against movables in every mode.

local ArenaHudState = require("../src/shared/hud/ArenaHudState")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local BallWorld = require("./support/BallWorld")
local CheckManager = require("../src/shared/race/CheckManager")
local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local KartVisualMath = require("../src/shared/kart/KartVisualMath")
local Math3D = require("../src/shared/sim/Math3D")
local SoccerBall = require("../src/shared/sim/SoccerBall")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

local DT = FixedStep.FIXED_DT
local FLIPPED = Math3D.quatFromAxisAngle({ x = 0, y = 0, z = 1 }, math.pi) -- kart up = -Y
local DOWN = { x = 0, y = -1, z = 0 }

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function near(actual: number, expected: number, tol: number, label: string)
	check(math.abs(actual - expected) <= tol, string.format("%s: expected %.4f, got %.4f", label, expected, actual))
end

local function kartAt(x: number, y: number, z: number): KartSolver.KartState
	local profile = KartTuning.buildProfileForKart("tux", "best")
	return KartSolver.createState(profile, { x = x, y = y, z = z }, 0)
end

local function puck(x: number, y: number, z: number, friction: number): SoccerBall.Ball
	local ball = SoccerBall.create({
		id = "Puck",
		shape = "cylinderY",
		mass = 20,
		friction = friction,
		restitution = 0.1,
		linearDamping = 0.0,
		angularDamping = 0.9,
		linearFactor = { x = 1, y = 1, z = 1 },
		angularFactor = { x = 0, y = 1, z = 0 },
		pos = { x = x, y = y, z = z },
		halfExtents = { x = 0.894, y = 0.359, z = 0.894 },
	})
	SoccerBall.setEnabled(ball, true)
	return ball
end

local function slide(friction: number, speed: number, seconds: number): number
	local ball = puck(0, 0.359, -80, friction)
	ball.linVel.z = speed
	local world = BallWorld.pitch(60, 2000, 8)
	for _ = 1, math.floor(seconds / DT + 0.5) do
		SoccerBall.step(ball, world, DT)
	end
	return SoccerBall.speed(ball)
end

return {
	{
		name = "drift hop goes along the kart's up: away from the road on a ceiling (kart.cpp:L3362-L3365)",
		fn = function()
			near(KartVisualMath.hopOffset(Math3D.quatIdentity(), 0.2).y, 0.2, 1e-9, "upright")
			near(KartVisualMath.hopOffset(FLIPPED, 0.2).y, -0.2, 1e-9, "upside down")
		end,
	},
	{
		name = "rescue on an upside-down road: under it, upside down, still facing along the driveline",
		fn = function()
			local road = 45.0
			local points = {
				{ x = 0, y = road, z = 0 },
				{ x = 0, y = road, z = 10 },
				{ x = 0, y = road, z = 20 },
			}
			local ceiling: KartSolver.WorldQuery = {
				raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): KartSolver.RayHit?
					if dir.y > 0.5 and origin.y <= road and origin.y + dir.y * length >= road then
						return {
							distance = road - origin.y,
							point = { x = origin.x, y = road, z = origin.z },
							normal = DOWN,
							materialName = "road.png",
						}
					end
					return nil
				end,
			}
			local height = 0.7
			local recorded = { x = 0, y = road + 0.5 * height, z = 10 } -- computeDrivelineQuadPose's world-up target
			local pos, yaw, ok, _, up =
				CheckManager.verifyRescuePlacement(recorded, 0, points, ceiling, height, nil, nil, 0, DOWN)
			check(ok, "ground found above the kart")
			near(pos.y, road - KartTuning.suspension.rest, 1e-6, "hangs under the road, not on its roof")
			local _, kartUp, fwd = Math3D.quatBasis(KartSolver.rescueTargetRotation(yaw, up))
			near(kartUp.y, -1, 1e-6, "upside down")
			near(fwd.z, 1, 1e-6, "faces the next quad")

			local flat = { x = 0, y = 0.35, z = 10 }
			local same, sameYaw = CheckManager.orientSteepRescue(flat, 0.4, points, height, { x = 0, y = 1, z = 0 })
			check(same == flat and sameYaw == 0.4, "flat roads keep the world pose")
		end,
	},
	{
		name = "negative puck friction speeds it up on the floor, to a ceiling; positive friction stops it",
		fn = function()
			check(slide(0.5, 6, 6) < 0.5, "ordinary puck stops")
			-- mu = -0.3 * 0.5 (track): +0.15 g = 1.47 m/s^2
			near(slide(-0.3, 6, 4), 6 + 0.15 * ArenaModeTuning.BALL_GRAVITY * 4, 0.3, "gains speed")
			near(slide(-0.3, 6, 40), ArenaModeTuning.NEGATIVE_FRICTION_MAX_SPEED, 0.5, "ceiling")
			near(slide(-0.3, 0, 4), 0, 1e-6, "a puck at rest stays put")
		end,
	},
	{
		name = "a kart riding a ceiling drives the puck in 3-D",
		fn = function()
			local ball = puck(0, 9, 1.0, -0.3)
			local kart = kartAt(0, 10, 0)
			kart.rot = FLIPPED
			kart.linVel = { x = 0, y = -4, z = 12 }
			kart.speed = 12
			check(SoccerBall.collideKart(ball, 1, kart), "contact below an upside-down kart")
			check(ball.linVel.y < -1 and ball.hitter == 1, "the hit carries the puck away from the ceiling")
			local far = puck(0, 12, 1.0, -0.3)
			check(not SoccerBall.collideKart(far, 1, kart), "nothing on the kart's underside")
		end,
	},
	{
		name = "scripted banners: the objective stays, the tips alternate every 5 s",
		fn = function()
			local messages = { objective = "Score", tips = { "one", "two" } }
			local objective, tip = ArenaHudState.scriptBanner(messages, 0)
			check(objective == "Score" and tip == "one", "first tip")
			check(select(2, ArenaHudState.scriptBanner(messages, 5.1)) == "two", "second tip")
			check(select(2, ArenaHudState.scriptBanner(messages, 10.1)) == "one", "and round again")
			check(select(1, ArenaHudState.scriptBanner(nil, 0)) == "", "maps without a script show nothing")
		end,
	},
	{
		name = "projectiles target the movables in every mode, together with the soccer ball",
		fn = function()
			local world = TrackObjectWorld.create(TrackRegistry.get("tutorial").trackObjects)
			local alone = TrackObjectWorld.flyableObjects(world)
			check(#alone > 0, "movables are targets")
			local extra = {
				{
					pos = { x = 0, y = 0, z = 0 },
					radius = 1,
					halfHeight = 1,
					isSphere = true,
					onHit = function() end,
					onExplosion = function() end,
				},
			}
			local both = TrackObjectWorld.flyableObjectsWith(world, extra)
			check(#both == #alone + 1 and both[#both] == extra[1], "ball appended")
			check(#TrackObjectWorld.flyableObjectsWith(world, nil) == #alone, "the next list starts clean")
			local before = Math3D.len(world.dynamic[1].linVel)
			both[1].onExplosion(world.dynamic[1].pos, true)
			check(Math3D.len(world.dynamic[1].linVel) > before, "a direct hit pushes the object")
		end,
	},
}
