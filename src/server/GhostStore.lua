--!strict
-- src/server/GhostStore.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/replay/replay_play.cpp:L68-L104 (STK 1.5); Roblox DataStoreService + OrderedDataStore
-- persistence with automatic session-memory fallback (docs/divergences.md).

local DataStoreService = game:GetService("DataStoreService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local GhostCodec = require(Shared.replay.GhostCodec)
local GhostStoreCore = require(Shared.replay.GhostStoreCore)
local MenuFlow = require(Shared.menu.MenuFlow)

local GhostStore = {}

local core = GhostStoreCore.new({
	getDataStore = function(name: string): GhostStoreCore.DataStoreLike?
		return DataStoreService:GetDataStore(name) :: any
	end,
	getOrderedDataStore = function(name: string): GhostStoreCore.OrderedDataStoreLike?
		return DataStoreService:GetOrderedDataStore(name) :: any
	end,
	clock = os.clock,
	wait = task.wait,
	warnOnce = warn,
})

local runResultRemote: RemoteEvent? = nil

function GhostStore.listForConfig(userId: number, configKey: string): GhostStoreCore.ListResponse
	return core:listForConfig(userId, configKey)
end

function GhostStore.fetchBlob(configKey: string, kind: "pb" | "global", userId: number): GhostStoreCore.GhostRecord?
	return core:fetchBlob(configKey, kind, userId)
end

function GhostStore.submitRunSync(
	userId: number,
	configKey: string,
	meta: GhostCodec.GhostMetadata,
	payload: string
): GhostStoreCore.SubmitResult
	return core:submitRun(userId, configKey, meta, payload)
end

function GhostStore.notifyRunResult(player: Player, result: any): ()
	if runResultRemote ~= nil and player.Parent ~= nil then
		runResultRemote:FireClient(player, result)
	end
end

function GhostStore.submitRunAsync(
	player: Player,
	configKey: string,
	meta: GhostCodec.GhostMetadata,
	payload: string,
	onDone: ((GhostStoreCore.SubmitResult) -> ())?
): ()
	task.spawn(function()
		local res = core:submitRun(player.UserId, configKey, meta, payload)
		GhostStore.notifyRunResult(player, res)
		if onDone ~= nil then
			onDone(res)
		end
	end)
end

function GhostStore.bindRemotes(remotesFolder: Folder): ()
	local existingRf = remotesFolder:FindFirstChild("GhostSync")
	local rf: RemoteFunction = if existingRf and existingRf:IsA("RemoteFunction")
		then existingRf
		else Instance.new("RemoteFunction")
	rf.Name = "GhostSync"
	rf.Parent = remotesFolder

	local existingRe = remotesFolder:FindFirstChild("GhostRunResult")
	local re: RemoteEvent = if existingRe and existingRe:IsA("RemoteEvent")
		then existingRe
		else Instance.new("RemoteEvent")
	re.Name = "GhostRunResult"
	re.Parent = remotesFolder
	runResultRemote = re

	rf.OnServerInvoke = function(player: Player, action: any, payload: any): any
		if type(payload) ~= "table" then
			return nil
		end
		if action == "LIST" then
			local cfg = MenuFlow.sanitizeSessionConfig({
				raceType = "TIME_TRIAL",
				trackId = payload.trackId,
				laps = payload.laps,
				reverse = payload.reverse == true,
			})
			local configKey = GhostStoreCore.makeConfigKey(cfg.trackId, cfg.laps, cfg.reverse)
			return core:listForConfig(player.UserId, configKey)
		elseif action == "FETCH_BLOB" then
			if type(payload.configKey) ~= "string" or #payload.configKey == 0 or #payload.configKey > 80 then
				return nil
			end
			local kind: "pb" | "global" = if payload.kind == "pb" then "pb" else "global"
			local targetUid = if kind == "pb"
				then player.UserId
				elseif type(payload.userId) == "number" then math.floor(payload.userId)
				else player.UserId
			return core:fetchBlob(payload.configKey, kind, targetUid)
		end
		return nil
	end
end

return GhostStore
