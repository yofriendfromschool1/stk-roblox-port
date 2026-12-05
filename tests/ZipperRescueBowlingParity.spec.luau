--!strict
-- tests/ZipperRescueBowlingParity.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Cross-track parity fixes (STK 1.5 rev 18627): AI floor zippers, rescue onto banked/slanted quads, zipper boost on a
-- slanted wall, and surface-normal gravity for bowling balls.

local CheckManager = require("../src/shared/race/CheckManager")
local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local ItemTuning = require("../src/shared/ItemTuning")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

type Vec3 = Math3D.Vec3
type WorldQuery = KartSolver.WorldQuery
type KartInput = KartSolver.KartInput

export type TestCase = {
	name: string,
	fn: () -> (),
}

local WORLD_UP: Vec3 = { x = 0, y = 1, z = 0 }

local function assertNear(actual: number, expected: number, eps: number, label: string)
	if actual ~= actual or math.abs(actual - expected) > eps then
		error(string.format("%s: expected %s (+/-%g), got %s", label, tostring(expected), eps, tostring(actual)))
	end
end

-- Infinite plane through `origin` with unit normal `normal`; the material comes from `materialAt(point)`.
local function makePlaneWorld(origin: Vec3, normal: Vec3, materialAt: (p: Vec3) -> string): WorldQuery
	return {
		raycast = function(o: Vec3, d: Vec3, length: number): KartSolver.RayHit?
			local dn = Math3D.dot(d, normal)
			if dn > -1e-9 then
				return nil
			end
			local t = -Math3D.dot(Math3D.sub(o, origin), normal) / dn
			if t < 0 or t > length then
				return nil
			end
			local p = Math3D.add(o, Math3D.scale(d, t))
			return { distance = t, point = p, normal = normal, materialName = materialAt(p) }
		end,
	}
end

-- Plane tilted `deg` from horizontal about the X axis: normal (0, cos, -sin), uphill tangent (0, sin, cos).
local function slantFrame(deg: number): (Vec3, Vec3)
	local a = math.rad(deg)
	return { x = 0, y = math.cos(a), z = -math.sin(a) }, { x = 0, y = math.sin(a), z = math.cos(a) }
end

local function withMaterials(name: string, defs: { [string]: any }, body: () -> ())
	SurfaceMaterials.register(name, defs)
	SurfaceMaterials.setActive(name)
	local ok, err = pcall(body :: () -> any)
	SurfaceMaterials.setActive("sandtrack")
	if not ok then
		error(err, 0)
	end
end

local function angleBetweenDeg(a: Vec3, b: Vec3): number
	local na = Math3D.normalize(a, WORLD_UP)
	local nb = Math3D.normalize(b, WORLD_UP)
	return math.deg(math.acos(math.clamp(Math3D.dot(na, nb), -1.0, 1.0)))
end

local function inPlane(v: Vec3, n: Vec3): Vec3
	return Math3D.sub(v, Math3D.scale(n, Math3D.dot(n, v)))
end

local function kartUp(rot: Math3D.Quat): Vec3
	local _, up = Math3D.quatBasis(rot)
	return up
end

local ZIPPER_DEF = {
	isZipper = true,
	zipperDuration = 3.0,
	zipperMaxSpeedIncrease = 12.0,
	zipperFadeOutTime = 2.0,
	zipperSpeedGain = 4.0,
	zipperEngineForce = 250.0,
}

