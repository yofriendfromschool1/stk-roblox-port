--!strict
-- src/server/ServerNameFilter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original (no STK counterpart): Roblox Community Standards require that text typed by one
-- player and shown to others goes through TextService filtering. STK lets hosts type any server name
-- (create_server_screen.cpp:L299); OpenKart filters it first (docs/divergences.md "Filtered server names").

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TextService = game:GetService("TextService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local OnlineLayoutMath = require(Shared.ui.OnlineLayoutMath)

local ServerNameFilter = {}

-- Returns (name, wasFiltered). Invalid or unfilterable input falls back to "<DisplayName>'s Server",
-- so an unfiltered custom string is never stored, listed or broadcast.
function ServerNameFilter.filterServerName(player: Player, raw: any): (string, boolean)
	local fallback = OnlineLayoutMath.defaultServerName(player.DisplayName)
	local valid = OnlineLayoutMath.validateServerName(raw)
	if not valid then
		return fallback, false
	end
	local trimmed = OnlineLayoutMath.trimName(raw :: string)
	local ok, result = pcall(function(): string
		local filtered = TextService:FilterStringAsync(trimmed, player.UserId, Enum.TextFilterContext.PublicChat)
		return filtered:GetNonChatStringForBroadcastAsync()
	end)
	if not ok or type(result) ~= "string" or #result == 0 then
		return fallback, false
	end
	return string.sub(result, 1, OnlineLayoutMath.NAME_MAX), true
end

return table.freeze(ServerNameFilter)
