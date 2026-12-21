--!strict
-- tests/VividVacuumAI.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- vivid-vacuum soccer AI. Its author's navmesh is 104 strips (up to 88 m x 0.9 m; median aspect 8.8) and the AI steers
-- at the centre of the next quad, so in a live 8-kart match every kart parked at a strip centre (x = +-44) and the puck
-- sat untouched for 50 s. ArenaNavRegrid rebuilds such add-on navmeshes as a ~4 m grid over the same area.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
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

type Metrics = { samples: number, centerBand: number, idle: number, touched: number?, ballPath: number }

-- AI-only soccer match on `arena` over the heightfield floor; returns where the karts spent their time.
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
	local m: Metrics = { samples = 0, centerBand = 0, idle = 0, touched = nil, ballPath = 0 }
	local lastX, lastZ = ball.pos.x, ball.pos.z
	for tick = 1, seconds * TPS do
		for _, sid in ids do
			local st = states[sid]
			local input = ArenaSession.aiInput(sess, sid, st, ctx)
			KartSolver.step(st, input, VividVacuum.query, DT)
			if st.pos.y > -5 then
				m.samples += 1
				if math.abs(st.pos.x) > 40 and math.abs(st.pos.x) < 48 then
					m.centerBand += 1
				end
				if math.abs(st.speed) < 1.5 then
					m.idle += 1
				end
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
		name = "soccer AI match on the regridded vivid-vacuum navmesh: karts reach and push the puck, none park at the old strip centres",
		fn = function()
			-- (the heightfield floor has no walls or goal lip, so this is the AI's routing alone; live Studio, 8 karts, 150 s:
			-- shipped strips 75 % of kart time at x = +-40..48, puck moved 150 m, 0 goals; regridded 3 %, 583 m, 3 goals)
			local m = playMatch(VividVacuum.arena(), 3, 40)
			check(m.touched ~= nil and (m.touched :: number) < 30, "an AI kart touched the puck within 30 s")
			check(m.ballPath > 60, "the puck travelled " .. m.ballPath .. " m")
			local band = m.centerBand / m.samples
			check(band < 0.1, "kart time at the old strip centres: " .. band)
			check(m.idle / m.samples < 0.3, "idle share " .. m.idle / m.samples)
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
