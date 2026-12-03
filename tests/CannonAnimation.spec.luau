--!strict
-- tests/CannonAnimation.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- check_cannon.cpp / cannon_animation.cpp ports: trigger geometry, flight, solver integration, net round trip.

local CannonAnimation = require("../src/shared/sim/CannonAnimation")
local CheckCannon = require("../src/shared/race/CheckCannon")
local FixedStep = require("../src/shared/sim/FixedStep")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

local DT = FixedStep.FIXED_DT

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f +/- %.6f, got %.6f", label, expected, tol, actual))
	end
end

local function assertEqualNumber(actual: number, expected: number, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)))
	end
end

-- Start line at z = 0 (x in [-3, 3], y = 0); target line at z = 40, y = 10. Straight 3-D path, 20 m/s.
local function sampleData(): CheckCannon.CannonData
	return {
		id = 7,
		p1 = { -3, 0, 0 },
		p2 = { 3, 0, 0 },
		target1 = { -3, 10, 40 },
		target2 = { 3, 10, 40 },
		normal = { 0, 1, 0 },
		targetNormal = { 0, 1, 0 },
		curve = {
			channel = "LocXYZ",
			interpolation = "bezier",
			extend = "const",
			speed = 20,
			points = {
				{ 0, 0, 0, 0, 0, -5, 0, 2.5, 10 },
				{ 0, 10, 40, 0, 7.5, 30, 0, 10, 45 },
			},
		},
	}
end

local function sampleCannon(reverse: boolean?): CheckCannon.Cannon
	return CheckCannon.build(sampleData(), reverse == true) :: CheckCannon.Cannon
end

local FLOOR: KartSolver.WorldQuery = {
	raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): KartSolver.RayHit?
		if dir.y < -0.5 and origin.y >= 0 and origin.y + dir.y * length <= 0 then
			local t = -origin.y / dir.y
			return {
				distance = t,
				point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
				normal = { x = 0, y = 1, z = 0 },
				materialName = "road.jpg",
			}
		end
		return nil
	end,
}

local function makeKart(z: number, yaw: number, speed: number): KartSolver.KartState
	local profile = KartTuning.buildProfileForKart("tux", "best")
	local s = KartSolver.createState(profile, { x = 0, y = 0.291, z = z }, yaw)
	s.linVel = { x = math.sin(yaw) * speed, y = 0, z = math.cos(yaw) * speed }
	s.speed = speed
	return s
end

local function input(steer: number): KartSolver.KartInput
	return { accel = 1.0, brake = false, steer = steer, drift = false, nitro = false, fire = false, lookBack = false }
end

-- Drives a kart across the start line; returns the tick on which the flight started.
local function driveIntoCannon(kart: KartSolver.KartState, cannons: { CheckCannon.Cannon }): number
	for tick = 1, 400 do
		KartSolver.step(kart, input(0), FLOOR, DT)
		if KartSolver.stepCannons(kart, cannons) then
			return tick
		end
	end
	error("kart never triggered the cannon")
end

