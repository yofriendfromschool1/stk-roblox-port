--!strict
-- src/client/arena/ArenaHud.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_gui.cpp soccer score / timer (L1071-L1160), battle lives / score list
-- (race_gui.cpp renderPlayerView battle section) and the CTF score bar (STK 1.5 rev 18627)
-- Match HUD for the battle and soccer modes, drawn from the server's ModeState `arena` snapshot. Plain text and
-- colour frames only (no images, no off-site text, Roblox Community Standards).

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")

local ClientModeState = require("../ClientModeState")

export type Hud = {
	gui: ScreenGui,
	bar: Frame,
	redBox: Frame,
	blueBox: Frame,
	redLabel: TextLabel,
	blueLabel: TextLabel,
	clockLabel: TextLabel,
	infoLabel: TextLabel,
	list: Frame,
	listLabel: TextLabel,
	banner: TextLabel,
	lastGoalKey: string,
	bannerUntil: number,
}

local ArenaHud = {}

local RED = Color3.fromRGB(196, 44, 40)
local BLUE = Color3.fromRGB(40, 92, 204)
local PANEL = Color3.fromRGB(16, 18, 24)

local function label(parent: Instance, name: string, size: UDim2, pos: UDim2, textSize: number): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.Size = size
	l.Position = pos
	l.Font = Enum.Font.GothamBold
	l.TextSize = textSize
	l.TextColor3 = Color3.new(1, 1, 1)
	l.TextStrokeTransparency = 0.5
	l.Text = ""
	l.Parent = parent
	return l
end

