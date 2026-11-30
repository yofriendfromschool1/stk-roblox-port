--!strict
-- tests/CollisionAndBowling.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg)
	end
end

local tests = {}

table.insert(tests, {
	name = "all 18 roster profiles have positive collision dimensions and zero dimensions fail loudly",
	fn = function()
		for _, kid in ipairs(KartTuning.KART_ORDER) do
			local p = KartTuning.buildProfileForKart(kid, "best")
			assertTrue(p.width > 0, kid .. " width <= 0")
			assertTrue(p.length > 0, kid .. " length <= 0")
			assertTrue(p.collisionHeight > 0, kid .. " collisionHeight <= 0")
		end
		local ok = pcall(function()
			KartTuning.buildProfile(
				"medium",
				"best",
				{ width = 0, height = 0.5, length = 1.0, cogShiftY = 0.25 },
				"bad"
			)
		end)
		assertTrue(not ok, "zero width should fail loudly")
	end,
})

table.insert(tests, {
	name = "head-on and glancing kart-kart collisions across 4 distinct karts on flat and 25 deg ramp",
	fn = function()
		local testKarts = { "adiumy", "amanda", "sara_the_racer", "wilber" }
		local playerProf = KartTuning.buildProfileForKart("tux", "best")
		local dt = FixedStep.FIXED_DT

		for pass = 1, 2 do
			for _, targetKid in ipairs(testKarts) do
				local targetProf = KartTuning.buildProfileForKart(targetKid, "best")
				for _, mode in ipairs({ "head_on", "glancing", "ramp_25deg" }) do
					local pitch = if mode == "ramp_25deg" then math.rad(25.0) else 0.0
					local qPitch = Math3D.quatFromAxisAngle({ x = 1, y = 0, z = 0 }, pitch)
					local offsetX = if mode == "glancing" then 0.45 * (playerProf.width + targetProf.width) else 0.0

					local a = KartSolver.createState(playerProf, { x = 0.0, y = 0.30, z = 0.0 }, 0.0)
					a.rot = qPitch
					a.linVel = { x = 0.0, y = 0.0, z = 20.0 }
					a.speed = 20.0

					local dyRamp = if mode == "ramp_25deg" then 1.2 * math.tan(pitch) else 0.0
					local b = KartSolver.createState(targetProf, { x = offsetX, y = 0.30 + dyRamp, z = 1.2 }, 0.0)
					b.rot = qPitch
					b.linVel = { x = 0.0, y = 0.0, z = -10.0 }
					b.speed = -10.0

					local participants = {
						{ id = 1, state = a },
						{ id = -102, state = b },
					}
					local totalCols = 0
					for _ = 1, 10 do
						a.prevPos = { x = a.pos.x, y = a.pos.y, z = a.pos.z }
						b.prevPos = { x = b.pos.x, y = b.pos.y, z = b.pos.z }
						a.pos.x += a.linVel.x * dt
						a.pos.y += a.linVel.y * dt
						a.pos.z += a.linVel.z * dt
						b.pos.x += b.linVel.x * dt
						b.pos.y += b.linVel.y * dt
						b.pos.z += b.linVel.z * dt
						totalCols += KartSolver.resolveKartKartCollisions(participants)
					end
					assertTrue(totalCols > 0, string.format("pass %d %s %s had 0 collisions", pass, targetKid, mode))
					local sep = math.sqrt((b.pos.x - a.pos.x) ^ 2 + (b.pos.z - a.pos.z) ^ 2)
					assertTrue(
						sep >= 0.4 * (playerProf.width + targetProf.width),
						string.format("pass %d %s %s insufficient separation %.3f", pass, targetKid, mode, sep)
					)
				end
			end
		end
	end,
})

