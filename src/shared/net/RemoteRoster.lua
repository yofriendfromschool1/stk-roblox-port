--!strict
-- src/shared/net/RemoteRoster.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The client's list of remote karts, built from snapshots that no longer carry every kart every time
-- (SnapshotThrottle). OpenKart netcode, no upstream counterpart (docs/decisions.md §33). Pure Luau.

local GreyboxProtocol = require("./GreyboxProtocol")

local RemoteRoster = {}

-- A kart not heard from for this long has left. The slowest tier sends every 133 ms.
RemoteRoster.EXPIRE_SEC = 1.0

type Kart = GreyboxProtocol.RemoteKartState

export type State = {
	karts: { [string]: Kart },
	times: { [string]: number },
	order: { string },
}

function RemoteRoster.new(): State
	return { karts = {}, times = {}, order = {} }
end

function RemoteRoster.clear(state: State)
	table.clear(state.karts)
	table.clear(state.times)
	table.clear(state.order)
end

local function merge(previous: Kart, lean: Kart): Kart
	local rk = table.clone(previous)
	rk.pos = lean.pos
	rk.rot = lean.rot
	rk.linVel = lean.linVel
	rk.speed = lean.speed
	rk.steer = lean.steer
	rk.isSquashed = lean.isSquashed
	rk.raceFinished = lean.raceFinished
	rk.nitroActive = lean.nitroActive
	rk.skidTier = lean.skidTier
	rk.skidState = lean.skidState
	rk.rank = lean.rank
	rk.heldAccel = lean.heldAccel
	rk.heldBrake = lean.heldBrake
	-- A running countdown is always sent in full, so a motion-only record means none is.
	rk.rescueTicks = 0
	rk.explosionTicks = 0
	rk.invulnerableTicks = 0
	rk.plungerFaceTicks = 0
	rk.timedImpulseTicks = 0
	rk.attachmentTicksLeft = 0
	return rk
end

--[[
	Applies one snapshot. Returns the karts it carried, completed from earlier full records, in snapshot order.
	A motion-only record for a kart never seen in full is ignored until a full one arrives.
]]
function RemoteRoster.apply(state: State, records: { Kart }, serverTime: number): { Kart }
	local fresh: { Kart } = {}
	for _, record in records do
		local previous = state.karts[record.id]
		if previous ~= nil and serverTime < state.times[record.id] then
			continue
		end
		local rk: Kart
		if record.lean then
			if previous == nil then
				continue
			end
			rk = merge(previous, record)
		else
			rk = record
		end
		if previous == nil then
			table.insert(state.order, record.id)
		end
		state.karts[record.id] = rk
		state.times[record.id] = serverTime
		table.insert(fresh, rk)
	end
	for i = #state.order, 1, -1 do
		local id = state.order[i]
		if serverTime - state.times[id] > RemoteRoster.EXPIRE_SEC then
			state.karts[id] = nil
			state.times[id] = nil
			table.remove(state.order, i)
		end
	end
	return fresh
end

-- Every known kart, in the order first seen.
function RemoteRoster.list(state: State): { Kart }
	local out: { Kart } = table.create(#state.order)
	for _, id in state.order do
		table.insert(out, state.karts[id])
	end
	return out
end

-- Seconds between a kart's last update and `serverTime`.
function RemoteRoster.age(state: State, id: string, serverTime: number): number
	local at = state.times[id]
	return if at == nil then 0 else math.max(0, serverTime - at)
end

return RemoteRoster
