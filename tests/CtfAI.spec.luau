-- tests/CtfAI.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Capture the Flag bots: team roles, and headless matches on built-in arenas (real collision) and an add-on one
-- (bizarre-darkness, its navmesh as floor and walls).

local AddonArenaFixtures = require("./support/AddonArenaFixtures")
local ArenaData = require("../src/shared/track/ArenaData")
local ArenaFixtures = require("./support/ArenaFixtures")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local CtfAI = require("../src/shared/ai/CtfAI")
local CtfSim = require("./support/CtfSim")
local Math3D = require("../src/shared/sim/Math3D")

local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function flat(a: Math3D.Vec3, b: Math3D.Vec3): number
	return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- A board on a 20 x 4 grid: bases at the two ends, karts along it.
local function board(
	g: ArenaGraph.Graph,
	karts: { { string | number } },
	ownStatus: string,
	ownHolder: string?,
	enemyStatus: string,
	enemyHolder: string?,
	ownAt: number?
): CtfAI.Board
	local function at(x: number): (Math3D.Vec3, number?)
		local p = { x = x, y = 0, z = 16 }
		return p, ArenaGraph.findRoadSector(g, p, nil, nil, true)
	end
	local list: { CtfAI.Kart } = {}
	for _, k in karts do
		local pos, node = at(k[2] :: number)
		table.insert(
			list,
			{ id = k[1] :: string, pos = pos, node = node, team = k[3] :: number, isBot = true, speed = 0 }
		)
	end
	local function flag(baseX: number, posX: number, status: string, holder: string?): CtfAI.Flag
		local base, baseNode = at(baseX)
		local pos, node = at(posX)
		local way: CtfAI.Approach = { node = node, path = {}, length = 0, reachable = true }
		return {
			pos = pos,
			node = node,
			base = base,
			baseNode = baseNode,
			approach = way,
			baseApproach = { node = baseNode, path = {}, length = 0, reachable = true },
			status = status,
			holder = holder,
		}
	end
	return {
		karts = list,
		own = flag(8, ownAt or 8, ownStatus, ownHolder),
		enemy = flag(152, 152, enemyStatus, enemyHolder),
		ring = {},
		tick = 0,
	}
end

local function grid(): ArenaGraph.Graph
	return ArenaGraph.new(ArenaFixtures.grid(20, 4, 8, nil))
end

local function arenaId(): string
	ArenaData.registerDynamic("addon_bizarre_darkness", AddonArenaFixtures.addon_bizarre_darkness)
	return "addon_bizarre_darkness"
end

local ARENAS = { "stadium", "addon_bizarre_darkness" }

local function teamOf(api: CtfSim.Api, team: number): { string }
	local out: { string } = {}
	for _, id in api.ids do
		if api.teams[id] == team then
			table.insert(out, id)
		end
	end
	return out
end

