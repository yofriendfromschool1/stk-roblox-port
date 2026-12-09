--!strict
-- tests/SpectatorRoster.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Server-side spectator bookkeeping: join, target, leave, and the round end handing everybody back to the
-- lobby / voting flow (server_lobby.cpp:L1453-L1458, L1487).

local LobbyState = require("../src/shared/net/LobbyState")
local SnapshotThrottle = require("../src/shared/net/SnapshotThrottle")
local SpectatorRoster = require("../src/shared/net/SpectatorRoster")

type TestCase = { name: string, fn: () -> () }

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function newLobby(settings: { [string]: any }?): LobbyState.Lobby
	local init: { [string]: any } = {
		serverName = "Test",
		trackId = "icy_soccer_field",
		laps = 3,
		difficulty = "intermediate",
		raceType = "SOCCER",
		maxPlayers = 8,
		aiCount = 2,
	}
	for k, v in settings or {} do
		init[k] = v
	end
	return LobbyState.create(init)
end

local tests: { TestCase } = {
	{
		name = "add / target / remove keep the count and list in join order",
		fn = function()
			local r = SpectatorRoster.new()
			SpectatorRoster.add(r, 22, 5.0)
			SpectatorRoster.add(r, 11, 3.0)
			SpectatorRoster.add(r, 22, 9.0) -- already there: no duplicate, join time kept
			check(r.count == 2)
			local list = SpectatorRoster.list(r)
			check(list[1].userId == 11 and list[2].userId == 22)
			check(SpectatorRoster.setTarget(r, 22, "7"), "target set")
			check(not SpectatorRoster.setTarget(r, 99, "7"), "unknown spectator")
			check(SpectatorRoster.remove(r, 11) and not SpectatorRoster.remove(r, 11))
			check(r.count == 1 and not SpectatorRoster.has(r, 11) and SpectatorRoster.has(r, 22))
		end,
	},
	{
		name = "round end: endRound empties the roster and every spectator votes in the next round",
		fn = function()
			local lobby = newLobby()
			LobbyState.addPlayer(lobby, 1, "host", true)
			LobbyState.addPlayer(lobby, 2, "racer", true)
			local roster = SpectatorRoster.new()
			-- a match is running: settings are locked, so a late arrival is only admitted through admitSpectator
			lobby.settingsLocked = true
			lobby.phase = "RACING"
			LobbyState.addPlayer(lobby, 3, "late", true)
			check(LobbyState.admitSpectator(lobby, 3, true), "a late arrival on a server with room is admitted")
			LobbyState.setSpectating(lobby, 3, true)
			SpectatorRoster.add(roster, 3, 10.0)
			local snap = LobbyState.getPublicSnapshot(lobby, 0)
			local flagged = false
			for _, p in snap.players do
				flagged = flagged or (p.userId == 3 and p.spectating == true)
			end
			check(flagged, "the snapshot tells clients who is spectating")

			-- the round ends
			local handedBack = SpectatorRoster.endRound(roster)
			LobbyState.returnToLobby(lobby)
			check(#handedBack == 1 and handedBack[1].userId == 3 and roster.count == 0)
			for _, p in lobby.players do
				check(p.spectating ~= true and p.waitingInLobby ~= true, p.name .. " is a normal lobby member again")
			end
			check(not lobby.settingsLocked and lobby.phase == "LOBBY")
			check(LobbyState.setPlayerReady(lobby, 2, true) and LobbyState.setPlayerReady(lobby, 3, true))
			local ok = LobbyState.beginVoting(lobby, 1, 100)
			check(ok, "voting can start with the former spectator in the room")
			check(LobbyState.submitVote(lobby, 3, { trackId = "icy_soccer_field", laps = 3, reverse = false }))
		end,
	},
	{
		name = "a password server never admits a late arrival as a spectator unless the registry vetted them",
		fn = function()
			local lobby = newLobby()
			lobby.settings.hasPassword = true
			LobbyState.addPlayer(lobby, 1, "host", true)
			lobby.settingsLocked = true
			lobby.phase = "RACING"
			LobbyState.addPlayer(lobby, 5, "stranger", false)
			check(not LobbyState.admitSpectator(lobby, 5, false), "no password, no view of the match")
			check(LobbyState.admitSpectator(lobby, 5, true), "a teleport arrival with a valid join token is admitted")
		end,
	},
	{
		name = "a full server does not admit another spectator",
		fn = function()
			local lobby = newLobby({ maxPlayers = 2 })
			LobbyState.addPlayer(lobby, 1, "a", true)
			LobbyState.addPlayer(lobby, 2, "b", true)
			lobby.settingsLocked = true
			LobbyState.addPlayer(lobby, 3, "c", true)
			check(not LobbyState.admitSpectator(lobby, 3, true))
		end,
	},
	{
		name = "spectator distance tiers: the eye on the watched kart puts nearby karts at full rate, far ones thinned",
		fn = function()
			local throttle = SnapshotThrottle.new()
			local function kart(id: string, x: number): any
				return {
					id = id,
					kartId = "tux",
					pos = { x, 0.3, 0 },
					rot = { 1, 0, 0, 0 },
					linVel = { 0, 0, 0 },
					speed = 10,
					steer = 0,
					attachmentType = 0,
					plungerFaceTicks = 0,
					isSquashed = false,
					rank = 1,
					lap = 1,
					nextCheckpoint = 1,
					trackNodeIdx = 1,
					lapStartTick = 0,
					heldPowerup = 0,
					heldPowerupCount = 0,
					heldAccel = 1,
				}
			end
			local karts = { kart("target", 500), kart("near", 510), kart("far", 1400) }
			local eyes = { { x = 500, y = 0.3, z = 0 } } -- the watched kart
			SnapshotThrottle.select(throttle, karts, eyes, true, 1.0, 1) -- first records
			local sentNear, sentFar = 0, 0
			for i = 1, 8 do
				for _, rk in SnapshotThrottle.select(throttle, karts, eyes, true, 1.0 + i * 0.033, 1) do
					if rk.id == "near" then
						sentNear += 1
					elseif rk.id == "far" then
						sentFar += 1
					end
				end
			end
			check(sentNear == 8, "the kart beside the target is in every periodic snapshot (" .. sentNear .. ")")
			check(sentFar < sentNear, "a kart 900 studs from the target is thinned (" .. sentFar .. ")")
			-- with no eye at all every kart would fall to the far tier, which is why spectators get one
			local blind = SnapshotThrottle.new()
			SnapshotThrottle.select(blind, karts, {}, true, 1.0, 1)
			local blindNear = 0
			for i = 1, 8 do
				for _, rk in SnapshotThrottle.select(blind, karts, {}, true, 1.0 + i * 0.033, 1) do
					if rk.id == "near" then
						blindNear += 1
					end
				end
			end
			check(blindNear < 8, "an empty eye list throttles everything: spectators must pass one")
		end,
	},
}

return tests
