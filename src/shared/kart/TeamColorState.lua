--!strict
-- src/shared/kart/TeamColorState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/world.cpp:L1606-L1609 (GERenderInfo hue 0.66f blue / 1.0f red),
-- src/modes/world.cpp:L313-L342, src/modes/capture_the_flag.cpp:L450-L454,
-- src/modes/soccer_world.cpp:L1184-L1185, and src/states_screens/race_gui.cpp:L700-L719 (STK 1.5 rev 18627)
-- Pure team colorization state & palette resolver for Capture the Flag and Soccer.

export type TeamPalette = {
	bodyTint: { number },
	highlightFill: { number },
	highlightOutline: { number },
	nametag: { number },
	minimapRing: { number },
	label: string,
}

export type Tracker = {
	applied: { [string]: number? },
}

local TeamColorState = {}

TeamColorState.TEAM_NONE = -1
TeamColorState.TEAM_RED = 0
TeamColorState.TEAM_BLUE = 1

local RED_PALETTE: TeamPalette = table.freeze({
	bodyTint = table.freeze({ 255, 88, 84 }) :: any,
	highlightFill = table.freeze({ 235, 42, 38 }) :: any,
	highlightOutline = table.freeze({ 255, 62, 56 }) :: any,
	nametag = table.freeze({ 255, 96, 92 }) :: any,
	minimapRing = table.freeze({ 215, 36, 36 }) :: any,
	label = "RED",
})

local BLUE_PALETTE: TeamPalette = table.freeze({
	bodyTint = table.freeze({ 80, 148, 255 }) :: any,
	highlightFill = table.freeze({ 38, 108, 242 }) :: any,
	highlightOutline = table.freeze({ 58, 138, 255 }) :: any,
	nametag = table.freeze({ 104, 174, 255 }) :: any,
	minimapRing = table.freeze({ 36, 96, 226 }) :: any,
	label = "BLUE",
})

function TeamColorState.isTeamMode(kind: string?): boolean
	return kind == "CAPTURE_THE_FLAG" or kind == "SOCCER"
end

function TeamColorState.resolve(phase: string, arenaSnap: { [string]: any }?, sid: string): number?
	if phase ~= "RACING" or arenaSnap == nil then
		return nil
	end
	if not TeamColorState.isTeamMode(arenaSnap.kind) then
		return nil
	end
	local teams = arenaSnap.teams
	if type(teams) ~= "table" then
		return nil
	end
	local team = teams[sid]
	if team == TeamColorState.TEAM_RED or team == TeamColorState.TEAM_BLUE then
		return team
	end
	return nil
end

function TeamColorState.getPalette(team: number): TeamPalette
	if team == TeamColorState.TEAM_BLUE then
		return BLUE_PALETTE
	end
	return RED_PALETTE
end

function TeamColorState.createTracker(): Tracker
	return {
		applied = {},
	}
end

function TeamColorState.sync(
	tracker: Tracker,
	phase: string,
	arenaSnap: { [string]: any }?,
	kartSids: { string }
): { [string]: number? }
	local changed: { [string]: number? } = {}
	if phase ~= "RACING" or arenaSnap == nil or not TeamColorState.isTeamMode(arenaSnap.kind) then
		for sid, prev in tracker.applied do
			if prev ~= nil then
				changed[sid] = nil
			end
		end
		table.clear(tracker.applied)
		return changed
	end

	local seen: { [string]: boolean } = {}
	for _, sid in kartSids do
		seen[sid] = true
		local nextTeam = TeamColorState.resolve(phase, arenaSnap, sid)
		if tracker.applied[sid] ~= nextTeam then
			tracker.applied[sid] = nextTeam
			changed[sid] = nextTeam
		end
	end
	for sid, prev in tracker.applied do
		if not seen[sid] then
			if prev ~= nil then
				changed[sid] = nil
			end
			tracker.applied[sid] = nil
		end
	end
	return changed
end

return table.freeze(TeamColorState)
