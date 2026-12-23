--!strict
-- src/client/menu/AddonsPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Add-Ons browser (STK "Add-ons" screen equivalent): tabs, search, Refresh Catalog and a paged, scrolling card grid.
-- Plain text only: no URLs anywhere on this screen (Roblox policy, AGENTS.md).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local AddonClient = require("../AddonClient")
local ClassicSkin = require("./ClassicSkin")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local AddonCatalog = require(Shared.addons.AddonCatalog)
local AddonPaging = require(Shared.addons.AddonPaging)

export type Handle = {
	refresh: (forceLive: boolean?) -> (),
	applyLayout: () -> (),
}

local AddonsPanel = {}

local TYPE_BADGE: { [string]: string } = { track = "Track", kart = "Kart" }
-- Arena and soccer maps are badged with every mode they host, racing tracks with "Track" and Egg Hunt if they have eggs.
local MODE_BADGE: { [string]: { text: string, width: number, color: Color3 } } = {
	battle = { text = "Battle", width = 50, color = Color3.fromRGB(255, 130, 30) },
	ctf = { text = "CTF", width = 36, color = Color3.fromRGB(235, 200, 60) },
	soccer = { text = "Soccer", width = 52, color = Color3.fromRGB(110, 205, 110) },
	egghunt = { text = "Egg Hunt", width = 64, color = Color3.fromRGB(240, 150, 200) },
}
local CARD_W, CARD_H = 214, 236
local PAGER_MIN_H = 40

