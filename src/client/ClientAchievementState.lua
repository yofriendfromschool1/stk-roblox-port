--!strict
-- src/client/ClientAchievementState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client cache of the server's achievement snapshot. Read-only: the server owns every unlock.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AchievementViewModel = require(Shared.achievements.AchievementViewModel)

local ClientAchievementState = {}

local snapshot: AchievementViewModel.Snapshot = { ready = false }
local listeners: { (AchievementViewModel.Snapshot) -> () } = {}
local toastListeners: { (payload: { [string]: any }) -> () } = {}
local started = false
local fetching = false

local function remotes(): Instance?
	return ReplicatedStorage:FindFirstChild("OpenKartRemotes") or ReplicatedStorage:WaitForChild("OpenKartRemotes", 15)
end

local function notify()
	for _, cb in listeners do
		task.spawn(cb, snapshot)
	end
end

function ClientAchievementState.getSnapshot(): AchievementViewModel.Snapshot
	return snapshot
end

function ClientAchievementState.onChanged(cb: (AchievementViewModel.Snapshot) -> ())
	table.insert(listeners, cb)
end

function ClientAchievementState.onUnlocked(cb: (payload: { [string]: any }) -> ())
	table.insert(toastListeners, cb)
end

-- Ask the server for a fresh snapshot (retries once while the server is still loading the DataStore profile).
function ClientAchievementState.refresh()
	if fetching then
		return
	end
	fetching = true
	task.spawn(function()
		local folder = remotes()
		local rf = if folder ~= nil then folder:WaitForChild("AchievementSync", 10) else nil
		if rf ~= nil and rf:IsA("RemoteFunction") then
			for _ = 1, 4 do
				local ok, res = pcall(function()
					return rf:InvokeServer()
				end)
				if ok and type(res) == "table" and res.ready == true then
					snapshot = res
					notify()
					break
				end
				task.wait(1.5)
			end
		end
		fetching = false
	end)
end

function ClientAchievementState.init()
	if started then
		return
	end
	started = true
	task.spawn(function()
		local folder = remotes()
		if folder == nil then
			return
		end
		local ev = folder:WaitForChild("AchievementUnlocked", 15)
		if ev ~= nil and ev:IsA("RemoteEvent") then
			ev.OnClientEvent:Connect(function(payload: any)
				if type(payload) ~= "table" then
					return
				end
				for _, cb in toastListeners do
					task.spawn(cb, payload)
				end
				ClientAchievementState.refresh()
			end)
		end
		ClientAchievementState.refresh()
	end)
end

return ClientAchievementState
