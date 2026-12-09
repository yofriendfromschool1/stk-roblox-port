--!strict
-- tests/LiveJoin.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Spectate / live join rules (server_lobby.cpp:L1158-L1293, race_manager.hpp:L941-L946): the ranked gate, the
-- mode gate, team balancing, the 3 s hold, registration in the running 120 Hz arena simulation and the wire path
-- to existing racers and spectators.

local ArenaData = require("../src/shared/track/ArenaData")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local ContactWorld = require("./support/ContactWorld")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local LiveJoinHold = require("../src/shared/sim/LiveJoinHold")
local LiveJoinPolicy = require("../src/shared/net/LiveJoinPolicy")
local ModeDirector = require("../src/shared/race/modes/ModeDirector")
local NetCodec = require("../src/shared/net/NetCodec")
local ServerInputBuffer = require("../src/shared/net/ServerInputBuffer")
local SnapshotThrottle = require("../src/shared/net/SnapshotThrottle")
local TeamAssign = require("../src/shared/race/modes/TeamAssign")

type TestCase = { name: string, fn: () -> () }
type Kart = GreyboxProtocol.RemoteKartState

local TPS = ArenaModeTuning.TICKS_PER_SECOND
local DT = 1 / TPS
local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function ctx(overrides: { [string]: any }?): LiveJoinPolicy.Context
	local base: { [string]: any } = {
		isRanked = false,
		raceType = "SOCCER",
		phase = "RACING",
		racePhaseActive = true,
		matchOver = false,
		leaderProgress = nil,
		kartCount = 6,
		kartCapacity = 12,
	}
	for k, v in overrides or {} do
		base[k] = v
	end
	return base :: any
end

local function newKart(pos: { x: number, y: number, z: number }, yaw: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	return KartSolver.createState(prof, { x = pos.x, y = pos.y, z = pos.z }, yaw)
end

local function remoteKart(id: string, x: number): Kart
	return {
		id = id,
		kartId = "tux",
		pos = { x, 0.3, 0 },
		rot = { 1, 0, 0, 0 },
		linVel = { 0, 0, 0 },
		speed = 0,
		steer = 0,
		attachmentType = 0,
		plungerFaceTicks = 0,
		isSquashed = false,
		rank = 2,
		lap = 1,
		nextCheckpoint = 3,
		trackNodeIdx = 40,
		lapStartTick = 900,
		heldPowerup = 0,
		heldPowerupCount = 0,
		heldAccel = 1,
	}
end

-- A soccer match on icy_soccer_field: three red and three blue AI karts plus one human on blue.
type Match = {
	sess: ArenaSession.Session,
	teams: { [string]: number },
	slots: { [string]: number },
	states: { [string]: KartSolver.KartState },
	arena: ArenaData.SimArena,
}

local function soccerMatch(): Match
	local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
	local aiIds = { "ai_1", "ai_2", "ai_3", "ai_4", "ai_5" }
	local entries = TeamAssign.build(aiIds, 3, { { id = "100", team = BLUE } })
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
		humans = { "100" },
		teams = teams,
		slots = slots,
		config = { goalTarget = 5 },
	})
	local states: { [string]: KartSolver.KartState } = {}
	for _, sid in ids do
		local pos, yaw = ArenaSession.startPose(sess, sid)
		states[sid] = newKart(pos, yaw)
		if sid ~= "100" then
			ArenaSession.addAi(sess, sid)
		end
	end
	return { sess = sess, teams = teams, slots = slots, states = states, arena = arena }
end

local function arenaCtx(states: { [string]: KartSolver.KartState }): ArenaSession.Context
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

local function finitePose(st: KartSolver.KartState): boolean
	local function ok(n: number): boolean
		return n == n and n ~= math.huge and n ~= -math.huge
	end
	return ok(st.pos.x) and ok(st.pos.y) and ok(st.pos.z) and ok(st.rot.w) and ok(st.speed)
end

