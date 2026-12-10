--!strict
-- src/client/menu/AchievementsPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from data/gui/screens/online/achievements.stkgui and achievement_progress_dialog.stkgui
-- (STK 1.5 rev 18627): summary header, category tabs and a scrolling list of cards with live progress.
-- Plain text only: no URLs on this screen (Roblox policy, AGENTS.md).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("./ClassicSkin")
local ClientAchievementState = require("../ClientAchievementState")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local AchievementDefs = require(Shared.achievements.AchievementDefs)
local AchievementViewModel = require(Shared.achievements.AchievementViewModel)
local MenuIcons = require(Shared.menu.MenuIcons)
local ResponsiveMath = require(Shared.ui.ResponsiveMath)

export type Handle = {
	refresh: () -> (),
	applyLayout: () -> (),
}

local AchievementsPanel = {}

local TAB_LABELS = {
	all = "All",
	trophies = "Trophies (Bronze-Plat)",
	racing = "Racing",
	items = "Items & Skills",
	battle = "Battle & Soccer",
	online = "Online",
}

local function tierColor(tier: string): Color3
	local rgb = AchievementViewModel.TIER_RGB[tier] or AchievementViewModel.TIER_RGB.bronze
	return Color3.fromRGB(rgb[1], rgb[2], rgb[3])
end

local function tierIcon(tier: string): string
	return (MenuIcons :: any)[AchievementViewModel.TIER_ICON_KEY[tier] or "CupBronze"] or ""
end

local function text(parent: Instance, name: string, pos: UDim2, size: UDim2, maxText: number, z: number): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.Position = pos
	l.Size = size
	l.Font = ClassicSkin.FONT_BODY
	l.TextScaled = true
	l.TextWrapped = true
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextColor3 = Color3.fromRGB(240, 240, 248)
	l.ZIndex = z
	l:SetAttribute("OpenKartSkinRole", "BodyText")
	l.Parent = parent
	local c = Instance.new("UITextSizeConstraint")
	c.MaxTextSize = maxText
	c.MinTextSize = 8
	c.Parent = l
	return l
end

local function bar(parent: Instance, pos: UDim2, size: UDim2, z: number): (Frame, Frame)
	local back = Instance.new("Frame")
	back.Name = "Bar"
	back.Position = pos
	back.Size = size
	back.BackgroundColor3 = Color3.fromRGB(34, 40, 58)
	back.BorderSizePixel = 0
	back.ZIndex = z
	back.Parent = parent
	local bc = Instance.new("UICorner")
	bc.CornerRadius = UDim.new(0, 4)
	bc.Parent = back
	local fill = Instance.new("Frame")
	fill.Name = "Fill"
	fill.Size = UDim2.fromScale(0, 1)
	fill.BackgroundColor3 = Color3.fromRGB(120, 200, 120)
	fill.BorderSizePixel = 0
	fill.ZIndex = z + 1
	fill.Parent = back
	local fc = Instance.new("UICorner")
	fc.CornerRadius = UDim.new(0, 4)
	fc.Parent = fill
	return back, fill
end

