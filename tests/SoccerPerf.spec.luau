--!strict
-- tests/SoccerPerf.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Soccer lag fixes: the AI's per-tick navmesh lookups (every AI re-scanned the whole quad graph for every kart, 120
-- times a second), the whole-graph scan itself, and the HUD's per-frame widget writes. Counts operations, not time.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local ArenaHudState = require("../src/shared/hud/ArenaHudState")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local ContactWorld = require("./support/ContactWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local TeamAssign = require("../src/shared/race/modes/TeamAssign")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local DT = 1 / ArenaModeTuning.TICKS_PER_SECOND

local function newKart(pos: { x: number, y: number, z: number }, yaw: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	return KartSolver.createState(prof, { x = pos.x, y = pos.y, z = pos.z }, yaw)
end

local function buildMatch(trackId: string, count: number)
	local arena = ArenaData.get(trackId) :: ArenaData.SimArena
	local ids: { string } = {}
	for i = 1, count do
		table.insert(ids, "k" .. i)
	end
	local entries = TeamAssign.build(ids, count // 2, {})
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
		config = { goalTarget = 3 },
	})
	local states: { [string]: KartSolver.KartState } = {}
	for _, sid in ids do
		local pos, yaw = ArenaSession.startPose(sess, sid)
		states[sid] = newKart(pos, yaw)
		ArenaSession.addAi(sess, sid)
	end
	local ctx: ArenaSession.Context = {
		getState = function(sid: string)
			return states[sid]
		end,
		query = ContactWorld.query,
		dt = DT,
		active = true,
		itemWorld = nil,
	}
	return sess, states, ids, ctx
end

-- Counts calls to the two graph lookups while `fn` runs.
local function countLookups(fn: () -> ()): (number, number, number)
	local graph = ArenaGraph :: any
	local origFind, origInside = graph.findRoadSector, graph.pointInside
	local finds, insides, unhinted = 0, 0, 0
	graph.findRoadSector = function(g, pos, current, candidates, ignore)
		finds += 1
		if current == nil then
			unhinted += 1
		end
		return origFind(g, pos, current, candidates, ignore)
	end
	graph.pointInside = function(...)
		insides += 1
		return origInside(...)
	end
	local ok, err = pcall(fn)
	graph.findRoadSector, graph.pointInside = origFind, origInside
	if not ok then
		error(err, 0)
	end
	return finds, insides, unhinted
end

local function countingWidgets()
	local writes = { n = 0 }
	local function widget(store: { [string]: any }): any
		return setmetatable({}, {
			__index = store,
			__newindex = function(_, k, v)
				writes.n += 1
				store[k] = v
			end,
		})
	end
	local w: any = {
		gui = widget({ Enabled = false }),
		bar = widget({ Visible = false }),
		redBox = widget({ Visible = false }),
		blueBox = widget({ Visible = false }),
		list = widget({ Visible = false }),
		clockLabel = widget({ Visible = false, Text = "" }),
		infoLabel = widget({ Visible = false, Text = "" }),
		banner = widget({ Visible = false, Text = "" }),
		redLabel = widget({ Text = "" }),
		blueLabel = widget({ Text = "" }),
		listLabel = widget({ Text = "" }),
	}
	w.setClockLayout = function(_centered: boolean)
		writes.n += 1
	end
	w.setBannerColor = function(_r: number, _g: number, _b: number)
		writes.n += 1
	end
	return w, writes
end

