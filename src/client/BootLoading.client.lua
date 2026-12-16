--!strict
-- src/client/BootLoading.client.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from GUIEngine::renderLoading (src/guiengine/engine.cpp, STK 1.5): the screen shown while the game starts,
-- with the clock, "Loading", a tip along the bottom and an icon for every kart and item, lit as each one loads.

local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local VRService = game:GetService("VRService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AddonClient = require("./AddonClient")
local ClassicSkin = require("./menu/ClassicSkin")
local ResponsiveUI = require("./ui/ResponsiveUI")
local CatalogData = require(Shared.menu.CatalogData)
local ItemTuning = require(Shared.ItemTuning)
local LoadingModel = require(Shared.menu.LoadingModel)
local MenuIcons = require(Shared.menu.MenuIcons)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)

local MIN_SEC = 1.5 -- long enough to be seen on a warm cache
-- A slow asset or catalog never holds the player out of the menu; in VR (Quest 2 standalone) only core UI textures are
-- preloaded under a hard ~2 s cap and add-on portraits stream in lazily (LoadingModel.bootPlan).
local plan = LoadingModel.bootPlan(VRService.VREnabled)
local TIMEOUT_SEC = plan.timeoutSec
local CELL = 72 -- background checker, px
local TIP_HEIGHT = 30

local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui") :: PlayerGui
local gui = ResponsiveUI.createBackdropGui("OpenKartBootGui", 60)
gui.Parent = playerGui

-- Sinks every click and tap until the menu is ready.
local root = Instance.new("TextButton")
root.Name = "BootRoot"
root.AutoButtonColor = false
root.Selectable = false
root.Text = ""
root.Size = UDim2.fromScale(1, 1)
root.BackgroundColor3 = Color3.fromRGB(38, 40, 44)
root.BorderSizePixel = 0
root.ClipsDescendants = true
root.Parent = gui

local checker = Instance.new("Frame")
checker.Name = "Checker"
checker.BackgroundTransparency = 1
checker.Size = UDim2.fromScale(1, 1)
checker.Parent = root

local clock = Instance.new("ImageLabel")
clock.Name = "Clock"
clock.BackgroundTransparency = 1
clock.AnchorPoint = Vector2.new(0.5, 0.5)
clock.Position = UDim2.fromScale(0.5, 0.3)
clock.Size = UDim2.fromScale(0.2, 0.2)
clock.SizeConstraint = Enum.SizeConstraint.RelativeYY
clock.ScaleType = Enum.ScaleType.Fit
clock.Image = MenuIcons.Loading
clock.ZIndex = 3
clock.Parent = root

local title = Instance.new("TextLabel")
title.Name = "Title"
title.BackgroundTransparency = 1
title.AnchorPoint = Vector2.new(0.5, 0)
title.Position = UDim2.fromScale(0.5, 0.41)
title.Size = UDim2.fromScale(0.6, 0.09)
title.Font = ClassicSkin.FONT_TITLE
title.TextScaled = true
title.TextColor3 = Color3.new(1, 1, 1)
title.TextStrokeTransparency = 0.4
title.Text = "Loading"
title.ZIndex = 3
title.Parent = root

local iconLayer = Instance.new("Frame")
iconLayer.Name = "Showcase"
iconLayer.BackgroundTransparency = 1
iconLayer.Size = UDim2.fromScale(1, 1)
iconLayer.ZIndex = 2
iconLayer.Parent = root

local tipBanner = Instance.new("TextLabel")
tipBanner.Name = "Tip"
tipBanner.AnchorPoint = Vector2.new(0, 1)
tipBanner.Position = UDim2.fromScale(0, 1)
tipBanner.Size = UDim2.new(1, 0, 0, TIP_HEIGHT)
tipBanner.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
tipBanner.BackgroundTransparency = 0.45
tipBanner.BorderSizePixel = 0
tipBanner.Font = ClassicSkin.FONT_BODY
tipBanner.TextScaled = true
tipBanner.TextColor3 = Color3.new(1, 1, 1)
tipBanner.ZIndex = 4
tipBanner.Parent = root
local tipLimit = Instance.new("UITextSizeConstraint")
tipLimit.MaxTextSize = 20
tipLimit.Parent = tipBanner

local tiles: { ImageLabel } = {}
local loaded: { [string]: boolean } = {}
local finished = false

local function paintChecker()
	checker:ClearAllChildren()
	local size = root.AbsoluteSize
	for row = 0, math.ceil(size.Y / CELL) - 1 do
		for column = row % 2, math.ceil(size.X / CELL) - 1, 2 do
			local square = Instance.new("Frame")
			square.BorderSizePixel = 0
			square.BackgroundColor3 = Color3.fromRGB(52, 55, 60)
			square.Position = UDim2.fromOffset(column * CELL, row * CELL)
			square.Size = UDim2.fromOffset(CELL, CELL)
			square.Parent = checker
		end
	end
end

