--!strict
-- src/client/menu/KartSelectPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/karts.stkgui and src/states_screens/kart_selection.cpp (STK 1.5): the 3D kart (drawn by
-- MenuBackdrop) with its stat bars, a grey box with the class spinner, search, favourites and the kart icons, and the
-- group tabs along the bottom. Pointing at a kart previews it, clicking it picks it and moves on; there is no Continue.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AddonClient = require("../AddonClient")
local CatalogData = require(Shared.menu.CatalogData)
local ClassicSkin = require("./ClassicSkin")
local ClientSettingsState = require("../ClientSettingsState")
local KartSelectMath = require(Shared.menu.KartSelectMath)
local KartTuning = require(Shared.KartTuning)
local SkinWidgets = require("./SkinWidgets")

export type Args = {
	screen: Frame,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> (),
	uiScale: () -> number,
	initialKart: string,
	onPreview: (kartId: string) -> (), -- show it on the turntable
	onChoose: (kartId: string) -> (), -- may yield
}

export type Handle = {
	highlight: (kartId: string) -> (),
	highlighted: () -> string,
	setClass: (KartSelectMath.KartClassFilter) -> (),
	getClass: () -> KartSelectMath.KartClassFilter,
	setOnline: (boolean) -> (), -- leaves room for the remaining-time bar
	syncAddons: () -> (),
	viewportBottom: () -> number, -- the kart's space ends here, as a share of the screen height
}

local KartSelectPanel = {}

local RANDOM_ID = "random"
local TIMER_SPACE_PX = 36
-- Below this height (phones) the box gets a larger share of the screen.
local COMPACT_HEIGHT = 520
-- Streaming an add-on kart in just because the pointer crossed its icon would load every kart in the row.
local PREVIEW_DELAY_SEC = 0.08
local ADDON_PREVIEW_DELAY_SEC = 0.35

-- kart_stats_widget.cpp:L106-L127 order and icons
local STAT_ROWS = {
	{ key = "mass", icon = "StatMass" },
	{ key = "speed", icon = "StatSpeed" },
	{ key = "accel", icon = "StatAccel" },
	{ key = "nitro", icon = "StatNitro" },
}

type Tile = { button: TextButton, focus: ImageLabel, heart: ImageLabel?, addon: boolean }

