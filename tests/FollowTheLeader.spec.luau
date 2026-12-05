--!strict
-- tests/FollowTheLeader.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local FollowTheLeader = require("../src/shared/race/modes/FollowTheLeader")
local GrandPrix = require("../src/shared/race/modes/GrandPrix")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function ids(n: number): { string }
	local out: { string } = {}
	for i = 1, n do
		table.insert(out, "k" .. i)
	end
	return out
end

-- Run the clock until `seconds` have elapsed in 1/10 s steps; returns all events.
local function run(state: FollowTheLeader.State, seconds: number, ranking: { string }): { FollowTheLeader.Event }
	local all: { FollowTheLeader.Event } = {}
	for _ = 1, math.floor(seconds * 10 + 0.5) do
		for _, e in FollowTheLeader.step(state, 0.1, ranking) do
			table.insert(all, e)
		end
	end
	return all
end

local tests: { TestCase } = {
	{
		name = "first elimination fires at 30 s and removes the last-placed kart when the leader is first",
		fn = function()
			local s = FollowTheLeader.create(ids(5), { "k5" })
			local ranking = { "k1", "k2", "k3", "k4", "k5" }
			local early = run(s, 29.5, ranking)
			assert(#early == 0, "no elimination before 30 s")
			local late = run(s, 1.0, ranking)
			assert(#late == 1 and late[1].kind == "eliminate" and late[1].id == "k5", "last kart eliminated at 30 s")
			assert(s.aliveCount == 4, "alive count drops")
			assert(math.abs(s.timeLeft - 19.5) < 0.11, "next interval is 20 s (0.5 s already elapsed)")
		end,
	},
	{
		name = "intervals run 30, 20, 10 and the last interval repeats",
		fn = function()
			local s = FollowTheLeader.create(ids(8), {})
			local ranking = { "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8" }
			local times: { number } = {}
			local clock = 0
			for _ = 1, 700 do
				clock += 0.1
				for _, e in FollowTheLeader.step(s, 0.1, ranking) do
					if e.kind == "eliminate" then
						table.insert(times, math.floor(clock + 0.5))
						local filtered: { string } = {}
						for _, id in ranking do
							if id ~= e.id then
								table.insert(filtered, id)
							end
						end
						ranking = filtered
					end
				end
			end
			assert(
				times[1] == 30 and times[2] == 50 and times[3] == 60 and times[4] == 70,
				`got {table.concat(times, ",")}`
			)
		end,
	},
	{
		name = "a kart that passed the leader is eliminated at the next expiry",
		fn = function()
			local s = FollowTheLeader.create(ids(4), {})
			local ranking = { "k3", "k1", "k2", "k4" } -- k3 is ahead of leader k1
			local ev = run(s, 30.2, ranking)
			assert(
				ev[1].kind == "eliminate" and ev[1].id == "k3",
				"position-1 kart (passer) removed, not the last kart"
			)
		end,
	},
	{
		name = "leader hit adds 5 s to the countdown",
		fn = function()
			local s = FollowTheLeader.create(ids(4), {})
			local ranking = { "k1", "k2", "k3", "k4" }
			run(s, 20, ranking)
			FollowTheLeader.leaderHit(s)
			local ev = run(s, 12, ranking)
			assert(#ev == 0, "still no elimination at 32 s after a leader hit")
			ev = run(s, 4, ranking)
			assert(ev[1] ~= nil and ev[1].kind == "eliminate", "elimination at 35 s")
			assert(s.leaderHitCount == 0, "hit counter resets after expiry")
			assert(s.lastEliminatedTime == 35, "hit time included in m_last_eliminated_time")
		end,
	},
	{
		name = "race ends after the delay once only the leader and one kart remain",
		fn = function()
			local s = FollowTheLeader.create(ids(4), {})
			local ranking = { "k1", "k2", "k3", "k4" }
			local ev = run(s, 30.2, ranking)
			assert(ev[1].kind == "eliminate" and ev[1].id == "k4", "k4 out")
			assert(not s.raceOver, "delay not elapsed yet")
			local fast = false
			for _, e in ev do
				if e.kind == "fastMusic" then
					fast = true
				end
			end
			assert(fast, "fast music at 3 karts remaining is requested after the first elimination")
			ev = run(s, 20.2, { "k1", "k2", "k3" }) -- k3 out at 50 s leaves leader + k2
			assert(s.alive.k3 == false and s.aliveCount == 2, "down to leader + one kart")
			ev = run(s, 3, { "k1", "k2" })
			local over = false
			for _, e in ev do
				if e.kind == "raceOver" then
					over = true
				end
			end
			assert(over and s.raceOver, "race over after FTL_END_DELAY")
		end,
	},
	{
		name = "race ends when every human has been eliminated",
		fn = function()
			local s = FollowTheLeader.create(ids(4), { "k4" })
			local ranking = { "k1", "k2", "k3", "k4" }
			run(s, 30.2, ranking)
			assert(not s.alive.k4, "human eliminated")
			run(s, 3, { "k1", "k2", "k3" })
			assert(s.raceOver, "no humans left ends the race")
		end,
	},
	{
		name = "finalOrder puts the leader first, survivors next, latest-eliminated best",
		fn = function()
			local s = FollowTheLeader.create(ids(5), {})
			local ranking = { "k1", "k2", "k3", "k4", "k5" }
			run(s, 30.2, ranking) -- k5 out
			ranking = { "k1", "k2", "k3", "k4" }
			run(s, 20.2, ranking) -- k4 out
			ranking = { "k3", "k1", "k2" } -- k3 passed the leader
			local order = FollowTheLeader.finalOrder(s, ranking)
			assert(table.concat(order, ",") == "k1,k3,k2,k4,k5", table.concat(order, ","))
		end,
	},
	{
		name = "FTL points: leader 0, position 2 is the winner (8 karts -> 10/7/5/3/2/1/0)",
		fn = function()
			local expect = { 0, 10, 7, 5, 3, 2, 1, 0 }
			for p = 1, 8 do
				local got = FollowTheLeader.scoreForPosition(8, p)
				assert(got == expect[p], `position {p}: expected {expect[p]}, got {got}`)
			end
			assert(GrandPrix.scoreForPosition(8, 2, true) == 10, "GP uses the same FTL table")
		end,
	},
	{
		name = "start slots: leader at slot 0, others at the rear of the 20-slot grid",
		fn = function()
			assert(FollowTheLeader.startSlotFor(0, 6) == 0, "leader slot 0")
			assert(FollowTheLeader.startSlotFor(1, 6) == 15, "first follower at 20 - 6 + 1")
			assert(FollowTheLeader.startSlotFor(5, 6) == 19, "last follower at slot 19")
		end,
	},
}

return tests
