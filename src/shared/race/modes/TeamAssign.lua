--!strict
-- src/shared/race/modes/TeamAssign.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/world.cpp:L1544-L1606 (createKartWithTeam: AI team by index, start slot by team),
-- src/states_screens/track_info_screen.cpp:L405-L421 (balanced AI split) and
-- src/network/server_config.hpp:L241 (team-choosing) (STK 1.5 rev 18627)
-- Red / blue assignment for soccer and Capture the Flag.

local ArenaModeTuning = require("./ArenaModeTuning")

export type Entry = {
	id: string,
	team: number, -- ArenaModeTuning.TEAM_RED | TEAM_BLUE
	isAi: boolean,
	slot: number, -- 0-based index into the track's start list
}

export type Human = { id: string, team: number? }

local TeamAssign = {}

-- Balanced AI counts (track_info_screen.cpp:L405-L421): returns redAi, blueAi for `maxPlayers` slots shared by the
-- humans already on each team.
function TeamAssign.balancedAi(maxPlayers: number, humans: { Human }): (number, number)
	local blue, red = 0, 0
	for _, h in humans do
		-- KART_TEAM_NONE counts as blue (track_info_screen.cpp:L394-L395)
		if h.team == ArenaModeTuning.TEAM_RED then
			red += 1
		else
			blue += 1
		end
	end
	local maxAi = math.max(0, maxPlayers - #humans)
	local additionalBlue = red - blue
	-- C++ integer division truncates toward zero
	local half = (maxAi - additionalBlue)
	half = if half >= 0 then half // 2 else -(-half // 2)
	local blueAi = half + additionalBlue
	local redAi = half
	if (maxAi + additionalBlue) % 2 == 1 then
		if additionalBlue < 0 then
			redAi += 1
		else
			blueAi += 1
		end
	end
	return math.max(0, redAi), math.max(0, blueAi)
end

-- Humans without a chosen team join the smaller team (team-choosing off, or a player who did not pick one).
function TeamAssign.autoBalance(humans: { Human }): { Human }
	local count = { [ArenaModeTuning.TEAM_RED] = 0, [ArenaModeTuning.TEAM_BLUE] = 0 }
	for _, h in humans do
		if h.team == ArenaModeTuning.TEAM_RED or h.team == ArenaModeTuning.TEAM_BLUE then
			count[h.team :: number] += 1
		end
	end
	local out: { Human } = {}
	for _, h in humans do
		local team = h.team
		if team ~= ArenaModeTuning.TEAM_RED and team ~= ArenaModeTuning.TEAM_BLUE then
			team = if count[ArenaModeTuning.TEAM_RED] < count[ArenaModeTuning.TEAM_BLUE]
				then ArenaModeTuning.TEAM_RED
				else ArenaModeTuning.TEAM_BLUE
			count[team :: number] += 1
		end
		table.insert(out, { id = h.id, team = team })
	end
	return out
end

-- World kart order is AI first, humans last (world.cpp:L1572 rm_id). AI index < redAi is red, the rest blue
-- (world.cpp:L1564-L1568). Slots: blue = pos_index 1 + 2 * blueSoFar, red = 2 + 2 * redSoFar (1-based,
-- world.cpp:L1585-L1596) -> 0-based start index blue 2n, red 2n + 1.
function TeamAssign.build(aiIds: { string }, redAi: number, humans: { Human }): { Entry }
	local out: { Entry } = {}
	local red, blue = 0, 0
	local function add(id: string, team: number, isAi: boolean)
		local slot
		if team == ArenaModeTuning.TEAM_BLUE then
			slot = ArenaModeTuning.SOCCER_SLOT_STRIDE * blue + (ArenaModeTuning.SOCCER_BLUE_FIRST_SLOT - 1)
			blue += 1
		else
			slot = ArenaModeTuning.SOCCER_SLOT_STRIDE * red + (ArenaModeTuning.SOCCER_RED_FIRST_SLOT - 1)
			red += 1
		end
		table.insert(out, { id = id, team = team, isAi = isAi, slot = slot })
	end
	for i, id in aiIds do
		add(id, if i - 1 < redAi then ArenaModeTuning.TEAM_RED else ArenaModeTuning.TEAM_BLUE, true)
	end
	for _, h in humans do
		add(
			h.id,
			if h.team == ArenaModeTuning.TEAM_RED then ArenaModeTuning.TEAM_RED else ArenaModeTuning.TEAM_BLUE,
			false
		)
	end
	return out
end

-- Live join (server_lobby.cpp:L1351): with team choosing off the joiner takes the smaller team, red on a tie.
-- `teams` maps every kart already in the match (AI and humans) to its team.
function TeamAssign.liveJoinTeam(teams: { [string]: number }): number
	local red, blue = 0, 0
	for _, team in teams do
		if team == ArenaModeTuning.TEAM_RED then
			red += 1
		elseif team == ArenaModeTuning.TEAM_BLUE then
			blue += 1
		end
	end
	-- upstream: target_team = red_count > blue_count ? BLUE : RED
	return if red > blue then ArenaModeTuning.TEAM_BLUE else ArenaModeTuning.TEAM_RED
end

-- First start slot of `team` that no kart in the match uses (same stride and first slots as `build`).
function TeamAssign.nextSlot(slots: { [string]: number }, teams: { [string]: number }, team: number): number
	local used: { [number]: boolean } = {}
	for id, slot in slots do
		if teams[id] == team then
			used[slot] = true
		end
	end
	local first = if team == ArenaModeTuning.TEAM_BLUE
		then ArenaModeTuning.SOCCER_BLUE_FIRST_SLOT - 1
		else ArenaModeTuning.SOCCER_RED_FIRST_SLOT - 1
	local slot = first
	while used[slot] do
		slot += ArenaModeTuning.SOCCER_SLOT_STRIDE
	end
	return slot
end

function TeamAssign.teamOf(entries: { Entry }, id: string): number?
	for _, e in entries do
		if e.id == id then
			return e.team
		end
	end
	return nil
end

return table.freeze(TeamAssign)
