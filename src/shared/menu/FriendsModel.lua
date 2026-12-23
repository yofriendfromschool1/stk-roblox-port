--!strict
-- src/shared/menu/FriendsModel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original: the profile screen's friends list, made of the player's Roblox friends. Pure.

export type Status = "here" | "playing" | "online" | "offline"
export type Friend = { userId: number, name: string, status: Status }
export type RawFriend = { Id: number, Username: string? } -- usernames, as everywhere in the game

local FriendsModel = {}

FriendsModel.MAX_SHOWN = 200
FriendsModel.STATUS_TEXT = {
	here = "Playing OpenKart",
	playing = "In another game",
	online = "Online",
	offline = "Offline",
} :: { [string]: string }

local ORDER: { [string]: number } = { here = 1, playing = 2, online = 3, offline = 4 }

-- `friends`: Players:GetFriendsAsync items. `online`: Player:GetFriendsOnlineAsync items (VisitorId, IsOnline, and PlaceId
-- with GameId while in a game). `placeId` is this place. Playing here first, then online, then by name.
function FriendsModel.build(friends: { RawFriend }, online: { any }, placeId: number): { Friend }
	local status: { [number]: Status } = {}
	for _, item in online do
		if type(item) == "table" and type(item.VisitorId) == "number" and item.IsOnline ~= false then
			local inGame = type(item.PlaceId) == "number" and type(item.GameId) == "string" and #item.GameId > 0
			status[item.VisitorId] = if not inGame
				then "online"
				elseif item.PlaceId == placeId and placeId ~= 0 then "here"
				else "playing"
		end
	end
	local out: { Friend } = {}
	for _, friend in friends do
		if #out >= FriendsModel.MAX_SHOWN then
			break
		end
		table.insert(
			out,
			{ userId = friend.Id, name = friend.Username or "?", status = status[friend.Id] or "offline" }
		)
	end
	table.sort(out, function(a, b)
		if a.status ~= b.status then
			return ORDER[a.status] < ORDER[b.status]
		end
		return string.lower(a.name) < string.lower(b.name)
	end)
	return out
end

function FriendsModel.summary(friends: { Friend }): string
	if #friends == 0 then
		return "No Roblox friends yet. Race someone and add them!"
	end
	local online = 0
	for _, friend in friends do
		if friend.status ~= "offline" then
			online += 1
		end
	end
	return string.format("%d Roblox friend%s, %d online", #friends, if #friends == 1 then "" else "s", online)
end

return table.freeze(FriendsModel)