table.insert(tests, {
	name = "swept bowling hits 20/20 across varied angles & speeds with server/client parity and zero squash",
	fn = function()
		local shooterProf = KartTuning.buildProfileForKart("tux", "best")
		local targetProf = KartTuning.buildProfileForKart("sara_the_racer", "best")
		local dt = FixedStep.FIXED_DT
		local hits = 0

		local flatWorldQuery = {
			raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, maxDist: number)
				if dir.y < -0.5 and origin.y >= 0.0 and origin.y + dir.y * maxDist <= 0.0 then
					local t = -origin.y / dir.y
					return {
						point = { x = origin.x + dir.x * t, y = 0.0, z = origin.z + dir.z * t },
						normal = { x = 0, y = 1, z = 0 },
						distance = t,
						materialName = "road.jpg",
					}
				end
				return nil
			end,
		}

		for idx = 1, 20 do
			local srvFly = Flyable.createWorld()
			local cliFly = Flyable.createWorld()

			local targetSrv = KartSolver.createState(targetProf, { x = 0, y = 0.30, z = 14.0 }, 0.0)
			local crossVx = ((idx % 5) - 2) * 8.0
			local fwdVz = (idx % 4) * 8.0
			targetSrv.linVel = { x = crossVx, y = 0.0, z = fwdVz }
			targetSrv.speed = fwdVz

			local shooterSrv = KartSolver.createState(shooterProf, { x = 0, y = 0.30, z = 0.0 }, 0.0)
			shooterSrv.speed = 25.0
			local sProxySrv = KartSolver.makeFlyableProxy(1, shooterSrv, 2, "best")
			local tProxySrv =
				KartSolver.makeFlyableProxy(GreyboxProtocol.resolveNumericKartId("ai_2", 1), targetSrv, 1, "best")

			local ballSrv = Flyable.spawnBowling(srvFly, sProxySrv, false)
			local ballSpeed = Math3D.len(ballSrv.vel)
			local relX = targetSrv.pos.x - ballSrv.pos.x
			local relZ = targetSrv.pos.z - ballSrv.pos.z
			local qa = (crossVx * crossVx + fwdVz * fwdVz) - ballSpeed * ballSpeed
			local qb = 2.0 * (relX * crossVx + relZ * fwdVz)
			local qc = relX * relX + relZ * relZ
			local disc = math.max(0.0, qb * qb - 4.0 * qa * qc)
			local t1 = (-qb + math.sqrt(disc)) / (2.0 * qa)
			local t2 = (-qb - math.sqrt(disc)) / (2.0 * qa)
			local estT = if t1 > 0 and (t1 < t2 or t2 <= 0) then t1 else t2
			local ix = targetSrv.pos.x + targetSrv.linVel.x * estT
			local iz = targetSrv.pos.z + targetSrv.linVel.z * estT
			local aimDir = Math3D.normalize(
				{ x = ix - ballSrv.pos.x, y = 0, z = iz - ballSrv.pos.z },
				{ x = 0, y = 0, z = 1 }
			)
			ballSrv.vel = Math3D.scale(aimDir, ballSpeed)

			-- Mirror exact initial state onto client via Flyable snapshot & canonical numeric ID
			Flyable.applySnapshot(cliFly, Flyable.captureSnapshot(srvFly))
			local targetCli = KartSolver.createState(targetProf, targetSrv.pos, 0.0)
			targetCli.linVel = { x = crossVx, y = 0.0, z = fwdVz }
			targetCli.speed = fwdVz
			local cliExploded = false
			local tProxyCli =
				KartSolver.makeFlyableProxy(GreyboxProtocol.resolveNumericKartId("ai_2", 1), targetCli, 1, "best")
			tProxyCli.onExplode = function()
				cliExploded = true
			end
			local sProxyCli = KartSolver.makeFlyableProxy(1, shooterSrv, 2, "best")

			local srvHitTick = -1
			local cliHitTick = -1
			for tick = 1, 80 do
				targetSrv.prevPos = { x = targetSrv.pos.x, y = targetSrv.pos.y, z = targetSrv.pos.z }
				targetSrv.pos.x += targetSrv.linVel.x * dt
				targetSrv.pos.z += targetSrv.linVel.z * dt
				KartSolver.refreshFlyableProxy(tProxySrv, targetSrv, 1)
				Flyable.step(srvFly, { sProxySrv, tProxySrv }, flatWorldQuery, dt, nil, tick)

				targetCli.prevPos = { x = targetCli.pos.x, y = targetCli.pos.y, z = targetCli.pos.z }
				targetCli.pos.x += targetCli.linVel.x * dt
				targetCli.pos.z += targetCli.linVel.z * dt
				KartSolver.refreshFlyableProxy(tProxyCli, targetCli, 1)
				Flyable.step(cliFly, { sProxyCli, tProxyCli }, flatWorldQuery, dt, nil, tick)

				if srvHitTick < 0 and targetSrv.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION then
					srvHitTick = tick
				end
				if cliHitTick < 0 and cliExploded then
					cliHitTick = tick
				end
				if srvHitTick > 0 and cliHitTick > 0 then
					break
				end
			end

			assertTrue(srvHitTick > 0, string.format("shot #%d missed on server", idx))
			assertTrue(
				srvHitTick == cliHitTick,
				string.format("shot #%d server/client mismatch (srv=%d, cli=%d)", idx, srvHitTick, cliHitTick)
			)
			assertTrue(
				targetSrv.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION,
				string.format("shot #%d expected EXPLOSION, got %d", idx, targetSrv.itemEffect.effectType)
			)
			hits += 1
		end
		assertTrue(hits == 20, string.format("expected 20/20 hits, got %d", hits))

		-- Verify grazing miss strictly outside bowling RADIUS (0.44 m) does NOT false-hit
		local hitOut, _ = Flyable.segmentIntersectsExpandedOBB(
			{ x = 0.70, y = 0.0, z = -2.0 },
			{ x = 0.70, y = 0.0, z = 2.0 },
			{ x = 0.2295, y = 0.3456, z = 0.5760 },
			ItemTuning.bowling.RADIUS
		)
		assertTrue(not hitOut, "grazing miss outside 0.44 m radius should not register hit")
	end,
})

