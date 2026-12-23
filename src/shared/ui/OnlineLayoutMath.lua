--!strict
-- src/shared/ui/OnlineLayoutMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from data/gui/screens/online/{server_selection,create_server}.stkgui and
-- src/states_screens/online/{create_server_screen,server_selection,tracks_screen}.cpp (STK 1.5 rev 18627).
-- Pure helpers (zero Roblox API) for the online screens: grid sizing, pagination, column weights and
-- input validation. Unit-tested in tests/OnlineLayoutMath.spec.luau.

local ResponsiveMath = require("./ResponsiveMath")

export type Column = { id: string, label: string, weight: number }
export type GridSpec = { columns: number, rows: number, perPage: number }

local OnlineLayoutMath = {}

-- create_server_screen.cpp:L299 (server names are 4-30 characters).
OnlineLayoutMath.NAME_MIN = 4
OnlineLayoutMath.NAME_MAX = 30
-- create_server_screen.cpp:L313-L318 (passwords are alphanumeric or '_', at most 255 characters).
OnlineLayoutMath.PASSWORD_MAX = 255
-- user_config.hpp:L917-L918 (default max players is 8); create_server.stkgui:L67 (gauge min 2).
OnlineLayoutMath.MAX_PLAYERS_DEFAULT = 8
OnlineLayoutMath.MAX_PLAYERS_MIN = 2
-- LobbyState caps the roster at 20 (docs/decisions.md "8-20 players").
OnlineLayoutMath.MAX_PLAYERS_HARD_CAP = 20
-- tracks.stkgui:L23-L24 (lap spinner 1-20).
OnlineLayoutMath.LAPS_MIN = 1
OnlineLayoutMath.LAPS_MAX = 20

-- Game-mode ribbon: STK's create-server screen has one "Battle" button (create_server.stkgui:L56-L57) and a
-- "Battle mode" spinner for its variants (create_server_screen.cpp:L234-L245: Free-For-All, Capture The Flag).
-- OpenKart keeps 3 Strikes Battle as a third variant.
OnlineLayoutMath.BATTLE_RIBBON_ID = "BATTLE"
OnlineLayoutMath.BATTLE_MODES = {
	{ id = "FREE_FOR_ALL", label = "Free-For-All" },
	{ id = "CAPTURE_THE_FLAG", label = "Capture The Flag" },
	{ id = "THREE_STRIKES", label = "3 Strikes Battle" },
}

function OnlineLayoutMath.isBattleType(raceType: string): boolean
	for _, mode in OnlineLayoutMath.BATTLE_MODES do
		if mode.id == raceType then
			return true
		end
	end
	return false
end

-- Ribbon button that is highlighted for a race type (every battle variant lights the one Battle button).
function OnlineLayoutMath.modeRibbonId(raceType: string): string
	if OnlineLayoutMath.isBattleType(raceType) then
		return OnlineLayoutMath.BATTLE_RIBBON_ID
	end
	return raceType
end

-- 1-based spinner index of a battle variant (1 when the race type is not a battle variant).
function OnlineLayoutMath.battleIndex(raceType: string): number
	for i, mode in OnlineLayoutMath.BATTLE_MODES do
		if mode.id == raceType then
			return i
		end
	end
	return 1
end

-- Wrap-around step of the Battle-mode spinner; returns the new 1-based index.
function OnlineLayoutMath.stepBattleIndex(index: number, step: number): number
	local count = #OnlineLayoutMath.BATTLE_MODES
	return ((index - 1 + step) % count) + 1
end

-- server_selection.cpp:L132-L142 column weights (Name, Game mode, Players, Difficulty, Owner) + OpenKart's Ranked column.
local DESKTOP_COLUMNS: { Column } = {
	{ id = "name", label = "Name", weight = 6 },
	{ id = "mode", label = "Game mode", weight = 3 },
	{ id = "players", label = "Players", weight = 2 },
	{ id = "difficulty", label = "Difficulty", weight = 2 },
	{ id = "owner", label = "Owner", weight = 3 },
	{ id = "ranked", label = "Ranked", weight = 2 },
}

-- Phones drop the owner (the join dialog shows it) and shorten the headings.
local PHONE_COLUMNS: { Column } = {
	{ id = "name", label = "Name", weight = 5 },
	{ id = "mode", label = "Mode", weight = 2 },
	{ id = "players", label = "Players", weight = 2 },
	{ id = "difficulty", label = "Diff.", weight = 2 },
	{ id = "ranked", label = "Ranked", weight = 2 },
}

