--!strict
-- tests/PlaytestWave4.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Online AFK check and the lobby return, the field-of-view setting, the upright pickup marker with its respawn burst,
-- and bea_1's reverse animation (the exporter half: tools/stk2rbx/test_kart_skin.py).

local AfkPolicy = require("../src/shared/net/AfkPolicy")
local ArenaData = require("../src/shared/track/ArenaData")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartAnimMath = require("../src/shared/kart/KartAnimMath")
local KartSkeletonMath = require("../src/shared/kart/KartSkeletonMath")
local KartTuning = require("../src/shared/KartTuning")
local LobbyState = require("../src/shared/net/LobbyState")
local ModeDirector = require("../src/shared/race/modes/ModeDirector")
local PickupHologramMath = require("../src/shared/items/PickupHologramMath")
local RaceState = require("../src/shared/sim/RaceState")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local TeamAssign = require("../src/shared/race/modes/TeamAssign")

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local DT = 1 / 120

local function idle(): AfkPolicy.Input
	return { accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
end

-- Steps `seconds` of one input and returns the events seen.
local function run(tracker: AfkPolicy.Tracker, seconds: number, gameplay: boolean, active: boolean): { string }
	local events: { string } = {}
	for _ = 1, math.floor(seconds / DT + 0.5) do
		local ev = AfkPolicy.step(tracker, "p", gameplay, active, DT)
		if ev ~= nil then
			table.insert(events, ev)
		end
	end
	return events
end

local tests = {}

table.insert(tests, {
	name = "AFK: warning at 20 s of racing, removal at 30 s, once; any input clears the warning",
	fn = function()
		local tracker = AfkPolicy.newTracker()
		check(#run(tracker, 19.9, true, false) == 0, "nothing before 20 s")
		check(table.concat(run(tracker, 0.2, true, false), ",") == "WARN", "warned at 20 s")
		check(table.concat(run(tracker, DT, true, true), ",") == "CLEAR", "driving clears it")
		check(table.concat(run(tracker, 29.9, true, false), ",") == "WARN", "the clock restarted")
		check(table.concat(run(tracker, 10, true, false), ",") == "KICK", "removed at 30 s, reported once")
		AfkPolicy.reset(tracker)
		check(#run(tracker, 10, true, false) == 0, "a new match starts fresh")
	end,
})

table.insert(tests, {
	name = "AFK: the clock is frozen during loading and the 3-2-1-GO countdown",
	fn = function()
		local tracker = AfkPolicy.newTracker()
		for _, phase in { "SETUP_PHASE", "TRACK_INTRO_PHASE", "READY_PHASE", "SET_PHASE" } do
			check(not RaceState.isActiveRacePhase(phase :: any), phase .. " is not gameplay")
		end
		check(RaceState.isActiveRacePhase("GO_PHASE" :: any), "GO is gameplay")
		check(#run(tracker, 120, false, false) == 0, "no warning however long the countdown is")
		check(#run(tracker, 19, true, false) == 0, "idle time starts with the race")
	end,
})

table.insert(tests, {
	name = "AFK: every driving control counts as input, a resting stick does not",
	fn = function()
		check(not AfkPolicy.isActive(idle(), false), "neutral")
		check(AfkPolicy.isActive(idle(), true), "rescue")
		for _, field in { "brake", "drift", "nitro", "fire", "lookBack" } do
			local input = idle() :: any
			input[field] = true
			check(AfkPolicy.isActive(input, false), field)
		end
		local input = idle()
		input.steer = 0.1
		check(not AfkPolicy.isActive(input, false), "stick drift")
		input.steer = -0.5
		check(AfkPolicy.isActive(input, false), "steer")
		input.steer, input.accel = 0, 1
		check(AfkPolicy.isActive(input, false), "throttle")
		check(AfkPolicy.warningText(10) == "AFK warning: returning to lobby in 10s...", "banner text")
	end,
})

table.insert(tests, {
	name = "AFK lobby return: only the idle player is benched, and the next vote includes them again",
	fn = function()
		local lobby = LobbyState.create({ raceType = "NORMAL_RACE" })
		LobbyState.addPlayer(lobby, 1, "Host")
		LobbyState.addPlayer(lobby, 2, "Idle", true)
		check(LobbyState.benchPlayer(lobby, 2), "benched")
		check(lobby.players[2].waitingInLobby == true and lobby.players[1].waitingInLobby ~= true, "only them")
		check(#lobby.players == 2, "still on the server")
		LobbyState.returnToLobby(lobby)
		check(lobby.players[2].waitingInLobby == false, "back for the next round")
		check(not LobbyState.benchPlayer(lobby, 99), "unknown player")
	end,
})

table.insert(tests, {
	name = "AFK removal: a free-for-all drops the kart from the roster and lets it live join back",
	fn = function()
		local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
		local session = ArenaSession.new({
			arena = arena,
			raceType = "FREE_FOR_ALL",
			difficulty = "best",
			ids = { "ai_1", "1", "2" },
			humans = { "1", "2" },
			config = {} :: any,
		})
		local index = session.index["2"]
		ArenaSession.removeKart(session, "2")
		check(table.find(session.ids, "2") == nil and table.find((session.ffa :: any).ids, "2") == nil, "gone")
		check(session.humans["2"] == nil and not session.over, "the others play on")
		check(ArenaSession.addLiveKart(session, "3"), "a newcomer joins")
		check(session.index["3"] ~= index, "world ids are never reused")
		check(ArenaSession.addLiveKart(session, "2"), "the removed player joins back")
		check(table.find(session.ids, "2") ~= nil and session.index["2"] == index, "with the same world id")
	end,
})

table.insert(tests, {
	name = "AFK removal: team match keeps running, three strikes ends when one kart is left",
	fn = function()
		local arena = ArenaData.get("icy_soccer_field") :: ArenaData.SimArena
		local entries = TeamAssign.build({ "ai_1" }, 1, { { id = "1" }, { id = "2" } })
		local teams: { [string]: number }, slots: { [string]: number } = {}, {}
		for _, e in entries do
			teams[e.id], slots[e.id] = e.team, e.slot
		end
		local soccer = ArenaSession.new({
			arena = arena,
			raceType = "SOCCER",
			difficulty = "best",
			ids = { "ai_1", "1", "2" },
			humans = { "1", "2" },
			teams = teams,
			slots = slots,
			config = {} :: any,
		})
		check(#ArenaSession.removeKart(soccer, "2") == 0 and not soccer.over, "soccer goes on")

		local strikes = ArenaSession.new({
			arena = arena,
			raceType = "THREE_STRIKES",
			difficulty = "best",
			ids = { "1", "2" },
			humans = { "1", "2" },
			config = {} :: any,
		})
		local kinds: { string } = {}
		for _, e in ArenaSession.removeKart(strikes, "2") do
			table.insert(kinds, e.kind)
		end
		check(table.find(kinds, "finishAll") ~= nil and strikes.over, "last kart wins: " .. table.concat(kinds, ","))
	end,
})

table.insert(tests, {
	name = "AFK removal: follow the leader forgets the player without ranking them as eliminated",
	fn = function()
		local d = ModeDirector.new()
		ModeDirector.begin(
			d,
			{
				raceType = "FOLLOW_THE_LEADER",
				racers = { "ai_1", "ai_2", "1", "2" },
				humans = { "1", "2" },
			} :: any
		)
		local ftl = assert(d.ftl, "ftl")
		ModeDirector.removeRacer(d, "2")
		check(ftl.alive["2"] == false and ftl.aliveCount == 3 and #ftl.eliminated == 0, "out, not eliminated")
		check(#d.humans == 1 and d.humans[1] == "1", "not a racer any more")
	end,
})

table.insert(tests, {
	name = "FOV: default 70, 60..110 in steps of 5, saved with the settings",
	fn = function()
		check(SettingsSchema.defaults().ui.fov == 70, "default")
		check(SettingsSchema.sanitize({}).ui.fov == 70, "old saves get the default")
		for _, case in { { 85, 85 }, { 87, 85 }, { 88, 90 }, { 10, 60 }, { 500, 110 } } do
			check(SettingsSchema.sanitize({ ui = { fov = case[1] } }).ui.fov == case[2], "clamp " .. case[1])
		end
		check(SettingsSchema.sanitize({ ui = { fov = "wide" } }).ui.fov == 70, "junk")
		local saved = SettingsSchema.defaults()
		saved.ui.fov = 100
		check(SettingsSchema.sanitize(table.clone(saved :: any)).ui.fov == 100, "round trip")
	end,
})

table.insert(tests, {
	name = "FOV: the camera uses the chosen base; Drone stays 20 wider; frame offsets add on top",
	fn = function()
		check(SettingsSchema.getCameraFov("Standard", 70) == 70, "standard")
		check(SettingsSchema.getCameraFov("Standard", 110) == 110, "max")
		check(SettingsSchema.getCameraFov("Drone", 70) == 90, "drone")
		check(SettingsSchema.getCameraFov("Standard", 70, 8) == 78, "additive offset")
		check(SettingsSchema.getCameraFov("Drone", 110) == 120, "Roblox limit")
		check(
			KartTuning.camera.presets.Drone.fovDeg - KartTuning.camera.presets.Standard.fovDeg == 20,
			"STK preset difference"
		)
	end,
})

table.insert(tests, {
	name = "pickup marker: stands upright on the road and turns about its normal towards the camera",
	fn = function()
		local ups = { { 0, 1, 0 }, { 0.5, math.sqrt(0.75), 0 }, { 0, 0, 1 } }
		for _, up in ups do
			for _, cam in { { 10, 30, -4 }, { 0, 50, 0 }, { -7, 1, 9 } } do
				local x, y, z = PickupHologramMath.facing(cam[1], cam[2], cam[3], 0, 0, 0, up[1], up[2], up[3])
				check(math.abs(x * x + y * y + z * z - 1) < 1e-6, "unit")
				check(math.abs(x * up[1] + y * up[2] + z * up[3]) < 1e-6, "perpendicular to the road normal")
				local along = cam[1] * up[1] + cam[2] * up[2] + cam[3] * up[3]
				local toward = x * (cam[1] - along * up[1])
					+ y * (cam[2] - along * up[2])
					+ z * (cam[3] - along * up[3])
				check(toward >= -1e-6, "faces the camera's side")
			end
		end
		local x, y, z = PickupHologramMath.facing(0, 2, -5, 0, 0, 0, 0, 1, 0)
		check(x == 0 and y == 0 and z == -1, "level road: straight at the camera, no tilt")
	end,
})

table.insert(tests, {
	name = "respawn burst: fires once as the timer runs out, expands, shrinks, fades, gone within 0.45 s",
	fn = function()
		local world = ItemWorld.createEmpty("NORMAL_RACE")
		local item = assert(ItemWorld.addTrackItem(world, 1, "item", { x = 0, y = 0, z = 0 }))
		ItemWorld.checkHits(world, { x = 0, y = 0, z = 0 }, 1)
		local fired = 0
		local previous = item.ticksTillReturn
		for _ = 1, ItemWorld.returnTicks(item.itemType, world.isBattle) + 10 do
			ItemWorld.tick(world)
			if PickupHologramMath.finishedRespawn(previous, item.ticksTillReturn) then
				fired += 1
			end
			previous = item.ticksTillReturn
		end
		check(fired == 1, "one burst, got " .. fired)
		check(not PickupHologramMath.finishedRespawn(1200, 0), "a rollback or a new race is not a respawn")
		check(PickupHologramMath.BURST_SEC >= 0.35 and PickupHologramMath.BURST_SEC <= 0.45, "duration")
		local first = assert(PickupHologramMath.burst(0))
		local late = assert(PickupHologramMath.burst(PickupHologramMath.BURST_SEC * 0.9))
		check(late.radiusM > first.radiusM, "outwards")
		check(late.dotDiameterM < first.dotDiameterM and late.transparency > first.transparency, "shrinks, fades")
		check(PickupHologramMath.burst(PickupHologramMath.BURST_SEC) == nil, "over")
		local directions = PickupHologramMath.burstDirections()
		check(#directions == PickupHologramMath.BURST_DOTS, "dot count")
		local sumX, sumZ = 0, 0
		for _, d in directions do
			check(math.abs(d[1] ^ 2 + d[2] ^ 2 + d[3] ^ 2 - 1) < 1e-6 and d[2] > 0, "unit, never into the road")
			sumX, sumZ = sumX + d[1], sumZ + d[3]
		end
		check(math.abs(sumX) < 0.1 and math.abs(sumZ) < 0.1, "radial")
	end,
})

table.insert(tests, {
	name = "bea_1 reverse: backing samples the backpedal strip and its joints stay on the kart",
	fn = function()
		-- bea_1's kart.xml markers; the exporter retargets the reverse driver copy onto the drawn one, so the rows at
		-- 76..80 are ordinary poses (they used to carry the -300 stud hide of the collapsed drive copy).
		local frames = {
			left = 3,
			straight = 9,
			right = 15,
			["backpedal-left"] = 76,
			backpedal = 78,
			["backpedal-right"] = 80,
		}
		check(KartSkeletonMath.frameFor("drive", 0, 0, frames, 25, true) == 78, "straight back")
		check(KartSkeletonMath.frameFor("drive", 1, 0, frames, 25, true) == 80, "back right")
		check(KartSkeletonMath.frameFor("drive", -1, 0, frames, 25, true) == 76, "back left")
		check(KartSkeletonMath.frameFor("drive", 0, 0, frames, 25, false) == 9, "forwards")
		local data: KartSkeletonMath.Data = {
			fps = 25,
			frames = frames,
			joints = { { "Main", 0, 0, 0, 0, 1, 0, 0, 0 } },
			parts = { Driver = { 1 } },
			tracks = { [1] = { 9, 0, 0, 0, 1, 0, 0, 0, 76, 0, 0, 0, 1, -0.4, 0, 0, 80, 0, 0, 0, 1, -0.4, 0, 0 } },
			driver = nil,
		}
		local pose = KartSkeletonMath.newPose(data)
		local state = KartAnimMath.newState(nil)
		KartSkeletonMath.update(pose, data, state, true)
		check(math.abs(pose.out[5] + 0.4) < 1e-6 and math.abs(pose.out[6]) < 1, "posed, not hidden under the road")
	end,
})

return tests
