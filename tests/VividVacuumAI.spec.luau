--!strict
-- tests/VividVacuumAI.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- vivid-vacuum soccer AI, on the add-on's REAL collision surface (tests/fixtures/VividVacuumFloor.txt: pits, banks, rim
-- walls; see tests/support/VividVacuum.luau), not a flat floor.
--   * Its author's navmesh is 104 strips (up to 88 m x 0.9 m; median aspect 8.8) and the AI steers at the centre of the
--     next quad, so in a live 8-kart match every kart parked at a strip centre (x = +-44). ArenaNavRegrid turns the strips
--     into a ~4 m grid over the same area (used for the ball's out-of-bounds rule and the minimap).
--   * That area is not all floor: 27 of the 254 grid cells have their centre over a pit or past the rim wall, and the AI
--     drove at them until the 6 s no-progress rescue (live: 1-8 s of rescue and 28-59 s standing still per kart in 95 s).
--     AddonService rebuilds the AI's graph from the collision (ArenaNavGen, `aiNavmesh`); the author's navmesh stays the
--     ball bounds.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local ArenaNavGen = require("../src/shared/track/ArenaNavGen")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaNavRegrid = require("../src/shared/track/ArenaNavRegrid")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local TeamAssign = require("../src/shared/race/modes/TeamAssign")
local VividVacuum = require("./support/VividVacuum")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local TPS = ArenaModeTuning.TICKS_PER_SECOND
local DT = 1 / TPS

local function longestEdge(nav: ArenaGraph.SimNavmesh): number
	local best = 0
	for _, q in nav.quads do
		for i = 1, 4 do
			local a, b = nav.vertices[q[i]], nav.vertices[q[i % 4 + 1]]
			best = math.max(best, math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2))
		end
	end
	return best
end

type Metrics = {
	samples: number,
	centerBand: number,
	idle: number,
	touched: number?,
	ballPath: number,
	rescues: number, -- AI no-progress / off-mesh rescue requests
	falls: number, -- karts that dropped into a pit
}

-- AI-only soccer match on `arena` over the real collision surface; a rescued or fallen kart goes back to its start.
local function playMatch(arena: ArenaData.SimArena, perSide: number, seconds: number): Metrics
	local ids: { string } = {}
	for i = 1, perSide * 2 do
		table.insert(ids, "ai" .. i)
	end
	local entries = TeamAssign.build(ids, perSide, {})
	local teams: { [string]: number } = {}
	local slots: { [string]: number } = {}
	for _, e in entries do
		teams[e.id] = e.team
		slots[e.id] = e.slot
	end
	local sess = ArenaSession.new({
		arena = arena,
		raceType = "SOCCER",
		difficulty = "hard",
		ids = ids,
		humans = {},
		teams = teams,
		slots = slots,
		config = { goalTarget = 99 },
	})
	local states: { [string]: KartSolver.KartState } = {}
	for _, sid in ids do
		local pos, yaw = ArenaSession.startPose(sess, sid)
		local st = KartSolver.createState(
			KartTuning.buildProfileForKart("tux", "best"),
			{ x = pos.x, y = pos.y + 0.3, z = pos.z },
			yaw
		)
		st.team = teams[sid]
		states[sid] = st
		ArenaSession.placeKart(st, pos, yaw, VividVacuum.query)
		ArenaSession.addAi(sess, sid)
	end
	local ctx: ArenaSession.Context = {
		getState = function(sid: string)
			return states[sid]
		end,
		query = VividVacuum.query,
		dt = DT,
		active = true,
		itemWorld = nil,
	}
	local ball = sess.ball :: any
	local m: Metrics = { samples = 0, centerBand = 0, idle = 0, touched = nil, ballPath = 0, rescues = 0, falls = 0 }
	local lastX, lastZ = ball.pos.x, ball.pos.z
	for tick = 1, seconds * TPS do
		for _, sid in ids do
			local st = states[sid]
			local input, rescue = ArenaSession.aiInput(sess, sid, st, ctx)
			local reset = false
			if rescue then
				m.rescues += 1
				reset = true
			end
			KartSolver.step(st, input, VividVacuum.query, DT)
			if st.pos.y < -3 then
				m.falls += 1
				reset = true
			end
			if reset then
				local pos, yaw = ArenaSession.startPose(sess, sid)
				ArenaSession.placeKart(st, pos, yaw, VividVacuum.query)
			end
			m.samples += 1
			if math.abs(st.pos.x) > 40 and math.abs(st.pos.x) < 48 then
				m.centerBand += 1
			end
			if math.abs(st.speed) < 1.0 then
				m.idle += 1
			end
		end
		ArenaSession.step(sess, ctx)
		if m.touched == nil and (sess.soccer :: any).ballHitter ~= nil then
			m.touched = tick / TPS
		end
		if tick % 12 == 0 then
			m.ballPath += math.sqrt((ball.pos.x - lastX) ^ 2 + (ball.pos.z - lastZ) ^ 2)
			lastX, lastZ = ball.pos.x, ball.pos.z
		end
	end
	return m
