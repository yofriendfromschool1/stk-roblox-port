--!strict
-- src/client/GrandPrixPanel.client.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/grand_prix_result_screen.cpp / race_result_gui.cpp (STK 1.5 rev 18627):
-- cumulative standings between Grand Prix races and the final podium. Data comes from the server's ModeState
-- remote (ModeDirector.gpRows); Continue asks the server for the next race (SessionCommand "GP_NEXT").

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./menu/ClassicSkin")
local ClientModeState = require("./ClientModeState")
local ClientSessionState = require("./ClientSessionState")
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

ClientModeState.init()

local gui = Instance.new("ScreenGui")
gui.Name = "OpenKartGrandPrixPanel"
gui.ResetOnSpawn = false
gui.DisplayOrder = 60
gui.IgnoreGuiInset = false
gui.ScreenInsets = Enum.ScreenInsets.DeviceSafeInsets
gui.Enabled = false
gui.Parent = playerGui

local card = Instance.new("Frame")
card.Name = "Card"
card.AnchorPoint = Vector2.new(0.5, 0.5)
card.Position = UDim2.fromScale(0.5, 0.5)
card.Size = UDim2.fromScale(0.86, 0.84)
card.BackgroundColor3 = Color3.fromRGB(14, 20, 34)
card.BackgroundTransparency = 0.12
card.BorderSizePixel = 0
card.Parent = gui
local cardLimit = Instance.new("UISizeConstraint")
cardLimit.MaxSize = Vector2.new(780, 560)
cardLimit.MinSize = Vector2.new(260, 220)
cardLimit.Parent = card
local cardCorner = Instance.new("UICorner")
cardCorner.CornerRadius = UDim.new(0, 12)
cardCorner.Parent = card
local cardStroke = Instance.new("UIStroke")
cardStroke.Color = Color3.fromRGB(255, 205, 40)
cardStroke.Thickness = 2
cardStroke.Parent = card

local function makeLabel(name: string, position: UDim2, size: UDim2, maxText: number): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.Name = name
	lbl.BackgroundTransparency = 1
	lbl.Position = position
	lbl.Size = size
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextScaled = true
	lbl.TextColor3 = Color3.fromRGB(245, 245, 250)
	lbl.TextStrokeTransparency = 0.5
	lbl.Text = ""
	lbl.Parent = card
	local limit = Instance.new("UITextSizeConstraint")
	limit.MaxTextSize = maxText
	limit.MinTextSize = 10
	limit.Parent = lbl
	return lbl
end

local title = makeLabel("Title", UDim2.fromScale(0.04, 0.03), UDim2.fromScale(0.92, 0.1), 34)
title.TextColor3 = Color3.fromRGB(255, 232, 130)
local subtitle = makeLabel("Subtitle", UDim2.fromScale(0.04, 0.13), UDim2.fromScale(0.92, 0.06), 20)

local podiumRow = Instance.new("Frame")
podiumRow.Name = "Podium"
podiumRow.BackgroundTransparency = 1
podiumRow.Position = UDim2.fromScale(0.04, 0.2)
podiumRow.Size = UDim2.fromScale(0.92, 0.2)
podiumRow.Visible = false
podiumRow.Parent = card
local podiumLayout = Instance.new("UIListLayout")
podiumLayout.FillDirection = Enum.FillDirection.Horizontal
podiumLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
podiumLayout.VerticalAlignment = Enum.VerticalAlignment.Bottom
podiumLayout.Padding = UDim.new(0.03, 0)
podiumLayout.SortOrder = Enum.SortOrder.LayoutOrder
podiumLayout.Parent = podiumRow

local list = Instance.new("ScrollingFrame")
list.Name = "Rows"
list.BackgroundTransparency = 1
list.BorderSizePixel = 0
list.Position = UDim2.fromScale(0.04, 0.22)
list.Size = UDim2.fromScale(0.92, 0.58)
list.ScrollBarThickness = 6
list.AutomaticCanvasSize = Enum.AutomaticSize.Y
list.CanvasSize = UDim2.fromOffset(0, 0)
list.Parent = card
local listLayout = Instance.new("UIListLayout")
listLayout.SortOrder = Enum.SortOrder.LayoutOrder
listLayout.Padding = UDim.new(0, 4)
listLayout.Parent = list

local continueBtn = ClassicSkin.makeGlassButton(
	card,
	"ContinueBtn",
	"Next race",
	UDim2.fromScale(0.5, 0.97),
	UDim2.fromScale(0.5, 0.12),
	function() end
)
continueBtn.AnchorPoint = Vector2.new(0.5, 1)
continueBtn.ZIndex = 5

local ORDINALS = { "1st", "2nd", "3rd" }

local rowFrames: { Frame } = {}

local function rowColor(isLocal: boolean, rank: number): Color3
	if isLocal then
		return Color3.fromRGB(80, 170, 255)
	end
	if rank == 1 then
		return Color3.fromRGB(255, 205, 40)
	end
	return Color3.fromRGB(255, 255, 255)
end