return {
	{
		name = "AI kart on a floor zipper gets the same boost and ZIPPER state as a player kart",
		fn = function()
			withMaterials("parity_zipper", {
				["pad.png"] = ZIPPER_DEF,
				["road.png"] = {},
			}, function()
				local padFromZ = 20.0
				local world = makePlaneWorld({ x = 0, y = 0, z = 0 }, WORLD_UP, function(p: Vec3): string
					return if p.z >= padFromZ then "pad.png" else "road.png"
				end)
				local profile = KartTuning.buildProfile("medium", "best")
				local input: KartInput = { accel = 1, brake = false, steer = 0, drift = false }

				-- aiFraction == nil: player kart; otherwise the AI controller's MS_DECREASE_AI cap
				-- (skidding_ai.cpp:L337-L340) held every tick as AIController does.
				local function drive(aiFraction: number?): KartSolver.KartState
					local state = KartSolver.createState(profile, { x = 0, y = 0.291, z = 0 }, 0)
					for _ = 1, 900 do
						if aiFraction ~= nil then
							MaxSpeed.setSlowdown(state.maxSpeedState, "AI", aiFraction, 0, -1)
						end
						KartSolver.step(state, input, world, FixedStep.FIXED_DT)
						if state.pos.z >= padFromZ + 0.5 then
							break
						end
					end
					return state
				end

				local player = drive(nil)
				local aiFull = drive(1.0)
				local aiCapped = drive(0.88)

				local playerTicks = MaxSpeed.getSpeedIncreaseTicksLeft(player.maxSpeedState, "ZIPPER")
				assert(playerTicks > 0, "player kart activated the zipper")
				assert(
					MaxSpeed.getSpeedIncreaseTicksLeft(aiFull.maxSpeedState, "ZIPPER") == playerTicks,
					"AI (cap 1.0) ZIPPER ticks match the player's"
				)
				assertNear(aiFull.speed, player.speed, 1e-9, "AI (cap 1.0) speed after pad equals player's")
				assertNear(
					aiFull.maxSpeedState.currentMaxSpeed,
					player.maxSpeedState.currentMaxSpeed,
					1e-9,
					"AI (cap 1.0) max speed equals player's"
				)

				-- The AI speed cap multiplies the boosted maximum exactly as upstream (max_speed.cpp:L416-L453)
				assert(
					MaxSpeed.getSpeedIncreaseTicksLeft(aiCapped.maxSpeedState, "ZIPPER") > 0,
					"capped AI kart still gets the ZIPPER state"
				)
				assertNear(
					aiCapped.maxSpeedState.currentMaxSpeed,
					player.maxSpeedState.currentMaxSpeed * 0.88,
					1e-6,
					"AI max speed = player's boosted max x cap"
				)
				assert(
					aiCapped.maxSpeedState.currentMaxSpeed > profile.maxSpeed * 0.88,
					"zipper raised the capped AI kart's maximum above its unboosted cap"
				)
			end)
		end,
	},
	{
		name = "rescue onto a 45-70 degree quad lands flush on the surface, up = quad normal, no floor clipping",
		fn = function()
			withMaterials("parity_rescue", { ["wall.png"] = { hasGravity = true } }, function()
				local profile = KartTuning.buildProfile("medium", "best")
				for _, deg in { 45.0, 60.0, 70.0 } do
					local origin: Vec3 = { x = 3.0, y = 5.0, z = -2.0 }
					local normal = slantFrame(deg)
					local world = makePlaneWorld(origin, normal, function(): string
						return "wall.png"
					end)
					local yaw = math.rad(30.0)

					local snapped = CheckManager.findRescueGround(origin, world, nil, normal)
					assert(snapped ~= nil, "ground found along -normal at " .. deg)
					local clearance = Math3D.dot(Math3D.sub(snapped :: Vec3, origin), normal)
					assertNear(
						clearance,
						KartTuning.suspension.rest,
						1e-6,
						"kart origin sits suspension.rest off the plane"
					)
					assert(clearance > 0, "no floor clipping")

					local state = KartSolver.createState(profile, { x = 0, y = 20, z = 0 }, 0)
					assert(KartSolver.triggerRescue(state, snapped :: Vec3, yaw, normal), "rescue started")
					local targetUp = kartUp(state.itemEffect.rescueTargetRot)
					assert(
						Math3D.dot(targetUp, normal) > 0.98,
						string.format("target up . normal = %.4f at %d deg", Math3D.dot(targetUp, normal), deg)
					)
					local _, _, targetFwd = Math3D.quatBasis(state.itemEffect.rescueTargetRot)
					assertNear(Math3D.dot(targetFwd, normal), 0.0, 1e-6, "heading lies in the surface plane")

					-- Run the animation to the end: the kart must finish aligned with the quad.
					local input: KartInput = { accel = 0, brake = false, steer = 0, drift = false }
					for _ = 1, 400 do
						if not KartSolver.isRescuing(state) then
							break
						end
						KartSolver.step(state, input, world, FixedStep.FIXED_DT)
					end
					assert(not KartSolver.isRescuing(state), "rescue finished")
					assert(
						Math3D.dot(kartUp(state.rot), normal) > 0.98,
						string.format(
							"kart up . normal = %.4f after rescue at %d deg",
							Math3D.dot(kartUp(state.rot), normal),
							deg
						)
					)
					assert(
						Math3D.dot(Math3D.sub(state.pos, origin), normal) >= 0.0,
						"chassis origin above the plane after rescue"
					)
				end
			end)
		end,
	},
	{
		name = "rescue pose normals come from the converter: Cocoa Temple has a slanted-wall quad past 60 degrees",
		fn = function()
			local cocoa = TrackRegistry.get("cocoa_temple")
			local normals = cocoa.drivelineQuadNormals
			assert(normals ~= nil and #normals == #cocoa.drivelineQuadCenters, "one normal per main-loop quad")
			local branches = cocoa.drivelineBranches
			assert(branches ~= nil, "Cocoa Temple has driveline branches")
			local steepest = 0.0
			for _, br in branches do
				assert(br.normals ~= nil and #br.normals == #br.points, "one normal per branch point")
				for _, n in br.normals :: { TrackRegistry.QuadNormal } do
					assertNear(Math3D.len(n), 1.0, 1e-3, "unit normal")
					steepest = math.max(steepest, math.deg(math.acos(math.clamp(n.y, -1.0, 1.0))))
				end
			end
			assert(steepest >= 60.0, string.format("steepest branch quad %.1f deg", steepest))
			-- Index mapping: main loop and branch lookups, and the start-position fallback (no quad)
			local flat = CheckManager.getRescueNormal(normals, 0, branches, 0)
			assertNear(flat.y, 1.0, 1e-9, "quad 0 falls back to world up")
			local branchIdx = 0
			for i, br in branches do
				for _, n in br.normals :: { TrackRegistry.QuadNormal } do
					if n.y < 0.5 then
						branchIdx = i
					end
				end
			end
			assert(branchIdx > 0, "found the slanted branch")
			local br = branches[branchIdx]
			for q, n in br.normals :: { TrackRegistry.QuadNormal } do
				local got = CheckManager.getRescueNormal(normals, q, branches, branchIdx)
				assertNear(got.y, n.y, 1e-12, "branch lookup returns that branch's normal")
			end
		end,
	},
	{
		name = "floor zipper on a 60 degree slanted wall boosts along the wall tangent with under 2 degrees of yaw deflection",
		fn = function()
			withMaterials("parity_wall_zipper", {
				["wall.png"] = { hasGravity = true },
				["wallpad.png"] = {
					isZipper = true,
					hasGravity = true,
					zipperDuration = 3.0,
					zipperMaxSpeedIncrease = 12.0,
					zipperFadeOutTime = 2.0,
					zipperSpeedGain = 4.0,
					zipperEngineForce = 250.0,
				},
			}, function()
				local origin: Vec3 = { x = 0, y = 0, z = 0 }
				local normal, tangent = slantFrame(60.0)
				local padFromS = 12.0
				local world = makePlaneWorld(origin, normal, function(p: Vec3): string
					return if Math3D.dot(p, tangent) >= padFromS then "wallpad.png" else "wall.png"
				end)
				local profile = KartTuning.buildProfile("medium", "best")
				local start = Math3D.add(origin, Math3D.scale(normal, KartTuning.suspension.rest + 0.15))
				local state = KartSolver.createState(profile, start, 0)
				state.rot = Math3D.quatShortestArc(WORLD_UP, normal)
				state.linVel = Math3D.scale(tangent, 10.0)
				state.speed = 10.0
				local input: KartInput = { accel = 1, brake = false, steer = 0, drift = false }

				local before: Vec3 = state.linVel
				local activated = false
				local after: Vec3 = state.linVel
				local speedBefore = 0.0
				for _ = 1, 600 do
					local zipperWasActive = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "ZIPPER") > 0
					local prev = state.linVel
					KartSolver.step(state, input, world, FixedStep.FIXED_DT)
					local zipperNow = MaxSpeed.getSpeedIncreaseTicksLeft(state.maxSpeedState, "ZIPPER") > 0
					if not zipperWasActive and zipperNow then
						activated = true
						before = prev
						speedBefore = Math3D.len(prev)
						-- the tick that applies the boost, plus a few more to see any sideways drift
						for _ = 1, 5 do
							KartSolver.step(state, input, world, FixedStep.FIXED_DT)
						end
						after = state.linVel
						break
					end
				end
				assert(activated, "kart reached the wall pad and triggered the zipper")
				assert(
					Math3D.len(after) > speedBefore + 1.0,
					string.format("boosted speed %.2f vs %.2f before", Math3D.len(after), speedBefore)
				)
				assert(
					Math3D.dot(after, tangent) > Math3D.dot(before, tangent) + 1.0,
					"forward speed along the wall tangent rose"
				)
				local yawDeflection = angleBetweenDeg(inPlane(before, normal), inPlane(after, normal))
				assert(yawDeflection < 2.0, string.format("spurious yaw deflection %.3f deg", yawDeflection))
				-- Stays on the wall: the velocity has no large component into or off the plane
				assert(
					math.abs(Math3D.dot(after, normal)) < 0.25 * Math3D.len(after),
					"boost does not push into or off the wall"
				)
			end)
		end,
	},
	{
		name = "item zipper on a 60 degree wall scales the in-plane velocity instead of pushing along raw forward",
		fn = function()
			withMaterials("parity_item_zipper", { ["wall.png"] = { hasGravity = true } }, function()
				local origin: Vec3 = { x = 0, y = 0, z = 0 }
				local normal, tangent = slantFrame(60.0)
				local world = makePlaneWorld(origin, normal, function(): string
					return "wall.png"
				end)
				local profile = KartTuning.buildProfile("medium", "best")
				local input: KartInput = { accel = 1, brake = false, steer = 0, drift = false }

				-- Kart facing up the wall but sliding 30 degrees off its heading (a post-skid / wall-scrape state).
				local function stepOnce(fire: boolean): Vec3
					local start = Math3D.add(origin, Math3D.scale(normal, KartTuning.suspension.rest + 0.1))
					local state = KartSolver.createState(profile, start, 0)
					state.rot = Math3D.quatShortestArc(WORLD_UP, normal)
					local slideDir = Math3D.quatRotateVec(Math3D.quatFromAxisAngle(normal, math.rad(30.0)), tangent)
					state.linVel = Math3D.scale(slideDir, 12.0)
					state.speed = Math3D.dot(state.linVel, tangent)
					KartSolver.setPowerup(state, ItemTuning.POWERUP_ZIPPER, 1)
					local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
					local stepInput: KartInput = {
						accel = input.accel,
						brake = input.brake,
						steer = input.steer,
						drift = input.drift,
						fire = fire,
					}
					KartSolver.stepWithItems(
						state,
						stepInput,
						world,
						FixedStep.FIXED_DT,
						itemWorld,
						{ isServer = true, kartId = 3 }
					)
					return state.linVel
				end

				local plain = stepOnce(false)
				local boosted = stepOnce(true)
				assert(Math3D.len(boosted) > Math3D.len(plain) + 1.0, "item zipper raised the speed")
				local deflection = angleBetweenDeg(inPlane(plain, normal), inPlane(boosted, normal))
				assert(deflection < 2.0, string.format("item zipper turned the velocity by %.2f deg", deflection))
			end)
		end,
	},
	{
		name = "bowling ball fired along a 60 degree has-gravity wall stays adhered to the wall normal",
		fn = function()
			withMaterials("parity_bowling", {
				["wall.png"] = { hasGravity = true },
				["plain.png"] = {},
			}, function()
				local profile = KartTuning.buildProfile("medium", "best")
				local origin: Vec3 = { x = 0, y = 0, z = 0 }
				local normal, tangent = slantFrame(60.0)

				local function fire(materialName: string): (Flyable.FlyableEntry, number, number)
					local world = makePlaneWorld(origin, normal, function(): string
						return materialName
					end)
					local owner = KartSolver.createState(
						profile,
						Math3D.add(origin, Math3D.scale(normal, KartTuning.suspension.rest)),
						0
					)
					owner.rot = Math3D.quatShortestArc(WORLD_UP, normal)
					local proxy = KartSolver.makeFlyableProxy(1, owner, 1, "best")
					local fw = Flyable.createWorld()
					local ball = Flyable.spawnBowling(fw, proxy, false)
					local maxOffPlane = 0.0
					local minOffPlane = math.huge
					for tick = 1, 180 do
						Flyable.step(fw, { proxy }, world, FixedStep.FIXED_DT, nil, tick)
						assert(#fw.entries == 1, "ball still alive at tick " .. tick)
						local d = Math3D.dot(Math3D.sub(ball.pos, origin), normal)
						maxOffPlane = math.max(maxOffPlane, d)
						minOffPlane = math.min(minOffPlane, d)
					end
					return ball, maxOffPlane, minOffPlane
				end

				local ball, maxOff, minOff = fire("wall.png")
				assert(ball.gravUp ~= nil, "gravity follows the has-gravity surface normal")
				assertNear(Math3D.dot(ball.gravUp :: Vec3, normal), 1.0, 1e-6, "gravity up == wall normal")
				assert(
					minOff > ItemTuning.bowling.RADIUS - 0.05 and maxOff < ItemTuning.bowling.RADIUS + 0.3,
					string.format("ball hugs the wall: offset in [%.3f, %.3f]", minOff, maxOff)
				)
				local alongTangent = Math3D.dot(ball.vel, tangent)
				assert(
					alongTangent > 25.0,
					string.format("ball keeps its speed along the wall (%.1f m/s)", alongTangent)
				)
				assert(
					Math3D.dot(Math3D.sub(ball.pos, origin), tangent) > 20.0,
					"ball travelled up the wall instead of dropping"
				)

				-- Control: without has-gravity upstream keeps world -Y gravity (flyable.cpp:L497-L500), so the ball
				-- is pulled back down the slope and loses its speed along the wall.
				local plain = fire("plain.png")
				assert(plain.gravUp == nil, "no has-gravity surface: world -Y gravity")
				assert(
					Math3D.dot(plain.vel, tangent) < alongTangent - 10.0,
					"ball on a plain surface decelerates up the slope"
				)
			end)
		end,
	},
}
