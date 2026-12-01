--!strict
-- tests/AIRoutes.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local AIController = require("../src/shared/ai/AIController")
local AIWorld = require("./support/AIWorld")
local CheckManager = require("../src/shared/race/CheckManager")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local SandtrackData = require("../src/shared/track/SandtrackData")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local tests = {}

table.insert(tests, {
	name = "route choice and rngState survive capture/pack/unpack/apply/replay bit-identically",
	fn = function()
		local prof = KartTuning.buildProfile("medium", "best")
		local pts = SandtrackData.drivelineQuadCenters
		local branches = SandtrackData.drivelineBranches :: any
		local s1 = KartSolver.createState(
			prof,
			SandtrackData.startTransforms[2].pos,
			SandtrackData.startTransforms[2].yawRad,
			424242
		)
		local ai1 = AIController.createState(pts, s1.pos, 424242, branches, "best")

		local netKart = KartSolver.captureNetState(s1)
		local packed, _ = GreyboxProtocol.packSnapshot(1, 0, 1, netKart, "")
		local unpacked = GreyboxProtocol.unpackSnapshot(packed, nil)
		assertTrue(unpacked ~= nil, "unpackSnapshot failed")
		local netAI = AIController.captureNet(ai1)

		local s2 = KartSolver.createState(
			prof,
			SandtrackData.startTransforms[2].pos,
			SandtrackData.startTransforms[2].yawRad,
			999999
		)
		KartSolver.applyNetState(s2, (unpacked :: GreyboxProtocol.TelemetryPacket).netState)
		local ai2 = AIController.createState(pts, s2.pos, 999999, branches, "best")
		AIController.applyNet(ai2, netAI)

		assertTrue(s1.rngState == s2.rngState, "KartState.rngState mismatch after protocol round-trip")
		assertTrue(ai1.lateralOffsetM == ai2.lateralOffsetM, "lateralOffsetM mismatch")
		assertTrue(ai1.plannedShortcut == ai2.plannedShortcut, "plannedShortcut mismatch")

		-- Replay 120 ticks identically
		for _ = 1, 120 do
			local in1 = AIController.computeInput(ai1, s1, pts, 1 / 120, nil, { difficulty = "best" }, branches)
			local in2 = AIController.computeInput(ai2, s2, pts, 1 / 120, nil, { difficulty = "best" }, branches)
			assertTrue(math.abs(in1.steer - in2.steer) < 1e-12, "replayed steer diverged")
			assertTrue(in1.accel == in2.accel and in1.drift == in2.drift, "replayed input flags diverged")
		end
		assertTrue(s1.rngState == s2.rngState, "post-replay rngState diverged")
	end,
})

table.insert(tests, {
	name = "AI watchdog state survives the netstate round trip",
	fn = function()
		local pts = AIWorld.squareTrack()
		local a = AIWorld.racer(pts, 24.0, 0.0, math.pi * 0.5, 0.0)
		a.kart.aiStuckTicks = 117
		a.ai.crashTicks = { 300, 360, 420 }
		local packed, _ = GreyboxProtocol.packSnapshot(1, 0, 1, KartSolver.captureNetState(a.kart), "")
		local unpacked = GreyboxProtocol.unpackSnapshot(packed, nil)
		assertTrue(unpacked ~= nil, "unpackSnapshot failed")
		local netAI = AIController.captureNet(a.ai)
		local b = AIWorld.racer(pts, 24.0, 0.0, math.pi * 0.5, 0.0)
		KartSolver.applyNetState(b.kart, (unpacked :: GreyboxProtocol.TelemetryPacket).netState)
		AIController.applyNet(b.ai, netAI)
		assertTrue(b.kart.aiStuckTicks == 117, "aiStuckTicks mismatch")
		assertTrue(table.concat(b.ai.crashTicks, ",") == "300,360,420", "crashTicks mismatch")
		a.ai.crashTicks[1] = 1
		assertTrue(netAI.crashTicks[1] == 300 and b.ai.crashTicks[1] == 300, "crashTicks must be copied")
	end,
})

