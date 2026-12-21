--!strict
-- tests/ArtistDebug.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Artist Debug mode (docs/artist-debug.md): the settings gate for --check-debug / --track-debug, the multiplayer hard
-- block on flight and the free-fly camera (client AND server predicates, and the real input path between them), the
-- camera-watchdog pause, the check-line debug colours and crossing log, and the quick-launch flag rules.

local ArtistDebug = require("../src/shared/debug/ArtistDebug")
local CameraGuard = require("../src/shared/camera/CameraGuard")
local CheckDebug = require("../src/shared/debug/CheckDebug")
local CheckManager = require("../src/shared/race/CheckManager")
local DebugKeys = require("../src/shared/debug/DebugKeys")
local FreeFlyMath = require("../src/shared/debug/FreeFlyMath")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local NetCodec = require("../src/shared/net/NetCodec")
local ServerInputBuffer = require("../src/shared/net/ServerInputBuffer")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")

type TestCase = { name: string, fn: () -> () }

local function expect(value: any, message: string)
	if not value then
		error(message, 2)
	end
end

local function expectEqual(actual: any, expected: any, message: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", message, tostring(expected), tostring(actual)), 2)
	end
end

local function solo(): ArtistDebug.SessionContext
	return {
		playMode = "SINGLEPLAYER",
		inLobbySession = false,
		isReservedServer = false,
		localP2Active = false,
		humanPlayerCount = 1,
		spectator = false,
	}
end

local function settings(enabled: boolean, check: boolean, track: boolean): ArtistDebug.ArtistSettingsLike
	return { artistDebug = { enabled = enabled, checkDebug = check, trackDebug = track } }
end

-- Every way a session can be multiplayer.
local function multiplayerContexts(): { { name: string, ctx: ArtistDebug.SessionContext } }
	local out = {}
	local function variant(name: string, patch: (ArtistDebug.SessionContext) -> ())
		local ctx = solo()
		patch(ctx)
		table.insert(out, { name = name, ctx = ctx })
	end
	variant("online play mode", function(c)
		c.playMode = "ONLINE"
	end)
	variant("split-screen", function(c)
		c.playMode = "LOCAL_2P"
	end)
	variant("local second player", function(c)
		c.localP2Active = true
	end)
	variant("lobby session", function(c)
		c.inLobbySession = true
	end)
	variant("reserved (hosted) server", function(c)
		c.isReservedServer = true
	end)
	variant("another human in the server", function(c)
		c.humanPlayerCount = 2
	end)
	return out
end

-- A straight line of check lines along +z (see CheckRescueGroups.spec for the group-key scheme).
local function line(id: number, z: number, otherIds: { number }, sameGroup: { number }, kind: string?)
	return {
		id = id,
		kind = kind or "activate",
		otherIds = otherIds,
		sameGroup = sameGroup,
		p1 = { x = -8.0, y = 0.0, z = z },
		p2 = { x = 8.0, y = 0.0, z = z },
	}
end

local CHECKS = {
	line(0, 5.0, { 1 }, { 0 }, "lap"),
	line(1, 105.0, { 2 }, { 1 }),
	line(2, 205.0, { 0 }, { 2 }),
}

local tests: { TestCase } = {
	{
		name = "Artist Debug is off by default and its check / track flags are forced inactive while it is off",
		fn = function()
			local defaults = SettingsSchema.defaults()
			expectEqual(defaults.artistDebug.enabled, false, "Artist Debug default")
			expectEqual(defaults.artistDebug.checkDebug, false, "check debug default")
			expectEqual(defaults.artistDebug.trackDebug, false, "track debug default")
			-- Saved with both flags on but the mode off: the stored choice survives, the effective flags do not.
			local saved =
				SettingsSchema.sanitize({ artistDebug = { enabled = false, checkDebug = true, trackDebug = true } })
			expectEqual(saved.artistDebug.checkDebug, true, "stored choice is kept")
			local eff = SettingsSchema.artistDebugEffective(saved)
			expectEqual(eff.enabled, false, "mode off")
			expectEqual(eff.checkDebug, false, "checkDebug forced off")
			expectEqual(eff.trackDebug, false, "trackDebug forced off")
			local shared = ArtistDebug.effective(saved)
			expectEqual(shared.checkDebug or shared.trackDebug, false, "ArtistDebug.effective agrees")
		end,
	},
	{
		name = "turning Artist Debug on makes the stored check / track flags effective and sanitize rejects junk",
		fn = function()
			local on =
				SettingsSchema.sanitize({ artistDebug = { enabled = true, checkDebug = true, trackDebug = false } })
			local eff = SettingsSchema.artistDebugEffective(on)
			expectEqual(eff.enabled, true, "mode on")
			expectEqual(eff.checkDebug, true, "checkDebug in force")
			expectEqual(eff.trackDebug, false, "trackDebug stays off")
			local junk = SettingsSchema.sanitize({ artistDebug = { enabled = "yes", checkDebug = 1, trackDebug = {} } })
			expectEqual(junk.artistDebug.enabled, false, "non-boolean enabled ignored")
			expectEqual(
				SettingsSchema.artistDebugEffective(SettingsSchema.sanitize(nil)).enabled,
				false,
				"no saved data"
			)
			expectEqual(SettingsSchema.artistDebugEffective(nil).checkDebug, false, "nil settings")
		end,
	},
	{
		name = "flight and the free-fly camera are allowed in a solo session with Artist Debug on, and only then",
		fn = function()
			expect(ArtistDebug.clientMayFly(settings(true, false, false), solo()), "client solo + on")
			expect(ArtistDebug.serverMayFly(settings(true, false, false), solo()), "server solo + on")
			expect(not ArtistDebug.clientMayFly(settings(false, true, true), solo()), "client: mode off")
			expect(not ArtistDebug.serverMayFly(settings(false, true, true), solo()), "server: mode off")
			expect(not ArtistDebug.clientMayFly(nil, solo()), "client: no settings")
			expect(not ArtistDebug.serverMayFly(nil, solo()), "server: no settings")
			local spectating = solo()
			spectating.spectator = true
			expect(not ArtistDebug.clientMayFly(settings(true, false, false), spectating), "spectators cannot fly")
		end,
	},
	{
		name = "MULTIPLAYER BLOCK: client and server both refuse to fly in every multiplayer session even with Artist Debug on",
		fn = function()
			local on = settings(true, true, true)
			for _, case in multiplayerContexts() do
				expect(ArtistDebug.isMultiplayer(case.ctx), case.name .. " is multiplayer")
				expect(not ArtistDebug.clientMayFly(on, case.ctx), "client must refuse: " .. case.name)
				expect(not ArtistDebug.serverMayFly(on, case.ctx), "server must refuse: " .. case.name)
				expectEqual(ArtistDebug.acceptFlyAxis(1, on, case.ctx), 0, "server drops fly up: " .. case.name)
				expectEqual(ArtistDebug.acceptFlyAxis(-1, on, case.ctx), 0, "server drops fly down: " .. case.name)
				expect(
					not ArtistDebug.watchdogPaused(on, case.ctx, true),
					"the camera watchdog must not stand down: " .. case.name
				)
			end
			expectEqual(ArtistDebug.acceptFlyAxis(1, on, solo()), 1, "solo accepts up")
			expectEqual(ArtistDebug.acceptFlyAxis(-1, on, solo()), -1, "solo accepts down")
			expectEqual(ArtistDebug.acceptFlyAxis(7, on, solo()), 1, "any positive request is a unit step")
			expectEqual(ArtistDebug.acceptFlyAxis(0 / 0, on, solo()), 0, "NaN request is dropped")
			expectEqual(ArtistDebug.acceptFlyAxis(nil, on, solo()), 0, "no request")
		end,
	},
	{
		name = "MULTIPLAYER BLOCK: a flight request sent over the real input packet is dropped by the server's gate",
		fn = function()
			local input = NetCodec.quantizeInput({
				accel = 1,
				brake = false,
				steer = 0,
				drift = false,
				nitro = false,
				fire = false,
				lookBack = false,
			})
			local frames: { NetCodec.Frame } = {}
			for seq = 0, 3 do
				table.insert(frames, { seq = seq, input = input, flyAxis = 1 })
			end
			local decoded = NetCodec.decodeInputs(NetCodec.encodeInputs(1000, frames))
			expect(decoded ~= nil, "packet decodes")
			local buf = ServerInputBuffer.new()
			local packetBack = decoded :: NetCodec.InputPacket
			ServerInputBuffer.receive(buf, packetBack, 0, 0)
			local flying = 0
			for tick = 1, 12 do
				ServerInputBuffer.consume(buf, tick)
				flying = math.max(flying, buf.flyAxis)
			end
			expectEqual(flying, 1, "the buffer carries the request (nothing is lost before the gate)")
			-- The gate, with the server's own session view: solo + Artist Debug on flies, multiplayer never does.
			local on = settings(true, false, false)
			expectEqual(ArtistDebug.acceptFlyAxis(buf.flyAxis, on, solo()), 1, "solo flies")
			for _, case in multiplayerContexts() do
				expectEqual(ArtistDebug.acceptFlyAxis(buf.flyAxis, on, case.ctx), 0, "server rejects: " .. case.name)
			end
			expectEqual(ArtistDebug.acceptFlyAxis(buf.flyAxis, settings(false, false, false), solo()), 0, "mode off")
		end,
	},
	{
		name = "the flight request adds no bytes, restores the kart's own brake and nitro, and a normal frame is untouched",
		fn = function()
			local base = NetCodec.quantizeInput({
				accel = 0.5,
				brake = true,
				steer = 0.25,
				drift = false,
				nitro = true,
				fire = false,
				lookBack = false,
			})
			local plain = NetCodec.encodeInputs(0, { { seq = 0, input = base } })
			local flyingUp = NetCodec.encodeInputs(0, { { seq = 0, input = base, flyAxis = 1 } })
			expectEqual(buffer.len(flyingUp), buffer.len(plain), "same packet size")
			local upFrame = (NetCodec.decodeInputs(flyingUp) :: NetCodec.InputPacket).frames[1]
			expectEqual(upFrame.flyAxis, 1, "up")
			expectEqual(upFrame.input.brake, false, "kart brake is not the flight bit")
			expectEqual(upFrame.input.nitro, false, "kart nitro is not the flight bit")
			local downFrame = (NetCodec.decodeInputs(
				NetCodec.encodeInputs(0, { { seq = 0, input = base, flyAxis = -1 } })
			) :: NetCodec.InputPacket).frames[1]
			expectEqual(downFrame.flyAxis, -1, "down")
			local plainFrame = (NetCodec.decodeInputs(plain) :: NetCodec.InputPacket).frames[1]
			expectEqual(plainFrame.flyAxis, nil, "an ordinary frame carries no flight")
			expectEqual(plainFrame.input.brake, true, "ordinary brake survives")
			expectEqual(plainFrame.input.nitro, true, "ordinary nitro survives")
		end,
	},
	{
		name = "the camera watchdog stands down only while a solo Artist Debug free-fly camera is engaged",
		fn = function()
			local function info(free: boolean?): CameraGuard.FrameInfo
				return {
					phase = "RACING",
					spectator = false,
					vrActive = false,
					writtenThisFrame = false,
					artistFreeFly = free,
				}
			end
			expect(CameraGuard.needsRebind(info(nil)), "no free-fly: the watchdog rebinds as before")
			expect(CameraGuard.needsRebind(info(false)), "free-fly off: rebinds")
			expect(not CameraGuard.needsRebind(info(true)), "free-fly on: watchdog paused")
			local on = settings(true, false, false)
			expect(ArtistDebug.watchdogPaused(on, solo(), true), "solo + engaged pauses it")
			expect(not ArtistDebug.watchdogPaused(on, solo(), false), "not engaged does not")
			expect(not ArtistDebug.watchdogPaused(settings(false, false, false), solo(), true), "mode off does not")
			for _, case in multiplayerContexts() do
				expect(not ArtistDebug.watchdogPaused(on, case.ctx, true), "never in multiplayer: " .. case.name)
			end
		end,
	},
	{
		name = "check lines: active ones are red, inactive ones white, and the active set follows the kart's next group",
		fn = function()
			expectEqual(CheckDebug.COLOR_ACTIVE.r, 255, "active red r")
			expectEqual(CheckDebug.COLOR_ACTIVE.g, 0, "active red g")
			expectEqual(CheckDebug.COLOR_ACTIVE.b, 0, "active red b")
			expectEqual(
				CheckDebug.COLOR_INACTIVE.r + CheckDebug.COLOR_INACTIVE.g + CheckDebug.COLOR_INACTIVE.b,
				765,
				"white"
			)
			-- Start: the lap line (group 0) is armed.
			local atStart = CheckDebug.describe(CHECKS, { lap = -1, nextCheckpoint = 0, raceFinished = false })
			expectEqual(atStart[1].active, true, "lap line active at the start")
			expectEqual(atStart[1].color, CheckDebug.COLOR_ACTIVE, "lap line red")
			expectEqual(atStart[2].active, false, "gate 1 inactive")
			expectEqual(atStart[2].color, CheckDebug.COLOR_INACTIVE, "gate 1 white")
			-- After the lap line the kart is armed for group 1 only.
			local atGate1 = CheckDebug.describe(CHECKS, { lap = 0, nextCheckpoint = 1, raceFinished = false })
			expectEqual(atGate1[1].active, false, "lap line now inactive")
			expectEqual(atGate1[2].active, true, "gate 1 active")
			expectEqual(atGate1[2].color, CheckDebug.COLOR_ACTIVE, "gate 1 red")
			expectEqual(atGate1[3].color, CheckDebug.COLOR_INACTIVE, "gate 2 white")
			expectEqual(CheckDebug.colorFor(true), CheckDebug.COLOR_ACTIVE, "colorFor(true)")
			expectEqual(CheckDebug.colorFor(false), CheckDebug.COLOR_INACTIVE, "colorFor(false)")
		end,
	},
	{
		name = "check lines: crossing the armed line is logged with racer, line index / group and lap state",
		fn = function()
			local progress = { lap = 0, nextCheckpoint = 1, raceFinished = false, finishTick = -1 }
			local groupBefore = progress.nextCheckpoint
			local prev = { x = 0.0, y = 0.0, z = 100.0 }
			local curr = { x = 0.0, y = 0.0, z = 110.0 }
			local changed = CheckManager.stepKart(progress :: any, CHECKS :: any, prev, curr, 1000, 3)
			expect(changed, "the kart crossed gate 1")
			local crossed = CheckDebug.crossedLine(CHECKS :: any, groupBefore, prev, curr)
			expect(crossed ~= nil, "the crossed line is found")
			expectEqual((crossed :: any).id, 1, "gate 1")
			local text = CheckDebug.formatCrossing("Tux", crossed :: any, progress, 3, false)
			expect(string.find(text, "racer=Tux", 1, true) ~= nil, "racer in log: " .. text)
			expect(string.find(text, "checkline 1", 1, true) ~= nil, "line index in log: " .. text)
			expect(string.find(text, "group 1", 1, true) ~= nil, "line group in log: " .. text)
			expect(string.find(text, "armed group 2", 1, true) ~= nil, "armed group in log: " .. text)
			expect(string.find(text, "lap 0/3", 1, true) ~= nil, "lap state in log: " .. text)
			-- A lap-line crossing reports the counted lap.
			local lapProgress = { lap = 0, nextCheckpoint = 0, raceFinished = false, finishTick = -1 }
			local lapChanged, lapCounted = CheckManager.stepKart(
				lapProgress :: any,
				CHECKS :: any,
				{ x = 0.0, y = 0.0, z = 0.0 },
				{ x = 0.0, y = 0.0, z = 10.0 },
				2000,
				3
			)
			expect(lapChanged and lapCounted, "the lap line counted a lap")
			local lapText = CheckDebug.formatCrossing("Tux", CHECKS[1] :: any, lapProgress, 3, lapCounted)
			expect(string.find(lapText, "lap 1/3 (lap counted)", 1, true) ~= nil, "counted lap in log: " .. lapText)
			-- A line that is not armed is never reported.
			expectEqual(
				CheckDebug.crossedLine(
					CHECKS :: any,
					1,
					{ x = 0.0, y = 0.0, z = 200.0 },
					{ x = 0.0, y = 0.0, z = 210.0 }
				),
				nil,
				"gate 2 is inactive while group 1 is armed"
			)
		end,
	},
	{
		name = "quick launch: -R and --cutscene imply -N, flags are clamped, and multiplayer never launches",
		fn = function()
			local function reader(values: { [string]: any }): (string) -> any
				return function(name: string): any
					return values[name]
				end
			end
			expectEqual(ArtistDebug.readQuickLaunch(reader({})), nil, "no flags, no launch")
			expectEqual(ArtistDebug.readQuickLaunch(reader({ trackId = "sandtrack" })), nil, "a track alone is not -N")
			local raceNow =
				ArtistDebug.readQuickLaunch(reader({ raceNow = true, trackId = "sandtrack", kartCount = 99 }))
			expect(raceNow ~= nil and raceNow.noStartScreen and raceNow.raceNow, "-R implies -N")
			expectEqual((raceNow :: any).kartCount, ArtistDebug.MAX_KARTS, "kart count clamped")
			local cut = ArtistDebug.readQuickLaunch(reader({ cutscene = "introcutscene" }))
			expect(cut ~= nil and cut.noStartScreen, "--cutscene implies -N")
			expectEqual((cut :: any).kartCount, 0, "a cutscene has no karts")
			expectEqual((cut :: any).trackId, "introcutscene", "a cutscene names its track")
			local config = ArtistDebug.buildStartConfig(raceNow :: any)
			expectEqual(config.playMode, "SINGLEPLAYER", "solo config")
			expectEqual(config.aiCount, ArtistDebug.MAX_KARTS - 1, "-k counts the player")
			expectEqual(config.quickLaunch.raceNow, true, "race now travels in the payload")
			-- Allowed only solo, and only in Studio or with Artist Debug on.
			expect(ArtistDebug.quickLaunchAllowed(true, nil, solo()), "Studio solo")
			expect(ArtistDebug.quickLaunchAllowed(false, settings(true, false, false), solo()), "Artist Debug solo")
			expect(
				not ArtistDebug.quickLaunchAllowed(false, settings(false, false, false), solo()),
				"published, mode off"
			)
			for _, case in multiplayerContexts() do
				expect(
					not ArtistDebug.quickLaunchAllowed(true, settings(true, true, true), case.ctx),
					"never in " .. case.name
				)
				expectEqual(
					ArtistDebug.serverQuickLaunch({ raceNow = true }, true, settings(true, true, true), case.ctx),
					nil,
					"server ignores it in " .. case.name
				)
			end
			local accepted = ArtistDebug.serverQuickLaunch({ raceNow = true }, true, nil, solo())
			expect(accepted ~= nil and accepted.raceNow, "server accepts race now in a solo Studio session")
			local replay = ArtistDebug.serverQuickLaunch({ raceNow = true, cutscene = "sandtrack" }, true, nil, solo())
			expect(replay ~= nil and not replay.raceNow, "a cutscene preview keeps the track intro")
			expectEqual(ArtistDebug.serverQuickLaunch("junk", true, nil, solo()), nil, "non-table payload")
		end,
	},
	{
		name = "free-fly: W A S D / Q / E / I / K map to camera motion, and the kart keys are free for the kart otherwise",
		fn = function()
			local axes = FreeFlyMath.axesFromKeys({ W = true, D = true, E = true, I = true })
			expectEqual(axes.move.z, 1, "W forward")
			expectEqual(axes.move.x, 1, "D right")
			expectEqual(axes.turn, 1, "E turns right")
			expectEqual(axes.move.y, 1, "I rises")
			local back = FreeFlyMath.axesFromKeys({ S = true, A = true, Q = true, K = true })
			expectEqual(back.move.z, -1, "S back")
			expectEqual(back.move.x, -1, "A left")
			expectEqual(back.turn, -1, "Q turns left")
			expectEqual(back.move.y, -1, "K sinks")
			expectEqual(FreeFlyMath.kartFlyAxis({ I = true }, false), 1, "I flies the kart up")
			expectEqual(FreeFlyMath.kartFlyAxis({ K = true }, false), -1, "K flies the kart down")
			expectEqual(FreeFlyMath.kartFlyAxis({ I = true, K = true }, false), 0, "both cancel")
			expectEqual(FreeFlyMath.kartFlyAxis({ I = true }, true), 0, "the free-fly camera owns I / K")
			local forward = FreeFlyMath.newCamera({ x = 0, y = 10, z = 0 }, 0, 0)
			for _ = 1, 120 do
				FreeFlyMath.stepCamera(forward, FreeFlyMath.axesFromKeys({ W = true, I = true }), 1 / 60, false, nil)
			end
			expect(forward.pos.z < -10, "W moves along -Z (forward) at yaw 0")
			expect(math.abs(forward.pos.x) < 1e-6, "W alone does not drift sideways")
			expect(forward.pos.y > 10, "I climbs")
			expect(math.abs(forward.vel.z) <= FreeFlyMath.CAMERA_SPEED_MPS + 1e-6, "speed is capped at STK's 15 m/s")
			local turning = FreeFlyMath.newCamera({ x = 0, y = 10, z = 0 }, 0, 0)
			local before = turning.yaw
			for step = 1, 30 do
				FreeFlyMath.stepCamera(turning, FreeFlyMath.axesFromKeys({ E = true }), 1 / 60, false, nil)
				if step == 1 then
					expect(turning.turnVel < FreeFlyMath.TURN_RATE_RAD, "turning eases in rather than snapping")
				end
			end
			expect(turning.yaw > before, "E turned right smoothly")
			expect(
				turning.turnVel > 0 and turning.turnVel <= FreeFlyMath.TURN_RATE_RAD + 1e-9,
				"turn rate stays under the cap"
			)
		end,
	},
	{
		name = "kart flight steps vertical position at STK's terminal flight speed and leaves a zero request alone",
		fn = function()
			local state = { pos = { x = 0, y = 5, z = 0 }, linVel = { x = 1, y = -3, z = 2 } }
			FreeFlyMath.applyKartFlight(state, 0, 1 / 120)
			expectEqual(state.pos.y, 5, "no request, no change")
			expectEqual(state.linVel.y, -3, "no request keeps gravity's velocity")
			FreeFlyMath.applyKartFlight(state, 1, 1 / 120)
			expectEqual(state.linVel.y, FreeFlyMath.KART_FLY_SPEED_MPS, "up velocity")
			expect(math.abs(state.pos.y - (5 + FreeFlyMath.KART_FLY_SPEED_MPS / 120)) < 1e-9, "up step")
			FreeFlyMath.applyKartFlight(state, -1, 1 / 120)
			expectEqual(state.linVel.y, -FreeFlyMath.KART_FLY_SPEED_MPS, "down velocity")
			expectEqual(state.linVel.x, 1, "horizontal velocity untouched")
			-- 0.99 * 8 / 120 / (1 - 0.99): kart.cpp:L2963 damping with moveable.cpp:L132 gravity
			expect(math.abs(FreeFlyMath.KART_FLY_SPEED_MPS - 6.6) < 1e-9, "terminal speed matches the STK derivation")
		end,
	},
	{
		name = "I (up) / K (down) are read from every input route, even when gameProcessedEvent is true",
		fn = function()
			local names = {}
			for _, n in FreeFlyMath.KEYS do
				table.insert(names, n)
			end
			local tracker = DebugKeys.new()
			-- Roblox's camera claims I (zoom): the event arrives processed and a poll may miss it.
			DebugKeys.record(tracker, "event", "I", true, true)
			local keys = DebugKeys.held(tracker, names, {}, false, true)
			expectEqual(keys.I, true, "processed I event still counts")
			expectEqual(FreeFlyMath.kartFlyAxis(keys, false), 1, "I flies the kart up")
			expectEqual(FreeFlyMath.axesFromKeys(keys).move.y, 1, "I rises in the free-fly camera")
			DebugKeys.record(tracker, "event", "I", false, true)
			expectEqual(DebugKeys.held(tracker, names, {}, false, true).I, nil, "key-up releases it")

			DebugKeys.record(tracker, "action", "K", true)
			local down = DebugKeys.held(tracker, names, {}, false, true)
			expectEqual(FreeFlyMath.kartFlyAxis(down, false), -1, "K flies the kart down through the action route")
			DebugKeys.record(tracker, "action", "K", false)

			-- polling alone (the old route) still works, and the routes union
			local polled = DebugKeys.held(tracker, names, { I = true }, false, true)
			expectEqual(FreeFlyMath.kartFlyAxis(polled, false), 1, "polled I")
			DebugKeys.record(tracker, "event", "K", true, true)
			local both = DebugKeys.held(tracker, names, { I = true }, false, true)
			expectEqual(FreeFlyMath.kartFlyAxis(both, false), 0, "I + K cancel")
		end,
	},
	{
		name = "I / K are ignored while a TextBox has focus and are hard-blocked in multiplayer, spectating and when off",
		fn = function()
			local names = {}
			for _, n in FreeFlyMath.KEYS do
				table.insert(names, n)
			end
			local tracker = DebugKeys.new()
			DebugKeys.record(tracker, "event", "I", true, true)
			DebugKeys.record(tracker, "action", "K", true)
			local typing = DebugKeys.held(tracker, names, { I = true }, true, true)
			expectEqual(next(typing), nil, "a focused TextBox swallows the keys")
			expectEqual(FreeFlyMath.kartFlyAxis(typing, false), 0, "no flight while typing")
			-- the tracker was cleared: a missed key-up cannot leave I stuck after the TextBox closes
			expectEqual(next(DebugKeys.held(tracker, names, {}, false, true)), nil, "no stuck key after typing")

			local on = settings(true, false, false)
			for _, v in multiplayerContexts() do
				DebugKeys.record(tracker, "event", "I", true, true)
				local mayFly = ArtistDebug.clientMayFly(on, v.ctx)
				expectEqual(mayFly, false, v.name .. ": client may not fly")
				local keys = DebugKeys.held(tracker, names, { I = true, K = true }, false, mayFly)
				expectEqual(next(keys), nil, v.name .. ": keys blocked")
				-- and the server still drops the request that would have been sent
				expectEqual(ArtistDebug.acceptFlyAxis(1, on, v.ctx), 0, v.name .. ": server drops up")
				expectEqual(ArtistDebug.acceptFlyAxis(-1, on, v.ctx), 0, v.name .. ": server drops down")
			end
			local spectator = solo()
			spectator.spectator = true
			expectEqual(
				next(DebugKeys.held(tracker, names, { I = true }, false, ArtistDebug.clientMayFly(on, spectator))),
				nil,
				"spectator"
			)
			expectEqual(
				next(
					DebugKeys.held(
						tracker,
						names,
						{ I = true },
						false,
						ArtistDebug.clientMayFly(settings(false, false, false), solo())
					)
				),
				nil,
				"mode off"
			)
			expectEqual(ArtistDebug.acceptFlyAxis(1, on, solo()), 1, "solo + on: server accepts up")
			expectEqual(ArtistDebug.acceptFlyAxis(-1, on, solo()), -1, "solo + on: server accepts down")
		end,
	},
	{
		name = "a grounded kart really rises on I and sinks on K (real solver, flight applied after each step), free-cam I is world +Y",
		fn = function()
			local DT = 1 / 120
			local floor: KartSolver.WorldQuery = {
				raycast = function(origin: KartSolver.Vec3, dir: KartSolver.Vec3, length: number): KartSolver.RayHit?
					if dir.y < -0.5 and origin.y >= 0 and origin.y + dir.y * length <= 0 then
						local t = -origin.y / dir.y
						return {
							distance = t,
							point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
							normal = { x = 0, y = 1, z = 0 },
							materialName = "road.jpg",
						}
					end
					return nil
				end,
			}
			local input: KartSolver.KartInput = {
				accel = 0,
				brake = false,
				steer = 0,
				drift = false,
				nitro = false,
				fire = false,
				lookBack = false,
			}
			local function run(keys: { [string]: boolean }): number
				local kart =
					KartSolver.createState(KartTuning.buildProfile("medium", "best"), { x = 0, y = 0.4, z = 0 }, 0)
				for _ = 1, 120 do
					KartSolver.step(kart, input, floor, DT) -- settle on the ground
				end
				local startY = kart.pos.y
				local axis = FreeFlyMath.kartFlyAxis(keys, false)
				for _ = 1, 240 do
					KartSolver.step(kart, input, floor, DT)
					FreeFlyMath.applyKartFlight(kart, axis, DT)
				end
				return kart.pos.y - startY
			end
			expect(run({ I = true }) > 10, "holding I lifts a grounded kart (>10 m in 2 s)")
			expect(run({ K = true }) <= 0.01, "K on the ground cannot sink below the road")
			expect(math.abs(run({})) < 0.2, "no key leaves the kart on the ground")

			-- free-fly: I is world +Y, K is world -Y, whatever the view pitch
			local cam = FreeFlyMath.newCamera({ x = 0, y = 10, z = 0 }, 0, math.rad(-60))
			local up = FreeFlyMath.axesFromKeys({ I = true })
			for _ = 1, 60 do
				FreeFlyMath.stepCamera(cam, up, 1 / 60, false, nil)
			end
			expect(cam.pos.y > 20, "I raises the free-fly camera")
			expect(math.abs(cam.pos.x) < 1e-6 and math.abs(cam.pos.z) < 1e-6, "I moves straight up")
			local down = FreeFlyMath.axesFromKeys({ K = true })
			local before = cam.pos.y
			for _ = 1, 60 do
				FreeFlyMath.stepCamera(cam, down, 1 / 60, false, nil)
			end
			expect(cam.pos.y < before, "K lowers it")
		end,
	},
}

return tests
