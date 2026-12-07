--!strict
-- src/client/menu/RankingsPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from data/gui/screens/online/player_rankings_dialog.stkgui and
-- src/states_screens/dialogs/player_rankings_dialog.cpp:L43-L188 (STK 1.5);
-- Global Top 50 Ranked Leaderboard + local player summary bar for the Main Menu.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("./ClassicSkin")
local ClientRankingState = require("../ClientRankingState")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local MenuIcons = require(Shared.menu.MenuIcons)
local RankingEngine = require(Shared.ranking.RankingEngine)
local RankingStoreCore = require(Shared.ranking.RankingStoreCore)
local ResponsiveMath = require(Shared.ui.ResponsiveMath)

export type Handle = {
	refresh: (forceRefresh: boolean?) -> (),
	applyLayout: () -> (),
}

local RankingsPanel = {}

local DESKTOP_WEIGHTS = { 0.12, 0.38, 0.18, 0.14, 0.18 }
local PHONE_WEIGHTS = { 0.13, 0.39, 0.19, 0.12, 0.17 }

local function localUserId(): number
	local p = Players.LocalPlayer
	if p == nil then
		return 1
	end
	return if p.UserId ~= 0 then p.UserId else 1
end

function RankingsPanel.create(
	screenFrame: Frame,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> (),
	getDeviceClass: () -> ResponsiveMath.DeviceClass
): Handle
	-- Top-right Refresh icon button in the header strip (aligned cleanly right of Header 0.15..0.85)
	local refreshBtn = Instance.new("ImageButton")
	refreshBtn.Name = "RefreshButton"
	refreshBtn.AnchorPoint = Vector2.new(1, 0)
	refreshBtn.Position = UDim2.fromScale(0.98, 0.01)
	refreshBtn.Size = UDim2.fromScale(0.085, 0.085)
	refreshBtn.SizeConstraint = Enum.SizeConstraint.RelativeYY
	refreshBtn.BackgroundTransparency = 1
	refreshBtn.BorderSizePixel = 0
	ClassicSkin.setMenuIcon(refreshBtn, "Restart")
	refreshBtn.ScaleType = Enum.ScaleType.Fit
	refreshBtn.ZIndex = 16
	refreshBtn.Parent = screenFrame
	enforceMinTarget(refreshBtn)

	-- Main leaderboard glass box
	local tableBox = ClassicSkin.makeGlassBox(
		screenFrame,
		"RankingsBox",
		UDim2.fromScale(0.04, 0.11),
		UDim2.fromScale(0.92, 0.72),
		8
	)

	local headerRow = Instance.new("Frame")
	headerRow.Name = "HeaderRow"
	headerRow.BackgroundTransparency = 1
	headerRow.Position = UDim2.fromOffset(12, 8)
	headerRow.Size = UDim2.new(1, -24, 0, 28)
	headerRow.ZIndex = 12
	headerRow.Parent = tableBox

	local COL_TITLES = { "Rank", "Player", "Points", "Races", "Best" }
	local COL_ALIGNS = {
		Enum.TextXAlignment.Left,
		Enum.TextXAlignment.Left,
		Enum.TextXAlignment.Right,
		Enum.TextXAlignment.Right,
		Enum.TextXAlignment.Right,
	}
	local headerLabels: { TextLabel } = table.create(5)
	for i = 1, 5 do
		local lbl = Instance.new("TextLabel")
		lbl.Name = "Col_" .. COL_TITLES[i]
		lbl.BackgroundTransparency = 1
		lbl.Font = ClassicSkin.FONT_TITLE
		lbl.TextSize = 15
		lbl.TextColor3 = ClassicSkin.COLOR_HEADER_BOTTOM
		lbl.TextStrokeColor3 = Color3.fromRGB(35, 16, 0)
		lbl.TextStrokeTransparency = 0.25
		lbl.TextXAlignment = COL_ALIGNS[i]
		lbl.Text = COL_TITLES[i]
		lbl.ZIndex = 13
		lbl.Parent = headerRow
		headerLabels[i] = lbl
	end

	local divider = Instance.new("Frame")
	divider.Name = "HeaderDivider"
	divider.Position = UDim2.fromOffset(10, 38)
	divider.Size = UDim2.new(1, -20, 0, 1)
	divider.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	divider.BackgroundTransparency = 0.75
	divider.BorderSizePixel = 0
	divider.ZIndex = 12
	divider.Parent = tableBox

	local rowsScroll = Instance.new("ScrollingFrame")
	rowsScroll.Name = "RowsScroll"
	rowsScroll.Position = UDim2.fromOffset(10, 42)
	rowsScroll.Size = UDim2.new(1, -20, 1, -50)
	rowsScroll.BackgroundTransparency = 1
	rowsScroll.BorderSizePixel = 0
	rowsScroll.ScrollBarThickness = 6
	rowsScroll.ScrollingDirection = Enum.ScrollingDirection.Y
	rowsScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	rowsScroll.CanvasSize = UDim2.fromScale(0, 0)
	rowsScroll.ClipsDescendants = true
	rowsScroll.ZIndex = 12
	rowsScroll.Parent = tableBox

	local rowsLayout = Instance.new("UIListLayout")
	rowsLayout.SortOrder = Enum.SortOrder.LayoutOrder
	rowsLayout.Padding = UDim.new(0, 4)
	rowsLayout.Parent = rowsScroll

	local emptyLabel = Instance.new("TextLabel")
	emptyLabel.Name = "EmptyLabel"
	emptyLabel.BackgroundTransparency = 1
	emptyLabel.Size = UDim2.new(1, 0, 0, 64)
	emptyLabel.Font = ClassicSkin.FONT_BODY
	emptyLabel.TextSize = 16
	emptyLabel.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	emptyLabel.TextWrapped = true
	emptyLabel.Text = "Loading global rankings..."
	emptyLabel.ZIndex = 13
	emptyLabel.Parent = rowsScroll

	-- Highlighted bottom local-player summary bar
	local summaryBar = ClassicSkin.makeGlassBox(
		screenFrame,
		"LocalSummaryBar",
		UDim2.fromScale(0.04, 0.85),
		UDim2.fromScale(0.92, 0.12),
		8
	)
	local summaryAccent = Instance.new("Frame")
	summaryAccent.Name = "Accent"
	summaryAccent.Position = UDim2.fromOffset(6, 6)
	summaryAccent.Size = UDim2.new(0, 5, 1, -12)
	summaryAccent.BackgroundColor3 = Color3.fromRGB(255, 212, 72)
	summaryAccent.BorderSizePixel = 0
	summaryAccent.ZIndex = 12
	summaryAccent.Parent = summaryBar
	local accentCorner = Instance.new("UICorner")
	accentCorner.CornerRadius = UDim.new(0, 3)
	accentCorner.Parent = summaryAccent

	local summaryTitle = Instance.new("TextLabel")
	summaryTitle.Name = "YourRankTitle"
	summaryTitle.BackgroundTransparency = 1
	summaryTitle.Position = UDim2.new(0, 18, 0.08, 0)
	summaryTitle.Size = UDim2.new(0.60, -18, 0.36, 0)
	summaryTitle.Font = ClassicSkin.FONT_TITLE
	summaryTitle.TextScaled = true
	summaryTitle.TextXAlignment = Enum.TextXAlignment.Left
	summaryTitle.TextColor3 = ClassicSkin.COLOR_TEXT_BRIGHT
	summaryTitle.Text = "Your Global Standing"
	summaryTitle.ZIndex = 13
	summaryTitle.Parent = summaryBar
	local titleLim = Instance.new("UITextSizeConstraint")
	titleLim.MaxTextSize = 16
	titleLim.Parent = summaryTitle

	local storageLbl = Instance.new("TextLabel")
	storageLbl.Name = "StorageMode"
	storageLbl.BackgroundTransparency = 1
	storageLbl.Position = UDim2.fromScale(0.62, 0.08)
	storageLbl.Size = UDim2.new(0.36, -8, 0.36, 0)
	storageLbl.Font = ClassicSkin.FONT_BODY
	storageLbl.TextScaled = true
	storageLbl.TextXAlignment = Enum.TextXAlignment.Right
	storageLbl.TextColor3 = Color3.fromRGB(165, 210, 255)
	storageLbl.Text = "Global Leaderboard"
	storageLbl.ZIndex = 13
	storageLbl.Parent = summaryBar
	local stLim = Instance.new("UITextSizeConstraint")
	stLim.MaxTextSize = 13
	stLim.Parent = storageLbl

	local summaryStats = Instance.new("TextLabel")
	summaryStats.Name = "YourRankStats"
	summaryStats.BackgroundTransparency = 1
	summaryStats.Position = UDim2.new(0, 18, 0.46, 0)
	summaryStats.Size = UDim2.new(1, -28, 0.46, 0)
	summaryStats.Font = ClassicSkin.FONT_BODY
	summaryStats.TextScaled = true
	summaryStats.TextXAlignment = Enum.TextXAlignment.Left
	summaryStats.TextTruncate = Enum.TextTruncate.AtEnd
	summaryStats.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	summaryStats.Text = "Rank: #50+   |   Points: 1300   |   Best: 1300   |   Races: 0"
	summaryStats.ZIndex = 13
	summaryStats.Parent = summaryBar
	local statsLim = Instance.new("UITextSizeConstraint")
	statsLim.MaxTextSize = 18
	statsLim.Parent = summaryStats

	local rowCells: { { TextLabel } } = {}
	local lastResponse: RankingStoreCore.LeaderboardResponse? = nil

	local function activeWeights(): { number }
		return if getDeviceClass() == "phone" then PHONE_WEIGHTS else DESKTOP_WEIGHTS
	end

	local function layoutColumns(labels: { TextLabel }, weights: { number })
		local x = 0.0
		for i = 1, 5 do
			local w = weights[i]
			labels[i].Position = UDim2.fromScale(x, 0)
			labels[i].Size = UDim2.fromScale(w, 1)
			x += w
		end
	end

	local function applyLayout()
		local weights = activeWeights()
		layoutColumns(headerLabels, weights)
		for _, cells in ipairs(rowCells) do
			layoutColumns(cells, weights)
		end
	end

	local function renderResponse(resp: RankingStoreCore.LeaderboardResponse?)
		lastResponse = resp
		for _, child in ipairs(rowsScroll:GetChildren()) do
			if child:IsA("Frame") then
				child:Destroy()
			end
		end
		table.clear(rowCells)

		local entries: { RankingStoreCore.LeaderboardEntry } = if resp ~= nil then resp.entries else {}
		emptyLabel.Visible = (#entries == 0)
		if #entries == 0 then
			emptyLabel.Text = if resp == nil
				then "Loading global rankings..."
				else "No ranked races recorded yet. Play an Online Ranked race!"
		end

		local myUid = localUserId()
		local weights = activeWeights()
		for idx, entry in ipairs(entries) do
			local row = Instance.new("Frame")
			row.Name = "RankRow_" .. tostring(idx)
			row.LayoutOrder = idx
			row.Size = UDim2.new(1, -6, 0, 34)
			row.BorderSizePixel = 0
			row.ZIndex = 13
			row.Parent = rowsScroll

			local isLocal = (entry.userId == myUid)
			if isLocal then
				row.BackgroundColor3 = Color3.fromRGB(65, 145, 240)
				row.BackgroundTransparency = 0.62
			elseif entry.rank == 1 then
				row.BackgroundColor3 = Color3.fromRGB(255, 200, 60)
				row.BackgroundTransparency = 0.72
			elseif entry.rank == 2 then
				row.BackgroundColor3 = Color3.fromRGB(205, 215, 230)
				row.BackgroundTransparency = 0.78
			elseif entry.rank == 3 then
				row.BackgroundColor3 = Color3.fromRGB(215, 145, 85)
				row.BackgroundTransparency = 0.78
			else
				row.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
				row.BackgroundTransparency = if idx % 2 == 0 then 0.88 else 0.93
			end
			local corner = Instance.new("UICorner")
			corner.CornerRadius = UDim.new(0, 6)
			corner.Parent = row

			local values = {
				"#" .. tostring(entry.rank),
				if isLocal then (entry.displayName .. " (You)") else entry.displayName,
				tostring(RankingEngine.displayPoints(entry.points)),
				tostring(entry.racesPlayed),
				tostring(RankingEngine.displayPoints(entry.maxPoints)),
			}
			local cells: { TextLabel } = table.create(5)
			local x = 0.0
			for c = 1, 5 do
				local cell = Instance.new("TextLabel")
				cell.Name = "Cell_" .. tostring(c)
				cell.BackgroundTransparency = 1
				cell.Position = UDim2.fromScale(x, 0)
				cell.Size = UDim2.fromScale(weights[c], 1)
				cell.Font = if c == 1 or c == 3 then ClassicSkin.FONT_TITLE else ClassicSkin.FONT_BODY
				cell.TextSize = 15
				cell.TextXAlignment = COL_ALIGNS[c]
				cell.TextTruncate = Enum.TextTruncate.AtEnd
				cell.TextColor3 = if c == 1 and entry.rank <= 3
					then Color3.fromRGB(255, 230, 110)
					else ClassicSkin.COLOR_TEXT_FOCUSED
				cell.TextStrokeTransparency = 0.35
				cell.Text = "  " .. values[c] .. "  "
				cell.ZIndex = 14
				cell.Parent = row
				cells[c] = cell
				x += weights[c]
			end
			table.insert(rowCells, cells)
		end

		local lp = if resp ~= nil then resp.localPlayer else ClientRankingState.getLocalProfile()
		if lp ~= nil then
			local rankStr = if lp.rank ~= nil and lp.rank > 0 then ("#" .. tostring(lp.rank)) else "#50+"
			summaryStats.Text = string.format(
				"Rank: %s   |   Points: %d   |   Best: %d   |   Races: %d",
				rankStr,
				RankingEngine.displayPoints(lp.points),
				RankingEngine.displayPoints(lp.maxPoints),
				lp.racesPlayed
			)
		end
		if resp ~= nil then
			storageLbl.Text = if resp.storageMode == "cloud" then "Global Cloud" else "Session Mode"
		end
	end

	local loading = false
	local function refresh(forceRefresh: boolean?)
		if loading then
			return
		end
		loading = true
		if lastResponse == nil then
			emptyLabel.Text = "Loading global rankings..."
		end
		task.spawn(function()
			local resp = ClientRankingState.fetchLeaderboard(forceRefresh == true)
			loading = false
			renderResponse(resp)
		end)
	end

	trackConn(refreshBtn.Activated:Connect(function()
		refresh(true)
	end))

	local _unusedIcon = MenuIcons.ModeGP
	applyLayout()

	return {
		refresh = refresh,
		applyLayout = applyLayout,
	}
end

return RankingsPanel
