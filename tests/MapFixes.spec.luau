--!strict
-- tests/MapFixes.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local CheckManager = require("../src/shared/race/CheckManager")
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
}

return tests
