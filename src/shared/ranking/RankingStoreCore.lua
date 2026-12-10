--!strict
-- src/shared/ranking/RankingStoreCore.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from src/network/protocols/server_lobby.cpp:L3581-L3615 and
-- src/states_screens/dialogs/player_rankings_dialog.cpp:L77-L185 (STK 1.5);
-- Roblox DataStoreService + OrderedDataStore persistence with TTL cache and session-memory fallback (docs/divergences.md).

local RankingEngine = require("./RankingEngine")

export type DataStoreLike = {
	GetAsync: (self: DataStoreLike, key: string) -> any,
	UpdateAsync: (self: DataStoreLike, key: string, transformFn: (oldValue: any) -> any) -> any,
}

export type OrderedPagesLike = {
	GetCurrentPage: (self: OrderedPagesLike) -> { { key: string, value: number } },
}

export type OrderedDataStoreLike = {
	SetAsync: (self: OrderedDataStoreLike, key: string, value: number) -> any,
	GetSortedAsync: (self: OrderedDataStoreLike, isAscending: boolean, pageSize: number) -> OrderedPagesLike,
}

export type Backend = {
	getDataStore: (name: string) -> DataStoreLike?,
	getOrderedDataStore: (name: string) -> OrderedDataStoreLike?,
	clock: () -> number,
	epochTime: (() -> number)?,
	wait: (sec: number) -> (),
	warnOnce: ((msg: string) -> ())?,
	-- Roblox username for a userId (Players:GetNameFromUserIdAsync); resolves names of legacy entries that stored a DisplayName.
	resolveName: ((userId: number) -> string?)?,
}

export type PlayerSummary = {
	userId: number,
	displayName: string,
	rank: number?,
	points: number,
	maxPoints: number,
	racesPlayed: number,
	wins: number,
	deviation: number,
}

export type LeaderboardEntry = {
	rank: number,
	userId: number,
	displayName: string,
	points: number,
	maxPoints: number,
	racesPlayed: number,
	wins: number,
}

export type LeaderboardResponse = {
	entries: { LeaderboardEntry },
	localPlayer: PlayerSummary,
	storageMode: "cloud" | "session",
	updatedAt: number,
}

export type CommitRaceResult = {
	deltas: { RankingEngine.PlayerDelta },
	storageMode: "cloud" | "session",
}

export type StoreInstance = {
	getProfile: (
		self: StoreInstance,
		userId: number,
		displayName: string?
	) -> (RankingEngine.RankingProfile, "cloud" | "session"),
	getCachedSummary: (self: StoreInstance, userId: number, displayName: string?) -> PlayerSummary,
	getLeaderboard: (
		self: StoreInstance,
		requestUserId: number,
		requestDisplayName: string?,
		forceRefresh: boolean?
	) -> LeaderboardResponse,
	commitRace: (
		self: StoreInstance,
		participants: { RankingEngine.RaceParticipant },
		isTimeTrial: boolean,
		nowEpochSec: number?
	) -> CommitRaceResult,
	invalidateLeaderboardCache: (self: StoreInstance) -> (),
}

local RankingStoreCore = {}

RankingStoreCore.PROFILE_STORE_NAME = "OpenKart_RankedProfiles_v1"
RankingStoreCore.LEADERBOARD_STORE_NAME = "OpenKart_RankedLeaderboard_v1"
RankingStoreCore.TOP_N = 50
RankingStoreCore.CACHE_TTL_SEC = 180.0
RankingStoreCore.MANUAL_REFRESH_COOLDOWN_SEC = 10.0
RankingStoreCore.SCORE_SCALE = 10

local RETRY_DELAYS = { 0.35, 0.85 }

function RankingStoreCore.profileKey(userId: number): string
	return string.format("RankedProfile_%d", math.floor(userId))
end

function RankingStoreCore.encodeLeaderboardScore(score: number): number
	if score ~= score or score == math.huge or score == -math.huge then
		return 0
	end
	return math.max(0, math.floor(score * RankingStoreCore.SCORE_SCALE + 0.5))
end

function RankingStoreCore.decodeLeaderboardScore(scaled: number): number
	return math.max(0.0, scaled / RankingStoreCore.SCORE_SCALE)
end