table.insert(tests, {
	name = "GreyboxProtocol round-trips isExploding and resolveNumericKartId matches server IDs",
	fn = function()
		assertTrue(GreyboxProtocol.resolveNumericKartId("Dummy_1") == -1001, "Dummy_1 -> -1001")
		assertTrue(GreyboxProtocol.resolveNumericKartId("ai_2") == -102, "ai_2 -> -102")
		assertTrue(GreyboxProtocol.resolveNumericKartId("ai_3") == -103, "ai_3 -> -103")
		assertTrue(GreyboxProtocol.resolveNumericKartId("local_p2") == -2, "local_p2 -> -2")
		assertTrue(GreyboxProtocol.resolveNumericKartId("7225229891") == 7225229891, "UserId numeric")

		local st = KartSolver.createState(KartTuning.buildProfileForKart("tux", "best"))
		local snap = KartSolver.captureNetState(st)
		local pkt = GreyboxProtocol.packSnapshot(1, 1, 1, snap, "", {
			{
				id = "ai_2",
				kartId = "amanda",
				pos = { 1, 2, 3 },
				rot = { 1, 0, 0, 0 },
				linVel = { 0, 0, 0 },
				speed = 0,
				steer = 0,
				attachmentType = 0,
				plungerFaceTicks = 0,
				isSquashed = false,
				isExploding = true,
				rank = 2,
			},
		})
		local unpacked = GreyboxProtocol.unpackSnapshot(pkt, "")
		assertTrue(unpacked ~= nil and unpacked.remoteKarts ~= nil, "unpacked remoteKarts")
		local rk = (unpacked :: any).remoteKarts[1]
		assertTrue(rk.isExploding == true, "isExploding round-trip true")
		assertTrue(rk.isSquashed == false, "isSquashed round-trip false")
	end,
})

-- Kart-kart contact under sustained throttle / nitro (src/physics/physics.cpp:L438-L558)

local flatQuery = {
	raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, maxDist: number)
		if dir.y < -0.5 and origin.y >= 0.0 and origin.y + dir.y * maxDist <= 0.0 then
			local t = -origin.y / dir.y
			return {
				point = { x = origin.x + dir.x * t, y = 0.0, z = origin.z + dir.z * t },
				normal = { x = 0, y = 1, z = 0 },
				distance = t,
				materialName = "road.jpg",
			}
		end
		return nil
	end,
}

local MAX_POST_PEN = 1e-3
local RAM_TICKS = 240

local function makeInput(accel: number, brake: boolean, nitro: boolean): KartSolver.KartInput
	return {
		accel = accel,
		brake = brake,
		steer = 0.0,
		drift = false,
		nitro = nitro,
		fire = false,
		lookBack = false,
	}
end