local function itemIcons(): { LoadingModel.Icon }
	local skin = ClassicSkin.getSkin() :: any
	local out: { LoadingModel.Icon } = {}
	for id = ItemTuning.POWERUP_FIRST, ItemTuning.POWERUP_LAST do
		local icon = SkinIconResolver.getPowerupIcon(id, skin)
		table.insert(out, { id = "powerup_" .. id, name = "powerup", icon = icon })
	end
	for _, id in { ItemTuning.ATTACHMENT_PARACHUTE, ItemTuning.ATTACHMENT_ANVIL, ItemTuning.ATTACHMENT_BOMB } do
		local icon = SkinIconResolver.getAttachmentIcon(id, skin)
		table.insert(out, { id = "attachment_" .. id, name = "attachment", icon = icon })
	end
	return out
end

local function portraits(): { LoadingModel.Portrait }
	local catalog: { LoadingModel.CatalogKart } = {}
	for _, kart in CatalogData.karts do
		if kart.playable then
			local addon = (kart :: any).addon == true
			table.insert(catalog, { id = kart.id, name = kart.name, iconId = kart.iconId, addon = addon })
		end
	end
	local addons: { LoadingModel.KartInfo } = {}
	for _, entry in AddonClient.get().catalog.addons do
		if entry.type == "kart" and not entry.removed then
			table.insert(addons, { id = entry.id, name = entry.name, iconAssetId = entry.iconAssetId })
		end
	end
	return LoadingModel.buildBootGrid(catalog, addons, itemIcons())
end

local grid: { LoadingModel.Portrait } = {}

local function light(tile: ImageLabel, on: boolean)
	tile.ImageTransparency = if on then 0 else 0.75
end

local function layoutGrid()
	local size = root.AbsoluteSize
	local layout = LoadingModel.bootLayout(#grid, size.X, size.Y, TIP_HEIGHT)
	for index, tile in tiles do
		local x, y = LoadingModel.bootPosition(layout, index)
		tile.Position = UDim2.fromOffset(x, y)
		tile.Size = UDim2.fromOffset(layout.size, layout.size)
	end
end

local function buildGrid()
	grid = portraits()
	iconLayer:ClearAllChildren()
	table.clear(tiles)
	for index, portrait in grid do
		local tile = Instance.new("ImageLabel")
		tile.Name = "Icon_" .. portrait.id
		tile.BackgroundTransparency = 1
		tile.ScaleType = Enum.ScaleType.Fit
		-- An add-on without a thumbnail shows Tux, as kart select does.
		tile.Image = if portrait.icon ~= "" then portrait.icon else SkinIconResolver.getKartIcon("tux")
		tile.ZIndex = 2
		light(tile, loaded[tile.Image] == true)
		tile.Parent = iconLayer
		tiles[index] = tile
	end
	layoutGrid()
end

-- Fetches whatever the plan wants preloaded and the grid shows, lighting each icon as it arrives. Tiles the plan does
-- not preload (VR: kart / add-on portraits) are lit at once and stream in lazily.
local function preload()
	local wanted: { string } = {}
	local preloadSet: { [string]: boolean } = {}
	for _, image in LoadingModel.bootPreloadList(grid, plan) do
		preloadSet[image] = true
		if not loaded[image] then
			table.insert(wanted, image)
		end
	end
	for _, tile in tiles do
		if not preloadSet[tile.Image] then
			if plan.preloadKartIcons then
				-- Fallback thumbnails (an add-on without an icon shows Tux) are fetched like any other.
				preloadSet[tile.Image] = true
				if not loaded[tile.Image] then
					table.insert(wanted, tile.Image)
				end
			else
				light(tile, true)
			end
		end
	end
	if #wanted == 0 then
		return
	end
	pcall(function()
		ContentProvider:PreloadAsync(wanted, function(contentId: string)
			-- A failed fetch counts too: the screen must not wait for it.
			loaded[contentId] = true
			for _, tile in tiles do
				if tile.Image == contentId then
					light(tile, true)
				end
			end
		end)
	end)
end

paintChecker()
buildGrid()
local resize = root:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
	paintChecker()
	layoutGrid()
end)

local started = os.clock()

task.spawn(function()
	local step = 0
	local offset = math.random(0, #LoadingModel.TIPS - 1)
	while gui.Parent ~= nil do
		tipBanner.Text = "Tip: " .. LoadingModel.tipAt(step, offset)
		step += 1
		task.wait(LoadingModel.TIP_SECONDS)
	end
end)

task.spawn(function()
	pcall(function()
		ContentProvider:PreloadAsync({ MenuIcons.Loading })
	end)
	-- The built-in catalog shows at once; the live one (newer add-ons) joins when the server answers.
	local hydrated = false
	task.spawn(function()
		pcall(AddonClient.refresh, false)
		hydrated = true
	end)
	preload()
	if plan.waitForCatalog then
		while not hydrated do
			task.wait(0.1)
		end
		if gui.Parent ~= nil then
			buildGrid()
			preload()
		end
	end
	finished = true
end)

while not finished and os.clock() - started < TIMEOUT_SEC do
	task.wait(0.1)
end
task.wait(math.max(0.25, MIN_SEC - (os.clock() - started)))
resize:Disconnect()
gui:Destroy()
