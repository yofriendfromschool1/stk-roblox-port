--!strict
-- src/shared/net/LobbyPing.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from NetworkingLobby::updatePlayerPings (src/states_screens/online/networking_lobby.cpp, STK 1.5): "name (7ms)",
-- refreshed every two seconds. Pure.

local LobbyPing = {}

LobbyPing.ATTRIBUTE = "OpenKartPingMs"
LobbyPing.INTERVAL_SEC = 2.0

function LobbyPing.toMs(seconds: number): number
	return math.clamp(math.floor(seconds * 1000 + 0.5), 1, 9999)
end

-- Small jitter is not worth an update for every player in the server.
function LobbyPing.worthSending(old: any, new: number): boolean
	return type(old) ~= "number" or math.abs(new - old) >= math.max(2, old * 0.1)
end

function LobbyPing.label(name: string, ms: any): string
	return if type(ms) == "number" then string.format("%s (%dms)", name, ms) else name
end

return table.freeze(LobbyPing)
