--!strict
-- tests/MapFixes.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local AIController = require("../src/shared/ai/AIController")
local CheckManager = require("../src/shared/race/CheckManager")
local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local tests: { TestCase } = {
	{
		name = "TrackObjectWorld.evalCondition handles reverse, maybeLater, and networking flags",
		fn = function()
			check(TrackObjectWorld.evalCondition("isTForward", false, "NORMAL_RACE"), "isTForward forward")
			check(not TrackObjectWorld.evalCondition("isTForward", true, "NORMAL_RACE"), "isTForward reverse")
			check(not TrackObjectWorld.evalCondition("isTReverse", false, "NORMAL_RACE"), "isTReverse forward")
			check(TrackObjectWorld.evalCondition("isTReverse", true, "NORMAL_RACE"), "isTReverse reverse")
			check(not TrackObjectWorld.evalCondition("maybeLater", false, "NORMAL_RACE"), "maybeLater always false")
			check(not TrackObjectWorld.evalCondition("isNetworkingR", false, "NORMAL_RACE"), "isNetworkingR forward")
			check(TrackObjectWorld.evalCondition("isNetworkingR", true, "NORMAL_RACE"), "isNetworkingR reverse")
			check(TrackObjectWorld.evalCondition("isNetworkingF", false, "NORMAL_RACE"), "isNetworkingF forward")
		end,
	},
	{
		name = "TrackObjectWorld vertical piston bounce launches kart upward cleanly",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local state = KartSolver.createState(prof, { x = 0, y = 1.1, z = 0 }, 0)
			state.linVel = { x = 0, y = 0, z = -12.0 }
			local world = TrackObjectWorld.create({
				{
					id = "PlungerBoing",
					kind = "mover",
					shape = "box",
					half = { 4.5, 1.0, 4.5 },
					center = { 0, 0, 0 },
					pos = { 0, 1.0, 0 },
					hpr = { 0, 0, 0 },
					curves = {
						{
							channel = "LocY",
							interpolation = "linear",
							extend = "cyclic",
							points = {
								{ 0.0, 0.0, 0.0, 0.0 },
								{ 10.0, 4.0, 4.0, 4.0 },
							},
						},
					},
				},
			})
			TrackObjectWorld.setMoverTick(world, 60)
			local events = TrackObjectWorld.collideKart(world, state, 60)
			check(#events == 1 and events[1].effect == "bounce", "expected bounce effect from rising plunger")
			check(state.linVel.y >= 14.0, string.format("expected launch vy >= 14, got %.2f", state.linVel.y))
			check(not state.isOnGround, "kart should be airborne after plunger launch")
			check(state.linVel.z <= -11.9, "forward momentum preserved without sideways wall shove")
		end,
	},
	{
		name = "TrackObjectWorld subBoxes allow passing through open gaps and collide with solid planks",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local world = TrackObjectWorld.create({
				{
					id = "anim8",
					kind = "mover",
					shape = "box",
					half = { 10.0, 3.0, 10.0 },
					center = { 0, 0, 0 },
					pos = { 0, 0, 0 },
					hpr = { 0, 0, 0 },
					subBoxes = {
						{ pos = { -9.5, 0, 0 }, half = { 0.5, 3.0, 10.0 } },
						{ pos = { 0, 0, -9.5 }, half = { 10.0, 3.0, 0.5 } },
					},
				},
			})
			local body = world.byId["anim8"]
			check(body ~= nil, "anim8 body exists")

			-- Kart in the wide open interior of the L-shape: no contact!
			local openKart = KartSolver.createState(prof, { x = 3.0, y = 0.5, z = 3.0 }, 0)
			local dOpen = TrackObjectWorld.testContact(body, openKart)
			check(dOpen == nil, "open interior of L-shaped subBoxes must not collide")

			-- Kart touching the solid left plank at x = -9.5: contact!
			local wallKart = KartSolver.createState(prof, { x = -9.2, y = 0.5, z = 0.0 }, 0)
			local dWall = TrackObjectWorld.testContact(body, wallKart)
			check(dWall ~= nil and dWall > 0, "solid plank of subBoxes must collide")
		end,
	},
	{
		name = "CheckManager branch progress interpolation keeps xuniav branch quads valid past midpoint",
		fn = function()
			local mainPts = {}
			for i = 1, 92 do
				table.insert(mainPts, { x = i * 5.0, y = 0.0, z = 0.0 })
			end
			local checkpoints = {
				{
					id = 0,
					kind = "lap",
					otherIds = { 1 },
					sameGroup = { 0 },
					p1 = { x = 5, y = 0, z = -10 },
					p2 = { x = 5, y = 0, z = 10 },
				},
				{
					id = 1,
					kind = "activate",
					otherIds = { 2 },
					sameGroup = { 1 },
					p1 = { x = 140, y = 0, z = -10 },
					p2 = { x = 140, y = 0, z = 10 },
				},
				{
					id = 2,
					kind = "activate",
					otherIds = { 0 },
					sameGroup = { 2 },
					p1 = { x = 315, y = 0, z = -10 },
					p2 = { x = 315, y = 0, z = 10 },
				},
			}
			local brPts = {}
			for i = 1, 100 do
				table.insert(brPts, { x = 80.0 + i * 3.0, y = 0.0, z = 20.0 })
			end
			local branches = {
				{ fromQuad = 16, toQuad = 88, points = brPts },
			}
			-- Midpoint of branch (quadIdx = 50 of 100) maps past main_q = 28 into checkpoint group 1->2!
			local allowed = CheckManager.isQuadAllowedForProgress(50, 0, 2, checkpoints, mainPts, 1, branches)
			check(allowed, "mid-branch quad must be allowed after checkpoint 1 on long xuniav-style branch")
		end,
	},
	{
		name = "CheckManager.verifyRescuePlacement steps back from ungrounded gap onto solid floor",
		fn = function()
			local mainPts = {}
			for i = 1, 10 do
				table.insert(mainPts, { x = i * 5.0, y = 0.0, z = 0.0 })
			end
			-- Solid ground only for x <= 20; gap at x = 25..35
			local query = {
				raycast = function(origin: any, dir: any, length: number): any?
					if dir.y < 0 and origin.x <= 22.0 and origin.y >= 0.0 and origin.y + dir.y * length <= 0.0 then
						return {
							point = { x = origin.x, y = 0.0, z = origin.z },
							normal = { x = 0, y = 1, z = 0 },
							distance = origin.y,
							materialName = "road.jpg",
						}
					end
					return nil
				end,
			}
			local snapped, _, ok =
				CheckManager.verifyRescuePlacement({ x = 30.0, y = 0.5, z = 0.0 }, 0.0, mainPts, query, 0.8)
			check(ok, "verifyRescuePlacement should succeed after stepping back to solid ground")
			check(snapped.x <= 22.0, string.format("expected snapped.x <= 22.0, got %.2f", snapped.x))
		end,
	},
	{
		name = "bouncy-plungers grounded riding kart launches cleanly and never shoves sideways on descending phase",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local world = TrackObjectWorld.create({
				{
					id = "PlungerBoing",
					kind = "mover",
					shape = "cylinder",
					half = { 9.0, 1.0, 9.0 },
					center = { 0, 0, 0 },
					pos = { 0, 3.0, 0 },
					hpr = { 0, 0, 0 },
					fps = 25,
					curves = {
						{
							channel = "LocY",
							interpolation = "linear",
							extend = "cyclic",
							points = {
								{ 1.0, 3.0, 3.0, 3.0 },
								{ 5.0, 2.0, 2.0, 2.0 },
								{ 11.0, 4.0, 4.0, 4.0 },
								{ 15.0, 3.0, 3.0, 3.0 },
							},
						},
					},
				},
			})
			local body = world.byId["PlungerBoing"]
			check(body.isBouncePad, "PlungerBoing must be detected as a bounce pad")
			check(body.peakUpVel >= 8.0, string.format("expected peakUpVel >= 8, got %.2f", body.peakUpVel))

			-- Grounded kart riding on top during rising phase (tick 36 ~ 0.30 s, between frame 5 and 11).
			TrackObjectWorld.setMoverTick(world, 36)
			local risingTopY = body.pos.y + body.half.y
			local kart = KartSolver.createState(prof, { x = 0, y = risingTopY + 0.29, z = 0 }, 0)
			kart.isOnGround = true
			kart.linVel = { x = 0, y = 0, z = -5.0 }
			local events = TrackObjectWorld.collideKart(world, kart, 36)
			check(#events == 1 and events[1].effect == "bounce", "grounded kart on rising plunger must bounce")
			check(kart.linVel.y >= 18.0, string.format("expected launch vy >= 18 m/s, got %.2f", kart.linVel.y))
			check(not kart.isOnGround, "kart must be airborne after bounce")

			-- Ballistic arc check under effective airborne gravity g_eff = 17.80665 m/s^2:
			-- Must clear PB4 (ΔY = +2.05 m, edge gap = 4.3 m at 5 m/s) and stay below cave ceiling (33.1 m).
			local gEff = 9.80665 + 4 * 2.0
			local apex = (kart.linVel.y * kart.linVel.y) / (2 * gEff)
			check(apex >= 9.0, string.format("expected apex >= 9 m, got %.2f", apex))
			check(9.5 + apex < 30.0, string.format("expected cave apex < 30 m (ceiling 33.1 m), got %.2f", 9.5 + apex))

			-- Descending phase (tick 10 ~ 0.083 s, moving downward from frame 1 to 5): zero sideways shove.
			TrackObjectWorld.setMoverTick(world, 10)
			local descKart = KartSolver.createState(prof, { x = 6.0, y = body.pos.y + 0.5, z = 0 }, 0)
			descKart.linVel = { x = 5.0, y = 0, z = 0 }
			local descEvents = TrackObjectWorld.collideKart(world, descKart, 10)
			check(#descEvents == 0, "descending plunger must not shove kart sideways")
			check(descKart.linVel.x >= 4.99, "horizontal speed preserved on descending plunger")
		end,
	},
	{
		name = "bridge-on-the-sea non-uniform parentScale keeps sky beam steep upward",
		fn = function()
			local world = TrackObjectWorld.create({
				{
					id = "skyBeam",
					kind = "visual",
					shape = "box",
					half = { 1.5, 67.3, 32.1 },
					center = { 0, 67.3, 0 },
					pos = { 0, 0.14, 0 },
					hpr = { -50, 0, 0 },
					scale = { 1, 1, 1 },
					parentPos = { 622.17, -2.0, -252.58 },
					parentHpr = { 0, 7.3, 0 },
					parentScale = { 1.0, 15.0, 1.0 },
					fps = 25,
					curves = {
						{
							channel = "RotX",
							interpolation = "linear",
							extend = "cyclic",
							points = {
								{ 1.0, -50.0, -50.0, -50.0 },
								{ 100.0, 0.0, 0.0, 0.0 },
								{ 200.0, -50.0, -50.0, -50.0 },
							},
						},
					},
				},
			})
			local body = world.byId["skyBeam"]
			local basePt = TrackObjectWorld.getScaledMoverPointAtTime(body, { x = 0, y = 0, z = 0 }, 0)
			local tipPt = TrackObjectWorld.getScaledMoverPointAtTime(body, { x = 0, y = 134.66, z = 0 }, 0)
			local dx, dy, dz = tipPt.x - basePt.x, tipPt.y - basePt.y, tipPt.z - basePt.z
			local horiz = math.sqrt(dx * dx + dz * dz)
			local tiltDeg = math.deg(math.atan2(horiz, dy))
			check(tiltDeg < 10.0, string.format("expected sky beam tilt < 10 deg, got %.2f deg", tiltDeg))
			check(dy > 1200.0, string.format("expected sky beam height > 1200, got %.1f", dy))
		end,
	},
	{
		name = "xuniav dynamic AI branch selection avoids blocked Door and lowered Elevator",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			-- Fork at quad 1 (0-based 0): Main straight along +Z, Branch along +X.
			local mainPts = {
				{ x = 0, y = 10, z = 0 },
				{ x = 0, y = 10, z = 10 },
				{ x = 0, y = 10, z = 20 },
				{ x = 0, y = 10, z = 30 },
				{ x = 0, y = 10, z = 40 },
			}
			local branches = {
				{
					fromQuad = 0,
					toQuad = 4,
					points = {
						{ x = 0, y = 10, z = 0 }, -- duplicate fromQuad point must be skipped
						{ x = 10, y = 10, z = 10 },
						{ x = 20, y = 10, z = 20 },
						{ x = 10, y = 10, z = 30 },
					},
				},
			}
			local makeDoorWorld = function(doorPos: { number })
				return TrackObjectWorld.create({
					{
						id = "Door",
						kind = "mover",
						shape = "box",
						half = { 2.5, 4.0, 1.0 },
						center = { 0, 0, 0 },
						pos = doorPos,
						hpr = { 0, 0, 0 },
						fps = 25,
						curves = {
							{
								channel = "LocY",
								interpolation = "linear",
								extend = "cyclic",
								points = {
									{ 1.0, doorPos[2], doorPos[2], doorPos[2] },
									{ 25.0, doorPos[2], doorPos[2], doorPos[2] },
								},
							},
						},
					},
				})
			end
			-- Right/Main blocked (door sits between q0 and q1 at z = 8): AI forced to pick Branch (choice 2 -> node 6)!
			local wBlockMain = makeDoorWorld({ 0, 11, 8 })
			local ks1 = KartSolver.createState(prof, { x = 0, y = 10, z = 0 }, 0)
			local ai1 = AIController.createState(mainPts, ks1.pos, 1, branches, "best")
			ai1.nextNodeChoices[1] = 1
			ai1.nextNodeIndex[1] = 2
			AIController.computeInput(ai1, ks1, mainPts, FixedStep.FIXED_DT, nil, {
				trackObjectWorld = wBlockMain,
			}, branches)
			check(
				ai1.nextNodeChoices[1] == 2 and ai1.nextNodeIndex[1] == 6,
				"must switch to branch when main is blocked by Door"
			)

			-- Branch blocked (door sits between q0 and branch node (10,10,10) at (8,11,8)): AI forced to pick Main (choice 1 -> node 2)!
			local wBlockBranch = makeDoorWorld({ 8, 11, 8 })
			local ks2 = KartSolver.createState(prof, { x = 0, y = 10, z = 0 }, 0)
			local ai2 = AIController.createState(mainPts, ks2.pos, 2, branches, "best")
			ai2.nextNodeChoices[1] = 2
			ai2.nextNodeIndex[1] = 6
			AIController.computeInput(ai2, ks2, mainPts, FixedStep.FIXED_DT, nil, {
				trackObjectWorld = wBlockBranch,
			}, branches)
			check(
				ai2.nextNodeChoices[1] == 1 and ai2.nextNodeIndex[1] == 2,
				"must switch to main when branch is blocked by Door"
			)

			-- Both open: bot keeps its chosen branch (allowing bots to split naturally).
			local wOpen = makeDoorWorld({ 500, 11, 500 })
			local ks3 = KartSolver.createState(prof, { x = 0, y = 10, z = 0 }, 0)
			local ai3 = AIController.createState(mainPts, ks3.pos, 3, branches, "best")
			ai3.nextNodeChoices[1] = 2
			ai3.nextNodeIndex[1] = 6
			AIController.computeInput(ai3, ks3, mainPts, FixedStep.FIXED_DT, nil, {
				trackObjectWorld = wOpen,
			}, branches)
			check(
				ai3.nextNodeChoices[1] == 2 and ai3.nextNodeIndex[1] == 6,
				"when both paths are open, bot preserves its RNG branch choice"
			)

			-- Elevator DOWN under main (q1 at z=10, y=10; deck top at y=3.22): AI diverts to Branch!
			local wElevDown = TrackObjectWorld.create({
				{
					id = "Elevator",
					kind = "mover",
					shape = "box",
					half = { 7.0, 1.0, 9.0 },
					center = { 0, 0, 0 },
					pos = { 0, 2.22, 10 },
					hpr = { 0, 0, 0 },
					fps = 25,
					curves = {
						{
							channel = "LocY",
							interpolation = "linear",
							extend = "cyclic",
							points = {
								{ 1.0, 2.22, 2.22, 2.22 },
								{ 25.0, 2.22, 2.22, 2.22 },
							},
						},
					},
				},
			})
			local ks4 = KartSolver.createState(prof, { x = 0, y = 10, z = 0 }, 0)
			local ai4 = AIController.createState(mainPts, ks4.pos, 4, branches, "best")
			ai4.nextNodeChoices[1] = 1
			ai4.nextNodeIndex[1] = 2
			AIController.computeInput(ai4, ks4, mainPts, FixedStep.FIXED_DT, nil, {
				trackObjectWorld = wElevDown,
			}, branches)
			check(
				ai4.nextNodeChoices[1] == 2 and ai4.nextNodeIndex[1] == 6,
				"must divert to branch when Elevator bridge deck is down"
			)
		end,
	},
	{
		name = "yenbas Turn 1 updateTrackCurve reports tight radius without trailing straight inflation",
		fn = function()
			local prof = KartTuning.buildProfileForKart("tux", "best")
			-- Subdivided 90-degree right turn (R ~ 8 m) followed by a long straight (+X).
			local pts = {
				{ x = 0.0, y = 0.1, z = 23.0 },
				{ x = 0.0, y = 0.1, z = 31.0 },
				{ x = 0.0, y = 0.1, z = 39.0 },
				{ x = 0.5, y = 0.1, z = 46.2 },
				{ x = 3.4, y = 0.1, z = 50.7 },
				{ x = 7.8, y = 0.1, z = 52.7 },
				{ x = 16.0, y = 0.1, z = 52.7 },
				{ x = 24.0, y = 0.1, z = 52.7 },
				{ x = 32.0, y = 0.1, z = 52.7 },
				{ x = 40.0, y = 0.1, z = 52.7 },
				{ x = 48.0, y = 0.1, z = 52.7 },
			}
			local ks = KartSolver.createState(prof, { x = 0.0, y = 0.1, z = 31.0 }, 0)
			local ai = AIController.createState(pts, ks.pos, 1, nil, "best")
			ks.speed = 23.0
			AIController.computeInput(ai, ks, pts, FixedStep.FIXED_DT, nil, { difficulty = "best" })
			check(
				ai.curveDir == 1 and ai.curveAngleRad >= 1.4 and ai.curveRadius <= 18.0,
				string.format(
					"expected yenbas Turn 1 tight right curve (dir=1, angle>=1.4, R<=18), got dir=%d angle=%.2f R=%.2f m",
					ai.curveDir,
					ai.curveAngleRad,
					ai.curveRadius
				)
			)
		end,
	},
	{
		name = "bridge-on-the-sea rescue never warps forward past armed lap line or scores a free lap",
		fn = function()
			-- 476-quad loop along +Z: chk 0 at q476, chk 1 at q27, chk 2 at q70.
			local pts = {}
			for i = 1, 476 do
				table.insert(pts, { x = 0.0, y = 0.0, z = i * 2.5 })
			end
			local checks = {
				{
					id = 0,
					kind = "lap",
					otherIds = { 1 },
					sameGroup = { 0 },
					p1 = { x = -10, y = 0, z = 476 * 2.5 + 0.5 },
					p2 = { x = 10, y = 0, z = 476 * 2.5 + 0.5 },
				},
				{
					id = 1,
					kind = "activate",
					otherIds = { 2 },
					sameGroup = { 1 },
					p1 = { x = -10, y = 0, z = 27 * 2.5 + 0.5 },
					p2 = { x = 10, y = 0, z = 27 * 2.5 + 0.5 },
				},
				{
					id = 2,
					kind = "activate",
					otherIds = { 0 },
					sameGroup = { 2 },
					p1 = { x = -10, y = 0, z = 70 * 2.5 + 0.5 },
					p2 = { x = 10, y = 0, z = 70 * 2.5 + 0.5 },
				},
			}
			local startPos = { x = 0, y = 0.5, z = 474 * 2.5 }

			-- Airborne crossing of chk 2 (nextCheckpoint 2->0 while lastRescueQuadIdx stayed at 69):
			-- MUST clamp back to chk 2 (quad 70), NEVER forward to quad 475!
			local _, _, q2, br2 = CheckManager.resolveClampedRescuePose(
				69,
				{ x = 0, y = 0.5, z = 69 * 2.5 },
				0,
				checks :: any,
				0,
				0,
				pts,
				startPos,
				0,
				nil,
				0.8
			)
			check(q2 == 70 and br2 == 0, string.format("expected rescue to q70, got q%d br%d", q2, br2))

			-- Crossing chk 1 airborne (lastRescueQuadIdx=26, nextCheckpoint=2) -> quad 27, not 69.
			local _, _, q1 = CheckManager.resolveClampedRescuePose(
				26,
				{ x = 0, y = 0.5, z = 26 * 2.5 },
				0,
				checks :: any,
				0,
				2,
				pts,
				startPos,
				0,
				nil,
				0.8
			)
			check(q1 == 27, string.format("expected rescue to q27, got q%d", q1))

			-- Crossing chk 0 airborne (lap=1, nextCheckpoint=1, lastRescueQuadIdx=475) -> quad 476, not 26.
			local _, _, q0 = CheckManager.resolveClampedRescuePose(
				475,
				{ x = 0, y = 0.5, z = 475 * 2.5 },
				0,
				checks :: any,
				1,
				1,
				pts,
				startPos,
				0,
				nil,
				0.8
			)
			check(q0 == 476, string.format("expected rescue to q476, got q%d", q0))

			-- Pre-start (lap=-1, nextCheckpoint=0, lastRescueQuadIdx=474) must NOT warp forward to 475.
			local _, _, qPre = CheckManager.resolveClampedRescuePose(
				474,
				{ x = 0, y = 0.5, z = 474 * 2.5 },
				0,
				checks :: any,
				-1,
				0,
				pts,
				startPos,
				0,
				nil,
				0.8,
				startPos
			)
			check(qPre == 474, string.format("pre-start rescue must stay at q474, got q%d", qPre))

			-- Ahead-of-gate lastRescueQuadIdx=200 with nextCheckpoint=2 clamps back to prevQ=27.
			local _, _, qBack = CheckManager.resolveClampedRescuePose(
				200,
				{ x = 0, y = 0.5, z = 200 * 2.5 },
				0,
				checks :: any,
				0,
				2,
				pts,
				startPos,
				0,
				nil,
				0.8
			)
			check(qBack == 27, string.format("ahead-of-gate rescue must clamp back to q27, got q%d", qBack))

			-- Single-checkpoint track (lap line only, prevQ == nextQ): stays on current allowed quad without warping across lap line.
			local singleChk = {
				{
					id = 0,
					kind = "lap",
					otherIds = { 0 },
					sameGroup = { 0 },
					p1 = { x = -10, y = 0, z = 5.0 },
					p2 = { x = 10, y = 0, z = 5.0 },
				},
			}
			local rPosSingle, _, qSingle = CheckManager.resolveClampedRescuePose(
				0,
				{ x = 0, y = 0.5, z = 0 },
				0,
				singleChk :: any,
				0,
				0,
				pts,
				startPos,
				0,
				nil,
				0.8,
				{ x = 0, y = 0.5, z = 476 * 2.5 }
			)
			check(qSingle == 476, string.format("single-checkpoint rescue expected q476, got q%d", qSingle))
			local cs = CheckManager.initKartProgress(singleChk :: any, startPos, 0)
			cs.lap = 0
			cs.nextCheckpoint = 0
			local _, lapIncremented = CheckManager.stepKart(cs, singleChk :: any, rPosSingle, rPosSingle, 100, 3)
			check(not lapIncremented and cs.lap == 0, "single-checkpoint rescue at q476 must not score a free lap")
		end,
	},
	{
		name = "AIController.buildRouteGraph skips out-of-range off-main branches instead of clamping to finish line",
		fn = function()
			local pts = {}
			for i = 1, 20 do
				table.insert(pts, { x = 0, y = 0, z = i * 5 })
			end
			local badBranches = {
				{
					fromQuad = 25, -- >= mainCount (20): off-main sub-branch
					toQuad = 10,
					points = { { x = 50, y = 0, z = 50 }, { x = 60, y = 0, z = 60 } },
				},
				{
					fromQuad = 5,
					toQuad = 30, -- >= mainCount (20): off-main sub-branch
					points = { { x = 20, y = 0, z = 25 }, { x = 25, y = 0, z = 30 } },
				},
			}
			local prof = KartTuning.buildProfileForKart("tux", "best")
			local ks = KartSolver.createState(prof, { x = 0, y = 0, z = 19 * 5 }, 0)
			local ai = AIController.createState(pts, ks.pos, 1, badBranches, "best")
			-- Node 20 (finish line) must NOT gain a bogus shortcut edge to x=50,z=50!
			check(ai.nextNodeIndex[20] == 1, "finish line must wrap to q1, not off-main branch")
			check(ai.nextNodeChoices[20] == nil, "finish line must not have a fork choice")
			check(ai.nextNodeChoices[6] == nil, "q6 must not fork into a branch ending off-main")
		end,
	},
}

return tests