local tests: { TestCase } = {
	{
		name = "findRoadSector: the bounding-box reject returns exactly the quad a brute-force scan finds, on the real soccer navmeshes",
		fn = function()
			for _, trackId in { "icy_soccer_field", "lasdunassoccer", "xr_soccer" } do
				local arena = ArenaData.get(trackId) :: ArenaData.SimArena
				local graph = ArenaGraph.new(arena.navmesh :: any)
				local seed = 12345
				local function rnd(): number
					seed = (seed * 1103515245 + 12345) % 2147483648
					return seed / 2147483648
				end
				local spanX = graph.bbMax.x - graph.bbMin.x
				local spanZ = graph.bbMax.z - graph.bbMin.z
				local points: { { x: number, y: number, z: number } } = {}
				for _ = 1, 300 do
					table.insert(points, {
						x = graph.bbMin.x - 5 + rnd() * (spanX + 10),
						y = graph.bbMin.y + rnd() * 4,
						z = graph.bbMin.z - 5 + rnd() * (spanZ + 10),
					})
				end
				-- every quad corner and edge midpoint: boundary points belong to a quad and must stay found
				for _, n in graph.nodes do
					for k = 1, 4 do
						local a, b = n.p[k], n.p[k % 4 + 1]
						table.insert(points, { x = a.x, y = a.y, z = a.z })
						table.insert(points, { x = (a.x + b.x) / 2, y = (a.y + b.y) / 2, z = (a.z + b.z) / 2 })
					end
				end
				for _, ignore in { true, false } do
					for _, pos in points do
						local expected: number? = nil
						for i = 1, graph.count do
							if ArenaGraph.pointInside(graph, i, pos, ignore) then
								expected = i
								break
							end
						end
						local got = ArenaGraph.findRoadSector(graph, pos, nil, nil, ignore)
						check(
							got == expected,
							string.format(
								"%s (%.3f, %.3f): scan %s vs box %s",
								trackId,
								pos.x,
								pos.z,
								tostring(expected),
								tostring(got)
							)
						)
					end
				end
			end
		end,
	},
	{
		name = "AI kart-quad lookups are shared: 12 AIs on a 568-quad field cost ~one scan per kart, not one per AI per kart",
		fn = function()
			local sess, states, ids, ctx = buildMatch("icy_soccer_field", 12)
			check((sess.graph :: ArenaGraph.Graph).count > 500, "the real icy navmesh")
			-- tick 1 warms the per-kart memo and each AI's own sector; later ticks with the karts parked reuse it
			for _, sid in ids do
				ArenaSession.aiInput(sess, sid, states[sid], ctx)
			end
			local _finds, insides, unhinted = countLookups(function()
				for _, sid in ids do
					ArenaSession.aiInput(sess, sid, states[sid], ctx)
				end
			end)
			-- before: every AI re-scanned the graph for all 12 karts (+ twice more for its closest enemy)
			check(unhinted == 0, "parked karts: no whole-graph scan is left, got " .. unhinted)
			check(insides < 400, "point-in-quad tests per tick for 12 AIs, got " .. insides)
		end,
	},
	{
		name = "AI kart-quad memo follows the kart: a moved kart is looked up again and matches a direct lookup",
		fn = function()
			local sess, states, ids, ctx = buildMatch("icy_soccer_field", 4)
			local graph = sess.graph :: ArenaGraph.Graph
			local watcher, mover = ids[1], ids[2]
			ArenaSession.aiInput(sess, watcher, states[watcher], ctx)
			local mem0 = sess.nodeMemo[mover]
			check(mem0 ~= nil and mem0.node == ArenaGraph.findRoadSector(graph, states[mover].pos, nil, nil, true))
			-- drive the mover across the pitch (and off it)
			for _, target in { { x = 12, z = 20 }, { x = -15, z = -30 }, { x = 400, z = 400 } } do
				states[mover].pos = { x = target.x, y = states[mover].pos.y, z = target.z }
				ArenaSession.aiInput(sess, watcher, states[watcher], ctx)
				local m = sess.nodeMemo[mover]
				check(m ~= nil)
				local direct = ArenaGraph.findRoadSector(graph, states[mover].pos, nil, nil, true)
				check(
					(m :: any).node == direct,
					"memo node " .. tostring((m :: any).node) .. " vs direct " .. tostring(direct)
				)
				check((m :: any).x == target.x and (m :: any).z == target.z)
			end
		end,
	},
	{
		name = "an idle soccer match sends nothing: parked karts, resting puck, no events and no mode-state dirtiness for 10 s",
		fn = function()
			local sess, states, ids, ctx = buildMatch("icy_soccer_field", 4)
			local ball = sess.ball :: any
			ball.enabled = true
			-- settle the puck first (the drop), then flush the one-off dirtiness the session starts with
			for _ = 1, 120 do
				ArenaSession.step(sess, ctx)
			end
			ArenaSession.snapshot(sess)
			check(sess.dirty == false, "snapshot clears dirty")
			-- park the karts well away from the puck (AI is not stepped)
			for _, sid in ids do
				states[sid].pos = { x = states[sid].pos.x, y = states[sid].pos.y, z = states[sid].pos.z }
			end
			local events = 0
			for _ = 1, 10 * ArenaModeTuning.TICKS_PER_SECOND do
				events += #ArenaSession.step(sess, ctx)
			end
			check(events == 0, "no events while nothing happens, got " .. events)
			check(sess.dirty == false, "no mode-state broadcast is requested while nothing changes")
		end,
	},
	{
		name = "ArenaHud widget sync: an unchanged frame writes nothing, a clock tick writes one property",
		fn = function()
			local state = ArenaHudState.createState()
			local widgets, writes = countingWidgets()
			local function snap(clock: number): { [string]: any }
				return {
					sentAt = 0,
					arena = {
						kind = "SOCCER",
						clock = clock,
						timed = false,
						running = true,
						over = false,
						goalTarget = 3,
						redScore = 1,
						blueScore = 0,
					},
				}
			end
			local s = snap(42)
			ArenaHudState.applyToWidgets(widgets, ArenaHudState.compute("RACING", s, "1", 0, 0, state))
			check(writes.n > 0, "the first frame lays the HUD out")
			local afterFirst = writes.n
			for frame = 1, 600 do
				ArenaHudState.applyToWidgets(widgets, ArenaHudState.compute("RACING", s, "1", 0, frame / 60, state))
			end
			check(writes.n == afterFirst, "600 identical frames wrote " .. (writes.n - afterFirst) .. " properties")
			-- the clock moves on a second later: only the clock text changes
			ArenaHudState.applyToWidgets(widgets, ArenaHudState.compute("RACING", s, "1", 1.5, 11, state))
			check(writes.n == afterFirst + 1, "one clock write, got " .. (writes.n - afterFirst))
			check(widgets.clockLabel.Text == "0:43")
			-- leaving the match still hides everything even though the values are cached
			ArenaHudState.applyToWidgets(widgets, ArenaHudState.compute("MENU", s, "1", 2, 12, state))
			check(widgets.gui.Enabled == false and widgets.bar.Visible == false and widgets.clockLabel.Text == "")
			ArenaHudState.applyToWidgets(widgets, ArenaHudState.compute("RACING", s, "1", 3, 13, state))
			check(widgets.gui.Enabled == true and widgets.redLabel.Text == "1", "re-entering a match shows it again")
		end,
	},
}

return tests