function OnlineLayoutMath.serverColumns(class: ResponsiveMath.DeviceClass): { Column }
	local src = if class == "phone" then PHONE_COLUMNS else DESKTOP_COLUMNS
	local out: { Column } = table.create(#src)
	for i, col in ipairs(src) do
		out[i] = { id = col.id, label = col.label, weight = col.weight }
	end
	return out
end

-- Text search over a server's name and owner (server_selection.cpp:L690-L714 "searcher").
function OnlineLayoutMath.matchesSearch(serverName: string, hostName: string, query: string): boolean
	local q = string.lower(string.match(query, "^%s*(.-)%s*$") or "")
	return q == ""
		or string.find(string.lower(serverName), q, 1, true) ~= nil
		or string.find(string.lower(hostName), q, 1, true) ~= nil
end

-- Splits `totalWidth` into column widths following the weights (sums to totalWidth).
function OnlineLayoutMath.columnWidths(columns: { Column }, totalWidth: number): { number }
	local sum = 0
	for _, col in ipairs(columns) do
		sum += col.weight
	end
	local out: { number } = table.create(#columns)
	for i, col in ipairs(columns) do
		out[i] = totalWidth * col.weight / math.max(sum, 1)
	end
	return out
end

-- Track thumbnail grid of the voting screen: STK shows a ribbon grid (tracks.stkgui:L11-L13);
-- OpenKart uses 5x3 on desktop, 4x2 on tablets and 3x2 on phones so thumbnails stay tappable.
function OnlineLayoutMath.voteGrid(class: ResponsiveMath.DeviceClass): GridSpec
	if class == "phone" then
		return { columns = 3, rows = 2, perPage = 6 }
	elseif class == "tablet" then
		return { columns = 4, rows = 2, perPage = 8 }
	end
	return { columns = 5, rows = 3, perPage = 15 }
end

-- Returns (firstIndex, lastIndex, pageCount, clampedPage) for a 1-based inclusive page window.
function OnlineLayoutMath.paginate(count: number, perPage: number, page: number): (number, number, number, number)
	local per = math.max(perPage, 1)
	local pageCount = math.max(1, math.ceil(count / per))
	local clamped = math.clamp(page, 1, pageCount)
	local first = (clamped - 1) * per + 1
	local last = math.min(count, clamped * per)
	return first, last, pageCount, clamped
end

-- Wraps a page index the way STK's ribbon arrows do (left on page 1 goes to the last page).
function OnlineLayoutMath.stepPage(page: number, step: number, pageCount: number): number
	local count = math.max(pageCount, 1)
	return ((page - 1 + step) % count) + 1
end

-- create_server_screen.cpp:L201-L211 (AI karts range 0..maxPlayers-2); OpenKart AI cap is 11.
function OnlineLayoutMath.aiRange(maxPlayers: number): (number, number)
	return 0, math.clamp(maxPlayers - 2, 0, 11)
end

-- Max players spinner bounds: STK min 2, capped to the Roblox server size and the lobby hard cap.
function OnlineLayoutMath.maxPlayersRange(robloxMax: number): (number, number)
	local cap =
		math.clamp(math.floor(robloxMax), OnlineLayoutMath.MAX_PLAYERS_MIN, OnlineLayoutMath.MAX_PLAYERS_HARD_CAP)
	return OnlineLayoutMath.MAX_PLAYERS_MIN, cap
end

function OnlineLayoutMath.clampMaxPlayers(value: number, robloxMax: number): number
	local lo, hi = OnlineLayoutMath.maxPlayersRange(robloxMax)
	return math.clamp(math.floor(value + 0.5), lo, hi)
end

function OnlineLayoutMath.defaultMaxPlayers(robloxMax: number): number
	return OnlineLayoutMath.clampMaxPlayers(OnlineLayoutMath.MAX_PLAYERS_DEFAULT, robloxMax)
end

-- Default server name "<Username>'s Server" (Roblox player.Name) (create_server_screen.cpp:L111-L116), clipped to 30.
function OnlineLayoutMath.defaultServerName(displayName: string): string
	local name = string.format("%s's Server", displayName)
	if #name > OnlineLayoutMath.NAME_MAX then
		name = string.sub(name, 1, OnlineLayoutMath.NAME_MAX)
	end
	return name
end

-- Returns (ok, reasonMessage). Matches create_server_screen.cpp:L299 (4-30 characters, trimmed).
function OnlineLayoutMath.validateServerName(raw: any): (boolean, string?)
	if type(raw) ~= "string" then
		return false, "Enter a server name."
	end
	local trimmed = string.gsub(raw, "^%s*(.-)%s*$", "%1")
	if #trimmed < OnlineLayoutMath.NAME_MIN or #trimmed > OnlineLayoutMath.NAME_MAX then
		return false,
			string.format("The name must be %d-%d characters.", OnlineLayoutMath.NAME_MIN, OnlineLayoutMath.NAME_MAX)
	end
	return true, nil
end

-- Returns (ok, reasonMessage). Matches create_server_screen.cpp:L313-L318 (empty = public server).
function OnlineLayoutMath.validatePassword(raw: any): (boolean, string?)
	if raw == nil then
		return true, nil
	end
	if type(raw) ~= "string" then
		return false, "Invalid password."
	end
	if #raw > OnlineLayoutMath.PASSWORD_MAX then
		return false, "The password is too long."
	end
	if string.find(raw, "[^%w_]") ~= nil then
		return false, "Use only letters, digits and underscores in the password."
	end
	return true, nil
end

function OnlineLayoutMath.trimName(raw: string): string
	local trimmed = string.gsub(raw, "^%s*(.-)%s*$", "%1")
	return trimmed
end

-- Server-selection filter (server_selection.cpp:L524-L528): the "Show private server(s)" checkbox is
-- exclusive -- checked shows only passworded servers, unchecked shows only public ones.
function OnlineLayoutMath.filterServers<T>(servers: { T }, showPrivate: boolean, isPrivate: (T) -> boolean): { T }
	local out: { T } = {}
	for _, server in ipairs(servers) do
		if isPrivate(server) == showPrivate then
			table.insert(out, server)
		end
	end
	return out
end

return table.freeze(OnlineLayoutMath)
