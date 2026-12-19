--!strict
-- tests/UniversalFixes.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local CheckCannon = require("../src/shared/race/CheckCannon")
local FixedStep = require("../src/shared/sim/FixedStep")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local KartVisualMath = require("../src/shared/kart/KartVisualMath")
local LobbyState = require("../src/shared/net/LobbyState")
local Math3D = require("../src/shared/sim/Math3D")
local MaxSpeed = require("../src/shared/kart/MaxSpeed")
local RaceHudMath = require("../src/shared/hud/RaceHudMath")
local RaceState = require("../src/shared/sim/RaceState")
local SeasonalHats = require("../src/shared/kart/SeasonalHats")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local TrackEnvironmentMath = require("../src/shared/track/TrackEnvironmentMath")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

type Vec3 = Math3D.Vec3
type RayHit = KartSolver.RayHit
type WorldQuery = KartSolver.WorldQuery

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertNear(actual: number, expected: number, eps: number?, label: string?)
	local tol = eps or 1e-4
	if actual ~= actual or math.abs(actual - expected) > tol then
		local prefix = if label then label .. ": " else ""
		error(string.format("%sexpected %s (+/-%g), got %s", prefix, tostring(expected), tol, tostring(actual)), 2)
	end
end

local function makeZipperWorld(groundY: number): WorldQuery
	return {
		raycast = function(origin: Vec3, dir: Vec3, length: number): RayHit?
			if math.abs(dir.y) < 1e-9 then
				return nil
			end
			local t = (groundY - origin.y) / dir.y
			if t >= 0 and t <= length then
				return {
					distance = t,
					point = {
						x = origin.x + dir.x * t,
						y = groundY,
						z = origin.z + dir.z * t,
					},
					normal = { x = 0, y = 1, z = 0 },
					materialName = "zipper.png",
				}
			end
			return nil
		end,
	}
end

local function makeFloorAndRoofWorld(floorY: number, roofY: number): WorldQuery
	return {
		raycast = function(origin: Vec3, dir: Vec3, length: number): RayHit?
			if dir.y >= 0 then
				return nil
			end
			local bestT: number? = nil
			local bestY = 0
			for _, y in ipairs({ roofY, floorY }) do
				local t = (y - origin.y) / dir.y
				if t >= 0 and t <= length and (bestT == nil or t < bestT) then
					bestT = t
					bestY = y
				end
			end
			if bestT == nil then
				return nil
			end
			return {
				distance = bestT,
				point = { x = origin.x, y = bestY, z = origin.z },
				normal = { x = 0, y = 1, z = 0 },
				materialName = "sand.png",
			}
		end,
	}
end

