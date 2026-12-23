--!strict
-- src/server/PingReporter.server.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from src/network/stk_host.cpp (peer pings) and NetworkingLobby::updatePlayerPings
-- (networking_lobby.cpp): every player's ping for the lobby's player list. A client can only measure its own, so the server
-- publishes them as a Player attribute (src/shared/net/LobbyPing.lua).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LobbyPing = require(ReplicatedStorage:WaitForChild("Shared").net.LobbyPing)

while true do
	for _, player in Players:GetPlayers() do
		local ms = LobbyPing.toMs(player:GetNetworkPing())
		if LobbyPing.worthSending(player:GetAttribute(LobbyPing.ATTRIBUTE), ms) then
			player:SetAttribute(LobbyPing.ATTRIBUTE, ms)
		end
	end
	task.wait(LobbyPing.INTERVAL_SEC)
end