function AddonsPanel.create(
	screenFrame: Frame,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> ()
): Handle
	local activeTab: AddonCatalog.Tab = "Tracks"
	local query = ""
	local page = 1
	local busy: { [string]: boolean } = {}

	local box =
		ClassicSkin.makeGlassBox(screenFrame, "AddonsBox", UDim2.fromScale(0.04, 0.11), UDim2.fromScale(0.92, 0.80), 8)

	-- Tabs: five equal buttons across the top of the box.
	local tabRow = Instance.new("Frame")
	tabRow.Name = "TabRow"
	tabRow.BackgroundTransparency = 1
	tabRow.Position = UDim2.fromOffset(12, 10)
	tabRow.Size = UDim2.new(1, -24, 0, 40)
	tabRow.ZIndex = 12
	tabRow.Parent = box
	local tabLayout = Instance.new("UIListLayout")
	tabLayout.FillDirection = Enum.FillDirection.Horizontal
	tabLayout.Padding = UDim.new(0, 6)
	tabLayout.SortOrder = Enum.SortOrder.LayoutOrder
	tabLayout.Parent = tabRow
	local tabButtons: { [string]: TextButton } = {}

	-- Search + Refresh row.
	local toolRow = Instance.new("Frame")
	toolRow.Name = "ToolRow"
	toolRow.BackgroundTransparency = 1
	toolRow.Position = UDim2.fromOffset(12, 56)
	toolRow.Size = UDim2.new(1, -24, 0, 36)
	toolRow.ZIndex = 12
	toolRow.Parent = box

	local searchBox = Instance.new("TextBox")
	searchBox.Name = "AddonSearchBox"
	searchBox.Size = UDim2.new(0.66, -6, 1, 0)
	searchBox.BackgroundColor3 = Color3.fromRGB(220, 226, 236)
	searchBox.BackgroundTransparency = 0.15
	searchBox.BorderSizePixel = 0
	searchBox.Font = ClassicSkin.FONT_BODY
	searchBox.TextSize = 15
	searchBox.PlaceholderText = "Search add-ons..."
	searchBox.PlaceholderColor3 = Color3.fromRGB(95, 105, 120)
	searchBox.TextColor3 = Color3.fromRGB(20, 24, 32)
	searchBox.ClearTextOnFocus = false
	searchBox.Text = ""
	searchBox.ZIndex = 13
	searchBox.Parent = toolRow

	local refreshBtn = ClassicSkin.makeGlassButton(
		toolRow,
		"RefreshCatalogBtn",
		"Refresh Catalog",
		UDim2.new(0.66, 6, 0, 0),
		UDim2.new(0.34, -6, 1, 0),
		trackConn
	)
	enforceMinTarget(refreshBtn)

	local statusLbl = Instance.new("TextLabel")
	statusLbl.Name = "Status"
	statusLbl.BackgroundTransparency = 1
	statusLbl.Position = UDim2.fromOffset(14, 96)
	statusLbl.Size = UDim2.new(1, -28, 0, 18)
	statusLbl.Font = ClassicSkin.FONT_BODY
	statusLbl.TextSize = 13
	statusLbl.TextXAlignment = Enum.TextXAlignment.Left
	statusLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	statusLbl.Text = ""
	statusLbl.ZIndex = 13
	statusLbl.Parent = box

	local grid = Instance.new("ScrollingFrame")
	grid.Name = "AddonGrid"
	grid.Position = UDim2.fromOffset(12, 120)
	grid.Size = UDim2.new(1, -24, 1, -130)
	grid.BackgroundTransparency = 1
	grid.BorderSizePixel = 0
	grid.ScrollBarThickness = 8
	grid.AutomaticCanvasSize = Enum.AutomaticSize.Y
	grid.CanvasSize = UDim2.fromOffset(0, 0)
	grid.ZIndex = 12
	grid.Parent = box
	local gridLayout = Instance.new("UIGridLayout")
	gridLayout.CellSize = UDim2.fromOffset(CARD_W, CARD_H)
	gridLayout.CellPadding = UDim2.fromOffset(12, 12)
	gridLayout.SortOrder = Enum.SortOrder.LayoutOrder
	gridLayout.Parent = grid

	-- Pager under the grid, shown only when the current list needs more than one page.
	local pagerRow = Instance.new("Frame")
	pagerRow.Name = "PagerRow"
	pagerRow.BackgroundTransparency = 1
	pagerRow.AnchorPoint = Vector2.new(0, 1)
	pagerRow.Position = UDim2.new(0, 12, 1, -10)
	pagerRow.ZIndex = 12
	pagerRow.Visible = false
	pagerRow.Parent = box

	local function pagerButton(name: string, text: string, anchorX: number): TextButton
		local btn = ClassicSkin.makeGlassButton(
			pagerRow,
			name,
			text,
			UDim2.fromScale(anchorX, 1),
			UDim2.fromScale(0.3, 1),
			trackConn
		)
		btn.AnchorPoint = Vector2.new(anchorX, 1)
		enforceMinTarget(btn)
		return btn
	end
	local prevBtn = pagerButton("PrevPageBtn", "Prev", 0)
	local nextBtn = pagerButton("NextPageBtn", "Next", 1)

	local pageLbl = Instance.new("TextLabel")
	pageLbl.Name = "PageLabel"
	pageLbl.BackgroundTransparency = 1
	pageLbl.Position = UDim2.fromScale(0.3, 0)
	pageLbl.Size = UDim2.fromScale(0.4, 1)
	pageLbl.Font = ClassicSkin.FONT_BODY
	pageLbl.TextSize = 15
	pageLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	pageLbl.ZIndex = 13
	pageLbl.Parent = pagerRow

	-- The row is as tall as the touch target (which grows on phones) and the grid ends above it.
	local function layoutPager()
		local target = prevBtn:FindFirstChildOfClass("UISizeConstraint")
		local height = math.max(PAGER_MIN_H, if target then target.MinSize.Y else 0)
		pagerRow.Size = UDim2.new(1, -24, 0, height)
		grid.Size = UDim2.new(1, -24, 1, if pagerRow.Visible then -(136 + height) else -130)
	end

	local function setPagerEnabled(btn: TextButton, enabled: boolean)
		local lbl = btn:FindFirstChild("BtnText")
		if lbl and lbl:IsA("TextLabel") then
			lbl.TextTransparency = if enabled then 0 else 0.6
		end
	end

	local function clearCards()
		for _, child in grid:GetChildren() do
			if child:IsA("GuiObject") then
				child:Destroy()
			end
		end
	end

	local render: () -> ()

	local function makeCard(entry: AddonCatalog.AddonEntry, installed: boolean, order: number)
		local card = Instance.new("Frame")
		card.Name = "AddonCard_" .. entry.id
		card.LayoutOrder = order
		card.BackgroundColor3 = Color3.fromRGB(240, 244, 250)
		card.BackgroundTransparency = 0.85
		card.BorderSizePixel = 0
		card.ClipsDescendants = true
		card.ZIndex = 13
		card.Parent = grid
		local stroke = Instance.new("UIStroke")
		stroke.Color = Color3.fromRGB(160, 175, 195)
		stroke.Parent = card

		local thumb = Instance.new("ImageLabel")
		thumb.Name = "Thumbnail"
		thumb.BackgroundColor3 = Color3.fromRGB(16, 24, 38)
		thumb.BorderSizePixel = 0
		thumb.Position = UDim2.fromOffset(19, 10)
		thumb.Size = UDim2.fromOffset(176, 100)
		thumb.ScaleType = Enum.ScaleType.Crop
		thumb.Image = if entry.iconAssetId ~= "" then "rbxassetid://" .. entry.iconAssetId else ""
		thumb.ZIndex = 14
		thumb.Parent = card

		local badgeX = 23
		local function addBadge(name: string, text: string, width: number, color: Color3)
			local badge = Instance.new("TextLabel")
			badge.Name = name
			badge.BackgroundColor3 = color
			badge.BorderSizePixel = 0
			badge.Position = UDim2.fromOffset(badgeX, 14)
			badge.Size = UDim2.fromOffset(width, 18)
			badge.Font = ClassicSkin.FONT_BODY
			badge.TextSize = 12
			badge.TextColor3 = Color3.fromRGB(20, 20, 20)
			badge.Text = text
			badge.ZIndex = 15
			badge.Parent = card
			badgeX += width + 4
		end
		local typeBadge = TYPE_BADGE[entry.type]
		if typeBadge ~= nil then
			addBadge("TypeBadge", typeBadge, 56, Color3.fromRGB(255, 130, 30))
		end
		for _, mode in AddonCatalog.modesOf(entry) do
			local style = MODE_BADGE[mode]
			addBadge("ModeBadge_" .. mode, style.text, style.width, style.color)
		end

		local function line(name: string, y: number, h: number, size: number, text: string)
			local lbl = Instance.new("TextLabel")
			lbl.Name = name
			lbl.BackgroundTransparency = 1
			lbl.Position = UDim2.fromOffset(10, y)
			lbl.Size = UDim2.fromOffset(CARD_W - 20, h)
			lbl.Font = ClassicSkin.FONT_BODY
			lbl.TextSize = size
			lbl.TextXAlignment = Enum.TextXAlignment.Left
			lbl.TextTruncate = Enum.TextTruncate.AtEnd
			lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
			lbl.Text = text
			lbl.ZIndex = 14
			lbl.Parent = card
		end
		line("AddonName", 114, 20, 16, entry.name)
		line("AddonAuthor", 134, 16, 12, "By " .. (if entry.designer ~= "" then entry.designer else "Unknown"))
		local licenseText = AddonCatalog.cleanLicense(entry.license) -- never a raw feed path such as /addons/2/x/license.json
		line("AddonLicense", 150, 16, 12, if licenseText ~= "" then licenseText else "License: see credits")

		local btn = ClassicSkin.makeGlassButton(
			card,
			"InstallBtn",
			if busy[entry.id] then "Working..." else (if installed then "Installed" else "Install"),
			UDim2.fromOffset(10, 176),
			UDim2.fromOffset(CARD_W - 20, 48),
			trackConn
		)
		enforceMinTarget(btn)
		ClassicSkin.setButtonSelected(btn, installed)
		trackConn(btn.Activated:Connect(function()
			if busy[entry.id] then
				return
			end
			busy[entry.id] = true
			render()
			local ok, reason = AddonClient.setInstalled(entry.id, not installed)
			busy[entry.id] = nil
			if not ok then
				statusLbl.Text = "Could not update: " .. (reason or "try again")
			end
			render()
		end))
	end

	render = function()
		local st = AddonClient.get()
		for name, btn in pairs(tabButtons) do
			ClassicSkin.setButtonSelected(btn, name == activeTab)
		end
		clearCards()
		local entries = AddonCatalog.filter(st.catalog, activeTab, query, st.installed)
		local shown, current, pageCount = AddonPaging.slice(entries, page)
		page = current
		for i, entry in ipairs(shown) do
			makeCard(entry, st.installed[entry.id] == true, i)
		end
		pagerRow.Visible = pageCount > 1
		pageLbl.Text = string.format("Page %d / %d", current, pageCount)
		setPagerEnabled(prevBtn, current > 1)
		setPagerEnabled(nextBtn, current < pageCount)
		layoutPager()
		local base = if st.live then "Live catalog" else "Offline catalog"
		statusLbl.Text = string.format("%s - %d add-on(s)", base, #entries)
		if #entries == 0 then
			statusLbl.Text ..= if activeTab == "Installed"
				then " - install something first"
				else " - nothing published yet"
		end
	end

	-- A different page or list starts at the top of the grid.
	local function showPage(number: number)
		page = number
		grid.CanvasPosition = Vector2.zero
		render()
	end
	trackConn(prevBtn.Activated:Connect(function()
		showPage(page - 1)
	end))
	trackConn(nextBtn.Activated:Connect(function()
		showPage(page + 1)
	end))

	for i, tab in ipairs(AddonCatalog.TABS) do
		local btn = ClassicSkin.makeGlassButton(
			tabRow,
			"Tab_" .. tab,
			tab,
			UDim2.fromOffset(0, 0),
			UDim2.new(0.2, -5, 1, 0),
			trackConn
		)
		btn.LayoutOrder = i
		enforceMinTarget(btn)
		tabButtons[tab] = btn
		trackConn(btn.Activated:Connect(function()
			activeTab = tab :: AddonCatalog.Tab
			showPage(1)
		end))
	end

	trackConn(searchBox:GetPropertyChangedSignal("Text"):Connect(function()
		query = searchBox.Text
		showPage(1)
	end))

	local refreshing = false
	local function refresh(forceLive: boolean?)
		if refreshing then
			return
		end
		refreshing = true
		statusLbl.Text = "Refreshing..."
		task.spawn(function()
			local ok = AddonClient.refresh(forceLive)
			refreshing = false
			render()
			if not ok then
				statusLbl.Text = "Catalog unavailable; showing the bundled list"
			end
		end)
	end
	trackConn(refreshBtn.Activated:Connect(function()
		refresh(true)
	end))

	return {
		refresh = function(forceLive: boolean?)
			render()
			refresh(forceLive)
		end,
		applyLayout = function()
			-- Phones: narrower tabs shrink their text; the grid wraps to however many cards fit.
			local w = box.AbsoluteSize.X
			for _, btn in pairs(tabButtons) do
				btn.TextScaled = w < 700
			end
			layoutPager()
		end,
	}
end

return AddonsPanel
