--!strict
-- src/client/ClientHighscoreState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original: the player's own best times as the server keeps them (HighscoreStore), shared by the High Scores
-- screen and the race setup screen.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local HighscoreModel = require(Shared.records.HighscoreModel)

local ClientHighscoreState = {}

local records: { HighscoreModel.Record } = {}
local loading = false
local waiting: { () -> () } = {}

function ClientHighscoreState.records(): { HighscoreModel.Record }
	return records
end

function ClientHighscoreState.isLoading(): boolean
	return loading
end

-- Asks the server again; `done` runs once the answer (or a failure, which keeps the old list) is in.
function ClientHighscoreState.refresh(done: () -> ())
	table.insert(waiting, done)
	if loading then
		return
	end
	loading = true
	task.spawn(function()
		local remotes = ReplicatedStorage:WaitForChild("OpenKartRemotes", 10)
		local remote = if remotes then remotes:WaitForChild("HighscoreSync", 10) else nil
		local ok, result = pcall(function(): any
			return if remote and remote:IsA("RemoteFunction") then remote:InvokeServer() else nil
		end)
		loading = false
		if ok and type(result) == "table" then
			local out: { HighscoreModel.Record } = {}
			for _, raw in result :: any do
				local record = HighscoreModel.sanitize(raw)
				if record ~= nil then
					table.insert(out, record)
				end
			end
			records = out
		end
		local callbacks = waiting
		waiting = {}
		for _, callback in callbacks do
			callback()
		end
	end)
end

return ClientHighscoreState
