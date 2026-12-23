-- tests/CtfRecovery.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- CTF bots where they got stuck live: sunken platforms without a mesh, reset floors beside them and rescues onto
-- them (metal-chaos), and rail fences whose ends a kart catches (battle-at-the-tall-8). Hand-built worlds; the fence
-- and rail sizes are the ones in tall-8's collision.

local ArenaAI = require("../src/shared/ai/ArenaAI")
local ArenaFixtures = require("./support/ArenaFixtures")
local ArenaGraph = require("../src/shared/track/ArenaGraph")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local ChunkWorld = require("./support/ChunkWorld")
local CtfAI = require("../src/shared/ai/CtfAI")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

type Box = { any } -- x0, x1, y0, y1, z0, z1, material

local PIT = "ctf_pit.png"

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
						materialName = b[7] or "floor",
					}
				end
			end
			return best
		end,
	}
end

local function withPitMaterial(body: () -> ())
	local before = SurfaceMaterials.getActiveTrackId()
	SurfaceMaterials.register("ctf_recovery_test", { [PIT] = { reset = true } })
	SurfaceMaterials.setActive("ctf_recovery_test")
	local ok, err = pcall(body)
	SurfaceMaterials.setActive(before)
	if not ok then
		error(err, 0)
	end
end

local function kartAt(x: number, y: number, z: number, yaw: number): KartSolver.KartState
	local st = KartSolver.createState(KartTuning.buildProfileForKart("tux", "hard"), { x = x, y = y, z = z }, yaw, 1)
	st.isOnGround = true
	return st
end

-- A collision chunk (studs, z flipped) holding one box given in the STK frame.
local function boxChunk(x0: number, x1: number, y0: number, y1: number, z0: number, z1: number): any
	local verts = {}
	for _, y in { y0, y1 } do
		for _, z in { z0, z1 } do
			for _, x in { x0, x1 } do
				table.insert(verts, x)
				table.insert(verts, y)
				table.insert(verts, -z)
			end
		end
	end
	-- the four upright faces
	local tris = { 1, 2, 6, 1, 6, 5, 3, 7, 8, 3, 8, 4, 1, 5, 7, 1, 7, 3, 2, 4, 8, 2, 8, 6 }
	return { material = "rail.png", center = { 0, 0, 0 }, verts = verts, tris = tris }
end

-- Mesh on an upper floor (x -1..8, y 0); a platform 4 m below (x 10..20) with none; a lower mesh floor (x 24..32,
-- y -8) whose half at z < 6 is a reset floor.
local function platformGraph(): ArenaGraph.Graph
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
	return ArenaGraph.new(nav)
end

local PLATFORM_BOXES: { Box } = {
	{ -1, 10, -1, 0, -1, 13 },
	{ 10, 20, -5, -4, -1, 13 },
	{ 20, 33, -9, -8, 6, 13 },
	{ 20, 33, -9, -8, -1, 6, PIT },
}

export type TestCase = { name: string, fn: () -> () }

