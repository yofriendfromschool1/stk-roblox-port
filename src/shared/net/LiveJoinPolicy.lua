--!strict
-- src/shared/net/LiveJoinPolicy.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/network/protocols/server_lobby.cpp:L1158-L1202 (canLiveJoinNow, worldIsActive),
-- L1225-L1272 (liveJoinRequest) and src/race/race_manager.hpp:L941-L946 (supportsLiveJoining) (STK 1.5 rev 18627)
-- Decides whether a player arriving during a running match may drive (live join) or may only spectate.
--
-- OpenKart addition (docs/divergences.md): a RANKED match never accepts a live join, whatever the mode. Upstream
-- ranked servers do not block it (server_config.cpp:L356-L361); OpenKart protects Elo integrity instead.

local KartTuning = require("../KartTuning")

export type Reason = "RANKED_MATCH" | "NO_GAME" | "MODE_SPECTATE_ONLY" | "NO_PLACE"

export type Context = {
	isRanked: boolean,
	raceType: string,
	phase: string, -- server session phase: "MENU" | "LOBBY" | "LOADING" | "RACING"
	racePhaseActive: boolean, -- the race clock is in its RACE phase (RaceState.isActiveRacePhase)
	matchOver: boolean,
	leaderProgress: number?, -- 0..1 lap-mode progress of the fastest kart; nil for arena modes
	kartCount: number, -- every kart in the match (AI and players)
	kartCapacity: number, -- start positions of the arena (STK: min(server max, track max arena players), server_lobby.cpp:L4118-L4172)
}

export type Decision = {
	allowed: boolean,
	reason: Reason?,
	spectateAllowed: boolean,
}

local LiveJoinPolicy = {}

-- race_manager.hpp:L941-L946: only soccer, capture the flag and free for all.
local LIVE_JOIN_MODES: { [string]: boolean } = {
	SOCCER = true,
	CAPTURE_THE_FLAG = true,
	FREE_FOR_ALL = true,
}

function LiveJoinPolicy.supportsLiveJoining(raceType: string): boolean
	return LIVE_JOIN_MODES[raceType] == true
end

-- Order matters: the ranked gate comes first so a ranked server never reveals anything else.
function LiveJoinPolicy.evaluate(ctx: Context): Decision
	if ctx.isRanked then
		return { allowed = false, reason = "RANKED_MATCH", spectateAllowed = true }
	end
	-- worldIsActive (server_lobby.cpp:L1197-L1202): a running event, not over, in the RACE phase.
	if ctx.phase ~= "RACING" or ctx.matchOver or not ctx.racePhaseActive then
		return { allowed = false, reason = "NO_GAME", spectateAllowed = ctx.phase == "RACING" or ctx.phase == "LOADING" }
	end
	-- canLiveJoinNow (server_lobby.cpp:L1181-L1186): lap modes close at 90% leader progress.
	local progress = ctx.leaderProgress
	if progress ~= nil and progress > KartTuning.liveJoin.progressCutoff then
		return { allowed = false, reason = "NO_GAME", spectateAllowed = true }
	end
	-- liveJoinRequest (server_lobby.cpp:L1236-L1241): linear races and 3 Strikes are spectate-only.
	if not LiveJoinPolicy.supportsLiveJoining(ctx.raceType) then
		return { allowed = false, reason = "MODE_SPECTATE_ONLY", spectateAllowed = true }
	end
	-- server_lobby.cpp:L1244-L1272: no free slot.
	if ctx.kartCount >= ctx.kartCapacity then
		return { allowed = false, reason = "NO_PLACE", spectateAllowed = true }
	end
	return { allowed = true, reason = nil, spectateAllowed = true }
end

local REASON_TEXT: { [string]: string } = {
	RANKED_MATCH = "Ranked match in progress — joining next round",
	NO_GAME = "Match is about to end — joining next round",
	MODE_SPECTATE_ONLY = "This mode cannot be joined mid-match — joining next round",
	NO_PLACE = "Server is full — joining next round",
}

function LiveJoinPolicy.reasonText(reason: string?): string
	if reason == nil then
		return ""
	end
	return REASON_TEXT[reason] or "Joining next round"
end

return table.freeze(LiveJoinPolicy)