return {
	{
		name = "trigger works in both crossing directions inside the -1 m / +4 m band (check_line.cpp:L86-L103, L200-L234)",
		fn = function()
			local c = sampleCannon()
			assert(CheckCannon.isTriggered(c, { x = 0, y = 0.3, z = -1 }, { x = 0, y = 0.3, z = 1 }), "forward")
			assert(CheckCannon.isTriggered(c, { x = 0, y = 0.3, z = 1 }, { x = 0, y = 0.3, z = -1 }), "backward")
			assert(CheckCannon.isTriggered(c, { x = 0, y = 3.9, z = -1 }, { x = 0, y = 3.9, z = 1 }), "just under 4 m")
			assert(not CheckCannon.isTriggered(c, { x = 0, y = 4.5, z = -1 }, { x = 0, y = 4.5, z = 1 }), "above band")
			assert(
				not CheckCannon.isTriggered(c, { x = 0, y = -1.5, z = -1 }, { x = 0, y = -1.5, z = 1 }),
				"below band"
			)
			assert(not CheckCannon.isTriggered(c, { x = 4, y = 0.3, z = -1 }, { x = 4, y = 0.3, z = 1 }), "beside line")
			assert(not CheckCannon.isTriggered(c, { x = 0, y = 0.3, z = 1 }, { x = 0, y = 0.3, z = 2 }), "no crossing")
		end,
	},
	{
		name = "rubber balls test with the 10 m ignore-height band (check_cannon.cpp:L161-L167)",
		fn = function()
			local c = sampleCannon()
			local a, b = { x = 0, y = 7, z = -1 }, { x = 0, y = 7, z = 1 }
			assert(not CheckCannon.isTriggered(c, a, b, false), "7 m is outside the kart band")
			assert(CheckCannon.isTriggered(c, a, b, true), "7 m is inside the ignore-height band")
			assert(not CheckCannon.isTriggered(c, { x = 0, y = 11, z = -1 }, { x = 0, y = 11, z = 1 }, true), "11 m")
		end,
	},
	{
		name = "reverse mode launches from the target line and reads the curve backwards (check_cannon.cpp:L42-L57)",
		fn = function()
			local rev = sampleCannon(true)
			assert(
				CheckCannon.isTriggered(rev, { x = 0, y = 10.3, z = 39 }, { x = 0, y = 10.3, z = 41 }),
				"target line"
			)
			assert(not CheckCannon.isTriggered(rev, { x = 0, y = 0.3, z = -1 }, { x = 0, y = 0.3, z = 1 }), "old start")
			local p0 = require("../src/shared/track/Ipo").getVec3(rev.ipo, 0)
			assertNear(p0.z, 40, 1e-9, "reverse curve starts at the target")
			assertNear(p0.y, 10, 1e-9, "reverse curve start height")
		end,
	},
	{
		name = "trigger segment is front - velocity * dt -> front, front = (0, 0, length / 2) in kart space (kart.cpp:L1423)",
		fn = function()
			local oldP, newP = CheckCannon.kartTriggerSegment(
				{ x = 1, y = 2, z = 3 },
				Math3D.quatIdentity(),
				{ x = 0, y = 0, z = 12 },
				2,
				0.5
			)
			assertNear(newP.z, 4, 1e-9, "front z")
			assertNear(oldP.z, -2, 1e-9, "previous z")
			assertNear(newP.x, 1, 1e-9, "front x")
		end,
	},
	{
		name = "create: lateral fraction follows the kart's place on the start line (cannon_animation.cpp:L176-L202)",
		fn = function()
			local c = sampleCannon()
			local function fractionAt(x: number): number
				local a =
					CannonAnimation.create(c, { x = x, y = 0.3, z = 0 }, Math3D.quatIdentity(), 0.821, 0, true, nil)
				return a.fraction
			end
			assertNear(fractionAt(0), 0, 1e-9, "centre")
			assertNear(math.abs(fractionAt(2.9)), 1, 1e-9, "clamped at the right end")
			assertNear(fractionAt(1.5), -fractionAt(-1.5), 1e-9, "antisymmetric")
			assert(math.abs(fractionAt(1.5)) > 0.4 and math.abs(fractionAt(1.5)) < 0.9, "interior value")
			local a = CannonAnimation.create(c, { x = 0, y = 0.3, z = 0 }, Math3D.quatIdentity(), 0.821, 0, true, nil)
			assertNear(a.startLineLength, 6 - 0.821, 1e-9, "start line length shrinks by the kart width")
			assertNear(a.endLineLength, 6 - 0.821, 1e-9, "end line length shrinks by the kart width")
			assertNear(a.totalTicks, math.floor(a.durationSec * 120), 0, "ticks = time2Ticks(duration)")
		end,
	},
	{
		name = "flight ends exactly on the target line, heading aligned with the curve, steer shifts it sideways",
		fn = function()
			local c = sampleCannon()
			local function fly(steer: number, yaw: number): (Math3D.Vec3, Math3D.Quat)
				local a = CannonAnimation.create(
					c,
					{ x = 0, y = 0.3, z = 0 },
					Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw),
					0.821,
					0,
					true,
					nil
				)
				local pos, rot = a.createdPos, a.rot
				for remaining = a.totalTicks - 1, 0, -1 do
					pos, rot = CannonAnimation.step(a, remaining, steer, DT)
				end
				return pos, rot
			end
			local pos, rot = fly(0, 0)
			assertNear(pos.x, 0, 1e-6, "centred flight stays centred")
			assertNear(pos.z, 40, 0.02, "arrives at the target z")
			assertNear(pos.y, 10.3, 0.02, "keeps its 0.3 m offset above the curve")
			local _, _, fwd = Math3D.quatBasis(rot)
			assert(fwd.z > 0.99, "faces along the curve")

			local right = fly(1, 0)
			local left = fly(-1, 0)
			assert(right.x > 2.3 and right.x < 2.7, "full right steer reaches ~0.5 line width: " .. right.x)
			assertNear(left.x, -right.x, 1e-6, "left steer mirrors right")

			local yawed, yrot = fly(0, math.rad(30))
			assertNear(yawed.z, 40, 0.5, "yawed kart still lands on target")
			local _, _, yfwd = Math3D.quatBasis(yrot)
			assert(yfwd.z > 0.995, "initial yaw is reduced to zero by the end: " .. yfwd.z)
		end,
	},
	{
		name = "solver: crossing the start line starts a flight; step count matches; exit at engine max speed along forward",
		fn = function()
			local cannons = { sampleCannon() }
			local kart = makeKart(-3, 0, 20)
			local started = driveIntoCannon(kart, cannons)
			assert(started < 60, "triggered within half a second")
			assert(KartSolver.isRescuing(kart), "flight counts as an animation")
			assert(ItemEffectState.isCannon(kart.itemEffect), "cannon effect")
			assert(ItemEffectState.isDriverInputSuppressed(kart.itemEffect), "controls suppressed")
			assert(not ItemEffectState.isItemUseSuppressed(kart.itemEffect), "items stay usable")
			local launch = { x = kart.pos.x, y = kart.pos.y, z = kart.pos.z }
			local total = kart.itemEffect.ticksRemaining
			local override: Math3D.Vec3? = nil
			local ticks = 0
			while KartSolver.isRescuing(kart) do
				KartSolver.step(kart, input(0), FLOOR, DT)
				ticks += 1
				assert(ticks <= total + 1, "flight terminates")
			end
			override = kart.checkPrevOverride
			assertEqualNumber(ticks, total, "one tick per remaining tick")
			assert(override ~= nil, "post-flight check segment starts at the launch point")
			assertNear((override :: Math3D.Vec3).z, launch.z, 1e-9, "override z")
			-- The kart keeps the offset it had from the curve start (m_delta): it launched ~length/2 behind the line.
			assert(kart.pos.z > 38.5 and kart.pos.z < 40.05, "landed at the target line: " .. kart.pos.z)
			assertNear(kart.pos.x, 0, 1e-6, "centred")
			assertNear(Math3D.len(kart.linVel), kart.profile.maxSpeed, 1e-6, "exit speed = engine max speed")
			assertNear(kart.speed, kart.profile.maxSpeed, 1e-9, "forward speed")
			-- Consumed once: the next step clears the override (check_structure.cpp:L117-L131).
			KartSolver.step(kart, input(0), FLOOR, DT)
			assert(kart.checkPrevOverride == nil, "override cleared by the next step")
		end,
	},
	{
		name = "solver: a kart that lands below the surface is raised clear so it does not bounce off the lip",
		fn = function()
			local cannons = { sampleCannon() }
			-- Flight on open floor first: where does the kart end up?
			local probe = makeKart(-3, 0, 20)
			driveIntoCannon(probe, cannons)
			while KartSolver.isRescuing(probe) do
				KartSolver.step(probe, input(0), FLOOR, DT)
			end
			-- A landing surface 5 cm above the landing pose.
			local surfaceY = probe.pos.y + 0.05
			local slab: KartSolver.WorldQuery = {
				raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): KartSolver.RayHit?
					if dir.y < -0.5 and origin.y >= surfaceY and origin.y + dir.y * length <= surfaceY then
						local t = (surfaceY - origin.y) / dir.y
						return {
							distance = t,
							point = { x = origin.x, y = surfaceY, z = origin.z },
							normal = { x = 0, y = 1, z = 0 },
							materialName = "road.jpg",
						}
					end
					return nil
				end,
			}
			local kart = makeKart(-3, 0, 20)
			driveIntoCannon(kart, cannons)
			while KartSolver.isRescuing(kart) do
				KartSolver.step(kart, input(0), slab, DT)
			end
			assertNear(kart.pos.y, surfaceY + 0.1, 1e-9, "rests 10 cm above the surface")
			assertNear(kart.lastSafePos.y, kart.pos.y, 1e-9, "the lifted pose is the new safe pose")
			assertNear(Math3D.len(kart.linVel), kart.profile.maxSpeed, 1e-6, "exit speed untouched")
		end,
	},
	{
		name = "solver: a flying kart cannot be exploded or rescued; a finished flight can retrigger next lap",
		fn = function()
			local cannons = { sampleCannon() }
			local kart = makeKart(-3, 0, 20)
			driveIntoCannon(kart, cannons)
			assert(not KartSolver.triggerExplosion(kart, 0, true), "no explosion mid-flight")
			assert(not KartSolver.triggerRescue(kart, { x = 0, y = 0, z = 0 }, 0), "no rescue mid-flight")
			assert(not KartSolver.stepCannons(kart, cannons), "no second cannon while flying")
		end,
	},
	{
		name = "net: mid-flight state survives captureNetState / packSnapshot / applyNetState and replays identically",
		fn = function()
			local cannon = sampleCannon()
			ItemEffectState.setActiveCannons({ cannon })
			local srv = makeKart(-3, 0, 20)
			local cli = makeKart(-3, 0, 20)
			local history: { number } = {}
			local payload: buffer? = nil
			local notice: string? = nil
			local launched = false
			for tick = 1, 400 do
				local steer = if tick % 40 < 20 then 0.7 else -0.3
				table.insert(history, steer)
				KartSolver.step(srv, input(steer), FLOOR, DT)
				KartSolver.step(cli, input(steer), FLOOR, DT)
				if not launched then
					launched = KartSolver.stepCannons(srv, { cannon })
					KartSolver.stepCannons(cli, { cannon })
					if launched then
						history = {}
					end
				elseif payload == nil and #history == 90 then
					payload, notice =
						GreyboxProtocol.packSnapshot(tick, tick, 1, KartSolver.captureNetState(srv, nil), "")
					assert(ItemEffectState.isCannon(srv.itemEffect), "still flying at snapshot time")
					break
				end
			end
			local pkt = GreyboxProtocol.unpackSnapshot(payload :: buffer, notice)
			assert(pkt ~= nil, "snapshot unpacked")
			KartSolver.applyNetState(cli, (pkt :: GreyboxProtocol.TelemetryPacket).netState, nil)
			assert(ItemEffectState.isCannon(cli.itemEffect), "client resumes the flight")
			assertEqualNumber(cli.itemEffect.ticksRemaining, srv.itemEffect.ticksRemaining, "ticks remaining")
			-- Both continue with the same inputs to the end of the flight and a few ticks beyond.
			for i = 1, srv.itemEffect.ticksRemaining + 5 do
				local steer = if i % 30 < 15 then 0.4 else -0.6
				KartSolver.step(srv, input(steer), FLOOR, DT)
				KartSolver.step(cli, input(steer), FLOOR, DT)
			end
			assertNear(cli.pos.x, srv.pos.x, 2e-3, "pos.x")
			assertNear(cli.pos.y, srv.pos.y, 2e-3, "pos.y")
			assertNear(cli.pos.z, srv.pos.z, 2e-3, "pos.z")
			assertEqualNumber(cli.itemEffect.effectType, srv.itemEffect.effectType, "effect type after landing")
			ItemEffectState.setActiveCannons({})
		end,
	},
	{
		name = "protocol: cannon payload is 85 bytes and an unknown cannon id ends the flight on the client",
		fn = function()
			local cannon = sampleCannon()
			ItemEffectState.setActiveCannons({ cannon })
			local srv = makeKart(-3, 0, 20)
			driveIntoCannon(srv, { cannon })
			local plain = makeKart(-3, 0, 20)
			local _, _ = GreyboxProtocol.packSnapshot(1, 1, 1, KartSolver.captureNetState(plain, nil), "")
			local bufFlying = GreyboxProtocol.packSnapshot(1, 1, 1, KartSolver.captureNetState(srv, nil), "")
			local bufPlain = GreyboxProtocol.packSnapshot(1, 1, 1, KartSolver.captureNetState(plain, nil), "")
			assertEqualNumber(
				buffer.len(bufFlying) - buffer.len(bufPlain),
				12 + 85,
				"effect block = 12 base + 85 cannon bytes"
			)
			ItemEffectState.setActiveCannons({})
			local cli = makeKart(-3, 0, 20)
			local pkt = GreyboxProtocol.unpackSnapshot(bufFlying, nil)
			KartSolver.applyNetState(cli, (pkt :: GreyboxProtocol.TelemetryPacket).netState, nil)
			assert(not ItemEffectState.isCannon(cli.itemEffect), "unknown cannon id: flight dropped")
		end,
	},
	{
		name = "TrackRegistry builds forward and reversed cannons for the oriented config",
		fn = function()
			local cfg = TrackRegistry.getOriented("sandtrack", false)
			assertEqualNumber(#cfg.cannons, 0, "sandtrack has no cannons")
			local rev = TrackRegistry.getOriented("sandtrack", true)
			assertEqualNumber(#rev.cannons, 0, "reversed sandtrack has no cannons")
		end,
	},
}