local tests: { TestCase } = {
	{
		name = "a drop off a sunken platform lands clear of the reset floor beside it",
		fn = function()
			withPitMaterial(function()
				local way = CtfAI.approach(platformGraph(), boxWorld(PLATFORM_BOXES), { x = 15, y = -4, z = 3 })
				check(way.reachable and way.exit ~= nil, "no way in and out")
				for _, p in (way.exit :: any).path do
					check(p.y > -7 or p.z >= 7.4, `drops out beside the reset floor at ({p.x}, {p.z})`)
				end
			end)
		end,
	},
	{
		name = "a bot on a sunken platform where no flag stands drives off it",
		fn = function()
			withPitMaterial(function()
				local world = boxWorld(PLATFORM_BOXES)
				local graph = platformGraph()
				local ai = ArenaAI.create(graph, "hard")
				ai.ctf = true
				local st = kartAt(15, -3.7, 8, 0)
				local function flag(x: number): CtfAI.Flag
					local pos = { x = x, y = 0, z = 6 }
					local approach = CtfAI.approach(graph, world, pos)
					return {
						pos = pos,
						approach = approach,
						baseApproach = approach,
						node = approach.node,
						base = pos,
						baseNode = approach.node,
						status = "base",
						holder = nil,
					}
				end
				local board: CtfAI.Board = {
					karts = { { id = "ai_1", pos = st.pos, node = nil, team = 0, isBot = true, speed = 0 } },
					own = flag(2),
					enemy = flag(6),
					ring = {},
					tick = 0,
				}
				local drive: KartSolver.KartInput = {
					accel = 0,
					brake = false,
					steer = 0,
					drift = false,
					nitro = false,
					fire = false,
					lookBack = false,
				}
				for _ = 1, 10 * 120 do
					board.karts[1].pos = st.pos
					local ctx: ArenaAI.Context = { query = world, items = {} }
					local target = CtfAI.findTarget(ai, "attack", "ai_1", board, st, ctx)
					drive = ArenaAI.computeInput(ai, st, 1 / 120, target, ctx)
					drive = ArenaAI.keepOffEdges(ai, st, drive, world)
					KartSolver.step(st, drive, world, 1 / 120)
					check(st.pos.y > -10, "fell into the reset floor")
					if st.pos.y < -7 then
						return
					end
				end
				error(`still on the platform at ({st.pos.x}, {st.pos.y}, {st.pos.z})`)
			end)
		end,
	},
	{
		name = "a CTF bot stops short of a reset floor, but not on a jump",
		fn = function()
			withPitMaterial(function()
				local world = boxWorld({ { -5, 5, -1, 0, -5, 5 }, { -20, 20, -12, -11, -20, 20, PIT } })
				local ai = ArenaAI.create(ArenaGraph.new(ArenaFixtures.grid(1, 1, 4)), "hard")
				local st = kartAt(0, 0.3, 3, 0)
				st.speed = 6
				local drive: KartSolver.KartInput =
					{ accel = 1, brake = false, steer = 0, drift = false, nitro = true, fire = false, lookBack = false }
				check(ArenaAI.keepOffEdges(ai, st, drive, world) == drive, "only CTF bots are guarded")
				ai.ctf = true
				check(ArenaAI.keepOffEdges(ai, st, drive, world).brake, "drove on over the reset floor")
				ai.leap = true
				check(ArenaAI.keepOffEdges(ai, st, drive, world) == drive, "braked on a jump")
			end)
		end,
	},
	{
		name = "a CTF bot is rescued neither to an off-mesh start nor to the same one twice running",
		fn = function()
			local graph = ArenaGraph.new(ArenaFixtures.grid(8, 1, 4))
			local starts = {
				{ pos = { x = 2, y = 0, z = 2 }, yaw = 1 },
				{ pos = { x = 30, y = 0, z = 2 }, yaw = 2 },
				{ pos = { x = 90, y = 0, z = 2 }, yaw = 3 }, -- off the mesh, and the farthest from the other kart
			}
			local sess: any = {
				raceType = "CAPTURE_THE_FLAG",
				arena = { battleStarts = starts, ctfStarts = starts, redFlag = starts[1], blueFlag = starts[2] },
				graph = graph,
				ctf = {},
				ais = { ai_1 = {} },
				ctfRescueStarts = {},
				slots = {},
				index = {},
			}
			local others = { { x = 0, y = 0, z = 0 } }
			local first = ArenaSession.rescuePose(sess, "ai_1", others, nil, 0.8)
			local second = ArenaSession.rescuePose(sess, "ai_1", others, nil, 0.8)
			check(first.x == 30, `rescued to x {first.x}`)
			check(second.x == 2, `rescued to the same start again (x {second.x})`)
		end,
	},
	{
		name = "rail fences cut a link even when the floor under the node reads 0.3 m low",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(4, 3, 4))
			local world = boxWorld({
				{ -1, 17, -1, -0.36, -1, 13 },
				{ 7.95, 8.05, 0.16, 0.66, -1, 8 },
				{ 7.95, 8.05, 0.96, 1.46, -1, 8 },
			})
			local open = CtfAI.openGraph(g, world, { x = 2, y = 0, z = 2 }, { x = 14, y = 0, z = 2 })
			check(table.find(open.nodes[2].adjacents, 3) == nil, "the link through the rails stayed")
		end,
	},
	{
		name = "a link past a fence end with no room for a kart is taken only when there is no other way",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(4, 3, 4))
			-- the fence stops 0.6 m short of the row of nodes at z = 6
			local world = boxWorld({
				{ -1, 17, -1, 0, -1, 13 },
				{ 7.95, 8.05, 0.16, 0.66, -1, 5.4 },
				{ 7.95, 8.05, 0.96, 1.46, -1, 5.4 },
			})
			local open = CtfAI.openGraph(g, world, { x = 2, y = 0, z = 2 }, { x = 14, y = 0, z = 2 })
			check(table.find(open.nodes[6].adjacents, 7) ~= nil, "the narrow link was removed")
			local weight = open.weight :: (number, number) -> number
			check(weight(6, 7) > 1, "the link past the fence end costs no more")
			check(weight(10, 11) == 1, "the wide link costs more")
			local path = ArenaGraph.path(open, 6, 7) :: { number }
			check(#path > 2, "the path still squeezes past the fence end")
		end,
	},
	{
		name = "an aim point close to a wall is moved off it",
		fn = function()
			local g = ArenaGraph.new(ArenaFixtures.grid(3, 1, 4))
			local world = boxWorld({ { -1, 13, -1, 0, -1, 5 }, { 6.6, 6.8, 0, 2, -1, 5 } })
			local open = CtfAI.openGraph(g, world, { x = 2, y = 0, z = 2 }, { x = 10, y = 0, z = 2 })
			check(6.6 - open.nodes[2].center.x > 1.1, `aim point left at x {open.nodes[2].center.x}`)
		end,
	},
	{
		name = "the test world stops a chassis half over a fence end, as Studio does",
		fn = function()
			-- tall-8's ColChunk_3884: 0.15 m thick, rail 0.16..0.66 m, ending at z 80.8
			local world = ChunkWorld.new({ boxChunk(22.47, 22.62, 0.16, 0.66, 77.1, 80.8) }, "CAPTURE_THE_FLAG")
			local half = { x = 0.5, y = 0.34, z = 0.65 }
			-- heading -x, the chassis centre 0.3 m past the end: only its side is beside the fence
			local rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, -math.pi / 2)
			local center = { x = 23.6, y = 0.6, z = 81.1 }
			local hit = world.sweepChassis(center, rot, half, { x = -0.6, y = 0, z = 0 })
			check(hit ~= nil and hit.fraction < 0.7, "passed through the end of the fence")
			check(world.checkChassisOverlap({ x = 22.6, y = 0.6, z = 81.1 }, rot, half), "no overlap at the end")
			check(not world.checkChassisOverlap({ x = 22.6, y = 0.6, z = 81.6 }, rot, half), "overlap clear of the end")
		end,
	},
	{
		name = "a CTF bot backs up at once for the spot itself, not for a quad on the way to it",
		fn = function()
			local graph = ArenaGraph.new(ArenaFixtures.grid(1, 3, 4))
			local function braking(ctf: boolean): boolean
				local ai = ArenaAI.create(graph, "hard")
				ai.ctf = ctf
				-- facing +x on the first quad, the next one inside the turning circle to its left
				local st = kartAt(0.5, 0.3, 0.5, math.pi / 2)
				st.speed = 5
				local target = { point = graph.nodes[3].center, node = 3, precise = true }
				return (ArenaAI.computeInput(ai, st, 1 / 120, target, {})).brake
			end
			check(braking(false), "the set-up does not back up at all")
			check(not braking(true), "backed up for a waypoint")
		end,
	},
	{
		name = "a CTF bot held by the overlap guard drives straight back, then straight on; a slow one is left alone",
		fn = function()
			local ai = ArenaAI.create(ArenaGraph.new(ArenaFixtures.grid(1, 1, 4)), "hard")
			local st = kartAt(2, 0.3, 2, 0)
			local drive: KartSolver.KartInput =
				{ accel = 1, brake = false, steer = 1, drift = true, nitro = true, fire = false, lookBack = false }
			st.stuckTicks = 60
			check(ArenaAI.freePinned(ai, st, drive) == drive, "only CTF bots are freed")
			ai.ctf = true
			st.stuckTicks = 0
			for _ = 1, 5 * 120 do
				check(ArenaAI.freePinned(ai, st, drive) == drive, "a kart standing still was taken for a caught one")
			end
			local function caught(): KartSolver.KartInput
				st.stuckTicks = 60
				local out = ArenaAI.freePinned(ai, st, drive)
				st.stuckTicks = 0
				check(out.steer == 0 and not out.drift and not out.nitro, "the drive out is not straight")
				local ticks = 1
				while ArenaAI.freePinned(ai, st, drive) ~= drive do
					ticks += 1
				end
				check(ticks == 90, `held for {ticks} ticks`)
				return out
			end
			check(caught().brake, "did not back out")
			check(not caught().brake, "backed into it again")
			for _ = 1, 3 * 120 do
				ArenaAI.freePinned(ai, st, drive)
			end
			check(caught().brake, "a new catch later does not start with backing out")
		end,
	},
}

return tests