local tests: { TestCase } = {
	{
		name = "ranked gate: a late joiner on a ranked match is refused in every mode and may only spectate",
		fn = function()
			for _, rt in { "NORMAL_RACE", "TIME_TRIAL", "SOCCER", "CAPTURE_THE_FLAG", "FREE_FOR_ALL", "THREE_STRIKES" } do
				local d = LiveJoinPolicy.evaluate(ctx({ isRanked = true, raceType = rt }))
				check(not d.allowed, rt .. " ranked live join must be rejected")
				check(d.reason == "RANKED_MATCH", rt .. " reason " .. tostring(d.reason))
				check(d.spectateAllowed, rt .. " ranked late joiner spectates")
			end
			check(
				LiveJoinPolicy.reasonText("RANKED_MATCH") == "Ranked match in progress — joining next round",
				"ranked banner text"
			)
		end,
	},
	{
		name = "mode gate (race_manager.hpp:L941-L946): only soccer, CTF and free for all accept a driving live join",
		fn = function()
			for _, rt in { "SOCCER", "CAPTURE_THE_FLAG", "FREE_FOR_ALL" } do
				local d = LiveJoinPolicy.evaluate(ctx({ raceType = rt }))
				check(d.allowed and d.reason == nil, rt .. " unranked live join allowed")
			end
			for _, rt in { "NORMAL_RACE", "TIME_TRIAL", "THREE_STRIKES", "FOLLOW_THE_LEADER" } do
				local d = LiveJoinPolicy.evaluate(ctx({ raceType = rt }))
				check(not d.allowed and d.reason == "MODE_SPECTATE_ONLY", rt .. " spectate only")
				check(d.spectateAllowed)
			end
		end,
	},
	{
		name = "race-state gate: no live join outside the RACE phase, after the end, past 90% progress, or with no free start slot",
		fn = function()
			check(LiveJoinPolicy.evaluate(ctx({ phase = "LOBBY" })).reason == "NO_GAME")
			check(LiveJoinPolicy.evaluate(ctx({ phase = "LOADING" })).reason == "NO_GAME")
			check(LiveJoinPolicy.evaluate(ctx({ racePhaseActive = false })).reason == "NO_GAME")
			check(LiveJoinPolicy.evaluate(ctx({ matchOver = true })).reason == "NO_GAME")
			-- server_lobby.cpp:L1186
			check(LiveJoinPolicy.evaluate(ctx({ raceType = "NORMAL_RACE", leaderProgress = 0.91 })).reason == "NO_GAME")
			check(
				LiveJoinPolicy.evaluate(ctx({ raceType = "NORMAL_RACE", leaderProgress = 0.9 })).reason
					== "MODE_SPECTATE_ONLY"
			)
			check(LiveJoinPolicy.evaluate(ctx({ kartCount = 12, kartCapacity = 12 })).reason == "NO_PLACE")
			check(LiveJoinPolicy.evaluate(ctx({ kartCount = 11, kartCapacity = 12 })).allowed)
		end,
	},
	{
		name = "team balance (server_lobby.cpp:L1351): the joiner takes the smaller team, red on a tie, and the next free slot",
		fn = function()
			local m = soccerMatch() -- 3 red AI, 2 blue AI + 1 blue human = 3 / 3
			check(TeamAssign.liveJoinTeam(m.teams) == RED, "a tie goes to red")
			m.teams["x1"] = RED
			check(TeamAssign.liveJoinTeam(m.teams) == BLUE, "red is bigger, so blue")
			m.teams["x1"] = nil
			local slot = TeamAssign.nextSlot(m.slots, m.teams, RED)
			for id, s in m.slots do
				if m.teams[id] == RED then
					check(s ~= slot, "the slot is not already taken by " .. id)
				end
			end
			check(slot % 2 == 1, "red slots are the odd 0-based starts")
			local blueSlot = TeamAssign.nextSlot(m.slots, m.teams, BLUE)
			check(blueSlot % 2 == 0, "blue slots are the even 0-based starts")
		end,
	},
	{
		name = "soccer live join: registered in the running 120 Hz simulation, held 3 m up for 3 s, then drivable with finite state",
		fn = function()
			local m = soccerMatch()
			local sid = "200"
			local team = TeamAssign.liveJoinTeam(m.teams)
			local slot = TeamAssign.nextSlot(m.slots, m.teams, team)
			check(ArenaSession.addLiveKart(m.sess, sid, team, slot))
			local idCount = #m.sess.ids
			check(ArenaSession.addLiveKart(m.sess, sid, team, slot), "a returning player is registered again")
			check(#m.sess.ids == idCount and m.sess.teams[sid] == team, "but never twice, and on the same team")
			check(m.sess.teams[sid] == team and m.sess.slots[sid] == slot and m.sess.humans[sid])
			check(m.sess.index[sid] == #m.sess.ids, "appended to the kart order")

			local pos, yaw = ArenaSession.startPose(m.sess, sid)
			local live = newKart(pos, yaw)
			m.states[sid] = live
			local startY = pos.y
			local hold = LiveJoinHold.new(pos, yaw, LiveJoinHold.untilTickFor(0))
			check(hold.untilTick == KartTuning.liveJoin.holdTicks, "3 s at 120 Hz")

			local context = arenaCtx(m.states)
			local others = {}
			for id in m.states do
				if id ~= sid and id ~= "100" then
					table.insert(others, id)
				end
			end
			local drive = table.clone(ServerInputBuffer.new().lastInput)
			drive.accel = 1
			local idle = table.clone(ServerInputBuffer.new().lastInput)
			for tick = 0, KartTuning.liveJoin.holdTicks - 1 do
				for _, id in others do
					local input = ArenaSession.aiInput(m.sess, id, m.states[id], context)
					KartSolver.step(m.states[id], input, ContactWorld.query, DT)
				end
				KartSolver.step(live, idle, ContactWorld.query, DT)
				check(LiveJoinHold.apply(hold, live, tick), "held at tick " .. tick)
				ArenaSession.step(m.sess, context)
				check(
					math.abs(live.pos.y - (startY + KartTuning.liveJoin.hoverHeightM)) < 1e-9,
					"3 m above the start pose"
				)
				check(live.speed == 0 and live.linVel.x == 0 and live.linVel.z == 0, "no velocity while held")
			end
			check(not LiveJoinHold.apply(hold, live, KartTuning.liveJoin.holdTicks), "released after 3 s")
			local releasedAt = { x = live.pos.x, z = live.pos.z }
			for _ = 1, 4 * TPS do
				for _, id in others do
					local input = ArenaSession.aiInput(m.sess, id, m.states[id], context)
					KartSolver.step(m.states[id], input, ContactWorld.query, DT)
				end
				KartSolver.step(live, drive, ContactWorld.query, DT)
				ArenaSession.step(m.sess, context)
				check(finitePose(live), "live kart state stays finite")
			end
			check(live.pos.y < startY + KartTuning.liveJoin.hoverHeightM - 0.5, "dropped from the hover")
			local moved = math.sqrt((live.pos.x - releasedAt.x) ^ 2 + (live.pos.z - releasedAt.z) ^ 2)
			check(moved > 0.5 or live.pos.y < startY, "the released kart responds to the simulation")
			for id in m.states do
				check(finitePose(m.states[id]), id .. " finite")
			end
		end,
	},
	{
		name = "free for all live join: the joiner starts on 0 and a hit scores for the hitter",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "FREE_FOR_ALL",
				difficulty = "hard",
				ids = { "ai_1", "ai_2" },
				humans = {},
				config = { timeLimit = 60, hitLimit = 0 },
			})
			check(ArenaSession.addLiveKart(sess, "300", nil, nil))
			check(ArenaSession.kartValues(sess)["300"] == 0, "score 0 (free_for_all.hpp:L82-L87)")
			local states = {
				ai_1 = newKart({ x = 0, y = 0.3, z = 0 }, 0),
				ai_2 = newKart({ x = 8, y = 0.3, z = 0 }, 0),
				["300"] = newKart({ x = 16, y = 0.3, z = 0 }, 0),
			}
			ArenaSession.kartHit(sess, "ai_1", "300", arenaCtx(states))
			check(ArenaSession.kartValues(sess)["300"] == 1, "the live joiner scored")
		end,
	},
	{
		name = "CTF live join: scoreboard tables exist for the joiner and the session steps with the new kart",
		fn = function()
			local arena = ArenaData.get("olivermath") :: ArenaData.SimArena
			local teams = { r = RED, b = BLUE }
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "CAPTURE_THE_FLAG",
				difficulty = "hard",
				ids = { "r", "b" },
				humans = {},
				teams = teams,
				slots = { r = 1, b = 0 },
				config = { captureLimit = 3 },
			})
			local team = TeamAssign.liveJoinTeam(sess.teams)
			check(team == RED, "1 / 1 goes to red")
			local slot = TeamAssign.nextSlot(sess.slots, sess.teams, team)
			check(ArenaSession.addLiveKart(sess, "400", team, slot))
			local ctf = sess.ctf :: any
			check(
				ctf.scores["400"] == 0 and ctf.captures["400"] == 0 and ctf.tags["400"] == 0 and ctf.returns["400"] == 0
			)
			check(ctf.teams["400"] == RED, "the CTF rules see the team (shared table)")
			local pos, yaw = ArenaSession.startPose(sess, "400")
			local states = {
				r = newKart(pos, yaw),
				b = newKart({ x = pos.x + 30, y = pos.y, z = pos.z }, 0),
				["400"] = newKart(pos, yaw),
			}
			for _ = 1, 60 do
				ArenaSession.step(sess, arenaCtx(states))
			end
			check(not ArenaSession.addLiveKart(sess, "401", nil, nil), "CTF needs a team and a slot")
		end,
	},
	{
		name = "modes that cannot be live-joined refuse registration (3 Strikes, no state change)",
		fn = function()
			local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
			local sess = ArenaSession.new({
				arena = arena,
				raceType = "THREE_STRIKES",
				difficulty = "hard",
				ids = { "a", "b" },
				humans = { "b" },
			})
			check(not ArenaSession.addLiveKart(sess, "c", nil, nil))
			check(#sess.ids == 2 and sess.index["c"] == nil)
		end,
	},
	{
		name = "ModeDirector.addRacer lists the joiner once with name and kart for the HUD",
		fn = function()
			local d = ModeDirector.new()
			ModeDirector.begin(d, { raceType = "SOCCER", racers = { "ai_1", "100" }, humans = { "100" } })
			d.dirty = false
			ModeDirector.addRacer(d, "200", "Guest", "tux")
			ModeDirector.addRacer(d, "200", "Guest", "tux")
			check(#d.humans == 2 and d.humans[2] == "200")
			check(d.names["200"] == "Guest" and d.kartIds["200"] == "tux" and d.dirty)
		end,
	},
	{
		name = "wire: the new kart reaches an existing racer and a spectator on the same tick, as a full record, in any distance tier",
		fn = function()
			local throttle = SnapshotThrottle.new()
			local karts = { remoteKart("100", 0), remoteKart("200", 900) }
			-- a racer whose nearest eye is 900 studs from the new kart (far tier)
			local out = SnapshotThrottle.select(
				throttle,
				{ remoteKart("100", 0) },
				{ { x = 0, y = 0, z = 0 } },
				true,
				1.0,
				1
			)
			check(#out == 1)
			local after = SnapshotThrottle.select(throttle, karts, { { x = 0, y = 0, z = 0 } }, true, 1.033, 1)
			local found: Kart? = nil
			for _, rk in after do
				if rk.id == "200" then
					found = rk
				end
			end
			check(found ~= nil and found.lean ~= true, "the first record of a new kart is full even at the far tier")

			local tick = 7777
			local netState = GreyboxProtocol.blankNetState(nil, nil)
			local playerBuf = GreyboxProtocol.packSnapshot(tick, 5, 1, netState, "", after, 123.5, nil)
			local player = GreyboxProtocol.unpackSnapshot(playerBuf, nil)
			check(player ~= nil and player.tick == tick and player.spectator == false)

			local specBuf = GreyboxProtocol.packSpectatorSnapshot(tick, 123.5, after, nil, nil, nil)
			local frags = NetCodec.fragment(specBuf, 1)
			local re = NetCodec.newReassembler()
			local joined: buffer? = nil
			for _, f in frags do
				joined = NetCodec.reassemble(re, f) or joined
			end
			check(joined ~= nil, "spectator packet survives fragmentation")
			local spec = GreyboxProtocol.unpackSnapshot(joined, nil)
			check(spec ~= nil and spec.spectator == true and spec.tick == tick, "same tick, spectator flag")
			local ids: { [string]: boolean } = {}
			for _, rk in (spec :: any).remoteKarts or {} do
				ids[rk.id] = true
			end
			check(ids["100"] and ids["200"], "spectator sees both karts")
			local playerIds: { [string]: boolean } = {}
			for _, rk in (player :: any).remoteKarts or {} do
				playerIds[rk.id] = true
			end
			check(playerIds["200"], "the racer sees the new kart")
		end,
	},
	{
		name = "wire budget: a spectator packet with 12 karts stays under the 850-byte single-packet limit after zero-packing",
		fn = function()
			local karts: { Kart } = {}
			for i = 1, 12 do
				table.insert(karts, remoteKart(tostring(1000 + i), i * 10))
			end
			local buf = GreyboxProtocol.packSpectatorSnapshot(1, 1.0, karts, nil, nil, nil)
			local frags = NetCodec.fragment(buf, 1)
			local total = 0
			for _, f in frags do
				total += buffer.len(f)
			end
			-- a player snapshot with the same remotes carries ~470 B of own state before zero-packing
			local playerBuf =
				GreyboxProtocol.packSnapshot(1, 1, 1, GreyboxProtocol.blankNetState(nil, nil), "", karts, 1.0, nil)
			check(buffer.len(buf) == buffer.len(playerBuf), "same layout, only the flag differs")
			check(total < 850, "spectator frame " .. total .. " B")
		end,
	},
}

return tests
