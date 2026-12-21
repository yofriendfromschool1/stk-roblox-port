--!strict
-- src/shared/hud/ArenaHudState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure view-model and widget-sync logic for ArenaHud (Soccer, Capture The Flag, Free For All, 3 Strikes Battle).
-- Guarantees complete HUD teardown whenever sessionPhase ~= "RACING" or arena snapshot is nil.

export type State = {
	lastGoalKey: string,
	bannerUntil: number,
	bannerText: string,
	bannerColor: { number }?,
}

export type View = {
	enabled: boolean,
	barVisible: boolean,
	redVisible: boolean,
	blueVisible: boolean,
	listVisible: boolean,
	clockVisible: boolean,
	infoVisible: boolean,
	bannerVisible: boolean,
	clockCentered: boolean,
	carrierBarVisible: boolean,
	redFlagStatus: string,
	blueFlagStatus: string,
	redText: string,
	blueText: string,
	clockText: string,
	infoText: string,
	listText: string,
	bannerText: string,
	bannerColor: { number }?,
}

local ArenaHudState = {}

local RED_RGB = table.freeze({ 196, 44, 40 })
local BLUE_RGB = table.freeze({ 40, 92, 204 })
local WHITE_RGB = table.freeze({ 255, 255, 255 })

function ArenaHudState.createState(): State
	return {
		lastGoalKey = "",
		bannerUntil = 0,
		bannerText = "",
		bannerColor = nil,
	}
end

