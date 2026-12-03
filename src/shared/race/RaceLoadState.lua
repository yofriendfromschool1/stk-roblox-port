--!strict
-- src/shared/race/RaceLoadState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure-Luau asset preload progress math, cache deduplication, and server LOADING -> COUNTDOWN gate.

export type ServerLoadGate = {
	expected: { [any]: boolean },
	ready: { [any]: boolean },
	startedAtSec: number,
	timeoutSec: number,
	completed: boolean,
	timedOut: boolean,
}

local RaceLoadState = {}

RaceLoadState.DEFAULT_CLIENT_LOAD_TIMEOUT_SEC = 18.0
RaceLoadState.DEFAULT_PRELOAD_TIMEOUT_SEC = 15.0

function RaceLoadState.normalizeAssetId(raw: any): string?
	if type(raw) ~= "string" then
		return nil
	end
	local trimmed = string.match(raw, "^%s*(.-)%s*$")
	if trimmed == nil or trimmed == "" then
		return nil
	end
	if
		string.sub(trimmed, 1, 13) == "rbxassetid://"
		or string.sub(trimmed, 1, 11) == "rbxasset://"
		or string.sub(trimmed, 1, 7) == "http://"
		or string.sub(trimmed, 1, 8) == "https://"
	then
		return trimmed
	end
	return nil
end

function RaceLoadState.filterUncached(ids: { any }, cache: { [string]: boolean }): { string }
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	for _, raw in ipairs(ids) do
		local id = RaceLoadState.normalizeAssetId(raw)
		if id ~= nil and not cache[id] and not seen[id] then
			seen[id] = true
			table.insert(out, id)
		end
	end
	return out
end

function RaceLoadState.markCached(cache: { [string]: boolean }, ids: { string })
	for _, raw in ipairs(ids) do
		local id = RaceLoadState.normalizeAssetId(raw)
		if id ~= nil then
			cache[id] = true
		end
	end
end

function RaceLoadState.computeProgress(loadedCount: number, totalCount: number): number
	if totalCount <= 0 then
		return 1.0
	end
	return math.clamp(loadedCount / totalCount, 0.0, 1.0)
end

local function checkAllReady(gate: ServerLoadGate): boolean
	for playerId in gate.expected do
		if not gate.ready[playerId] then
			return false
		end
	end
	return true
end

function RaceLoadState.createGate(playerIds: { any }, startedAtSec: number, timeoutSec: number?): ServerLoadGate
	local expected: { [any]: boolean } = {}
	for _, pid in ipairs(playerIds) do
		expected[pid] = true
	end
	local gate: ServerLoadGate = {
		expected = expected,
		ready = {},
		startedAtSec = startedAtSec,
		timeoutSec = if timeoutSec ~= nil
			then math.max(0.0, timeoutSec)
			else RaceLoadState.DEFAULT_CLIENT_LOAD_TIMEOUT_SEC,
		completed = false,
		timedOut = false,
	}
	if checkAllReady(gate) then
		gate.completed = true
	end
	return gate
end

function RaceLoadState.markPlayerReady(gate: ServerLoadGate, playerId: any): boolean
	if gate.completed then
		return true
	end
	if not gate.expected[playerId] then
		return false
	end
	gate.ready[playerId] = true
	if checkAllReady(gate) then
		gate.completed = true
	end
	return gate.completed
end

function RaceLoadState.addPlayer(gate: ServerLoadGate, playerId: any)
	if gate.completed then
		return
	end
	gate.expected[playerId] = true
end

function RaceLoadState.removePlayer(gate: ServerLoadGate, playerId: any): boolean
	gate.expected[playerId] = nil
	gate.ready[playerId] = nil
	if not gate.completed and checkAllReady(gate) then
		gate.completed = true
	end
	return gate.completed
end

function RaceLoadState.tickGate(gate: ServerLoadGate, nowSec: number): (boolean, boolean)
	if gate.completed then
		return true, gate.timedOut
	end
	if checkAllReady(gate) then
		gate.completed = true
		return true, false
	end
	if (nowSec - gate.startedAtSec) >= gate.timeoutSec then
		gate.completed = true
		gate.timedOut = true
		return true, true
	end
	return false, false
end

function RaceLoadState.getCounts(gate: ServerLoadGate): (number, number)
	local readyCount = 0
	local expectedCount = 0
	for pid in gate.expected do
		expectedCount += 1
		if gate.ready[pid] then
			readyCount += 1
		end
	end
	return readyCount, expectedCount
end

return RaceLoadState
