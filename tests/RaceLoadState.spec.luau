--!strict
-- tests/RaceLoadState.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local RaceLoadState = require("../src/shared/race/RaceLoadState")

local tests = {}

table.insert(tests, {
	name = "progress clamping and zero-asset instant completion",
	fn = function()
		assert(RaceLoadState.computeProgress(0, 0) == 1.0, "0/0 should complete at 1.0")
		assert(RaceLoadState.computeProgress(0, -5) == 1.0, "negative total should complete at 1.0")
		assert(RaceLoadState.computeProgress(-2, 10) == 0.0, "negative loaded clamps to 0.0")
		assert(RaceLoadState.computeProgress(5, 10) == 0.5, "5/10 should be 0.5")
		assert(RaceLoadState.computeProgress(15, 10) == 1.0, "15/10 clamps to 1.0")
	end,
})

table.insert(tests, {
	name = "deduplication and filtering of already-cached assets",
	fn = function()
		local cache: { [string]: boolean } = {
			["rbxassetid://100"] = true,
		}
		local raw = {
			"rbxassetid://100",
			"rbxassetid://200",
			"  rbxassetid://200  ",
			"",
			"   ",
			"not-an-asset",
			"rbxassetid://300",
			"rbxassetid://100",
		}
		local uncached = RaceLoadState.filterUncached(raw :: any, cache)
		assert(#uncached == 2, "expected 2 unique uncached assets, got " .. tostring(#uncached))
		assert(uncached[1] == "rbxassetid://200", "first should be 200")
		assert(uncached[2] == "rbxassetid://300", "second should be 300")

		RaceLoadState.markCached(cache, uncached)
		local secondPass = RaceLoadState.filterUncached(raw :: any, cache)
		assert(#secondPass == 0, "second pass should find 0 uncached assets")
	end,
})

table.insert(tests, {
	name = "server LOADING gate holds until all clients acknowledge",
	fn = function()
		local gate = RaceLoadState.createGate({ 101, 202 }, 10.0, 18.0)
		assert(not gate.completed, "gate should start incomplete")

		local done1, timedOut1 = RaceLoadState.tickGate(gate, 15.0)
		assert(not done1 and not timedOut1, "gate should not complete before timeout or acks")

		local afterFirst = RaceLoadState.markPlayerReady(gate, 101)
		assert(not afterFirst, "gate should wait for second player")
		local readyCount, expectedCount = RaceLoadState.getCounts(gate)
		assert(readyCount == 1 and expectedCount == 2, "expected 1/2 ready")

		-- Duplicate or unknown player ack should not complete
		assert(not RaceLoadState.markPlayerReady(gate, 999), "unknown player ignored")
		assert(not RaceLoadState.markPlayerReady(gate, 101), "duplicate ack still waits")

		local afterSecond = RaceLoadState.markPlayerReady(gate, 202)
		assert(afterSecond and gate.completed and not gate.timedOut, "gate should complete when all ack")
	end,
})

table.insert(tests, {
	name = "server LOADING gate auto-advances on timeout or player disconnect",
	fn = function()
		-- Timeout case
		local gateTimeout = RaceLoadState.createGate({ 101, 202 }, 100.0, 15.0)
		RaceLoadState.markPlayerReady(gateTimeout, 101)
		local doneBefore, toBefore = RaceLoadState.tickGate(gateTimeout, 114.9)
		assert(not doneBefore and not toBefore, "should not timeout before 15s")
		local doneAt, toAt = RaceLoadState.tickGate(gateTimeout, 115.0)
		assert(doneAt and toAt and gateTimeout.completed and gateTimeout.timedOut, "should timeout at 15s")

		-- Disconnect case
		local gateDisconnect = RaceLoadState.createGate({ 101, 202 }, 200.0, 18.0)
		RaceLoadState.markPlayerReady(gateDisconnect, 101)
		local completedOnLeave = RaceLoadState.removePlayer(gateDisconnect, 202)
		assert(
			completedOnLeave and gateDisconnect.completed and not gateDisconnect.timedOut,
			"should complete when slow player leaves"
		)

		-- Empty player list completes immediately
		local gateEmpty = RaceLoadState.createGate({}, 300.0, 18.0)
		assert(gateEmpty.completed, "empty gate should complete immediately")
	end,
})

return tests