local tests: { TestCase } = {
	{
		name = "pre-GO countdown freezes kart over zippers/pushes/cannons while charging Set startup boost",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local state = KartSolver.createState(prof, { x = 0, y = 0.5, z = 0 }, 0)
			local world = makeZipperWorld(0.0)
			local dt = FixedStep.FIXED_DT
			local input: KartSolver.KartInput = {
				accel = 1.0,
				brake = false,
				steer = 0.4,
				drift = false,
				nitro = false,
				fire = false,
				lookBack = false,
			}

			state.externalPullAccel = { x = 15, y = 0, z = 25 }
			state.timedImpulseTicks = 10
			state.timedImpulseVel = { x = 0, y = 0, z = -20 }
			local noAccelInput: KartSolver.KartInput = {
				accel = 0.0,
				brake = false,
				steer = 0.4,
				drift = false,
				nitro = false,
				fire = false,
				lookBack = false,
			}
			for i = 0, 9 do
				local filtered =
					KartSolver.stepRaceInput(state, noAccelInput, RaceState.READY_START_TICK + i, "READY_PHASE")
				KartSolver.step(state, filtered, world, dt)
			end
			assertNear(state.pos.x, 0.0, 1e-3, "READY x")
			assertNear(state.pos.z, 0.0, 1e-3, "READY z")
			assertNear(state.linVel.x, 0.0, 1e-3, "READY vx")
			assertNear(state.linVel.z, 0.0, 1e-3, "READY vz")
			check(
				not MaxSpeed.isSpeedIncreaseActive(state.maxSpeedState, "ZIPPER"),
				"zipper must not trigger during READY"
			)

			-- Transition to SET: startup boost should charge while position remains frozen
			for i = 0, 9 do
				local filtered = KartSolver.stepRaceInput(state, input, RaceState.SET_START_TICK + i, "SET_PHASE")
				KartSolver.step(state, filtered, world, dt)
			end
			assertNear(state.pos.x, 0.0, 1e-3, "SET x")
			assertNear(state.pos.z, 0.0, 1e-3, "SET z")
			check(state.race.startupBoostMps > 0, "holding accel during SET must charge startupBoostMps")

			-- Cannons and track object collisions are suppressed during start phase
			local cannon = CheckCannon.build({
				id = 1,
				p1 = { -5, 0, 0 },
				p2 = { 5, 0, 0 },
				target1 = { -5, 0, -20 },
				target2 = { 5, 0, -20 },
				normal = { 0, 1, 0 },
				targetNormal = { 0, 1, 0 },
				curve = {
					channel = "LocXYZ",
					interpolation = "bezier",
					extend = "const",
					speed = 20,
					points = {
						{ 0, 0, 0, 0, 0, 0, 0, 2, -5 },
						{ 0, 3, -10, 0, 3, -6, 0, 3, -14 },
						{ 0, 0, -20, 0, 2, -15, 0, 0, -20 },
					},
				},
			}, false)
			check(cannon ~= nil, "cannon fixture built")
			local didCannon = KartSolver.stepCannons(state, { cannon :: CheckCannon.Cannon })
			check(not didCannon, "stepCannons must return false before GO")
			local objWorld = TrackObjectWorld.create({
				{
					id = "m1",
					kind = "mover",
					shape = "box",
					pos = { 0, 0.5, 0 },
					rot = { 0, 0, 0 },
					scale = { 2, 2, 2 },
					halfExtents = { 2, 2, 2 },
					ipo = {
						interpolation = "linear",
						points = {
							{ t = 0, pos = { 0, 0.5, 0 } },
							{ t = 1, pos = { 0, 0.5, 0 } },
						},
					},
				},
			})
			local objEvents = TrackObjectWorld.collideKart(objWorld, state, 0)
			check(#objEvents == 0, "TrackObjectWorld.collideKart must return {} before GO")

			-- Transition to GO: startup boost fires and kart accelerates forward
			for i = 0, 9 do
				local filtered = KartSolver.stepRaceInput(state, input, RaceState.GO_TICK + i, "GO_PHASE")
				KartSolver.step(state, filtered, world, dt)
			end
			check(state.race.startupBoostFired, "startupBoostFired must be true on GO")
			check(math.abs(state.linVel.z) > 1.0, "kart must accelerate once GO begins")
		end,
	},
	{
		name = "TrackEnvironmentMath culls to MAX_ACTIVE_LIGHTS nearest and detects emissive materials",
		fn = function()
			local lights = {}
			for i = 1, 50 do
				table.insert(lights, { pos = { i * 10, 0, 0 } })
			end
			local active = TrackEnvironmentMath.selectActiveLightIndices(lights, { 0, 0, 0 })
			local count = 0
			for idx, on in pairs(active) do
				if on then
					count += 1
					check(idx <= TrackEnvironmentMath.MAX_ACTIVE_LIGHTS, "expected nearest 28 lights")
				end
			end
			check(count == TrackEnvironmentMath.MAX_ACTIVE_LIGHTS, "expected exact cap of 28 active lights")

			local isLava, lavaCol = TrackEnvironmentMath.isEmissiveMaterialName("stktex_generic_lavaA.png")
			check(isLava and lavaCol ~= nil, "lava texture must be emissive")
			local isTorch = TrackEnvironmentMath.isEmissiveMaterialName("torch_flame")
			check(isTorch, "torch_flame must be emissive")
			local isRoad = TrackEnvironmentMath.isEmissiveMaterialName("asphalt_road")
			check(not isRoad, "asphalt_road must not be emissive")
		end,
	},
	{
		name = "ArenaSession.resolveSafeSpawnPos and placeKart stay below arena roof",
		fn = function()
			local query = makeFloorAndRoofWorld(0.0, 15.0)
			-- Even when scene.xml start.y is below the floor (-1.5), raycast starts just above rawPos.y
			-- and never snaps to the Y = 15 ceiling/roof.
			local safe = ArenaSession.resolveSafeSpawnPos({ x = 4.0, y = -1.5, z = -8.0 }, query, 1.0)
			check(safe.y < 2.0, string.format("expected spawn below roof (Y=15), got Y=%.2f", safe.y))

			-- When rawPos.y is on the floor (0.0), raycast starts at ~1.0, strictly below roof Y = 15.
			local safeFloor = ArenaSession.resolveSafeSpawnPos({ x = 4.0, y = 0.0, z = -8.0 }, query, 1.0)
			assertNear(safeFloor.y, 0.0, 0.35, "floor spawn Y")

			local prof = KartTuning.buildProfileForKart("tux", "best")
			local kart = KartSolver.createState(prof, { x = 10, y = 20, z = 10 }, 0)
			kart.linVel = { x = 5, y = 3, z = -4 }
			kart.itemEffect.effectType = ItemEffectState.EFFECT_SQUASH
			kart.itemEffect.ticksRemaining = 20
			ArenaSession.placeKart(kart, { x = 2.0, y = 0.0, z = -3.0 }, 90, query)
			check(kart.pos.y < 2.0, "placeKart must keep kart below roof")
			assertNear(kart.prevPos.x, kart.pos.x, 1e-6, "prevPos synced")
			assertNear(kart.lastSafePos.y, kart.pos.y, 1e-6, "lastSafePos synced")
			assertNear(kart.linVel.x, 0.0, 1e-6, "linVel reset")
			check(
				kart.itemEffect.effectType == ItemEffectState.EFFECT_NONE and kart.itemEffect.ticksRemaining == 0,
				"itemEffect reset"
			)
		end,
	},
	{
		name = "SeasonalHats matches native STK 1.5 Christmas and Easter date windows and toggle",
		fn = function()
			check(SeasonalHats.resolveHatId(16, 12, 2026) == nil, "Dec 16 has no hat")
			check(SeasonalHats.resolveHatId(17, 12, 2026) == "christmas_hat", "Dec 17 has christmas_hat")
			check(SeasonalHats.resolveHatId(25, 12, 2026) == "christmas_hat", "Dec 25 has christmas_hat")
			check(SeasonalHats.resolveHatId(1, 1, 2027) == "christmas_hat", "Jan 1 has christmas_hat")
			check(SeasonalHats.resolveHatId(5, 1, 2027) == "christmas_hat", "Jan 5 has christmas_hat")
			check(SeasonalHats.resolveHatId(6, 1, 2027) == nil, "Jan 6 has no hat")

			-- 2026 Easter Sunday is April 5; window is March 31 .. April 10
			check(SeasonalHats.resolveHatId(30, 3, 2026) == nil, "2026-03-30 outside Easter window")
			check(SeasonalHats.resolveHatId(31, 3, 2026) == "easter_ears", "2026-03-31 inside Easter window")
			check(SeasonalHats.resolveHatId(5, 4, 2026) == "easter_ears", "2026-04-05 Easter Sunday")
			check(SeasonalHats.resolveHatId(10, 4, 2026) == "easter_ears", "2026-04-10 inside Easter window")
			check(SeasonalHats.resolveHatId(11, 4, 2026) == nil, "2026-04-11 outside Easter window")

			local defs = SettingsSchema.defaults()
			check(defs.graphics.seasonalHats == true, "seasonalHats setting defaults to true")
		end,
	},
	{
		name = "Swatter squish ground-plane compression and HUD icon scale lerp",
		fn = function()
			-- 45-deg rotated subpart (e.g. pidgin / pepper body/head): rightY = 0, upY = cos(45), lookY = sin(45)
			local c = math.cos(math.rad(45))
			local s = math.sin(math.rad(45))
			local px, py, pz, sx, sy, sz = KartVisualMath.computeSquashedSubpart(
				0.0,
				1.0,
				0.2,
				0.0,
				c,
				s,
				2.0,
				2.0,
				2.0,
				KartVisualMath.SQUASH_SCALE_Y
			)
			assertNear(px, 0.0, 1e-6, "px")
			assertNear(py, 0.5, 1e-6, "py compressed toward ground Y=0")
			assertNear(pz, 0.2, 1e-6, "pz")
			assertNear(sx, 2.0, 1e-6, "unrotated X axis preserved")
			check(sy < 2.0 and sy >= 0.05, "rotated Y axis compressed without going below 0.05")
			check(sz < 2.0 and sz >= 0.05, "rotated Z axis compressed without going below 0.05")

			local iconScale = 1.0
			for _ = 1, 10 do
				iconScale = RaceHudMath.stepIconSquashScale(iconScale, true, 0.05)
			end
			assertNear(iconScale, RaceHudMath.SQUASH_ICON_SCALE_Y, 0.05, "icon squashed")
			for _ = 1, 20 do
				iconScale = RaceHudMath.stepIconSquashScale(iconScale, false, 0.05)
			end
			assertNear(iconScale, 1.0, 0.01, "icon restored")
		end,
	},
	{
		name = "LobbyState CTF/Soccer team switching and host migration",
		fn = function()
			local lobby = LobbyState.create({
				serverName = "Team Test",
				raceType = "SOCCER",
				maxPlayers = 8,
			})
			LobbyState.addPlayer(lobby, 101, "HostPlayer")
			LobbyState.addPlayer(lobby, 102, "GuestPlayer")
			local snap = LobbyState.getPublicSnapshot(lobby)
			check(snap.players[1].team == ArenaModeTuning.TEAM_RED, "first player balanced to RED")
			check(snap.players[2].team == ArenaModeTuning.TEAM_BLUE, "second player balanced to BLUE")

			local okToggle = LobbyState.setPlayerTeam(lobby, 101, "TOGGLE")
			check(okToggle, "host can toggle team in LOBBY")
			check(LobbyState.getPublicSnapshot(lobby).players[1].team == ArenaModeTuning.TEAM_BLUE, "toggled to BLUE")

			local okSet = LobbyState.setPlayerTeam(lobby, 102, ArenaModeTuning.TEAM_RED)
			check(okSet, "guest can switch to RED")
			check(LobbyState.getPublicSnapshot(lobby).players[2].team == ArenaModeTuning.TEAM_RED, "set to RED")

			lobby.phase = "RACING"
			local okInRace, reasonInRace = LobbyState.setPlayerTeam(lobby, 101, "TOGGLE")
			check(not okInRace and reasonInRace == "LOCKED", "cannot switch team while RACING")

			local newHost = LobbyState.removePlayer(lobby, 101)
			check(newHost == 102 and lobby.hostUserId == 102, "host migrates to guest on host leave")
		end,
	},
	{
		name = "SeasonalHats bone-attached transform cancels bonePartLocalCf (pos + ImportFlipY180) at rest and pivots with head",
		fn = function()
			local flipY180: Math3D.Quat = { w = 0, x = 0, y = 1, z = 0 }
			local identityFrame: SeasonalHats.RigidFrame = {
				pos = { x = 0, y = 0, z = 0 },
				rot = { w = 1, x = 0, y = 0, z = 0 },
			}
			-- Representative karts where missing P^-1 caused +0.37..+1.00 m vertical float and 180 deg yaw spin.
			local cases = {
				{
					id = "pidgin",
					partC = { x = -0.003, y = 0.366, z = -0.027 },
					anchorPos = { x = -0.008, y = 0.571, z = 0.124 },
				},
				{
					id = "adiumy",
					partC = { x = -0.002, y = 0.516, z = -0.041 },
					anchorPos = { x = 0.000, y = 0.737, z = 0.030 },
				},
				{
					id = "amanda",
					partC = { x = 0.000, y = 0.497, z = 0.030 },
					anchorPos = { x = 0.000, y = 0.817, z = 0.129 },
				},
				{
					id = "sara_the_wizard",
					partC = { x = 0.005, y = 0.866, z = -0.020 },
					anchorPos = { x = 0.001, y = 0.912, z = 0.000 },
				},
				{
					id = "nolok",
					partC = { x = -0.008, y = 0.395, z = -0.008 },
					anchorPos = { x = -0.016, y = 0.643, z = -0.037 },
				},
				{
					id = "gnu",
					partC = { x = 0.000, y = 1.003, z = -0.027 },
					anchorPos = { x = 0.004, y = 1.084, z = 0.036 },
				},
				{
					id = "wilber",
					partC = { x = -0.012, y = 0.487, z = 0.137 },
					anchorPos = { x = -0.002, y = 0.785, z = 0.101 },
				},
			}
			local restBone: SeasonalHats.RigidFrame = {
				pos = { x = 0.01, y = 0.12, z = -0.02 },
				rot = Math3D.quatNormalize({ w = 0.996, x = 0.05, y = -0.04, z = 0.06 }),
			}
			local anchorRot = Math3D.quatNormalize({ w = 0.985, x = -0.12, y = 0.10, z = 0.07 })
			for _, tc in ipairs(cases) do
				local bonePartLocal: SeasonalHats.RigidFrame = { pos = tc.partC, rot = flipY180 }
				local anchor: SeasonalHats.RigidFrame = { pos = tc.anchorPos, rot = anchorRot }
				local hatInBone = SeasonalHats.computeHatInBoneLocal(bonePartLocal, restBone, anchor)
				-- Rest pose: must equal anchor exactly (zero Y float, zero Z flip, zero 180 deg spin).
				local atRest = SeasonalHats.composeBoneHatRoot(identityFrame, bonePartLocal, restBone, hatInBone)
				assertNear(atRest.pos.x, anchor.pos.x, 1e-4, tc.id .. " rest.x")
				assertNear(atRest.pos.y, anchor.pos.y, 1e-4, tc.id .. " rest.y")
				assertNear(atRest.pos.z, anchor.pos.z, 1e-4, tc.id .. " rest.z")
				local dotQ = math.abs(
					atRest.rot.w * anchor.rot.w
						+ atRest.rot.x * anchor.rot.x
						+ atRest.rot.y * anchor.rot.y
						+ atRest.rot.z * anchor.rot.z
				)
				assertNear(dotQ, 1.0, 1e-4, tc.id .. " rest.rot dot")

				-- Head yaw +20 deg: hat must keep constant distance from kart-space bone pivot.
				local halfA = math.rad(10)
				local yawQ: Math3D.Quat = { w = math.cos(halfA), x = 0, y = math.sin(halfA), z = 0 }
				local animBone: SeasonalHats.RigidFrame = {
					pos = restBone.pos,
					rot = Math3D.quatNormalize(Math3D.quatMul(restBone.rot, yawQ)),
				}
				local restPivot = SeasonalHats.composeRigid(bonePartLocal, restBone).pos
				local moved = SeasonalHats.composeBoneHatRoot(identityFrame, bonePartLocal, animBone, hatInBone)
				local d0 = Math3D.len(Math3D.sub(atRest.pos, restPivot))
				local d1 = Math3D.len(Math3D.sub(moved.pos, restPivot))
				assertNear(d1, d0, 1e-4, tc.id .. " pivot radius preserved")
			end
		end,
	},
}

return tests
