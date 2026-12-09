--!strict
-- src/shared/net/SpectatorRoster.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/network/protocols/server_lobby.cpp:L1453-L1458, L1487 (a peer without kart ids becomes a spectator)
-- and src/network/protocols/client_lobby.cpp:L322 (joined-as-spectator flag) (STK 1.5 rev 18627)
-- Server-side set of players watching a running match. They own no kart, are never part of the race load gate or the
-- ranked roster, and all come back into the lobby roster when the round ends.

export type Spectator = {
	userId: number,
	targetSid: string?, -- the kart the camera follows; drives the receiver's distance tiers
	joinedAt: number,
}

export type Roster = {
	byUser: { [number]: Spectator },
	count: number,
}

local SpectatorRoster = {}

function SpectatorRoster.new(): Roster
	return { byUser = {}, count = 0 }
end

function SpectatorRoster.add(roster: Roster, userId: number, now: number): Spectator
	local existing = roster.byUser[userId]
	if existing ~= nil then
		return existing
	end
	local s: Spectator = { userId = userId, targetSid = nil, joinedAt = now }
	roster.byUser[userId] = s
	roster.count += 1
	return s
end

function SpectatorRoster.remove(roster: Roster, userId: number): boolean
	if roster.byUser[userId] == nil then
		return false
	end
	roster.byUser[userId] = nil
	roster.count -= 1
	return true
end

function SpectatorRoster.has(roster: Roster, userId: number): boolean
	return roster.byUser[userId] ~= nil
end

function SpectatorRoster.setTarget(roster: Roster, userId: number, sid: string?): boolean
	local s = roster.byUser[userId]
	if s == nil then
		return false
	end
	s.targetSid = sid
	return true
end

-- Spectators in join order (deterministic for tests and for the broadcaster).
function SpectatorRoster.list(roster: Roster): { Spectator }
	local out: { Spectator } = {}
	for _, s in roster.byUser do
		table.insert(out, s)
	end
	table.sort(out, function(a: Spectator, b: Spectator): boolean
		if a.joinedAt ~= b.joinedAt then
			return a.joinedAt < b.joinedAt
		end
		return a.userId < b.userId
	end)
	return out
end

-- The round is over: every spectator is handed back (join order) and the roster empties.
function SpectatorRoster.endRound(roster: Roster): { Spectator }
	local out = SpectatorRoster.list(roster)
	table.clear(roster.byUser)
	roster.count = 0
	return out
end

return table.freeze(SpectatorRoster)
