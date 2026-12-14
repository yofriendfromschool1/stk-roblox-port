--!strict
-- src/server/HighscoreStore.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Each player's own best times (STK's local highscore file, highscore_manager.cpp) in a DataStore with a
-- session-only fallback. The server is the only writer: clients can only read their own table.

local DataStoreService = game:GetService("DataStoreService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local HighscoreModel = require(Shared.records.HighscoreModel)

local STORE_NAME = "OpenKartHighscores_v1"
local REMOTE_NAME = "HighscoreSync"

local HighscoreStore = {}

local cache: { [number]: HighscoreModel.Profile } = {}
local loaded: { [number]: boolean } = {} -- the stored table has been read into the cache
local store: DataStore? = nil

local function keyFor(userId: number): string
	return "User_" .. tostring(userId)
end

local function getStore(): DataStore?
	if store ~= nil then
		return store
	end
	local ok, ds = pcall(function()
		return DataStoreService:GetDataStore(STORE_NAME)
	end)
	if ok and ds ~= nil then
		store = ds
	end
	return store
end

-- May yield on first use for a player.
local function profileFor(userId: number): HighscoreModel.Profile
	local mine = cache[userId] or {}
	cache[userId] = mine
	if not loaded[userId] then
		local ds = getStore()
		if ds ~= nil then
			local ok, raw = pcall(function()
				return ds:GetAsync(keyFor(userId))
			end)
			if ok then
				loaded[userId] = true
				cache[userId] = HighscoreModel.merge(raw, cache[userId])
			end
		end
	end
	return cache[userId]
end

-- Records a finished run. Never yields: it is called from inside the simulation step.
function HighscoreStore.submit(userId: number, record: HighscoreModel.Record)
	task.spawn(function()
		if not HighscoreModel.submit(profileFor(userId), record) then
			return
		end
		local ds = getStore()
		if ds ~= nil then
			local ok, err = pcall(function()
				ds:UpdateAsync(keyFor(userId), function(old: any)
					return HighscoreModel.merge(old, cache[userId]), { userId }
				end)
			end)
			if not ok then
				warn(string.format("[Highscores] save failed for %d: %s", userId, tostring(err)))
			end
		end
	end)
end

function HighscoreStore.list(userId: number): { HighscoreModel.Record }
	local out: { HighscoreModel.Record } = {}
	for _, record in profileFor(userId) do
		table.insert(out, record)
	end
	return out
end

function HighscoreStore.bindRemotes(remotesFolder: Folder)
	local existing = remotesFolder:FindFirstChild(REMOTE_NAME)
	local remote: RemoteFunction = if existing and existing:IsA("RemoteFunction")
		then existing
		else Instance.new("RemoteFunction")
	remote.Name = REMOTE_NAME
	remote.Parent = remotesFolder
	remote.OnServerInvoke = function(player: Player): any
		return HighscoreStore.list(player.UserId)
	end
end

game:GetService("Players").PlayerRemoving:Connect(function(player: Player)
	-- Reads are cached per visit; drop them so a rejoin sees what other servers wrote.
	task.delay(30, function()
		if game:GetService("Players"):GetPlayerByUserId(player.UserId) == nil then
			cache[player.UserId] = nil
			loaded[player.UserId] = nil
		end
	end)
end)

return HighscoreStore
