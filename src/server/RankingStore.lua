--!strict
-- src/server/RankingStore.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from src/network/protocols/server_lobby.cpp:L3581-L3615 (STK 1.5);
-- Roblox DataStoreService + OrderedDataStore adapter for RankingStoreCore (docs/divergences.md).

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RankingEngine = require(Shared.ranking.RankingEngine)
local RankingStoreCore = require(Shared.ranking.RankingStoreCore)

local RankingStore = {}

local core = RankingStoreCore.new({
	getDataStore = function(name: string): RankingStoreCore.DataStoreLike?
		return DataStoreService:GetDataStore(name) :: any
	end,
	getOrderedDataStore = function(name: string): RankingStoreCore.OrderedDataStoreLike?
		return DataStoreService:GetOrderedDataStore(name) :: any
	end,
	clock = os.clock,
	epochTime = os.time,
	wait = task.wait,
	warnOnce = warn,
	resolveName = function(userId: number): string?
		return Players:GetNameFromUserIdAsync(userId)
	end,
})

local rankingUpdateRemote: RemoteEvent? = nil

local function normalizeUserId(player: Player): number
	return if player.UserId ~= 0 then player.UserId else 1
end

local function playerDisplayName(player: Player): string
	return player.Name
end

function RankingStore.getCachedSummary(userId: number, displayName: string?): RankingStoreCore.PlayerSummary
	return core:getCachedSummary(userId, displayName)
end

function RankingStore.getAllConnectedSummaries(): { [number]: RankingStoreCore.PlayerSummary }
	local out: { [number]: RankingStoreCore.PlayerSummary } = {}
	for _, p in ipairs(Players:GetPlayers()) do
		local uid = normalizeUserId(p)
		out[uid] = core:getCachedSummary(uid, playerDisplayName(p))
	end
	return out
end

function RankingStore.broadcastProfiles(
	targetPlayer: Player?,
	extraSummaries: { [number]: RankingStoreCore.PlayerSummary }?
): ()
	if rankingUpdateRemote == nil then
		return
	end
	local profiles = RankingStore.getAllConnectedSummaries()
	if extraSummaries ~= nil then
		for uid, summary in pairs(extraSummaries) do
			profiles[uid] = summary
		end
	end
	local payload = {
		type = "PLAYER_PROFILES",
		profiles = profiles,
	}
	if targetPlayer ~= nil then
		if targetPlayer.Parent ~= nil then
			rankingUpdateRemote:FireClient(targetPlayer, payload)
		end
	else
		rankingUpdateRemote:FireAllClients(payload)
	end
end

function RankingStore.broadcastRaceResult(resultPayload: { [string]: any }): ()
	if rankingUpdateRemote == nil then
		return
	end
	rankingUpdateRemote:FireAllClients(resultPayload)
end

function RankingStore.loadPlayerAsync(player: Player, onLoaded: ((RankingStoreCore.PlayerSummary) -> ())?): ()
	local uid = normalizeUserId(player)
	local name = playerDisplayName(player)
	task.spawn(function()
		core:getProfile(uid, name)
		local summary = core:getCachedSummary(uid, name)
		RankingStore.broadcastProfiles(nil)
		if onLoaded ~= nil then
			onLoaded(summary)
		end
	end)
end

function RankingStore.commitRace(
	participants: { RankingEngine.RaceParticipant },
	isTimeTrial: boolean
): RankingStoreCore.CommitRaceResult
	return core:commitRace(participants, isTimeTrial, os.time())
end

function RankingStore.getLeaderboard(
	userId: number,
	displayName: string?,
	forceRefresh: boolean?
): RankingStoreCore.LeaderboardResponse
	return core:getLeaderboard(userId, displayName, forceRefresh)
end

function RankingStore.bindRemotes(remotesFolder: Folder): ()
	local existingRf = remotesFolder:FindFirstChild("RankingSync")
	local rf: RemoteFunction = if existingRf and existingRf:IsA("RemoteFunction")
		then existingRf
		else Instance.new("RemoteFunction")
	rf.Name = "RankingSync"
	rf.Parent = remotesFolder

	local existingRe = remotesFolder:FindFirstChild("RankingUpdate")
	local re: RemoteEvent = if existingRe and existingRe:IsA("RemoteEvent")
		then existingRe
		else Instance.new("RemoteEvent")
	re.Name = "RankingUpdate"
	re.Parent = remotesFolder
	rankingUpdateRemote = re

	rf.OnServerInvoke = function(player: Player, action: any, payload: any): any
		local uid = normalizeUserId(player)
		local name = playerDisplayName(player)
		if action == "GET_LEADERBOARD" then
			local force = type(payload) == "table" and payload.forceRefresh == true
			return core:getLeaderboard(uid, name, force)
		elseif action == "GET_PLAYER_SUMMARY" then
			core:getProfile(uid, name)
			local summary = core:getCachedSummary(uid, name)
			RankingStore.broadcastProfiles(player)
			return summary
		end
		return nil
	end
end

return RankingStore