function AchievementsPanel.create(
	screenFrame: Frame,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> (),
	getDeviceClass: () -> ResponsiveMath.DeviceClass
): Handle
	local category = "all"
	local box = ClassicSkin.makeGlassBox(
		screenFrame,
		"AchievementsBox",
		UDim2.fromScale(0.04, 0.11),
		UDim2.fromScale(0.92, 0.80),
		8
	)

	-- Summary header: X / Y unlocked + completion bar, and Bronze / Silver / Gold / Platinum cup counts.
	local header = Instance.new("Frame")
	header.Name = "Summary"
	header.BackgroundTransparency = 1
	header.Position = UDim2.fromOffset(12, 8)
	header.Size = UDim2.new(1, -24, 0, 62)
	header.ZIndex = 12
	header.Parent = box
	local countLbl = text(header, "Count", UDim2.fromOffset(0, 0), UDim2.new(0.5, 0, 0, 28), 22, 13)
	local totalBar, totalFill = bar(header, UDim2.fromOffset(0, 36), UDim2.new(0.5, -8, 0, 14), 13)
	totalBar.Name = "CompletionBar"
	local cupRow = Instance.new("Frame")
	cupRow.Name = "CupCounts"
	cupRow.BackgroundTransparency = 1
	cupRow.AnchorPoint = Vector2.new(1, 0)
	cupRow.Position = UDim2.fromScale(1, 0)
	cupRow.Size = UDim2.fromScale(0.5, 1)
	cupRow.ZIndex = 12
	cupRow.Parent = header
	local cupLayout = Instance.new("UIListLayout")
	cupLayout.FillDirection = Enum.FillDirection.Horizontal
	cupLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
	cupLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	cupLayout.Padding = UDim.new(0, 6)
	cupLayout.SortOrder = Enum.SortOrder.LayoutOrder
	cupLayout.Parent = cupRow
	local cupCounts: { [string]: TextLabel } = {}
	for i, tier in AchievementDefs.TIERS do
		local cell = Instance.new("Frame")
		cell.Name = "Cup_" .. tier
		cell.LayoutOrder = i
		cell.BackgroundTransparency = 1
		cell.Size = UDim2.new(0, 64, 1, 0)
		cell.ZIndex = 12
		cell.Parent = cupRow
		local img = Instance.new("ImageLabel")
		img.BackgroundTransparency = 1
		img.Position = UDim2.fromOffset(0, 2)
		img.Size = UDim2.fromOffset(40, 40)
		img.Image = tierIcon(tier)
		img.ScaleType = Enum.ScaleType.Fit
		img.ZIndex = 13
		img.Parent = cell
		local n = text(cell, "N", UDim2.fromOffset(40, 6), UDim2.fromOffset(24, 28), 20, 13)
		n.TextColor3 = tierColor(tier)
		cupCounts[tier] = n
	end

	-- Category tabs (horizontal scroller so they never overflow a phone screen).
	local tabRow = Instance.new("ScrollingFrame")
	tabRow.Name = "TabRow"
	tabRow.BackgroundTransparency = 1
	tabRow.BorderSizePixel = 0
	tabRow.Position = UDim2.fromOffset(12, 76)
	tabRow.Size = UDim2.new(1, -24, 0, 40)
	tabRow.ScrollBarThickness = 0
	tabRow.ScrollingDirection = Enum.ScrollingDirection.X
	tabRow.AutomaticCanvasSize = Enum.AutomaticSize.X
	tabRow.CanvasSize = UDim2.new()
	tabRow.ZIndex = 12
	tabRow.Parent = box
	local tabLayout = Instance.new("UIListLayout")
	tabLayout.FillDirection = Enum.FillDirection.Horizontal
	tabLayout.Padding = UDim.new(0, 6)
	tabLayout.SortOrder = Enum.SortOrder.LayoutOrder
	tabLayout.Parent = tabRow
	local tabButtons: { [string]: TextButton } = {}

	local list = Instance.new("ScrollingFrame")
	list.Name = "List"
	list.BackgroundTransparency = 1
	list.BorderSizePixel = 0
	list.Position = UDim2.fromOffset(12, 122)
	list.Size = UDim2.new(1, -24, 1, -132)
	list.ScrollBarThickness = 6
	list.AutomaticCanvasSize = Enum.AutomaticSize.Y
	list.CanvasSize = UDim2.new()
	list.ZIndex = 12
	list.Parent = box
	local listLayout = Instance.new("UIListLayout")
	listLayout.Padding = UDim.new(0, 6)
	listLayout.SortOrder = Enum.SortOrder.LayoutOrder
	listLayout.Parent = list

	local cards: { [string]: Frame } = {}
	local function cardHeight(): number
		return if getDeviceClass() == "phone" then 72 else 84
	end

	local function render()
		local snap = ClientAchievementState.getSnapshot()
		local sum = AchievementViewModel.summary(snap)
		countLbl.Text = string.format("%d / %d unlocked", sum.count, sum.total)
		totalFill.Size = UDim2.fromScale(sum.fraction, 1)
		for tier, lbl in cupCounts do
			lbl.Text = tostring(sum.tiers[tier] or 0)
		end
		for _, c in cards do
			c:Destroy()
		end
		table.clear(cards)
		for i, card in AchievementViewModel.cards(snap, category) do
			local row = Instance.new("Frame")
			row.Name = "Card_" .. card.id
			row.LayoutOrder = i
			row.Size = UDim2.new(1, -8, 0, cardHeight())
			row.BackgroundColor3 = if card.unlocked then Color3.fromRGB(30, 42, 66) else Color3.fromRGB(20, 24, 36)
			row.BackgroundTransparency = 0.1
			row.BorderSizePixel = 0
			row.ZIndex = 13
			row.Parent = list
			local rc = Instance.new("UICorner")
			rc.CornerRadius = UDim.new(0, 8)
			rc.Parent = row
			local rs = Instance.new("UIStroke")
			rs.Color = if card.unlocked then tierColor(card.tier) else Color3.fromRGB(60, 66, 84)
			rs.Thickness = if card.unlocked then 2 else 1
			rs.Parent = row
			-- Tier icon: lit when unlocked, greyed out while locked.
			local icon = Instance.new("ImageLabel")
			icon.Name = "TierIcon"
			icon.BackgroundTransparency = 1
			icon.AnchorPoint = Vector2.new(0, 0.5)
			icon.Position = UDim2.new(0, 8, 0.5, 0)
			icon.Size = UDim2.fromOffset(52, 52)
			icon.Image = tierIcon(card.tier)
			icon.ScaleType = Enum.ScaleType.Fit
			icon.ImageColor3 = if card.unlocked then Color3.new(1, 1, 1) else Color3.fromRGB(70, 70, 76)
			icon.ImageTransparency = if card.unlocked then 0 else 0.35
			icon.ZIndex = 14
			icon.Parent = row
			local title = text(row, "Title", UDim2.fromOffset(68, 5), UDim2.new(1, -190, 0, 22), 18, 14)
			title.Text = card.name
			title.TextColor3 = if card.unlocked then tierColor(card.tier) else Color3.fromRGB(190, 194, 208)
			local desc = text(row, "Desc", UDim2.fromOffset(68, 28), UDim2.new(1, -80, 0, 26), 13, 14)
			desc.Text = card.description
			desc.TextColor3 = Color3.fromRGB(190, 196, 214)
			desc.TextYAlignment = Enum.TextYAlignment.Top
			local _, fill = bar(row, UDim2.new(0, 68, 1, -16), UDim2.new(1, -170, 0, 8), 14)
			fill.Size = UDim2.fromScale(card.fraction, 1)
			fill.BackgroundColor3 = if card.unlocked then tierColor(card.tier) else Color3.fromRGB(110, 150, 220)
			local prog = text(row, "Progress", UDim2.new(1, -96, 1, -22), UDim2.fromOffset(88, 16), 12, 14)
			prog.TextXAlignment = Enum.TextXAlignment.Right
			prog.Text = AchievementViewModel.progressText(card)
			if card.hasBadge then
				local pill = text(row, "BadgeTag", UDim2.new(1, -108, 0, 6), UDim2.fromOffset(100, 16), 11, 14)
				pill.TextXAlignment = Enum.TextXAlignment.Right
				pill.Text = if card.unlocked then "Roblox Badge: earned" else "Roblox Badge"
				pill.TextColor3 = Color3.fromRGB(120, 200, 255)
			end
			cards[card.id] = row
		end
	end

	for i, cat in AchievementDefs.CATEGORIES do
		local btn = ClassicSkin.makeGlassButton(
			tabRow,
			"Tab_" .. cat.id,
			TAB_LABELS[cat.id] or cat.label,
			UDim2.fromOffset(0, 0),
			UDim2.fromOffset(if cat.id == "trophies" then 170 else 118, 36),
			trackConn
		)
		btn.LayoutOrder = i
		enforceMinTarget(btn)
		tabButtons[cat.id] = btn
		trackConn(btn.Activated:Connect(function()
			category = cat.id
			for id, b in tabButtons do
				ClassicSkin.setButtonSelected(b, id == category)
			end
			render()
		end))
	end
	ClassicSkin.setButtonSelected(tabButtons.all, true)

	ClientAchievementState.onChanged(function()
		if box.Parent ~= nil then
			render()
		end
	end)
	render()

	return {
		refresh = function()
			ClientAchievementState.refresh()
			render()
		end,
		applyLayout = function()
			local h = cardHeight()
			for _, row in cards do
				row.Size = UDim2.new(1, -8, 0, h)
			end
		end,
	}
end

return AchievementsPanel