local tests: { TestCase } = {
	{
		name = "a team splits into attack and defence instead of clustering",
		fn = function()
			local g = grid()
			local karts = { { "a", 20, RED }, { "b", 60, RED }, { "x", 140, BLUE }, { "y", 100, BLUE } }
			local plan = CtfAI.plan(g, "hard", RED, board(g, karts, "base", nil, "base", nil), {})
			check(plan.a == "defend" and plan.b == "attack", "the kart at home defends, the other attacks")
			local novice = CtfAI.plan(g, "easy", RED, board(g, karts, "base", nil, "base", nil), {})
			check(novice.a == "attack" and novice.b == "attack", "novices do not hold back")
		end,
	},
	{
		name = "our dropped flag sends the nearest bot, a stolen one sends chasers, carrying it brings the kart home",
		fn = function()
			local g = grid()
			local karts = { { "a", 20, RED }, { "b", 60, RED }, { "c", 90, RED }, { "x", 70, BLUE } }
			local dropped = CtfAI.plan(g, "hard", RED, board(g, karts, "dropped", nil, "base", nil, 64), {})
			check(dropped.b == "return", "the nearest bot returns it")
			local stolen = CtfAI.plan(g, "hard", RED, board(g, karts, "held", "x", "base", nil), {})
			check(stolen.b == "chase" and stolen.c == "chase", "the two nearest go after the thief")
			local carry = CtfAI.plan(g, "hard", RED, board(g, karts, "base", nil, "held", "c"), {})
			check(carry.c == "carrier", "the holder is the carrier")
			check(carry.a ~= "attack" and carry.b ~= "attack", "nobody attacks a flag already taken")
			check(carry.a == "escort" or carry.b == "escort", "one escorts")
			local both = CtfAI.plan(g, "hard", RED, board(g, karts, "held", "x", "held", "c"), {})
			check(both.a == "chase" and both.b == "chase", "with both flags out every free bot goes after ours")
		end,
	},
	{
		name = "attackers drive at the enemy flag and take it",
		fn = function()
			arenaId()
			for _, id in ARENAS do
				local start: { [string]: number } = {}
				local closest: { [string]: number } = {}
				local picked = false
				CtfSim.run(id, "hard", 60, {
					perTeam = 2,
					observe = function(api, _t, events)
						local arena = api.sess.arena
						for _, sid in api.ids do
							local flag = if api.teams[sid] == RED then arena.blueFlag else arena.redFlag
							local d = flat(api.states[sid].pos, (flag :: any).pos)
							start[sid] = start[sid] or d
							closest[sid] = math.min(closest[sid] or d, d)
						end
						for _, e in events do
							picked = picked or (e.kind == "flag" and e.action == "pickup")
						end
						return picked
					end,
				})
				check(picked, id .. ": no bot reached a flag within a minute")
				local nearer = 0
				for sid, d in closest do
					if d < start[sid] * 0.6 then
						nearer += 1
					end
				end
				check(nearer >= 2, id .. ": attackers never closed on the enemy flag")
			end
		end,
	},
	{
		name = "a carrier brings the flag back to its base and scores",
		fn = function()
			arenaId()
			for _, id in ARENAS do
				local captured: string? = nil
				local carrier = ""
				local m = CtfSim.run(id, "hard", 75, {
					perTeam = 1,
					setup = function(api)
						carrier = teamOf(api, RED)[1]
						-- the enemy stands aside so that nothing but the drive home is tested
						local other = teamOf(api, BLUE)[1]
						api.sess.ais[other] = nil
						local ctf = api.sess.ctf :: any
						ctf.blue.status, ctf.blue.holder = "held", carrier
					end,
					observe = function(_api, _t, events)
						for _, e in events do
							if e.kind == "capture" then
								captured = e.id
							end
						end
						return captured ~= nil
					end,
				})
				check(captured == carrier, id .. ": the carrier never scored: " .. CtfSim.describe(m))
			end
		end,
	},
	{
		name = "a bot chases down the enemy carrying our flag",
		fn = function()
			arenaId()
			for _, id in ARENAS do
				local first, best = nil :: number?, math.huge
				local role: string? = nil
				CtfSim.run(id, "hard", 30, {
					perTeam = 1,
					setup = function(api)
						local thief = teamOf(api, BLUE)[1]
						api.sess.ais[thief] = nil -- the thief parks with the flag at its start
						local ctf = api.sess.ctf :: any
						ctf.red.status, ctf.red.holder = "held", thief
					end,
					observe = function(api)
						local hunter, thief = teamOf(api, RED)[1], teamOf(api, BLUE)[1]
						local d = flat(api.states[hunter].pos, api.states[thief].pos)
						first = first or d
						best = math.min(best, d)
						local plan = api.sess.ctfPlans[RED]
						role = if plan ~= nil then plan.roles[hunter] else role
						return best < 6
					end,
				})
				check(role == "chase", id .. ": role " .. tostring(role))
				check(first ~= nil and best < 6, `{id}: got only within {math.floor(best)} m of the carrier`)
			end
		end,
	},
	{
		name = "a bot goes back for our dropped flag and returns it",
		fn = function()
			arenaId()
			for _, id in ARENAS do
				local returned: string? = nil
				CtfSim.run(id, "hard", 19, {
					perTeam = 1,
					setup = function(api)
						local enemy = teamOf(api, BLUE)[1]
						api.sess.ais[enemy] = nil
						-- drop our flag a third of the way towards theirs
						local ctf = api.sess.ctf :: any
						local a, b = ctf.red.base, ctf.blue.base
						local want = { x = a.x + (b.x - a.x) / 3, y = a.y, z = a.z + (b.z - a.z) / 3 }
						local graph = api.sess.graph :: ArenaGraph.Graph
						local node = ArenaGraph.findOutOfRoadSector(graph, want, false)
						local c = graph.nodes[node].center
						local hit = api.world.raycast({ x = c.x, y = c.y + 2, z = c.z }, { x = 0, y = -1, z = 0 }, 20)
						ctf.red.status = "dropped"
						ctf.red.pos = if hit ~= nil then hit.point else c
					end,
					observe = function(_api, _t, events)
						for _, e in events do
							if e.kind == "flag" and e.action == "return" then
								returned = e.id
							end
						end
						return returned ~= nil
					end,
				})
				check(returned ~= nil, id .. ": the flag timed out instead of being returned")
			end
		end,
	},
	{
		name = "a bot nosed into a wall backs out and drives on instead of spinning on the spot",
		fn = function()
			arenaId()
			for _, id in ARENAS do
				local from: Math3D.Vec3? = nil
				local moved = 0.0
				local turned, lastYaw = 0.0, nil :: number?
				CtfSim.run(id, "hard", 10, {
					perTeam = 1,
					setup = function(api)
						-- face away from the enemy flag, at the arena wall behind the start
						local me = teamOf(api, RED)[1]
						local st = api.states[me]
						local flag = (api.sess.arena.blueFlag :: any).pos
						local yaw = math.atan2(st.pos.x - flag.x, st.pos.z - flag.z)
						ArenaSession.placeKart(st, st.pos, yaw, api.world)
						from = { x = st.pos.x, y = st.pos.y, z = st.pos.z }
					end,
					observe = function(api)
						local st = api.states[teamOf(api, RED)[1]]
						local _, _, fwd = Math3D.quatBasis(st.rot)
						local yaw = math.atan2(fwd.x, fwd.z)
						if lastYaw ~= nil then
							turned += math.abs((yaw - lastYaw + math.pi) % (2 * math.pi) - math.pi)
						end
						lastYaw = yaw
						moved = math.max(moved, flat(st.pos, from :: Math3D.Vec3))
						return false
					end,
				})
				check(moved > 20, `{id}: moved only {math.floor(moved)} m in 10 s`)
				check(turned < 4 * math.pi, `{id}: turned {math.floor(math.deg(turned))} degrees: spinning`)
			end
		end,
	},
}

-- Flags that are off the navmesh: up temple's platforms, jumping at lasdunas, down to candela (one case per map, so the
-- sharded runner can place them on different cores).
for _, id in { "temple", "lasdunasarena", "arena_candela_city" } do
	table.insert(tests, {
		name = `bots take a flag that is off the navmesh on {id}`,
		fn = function()
			local picked: string? = nil
			local m = CtfSim.run(id, "hard", 90, {
				observe = function(_api, _t, events)
					for _, e in events do
						if e.kind == "flag" and e.action == "pickup" then
							picked = e.id
						end
					end
					return picked ~= nil
				end,
			})
			check(picked ~= nil, `{id}: no bot took a flag: {CtfSim.describe(m)}`)
		end,
	})
end

return tests
