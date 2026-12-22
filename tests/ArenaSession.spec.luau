--!strict
-- tests/ArenaSession.spec.luau
-- Whole-match integration on the generated arena data: AI soccer on icy_soccer_field's navmesh, 3-Strikes,
-- Free For All and Capture the Flag sessions fed with real KartSolver states.

local ArenaData = require("../src/shared/track/ArenaData")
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

local TPS = ArenaModeTuning.TICKS_PER_SECOND
local DT = 1 / TPS
local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE

local function newKart(pos: { x: number, y: number, z: number }, yaw: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	return KartSolver.createState(prof, { x = pos.x, y = pos.y, z = pos.z }, yaw)
end

local function contextFor(states: { [string]: KartSolver.KartState }): ArenaSession.Context
	return {
		getState = function(sid: string)
			return states[sid]
		end,
		query = ContactWorld.query,
		dt = DT,
		active = true,
		itemWorld = nil,
	}
end

local function eventKinds(events: { ArenaSession.Event }): { string }
	local out: { string } = {}
	for _, e in events do
		table.insert(out, e.kind)
	end
	return out
end

local function has(events: { ArenaSession.Event }, kind: string): boolean
	return table.find(eventKinds(events), kind) ~= nil
end

local function enableBall(ball: any)
	ball.enabled = true
end

local tests: { TestCase } = {
	{
		name = "soccer start poses: team slots map to the icy starts (blue 0,2,4 / red 1,3,5) facing the field",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local entries = TeamAssign.build({ "a1", "a2", "a3", "a4" }, 2, { { id = "me", team = BLUE } })
			local teams: { [string]: number } = {}
			local slots: { [string]: number } = {}
			local ids: { string } = {}
			for _, e in entries do
				teams[e.id] = e.team
				slots[e.id] = e.slot
				table.insert(ids, e.id)
			end
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "SOCCER",
				difficulty = "hard",
				ids = ids,
				humans = { "me" },
				teams = teams,
				slots = slots,
			})
			local pos0, yaw0 = ArenaSession.startPose(sess, "a3") -- first blue AI -> slot 0
			check(pos0.x == arena.battleStarts[1].pos.x and pos0.z == arena.battleStarts[1].pos.z)
			check(yaw0 == arena.battleStarts[1].yaw)
			local pos1 = ArenaSession.startPose(sess, "a1") -- first red AI -> slot 1
			check(pos1.z == arena.battleStarts[2].pos.z)
			-- the two slots are on opposite ends of the pitch and face each other
			check(pos0.z * pos1.z < 0, "red and blue start at opposite ends")
		end,
	},
	{
		name = "AI soccer on the real icy navmesh: the karts reach the puck and push it (a hitter is recorded, the puck leaves the center)",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local entries = TeamAssign.build({ "r1", "r2", "b1", "b2" }, 2, {})
			local teams: { [string]: number } = {}
			local slots: { [string]: number } = {}
			local ids: { string } = {}
			for _, e in entries do
				teams[e.id] = e.team
				slots[e.id] = e.slot
				table.insert(ids, e.id)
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
			local ctx = contextFor(states)
			local ball = sess.ball :: any
			local moved, touched = 0.0, false
			for tick = 1, 40 * TPS do
				for _, sid in ids do
					local st = states[sid]
					local input, _rescue = ArenaSession.aiInput(sess, sid, st, ctx)
					KartSolver.step(st, input, ContactWorld.query, DT)
				end
				ArenaSession.step(sess, ctx)
				moved = math.max(moved, math.sqrt(ball.pos.x ^ 2 + ball.pos.z ^ 2))
				touched = touched or ball.hitter ~= nil or (sess.soccer :: any).ballHitter ~= nil
				if sess.over then
					break
				end
			end
			check(touched, "an AI kart touched the puck within 40 s")
			check(moved > 3, "the puck travelled away from the center drop (" .. moved .. " m)")
			check(ball.pos.y > -1, "the puck never fell through the floor")
			for _, sid in ids do
				check(states[sid].pos.y > -1 and states[sid].pos.y < 3, sid .. " stayed on the ice")
			end
		end,
	},
	{
		name = "3-Strikes session: three hits eliminate a kart, the last kart standing ends the match with finishAll",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "THREE_STRIKES",
				difficulty = "hard",
				ids = { "a", "b", "c" },
				humans = { "c" },
			})
			local states = {
				a = newKart({ x = 0, y = 0.3, z = 0 }, 0),
				b = newKart({ x = 10, y = 0.3, z = 0 }, 0),
				c = newKart({ x = 20, y = 0.3, z = 0 }, 0),
			}
			local ctx = contextFor(states)
			local events: { ArenaSession.Event } = {}
			for _ = 1, 3 do
				for _, e in ArenaSession.kartHit(sess, "a", "b", ctx) do
					table.insert(events, e)
				end
			end
			check(has(events, "strike") and has(events, "eliminate"))
			check(ArenaSession.isEliminated(sess, "a") and not sess.over)
			for _ = 1, 3 do
				for _, e in ArenaSession.kartHit(sess, "b", nil, ctx) do
					table.insert(events, e)
				end
			end
			check(sess.over and has(events, "finishAll"))
			local finish: ArenaSession.Event
			for _, e in events do
				if e.kind == "finishAll" then
					finish = e
				end
			end
			check((finish.order :: { string })[1] == "c", "the survivor wins")
			check(ArenaSession.kartValues(sess).c == 3)
		end,
	},
	{
		name = "FFA session: scores follow hits and the time limit ends the match",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "FREE_FOR_ALL",
				difficulty = "hard",
				ids = { "a", "b" },
				humans = {},
				config = { timeLimit = 2, hitLimit = 0 },
			})
			local ctx =
				contextFor({ a = newKart({ x = 0, y = 0.3, z = 0 }, 0), b = newKart({ x = 10, y = 0.3, z = 0 }, 0) })
			ArenaSession.kartHit(sess, "b", "a", ctx)
			ArenaSession.kartHit(sess, "b", "a", ctx)
			ArenaSession.kartHit(sess, "a", "a", ctx)
			local values = ArenaSession.kartValues(sess)
			check(values.a == 1 and values.b == 0, "a: +2 hits -1 self-hit")
			local over = false
			for _ = 1, 2 * TPS + 2 do
				if has(ArenaSession.step(sess, ctx), "finishAll") then
					over = true
					break
				end
			end
			check(over and sess.over)
			check(not has(ArenaSession.step(sess, ctx), "finishAll"), "no second finish event")
		end,
	},
	{
		name = "CTF session on olivermath data: pickup, drop on hit, capture",
		fn = function()
			local arena = ArenaData.get("olivermath") :: ArenaData.SimArena
			check(arena.isCtf and arena.navmesh == nil, "olivermath is a CTF track with no navmesh")
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "CAPTURE_THE_FLAG",
				difficulty = "hard",
				ids = { "r", "b" },
				humans = {},
				teams = { r = RED, b = BLUE },
				slots = { r = 1, b = 0 },
				config = { captureLimit = 1 },
			})
			local red = arena.redFlag :: ArenaData.SimPlacement
			local blue = arena.blueFlag :: ArenaData.SimPlacement
			local states =
				{ r = newKart(blue.pos, 0), b = newKart({ x = red.pos.x + 60, y = red.pos.y, z = red.pos.z }, 0) }
			states.r.pos.y = blue.pos.y
			local ctx = contextFor(states)
			local ev = ArenaSession.step(sess, ctx)
			check(has(ev, "flag"), "the red kart grabbed the blue flag from its base")
			check((sess.ctf :: any).blue.holder == "r")
			-- hit: the carrier drops it where it stands (flat ground below, y = 0)
			local drop = ArenaSession.kartHit(sess, "r", "b", ctx)
			check(has(drop, "flag") and has(drop, "score"))
			check((sess.ctf :: any).blue.status == "dropped")
			check(ArenaSession.kartValues(sess).b == 1, "the hitter scored a FFA point")
			-- the red kart picks the flag up again (its own team = red, the flag is blue's) and carries it home
			states.r.pos = { x = blue.pos.x, y = blue.pos.y, z = blue.pos.z }
			ArenaSession.step(sess, ctx)
			check((sess.ctf :: any).blue.holder == "r")
			states.r.pos = { x = red.pos.x, y = red.pos.y, z = red.pos.z }
			local capture = ArenaSession.step(sess, ctx)
			check(has(capture, "capture") and has(capture, "finishAll") and sess.over)
			local snap = ArenaSession.snapshot(sess)
			check(snap.redScore == 1 and snap.blueScore == 0 and snap.kind == "CAPTURE_THE_FLAG")
		end,
	},
	{
		name = "snapshots are plain serialisable tables; ballNet only exists for soccer",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local soccer = ArenaSession.new({
				arena = arena,
				raceType = "SOCCER",
				difficulty = "easy",
				ids = { "r1", "b1" },
				humans = {},
				teams = { r1 = RED, b1 = BLUE },
				slots = { r1 = 1, b1 = 0 },
			})
			local snap = ArenaSession.snapshot(soccer)
			check(snap.kind == "SOCCER" and snap.redScore == 0 and snap.blueScore == 0 and snap.goalPhase == false)
			check(snap.goalTarget == ArenaModeTuning.SOCCER_GOALS_TO_WIN)
			local net = ArenaSession.ballNet(soccer)
			check(net ~= nil and #net == 14)
			local ts = ArenaSession.new({
				arena = arena,
				raceType = "THREE_STRIKES",
				difficulty = "easy",
				ids = { "a", "b" },
				humans = {},
			})
			check(ArenaSession.ballNet(ts) == nil)
			check(not pcall(function()
				ArenaSession.new({
					arena = arena,
					raceType = "CAPTURE_THE_FLAG",
					difficulty = "easy",
					ids = { "a" },
					humans = {},
				})
			end), "icy has no CTF flag bases")
		end,
	},
	{
		name = "soccer goal phase freezes the karts at their goal-time pose, then sends them back to their start slots",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "SOCCER",
				difficulty = "hard",
				ids = { "r1", "b1" },
				humans = {},
				teams = { r1 = RED, b1 = BLUE },
				slots = { r1 = 1, b1 = 0 },
				config = { goalTarget = 3 },
			})
			local states = {}
			for _, sid in { "r1", "b1" } do
				local pos, yaw = ArenaSession.startPose(sess, sid)
				states[sid] = newKart(pos, yaw)
			end
			local ctx = contextFor(states)
			-- r1 touched the ball, which then rolls across the first_goal line (z = +64.5 in the STK frame)
			local ball = sess.ball :: any
			enableBall(ball)
			ball.pos = { x = 0, y = 0.36, z = 64.0 }
			ball.prevPos = { x = 0, y = 0.36, z = 64.0 }
			ball.linVel = { x = 0, y = 0, z = 12 }
			(sess.soccer :: any).ballHitter = "r1"
			local events: { ArenaSession.Event } = {}
			for _ = 1, 40 do
				for _, e in ArenaSession.step(sess, ctx) do
					table.insert(events, e)
				end
				if has(events, "goal") then
					break
				end
			end
			check(has(events, "goal"), "the puck crossed the goal line")
			local snap = ArenaSession.snapshot(sess)
			check(snap.redScore == 1 and snap.goalPhase == true)
			-- drive a kart during the phase: it is held where it was
			local held = { x = states.b1.pos.x, y = states.b1.pos.y, z = states.b1.pos.z }
			states.b1.pos.x += 5
			ArenaSession.step(sess, ctx)
			check(math.abs(states.b1.pos.x - held.x) < 1e-6, "frozen during the goal phase")
			-- run to the end of the phase: both karts are placed back on their slots
			local placed = 0
			for _ = 1, 3 * TPS + 5 do
				for _, e in ArenaSession.step(sess, ctx) do
					if e.kind == "place" then
						placed += 1
					end
				end
			end
			check(placed == 2, "karts were moved to their starts")
			local p1 = ArenaSession.startPose(sess, "b1")
			check(math.abs(states.b1.pos.x - p1.x) < 1e-6 and math.abs(states.b1.pos.z - p1.z) < 1e-6)
			check(
				ball.enabled and ball.pos.x == arena.ball.pos.x and ball.pos.z == arena.ball.pos.z,
				"puck back at the center drop"
			)
		end,
	},
	{
		name = "alien_signal and ancient_colosseum_labyrinth load with navmesh, battle/CTF starts, and flag bases",
		fn = function()
			for _, spec in
				{
					{ id = "alien_signal", quads = 772, battle = 10, ctf = 16 },
					{ id = "ancient_colosseum_labyrinth", quads = 1052, battle = 10, ctf = 16 },
					{ id = "arena_candela_city", quads = 862, battle = 10, ctf = 16 },
					{ id = "lasdunasarena", quads = 1316, battle = 10, ctf = 16 },
					{ id = "stadium", quads = 513, battle = 10, ctf = 16 },
				}
			do
				local arena = ArenaData.get(spec.id) :: ArenaData.SimArena
				check(arena ~= nil, spec.id .. " present")
				check(arena.kind == "battle" and arena.isCtf, spec.id .. " is battle+CTF")
				check(arena.navmesh ~= nil and #(arena.navmesh :: any).quads == spec.quads, spec.id .. " navmesh quads")
				check(#arena.battleStarts == spec.battle, spec.id .. " battleStarts")
				check(#arena.ctfStarts == spec.ctf, spec.id .. " ctfStarts")
				check(arena.redFlag ~= nil and arena.blueFlag ~= nil, spec.id .. " red/blue flags")
				local ts = ArenaSession.new({
					arena = arena,
					raceType = "THREE_STRIKES",
					difficulty = "medium",
					ids = { "p1", "ai1" },
					humans = { p1 = true },
				})
				check(ArenaSession.snapshot(ts).kind == "THREE_STRIKES", spec.id .. " 3-strikes")
				local ctf = ArenaSession.new({
					arena = arena,
					raceType = "CAPTURE_THE_FLAG",
					difficulty = "medium",
					ids = { "r1", "b1" },
					humans = { r1 = true },
					teams = { r1 = RED, b1 = BLUE },
					config = { captureLimit = 5 },
				})
				check(ArenaSession.snapshot(ctf).kind == "CAPTURE_THE_FLAG", spec.id .. " CTF")
			end
		end,
	},
	{
		name = "battleisland loads as battle-only arena with navmesh and 6 battle starts",
		fn = function()
			local arena = ArenaData.get("battleisland") :: ArenaData.SimArena
			check(arena ~= nil, "battleisland present")
			check(arena.kind == "battle" and not arena.isCtf, "battleisland is battle-only (no CTF)")
			check(arena.navmesh ~= nil and #(arena.navmesh :: any).quads == 383, "battleisland navmesh quads")
			check(#arena.battleStarts == 6, "battleisland battleStarts")
			check(#arena.ctfStarts == 0, "battleisland ctfStarts")
			local ts = ArenaSession.new({
				arena = arena,
				raceType = "THREE_STRIKES",
				difficulty = "medium",
				ids = { "p1", "ai1" },
				humans = { p1 = true },
			})
			check(ArenaSession.snapshot(ts).kind == "THREE_STRIKES", "battleisland 3-strikes")
		end,
	},
	{
		name = "cave loads as battle-only arena with navmesh and 4 battle starts",
		fn = function()
			local arena = ArenaData.get("cave") :: ArenaData.SimArena
			check(arena ~= nil, "cave present")
			check(arena.kind == "battle" and not arena.isCtf, "cave is battle-only (no CTF)")
			check(arena.navmesh ~= nil and #(arena.navmesh :: any).quads == 288, "cave navmesh quads")
			check(#arena.battleStarts == 4, "cave battleStarts")
			check(#arena.ctfStarts == 0, "cave ctfStarts")
			local ts = ArenaSession.new({
				arena = arena,
				raceType = "THREE_STRIKES",
				difficulty = "medium",
				ids = { "p1", "ai1" },
				humans = { p1 = true },
			})
			check(ArenaSession.snapshot(ts).kind == "THREE_STRIKES", "cave 3-strikes")
		end,
	},
	{
		name = "pumpkin_park loads as battle-only arena with navmesh and 10 battle starts",
		fn = function()
			local arena = ArenaData.get("pumpkin_park") :: ArenaData.SimArena
			check(arena ~= nil, "pumpkin_park present")
			check(arena.kind == "battle" and not arena.isCtf, "pumpkin_park is battle-only (no CTF)")
			check(arena.navmesh ~= nil and #(arena.navmesh :: any).quads == 529, "pumpkin_park navmesh quads")
			check(#arena.battleStarts == 10, "pumpkin_park battleStarts")
			check(#arena.ctfStarts == 0, "pumpkin_park ctfStarts")
			local ts = ArenaSession.new({
				arena = arena,
				raceType = "THREE_STRIKES",
				difficulty = "medium",
				ids = { "p1", "ai1" },
				humans = { p1 = true },
			})
			check(ArenaSession.snapshot(ts).kind == "THREE_STRIKES", "pumpkin_park 3-strikes")
		end,
	},
	{
		name = "a rescued kart lands at rest height on the floor under its start, not at the raw scene height",
		fn = function()
			-- the-plains: scene.xml starts at y 0 over a floor at -0.1 (the kart came back inside the ground).
			local floorY = -0.1
			local query: KartSolver.WorldQuery = {
				raycast = function(origin, dir, length)
					local distance = (origin.y - floorY) / -dir.y
					if dir.y >= 0 or distance < 0 or distance > length then
						return nil
					end
					return {
						point = { x = origin.x, y = floorY, z = origin.z },
						normal = { x = 0, y = 1, z = 0 },
						distance = distance,
						materialName = "grass.png",
					}
				end,
			}
			local starts = {
				{ pos = { x = 0, y = 0, z = 0 }, yaw = 1 },
				{ pos = { x = 40, y = 0, z = 0 }, yaw = 2 },
			}
			local arena = { battleStarts = starts, ctfStarts = starts }
			local battle: any = { raceType = "THREE_STRIKES", arena = arena, slots = {}, index = { p1 = 1 } }
			local pos, yaw = ArenaSession.rescuePose(battle, "p1", { { x = 1, y = 0, z = 0 } }, query, 0.8)
			check(pos.x == 40 and yaw == 2, "the start farthest from the other kart")
			check(math.abs(pos.y - (floorY + KartTuning.suspension.rest)) < 1e-9, `battle y {pos.y}`)
			local soccer: any = { raceType = "SOCCER", arena = arena, slots = { p1 = 0 }, index = {} }
			pos, yaw = ArenaSession.rescuePose(soccer, "p1", {}, query, 0.8)
			check(pos.x == 0 and yaw == 1, "soccer keeps the kart's own start slot")
			check(math.abs(pos.y - (floorY + KartTuning.suspension.rest)) < 1e-9, `soccer y {pos.y}`)
		end,
	},
}

return tests
