--!strict
-- src/shared/replay/GhostStoreCore.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/replay/replay_play.cpp:L68-L104 (STK 1.5); Roblox DataStoreService + OrderedDataStore
-- persistence with 5-minute TTL cache and automatic session-memory fallback (docs/divergences.md).

local GhostCodec = require("./GhostCodec")

export type DataStoreLike = {
	GetAsync: (self: DataStoreLike, key: string) -> any,
	SetAsync: (self: DataStoreLike, key: string, value: any) -> any,
}

export type OrderedPagesLike = {
	GetCurrentPage: (self: OrderedPagesLike) -> { { key: string, value: number } },
}

export type OrderedDataStoreLike = {
	GetAsync: (self: OrderedDataStoreLike, key: string) -> any,
	SetAsync: (self: OrderedDataStoreLike, key: string, value: number) -> any,
	GetSortedAsync: (self: OrderedDataStoreLike, isAscending: boolean, pageSize: number) -> OrderedPagesLike,
}

export type Backend = {
	getDataStore: (name: string) -> DataStoreLike?,
	getOrderedDataStore: (name: string) -> OrderedDataStoreLike?,
	clock: () -> number,
	wait: (sec: number) -> (),
	warnOnce: ((msg: string) -> ())?,
}

export type GhostRecord = {
	meta: GhostCodec.GhostMetadata,
	payload: string,
}

export type GlobalGhostEntry = {
	rank: number,
	userId: number,
	displayName: string,
	kartId: string,
	totalTimeMs: number,
	bestLapMs: number,
}

export type ListResponse = {
	configKey: string,
	personalBest: GhostCodec.GhostMetadata?,
	globalTop10: { GlobalGhostEntry },
	persisted: boolean,
}

export type SubmitResult = {
	isNewPB: boolean,
	prevPbMs: number?,
	isNewTop10: boolean,
	globalRank: number?,
	persisted: boolean,
	storageMode: "cloud" | "session",
	totalTimeMs: number,
	bestLapMs: number,
}

export type StoreInstance = {
	listForConfig: (self: StoreInstance, userId: number, configKey: string) -> ListResponse,
	fetchBlob: (self: StoreInstance, configKey: string, kind: "pb" | "global", userId: number) -> GhostRecord?,
	submitRun: (
		self: StoreInstance,
		userId: number,
		configKey: string,
		meta: GhostCodec.GhostMetadata,
		payload: string
	) -> SubmitResult,
	invalidateConfigCache: (self: StoreInstance, configKey: string) -> (),
}

local GhostStoreCore = {}

GhostStoreCore.PB_STORE_NAME = "OpenKartGhostsPB_v1"
GhostStoreCore.GLOBAL_BLOB_STORE_NAME = "OpenKartGhostsGlobal_v1"
GhostStoreCore.GLOBAL_TOP_N = 10
GhostStoreCore.CACHE_TTL_SEC = 300.0

local RETRY_DELAYS = { 0.35, 0.85 }

function GhostStoreCore.makeConfigKey(trackId: string, laps: number, reverse: boolean): string
	return string.format("%s_%dl_%s", trackId, laps, if reverse then "rev" else "fwd")
end

function GhostStoreCore.pbKey(userId: number, configKey: string): string
	return string.format("PB_%d_%s", math.floor(userId), configKey)
end

function GhostStoreCore.globalBlobKey(configKey: string, userId: number): string
	return string.format("GhostBlob_%s_%d", configKey, math.floor(userId))
end

function GhostStoreCore.orderedStoreName(configKey: string): string
	local raw = "GhostTimes_" .. configKey
	if #raw <= 50 then
		return raw
	end
	local hash = 5381
	for i = 1, #raw do
		hash = (hash * 33 + string.byte(raw, i)) % 0x100000000
	end
	return string.sub(raw, 1, 41) .. "_" .. string.format("%08x", hash)
end

local function sanitizeRecord(raw: any): GhostRecord?
	if type(raw) ~= "table" then
		return nil
	end
	local meta = GhostCodec.sanitizeMetadata(raw.meta)
	if meta == nil or type(raw.payload) ~= "string" or #raw.payload == 0 then
		return nil
	end
	return {
		meta = meta,
		payload = raw.payload,
	}
end

