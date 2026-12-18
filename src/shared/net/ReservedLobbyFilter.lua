--!strict
-- src/shared/net/ReservedLobbyFilter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original pure helper (no Roblox API): liveness and staleness rules for the
-- MemoryStore reserved-server registry so empty or abandoned servers vanish promptly.

export type LobbyRecord = {
	playerCount: number?,
	updatedAt: number?,
	createdAt: number?,
}

local ReservedLobbyFilter = {}

-- MemoryStore TTL (s), heartbeat refresh interval (s), and max heartbeat age (s) before an
-- unrefreshed entry is treated as dead/abandoned in Server Selection.
ReservedLobbyFilter.ENTRY_TTL_SEC = 75
ReservedLobbyFilter.TTL_REFRESH_INTERVAL_SEC = 20
ReservedLobbyFilter.STALE_ENTRY_SEC = 65

function ReservedLobbyFilter.isAlive(entry: LobbyRecord?, nowSec: number): boolean
	if type(entry) ~= "table" then
		return false
	end
	if (entry.playerCount or 0) <= 0 then
		return false
	end
	local stamp = entry.updatedAt or entry.createdAt or 0
	if stamp > 0 and (nowSec - stamp) > ReservedLobbyFilter.STALE_ENTRY_SEC then
		return false
	end
	return true
end

return table.freeze(ReservedLobbyFilter)
