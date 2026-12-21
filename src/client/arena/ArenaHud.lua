--!strict
-- src/client/arena/ArenaHud.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_gui.cpp soccer score / timer (L1071-L1160), battle lives / score list
-- (race_gui.cpp renderPlayerView battle section) and the CTF score bar (STK 1.5 rev 18627)
-- Match HUD for the battle and soccer modes, drawn from the server's ModeState `arena` snapshot. Plain text and
-- colour frames only (no images, no off-site text, Roblox Community Standards).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaData = require(Shared.track.ArenaData)
local ArenaHudState = require(Shared.hud.ArenaHudState)
local MenuIcons = require(Shared.menu.MenuIcons)
local BallCamHud = require("./BallCamHud")
local ClientModeState = require("../ClientModeState")
local ClientSessionState = require("../ClientSessionState")
local ResponsiveUI = require("../ui/ResponsiveUI")

export type Hud = {
	gui: ScreenGui,
	bar: Frame,
	redBox: Frame,
	blueBox: Frame,
	redLabel: TextLabel,
	blueLabel: TextLabel,
	clockLabel: TextLabel,
	infoLabel: TextLabel,
	carrierBar: Frame,
	redFlagLabel: TextLabel,
	blueFlagLabel: TextLabel,
	list: Frame,
	listLabel: TextLabel,
	banner: TextLabel,
	objectiveBar: Frame, -- scripted map banners, bottom centre: objective with a trophy, tip just above it
	objectiveLabel: TextLabel,
	tipBar: Frame,
	tipLabel: TextLabel,
	ballCam: BallCamHud.Widgets,
	state: ArenaHudState.State,
	written: { [string]: any }, -- last value written to the widgets stepped every frame (writes only on a change)
	setClockLayout: (centered: boolean) -> (),
	setBannerColor: (r: number, g: number, b: number) -> (),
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

function ArenaHud.reset(hud: Hud)
	local view = ArenaHudState.compute("MENU", nil, "", 0, 0, hud.state)
	ArenaHudState.applyToWidgets(hud, view)
end

function ArenaHud.create(): Hud
	local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui")
	local existing = playerGui:FindFirstChild("ArenaHud")
	if existing then
		existing:Destroy()
	end
	local gui = ResponsiveUI.createContentGui("ArenaHud", 20)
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
	bar.Visible = false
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
	redBox.Visible = false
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
	blueBox.Visible = false
	blueBox.Parent = bar
	local blueCorner = Instance.new("UICorner")
	blueCorner.CornerRadius = UDim.new(0, 6)
	blueCorner.Parent = blueBox
	local blueLabel = label(blueBox, "Score", UDim2.fromScale(1, 1), UDim2.fromScale(0, 0), 30)

	local clockLabel = label(bar, "Clock", UDim2.new(1, -208, 1, 0), UDim2.fromOffset(104, 0), 26)
	clockLabel.Visible = false
	local infoLabel = label(gui, "Info", UDim2.fromOffset(360, 22), UDim2.new(0.5, -180, 0, 62), 16)
	infoLabel.Visible = false

	local carrierBar = Instance.new("Frame")
	carrierBar.Name = "CarrierBar"
	carrierBar.AnchorPoint = Vector2.new(0.5, 0)
	carrierBar.Position = UDim2.new(0.5, 0, 0, 64)
	carrierBar.Size = UDim2.fromOffset(420, 24)
	carrierBar.BackgroundTransparency = 1
	carrierBar.BorderSizePixel = 0
	carrierBar.Visible = false
	carrierBar.Parent = gui

	local function makeFlagPill(name: string, xPos: UDim2, anchorX: number, color: Color3): TextLabel
		local pill = Instance.new("Frame")
		pill.Name = name
		pill.AnchorPoint = Vector2.new(anchorX, 0)
		pill.Position = xPos
		pill.Size = UDim2.fromOffset(204, 24)
		pill.BackgroundColor3 = PANEL
		pill.BackgroundTransparency = 0.25
		pill.BorderSizePixel = 0
		pill.Parent = carrierBar
		local pc = Instance.new("UICorner")
		pc.CornerRadius = UDim.new(0, 6)
		pc.Parent = pill

		local swatch = Instance.new("Frame")
		swatch.Name = "FlagSwatch"
		swatch.BackgroundColor3 = color
		swatch.BorderSizePixel = 0
		swatch.Position = UDim2.fromOffset(6, 5)
		swatch.Size = UDim2.fromOffset(10, 14)
		swatch.Parent = pill
		local sc = Instance.new("UICorner")
		sc.CornerRadius = UDim.new(0, 2)
		sc.Parent = swatch

		local lbl = label(pill, "Status", UDim2.new(1, -24, 1, 0), UDim2.fromOffset(22, 0), 13)
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		return lbl
	end

	local redFlagLabel = makeFlagPill("RedFlagPill", UDim2.fromOffset(0, 0), 0, RED)
	local blueFlagLabel = makeFlagPill("BlueFlagPill", UDim2.fromScale(1, 0), 1, BLUE)

	-- Park SCORE / LIVES list on the top-right below GlobalTimer so it never overlaps Menu or PlayerIconsList.
	local list = Instance.new("Frame")
	list.Name = "List"
	list.AnchorPoint = Vector2.new(1, 0)
	list.Position = UDim2.new(1, -12, 0, 56)
	list.Size = UDim2.fromOffset(172, 22)
	list.AutomaticSize = Enum.AutomaticSize.Y
	list.BackgroundColor3 = PANEL
	list.BackgroundTransparency = 0.35
	list.BorderSizePixel = 0
	list.Visible = false
	list.Parent = gui
	local listCorner = Instance.new("UICorner")
	listCorner.CornerRadius = UDim.new(0, 8)
	listCorner.Parent = list
	local listLabel = label(list, "Rows", UDim2.new(1, -16, 0, 0), UDim2.fromOffset(8, 4), 14)
	listLabel.AutomaticSize = Enum.AutomaticSize.Y
	listLabel.TextXAlignment = Enum.TextXAlignment.Left
	listLabel.TextYAlignment = Enum.TextYAlignment.Top
	listLabel.RichText = true

	local banner = label(gui, "Banner", UDim2.fromOffset(640, 90), UDim2.new(0.5, -320, 0.28, 0), 64)
	banner.Font = Enum.Font.GothamBlack
	banner.TextStrokeTransparency = 0.2
	banner.Visible = false

	local function makeScriptBar(name: string, bottom: number, textLeft: number): (Frame, TextLabel)
		local frame = Instance.new("Frame")
		frame.Name = name
		frame.AnchorPoint = Vector2.new(0.5, 1)
		frame.Position = UDim2.new(0.5, 0, 1, -bottom)
		frame.Size = UDim2.fromOffset(520, 30)
		frame.BackgroundColor3 = PANEL
		frame.BackgroundTransparency = 0.25
		frame.BorderSizePixel = 0
		frame.Visible = false
		frame.Parent = gui
		local frameCorner = Instance.new("UICorner")
		frameCorner.CornerRadius = UDim.new(0, 8)
		frameCorner.Parent = frame
		local text = label(frame, "Text", UDim2.new(1, -textLeft - 8, 1, -6), UDim2.fromOffset(textLeft, 3), 15)
		text.TextScaled = true
		local limit = Instance.new("UITextSizeConstraint")
		limit.MaxTextSize = 15
		limit.Parent = text
		return frame, text
	end
	local objectiveBar, objectiveLabel = makeScriptBar("ObjectiveBar", 8, 40)
	local tipBar, tipLabel = makeScriptBar("TipBar", 42, 8)
	local trophy = Instance.new("ImageLabel")
	trophy.Name = "Trophy"
	trophy.BackgroundTransparency = 1
	trophy.Position = UDim2.fromOffset(10, 3)
	trophy.Size = UDim2.fromOffset(24, 24)
	trophy.Image = MenuIcons.CupGold
	trophy.Parent = objectiveBar

	local hud: Hud = {
		gui = gui,
		bar = bar,
		redBox = redBox,
		blueBox = blueBox,
		redLabel = redLabel,
		blueLabel = blueLabel,
		clockLabel = clockLabel,
		infoLabel = infoLabel,
		carrierBar = carrierBar,
		redFlagLabel = redFlagLabel,
		blueFlagLabel = blueFlagLabel,
		list = list,
		listLabel = listLabel,
		banner = banner,
		objectiveBar = objectiveBar,
		objectiveLabel = objectiveLabel,
		tipBar = tipBar,
		tipLabel = tipLabel,
		ballCam = BallCamHud.create(gui),
		state = ArenaHudState.createState(),
		written = {},
		setClockLayout = function(centered: boolean)
			if centered then
				clockLabel.Position = UDim2.fromOffset(0, 0)
				clockLabel.Size = UDim2.fromScale(1, 1)
			else
				clockLabel.Position = UDim2.fromOffset(104, 0)
				clockLabel.Size = UDim2.new(1, -208, 1, 0)
			end
		end,
		setBannerColor = function(r: number, g: number, b: number)
			banner.TextColor3 = Color3.fromRGB(r, g, b)
		end,
	}

	ClientSessionState.subscribe(function(session)
		if session.phase ~= "RACING" then
			ArenaHud.reset(hud)
		end
	end)

	return hud
end

function ArenaHud.step(hud: Hud)
	local phase = ClientSessionState.get().phase
	local snap = ClientModeState.get()
	local localSid = tostring(Players.LocalPlayer.UserId)
	local safeH = hud.gui.AbsoluteSize.Y
	if safeH > 0 then
		local listY = math.max(54, math.ceil(safeH * 0.065) + 8)
		if hud.written.listY ~= listY then
			hud.written.listY = listY
			hud.list.Position = UDim2.new(1, -12, 0, listY)
		end
	end
	local view =
		ArenaHudState.compute(phase, snap :: any, localSid, Workspace:GetServerTimeNow(), os.clock(), hud.state)
	ArenaHudState.applyToWidgets(hud, view)
	local match = if phase == "RACING" and snap ~= nil then (snap :: any).arena else nil
	local messages = nil
	if match ~= nil and match.over ~= true and type(match.trackId) == "string" then
		local data = ArenaData.get(match.trackId)
		messages = if data ~= nil then data.messages else nil
	end
	local objective, tip = ArenaHudState.scriptBanner(messages, os.clock())
	local written = hud.written
	if written.objective ~= objective then
		written.objective = objective
		hud.objectiveLabel.Text = objective
		hud.objectiveBar.Visible = objective ~= ""
	end
	if written.tip ~= tip then
		written.tip = tip
		hud.tipLabel.Text = tip
		hud.tipBar.Visible = tip ~= ""
	end
	BallCamHud.step(hud.ballCam, hud.gui)
end

return ArenaHud