function GhostStoreCore.new(backend: Backend): StoreInstance
	local pbStoreCache: DataStoreLike? = nil
	local globalBlobStoreCache: DataStoreLike? = nil
	local orderedStores: { [string]: OrderedDataStoreLike } = {}
	local warnedOnce = false

	-- Session fallback storage (always populated so offline Studio or outages stay seamless)
	local sessionPBs: { [string]: GhostRecord } = {}
	local sessionGlobalBlobs: { [string]: GhostRecord } = {}
	local sessionGlobalTimes: { [string]: { [number]: number } } = {}

	-- TTL caches
	local top10Cache: { [string]: { entries: { GlobalGhostEntry }, fetchedAt: number } } = {}
	local blobCache: { [string]: { record: GhostRecord, fetchedAt: number } } = {}

	local function logWarnOnce(msg: string)
		if not warnedOnce then
			warnedOnce = true
			if backend.warnOnce ~= nil then
				backend.warnOnce(msg)
			end
		end
	end

	local function withRetry<T>(opName: string, fn: () -> T): (boolean, T?)
		local attempts = #RETRY_DELAYS + 1
		for attempt = 1, attempts do
			local ok, res = pcall(fn)
			if ok then
				return true, res
			end
			if attempt < attempts then
				backend.wait(RETRY_DELAYS[attempt])
			else
				logWarnOnce(
					string.format(
						"[GhostStore] DataStore %s unavailable; using session fallback (%s)",
						opName,
						tostring(res)
					)
				)
			end
		end
		return false, nil
	end

	local function getPbStore(): DataStoreLike?
		if pbStoreCache ~= nil then
			return pbStoreCache
		end
		local ok, ds = pcall(backend.getDataStore, GhostStoreCore.PB_STORE_NAME)
		if ok and ds ~= nil then
			pbStoreCache = ds
			return ds
		end
		return nil
	end

	local function getGlobalBlobStore(): DataStoreLike?
		if globalBlobStoreCache ~= nil then
			return globalBlobStoreCache
		end
		local ok, ds = pcall(backend.getDataStore, GhostStoreCore.GLOBAL_BLOB_STORE_NAME)
		if ok and ds ~= nil then
			globalBlobStoreCache = ds
			return ds
		end
		return nil
	end

	local function getOrderedStore(configKey: string): OrderedDataStoreLike?
		local name = GhostStoreCore.orderedStoreName(configKey)
		if orderedStores[name] ~= nil then
			return orderedStores[name]
		end
		local ok, ods = pcall(backend.getOrderedDataStore, name)
		if ok and ods ~= nil then
			orderedStores[name] = ods
			return ods
		end
		return nil
	end

	local function cacheBlob(cacheKey: string, rec: GhostRecord)
		blobCache[cacheKey] = {
			record = rec,
			fetchedAt = backend.clock(),
		}
	end

	local function getCachedBlob(cacheKey: string): GhostRecord?
		local hit = blobCache[cacheKey]
		if hit ~= nil and (backend.clock() - hit.fetchedAt) <= GhostStoreCore.CACHE_TTL_SEC then
			return hit.record
		end
		return nil
	end

	local function fetchBlobInternal(configKey: string, kind: "pb" | "global", userId: number): (GhostRecord?, boolean)
		local key = if kind == "pb"
			then GhostStoreCore.pbKey(userId, configKey)
			else GhostStoreCore.globalBlobKey(configKey, userId)
		local cached = getCachedBlob(key)
		if cached ~= nil then
			local cloudAvail = (if kind == "pb" then getPbStore() else getGlobalBlobStore()) ~= nil
			return cached, cloudAvail
		end

		local ds = if kind == "pb" then getPbStore() else getGlobalBlobStore()
		if ds ~= nil then
			local ok, raw = withRetry("GetAsync:" .. key, function()
				return ds:GetAsync(key)
			end)
			if ok then
				local rec = sanitizeRecord(raw)
				if rec ~= nil then
					cacheBlob(key, rec)
					if kind == "pb" then
						sessionPBs[key] = rec
					else
						sessionGlobalBlobs[key] = rec
					end
					return rec, true
				end
				local sess = if kind == "pb" then sessionPBs[key] else sessionGlobalBlobs[key]
				return sess, true
			end
		end

		local sess = if kind == "pb" then sessionPBs[key] else sessionGlobalBlobs[key]
		return sess, false
	end

	local function buildSessionTop10(configKey: string): { GlobalGhostEntry }
		local map = sessionGlobalTimes[configKey]
		if map == nil then
			return {}
		end
		local list: { { uid: number, ms: number } } = {}
		for uid, ms in map do
			table.insert(list, { uid = uid, ms = ms })
		end
		table.sort(list, function(a, b)
			if a.ms ~= b.ms then
				return a.ms < b.ms
			end
			return a.uid < b.uid
		end)
		local out: { GlobalGhostEntry } = {}
		for i = 1, math.min(#list, GhostStoreCore.GLOBAL_TOP_N) do
			local uid = list[i].uid
			local blob = sessionGlobalBlobs[GhostStoreCore.globalBlobKey(configKey, uid)]
			table.insert(out, {
				rank = i,
				userId = uid,
				displayName = if blob ~= nil then blob.meta.displayName else ("Player " .. tostring(uid)),
				kartId = if blob ~= nil then blob.meta.kartId else "tux",
				totalTimeMs = list[i].ms,
				bestLapMs = if blob ~= nil then blob.meta.bestLapMs else list[i].ms,
			})
		end
		return out
	end

	local function fetchTop10(configKey: string): ({ GlobalGhostEntry }, boolean)
		local cached = top10Cache[configKey]
		if cached ~= nil and (backend.clock() - cached.fetchedAt) <= GhostStoreCore.CACHE_TTL_SEC then
			return cached.entries, getOrderedStore(configKey) ~= nil
		end

		local ods = getOrderedStore(configKey)
		if ods ~= nil then
			local ok, pages = withRetry("GetSortedAsync:" .. configKey, function()
				return ods:GetSortedAsync(true, GhostStoreCore.GLOBAL_TOP_N)
			end)
			if ok and pages ~= nil then
				local pageOk, items = pcall(function()
					return pages:GetCurrentPage()
				end)
				if pageOk and type(items) == "table" then
					local out: { GlobalGhostEntry } = {}
					for idx, item in ipairs(items) do
						if idx > GhostStoreCore.GLOBAL_TOP_N then
							break
						end
						local uid = tonumber(item.key)
						local ms = tonumber(item.value)
						if uid ~= nil and ms ~= nil and ms > 0 then
							local blob = fetchBlobInternal(configKey, "global", uid)
							table.insert(out, {
								rank = #out + 1,
								userId = math.floor(uid),
								displayName = if blob ~= nil
									then blob.meta.displayName
									else ("Player " .. tostring(math.floor(uid))),
								kartId = if blob ~= nil then blob.meta.kartId else "tux",
								totalTimeMs = math.round(ms),
								bestLapMs = if blob ~= nil then blob.meta.bestLapMs else math.round(ms),
							})
						end
					end
					-- Merge any newer session-only records not yet in cloud
					local sessTop = buildSessionTop10(configKey)
					if #out == 0 and #sessTop > 0 then
						out = sessTop
					end
					top10Cache[configKey] = { entries = out, fetchedAt = backend.clock() }
					return out, true
				end
			end
		end

		local sessOut = buildSessionTop10(configKey)
		top10Cache[configKey] = { entries = sessOut, fetchedAt = backend.clock() }
		return sessOut, false
	end

	local instance: StoreInstance = {
		listForConfig = function(_self: StoreInstance, userId: number, configKey: string): ListResponse
			local pbRec, pbCloud = fetchBlobInternal(configKey, "pb", userId)
			local top10, topCloud = fetchTop10(configKey)
			return {
				configKey = configKey,
				personalBest = if pbRec ~= nil then pbRec.meta else nil,
				globalTop10 = top10,
				persisted = pbCloud and topCloud,
			}
		end,

		fetchBlob = function(
			_self: StoreInstance,
			configKey: string,
			kind: "pb" | "global",
			userId: number
		): GhostRecord?
			local rec = fetchBlobInternal(configKey, kind, userId)
			return rec
		end,

		submitRun = function(
			_self: StoreInstance,
			userId: number,
			configKey: string,
			meta: GhostCodec.GhostMetadata,
			payload: string
		): SubmitResult
			local record: GhostRecord = { meta = meta, payload = payload }
			local pbKey = GhostStoreCore.pbKey(userId, configKey)
			local existingPb, pbCloud = fetchBlobInternal(configKey, "pb", userId)
			local prevPbMs = if existingPb ~= nil then existingPb.meta.totalTimeMs else nil
			local isNewPB = (prevPbMs == nil) or (meta.totalTimeMs < prevPbMs)

			local persisted = pbCloud
			if isNewPB then
				sessionPBs[pbKey] = record
				cacheBlob(pbKey, record)
				local ds = getPbStore()
				if ds ~= nil then
					local ok = withRetry("SetPB:" .. pbKey, function()
						ds:SetAsync(pbKey, record)
						return true
					end)
					persisted = persisted and ok
				else
					persisted = false
				end
			end

			-- Check Global Top 10 eligibility
			local top10, topCloud = fetchTop10(configKey)
			persisted = persisted and topCloud
			local existingGlobalIdx: number? = nil
			for idx, entry in ipairs(top10) do
				if entry.userId == userId then
					existingGlobalIdx = idx
					break
				end
			end
			local tenthMs = if #top10 >= GhostStoreCore.GLOBAL_TOP_N
				then top10[GhostStoreCore.GLOBAL_TOP_N].totalTimeMs
				else math.huge

			local qualifiesForTop10 = (#top10 < GhostStoreCore.GLOBAL_TOP_N)
				or (meta.totalTimeMs < tenthMs)
				or (existingGlobalIdx ~= nil and meta.totalTimeMs < top10[existingGlobalIdx].totalTimeMs)

			local isNewTop10 = false
			local globalRank: number? = nil

			if qualifiesForTop10 then
				-- Only overwrite player's global ghost if this run beats their existing global entry (or they have none)
				local shouldUpdateGlobal = (existingGlobalIdx == nil)
					or (meta.totalTimeMs < top10[existingGlobalIdx].totalTimeMs)
				if shouldUpdateGlobal then
					local gKey = GhostStoreCore.globalBlobKey(configKey, userId)
					sessionGlobalBlobs[gKey] = record
					cacheBlob(gKey, record)
					if sessionGlobalTimes[configKey] == nil then
						sessionGlobalTimes[configKey] = {}
					end
					sessionGlobalTimes[configKey][userId] = meta.totalTimeMs

					local gds = getGlobalBlobStore()
					local ods = getOrderedStore(configKey)
					if gds ~= nil and ods ~= nil then
						local okBlob = withRetry("SetGlobalBlob:" .. gKey, function()
							gds:SetAsync(gKey, record)
							return true
						end)
						local okTime = withRetry("SetGlobalTime:" .. gKey, function()
							ods:SetAsync(tostring(userId), math.max(1, math.round(meta.totalTimeMs)))
							return true
						end)
						persisted = persisted and okBlob and okTime
					else
						persisted = false
					end

					-- Refresh in-memory Top 10 list deterministically
					local updatedList: { GlobalGhostEntry } = {}
					for _, e in ipairs(top10) do
						if e.userId ~= userId then
							table.insert(updatedList, e)
						end
					end
					table.insert(updatedList, {
						rank = 0,
						userId = userId,
						displayName = meta.displayName,
						kartId = meta.kartId,
						totalTimeMs = meta.totalTimeMs,
						bestLapMs = meta.bestLapMs,
					})
					table.sort(updatedList, function(a, b)
						if a.totalTimeMs ~= b.totalTimeMs then
							return a.totalTimeMs < b.totalTimeMs
						end
						return a.userId < b.userId
					end)
					local trimmed: { GlobalGhostEntry } = {}
					for i = 1, math.min(#updatedList, GhostStoreCore.GLOBAL_TOP_N) do
						local e = updatedList[i]
						e.rank = i
						table.insert(trimmed, e)
						if e.userId == userId then
							globalRank = i
						end
					end
					top10Cache[configKey] = { entries = trimmed, fetchedAt = backend.clock() }
					isNewTop10 = globalRank ~= nil
				end
			end

			return {
				isNewPB = isNewPB,
				prevPbMs = prevPbMs,
				isNewTop10 = isNewTop10,
				globalRank = globalRank,
				persisted = persisted,
				storageMode = if persisted then "cloud" else "session",
				totalTimeMs = meta.totalTimeMs,
				bestLapMs = meta.bestLapMs,
			}
		end,

		invalidateConfigCache = function(_self: StoreInstance, configKey: string): ()
			top10Cache[configKey] = nil
		end,
	}

	return instance
end

return table.freeze(GhostStoreCore)
