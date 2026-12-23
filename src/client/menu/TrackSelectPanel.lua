--!strict
-- src/client/menu/TrackSelectPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/tracks_and_gp.stkgui, src/states_screens/tracks_and_gp_screen.cpp and
-- src/guiengine/widgets/dynamic_ribbon_widget.cpp (STK 1.5): a wall of screenshots with the name of the one pointed at
-- below it, a search box, favourites, a Random Track tile, and the group tabs along the bottom. Clicking a track opens its
-- race setup. The same wall lists the Grand Prix cups.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AchievementViewModel = require(Shared.achievements.AchievementViewModel)
local AddonClient = require("../AddonClient")
local CatalogData = require(Shared.menu.CatalogData)
local ClassicSkin = require("./ClassicSkin")
local ClientAchievementState = require("../ClientAchievementState")
local ClientSettingsState = require("../ClientSettingsState")
local GrandPrixData = require(Shared.race.modes.GrandPrixData)
local KartSelectMath = require(Shared.menu.KartSelectMath)
local MenuFlow = require(Shared.menu.MenuFlow)
local SkinWidgets = require("./SkinWidgets")

export type Args = {
	screen: Frame,
	header: TextLabel,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> (),
	uiScale: () -> number,
	onTrack: (trackId: string) -> (), -- also RANDOM_TRACK_ID
	onCup: (cupId: string) -> (),
}

export type Handle = {
	refresh: (config: MenuFlow.SessionConfig) -> (),
	syncAddons: () -> (),
}

local TrackSelectPanel = {}

local COMPACT_HEIGHT = 520
local CELL_GAP_PX = 14
-- track_ribbon child_width x child_height; cells grow a little to fill the row
local CELL_MIN_WIDTH, CELL_ASPECT = 190, 132 / 176

type Tile = {
	button: TextButton,
	focus: ImageLabel,
	caption: TextLabel,
	heart: ImageLabel?,
	name: string, -- searched and shown
	line: string, -- the line under the wall
	addon: boolean,
	cup: string?,
}