function KartSelectPanel.create(args: Args): Handle
	local screen, trackConn = args.screen, args.trackConn
	local highlightedId = args.initialKart
	local classFilter: KartSelectMath.KartClassFilter = "all"
	local group: KartSelectMath.Group = "all"
	local query = ""
	local editingFavorites = false
	local online = false
	local choosing = false
	local previewSeq = 0
	local randomCount = 0
	local boxTop = 0.575
	local tiles: { [string]: Tile } = {}

	-- Stat bars, right of the kart. kart_stats_widget.cpp:L164-L203: rows start at 1/5 of the height and step 0.6 / count;
	-- skill_level_widget.cpp:L123-L133: square icon, then the bar after a width / 32 gap.
	local statsPanel = Instance.new("Frame")
	statsPanel.Name = "KartStatsPanel"
	statsPanel.BackgroundTransparency = 1
	statsPanel.ZIndex = 12
	statsPanel.Parent = screen
	local fills: { [string]: ImageLabel } = {}
	local values: { [string]: TextLabel } = {}
	for index, def in STAT_ROWS do
		local row = Instance.new("Frame")
		row.Name = "StatRow_" .. def.key
		row.Position = UDim2.fromScale(0, 0.08 + (index - 1) * 0.23)
		row.Size = UDim2.fromScale(1, 0.19)
		row.BackgroundTransparency = 1
		row.ZIndex = 12
		row.Parent = statsPanel
		local layout = Instance.new("UIListLayout")
		layout.FillDirection = Enum.FillDirection.Horizontal
		layout.VerticalAlignment = Enum.VerticalAlignment.Center
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Padding = UDim.new(1 / 32, 0)
		layout.Parent = row

		local icon = Instance.new("ImageLabel")
		icon.Name = "Icon"
		icon.LayoutOrder = 1
		icon.Size = UDim2.fromScale(1, 1)
		icon.SizeConstraint = Enum.SizeConstraint.RelativeYY
		icon.BackgroundTransparency = 1
		icon.ScaleType = Enum.ScaleType.Fit
		icon.ZIndex = 13
		ClassicSkin.setMenuIcon(icon, def.icon)
		icon.Parent = row

		local bar = Instance.new("ImageLabel")
		bar.Name = "BarBg"
		bar.LayoutOrder = 2
		bar.Size = UDim2.fromScale(0.84, 0.62)
		bar.BackgroundTransparency = 1
		bar.ZIndex = 12
		ClassicSkin.applyChrome(bar, "progressBg")
		bar.Parent = row
		ClassicSkin.trackChromeSize(bar, trackConn)

		local fill = Instance.new("ImageLabel")
		fill.Name = "StatBar_" .. def.key
		fill.Size = UDim2.fromScale(0.5, 1)
		fill.BackgroundTransparency = 1
		fill.ZIndex = 13
		ClassicSkin.applyChrome(fill, "progressFill")
		fill.Parent = bar
		ClassicSkin.trackChromeSize(fill, trackConn)

		local value = Instance.new("TextLabel")
		value.Name = "ValueLabel"
		value.Position = UDim2.fromScale(0.02, 0)
		value.Size = UDim2.fromScale(0.95, 1)
		value.BackgroundTransparency = 1
		value.Font = ClassicSkin.FONT_BODY
		value.TextScaled = true
		value.TextXAlignment = Enum.TextXAlignment.Right
		value.TextColor3 = Color3.new(1, 1, 1)
		value.TextStrokeTransparency = 0.2
		value.Text = ""
		value.ZIndex = 14
		value.Parent = bar
		local limit = Instance.new("UITextSizeConstraint")
		limit.MaxTextSize = 14
		limit.Parent = value

		fills[def.key] = fill
		values[def.key] = value
	end

	local nameLabel = Instance.new("TextLabel")
	nameLabel.Name = "HighlightedKartName"
	nameLabel.BackgroundTransparency = 1
	nameLabel.TextScaled = true
	nameLabel.Text = ""
	nameLabel.ZIndex = 13
	nameLabel.Parent = screen
	ClassicSkin.applyHeaderGradient(nameLabel)

	local box = ClassicSkin.makeGlassBox(screen, "KartBox", UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.3), 8)

	-- Row above the icons: class spinner, search, "Edit favorite karts"
	SkinWidgets.label(box, "KartClassLabel", "Kart Class", UDim2.new(0.015, 0, 0, 10), UDim2.new(0.085, 0, 0, 36), 18)
	local onClassStep: (number) -> () = function() end
	local classSpinner = SkinWidgets.makeSpinner(
		box,
		"ClassFilter",
		UDim2.new(0.105, 0, 0, 10),
		UDim2.new(0.29, 0, 0, 36),
		false,
		trackConn,
		function(step)
			onClassStep(step)
		end
	)
	local search =
		SkinWidgets.makeTextField(box, "KartSearchBox", "Search", UDim2.new(0.415, 0, 0, 11), UDim2.new(0.21, 0, 0, 34))
	local favoriteCheck: SkinWidgets.Checkbox
	favoriteCheck = SkinWidgets.makeCheckbox(box, "EditFavorites", UDim2.new(0.645, 0, 0, 11), 34, trackConn, function()
		editingFavorites = not editingFavorites
		favoriteCheck.setChecked(editingFavorites)
	end)
	args.enforceMinTarget(favoriteCheck.button)
	SkinWidgets.label(
		box,
		"EditFavoritesLabel",
		"Edit favorite karts",
		UDim2.new(0.645, 50, 0, 10),
		UDim2.new(0.34, -50, 0, 36),
		18
	)

	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "KartGridScroll"
	scroll.Position = UDim2.new(0.015, 0, 0, 54)
	scroll.Size = UDim2.new(0.97, 0, 1, -64)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 8
	scroll.ScrollBarImageColor3 = Color3.fromRGB(90, 90, 90)
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.new()
	scroll.ZIndex = 12
	scroll.Parent = box
	local gridPadding = Instance.new("UIPadding") -- the focus frame reaches past its icon
	gridPadding.PaddingTop = UDim.new(0, 5)
	gridPadding.PaddingLeft = UDim.new(0, 5)
	gridPadding.PaddingBottom = UDim.new(0, 5)
	gridPadding.Parent = scroll
	local grid = Instance.new("UIGridLayout")
	grid.HorizontalAlignment = Enum.HorizontalAlignment.Center
	grid.SortOrder = Enum.SortOrder.LayoutOrder
	grid.Parent = scroll

	local function favorites(): { string }
		return ClientSettingsState.get().favorites.karts
	end

	local function filtered(): { CatalogData.KartEntry }
		return KartSelectMath.filterKarts(CatalogData.karts, classFilter, query, group, favorites())
	end

	local function showStats(kartId: string)
		if kartId == RANDOM_ID then
			nameLabel.Text = "Random Kart"
			for key, fill in fills do
				fill.Size = UDim2.fromScale(0, 1)
				values[key].Text = "?"
			end
			return
		end
		local stats = KartTuning.computeKartStatBars(kartId)
		nameLabel.Text = stats.name
		local bars: { [string]: number } =
			{ mass = stats.massBar, speed = stats.speedBar, accel = stats.accelBar, nitro = stats.nitroBar }
		for key, percent in bars do
			fills[key].Size = UDim2.fromScale(math.clamp(percent / 100, 0.02, 1), 1)
		end
		values.mass.Text = string.format("%.1f kg", stats.massKg)
		values.speed.Text = string.format("%.2f m/s", stats.maxSpeedMps)
		values.accel.Text = string.format("%.2f", stats.accelEff)
		values.nitro.Text = string.format("%.2fx", stats.nitroConsumption)
	end

	local function highlight(kartId: string, now: boolean?)
		if choosing then
			return
		end
		highlightedId = kartId
		showStats(kartId)
		for id, tile in tiles do
			tile.focus.Visible = id == kartId
		end
		previewSeq += 1
		if kartId == RANDOM_ID then
			return
		end
		if now == true then
			args.onPreview(kartId)
			return
		end
		local mine = previewSeq
		task.delay(if AddonClient.isAddonId(kartId) then ADDON_PREVIEW_DELAY_SEC else PREVIEW_DELAY_SEC, function()
			if mine == previewSeq then
				args.onPreview(kartId)
			end
		end)
	end

	local function setHearts()
		local list = favorites()
		for id, tile in tiles do
			local loved = table.find(list, id) ~= nil
			local heart: ImageLabel? = tile.heart
			if loved then
				tile.heart = heart or SkinWidgets.makeHeart(tile.button)
			elseif heart ~= nil then
				heart:Destroy()
				tile.heart = nil
			end
		end
	end

	local tabs: SkinWidgets.Tabs
	local function refresh()
		if group == "favorites" and #favorites() == 0 then
			group = "all"
		end
		tabs.setEntries(KartSelectMath.groupTabs(favorites()))
		tabs.select(group)
		classSpinner.setText(KartSelectMath.CLASS_LABELS[classFilter] or "All")
		local allowed: { [string]: boolean } = {}
		local shown = filtered()
		for _, entry in shown do
			allowed[entry.id] = true
		end
		allowed[RANDOM_ID] = #shown > 0
		for id, tile in tiles do
			tile.button.Visible = allowed[id] == true
		end
		setHearts()
		if not allowed[highlightedId] and shown[1] ~= nil then
			highlight(shown[1].id)
		end
	end

	tabs = SkinWidgets.makeTabs(screen, "KartGroups", UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.1), function(id)
		group = id :: KartSelectMath.Group
		scroll.CanvasPosition = Vector2.zero
		refresh()
	end)

	local function choose(kartId: string)
		if choosing then
			return
		end
		if editingFavorites and kartId ~= RANDOM_ID then
			ClientSettingsState.update(function(draft)
				draft.favorites.karts = KartSelectMath.toggleFavorite(draft.favorites.karts, kartId)
			end)
			return
		end
		if kartId == RANDOM_ID then
			randomCount += 1
			local picked = KartSelectMath.pickRandomKartId(filtered(), math.floor(os.clock() * 1000) + randomCount)
			if picked == nil then
				return
			end
			kartId = picked
		end
		highlight(kartId, true)
		choosing = true
		if AddonClient.isAddonId(kartId) then
			nameLabel.Text = "Loading..."
		end
		task.spawn(function()
			local ok, err = pcall(function(): any
				args.onChoose(kartId)
				return nil
			end)
			choosing = false
			showStats(highlightedId)
			if not ok then
				warn("[OpenKart] kart selection failed: " .. tostring(err))
			end
		end)
	end

	local function addTile(id: string, order: number, addon: boolean, setImage: (ImageLabel) -> ())
		local button = Instance.new("TextButton")
		button.Name = if id == RANDOM_ID then "KartRandomBtn" else "KartTile_" .. id
		button.LayoutOrder = order
		button.BackgroundTransparency = 1
		button.BorderSizePixel = 0
		button.AutoButtonColor = false
		button.Text = ""
		button.ZIndex = 13
		local icon = Instance.new("ImageLabel")
		icon.Name = "Icon"
		icon.BackgroundTransparency = 1
		icon.Size = UDim2.fromScale(1, 1)
		icon.ScaleType = Enum.ScaleType.Fit
		icon.ZIndex = 14
		setImage(icon)
		icon.Parent = button
		local focus = SkinWidgets.makeGridFocus(button)
		focus.Visible = id == highlightedId
		button.Parent = scroll
		tiles[id] = { button = button, focus = focus, heart = nil, addon = addon }
		SkinWidgets.bindPreviewPick(button, trackConn, function()
			return highlightedId == id
		end, function()
			highlight(id)
		end, function()
			choose(id)
		end)
	end

	for index, kart in CatalogData.karts do
		addTile(kart.id, index, (kart :: any).addon == true, function(icon)
			icon.Image = kart.iconId
		end)
	end
	addTile(RANDOM_ID, 100000, false, function(icon)
		ClassicSkin.setMenuIcon(icon, "RandomKart")
	end)

	-- Add-on karts come and go as they are installed; their tiles are made or removed one by one.
	local addonOrder = 1000
	local function syncAddons()
		local seen: { [string]: boolean } = {}
		for _, kart in CatalogData.karts do
			if (kart :: any).addon == true then
				seen[kart.id] = true
				if tiles[kart.id] == nil then
					addonOrder += 1
					addTile(kart.id, addonOrder, true, function(icon)
						icon.Image = kart.iconId
					end)
				end
			end
		end
		for id, tile in tiles do
			if tile.addon and not seen[id] then
				tile.button:Destroy()
				tiles[id] = nil
			end
		end
		refresh()
	end

	local function relayout()
		local height = screen.AbsoluteSize.Y / math.max(args.uiScale(), 0.01)
		if height <= 0 then
			return
		end
		local compact = height < COMPACT_HEIGHT
		boxTop = if compact then 0.46 else 0.575
		local tabsPx = if compact then 44 / args.uiScale() else 46
		local below = tabsPx + (if online then TIMER_SPACE_PX else 6)
		box.Position = UDim2.fromScale(0.01, boxTop)
		box.Size = UDim2.new(0.98, 0, 1 - boxTop, -below)
		tabs.root.Position = UDim2.new(0.02, 0, 1, -below)
		tabs.root.Size = UDim2.new(0.96, 0, 0, tabsPx)
		nameLabel.Position = UDim2.fromScale(0.25, boxTop - 0.075)
		nameLabel.Size = UDim2.fromScale(0.5, 0.065)
		statsPanel.Position = UDim2.fromScale(0.5, 0.12)
		statsPanel.Size = UDim2.fromScale(0.46, boxTop - 0.2)
		-- desktops show two rows of icons, phones one
		local gridHeight = height * (1 - boxTop) - below - 64
		local tile = if compact
			then (if online then 54 else 62)
			else math.floor(math.clamp((gridHeight - 30) / 2, 84, 124))
		grid.CellSize = UDim2.fromOffset(tile, tile)
		grid.CellPadding = UDim2.fromOffset(12, 10)
	end
	trackConn(screen:GetPropertyChangedSignal("AbsoluteSize"):Connect(relayout))
	relayout()

	onClassStep = function(step)
		classFilter = KartSelectMath.stepClassFilter(classFilter, step)
		refresh()
	end
	trackConn(search:GetPropertyChangedSignal("Text"):Connect(function()
		query = search.Text
		refresh()
	end))
	ClientSettingsState.subscribe(refresh)
	refresh()
	showStats(highlightedId)

	return {
		highlight = function(kartId: string)
			highlight(kartId, true)
		end,
		highlighted = function()
			return highlightedId
		end,
		setClass = function(filter)
			classFilter = filter
			query = ""
			search.Text = ""
			refresh()
		end,
		getClass = function()
			return classFilter
		end,
		setOnline = function(value: boolean)
			if online ~= value then
				online = value
				relayout()
			end
		end,
		syncAddons = syncAddons,
		viewportBottom = function()
			return boxTop - 0.05
		end,
	}
end

return KartSelectPanel
