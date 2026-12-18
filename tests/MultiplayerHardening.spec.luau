--!strict
-- tests/MultiplayerHardening.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Regression tests for multiplayer server lifecycle cleanup, host migration & host controls,
-- live-join visibility & hover alignment, and non-host restart/kick guards.

local fs = require("@lune/fs")
local LobbyState = require("../src/shared/net/LobbyState")
local PauseMenuState = require("../src/shared/menu/PauseMenuState")
local ReservedLobbyFilter = require("../src/shared/net/ReservedLobbyFilter")

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local tests: { { name: string, fn: () -> () } } = {}

table.insert(tests, {
	name = "ReservedLobbyFilter drops empty (0-player) and stale entries promptly",
	fn = function()
		local now = 10000
		check(ReservedLobbyFilter.ENTRY_TTL_SEC <= 90, "TTL should be short so crashed servers vanish quickly")
		check(ReservedLobbyFilter.TTL_REFRESH_INTERVAL_SEC <= 30, "refresh interval <= 30s")
		check(not ReservedLobbyFilter.isAlive({ playerCount = 0, updatedAt = now }, now), "0 players must be filtered")
		check(not ReservedLobbyFilter.isAlive({ playerCount = -1, updatedAt = now }, now), "negative count filtered")
		check(not ReservedLobbyFilter.isAlive({
			playerCount = 3,
			updatedAt = now - ReservedLobbyFilter.STALE_ENTRY_SEC - 1,
		}, now), "stale entry older than STALE_ENTRY_SEC must be filtered")
		check(
			ReservedLobbyFilter.isAlive({
				playerCount = 2,
				updatedAt = now - 10,
			}, now),
			"fresh active entry must be listed"
		)
	end,
})

table.insert(tests, {
	name = "host migration prefers active non-benched player and clears preferredHostUserId",
	fn = function()
		local lobby = LobbyState.create({ serverName = "MigrationTest" })
		LobbyState.applyServerConfig(lobby, { serverName = "MigrationTest", maxPlayers = 8 }, 101)
		LobbyState.addPlayer(lobby, 101, "Creator", true)
		LobbyState.addPlayer(lobby, 202, "BenchedGuest", true)
		LobbyState.addPlayer(lobby, 303, "ActiveGuest", true)
		LobbyState.benchPlayer(lobby, 202)
		check(lobby.hostUserId == 101, "creator starts as host")

		local newHost = LobbyState.removePlayer(lobby, 101)
		check(newHost == 303 and lobby.hostUserId == 303, "must elect active player 303 over benched 202")
		check(lobby.preferredHostUserId == nil, "preferredHostUserId cleared when creator leaves")

		-- Creator rejoining must not steal host back from ActiveGuest
		LobbyState.addPlayer(lobby, 101, "Creator", true)
		check(lobby.hostUserId == 303, "rejoining creator must not hijack host")
	end,
})

table.insert(tests, {
	name = "host kickPlayer enforces host authority, blocks self-kick, and removes target",
	fn = function()
		local lobby = LobbyState.create()
		LobbyState.addPlayer(lobby, 101, "Host")
		LobbyState.addPlayer(lobby, 202, "Guest")

		local okGuest, reasonGuest = LobbyState.kickPlayer(lobby, 202, 101)
		check(not okGuest and reasonGuest == "NOT_HOST", "guest cannot kick host")

		local okSelf, reasonSelf = LobbyState.kickPlayer(lobby, 101, 101)
		check(not okSelf and reasonSelf == "CANNOT_KICK_SELF", "host cannot kick self")

		local okKick, reasonKick = LobbyState.kickPlayer(lobby, 101, 202)
		check(okKick and reasonKick == nil, "host can kick guest")
		check(#lobby.players == 1 and lobby.players[1].userId == 101, "guest removed from roster")
	end,
})

table.insert(tests, {
	name = "preAdmitted teleport arrival during locked voting is admitted as waitingInLobby",
	fn = function()
		local lobby = LobbyState.create({ password = "secret", maxPlayers = 8 })
		LobbyState.addPlayer(lobby, 101, "Host")
		local okVote = LobbyState.beginVoting(lobby, 101, 100, 20)
		check(okVote and lobby.settingsLocked, "voting locks settings")

		local late, admitted = LobbyState.addPlayer(lobby, 202, "LateVetted", true)
		check(admitted and late.admitted, "preAdmitted arrival must be admitted during voting")
		check(late.waitingInLobby == true, "late arrival waits in lobby for next round")
	end,
})

table.insert(tests, {
	name = "PauseMenuState distinguishes host End Match vs guest Back to lobby while keeping 2-arg compat",
	fn = function()
		local legacy = PauseMenuState.getButtons(true)
		check(legacy[2].label == "Exit Race" and legacy[3].label == "Back to lobby", "legacy 2-arg unchanged")

		local hostBtns = PauseMenuState.getButtons(true, false, true)
		check(hostBtns[2].label == "Leave Server", "host exit label")
		check(hostBtns[3].label == "End Match", "host newrace label")

		local guestBtns = PauseMenuState.getButtons(true, false, false)
		check(guestBtns[2].label == "Leave Server", "guest exit label")
		check(guestBtns[3].label == "Back to lobby", "guest newrace label")
	end,
})

table.insert(tests, {
	name = "server & client multiplayer wiring guards (cleanup, authority, live join, VR mirror fix)",
	fn = function()
		local serverSrc = fs.readFile("src/server/GreyboxKartServer.lua")
		for _, needle in
			{
				"game:BindToClose",
				"ReservedLobbyService.removeReservedLobby",
				"mp.isMultiplayerSession()",
				"mp.leaveLobbyPlayer(player, true)",
				"LiveJoinHold.apply(hold, entry.state, raceClock.raceTick)",
				"mp.lastLiveJoinSig",
				"KICK_PLAYER",
			}
		do
			check(string.find(serverSrc, needle, 1, true) ~= nil, "GreyboxKartServer missing " .. needle)
		end

		local specHudSrc = fs.readFile("src/client/spectate/SpectatorHud.lua")
		check(string.find(specHudSrc, "statusBack.Visible = false", 1, true) ~= nil, "SpectatorHud hides empty bar")

		local mirrorsSrc = fs.readFile("src/client/vr/VRMirrors.lua")
		check(
			string.find(mirrorsSrc, "local FLIP_WITH_NEGATIVE_SIZE = false", 1, true) ~= nil,
			"VRMirrors disables negative-width ViewportFrame flip"
		)
	end,
})

return tests