function ArenaHud.create(): Hud
	local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui")
	local existing = playerGui:FindFirstChild("ArenaHud")
	if existing then
		existing:Destroy()
	end
	local gui = Instance.new("ScreenGui")
	gui.Name = "ArenaHud"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 20
	gui.Enabled = false
	gui.Parent = playerGui

	local bar = Instance.new("Frame")
	bar.Name = "ScoreBar"
	bar.AnchorPoint = Vector2.new(0.5, 0)
	bar.Position = UDim2.new(0.5, 0, 0, 12)
	bar.Size = UDim2.fromOffset(360, 48)
	bar.BackgroundColor3 = PANEL
	bar.BackgroundTransparency = 0.25
	bar.BorderSizePixel = 0
	bar.Parent = gui
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = bar

	local redBox = Instance.new("Frame")
	redBox.Name = "Red"
	redBox.BackgroundColor3 = RED
	redBox.BorderSizePixel = 0
	redBox.Size = UDim2.new(0, 96, 1, -8)
	redBox.Position = UDim2.fromOffset(4, 4)
	redBox.Parent = bar
	local redCorner = Instance.new("UICorner")
	redCorner.CornerRadius = UDim.new(0, 6)
	redCorner.Parent = redBox
	local redLabel = label(redBox, "Score", UDim2.fromScale(1, 1), UDim2.fromScale(0, 0), 30)

	local blueBox = Instance.new("Frame")
	blueBox.Name = "Blue"
	blueBox.BackgroundColor3 = BLUE
	blueBox.BorderSizePixel = 0
	blueBox.AnchorPoint = Vector2.new(1, 0)
	blueBox.Size = UDim2.new(0, 96, 1, -8)
	blueBox.Position = UDim2.new(1, -4, 0, 4)
	blueBox.Parent = bar
	local blueCorner = Instance.new("UICorner")
	blueCorner.CornerRadius = UDim.new(0, 6)
	blueCorner.Parent = blueBox
	local blueLabel = label(blueBox, "Score", UDim2.fromScale(1, 1), UDim2.fromScale(0, 0), 30)

	local clockLabel = label(bar, "Clock", UDim2.new(1, -208, 1, 0), UDim2.fromOffset(104, 0), 26)
	local infoLabel = label(gui, "Info", UDim2.fromOffset(360, 22), UDim2.new(0.5, -180, 0, 62), 16)

	local list = Instance.new("Frame")
	list.Name = "List"
	list.Position = UDim2.fromOffset(12, 80)
	list.Size = UDim2.fromOffset(220, 24)
	list.AutomaticSize = Enum.AutomaticSize.Y
	list.BackgroundColor3 = PANEL
	list.BackgroundTransparency = 0.35
	list.BorderSizePixel = 0
	list.Visible = false
	list.Parent = gui
	local listCorner = Instance.new("UICorner")
	listCorner.CornerRadius = UDim.new(0, 8)
	listCorner.Parent = list
	local listLabel = label(list, "Rows", UDim2.new(1, -16, 0, 0), UDim2.fromOffset(8, 6), 17)
	listLabel.AutomaticSize = Enum.AutomaticSize.Y
	listLabel.TextXAlignment = Enum.TextXAlignment.Left
	listLabel.TextYAlignment = Enum.TextYAlignment.Top
	listLabel.RichText = true

	local banner = label(gui, "Banner", UDim2.fromOffset(640, 90), UDim2.new(0.5, -320, 0.28, 0), 64)
	banner.Font = Enum.Font.GothamBlack
	banner.TextStrokeTransparency = 0.2

	return {
		gui = gui,
		bar = bar,
		redBox = redBox,
		blueBox = blueBox,
		redLabel = redLabel,
		blueLabel = blueLabel,
		clockLabel = clockLabel,
		infoLabel = infoLabel,
		list = list,
		listLabel = listLabel,
		banner = banner,
		lastGoalKey = "",
		bannerUntil = 0,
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

local function currentClock(snap: ClientModeState.Snapshot, a: { [string]: any }): number
	local t = tonumber(a.clock) or 0
	if a.running and not a.over then
		local dt = math.max(0, Workspace:GetServerTimeNow() - snap.sentAt)
		t = if a.timed then t - dt else t + dt
	end
	return math.max(0, t)
end

local function showBanner(hud: Hud, text: string, color: Color3, seconds: number)
	hud.banner.Text = text
	hud.banner.TextColor3 = color
	hud.bannerUntil = os.clock() + seconds
end

-- Sorted "name  value" rows of the lives (3-Strikes) / score (FFA, CTF) list, local kart highlighted.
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

function ArenaHud.step(hud: Hud)
	local snap = ClientModeState.get()
	local a = if snap ~= nil then snap.arena else nil
	if snap == nil or a == nil then
		hud.gui.Enabled = false
		hud.lastGoalKey = ""
		return
	end
	hud.gui.Enabled = true
	local localSid = tostring(Players.LocalPlayer.UserId)
	local kind = a.kind
	local isTeamBar = kind == "SOCCER" or kind == "CAPTURE_THE_FLAG"
	hud.bar.Visible = true
	hud.list.Visible = not (kind == "SOCCER")
	hud.redBox.Visible = isTeamBar
	hud.blueBox.Visible = isTeamBar

	if kind == "SOCCER" then
		hud.redLabel.Text = tostring(a.redScore or 0)
		hud.blueLabel.Text = tostring(a.blueScore or 0)
		hud.clockLabel.Text = formatClock(currentClock(snap, a))
		hud.infoLabel.Text = if a.timed then "TIME" else string.format("FIRST TO %d GOALS", tonumber(a.goalTarget) or 3)
		local key = tostring(a.redScore) .. ":" .. tostring(a.blueScore)
		if key ~= hud.lastGoalKey then
			if hud.lastGoalKey ~= "" and a.goalPhase then
				local last = nil
				local scorers = a.scorers
				if type(scorers) == "table" then
					last = scorers[#scorers]
				end
				local who = if last ~= nil then nameOf(a, last.id) else ""
				local teamColor = if last ~= nil and last.team == 0 then RED else BLUE
				showBanner(
					hud,
					if last ~= nil and last.correct == false then "OWN GOAL  " .. who else "GOAL!  " .. who,
					teamColor,
					3
				)
			end
			hud.lastGoalKey = key
		end
	elseif kind == "CAPTURE_THE_FLAG" then
		hud.redLabel.Text = tostring(a.redScore or 0)
		hud.blueLabel.Text = tostring(a.blueScore or 0)
		hud.clockLabel.Text = formatClock(currentClock(snap, a))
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
		hud.infoLabel.Text = flagText(a.red, "Red") .. "  |  " .. flagText(a.blue, "Blue")
		hud.list.Visible = true
		hud.listLabel.Text = listText(a, localSid, "SCORE")
	elseif kind == "FREE_FOR_ALL" then
		hud.redBox.Visible = false
		hud.blueBox.Visible = false
		hud.clockLabel.Position = UDim2.fromOffset(0, 0)
		hud.clockLabel.Size = UDim2.fromScale(1, 1)
		hud.clockLabel.Text = formatClock(currentClock(snap, a))
		local limit = tonumber(a.hitLimit) or 0
		hud.infoLabel.Text = if limit > 0 then string.format("FIRST TO %d POINTS", limit) else "FREE FOR ALL"
		hud.listLabel.Text = listText(a, localSid, "SCORE")
	elseif kind == "THREE_STRIKES" then
		hud.bar.Visible = false
		hud.infoLabel.Text = "3 STRIKES BATTLE"
		hud.listLabel.Text = listText(a, localSid, "LIVES")
	end

	if a.over then
		local winner = a.winner
		local text = "MATCH OVER"
		local color = Color3.new(1, 1, 1)
		if kind == "SOCCER" or kind == "CAPTURE_THE_FLAG" then
			if winner == 0 then
				text, color = "RED TEAM WINS", RED
			elseif winner == 1 then
				text, color = "BLUE TEAM WINS", BLUE
			else
				text = "DRAW"
			end
		end
		showBanner(hud, text, color, 1e6)
	elseif hud.bannerUntil ~= 0 and os.clock() > hud.bannerUntil then
		hud.banner.Text = ""
		hud.bannerUntil = 0
	end
end

return ArenaHud