function TrackSelectPanel.create(args: Args): Handle
	local screen, trackConn = args.screen, args.trackConn
	local group: KartSelectMath.Group = "all"
	local query = ""
	local editingFavorites = false
	local config: MenuFlow.SessionConfig? = nil
	local focusedId: string? = nil
	local loadingId: string? = nil
	local tiles: { [string]: Tile } = {}

	-- Search and favourites, in the row under the title
	local search = SkinWidgets.makeTextField(
		screen,
		"TrackSearchBox",
		"Search",
		UDim2.new(0.38, 0, 0.1, 2),
		UDim2.new(0.22, 0, 0, 34)
	)
	local favoriteCheck: SkinWidgets.Checkbox
	favoriteCheck = SkinWidgets.makeCheckbox(
		screen,
		"EditFavorites",
		UDim2.new(0.62, 0, 0.1, 2),
		34,
		trackConn,
		function()
			editingFavorites = not editingFavorites
			favoriteCheck.setChecked(editingFavorites)
		end
	)
	args.enforceMinTarget(favoriteCheck.button)
	local favoriteLabel = SkinWidgets.label(
		screen,
		"EditFavoritesLabel",
		"Edit favorite tracks",
		UDim2.new(0.62, 50, 0.1, 0),
		UDim2.new(0.34, -50, 0, 38),
		20
	)
	-- it stands on the background, not on a box
	favoriteLabel:SetAttribute("OpenKartSkinRole", "FocusedText")
	favoriteLabel.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	favoriteLabel.TextStrokeTransparency = 0.3

	local box = ClassicSkin.makeGlassBox(screen, "TrackBox", UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.5), 8)
	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "TrackGrid"
	scroll.Position = UDim2.fromOffset(12, 10)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 10
	scroll.ScrollBarImageColor3 = Color3.fromRGB(90, 90, 90)
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.new()
	scroll.ZIndex = 9
	scroll.Parent = box
	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 6)
	padding.PaddingLeft = UDim.new(0, 6)
	padding.PaddingBottom = UDim.new(0, 6)
	padding.Parent = scroll
	local grid = Instance.new("UIGridLayout")
	grid.CellPadding = UDim2.fromOffset(CELL_GAP_PX, CELL_GAP_PX)
	grid.HorizontalAlignment = Enum.HorizontalAlignment.Center
	grid.SortOrder = Enum.SortOrder.LayoutOrder
	grid.Parent = scroll

	local nameLine = SkinWidgets.label(
		box,
		"TrackNameLine",
		"",
		UDim2.new(0.02, 0, 1, -40),
		UDim2.new(0.96, 0, 0, 32),
		26,
		Enum.TextXAlignment.Center
	)

	local function favorites(): { string }
		return ClientSettingsState.get().favorites.tracks
	end

	local function focusTile(id: string?)
		focusedId = id
		for tileId, tile in tiles do
			tile.focus.Visible = tileId == id
		end
		if loadingId ~= nil then
			return
		end
		local tile = if id ~= nil then tiles[id] else nil
		nameLine.Text = if tile ~= nil then tile.line else ""
	end

	local function pick(id: string)
		local tile = tiles[id]
		if tile == nil or loadingId ~= nil then
			return
		end
		if tile.cup ~= nil then
			args.onCup(tile.cup)
			return
		end
		if editingFavorites and id ~= MenuFlow.RANDOM_TRACK_ID then
			ClientSettingsState.update(function(draft)
				draft.favorites.tracks = KartSelectMath.toggleFavorite(draft.favorites.tracks, id)
			end)
			return
		end
		focusTile(id)
		if not AddonClient.isAddonId(id) then
			args.onTrack(id)
			return
		end
		loadingId = id
		nameLine.Text = "Loading add-on..."
		task.spawn(function()
			local ran, ok, reason = pcall(AddonClient.prepare, id)
			loadingId = nil
			if ran and ok then
				nameLine.Text = tile.line
				args.onTrack(id)
			else
				nameLine.Text = "Could not load: " .. tostring(if ran then reason or "try again" else "try again")
			end
		end)
	end

	local function addTile(
		id: string,
		order: number,
		fields: { name: string, line: string, image: string?, cup: string? }
	)
		local button = Instance.new("TextButton")
		button.Name = "TrackCard_" .. id
		button.LayoutOrder = order
		button.BackgroundTransparency = 1
		button.BorderSizePixel = 0
		button.AutoButtonColor = false
		button.Text = ""
		button.ZIndex = 10
		local shot = Instance.new("ImageLabel")
		shot.Name = "Screenshot"
		shot.Size = UDim2.fromScale(1, 1)
		shot.BorderSizePixel = 0
		shot.ZIndex = 11
		if fields.image ~= nil then
			shot.BackgroundColor3 = Color3.fromRGB(16, 24, 38)
			shot.Image = fields.image
			shot.ScaleType = Enum.ScaleType.Stretch -- the files are square pictures of a 4:3 view, stretched back as in STK
		else
			shot.BackgroundTransparency = 1
			shot.ScaleType = Enum.ScaleType.Fit
			ClassicSkin.setMenuIcon(shot, "TrackRandom")
		end
		shot.Parent = button

		-- a finger cannot hover, so on touch screens every picture carries its name
		local caption = Instance.new("TextLabel")
		caption.Name = "Caption"
		caption.AnchorPoint = Vector2.new(0, 1)
		caption.Position = UDim2.fromScale(0, 1)
		caption.Size = UDim2.new(1, 0, 0, 24)
		caption.BackgroundColor3 = Color3.new(0, 0, 0)
		caption.BackgroundTransparency = 0.45
		caption.BorderSizePixel = 0
		caption.Font = ClassicSkin.FONT_BODY
		caption.TextSize = 15
		caption.TextTruncate = Enum.TextTruncate.AtEnd
		caption.TextColor3 = Color3.new(1, 1, 1)
		caption.Text = fields.name
		caption.ZIndex = 12
		caption.Parent = button

		local focus = SkinWidgets.makeGridFocus(button)
		button.Parent = scroll
		tiles[id] = {
			button = button,
			focus = focus,
			caption = caption,
			heart = nil,
			name = fields.name,
			line = fields.line,
			addon = AddonClient.isAddonId(id),
			cup = fields.cup,
		}
		SkinWidgets.bindPreviewPick(button, trackConn, function()
			return focusedId == id
		end, function()
			focusTile(id)
		end, function()
			pick(id)
		end)
	end

	local function addTrack(track: CatalogData.TrackEntry, order: number)
		addTile(track.id, order, { name = track.name, line = track.name, image = track.screenshotId })
	end

	for index, track in CatalogData.tracks do
		if (track :: any).addon ~= true then
			addTrack(track, index)
		end
	end
	-- the random tile comes last (tracks_and_gp_screen.cpp buildTrackList: "RANDOM" is added after the tracks)
	addTile(MenuFlow.RANDOM_TRACK_ID, 100000, { name = "Random Track", line = "Random Track" })

	for index, cup in GrandPrixData do
		local image: string? = nil
		local names: { string } = {}
		for _, race in cup.tracks do
			for _, entry in CatalogData.tracks do
				if entry.id == race.trackId then
					image = image or entry.screenshotId
					table.insert(names, entry.name)
				end
			end
		end
		addTile("cup_" .. cup.id, 200000 + index, {
			name = cup.name,
			line = string.format("%s: %s", cup.name, table.concat(names, ", ")),
			image = image or "",
			cup = cup.id,
		})
	end

	-- The trophy earned with each cup (best difficulty completed, never downgraded).
	local function updateCupBadges()
		local cups = ClientAchievementState.getSnapshot().cups or {}
		for _, tile in tiles do
			local cupId = tile.cup
			if cupId == nil then
				continue
			end
			local tier = cups[cupId]
			local badge = tile.button:FindFirstChild("CupTierBadge")
			if tier == nil then
				if badge ~= nil then
					badge:Destroy()
				end
				continue
			end
			local image: ImageLabel
			if badge ~= nil and badge:IsA("ImageLabel") then
				image = badge
			else
				image = Instance.new("ImageLabel")
				image.Name = "CupTierBadge"
				image.BackgroundTransparency = 1
				image.AnchorPoint = Vector2.new(1, 0)
				image.Position = UDim2.new(1, -4, 0, 4)
				image.Size = UDim2.fromOffset(44, 44)
				image.ScaleType = Enum.ScaleType.Fit
				image.ZIndex = 15
				image.Parent = tile.button
			end
			ClassicSkin.setMenuIcon(image, AchievementViewModel.TIER_ICON_KEY[tier] or "CupBronze")
		end
	end
	ClientAchievementState.onChanged(updateCupBadges)
	ClientAchievementState.init()

	local tabs: SkinWidgets.Tabs
	local function render()
		local cfg = config
		if cfg == nil then
			return
		end
		local choosingCup = cfg.gpId == ""
		local eggs = cfg.raceType == "EASTER_EGG_HUNT"
		local list = favorites()
		if group == "favorites" and #list == 0 then
			group = "all"
		end
		args.header.Text = if choosingCup
			then "Grand Prix"
			elseif MenuFlow.isArenaRaceType(cfg.raceType) then "All Arenas"
			else "All Tracks"
		tabs.root.Visible = not choosingCup
		tabs.setEntries(KartSelectMath.groupTabs(list))
		tabs.select(group)

		-- racing modes list only racing tracks; Soccer / Battle list only their own arenas
		local allowed: { [string]: boolean } = {}
		if not choosingCup then
			local any = false
			for _, entry in MenuFlow.tracksFor(cfg.raceType) do
				if
					KartSelectMath.inGroup(entry :: any, group, list)
					and KartSelectMath.matches(entry.name, query)
					and (not eggs or MenuFlow.trackHasEasterEggs(entry.id))
				then
					allowed[entry.id] = true
					any = true
				end
			end
			-- the server draws from every track of the mode, so the tile belongs to the tab that shows them all
			allowed[MenuFlow.RANDOM_TRACK_ID] = any and group == "all" and not eggs
		end
		for id, tile in tiles do
			tile.button.Visible = if tile.cup ~= nil
				then choosingCup and KartSelectMath.matches(tile.name, query)
				else allowed[id] == true
			tile.caption.Visible = UserInputService.PreferredInput == Enum.PreferredInput.Touch
			local loved = tile.cup == nil and table.find(list, id) ~= nil
			local heart: ImageLabel? = tile.heart
			if loved then
				tile.heart = heart or SkinWidgets.makeHeart(tile.button)
			elseif heart ~= nil then
				heart:Destroy()
				tile.heart = nil
			end
		end
		local focused = if focusedId ~= nil then tiles[focusedId] else nil
		if focused == nil or not focused.button.Visible then
			focusTile(nil)
		end
	end

	tabs = SkinWidgets.makeTabs(screen, "TrackGroups", UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.1), function(id)
		group = id :: KartSelectMath.Group
		scroll.CanvasPosition = Vector2.zero
		render()
	end)
	trackConn(search:GetPropertyChangedSignal("Text"):Connect(function()
		query = search.Text
		render()
	end))
	trackConn(UserInputService:GetPropertyChangedSignal("PreferredInput"):Connect(render))
	ClientSettingsState.subscribe(render)

	local function relayout()
		local scale = math.max(args.uiScale(), 0.01)
		local height, width = screen.AbsoluteSize.Y / scale, screen.AbsoluteSize.X / scale
		if height <= 0 then
			return
		end
		local tabsPx = if height < COMPACT_HEIGHT then 44 / scale else 46
		local below = tabsPx + 6
		box.Position = UDim2.new(0.01, 0, 0.1, 44)
		box.Size = UDim2.new(0.98, 0, 0.9, -44 - below)
		tabs.root.Position = UDim2.new(0.02, 0, 1, -below)
		tabs.root.Size = UDim2.new(0.96, 0, 0, tabsPx)
		scroll.Size = UDim2.new(1, -24, 1, -52)
		local inner = width * 0.98 - 24 - 12 - scroll.ScrollBarThickness
		local minWidth = if height < COMPACT_HEIGHT then 150 else CELL_MIN_WIDTH
		local columns = math.max(2, math.floor((inner + CELL_GAP_PX) / (minWidth + CELL_GAP_PX)))
		local cell = math.floor((inner - CELL_GAP_PX * (columns - 1)) / columns)
		grid.CellSize = UDim2.fromOffset(cell, math.floor(cell * CELL_ASPECT))
	end
	trackConn(screen:GetPropertyChangedSignal("AbsoluteSize"):Connect(relayout))
	relayout()

	-- Installed add-ons join and leave the wall one by one.
	local addonOrder = 1000
	local function syncAddons()
		local seen: { [string]: boolean } = {}
		for _, track in CatalogData.tracks do
			-- A track streamed for an online race is registered without being installed; it gets no tile.
			if (track :: any).addon == true and AddonClient.get().installed[track.id] == true then
				seen[track.id] = true
				if tiles[track.id] == nil then
					addonOrder += 1
					addTrack(track, addonOrder)
				end
			end
		end
		for id, tile in tiles do
			if tile.addon and not seen[id] then
				tile.button:Destroy()
				tiles[id] = nil
			end
		end
		render()
	end

	return {
		refresh = function(cfg: MenuFlow.SessionConfig)
			local cupBefore = config ~= nil and config.gpId == ""
			config = cfg
			if cfg.gpId == "" and not cupBefore then
				updateCupBadges()
				ClientAchievementState.refresh()
			end
			render()
		end,
		syncAddons = syncAddons,
	}
end

return TrackSelectPanel