local function makeKart(x: number, z: number, yaw: number, speed: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	local k = KartSolver.createState(prof, { x = x, y = 0.30, z = z }, yaw)
	k.linVel = { x = math.sin(yaw) * speed, y = 0.0, z = math.cos(yaw) * speed }
	k.speed = speed
	return k
end

type Rammer = {
	state: KartSolver.KartState,
	throttle: boolean,
	holdYaw: number?, -- steer to keep pushing along this heading
}

-- Sign of the steer input that turns a kart toward +yaw.
local function steerSignForPositiveYaw(): number
	local k = makeKart(0, 0, 0, 10.0)
	local input = makeInput(1.0, false, false)
	input.steer = 1.0
	for _ = 1, 60 do
		KartSolver.step(k, input, flatQuery :: any, FixedStep.FIXED_DT)
	end
	local _, _, fwd = Math3D.quatBasis(k.rot)
	return if fwd.x > 0 then 1.0 else -1.0
end

-- Steps every kart, then resolves once per tick exactly as the server does. `pairsAhead` lists pairs with an
-- axis between them. Their order along it may only swap while they are a full kart width apart sideways
-- (driving around); swapping any closer means one went through the other.
local function runRam(
	label: string,
	rammers: { Rammer },
	pairsAhead: { { a: number, b: number, axisX: number, axisZ: number } },
	useNitro: boolean
)
	local dt = FixedStep.FIXED_DT
	local steerSign = steerSignForPositiveYaw()
	local participants: { KartSolver.CollisionParticipant } = {}
	for i, r in rammers do
		table.insert(participants, { id = i, state = r.state })
		if useNitro and r.throttle then
			KartSolver.addNitro(r.state, 20.0)
		end
	end
	local contacts = 0
	local prevRel: { { x: number, z: number } } = {}
	for pairIdx, p in pairsAhead do
		local a = rammers[p.a].state
		local b = rammers[p.b].state
		prevRel[pairIdx] = { x = b.pos.x - a.pos.x, z = b.pos.z - a.pos.z }
	end
	for tick = 1, RAM_TICKS do
		for _, r in rammers do
			local input = makeInput(if r.throttle then 1.0 else 0.0, not r.throttle, useNitro and r.throttle)
			if r.holdYaw ~= nil then
				local _, _, fwd = Math3D.quatBasis(r.state.rot)
				local err = r.holdYaw - math.atan2(fwd.x, fwd.z)
				input.steer = math.clamp(steerSign * err * 4.0, -1.0, 1.0)
			end
			KartSolver.step(r.state, input, flatQuery :: any, dt)
		end
		local count, hitPairs, residual = KartSolver.resolveKartKartPenetration(participants)
		contacts += count
		KartSolver.applyKartKartEffects(hitPairs, { numKarts = #participants, applyAttachments = true })
		local ctx = string.format("%s nitro=%s tick=%d", label, tostring(useNitro), tick)
		assertTrue(residual <= MAX_POST_PEN, string.format("%s residual penetration %.5f m", ctx, residual))
		for pairIdx, p in pairsAhead do
			local a = rammers[p.a].state
			local b = rammers[p.b].state
			local relX = b.pos.x - a.pos.x
			local relZ = b.pos.z - a.pos.z
			local last = prevRel[pairIdx]
			local jump = math.sqrt((relX - last.x) ^ 2 + (relZ - last.z) ^ 2)
			assert(jump < 0.7, string.format("%s relative position jumped %.3f m", ctx, jump))
			local along = relX * p.axisX + relZ * p.axisZ
			local lastAlong = last.x * p.axisX + last.z * p.axisZ
			if (along < 0) ~= (lastAlong < 0) then
				local perp = math.abs(relX * p.axisZ - relZ * p.axisX)
				local kartWidth = 0.5 * (a.profile.width + b.profile.width)
				assert(perp >= 0.95 * kartWidth, string.format("%s passed through (sideways gap %.3f m)", ctx, perp))
			end
			prevRel[pairIdx] = { x = relX, z = relZ }
		end
	end
	assertTrue(contacts > 0, string.format("%s nitro=%s never made contact", label, tostring(useNitro)))
end

local function ramTest(
	name: string,
	build: () -> ({ Rammer }, { { a: number, b: number, axisX: number, axisZ: number } })
)
	table.insert(tests, {
		name = "sustained ram (240 ticks, throttle and nitro): " .. name,
		fn = function()
			for _, useNitro in { false, true } do
				local rammers, pairsAhead = build()
				runRam(name, rammers, pairsAhead, useNitro)
			end
		end,
	})
end

ramTest("rear-end into a braked kart", function()
	return {
		{ state = makeKart(0, 0, 0, 25.0), throttle = true },
		{ state = makeKart(0, 2.0, 0, 0.0), throttle = false },
	}, { { a = 1, b = 2, axisX = 0, axisZ = 1 } }
end)

ramTest("head-on aligned", function()
	return {
		{ state = makeKart(0, 0, 0, 30.0), throttle = true },
		{ state = makeKart(0, 3.0, math.pi, 30.0), throttle = true },
	}, { { a = 1, b = 2, axisX = 0, axisZ = 1 } }
end)

ramTest("head-on with 0.5 m lateral offset", function()
	return {
		{ state = makeKart(0, 0, 0, 30.0), throttle = true },
		{ state = makeKart(0.5, 3.0, math.pi, 30.0), throttle = true },
	}, { { a = 1, b = 2, axisX = 0, axisZ = 1 } }
end)

ramTest("45 degree T-bone into a braked kart", function()
	return {
		{ state = makeKart(0, 0, 0, 30.0), throttle = true },
		{ state = makeKart(0.2, 2.5, math.pi / 4, 0.0), throttle = false },
	}, { { a = 1, b = 2, axisX = 0, axisZ = 1 } }
end)

ramTest("45 degree converging paths", function()
	local s = math.sin(math.pi / 4)
	local len = math.sqrt((3.0 * s) ^ 2 + (3.0 * s + 3.0) ^ 2)
	return {
		{ state = makeKart(0, -3.0, 0, 28.0), throttle = true },
		{ state = makeKart(3.0 * s, 3.0 * s, math.pi * 1.25, 28.0), throttle = true },
	}, { { a = 1, b = 2, axisX = 3.0 * s / len, axisZ = (3.0 * s + 3.0) / len } }
end)

ramTest("side-by-side steering into each other", function()
	return {
		{ state = makeKart(0, 0, 0.12, 25.0), throttle = true, holdYaw = 0.12 },
		{ state = makeKart(1.1, 0, -0.12, 25.0), throttle = true, holdYaw = -0.12 },
	}, { { a = 1, b = 2, axisX = 1, axisZ = 0 } }
end)

ramTest("3-kart sandwich", function()
	return {
		{ state = makeKart(0, 0, 0, 30.0), throttle = true },
		{ state = makeKart(0.1, 2.0, 0, 0.0), throttle = false },
		{ state = makeKart(-0.1, 4.0, math.pi, 30.0), throttle = true },
	}, {
		{ a = 1, b = 2, axisX = 0, axisZ = 1 },
		{ a = 2, b = 3, axisX = 0, axisZ = 1 },
		{ a = 1, b = 3, axisX = 0, axisZ = 1 },
	}
end)

ramTest("4-kart pile-up", function()
	return {
		{ state = makeKart(0, 0, 0, 30.0), throttle = true },
		{ state = makeKart(0, 1.44, 0, 0.0), throttle = false },
		{ state = makeKart(0, 2.88, 0, 0.0), throttle = false },
		{ state = makeKart(0, 4.32, math.pi, 30.0), throttle = true },
	}, {
		{ a = 1, b = 2, axisX = 0, axisZ = 1 },
		{ a = 2, b = 3, axisX = 0, axisZ = 1 },
		{ a = 3, b = 4, axisX = 0, axisZ = 1 },
	}
end)

local function resolveWithEffects(
	participants: { KartSolver.CollisionParticipant },
	applyAttachments: boolean
): { KartSolver.KartKartHitPair }
	local _, hitPairs = KartSolver.resolveKartKartPenetration(participants)
	KartSolver.applyKartKartEffects(hitPairs, { numKarts = #participants, applyAttachments = applyAttachments })
	return hitPairs
end

table.insert(tests, {
	name = "contact face comes from start-of-tick positions, not the shallowest axis",
	fn = function()
		local a = makeKart(0, 0, 0, 30.0)
		local width = a.profile.width
		local length = a.profile.length
		local b = makeKart(0.9 * width, length - 0.2, 0, 0.0)
		a.prevPos = { x = 0, y = 0.30, z = -0.25 }
		local hitPairs = resolveWithEffects({ { id = 1, state = a }, { id = 2, state = b } }, false)
		assertTrue(#hitPairs == 1, "one contact")
		assertTrue(hitPairs[1].nz > 0.99, "normal is the rear-end face")
		assertTrue(math.abs(a.pos.x) < 1e-9, "no sideways shove")
		assertTrue(b.pos.z - a.pos.z >= length - MAX_POST_PEN, "separated along travel")

		-- A teleport says nothing about the face: fall back to the minimum-penetration axis
		local c = makeKart(0, 0, 0, 0.0)
		local d = makeKart(0.9 * width, length - 0.2, 0, 0.0)
		c.prevPos = { x = 0, y = 0.30, z = -50.0 }
		local teleportPairs = resolveWithEffects({ { id = 1, state = c }, { id = 2, state = d } }, false)
		assertTrue(teleportPairs[1].nx > 0.99, "teleport uses the shallowest axis")
	end,
})

table.insert(tests, {
	name = "kart-kart push follows STK left/right selection along each kart's own local X",
	fn = function()
		local impulse = KartTuning.collision.kartImpulse
		-- Side by side, facing +X, offset along Z: pushes must be along Z (their lateral axis)
		for _, yaw in { 0.0, math.pi / 2 } do
			local right = Math3D.quatBasis(Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw))
			local a = makeKart(0, 0, yaw, 10.0)
			local b = makeKart(right.x * 0.6, right.z * 0.6, yaw, 10.0)
			resolveWithEffects({ { id = 1, state = a }, { id = 2, state = b } }, false)
			local aAlong = Math3D.dot(a.timedImpulsePerSec, right)
			local bAlong = Math3D.dot(b.timedImpulsePerSec, right)
			assertTrue(math.abs(aAlong + impulse) < 1e-6, "kart on the left is pushed left at 3000 N")
			assertTrue(math.abs(bAlong - impulse) < 1e-6, "kart on the right is pushed right at 3000 N")
			assertTrue(a.timedImpulseTicks == 12 and b.timedImpulseTicks == 12, "0.1 s push armed")
		end

		-- Speed ratio clamps to 1.25 and both factors are squared (physics.cpp:L477-L527)
		local slow = makeKart(0.6, 0, 0, 10.0)
		local fast = makeKart(0, 0, 0, 20.0)
		resolveWithEffects({ { id = 1, state = fast }, { id = 2, state = slow } }, false)
		assertTrue(math.abs(slow.timedImpulsePerSec.x - impulse * 1.25 ^ 2) < 1e-6, "slower right kart")
		assertTrue(math.abs(fast.timedImpulsePerSec.x + impulse * 0.8 ^ 2) < 1e-6, "faster left kart")

		-- Sideways ram: bonus capped at 2.0 before squaring (physics.cpp:L505-L523)
		local left = makeKart(0, 0, 0, 10.0)
		local rammer = makeKart(0.6, 0, 0, 10.0)
		left.linVel.x = 4.0
		rammer.linVel.x = -10.0
		resolveWithEffects({ { id = 1, state = left }, { id = 2, state = rammer } }, false)
		assertTrue(math.abs(left.timedImpulsePerSec.x + impulse * 4.0) < 1e-6, "ramming bonus on left kart")
		assertTrue(math.abs(rammer.timedImpulsePerSec.x - impulse) < 1e-6, "no bonus on the rammer")
	end,
})

table.insert(tests, {
	name = "kart-kart restitution is the product of both karts' speed-indexed values",
	fn = function()
		local a = makeKart(0, 0, 0, 20.0)
		local b = makeKart(0, 1.3, math.pi, 20.0)
		b.speed = 20.0
		resolveWithEffects({ { id = 1, state = a }, { id = 2, state = b } }, false)
		-- restitution(20) = 0.2, so e = 0.04 and equal masses leave at 0.8 m/s each
		assertTrue(math.abs(a.linVel.z + 0.8) < 1e-6, string.format("a vz=%.4f", a.linVel.z))
		assertTrue(math.abs(b.linVel.z - 0.8) < 1e-6, string.format("b vz=%.4f", b.linVel.z))
	end,
})

local function giveBomb(k: KartSolver.KartState)
	k.attachmentType = ItemTuning.ATTACHMENT_BOMB
	k.attachmentTicksLeft = 1200
end

-- Overlapping side-by-side pair, re-created each call so every call is a fresh contact.
local function touch(a: KartSolver.KartState, b: KartSolver.KartState, numKarts: number, applyAttachments: boolean?)
	a.pos = { x = 0, y = 0.30, z = 0 }
	b.pos = { x = 0.6, y = 0.30, z = 0 }
	a.prevPos = table.clone(a.pos)
	b.prevPos = table.clone(b.pos)
	local _, hitPairs = KartSolver.resolveKartKartPenetration({ { id = 1, state = a }, { id = 2, state = b } })
	KartSolver.applyKartKartEffects(hitPairs, { numKarts = numKarts, applyAttachments = applyAttachments ~= false })
end

table.insert(tests, {
	name = "bomb pass on kart contact follows Attachment::handleCollisionWithKart",
	fn = function()
		local none = ItemTuning.ATTACHMENT_NONE
		local bomb = ItemTuning.ATTACHMENT_BOMB

		local a, b = makeKart(0, 0, 0, 0.0), makeKart(0.6, 0, 0, 0.0)
		giveBomb(a)
		touch(a, b, 3)
		assertTrue(a.attachmentType == none and b.attachmentType == bomb, "passed to the other kart")
		assertTrue(b.attachmentTicksLeft == 1200 and b.attachmentPrevOwnerId == 1, "timer and owner carried")
		touch(a, b, 3)
		assertTrue(b.attachmentType == bomb, "no hand-back to previous owner with 3 karts")
		touch(a, b, 2)
		assertTrue(a.attachmentType == bomb and b.attachmentType == none, "2 karts may swap back")

		local c, d = makeKart(0, 0, 0, 0.0), makeKart(0.6, 0, 0, 0.0)
		giveBomb(c)
		giveBomb(d)
		touch(c, d, 4)
		assertTrue(c.attachmentTicksLeft == 0 and d.attachmentTicksLeft == 0, "two bombs explode")

		local e, f = makeKart(0, 0, 0, 0.0), makeKart(0.6, 0, 0, 0.0)
		giveBomb(e)
		f.attachmentType = ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
		f.attachmentTicksLeft = 600
		touch(e, f, 4)
		assertTrue(e.attachmentType == bomb, "shield blocks the pass")
		assertTrue(not KartSolver.isShielded(f), "shield is used up")

		local g, h = makeKart(0, 0, 0, 0.0), makeKart(0.6, 0, 0, 0.0)
		giveBomb(g)
		touch(g, h, 4, false)
		assertTrue(g.attachmentType == bomb and h.attachmentType == none, "client prediction leaves attachments")
		assertTrue(h.timedImpulseTicks > 0, "client still predicts the push")
	end,
})

table.insert(tests, {
	name = "pile-up passes the bomb once per contact and pairs created by correction get no effects",
	fn = function()
		local k1 = makeKart(0, 0, 0, 30.0)
		local k2 = makeKart(0, 1.44, 0, 0.0)
		local k3 = makeKart(0, 2.88, 0, 0.0)
		local k4 = makeKart(0, 4.32, math.pi, 30.0)
		giveBomb(k1)
		local participants = {
			{ id = 1, state = k1 },
			{ id = 2, state = k2 },
			{ id = 3, state = k3 },
			{ id = 4, state = k4 },
		}
		local inputs = { makeInput(1.0, false, true), makeInput(0, false, false) }
		for tick = 1, 120 do
			KartSolver.step(k1, inputs[1], flatQuery :: any, FixedStep.FIXED_DT)
			KartSolver.step(k2, inputs[2], flatQuery :: any, FixedStep.FIXED_DT)
			KartSolver.step(k3, inputs[2], flatQuery :: any, FixedStep.FIXED_DT)
			KartSolver.step(k4, inputs[1], flatQuery :: any, FixedStep.FIXED_DT)
			resolveWithEffects(participants, true)
			if tick == 1 then
				assertTrue(k2.attachmentType == ItemTuning.ATTACHMENT_BOMB, "bomb went k1 -> k2 only")
			end
			assertTrue(k1.attachmentType == ItemTuning.ATTACHMENT_NONE, "bomb never returns to k1")
			local holders = 0
			for _, p in participants do
				if p.state.attachmentType == ItemTuning.ATTACHMENT_BOMB then
					holders += 1
				end
			end
			assertTrue(holders == 1, "exactly one bomb exists")
		end
	end,
})

return tests
