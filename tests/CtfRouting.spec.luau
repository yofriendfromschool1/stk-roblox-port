-- tests/CtfRouting.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- How CTF bots get about where the navmesh and the floor disagree: hand-built box worlds for each rule, and one bot
-- alone taking a flag home on two built-in arenas.

local ArenaAI = require("../src/shared/ai/ArenaAI")
local ArenaFixtures = require("./support/ArenaFixtures")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local CtfAI = require("../src/shared/ai/CtfAI")
local CtfSim = require("./support/CtfSim")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

type Box = { number } -- x0, x1, y0, y1, z0, z1

-- A WorldQuery over axis-aligned boxes (slab test). A ray starting inside a box does not hit it.
local function boxWorld(boxes: { Box }): any
	return {
		raycast = function(o: any, d: any, maxDist: number): any
			local best: any = nil
			local from, dir = { o.x, o.y, o.z }, { d.x, d.y, d.z }
			for _, b in boxes do
				local near, far, axis = -math.huge, math.huge, 1
				for i = 1, 3 do
					local lo, hi = b[2 * i - 1], b[2 * i]
					if math.abs(dir[i]) < 1e-9 then
						if from[i] < lo or from[i] > hi then
							near = math.huge
						end
						continue
					end
					local t0, t1 = (lo - from[i]) / dir[i], (hi - from[i]) / dir[i]
					if t0 > t1 then
						t0, t1 = t1, t0
					end
					if t0 > near then
						near, axis = t0, i
					end
					far = math.min(far, t1)
				end
				if near >= 0 and near <= far and near <= maxDist and (best == nil or near < best.distance) then
					local n = { 0, 0, 0 }
					n[axis] = if dir[axis] > 0 then -1 else 1
					best = {
						distance = near,
						point = { x = o.x + d.x * near, y = o.y + d.y * near, z = o.z + d.z * near },
						normal = { x = n[1], y = n[2], z = n[3] },
						materialName = "floor",
					}
				end
			end
			return best
		end,
	}
end

local function linked(g: ArenaGraph.Graph, a: number, b: number): boolean
	return table.find(g.nodes[a].adjacents, b) ~= nil
end

export type TestCase = { name: string, fn: () -> () }

local tests: { TestCase } = {
	{
		name = "a fence of rails cuts a navmesh link, a kerb does not",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(6, 3, 4))
			local world = boxWorld({
				{ -1, 25, -1, 0, -1, 13 }, -- floor
				{ 7.95, 8.05, 0.35, 0.6, -1, 8 }, -- rails, open at z 8..12
				{ 7.95, 8.05, 1.05, 1.35, -1, 8 },
				{ 15.95, 16.05, 0, 0.5, -1, 13 }, -- a kerb right across
			})
			local open = CtfAI.openGraph(g, world, { x = 2, y = 0, z = 2 }, { x = 22, y = 0, z = 2 })
			check(not linked(open, 2, 3), "the link through the rails stayed")
			check(linked(open, 14, 15), "the gap beside the rails was closed")
			check(linked(open, 4, 5), "the link over the kerb was cut")
			check(ArenaGraph.path(open, 1, 6) ~= nil, "no way round the rails")
		end,
	},
	{
		name = "a quad floating above its floor is set down onto it",
		fn = function()
			local nav = ArenaFixtures.grid(1, 1, 4)
			for _, v in nav.vertices do
				v.y = 3.4
			end
			local g = ArenaGraph.new(nav)
			local open = CtfAI.openGraph(g, boxWorld({ { -1, 5, -1, 0, -1, 5 } }), g.nodes[1].center, g.nodes[1].center)
			check(math.abs(open.nodes[1].center.y - 0.45) < 0.01, `centre at {open.nodes[1].center.y}`)
			check(ArenaGraph.pointInside(open, 1, { x = 2, y = 0.5, z = 2 }, false), "a kart on the floor is off road")
		end,
	},
	{
		name = "a flag on a sunken platform gets a drop way in and a drop way out",
		fn = function()
			-- mesh on the upper floor (x 0..8, y 0) and the lower one (x 24..32, y -8); the platform between has none
			local blocked = {}
			for c = 2, 5 do
				for r = 0, 2 do
					blocked[`{c},{r}`] = true
				end
			end
			local nav = ArenaFixtures.grid(8, 3, 4, blocked)
			for _, v in nav.vertices do
				if v.x >= 24 then
					v.y = -8
				end
			end
			local world = boxWorld({
				{ -1, 10, -1, 0, -1, 13 },
				{ 10, 20, -5, -4, -1, 13 },
				{ 20, 33, -9, -8, -1, 13 },
			})
			local way = CtfAI.approach(ArenaGraph.new(nav), world, { x = 15, y = -4, z = 6 })
			check(way.reachable and way.exit ~= nil, "the platform was given up as unreachable")
			check(math.abs(way.path[1].y) < 0.5, "the way in does not start on the upper floor")
			check(math.abs((way.exit :: any).path[1].y + 8) < 0.5, "the way out does not end on the lower floor")
		end,
	},
	{
		name = "a bot on a flag leg neither drives nor backs off the platform",
		fn = function()
			local world = boxWorld({ { -5, 5, -1, 0, -5, 5 } })
			local ai = ArenaAI.create(ArenaGraph.new(ArenaFixtures.grid(1, 1, 4)), "hard")
			ai.edges = true
			local state =
				KartSolver.createState(KartTuning.buildProfileForKart("tux", "hard"), { x = 0, y = 0.5, z = 4 }, 0, 1)
			local drive =
				{ accel = 1, brake = false, steer = 0.5, drift = false, nitro = false, fire = false, lookBack = false }
			state.speed = 6
			check(ArenaAI.keepOffEdges(ai, state, drive, world).brake, "drove on towards the drop")
			-- turned round, the drop is behind: braking at rest would reverse over it
			state = KartSolver.createState(state.profile, { x = 0, y = 0.5, z = 4 }, math.pi, 1)
			local reverse = table.clone(drive)
			reverse.accel, reverse.brake = 0, true
			local out = ArenaAI.keepOffEdges(ai, state, reverse, world)
			check(not out.brake and out.accel > 0, "backed on towards the drop")
		end,
	},
}

-- One case per map and direction (temple: platforms; alien_signal: a deck off the mesh): each drives a whole match and
-- the four together take minutes, so the sharded runner can place them on different cores.
for _, id in { "temple", "alien_signal" } do
	for team = 0, 1 do
		table.insert(tests, {
			name = `one bot alone takes a flag home on {id}, team {team}`,
			fn = function()
				local captured = false
				local m = CtfSim.run(id, "hard", 160, {
					perTeam = 1,
					setup = function(api)
						for _, sid in api.ids do
							if api.teams[sid] ~= team then
								api.sess.ais[sid] = nil
							end
						end
					end,
					observe = function(_api, _t, events)
						for _, e in events do
							captured = captured or e.kind == "capture"
						end
						return captured
					end,
				})
				check(captured, `{id} team {team}: never scored: {CtfSim.describe(m)}`)
			end,
		})
	end
end

return tests
