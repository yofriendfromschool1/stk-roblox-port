--!strict
-- src/client/ClientRankingState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original client cache (no STK counterpart) for live player rankings,
-- global Top 50 leaderboard fetches, and post-race ranking deltas.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local HudState = require("./HudState")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local RankingStoreCore = require(Shared.ranking.RankingStoreCore)

export type PlayerSummary = RankingStoreCore.PlayerSummary
export type LeaderboardResponse = RankingStoreCore.LeaderboardResponse

export type RacePlayerDelta = {
	userId: number,
	displayName: string,
	oldPoints: number,
	newPoints: number,
	delta: number,
	rank: number?,
	eliminated: boolean?,
}

export type RaceRankingResult = {
	ranked: boolean,
	reason: string?,
	reasonText: string?,
	storageMode: ("cloud" | "session")?,
	results: { [number]: RacePlayerDelta },
}

local ClientRankingState = {}

local profilesByUid: { [number]: PlayerSummary } = {}
local lastRaceResult: RaceRankingResult? = nil
local listeners: { () -> () } = {}

local function localUserId(): number
	local p = Players.LocalPlayer
	if p == nil then
		return 1
	end
	return if p.UserId ~= 0 then p.UserId else 1
end

local function notify()
	HudState.setPlayerRankings(profilesByUid)
	for _, cb in ipairs(table.clone(listeners)) do
		cb()
	end
end

local function normalizeUidMap<T>(raw: any): { [number]: T }
	local out: { [number]: T } = {}
	if type(raw) == "table" then
		for k, v in pairs(raw) do
			local uid = tonumber(k)
			if uid ~= nil then
				out[math.floor(uid)] = v
			end
		end
	end
	return out
end

task.spawn(function()
	local remotes = ReplicatedStorage:WaitForChild("OpenKartRemotes", 15)
	if remotes == nil then
		return
	end
	local updateEv = remotes:WaitForChild("RankingUpdate", 15)
	if updateEv ~= nil and updateEv:IsA("RemoteEvent") then
		updateEv.OnClientEvent:Connect(function(msg: any)
			if type(msg) ~= "table" then
				return
			end
			if msg.type == "PLAYER_PROFILES" then
				local incoming = normalizeUidMap(msg.profiles) :: { [number]: PlayerSummary }
				for uid, sum in pairs(incoming) do
					profilesByUid[uid] = sum
				end
				notify()
			elseif msg.type == "RACE_RESULT" then
				local normalized: RaceRankingResult = {
					ranked = msg.ranked == true,
					reason = if type(msg.reason) == "string" then msg.reason else nil,
					reasonText = if type(msg.reasonText) == "string" then msg.reasonText else nil,
					storageMode = msg.storageMode,
					results = normalizeUidMap(msg.results),
				}
				lastRaceResult = normalized
				HudState.setRankingRaceResult(normalized)
				notify()
			elseif msg.type == "RACE_RESULT_CLEAR" then
				lastRaceResult = nil
				HudState.setRankingRaceResult(nil)
				notify()
			end
		end)
	end
end)

function ClientRankingState.getProfile(userId: number): PlayerSummary?
	return profilesByUid[math.floor(userId)]
end

function ClientRankingState.getLocalProfile(): PlayerSummary?
	return profilesByUid[localUserId()]
end

function ClientRankingState.getAllProfiles(): { [number]: PlayerSummary }
	return profilesByUid
end

function ClientRankingState.getLastRaceResult(): RaceRankingResult?
	return lastRaceResult
end

function ClientRankingState.fetchLeaderboard(forceRefresh: boolean?): LeaderboardResponse?
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
		or ReplicatedStorage:WaitForChild("OpenKartRemotes", 10)
	if remotes == nil then
		return nil
	end
	local rf = remotes:FindFirstChild("RankingSync") or remotes:WaitForChild("RankingSync", 10)
	if rf == nil or not rf:IsA("RemoteFunction") then
		return nil
	end
	local ok, res = pcall(function()
		return rf:InvokeServer("GET_LEADERBOARD", { forceRefresh = forceRefresh == true })
	end)
	if not ok or type(res) ~= "table" then
		return nil
	end
	local resp = res :: LeaderboardResponse
	if type(resp.localPlayer) == "table" then
		profilesByUid[resp.localPlayer.userId] = resp.localPlayer
	end
	if type(resp.entries) == "table" then
		for _, entry in ipairs(resp.entries) do
			local existing = profilesByUid[entry.userId]
			profilesByUid[entry.userId] = {
				userId = entry.userId,
				displayName = entry.displayName,
				rank = entry.rank,
				points = entry.points,
				maxPoints = entry.maxPoints,
				racesPlayed = entry.racesPlayed,
				wins = entry.wins,
				deviation = if existing ~= nil then existing.deviation else 1000.0,
			}
		end
	end
	notify()
	return resp
end

function ClientRankingState.requestLocalSummary(): PlayerSummary?
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
		or ReplicatedStorage:WaitForChild("OpenKartRemotes", 10)
	if remotes == nil then
		return nil
	end
	local rf = remotes:FindFirstChild("RankingSync") or remotes:WaitForChild("RankingSync", 10)
	if rf == nil or not rf:IsA("RemoteFunction") then
		return nil
	end
	local ok, res = pcall(function()
		return rf:InvokeServer("GET_PLAYER_SUMMARY")
	end)
	if ok and type(res) == "table" then
		local sum = res :: PlayerSummary
		profilesByUid[sum.userId] = sum
		notify()
		return sum
	end
	return nil
end

function ClientRankingState.onChanged(cb: () -> ()): () -> ()
	table.insert(listeners, cb)
	return function()
		local idx = table.find(listeners, cb)
		if idx ~= nil then
			table.remove(listeners, idx)
		end
	end
end

return ClientRankingState