table.insert(tests, {
	name = "closed-loop AI with a mid-run spin is deterministic and keeps driving forward",
	fn = function()
		local function run(): (string, number, number)
			local pts = AIWorld.squareTrack()
			local r = AIWorld.racer(pts, 6.0, 0.0, math.pi * 0.5, 0.0)
			local trace: { string } = {}
			local wrongWay = 0
			for tick = 1, 3600 do
				if tick == 600 then
					local v = r.kart.linVel
					local yaw = math.atan2(v.x, v.z) + math.rad(160)
					AIWorld.place(r.kart, r.kart.pos.x, r.kart.pos.z, yaw, v.x, v.z)
				end
				local speedBefore = r.kart.speed
				local input = AIWorld.step(r)
				assertTrue(not (input.brake and speedBefore <= 0.0), "brake held while reversing")
				if tick > 960 and AIWorld.isWrongWay(r) then
					wrongWay += 1
				end
				table.insert(trace, string.format("%.17g %s %s", input.steer, tostring(input.brake), input.skidControl))
			end
			return table.concat(trace, ";"), r.ai.totalDistance, wrongWay
		end
		local traceA, distA, wrongA = run()
		local traceB, distB, _ = run()
		assertTrue(traceA == traceB and distA == distB, "closed-loop replay diverged")
		assertTrue(wrongA == 0, "wrong-way ticks after recovery: " .. wrongA)
		assertTrue(distA > AIWorld.SPACING * AIWorld.SIDE_NODES * 4, "AI must complete more than a lap: " .. distA)
	end,
})

table.insert(tests, {
	name = "different seeds yield different routes and distinct lateral offsets",
	fn = function()
		local pts = SandtrackData.drivelineQuadCenters
		local branches = SandtrackData.drivelineBranches :: any
		local sawMain = false
		local sawShortcut = false
		local offsets: { [string]: boolean } = {}
		for i = 1, 30 do
			local seed = 10007 + i * 7919
			local ai =
				AIController.createState(pts, SandtrackData.startTransforms[2].pos, seed, branches, "intermediate")
			if ai.plannedShortcut then
				sawShortcut = true
			else
				sawMain = true
			end
			offsets[string.format("%.4f", ai.lateralOffsetM)] = true
		end
		assertTrue(sawMain and sawShortcut, "expected both MAIN and SHORTCUT routes across seeds")
		local uniqueOffsets = 0
		for _ in pairs(offsets) do
			uniqueOffsets += 1
		end
		assertTrue(uniqueOffsets >= 20, "expected distinct lateral offsets across seeds")
	end,
})

table.insert(tests, {
	name = "difficulty shifts shortcut frequency measurably across 1000 samples",
	fn = function()
		local pts = SandtrackData.drivelineQuadCenters
		local branches = SandtrackData.drivelineBranches :: any
		local function measure(diff: string): number
			local count = 0
			for i = 1, 1000 do
				local ai =
					AIController.createState(pts, SandtrackData.startTransforms[2].pos, 5000 + i * 313, branches, diff)
				if ai.plannedShortcut then
					count += 1
				end
			end
			return count
		end
		local nNovice = measure("novice")
		local nInter = measure("intermediate")
		local nExpert = measure("expert")
		local nBest = measure("best")
		assertTrue(
			nNovice < nInter and nInter < nExpert and nExpert < nBest,
			string.format(
				"expected novice(%d) < intermediate(%d) < expert(%d) < best(%d)",
				nNovice,
				nInter,
				nExpert,
				nBest
			)
		)
	end,
})

table.insert(tests, {
	name = "temple shortcut route satisfies ordered checkpoints and increments lap",
	fn = function()
		local pts = SandtrackData.drivelineQuadCenters
		local br = SandtrackData.drivelineBranches[1]
		local route: { { x: number, y: number, z: number } } = {}
		for i = 1, br.fromQuad + 1 do
			route[#route + 1] = { x = pts[i].x, y = -141.0, z = pts[i].z }
		end
		for _, p in ipairs(br.points) do
			route[#route + 1] = { x = p.x, y = -141.0, z = p.z }
		end
		for i = br.toQuad + 1, #pts do
			route[#route + 1] = { x = pts[i].x, y = -141.0, z = pts[i].z }
		end
		route[#route + 1] = { x = pts[1].x, y = -141.0, z = pts[1].z }

		local prog = CheckManager.initKartProgress(
			SandtrackData.checkpoints :: any,
			SandtrackData.startTransforms[1].pos,
			SandtrackData.startTransforms[1].yawRad
		)
		local lapBefore = prog.lap
		local prev = SandtrackData.startTransforms[1].pos
		for tick, cur in ipairs(route) do
			CheckManager.stepKart(prog, SandtrackData.checkpoints :: any, prev, cur, tick, 5)
			prev = cur
		end
		assertTrue(prog.lap == lapBefore + 1, string.format("expected lap %d, got %d", lapBefore + 1, prog.lap))
	end,
})

return tests