local function formatClock(sec: number): string
	sec = math.max(0, math.floor(sec + 0.0))
	return string.format("%d:%02d", sec // 60, sec % 60)
end

local function nameOf(a: { [string]: any }, sid: string): string
	local names = a.names
	if type(names) == "table" and type(names[sid]) == "string" then
		return names[sid]
	end
	return sid
end

local function currentClock(snap: { [string]: any }, a: { [string]: any }, serverNow: number): number
	local t = tonumber(a.clock) or 0
	if a.running and not a.over then
		local sentAt = tonumber(snap.sentAt) or serverNow
		local dt = math.max(0, serverNow - sentAt)
		t = if a.timed then t - dt else t + dt
	end
	return math.max(0, t)
end

local function listText(a: { [string]: any }, localSid: string, header: string): string
	local values = a.values
	if type(values) ~= "table" then
		return ""
	end
	local rows: { { sid: string, v: number } } = {}
	for sid, v in values do
		table.insert(rows, { sid = sid, v = tonumber(v) or 0 })
	end
	table.sort(rows, function(x, y)
		if x.v ~= y.v then
			return x.v > y.v
		end
		return x.sid < y.sid
	end)
	local eliminated = if type(a.eliminated) == "table" then a.eliminated else {}
	local out = { header }
	for _, r in rows do
		local line = string.format("%s   %d", nameOf(a, r.sid), r.v)
		if eliminated[r.sid] then
			line = '<font color="#808080">' .. line .. "</font>"
		elseif r.sid == localSid then
			line = '<font color="#ffd84a">' .. line .. "</font>"
		end
		table.insert(out, line)
	end
	return table.concat(out, "\n")
end

local function hiddenView(): View
	return {
		enabled = false,
		barVisible = false,
		redVisible = false,
		blueVisible = false,
		listVisible = false,
		clockVisible = false,
		infoVisible = false,
		bannerVisible = false,
		clockCentered = false,
		carrierBarVisible = false,
		redFlagStatus = "",
		blueFlagStatus = "",
		redText = "",
		blueText = "",
		clockText = "",
		infoText = "",
		listText = "",
		bannerText = "",
		bannerColor = nil,
	}
end

function ArenaHudState.resetState(state: State)
	state.lastGoalKey = ""
	state.bannerUntil = 0
	state.bannerText = ""
	state.bannerColor = nil
end

function ArenaHudState.compute(
	sessionPhase: string,
	snap: { [string]: any }?,
	localSid: string,
	serverNow: number,
	clockNow: number,
	state: State
): View
	local a = if snap ~= nil then snap.arena else nil
	if sessionPhase ~= "RACING" or snap == nil or a == nil or a.over == true then
		ArenaHudState.resetState(state)
		return hiddenView()
	end

	local kind = a.kind
	local isTeamBar = kind == "SOCCER" or kind == "CAPTURE_THE_FLAG"
	local barVisible = kind ~= "THREE_STRIKES"
	local listVisible = kind ~= "SOCCER"
	local clockCentered = kind == "FREE_FOR_ALL"

	local redText = ""
	local blueText = ""
	local clockText = ""
	local infoText = ""
	local rowsText = ""
	local carrierBarVisible = false
	local redFlagStatus = ""
	local blueFlagStatus = ""

	if kind == "SOCCER" then
		redText = tostring(a.redScore or 0)
		blueText = tostring(a.blueScore or 0)
		clockText = formatClock(currentClock(snap, a, serverNow))
		infoText = if a.timed then "TIME" else string.format("FIRST TO %d GOALS", tonumber(a.goalTarget) or 3)
		local key = tostring(a.redScore) .. ":" .. tostring(a.blueScore)
		if key ~= state.lastGoalKey then
			if state.lastGoalKey ~= "" and a.goalPhase then
				local last = nil
				local scorers = a.scorers
				if type(scorers) == "table" then
					last = scorers[#scorers]
				end
				local who = if last ~= nil then nameOf(a, last.id) else ""
				state.bannerText = if last ~= nil and last.correct == false
					then "OWN GOAL  " .. who
					else "GOAL!  " .. who
				state.bannerColor = if last ~= nil and last.team == 0 then RED_RGB else BLUE_RGB
				state.bannerUntil = clockNow + 3
			end
			state.lastGoalKey = key
		end
	elseif kind == "CAPTURE_THE_FLAG" then
		redText = tostring(a.redScore or 0)
		blueText = tostring(a.blueScore or 0)
		clockText = formatClock(currentClock(snap, a, serverNow))
		local function flagText(f: any, color: string): string
			if type(f) ~= "table" then
				return ""
			end
			if f.status == "held" then
				return color .. " flag: carried by " .. nameOf(a, tostring(f.holder))
			elseif f.status == "dropped" then
				return color .. " flag: dropped"
			end
			return color .. " flag: at base"
		end
		local function shortFlagStatus(f: any, prefix: string): string
			if type(f) ~= "table" then
				return prefix .. ": At Base"
			end
			if f.status == "held" then
				return prefix .. ": " .. nameOf(a, tostring(f.holder))
			elseif f.status == "dropped" then
				return prefix .. ": Dropped"
			end
			return prefix .. ": At Base"
		end
		carrierBarVisible = true
		redFlagStatus = shortFlagStatus(a.red, "RED")
		blueFlagStatus = shortFlagStatus(a.blue, "BLUE")
		infoText = flagText(a.red, "Red") .. "  |  " .. flagText(a.blue, "Blue")
		rowsText = listText(a, localSid, "SCORE")
	elseif kind == "FREE_FOR_ALL" then
		clockText = formatClock(currentClock(snap, a, serverNow))
		local limit = tonumber(a.hitLimit) or 0
		infoText = if limit > 0 then string.format("FIRST TO %d POINTS", limit) else "FREE FOR ALL"
		rowsText = listText(a, localSid, "SCORE")
	elseif kind == "THREE_STRIKES" then
		rowsText = listText(a, localSid, "LIVES")
		infoText = "3 STRIKES BATTLE"
	end

	if a.over then
		local winner = a.winner
		local text = "MATCH OVER"
		local color: { number } = WHITE_RGB
		if kind == "SOCCER" or kind == "CAPTURE_THE_FLAG" then
			if winner == 0 then
				text, color = "RED TEAM WINS", RED_RGB
			elseif winner == 1 then
				text, color = "BLUE TEAM WINS", BLUE_RGB
			else
				text = "DRAW"
			end
		end
		state.bannerText = text
		state.bannerColor = color
		state.bannerUntil = clockNow + 1e6
	elseif state.bannerUntil ~= 0 and clockNow > state.bannerUntil then
		state.bannerText = ""
		state.bannerColor = nil
		state.bannerUntil = 0
	end

	local bannerVisible = state.bannerText ~= ""

	return {
		enabled = true,
		barVisible = barVisible,
		redVisible = isTeamBar,
		blueVisible = isTeamBar,
		listVisible = listVisible,
		clockVisible = barVisible,
		infoVisible = infoText ~= "" and not carrierBarVisible,
		bannerVisible = bannerVisible,
		clockCentered = clockCentered,
		carrierBarVisible = carrierBarVisible,
		redFlagStatus = redFlagStatus,
		blueFlagStatus = blueFlagStatus,
		redText = redText,
		blueText = blueText,
		clockText = clockText,
		infoText = infoText,
		listText = rowsText,
		bannerText = state.bannerText,
		bannerColor = state.bannerColor,
	}
end

-- STK shows a queued message for 5 s (src/guiengine/message_queue.cpp:L117 `Message(5.0f, ...)`). Upstream shows each
-- tip once; OpenKart keeps alternating them for the whole match (docs/divergences.md).
ArenaHudState.SCRIPT_TIP_SECONDS = 5.0

-- (objective, tip) to show at `clockSec`; "" for none.
function ArenaHudState.scriptBanner(
	messages: { objective: string?, tips: { string }? }?,
	clockSec: number
): (string, string)
	if messages == nil then
		return "", ""
	end
	local tips = messages.tips
	local tip = ""
	if tips ~= nil and #tips > 0 then
		tip = tips[math.floor(clockSec / ArenaHudState.SCRIPT_TIP_SECONDS) % #tips + 1]
	end
	return messages.objective or "", tip
end

-- The HUD is synced every render frame, but almost nothing changes between frames (the clock text once a second, the
-- score on a goal). Every property write crosses into the engine, so the last value written to each widget is
-- remembered and only a change is written: ~20 writes a frame in a soccer match become a handful a second.
local applied: { [any]: { [string]: any } } = setmetatable({}, { __mode = "k" }) :: any

function ArenaHudState.applyToWidgets(widgets: any, view: View)
	local last = applied[widgets]
	if last == nil then
		last = {}
		applied[widgets] = last
	end
	local cache = last :: { [string]: any }

	if cache.enabled ~= view.enabled then
		cache.enabled = view.enabled
		widgets.gui.Enabled = view.enabled
	end
	if cache.bar ~= view.barVisible then
		cache.bar = view.barVisible
		widgets.bar.Visible = view.barVisible
	end
	if cache.red ~= view.redVisible then
		cache.red = view.redVisible
		widgets.redBox.Visible = view.redVisible
	end
	if cache.blue ~= view.blueVisible then
		cache.blue = view.blueVisible
		widgets.blueBox.Visible = view.blueVisible
	end
	if cache.list ~= view.listVisible then
		cache.list = view.listVisible
		widgets.list.Visible = view.listVisible
	end
	if cache.clockVis ~= view.clockVisible then
		cache.clockVis = view.clockVisible
		widgets.clockLabel.Visible = view.clockVisible
	end
	if cache.infoVis ~= view.infoVisible then
		cache.infoVis = view.infoVisible
		widgets.infoLabel.Visible = view.infoVisible
	end
	if cache.bannerVis ~= view.bannerVisible then
		cache.bannerVis = view.bannerVisible
		widgets.banner.Visible = view.bannerVisible
	end

	if widgets.setClockLayout ~= nil and cache.centered ~= view.clockCentered then
		cache.centered = view.clockCentered
		widgets.setClockLayout(view.clockCentered)
	end

	if cache.redText ~= view.redText then
		cache.redText = view.redText
		widgets.redLabel.Text = view.redText
	end
	if cache.blueText ~= view.blueText then
		cache.blueText = view.blueText
		widgets.blueLabel.Text = view.blueText
	end
	if cache.clockText ~= view.clockText then
		cache.clockText = view.clockText
		widgets.clockLabel.Text = view.clockText
	end
	if cache.infoText ~= view.infoText then
		cache.infoText = view.infoText
		widgets.infoLabel.Text = view.infoText
	end
	if cache.listText ~= view.listText then
		cache.listText = view.listText
		widgets.listLabel.Text = view.listText
	end
	if cache.bannerText ~= view.bannerText then
		cache.bannerText = view.bannerText
		widgets.banner.Text = view.bannerText
	end
	if widgets.carrierBar ~= nil and cache.carrier ~= view.carrierBarVisible then
		cache.carrier = view.carrierBarVisible
		widgets.carrierBar.Visible = view.carrierBarVisible
	end
	if widgets.redFlagLabel ~= nil and cache.redFlag ~= view.redFlagStatus then
		cache.redFlag = view.redFlagStatus
		widgets.redFlagLabel.Text = view.redFlagStatus
	end
	if widgets.blueFlagLabel ~= nil and cache.blueFlag ~= view.blueFlagStatus then
		cache.blueFlag = view.blueFlagStatus
		widgets.blueFlagLabel.Text = view.blueFlagStatus
	end
	local color = view.bannerColor
	if color ~= nil and widgets.setBannerColor ~= nil then
		local key = color[1] * 65536 + color[2] * 256 + color[3]
		if cache.bannerColor ~= key then
			cache.bannerColor = key
			widgets.setBannerColor(color[1], color[2], color[3])
		end
	end
end

return ArenaHudState
