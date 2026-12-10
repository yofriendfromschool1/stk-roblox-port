--!strict
-- tests/Ranking.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local fs = require("@lune/fs")
local LobbyState = require("../src/shared/net/LobbyState")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local RankingEngine = require("../src/shared/ranking/RankingEngine")
local RankingStoreCore = require("../src/shared/ranking/RankingStoreCore")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg)
	end
end

local function assertNear(actual: number, expected: number, tol: number, msg: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f +/- %.6f, got %.6f", msg, expected, tol, actual))
	end
end

local function makeMockBackend(failCloud: boolean?)
	local dsData: { [string]: any } = {}
	local odsData: { [string]: number } = {}
	local clk = 100.0
	local backend: RankingStoreCore.Backend = {
		getDataStore = function(_name: string)
			if failCloud == true then
				error("API Services disabled")
			end
			return {
				GetAsync = function(_self, key: string)
					return dsData[key]
				end,
				UpdateAsync = function(_self, key: string, transformFn: (any) -> any)
					local nextVal = transformFn(dsData[key])
					dsData[key] = nextVal
					return nextVal
				end,
			}
		end,
		getOrderedDataStore = function(_name: string)
			if failCloud == true then
				error("API Services disabled")
			end
			return {
				SetAsync = function(_self, key: string, value: number)
					odsData[key] = value
					return true
				end,
				GetSortedAsync = function(_self, isAscending: boolean, pageSize: number)
					local list: { { key: string, value: number } } = {}
					for k, v in pairs(odsData) do
						table.insert(list, { key = k, value = v })
					end
					table.sort(list, function(a, b)
						if a.value ~= b.value then
							if isAscending then
								return a.value < b.value
							else
								return a.value > b.value
							end
						end
						return a.key < b.key
					end)
					local page = {}
					for i = 1, math.min(pageSize, #list) do
						table.insert(page, list[i])
					end
					return {
						GetCurrentPage = function(_self)
							return page
						end,
					}
				end,
			}
		end,
		clock = function()
			return clk
		end,
		epochTime = function()
			return 1700000000
		end,
		wait = function(_sec: number) end,
		warnOnce = function(_msg: string) end,
	}
	return backend, function(dt: number)
		clk += dt
	end
end

return {
	{
		name = "Initial profile and RD convergence toward rawScore",
		fn = function()
			local p1 = RankingEngine.createDefaultProfile(101, "Alice")
			assertNear(p1.rawScore, 4000.0, 1e-6, "initial rawScore")
			assertNear(p1.deviation, 1000.0, 1e-6, "initial deviation")
			assertNear(p1.score, 1300.0, 1e-6, "initial score")
			assertNear(p1.maxScore, 1300.0, 1e-6, "initial maxScore")
			assertTrue(p1.racesPlayed == 0, "initial racesPlayed")

			local p2 = RankingEngine.createDefaultProfile(102, "Bob")
			p2.deviation = 100.0
			p2.rawScore = 4000.0
			p2.score = 4000.0

			local prevRd = p1.deviation
			for _ = 1, 15 do
				local deltas = RankingEngine.computeNewRankings({
					{ userId = 101, displayName = "Alice", isEliminated = false, timeSec = 90.0, profile = p1 },
					{ userId = 102, displayName = "Bob", isEliminated = false, timeSec = 90.0, profile = p2 },
				}, true, 1700000000)
				assertTrue(#deltas == 2, "two human deltas")
				p1 = deltas[1].profile
				p2 = deltas[2].profile
				assertTrue(p1.deviation < prevRd, "RD decreases monotonically against accurate opponent")
				prevRd = p1.deviation
			end
			assertTrue(p1.score > 1300.0, "public score rises as RD converges")
			assertTrue(p1.deviation >= RankingEngine.MIN_RATING_DEVIATION, "RD never drops below floor")
		end,
	},
	{
		name = "Upset rewards far more than expected win and anti-farming attenuates wide gaps",
		fn = function()
			local underdog = RankingEngine.createDefaultProfile(201, "Underdog")
			underdog.rawScore = 3000.0
			underdog.deviation = 100.0
			underdog.score = 3000.0

			local favorite = RankingEngine.createDefaultProfile(202, "Favorite")
			favorite.rawScore = 5000.0
			favorite.deviation = 100.0
			favorite.score = 5000.0

			local upsetDeltas = RankingEngine.computeNewRankings({
				{ userId = 201, isEliminated = false, timeSec = 100.0, profile = underdog },
				{ userId = 202, isEliminated = false, timeSec = 110.0, profile = favorite },
			}, true)

			local expectedDeltas = RankingEngine.computeNewRankings({
				{ userId = 202, isEliminated = false, timeSec = 100.0, profile = favorite },
				{ userId = 201, isEliminated = false, timeSec = 110.0, profile = underdog },
			}, true)

			assertTrue(
				upsetDeltas[1].rawDelta > expectedDeltas[1].rawDelta * 5.0,
				"underdog upset gain is much larger than favorite expected win"
			)

			-- Anti-farming check: huge rating gap attenuates computeDataAccuracy toward 0.05 floor
			local accClose = RankingEngine.computeDataAccuracy(100, 100, 4000, 4000, 2, false)
			local accWide = RankingEngine.computeDataAccuracy(100, 100, 9000, 2000, 2, false)
			assertTrue(accWide < accClose * 0.1, "wide rating gap strongly attenuated")
			local accHandicap = RankingEngine.computeDataAccuracy(100, 100, 4000, 4000, 2, true)
			assertNear(accHandicap, accClose * 0.25, 1e-6, "handicap reduces accuracy to 0.25x")
		end,
	},
	{
		name = "Order independence, H2H 2.5% saturation, mode weights, and 360s time cap",
		fn = function()
			assertNear(RankingEngine.computeH2HResult(100.0, 100.0), 0.5, 1e-6, "equal time H2H")
			assertNear(RankingEngine.computeH2HResult(100.0, 102.5), 1.0, 1e-6, "2.5% win saturates at 1.0")
			assertNear(RankingEngine.computeH2HResult(102.5, 100.0), 0.0, 1e-6, "2.5% loss saturates at 0.0")
			assertNear(RankingEngine.computeH2HResult(100.0, 101.25), 0.75, 1e-6, "1.25% win is 0.75")

			assertNear(RankingEngine.getModeFactor(true), 1.0, 1e-6, "TT mode factor")
			assertNear(RankingEngine.getModeFactor(false), 0.75, 1e-6, "Normal mode factor")
			assertNear(RankingEngine.getModeSpread(true), 1.0, 1e-6, "TT mode spread")
			assertNear(RankingEngine.getModeSpread(false), 1.25, 1e-6, "Normal mode spread")

			local pA = RankingEngine.createDefaultProfile(1, "A")
			local pB = RankingEngine.createDefaultProfile(2, "B")
			local pC = RankingEngine.createDefaultProfile(3, "C")
			local fwd = RankingEngine.computeNewRankings({
				{ userId = 1, isEliminated = false, timeSec = 90.0, profile = pA },
				{ userId = 2, isEliminated = false, timeSec = 95.0, profile = pB },
				{ userId = 3, isEliminated = false, timeSec = 100.0, profile = pC },
			}, false)
			local rev = RankingEngine.computeNewRankings({
				{ userId = 3, isEliminated = false, timeSec = 100.0, profile = pC },
				{ userId = 2, isEliminated = false, timeSec = 95.0, profile = pB },
				{ userId = 1, isEliminated = false, timeSec = 90.0, profile = pA },
			}, false)
			assertNear(fwd[1].newPoints, rev[3].newPoints, 1e-6, "order independent P1")
			assertNear(fwd[2].newPoints, rev[2].newPoints, 1e-6, "order independent P2")
			assertNear(fwd[3].newPoints, rev[1].newPoints, 1e-6, "order independent P3")

			-- 360s cap: 500s race yields identical result to 360s race when times scale equally
			local d360 = RankingEngine.computeNewRankings({
				{ userId = 1, isEliminated = false, timeSec = 360.0, profile = pA },
				{ userId = 2, isEliminated = false, timeSec = 360.0, profile = pB },
			}, true)
			local d500 = RankingEngine.computeNewRankings({
				{ userId = 1, isEliminated = false, timeSec = 500.0, profile = pA },
				{ userId = 2, isEliminated = false, timeSec = 500.0, profile = pB },
			}, true)
			assertNear(d360[1].newDeviation, d500[1].newDeviation, 1e-6, "360s time cap")
		end,
	},
	{
		name = "DNF penalty and 64-race disconnect bitmask flushing",
		fn = function()
			local quitter = RankingEngine.createDefaultProfile(301, "Quitter")
			quitter.deviation = 150.0
			local finisher = RankingEngine.createDefaultProfile(302, "Finisher")
			finisher.deviation = 150.0

			-- Disconnect 3 times in a row -> RD floor increases
			for _ = 1, 3 do
				local d = RankingEngine.computeNewRankings({
					{ userId = 301, isEliminated = true, timeSec = 0.0, profile = quitter },
					{ userId = 302, isEliminated = false, timeSec = 90.0, profile = finisher },
				}, true)
				quitter = d[1].profile
				finisher = d[2].profile
			end
			assertTrue(quitter.rawScore < 4000.0, "quitter loses rawScore")
			assertTrue(quitter.deviation >= 115.0, "3 disconnects raises RD floor to >= 115")

			-- Play 64 clean races to flush the 3 disconnect bits out of the 64-bit history
			local prevDev = quitter.deviation
			for _ = 1, 64 do
				local d = RankingEngine.computeNewRankings({
					{ userId = 301, isEliminated = false, timeSec = 90.0, profile = quitter },
					{ userId = 302, isEliminated = false, timeSec = 90.0, profile = finisher },
				}, true)
				quitter = d[1].profile
				finisher = d[2].profile
			end
			assertTrue(quitter.disconnectsHi == 0 and quitter.disconnectsLo == 0, "64 clean races flush bitmask")
			assertTrue(quitter.deviation < prevDev, "RD decreases below old disconnect floor after bitmask clears")
		end,
	},
	{
		name = "Match eligibility gate filters AI, solo, private, unranked, battle, and all-DNF",
		fn = function()
			local h1 = { userId = 1, isAI = false, isEliminated = false, timeSec = 80 }
			local h2 = { userId = 2, isAI = false, isEliminated = false, timeSec = 85 }
			local ai = { userId = -101, isAI = true, isEliminated = false, timeSec = 79 }

			local ok1, r1 = RankingEngine.isMatchEligible({
				isOnline = true,
				isRanked = true,
				hasPassword = false,
				raceType = "NORMAL_RACE",
				participants = { h1, ai },
			})
			assertTrue(not ok1 and r1 == "NOT_ENOUGH_PLAYERS", "1 human + AI is ineligible")

			local ok2, r2 = RankingEngine.isMatchEligible({
				isOnline = true,
				isRanked = true,
				hasPassword = true,
				raceType = "NORMAL_RACE",
				participants = { h1, h2 },
			})
			assertTrue(not ok2 and r2 == "PRIVATE_LOBBY", "passworded lobby is ineligible")

			local ok3, r3 = RankingEngine.isMatchEligible({
				isOnline = true,
				isRanked = true,
				hasPassword = false,
				raceType = "THREE_STRIKES",
				participants = { h1, h2 },
			})
			assertTrue(not ok3 and r3 == "UNRANKED_MODE", "battle mode is ineligible")

			local ok4, r4 = RankingEngine.isMatchEligible({
				isOnline = true,
				isRanked = true,
				hasPassword = false,
				raceType = "TIME_TRIAL",
				participants = {
					{ userId = 1, isEliminated = true, timeSec = 0 },
					{ userId = 2, isEliminated = true, timeSec = 0 },
				},
			})
			assertTrue(not ok4 and r4 == "ALL_DISCONNECTED", "all DNF is ineligible")

			local ok5, _, humans = RankingEngine.isMatchEligible({
				isOnline = true,
				isRanked = true,
				hasPassword = false,
				raceType = "NORMAL_RACE",
				participants = { h1, ai, h2 },
			})
			assertTrue(ok5 and #humans == 2, "2 humans + AI is eligible with 2 humans filtered")
		end,
	},
	{
		name = "RankingStoreCore cloud persistence, Top 50 sorting, and session fallback",
		fn = function()
			local backend, advanceClock = makeMockBackend(false)
			local store = RankingStoreCore.new(backend)

			local res = store:commitRace({
				{ userId = 11, displayName = "P1", isEliminated = false, timeSec = 80.0 },
				{ userId = 22, displayName = "P2", isEliminated = false, timeSec = 90.0 },
			}, true, 1700000100)
			assertTrue(res.storageMode == "cloud", "cloud mode active")
			assertTrue(#res.deltas == 2, "two deltas committed")
			assertTrue(res.deltas[1].newPoints > res.deltas[2].newPoints, "winner outranks loser")

			local lb = store:getLeaderboard(11, "P1", false)
			assertTrue(lb.storageMode == "cloud", "leaderboard from cloud")
			assertTrue(#lb.entries == 2, "two entries in Top 50")
			assertTrue(lb.entries[1].userId == 11 and lb.entries[1].rank == 1, "P1 is #1")
			assertTrue(lb.localPlayer.rank == 1, "local summary reflects #1")

			advanceClock(20)
			local lb2 = store:getLeaderboard(22, "P2", true)
			assertTrue(lb2.localPlayer.rank == 2, "P2 is #2")

			-- Session fallback when DataStoreService errors
			local failBackend = makeMockBackend(true)
			local sessStore = RankingStoreCore.new(failBackend)
			local sessRes = sessStore:commitRace({
				{ userId = 33, displayName = "S1", isEliminated = false, timeSec = 70.0 },
				{ userId = 44, displayName = "S2", isEliminated = false, timeSec = 80.0 },
			}, false, 1700000200)
			assertTrue(sessRes.storageMode == "session", "session fallback used without error")
			local sessLb = sessStore:getLeaderboard(33, "S1", false)
			assertTrue(#sessLb.entries == 2 and sessLb.entries[1].userId == 33, "session Top 50 works")
		end,
	},
	{
		name = "LobbyState ranked toggle and MenuFlow RANKINGS screen",
		fn = function()
			local publicLobby = LobbyState.create({ serverName = "Public Race", raceType = "NORMAL_RACE" })
			assertTrue(publicLobby.settings.ranked == true, "public normal race defaults to ranked")

			local privateLobby = LobbyState.create({
				serverName = "Private Race",
				raceType = "NORMAL_RACE",
				password = "secret",
			})
			assertTrue(privateLobby.settings.ranked == false, "passworded lobby forces unranked")

			LobbyState.addPlayer(publicLobby, 1, "Host")
			local okMode = LobbyState.updateSettings(publicLobby, 1, { raceType = "SOCCER" })
			assertTrue(okMode and publicLobby.settings.ranked == false, "soccer forces ranked false")

			local m = MenuFlow.create()
			MenuFlow.openRankings(m)
			assertTrue(m.screen == "RANKINGS", "openRankings enters RANKINGS")
			MenuFlow.back(m)
			assertTrue(m.screen == "MENU", "back from RANKINGS returns to MENU")
		end,
	},
	{
		name = "leaderboard shows Roblox usernames: live names refresh stored entries, legacy DisplayNames resolve once",
		fn = function()
			local backend = makeMockBackend(false)
			local writer = RankingStoreCore.new(backend)
			-- Legacy data: stored under a DisplayName.
			writer:commitRace({
				{ userId = 11, displayName = "Fancy Display", isEliminated = false, timeSec = 80.0 },
				{ userId = 22, displayName = "Other Display", isEliminated = false, timeSec = 90.0 },
			}, true, 1700000100)
			local lookups: { [number]: number } = {}
			local names: { [number]: string } = { [11] = "realuser11", [22] = "realuser22" }
			backend.resolveName = function(uid: number): string?
				lookups[uid] = (lookups[uid] or 0) + 1
				return names[uid]
			end
			local reader = RankingStoreCore.new(backend)
			local lb = reader:getLeaderboard(99, "me_username", true)
			assertTrue(lb.entries[1].displayName == "realuser11", "legacy entry resolved to username")
			assertTrue(lb.entries[2].displayName == "realuser22", "second legacy entry resolved")
			assertTrue(lb.localPlayer.displayName == "me_username", "local entry uses the username it was given")
			reader:getLeaderboard(99, "me_username", true)
			assertTrue(lookups[11] == 1, "lookup cached per userId")
			-- A live player's Name replaces the stored value without any lookup.
			local summary = reader:getCachedSummary(11, "live_name")
			assertTrue(summary.displayName == "live_name", "live Name refreshes the stored name")
			-- A failing lookup keeps the stored name instead of erroring.
			backend.resolveName = function(_uid: number): string?
				error("HTTP 429")
			end
			local failing = RankingStoreCore.new(backend)
			local lb2 = failing:getLeaderboard(99, "me_username", true)
			assertTrue(lb2.entries[1].displayName == "Fancy Display", "pcalled lookup falls back to stored name")
		end,
	},
	{
		name = "no Player.DisplayName reads remain in src (names shown everywhere are Player.Name)",
		fn = function()
			local offenders: { string } = {}
			local function scan(dir: string)
				for _, entry in fs.readDir(dir) do
					local path = dir .. "/" .. entry
					if fs.isDir(path) then
						scan(path)
					elseif
						(string.match(entry, "%.lua$") or string.match(entry, "%.luau$"))
						and not string.match(entry, "CollisionData")
					then
						local text = fs.readFile(path)
						for lineNo, line in string.split(text, "\n") do
							if string.match(line, "%.DisplayName%f[%W]") and not string.match(line, "^%s*%-%-") then
								table.insert(offenders, path .. ":" .. tostring(lineNo))
							end
						end
					end
				end
			end
			scan("src")
			assertTrue(#offenders == 0, "Player.DisplayName still read at: " .. table.concat(offenders, ", "))
		end,
	},
}