end

-- Share of quad centres (and their 4 neighbours 1.5 m out) that are not over real floor.
local function centresOffFloor(nav: any, margin: number): (number, number)
	local bad = 0
	for _, q in nav.quads do
		local cx, cz = 0, 0
		for _, vi in q do
			cx += nav.vertices[vi].x / 4
			cz += nav.vertices[vi].z / 4
		end
		local off = false
		for _, d in { { 0, 0 }, { margin, 0 }, { -margin, 0 }, { 0, margin }, { 0, -margin } } do
			local h = VividVacuum.heightAt(cx + d[1], cz + d[2])
			if h == nil or h > 3.0 then
				off = true
			end
		end
		if off then
			bad += 1
		end
	end
	return bad, #nav.quads
end

local tests: { TestCase } = {
	{
		name = "vivid-vacuum's shipped navmesh is sliver-dominated and no official arena's is",
		fn = function()
			local upstream = VividVacuum.arenaWithUpstreamNavmesh().navmesh :: any
			check(#upstream.quads == 104, "fixture is the shipped 104-quad navmesh")
			check(longestEdge(upstream) > 80, "strips are ~88 m long")
			check(ArenaNavRegrid.isSliverMesh(upstream))
			for _, id in ArenaData.ids() do
				local nav = (ArenaData.get(id) :: ArenaData.SimArena).navmesh
				if nav ~= nil then
					check(not ArenaNavRegrid.isSliverMesh(nav), id .. "'s upstream navmesh is left alone")
				end
			end
		end,
	},
	{
		name = "official arenas keep upstream's navmesh as generated (icy_soccer_field: 568 quads, same table every call)",
		fn = function()
			local icy = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			check(icy.navmesh ~= nil and #(icy.navmesh :: any).quads == 568)
			check(ArenaData.get("icy_soccer_field") == icy, "cached")
		end,
	},
	{
		name = "add-on arena: the strips become a ~4 m grid over the same area (symmetric, connected, starts and puck on it)",
		fn = function()
			local arena = VividVacuum.arena()
			local nav = arena.navmesh :: any
			local old = VividVacuum.arenaWithUpstreamNavmesh().navmesh :: any
			check(#nav.quads >= 180 and #nav.quads <= 400, "quads: " .. #nav.quads)
			check(longestEdge(nav) < 4.6, "longest edge " .. longestEdge(nav))
			check(not ArenaNavRegrid.isSliverMesh(nav), "regridding is idempotent")
			check(nav.heightMin == old.heightMin and nav.heightMax == old.heightMax, "height window kept")
			local graph = ArenaGraph.new(nav)
			local oldGraph = ArenaGraph.new(old)
			check(ArenaGraph.isSymmetric(graph), "adjacency is symmetric")
			for j = 1, graph.count do
				check(ArenaGraph.distance(graph, 1, j) < ArenaGraph.UNREACHABLE, "node " .. j .. " reachable")
			end
			-- coverage: everything the strips covered (1 m lattice, ignoring height) is still on the navmesh
			local covered, lost = 0, 0
			for x = -90, 90 do
				for z = -15, 15 do
					local p = { x = x + 0.3, y = 0, z = z + 0.3 }
					if ArenaGraph.findRoadSector(oldGraph, p, nil, nil, true) ~= nil then
						covered += 1
						if ArenaGraph.findRoadSector(graph, p, nil, nil, true) == nil then
							lost += 1
						end
					end
				end
			end
			check(covered > 1500, "sampled area " .. covered)
			check(lost / covered < 0.02, "area lost: " .. lost .. " / " .. covered)
			local ball = arena.ball :: ArenaData.SimBall
			local floor = VividVacuum.floorY(ball.pos.x, ball.pos.z)
			check(
				ArenaGraph.findRoadSector(graph, { x = ball.pos.x, y = floor + 0.3, z = ball.pos.z }, nil, nil, false)
					~= nil,
				"puck spawn on the navmesh"
			)
			for i, s in arena.battleStarts do
				local y = VividVacuum.floorY(s.pos.x, s.pos.z) + 0.3
				check(
					ArenaGraph.findRoadSector(graph, { x = s.pos.x, y = y, z = s.pos.z }, nil, nil, false) ~= nil,
					"start " .. i .. " on the navmesh"
				)
			end
		end,
	},
	{
		name = "path aiming: the next node toward the puck is a few metres ahead, not a strip centre 44 m away",
		fn = function()
			local arena = VividVacuum.arena()
			local ball = arena.ball :: ArenaData.SimBall
			local start = arena.battleStarts[1].pos
			local function firstHop(nav: any): number
				local graph = ArenaGraph.new(nav)
				local from = ArenaGraph.findRoadSector(graph, { x = start.x, y = start.y, z = start.z }, nil, nil, true)
				local to =
					ArenaGraph.findRoadSector(graph, { x = ball.pos.x, y = ball.pos.y, z = ball.pos.z }, nil, nil, true)
				check(from ~= nil and to ~= nil)
				local nextNode = ArenaGraph.nextNode(graph, from :: number, to :: number)
				check(nextNode ~= nil)
				local c = graph.nodes[nextNode :: number].center
				return math.sqrt((c.x - start.x) ^ 2 + (c.z - start.z) ^ 2)
			end
			local before = firstHop(VividVacuum.arenaWithUpstreamNavmesh().navmesh)
			local after = firstHop(arena.navmesh)
			check(before > 10, "shipped strips aim " .. before .. " m away")
			check(after < 8, "regridded aim point " .. after .. " m away")
		end,
	},
	{
		name = "real collision: 27 of the regridded author navmesh's 254 cells have their centre over a pit or past the rim wall",
		fn = function()
			local arena = VividVacuum.arena()
			local bad, total = centresOffFloor(arena.navmesh, 0)
			check(total == 254, "cells: " .. total)
			check(bad >= 20, "cells over void or wall: " .. bad)
		end,
	},
	{
		name = "the AI's graph is rebuilt from the collision: every cell centre has floor 0.5 m around it, it is connected and holds the starts and puck",
		fn = function()
			local arena = VividVacuum.arena()
			local ai = arena.aiNavmesh :: any
			check(ai ~= nil, "aiNavmesh registered for a sliver-navmesh soccer pitch")
			check(#ai.quads >= 150 and #ai.quads <= 450, "cells: " .. #ai.quads)
			local bad = centresOffFloor(ai, 0.5)
			check(bad == 0, "cells with void or wall within 0.5 m: " .. bad)
			-- the clearance option shrinks the graph (cell centres stay further off pits and walls)
			local wide = ArenaNavGen.generate(
				VividVacuum.collisionChunks(),
				ArenaNavGen.seedsFor(VividVacuum.raw),
				{ clearance = 1.8 }
			)
			check(wide ~= nil and #(wide :: any).quads < #ai.quads, "clearance 1.8 m keeps fewer cells")
			local graph = ArenaGraph.new(ai)
			check(ArenaGraph.isSymmetric(graph), "adjacency is symmetric")
			for j = 1, graph.count do
				check(ArenaGraph.distance(graph, 1, j) < ArenaGraph.UNREACHABLE, "node " .. j .. " reachable")
			end
			local function nearestDist(p: { x: number, y: number, z: number }): number
				local n = ArenaGraph.nearestNode(graph, p) :: number
				local c = graph.nodes[n].center
				return math.sqrt((c.x - p.x) ^ 2 + (c.z - p.z) ^ 2)
			end
			local ball = (arena.ball :: ArenaData.SimBall).pos
			check(nearestDist(ball) < 3, "puck spawn is " .. nearestDist(ball) .. " m from a cell")
			for i, s in arena.battleStarts do
				check(nearestDist(s.pos) < 3.5, "start " .. i .. " is " .. nearestDist(s.pos) .. " m from a cell")
			end
			-- the match's ball bounds still read the author's (regridded) navmesh
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "SOCCER",
				difficulty = "hard",
				ids = { "a", "b" },
				humans = {},
				teams = { a = 0, b = 1 },
				slots = { a = 1, b = 1 },
				config = { goalTarget = 3 },
			})
			check(sess.boundsGraph ~= nil and (sess.boundsGraph :: any).count == 254, "bounds graph = author navmesh")
			check((sess.graph :: any).count == #ai.quads, "AI graph = rebuilt navmesh")
		end,
	},
	{
		name = "soccer AI match on the real vivid-vacuum surface: puck reached early and pushed, half the rescues and pit falls of the regridded author navmesh",
		fn = function()
			-- live Studio (7 karts, ~100-150 s): before the rebuild 28-59 s idle and 1-8 s of rescue per kart, 1 goal / 95 s;
			-- after 20-41 s idle (the AI's own U-turns; icy_soccer_field reads 21-27 s), 0-2.5 s rescue, 2-4 goals / 100 s.
			-- Here (6 karts, 90 s, a rescued or fallen kart goes back to its start) the proxy is rescues + pit falls.
			local arena = VividVacuum.arena()
			local after = playMatch(arena, 3, 90)
			ArenaData.registerAiNavmesh(VividVacuum.TRACK_ID, nil)
			local before = playMatch(ArenaData.get(VividVacuum.TRACK_ID) :: ArenaData.SimArena, 3, 90)
			check(after.touched ~= nil and (after.touched :: number) < 20, "an AI kart touched the puck within 20 s")
			check(after.ballPath > 100, "the puck travelled " .. after.ballPath .. " m")
			check(
				after.idle / after.samples <= before.idle / before.samples + 0.03,
				string.format("idle share %.3f vs %.3f", after.idle / after.samples, before.idle / before.samples)
			)
			-- the author's cells over the pits and past the rim: karts drove at them and fell or hit the 6 s no-progress rescue
			check(
				(after.rescues + after.falls) * 2 <= before.rescues + before.falls,
				string.format("rescues+falls %d vs %d", after.rescues + after.falls, before.rescues + before.falls)
			)
			check(after.centerBand / after.samples < 0.1, "kart time at the old strip centres")
		end,
	},
}

local function release()
	VividVacuum.release()
end

-- unregister the add-on arena after the last test
local wrapped: { TestCase } = {}
for i, t in tests do
	local fn = t.fn
	wrapped[i] = {
		name = t.name,
		fn = function()
			local ok, err = pcall(function()
				fn()
			end)
			release()
			if not ok then
				error(err, 0)
			end
		end,
	}
end

return wrapped
