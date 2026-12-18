--!strict
-- src/client/menu/online/OnlineNet.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original glue (no STK counterpart): thin wrapper around the LobbyCommand / LobbyState remotes
-- so the online screens never touch ReplicatedStorage directly.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local OnlineNet = {}

-- Same mapping as the server's getLobbyUserId (GreyboxKartServer): a Studio test user with id 0 is 1.
function OnlineNet.localUserId(): number
	local id = Players.LocalPlayer.UserId
	return if id ~= 0 then id else 1
end

function OnlineNet.serverNow(): number
	return Workspace:GetServerTimeNow()
end

function OnlineNet.fire(cmd: string, payload: any?)
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local ev = if remotes then remotes:FindFirstChild("LobbyCommand") else nil
	if ev ~= nil and ev:IsA("RemoteEvent") then
		ev:FireServer(cmd, payload)
	end
end

-- Calls `onMessage` for every LobbyState message; returns a disconnect function. The remote may not
-- exist yet when the menu loads, so the connection is made in the background.
function OnlineNet.listen(onMessage: (any) -> ()): () -> ()
	local connection: RBXScriptConnection? = nil
	local cancelled = false
	task.spawn(function()
		local remotes = ReplicatedStorage:WaitForChild("OpenKartRemotes", 15)
		if remotes == nil or cancelled then
			return
		end
		local ev = remotes:WaitForChild("LobbyState", 15)
		if ev ~= nil and ev:IsA("RemoteEvent") and not cancelled then
			connection = ev.OnClientEvent:Connect(function(msg: any)
				if type(msg) == "table" then
					onMessage(msg)
				end
			end)
			OnlineNet.fire("REQUEST_LOBBY_STATE")
		end
	end)
	return function()
		cancelled = true
		if connection ~= nil then
			connection:Disconnect()
			connection = nil
		end
	end
end

local REASON_TEXT: { [string]: string } = {
	WRONG_PASSWORD = "Wrong password.",
	SERVER_FULL = "This server is full.",
	LOBBY_FULL = "This server is full.",
	LOBBY_NOT_FOUND = "This server no longer exists.",
	LOCKED = "A race is already starting.",
	NOT_HOST = "Only the host can do that.",
	CANNOT_KICK_SELF = "You cannot kick yourself.",
	NOT_IN_LOBBY = "That player is no longer in the lobby.",
	PLAYERS_NOT_READY = "All players must be ready first.",
	ALREADY_STARTED = "The race has already started.",
	NO_PLAYERS = "No players in the room.",
	MEMORYSTORE_UNAVAILABLE = "The server list is unavailable right now.",
	MEMORYSTORE_READ_FAILED = "Could not load the server list.",
	TELEPORT_FAILED = "Could not teleport to that server.",
}

function OnlineNet.reasonText(reason: any): string
	if type(reason) ~= "string" then
		return "Something went wrong."
	end
	return REASON_TEXT[reason] or reason
end

return OnlineNet