local function render()
	local snap = ClientModeState.get()
	local gp = if snap ~= nil then snap.gp else nil
	local shouldShow = gp ~= nil and (gp :: any).phase ~= "RACING" and ClientSessionState.get().phase == "RACING"
	gui.Enabled = shouldShow
	if not shouldShow or gp == nil then
		return
	end
	local isFinal = gp.phase == "FINAL"
	title.Text = "Grand Prix: " .. gp.cupName
	subtitle.Text = if isFinal
		then "Final standings"
		else string.format("Standings after race %d of %d", gp.raceIndex, gp.raceCount)
	ClassicSkin.setButtonText(continueBtn, if isFinal then "Back to menu" else "Next race")

	for _, f in rowFrames do
		f:Destroy()
	end
	table.clear(rowFrames)
	for _, c in podiumRow:GetChildren() do
		if c:IsA("Frame") then
			c:Destroy()
		end
	end

	local localId = tostring(localPlayer.UserId)
	podiumRow.Visible = isFinal
	list.Position = if isFinal then UDim2.fromScale(0.04, 0.42) else UDim2.fromScale(0.04, 0.22)
	list.Size = if isFinal then UDim2.fromScale(0.92, 0.38) else UDim2.fromScale(0.92, 0.58)

	if isFinal then
		-- Podium: 2nd, 1st, 3rd with the winner tallest (grand_prix_result_screen podium layout)
		local order = { 2, 1, 3 }
		local heights = { [1] = 1.0, [2] = 0.75, [3] = 0.6 }
		for slot, rank in order do
			local row = gp.rows[rank]
			if row ~= nil then
				local pod = Instance.new("Frame")
				pod.Name = "Podium_" .. tostring(rank)
				pod.LayoutOrder = slot
				pod.Size = UDim2.fromScale(0.28, heights[rank])
				pod.BackgroundColor3 = rowColor(row.id == localId, rank)
				pod.BackgroundTransparency = 0.55
				pod.BorderSizePixel = 0
				pod.Parent = podiumRow
				local label = Instance.new("TextLabel")
				label.BackgroundTransparency = 1
				label.Size = UDim2.fromScale(1, 1)
				label.Font = ClassicSkin.FONT_BODY
				label.TextScaled = true
				label.TextColor3 = Color3.fromRGB(255, 255, 255)
				label.TextStrokeTransparency = 0.4
				label.Text = string.format("%s\n%s\n%d pts", ORDINALS[rank], row.name, row.score)
				label.Parent = pod
				local limit = Instance.new("UITextSizeConstraint")
				limit.MaxTextSize = 22
				limit.MinTextSize = 8
				limit.Parent = label
			end
		end
	end

	for i, row in gp.rows do
		local frame = Instance.new("Frame")
		frame.Name = "Row_" .. tostring(i)
		frame.LayoutOrder = i
		frame.Size = UDim2.new(1, -8, 0, 34)
		frame.BackgroundColor3 = rowColor(row.id == localId, row.rank)
		frame.BackgroundTransparency = if row.id == localId then 0.6 else 0.88
		frame.BorderSizePixel = 0
		frame.Parent = list
		table.insert(rowFrames, frame)

		local function cell(x: number, w: number, text: string, align: Enum.TextXAlignment)
			local lbl = Instance.new("TextLabel")
			lbl.BackgroundTransparency = 1
			lbl.Position = UDim2.fromScale(x, 0)
			lbl.Size = UDim2.fromScale(w, 1)
			lbl.Font = ClassicSkin.FONT_BODY
			lbl.TextScaled = true
			lbl.TextXAlignment = align
			lbl.TextColor3 = Color3.fromRGB(245, 245, 250)
			lbl.Text = text
			lbl.Parent = frame
			local limit = Instance.new("UITextSizeConstraint")
			limit.MaxTextSize = 20
			limit.MinTextSize = 8
			limit.Parent = lbl
		end
		cell(0.02, 0.14, ORDINALS[row.rank] or (tostring(row.rank) .. "th"), Enum.TextXAlignment.Left)
		cell(0.18, 0.48, row.name, Enum.TextXAlignment.Left)
		cell(0.66, 0.16, if row.delta > 0 then "+" .. tostring(row.delta) else "", Enum.TextXAlignment.Right)
		cell(0.84, 0.14, tostring(row.score), Enum.TextXAlignment.Right)
	end
end

continueBtn.Activated:Connect(function()
	local snap = ClientModeState.get()
	local gp = if snap ~= nil then snap.gp else nil
	local remotes = ReplicatedStorage:FindFirstChild(GreyboxProtocol.REMOTES_FOLDER)
	local command = if remotes ~= nil then remotes:FindFirstChild("SessionCommand") else nil
	if command == nil or not command:IsA("RemoteEvent") or gp == nil then
		return
	end
	if gp.phase == "FINAL" then
		gui.Enabled = false
		ClientModeState.clear()
		command:FireServer("RETURN_TO_MENU")
	elseif gp.phase == "STANDINGS" then
		command:FireServer("GP_NEXT")
	end
end)

ClientModeState.subscribe(render)
ClientSessionState.subscribe(function()
	render()
end)