function RankingStoreCore.new(backend: Backend): StoreInstance
	local profileStoreCache: DataStoreLike? = nil
	local leaderboardStoreCache: OrderedDataStoreLike? = nil
	local warnedOnce = false
	local cloudDisabled = false

	local sessionProfiles: { [number]: RankingEngine.RankingProfile } = {}
	-- userIds whose displayName is already a Roblox username (set by a live player's Name or a resolved lookup).
	local usernameKnown: { [number]: boolean } = {}
	local usernameLookups: { [number]: string } = {} -- "" = lookup failed, keep the stored name
	local rankByUid: { [number]: number } = {}
	local leaderboardCache: {
		entries: { LeaderboardEntry },
		fetchedAt: number,
		storageMode: "cloud" | "session",
	}? =
		nil
	local lastManualRefreshByUid: { [number]: number } = {}

	local function nowEpoch(): number
		if backend.epochTime ~= nil then
			return backend.epochTime()
		end
		return os.time()
	end

	local function logWarnOnce(msg: string)
		if not warnedOnce then
			warnedOnce = true
			if backend.warnOnce ~= nil then
				backend.warnOnce(msg)
			end
		end
	end

	local function isPermanentCloudError(err: any): boolean
		local s = tostring(err)
		return string.find(s, "Studio", 1, true) ~= nil
			or string.find(s, "API Services", 1, true) ~= nil
			or string.find(s, "not published", 1, true) ~= nil
			or string.find(s, "403", 1, true) ~= nil
	end

	local function withRetry<T>(opName: string, fn: () -> T): (boolean, T?)
		if cloudDisabled then
			return false, nil
		end
		local attempts = #RETRY_DELAYS + 1
		for attempt = 1, attempts do
			local ok, res = pcall(fn)
			if ok then
				return true, res
			end
			if isPermanentCloudError(res) then
				cloudDisabled = true
				logWarnOnce(
					string.format(
						"[RankingStore] DataStore %s unavailable; using session fallback (%s)",
						opName,
						tostring(res)
					)
				)
				return false, nil
			end
			if attempt < attempts then
				backend.wait(RETRY_DELAYS[attempt])
			else
				logWarnOnce(
					string.format(
						"[RankingStore] DataStore %s unavailable; using session fallback (%s)",
						opName,
						tostring(res)
					)
				)
			end
		end
		return false, nil
	end

	local function getProfileStore(): DataStoreLike?
		if cloudDisabled then
			return nil
		end
		if profileStoreCache ~= nil then
			return profileStoreCache
		end
		local ok, ds = pcall(backend.getDataStore, RankingStoreCore.PROFILE_STORE_NAME)
		if ok and ds ~= nil then
			profileStoreCache = ds
			return ds
		end
		return nil
	end

	local function getLeaderboardStore(): OrderedDataStoreLike?
		if cloudDisabled then
			return nil
		end
		if leaderboardStoreCache ~= nil then
			return leaderboardStoreCache
		end
		local ok, ods = pcall(backend.getOrderedDataStore, RankingStoreCore.LEADERBOARD_STORE_NAME)
		if ok and ods ~= nil then
			leaderboardStoreCache = ods
			return ods
		end
		return nil
	end

	-- Legacy profiles stored a DisplayName; show the Roblox username instead (cached, pcalled, one lookup per userId).
	local function usernameFor(prof: RankingEngine.RankingProfile): string
		local uid = prof.userId
		if usernameKnown[uid] or backend.resolveName == nil then
			return prof.displayName
		end
		local cachedLookup = usernameLookups[uid]
		if cachedLookup == nil then
			local resolve = backend.resolveName :: (number) -> string?
			local ok, name = pcall(resolve, uid)
			cachedLookup = if ok and type(name) == "string" and #name > 0 then string.sub(name, 1, 48) else ""
			usernameLookups[uid] = cachedLookup
		end
		if cachedLookup ~= "" then
			prof.displayName = cachedLookup
			usernameKnown[uid] = true
		end
		return prof.displayName
	end

	local function makeSummary(prof: RankingEngine.RankingProfile): PlayerSummary
		return {
			userId = prof.userId,
			displayName = prof.displayName,
			rank = rankByUid[prof.userId],
			points = prof.score,
			maxPoints = prof.maxScore,
			racesPlayed = prof.racesPlayed,
			wins = prof.wins,
			deviation = prof.deviation,
		}
	end

	local function rebuildSessionRanks(): { LeaderboardEntry }
		local list: { RankingEngine.RankingProfile } = {}
		for _, prof in pairs(sessionProfiles) do
			table.insert(list, prof)
		end
		table.sort(list, function(a, b)
			if math.abs(a.score - b.score) > 1e-6 then
				return a.score > b.score
			end
			if math.abs(a.maxScore - b.maxScore) > 1e-6 then
				return a.maxScore > b.maxScore
			end
			return a.userId < b.userId
		end)
		table.clear(rankByUid)
		local out: { LeaderboardEntry } = {}
		for i, prof in ipairs(list) do
			rankByUid[prof.userId] = i
			if i <= RankingStoreCore.TOP_N then
				table.insert(out, {
					rank = i,
					userId = prof.userId,
					displayName = usernameFor(prof),
					points = prof.score,
					maxPoints = prof.maxScore,
					racesPlayed = prof.racesPlayed,
					wins = prof.wins,
				})
			end
		end
		return out
	end

	local function fetchProfile(
		userId: number,
		displayName: string?
	): (RankingEngine.RankingProfile, "cloud" | "session")
		local uid = math.floor(userId)
		local ds = getProfileStore()
		if ds ~= nil then
			local key = RankingStoreCore.profileKey(uid)
			local ok, raw = withRetry("GetAsync:" .. key, function()
				return ds:GetAsync(key)
			end)
			if ok then
				local prof = if raw ~= nil
					then RankingEngine.sanitizeProfile(raw, uid, displayName)
					else RankingEngine.createDefaultProfile(uid, displayName)
				if type(displayName) == "string" and #displayName > 0 then
					prof.displayName = string.sub(displayName, 1, 48)
					usernameKnown[uid] = true
				end
				sessionProfiles[uid] = prof
				return prof, "cloud"
			end
		end
		local existing = sessionProfiles[uid]
		if existing ~= nil then
			if type(displayName) == "string" and #displayName > 0 then
				existing.displayName = string.sub(displayName, 1, 48)
				usernameKnown[uid] = true
			end
			return existing, "session"
		end
		local created = RankingEngine.createDefaultProfile(uid, displayName)
		sessionProfiles[uid] = created
		return created, "session"
	end

	local instance: StoreInstance = {
		getProfile = function(
			_self: StoreInstance,
			userId: number,
			displayName: string?
		): (RankingEngine.RankingProfile, "cloud" | "session")
			return fetchProfile(userId, displayName)
		end,

		getCachedSummary = function(_self: StoreInstance, userId: number, displayName: string?): PlayerSummary
			local uid = math.floor(userId)
			local prof = sessionProfiles[uid]
			if prof == nil then
				prof = RankingEngine.createDefaultProfile(uid, displayName)
				sessionProfiles[uid] = prof
			elseif type(displayName) == "string" and #displayName > 0 then
				prof.displayName = string.sub(displayName, 1, 48)
				usernameKnown[uid] = true
			end
			return makeSummary(prof)
		end,

		invalidateLeaderboardCache = function(_self: StoreInstance)
			leaderboardCache = nil
		end,

		getLeaderboard = function(
			_self: StoreInstance,
			requestUserId: number,
			requestDisplayName: string?,
			forceRefresh: boolean?
		): LeaderboardResponse
			local uid = math.floor(requestUserId)
			local nowClk = backend.clock()
			local localProf, _ = fetchProfile(uid, requestDisplayName)

			local allowForce = false
			if forceRefresh == true then
				local last = lastManualRefreshByUid[uid] or -math.huge
				if (nowClk - last) >= RankingStoreCore.MANUAL_REFRESH_COOLDOWN_SEC then
					lastManualRefreshByUid[uid] = nowClk
					allowForce = true
				end
			end

			local cached = leaderboardCache
			if not allowForce and cached ~= nil and (nowClk - cached.fetchedAt) <= RankingStoreCore.CACHE_TTL_SEC then
				return {
					entries = cached.entries,
					localPlayer = makeSummary(localProf),
					storageMode = cached.storageMode,
					updatedAt = nowEpoch(),
				}
			end

			local ods = getLeaderboardStore()
			if ods ~= nil then
				local ok, pages = withRetry("GetSortedAsync", function()
					return ods:GetSortedAsync(false, RankingStoreCore.TOP_N)
				end)
				if ok and pages ~= nil then
					local pageOk, items = pcall(function()
						return pages:GetCurrentPage()
					end)
					if pageOk and type(items) == "table" then
						local entries: { LeaderboardEntry } = {}
						local newRankByUid: { [number]: number } = {}
						for idx, item in ipairs(items) do
							if idx > RankingStoreCore.TOP_N then
								break
							end
							local itemUid = tonumber(item.key)
							local itemVal = tonumber(item.value)
							if itemUid ~= nil and itemVal ~= nil then
								local pUid = math.floor(itemUid)
								local rankNum = #entries + 1
								newRankByUid[pUid] = rankNum
								local cachedProf = sessionProfiles[pUid]
								if cachedProf == nil then
									local loadedProf = fetchProfile(pUid, nil)
									cachedProf = loadedProf
								end
								local pts = RankingStoreCore.decodeLeaderboardScore(itemVal)
								table.insert(entries, {
									rank = rankNum,
									userId = pUid,
									displayName = usernameFor(cachedProf),
									points = pts,
									maxPoints = math.max(pts, cachedProf.maxScore),
									racesPlayed = cachedProf.racesPlayed,
									wins = cachedProf.wins,
								})
							end
						end
						if #entries == 0 then
							-- Fall back to session entries if OrderedDataStore has not received writes yet.
							local sessEntries = rebuildSessionRanks()
							if #sessEntries > 0 then
								leaderboardCache = {
									entries = sessEntries,
									fetchedAt = nowClk,
									storageMode = "session",
								}
								return {
									entries = sessEntries,
									localPlayer = makeSummary(localProf),
									storageMode = "session",
									updatedAt = nowEpoch(),
								}
							end
						end
						rankByUid = newRankByUid
						leaderboardCache = {
							entries = entries,
							fetchedAt = nowClk,
							storageMode = "cloud",
						}
						return {
							entries = entries,
							localPlayer = makeSummary(localProf),
							storageMode = "cloud",
							updatedAt = nowEpoch(),
						}
					end
				end
			end

			local sessEntries = rebuildSessionRanks()
			leaderboardCache = {
				entries = sessEntries,
				fetchedAt = nowClk,
				storageMode = "session",
			}
			return {
				entries = sessEntries,
				localPlayer = makeSummary(localProf),
				storageMode = "session",
				updatedAt = nowEpoch(),
			}
		end,

		commitRace = function(
			_self: StoreInstance,
			participants: { RankingEngine.RaceParticipant },
			isTimeTrial: boolean,
			nowEpochSec: number?
		): CommitRaceResult
			local enriched: { RankingEngine.RaceParticipant } = {}
			local allCloud = true
			for _, p in ipairs(participants) do
				if p.isAI ~= true and p.userId > 0 then
					local prof, mode = fetchProfile(p.userId, p.displayName)
					if mode ~= "cloud" then
						allCloud = false
					end
					table.insert(enriched, {
						userId = p.userId,
						displayName = p.displayName or prof.displayName,
						isAI = false,
						isEliminated = p.isEliminated,
						timeSec = p.timeSec,
						handicap = p.handicap,
						profile = prof,
					})
				end
			end

			local deltas = RankingEngine.computeNewRankings(enriched, isTimeTrial, nowEpochSec or nowEpoch())
			if #deltas == 0 then
				return {
					deltas = {},
					storageMode = if allCloud then "cloud" else "session",
				}
			end

			local ds = getProfileStore()
			local ods = getLeaderboardStore()
			local persistedCloud = allCloud and ds ~= nil and ods ~= nil

			for _, d in ipairs(deltas) do
				sessionProfiles[d.userId] = d.profile
				if ds ~= nil then
					local key = RankingStoreCore.profileKey(d.userId)
					local ok = withRetry("UpdateAsync:" .. key, function()
						return ds:UpdateAsync(key, function(oldRaw: any)
							local merged = d.profile
							if
								type(oldRaw) == "table"
								and type(oldRaw.displayName) == "string"
								and #merged.displayName == 0
							then
								merged.displayName = oldRaw.displayName
							end
							return merged
						end)
					end)
					if not ok then
						persistedCloud = false
					end
				else
					persistedCloud = false
				end
				if ods ~= nil then
					local scaled = RankingStoreCore.encodeLeaderboardScore(d.newPoints)
					local ok = withRetry("SetAsync:" .. tostring(d.userId), function()
						return ods:SetAsync(tostring(d.userId), scaled)
					end)
					if not ok then
						persistedCloud = false
					end
				else
					persistedCloud = false
				end
			end

			rebuildSessionRanks()
			leaderboardCache = nil

			return {
				deltas = deltas,
				storageMode = if persistedCloud then "cloud" else "session",
			}
		end,
	}

	return instance
end

return RankingStoreCore
