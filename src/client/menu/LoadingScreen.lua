--!strict
-- src/client/menu/LoadingScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from src/states_screens/loading_screen / LoadingScreen (STK 1.5): dark screen, "Loading ..." header,
-- a row with one icon per racer of the match (lit as assets load), progress bar, and a data/tips.xml tip at the bottom.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CatalogData = require(Shared.menu.CatalogData)
local ItemTuning = require(Shared.ItemTuning)
local LoadingModel = require(Shared.menu.LoadingModel)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local AddonClient = require("../AddonClient")
local ClassicSkin = require("./ClassicSkin")
local ResponsiveUI = require("../ui/ResponsiveUI")
local TrackRegistry = require(Shared.track.TrackRegistry)

local LoadingScreen = {}

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui") :: PlayerGui

-- Opaque and non-interactive, so it uses the full-bleed layer (ScreenInsets = None).
local gui = ResponsiveUI.createBackdropGui("OpenKartLoadingGui", 45)
gui.Enabled = false
gui.Parent = playerGui

local root = Instance.new("CanvasGroup")
root.Name = "LoadingRoot"
root.Size = UDim2.fromScale(1, 1)
root.BackgroundColor3 = Color3.fromRGB(10, 14, 24)
root.BackgroundTransparency = 0
root.BorderSizePixel = 0
root.GroupTransparency = 0
root.ZIndex = 1
root.Parent = gui

-- Checkered header band (STK's start-line motif).
local header = Instance.new("Frame")
header.Name = "Header"
header.Size = UDim2.fromScale(1, 0.15)
header.BackgroundColor3 = Color3.fromRGB(4, 6, 10)
header.BorderSizePixel = 0
header.ZIndex = 5
header.Parent = root

local CHECKERS = 48
for column = 0, CHECKERS - 1 do
	for line = 0, 1 do
		local square = Instance.new("Frame")
		square.Name = "Checker"
		square.BorderSizePixel = 0
		square.Position = UDim2.fromScale(column / CHECKERS, 0.15 + line * 0.015)
		square.Size = UDim2.new(1 / CHECKERS, 1, 0.015, 0)
		square.BackgroundColor3 = if (column + line) % 2 == 0
			then Color3.fromRGB(235, 235, 235)
			else Color3.fromRGB(20, 20, 24)
		square.ZIndex = 5
		square.Parent = root
	end
end

local titleLbl = Instance.new("TextLabel")
titleLbl.Name = "TrackTitle"
titleLbl.BackgroundTransparency = 1
titleLbl.AnchorPoint = Vector2.new(0.5, 0.5)
titleLbl.Position = UDim2.fromScale(0.5, 0.55)
titleLbl.Size = UDim2.fromScale(0.90, 0.62)
titleLbl.TextScaled = true
titleLbl.TextXAlignment = Enum.TextXAlignment.Center
titleLbl.Text = "Loading..."
titleLbl.ZIndex = 8
ClassicSkin.applyHeaderGradient(titleLbl)
titleLbl.Parent = header

local titleLimit = Instance.new("UITextSizeConstraint")
titleLimit.MaxTextSize = 46
titleLimit.Parent = titleLbl

local thumbFrame = Instance.new("Frame")
thumbFrame.Name = "ThumbnailFrame"
thumbFrame.AnchorPoint = Vector2.new(0.5, 0)
thumbFrame.Position = UDim2.fromScale(0.5, 0.21)
thumbFrame.Size = UDim2.fromScale(0.7, 0.34)
thumbFrame.BackgroundColor3 = Color3.fromRGB(18, 24, 38)
thumbFrame.BorderSizePixel = 0
thumbFrame.ClipsDescendants = true
thumbFrame.ZIndex = 7
thumbFrame.Parent = root

local thumbAspect = Instance.new("UIAspectRatioConstraint")
thumbAspect.AspectRatio = 16 / 9
thumbAspect.Parent = thumbFrame

local thumbCorner = Instance.new("UICorner")
thumbCorner.CornerRadius = UDim.new(0, 10)
thumbCorner.Parent = thumbFrame

local thumbStroke = Instance.new("UIStroke")
thumbStroke.Color = Color3.fromRGB(255, 255, 255)
thumbStroke.Transparency = 0.72
thumbStroke.Thickness = 2
thumbStroke.Parent = thumbFrame

local thumbImg = Instance.new("ImageLabel")
thumbImg.Name = "TrackThumbnail"
thumbImg.Size = UDim2.fromScale(1, 1)
thumbImg.BackgroundTransparency = 1
thumbImg.ScaleType = Enum.ScaleType.Crop
thumbImg.Image = ""
thumbImg.ZIndex = 8
thumbImg.Parent = thumbFrame

local kartRow = Instance.new("ScrollingFrame")
kartRow.Name = "KartShowcase"
kartRow.AnchorPoint = Vector2.new(0.5, 0)
kartRow.Position = UDim2.fromScale(0.5, 0.575)
kartRow.Size = UDim2.fromScale(0.94, 0.17)
kartRow.BackgroundTransparency = 1
kartRow.BorderSizePixel = 0
kartRow.ScrollBarThickness = 0
kartRow.ScrollingDirection = Enum.ScrollingDirection.X
kartRow.CanvasSize = UDim2.fromOffset(0, 0)
kartRow.AutomaticCanvasSize = Enum.AutomaticSize.X
kartRow.ZIndex = 7
kartRow.Parent = root

local kartLayout = Instance.new("UIListLayout")
kartLayout.FillDirection = Enum.FillDirection.Horizontal
kartLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
kartLayout.SortOrder = Enum.SortOrder.LayoutOrder
kartLayout.Padding = UDim.new(0, 6)
kartLayout.Parent = kartRow

local tipBanner = Instance.new("Frame")
tipBanner.Name = "TipBanner"
tipBanner.AnchorPoint = Vector2.new(0.5, 1)
tipBanner.Position = UDim2.fromScale(0.5, 0.975)
tipBanner.Size = UDim2.fromScale(0.92, 0.095)
tipBanner.BackgroundColor3 = Color3.fromRGB(4, 6, 10)
tipBanner.BackgroundTransparency = 0.2
tipBanner.BorderSizePixel = 0
tipBanner.ZIndex = 7
tipBanner.Parent = root
local tipCorner = Instance.new("UICorner")
tipCorner.CornerRadius = UDim.new(0, 8)
tipCorner.Parent = tipBanner

local tipLbl = Instance.new("TextLabel")
tipLbl.Name = "Tip"
tipLbl.BackgroundTransparency = 1
tipLbl.Position = UDim2.fromScale(0.02, 0.1)
tipLbl.Size = UDim2.fromScale(0.96, 0.8)
tipLbl.Font = ClassicSkin.FONT_BODY
tipLbl.TextScaled = true
tipLbl.TextColor3 = Color3.fromRGB(255, 232, 130)
tipLbl.Text = ""
tipLbl.ZIndex = 8
tipLbl.Parent = tipBanner
local tipLimit = Instance.new("UITextSizeConstraint")
tipLimit.MaxTextSize = 20
tipLimit.Parent = tipLbl

local barOuter = Instance.new("Frame")
barOuter.Name = "ProgressBarOuter"
barOuter.AnchorPoint = Vector2.new(0.5, 0)
barOuter.Position = UDim2.fromScale(0.5, 0.765)
barOuter.Size = UDim2.fromScale(0.64, 0.04)
barOuter.BackgroundColor3 = Color3.fromRGB(16, 22, 36)
barOuter.BackgroundTransparency = 0.15
barOuter.BorderSizePixel = 0
barOuter.ClipsDescendants = true
barOuter.ZIndex = 7
barOuter.Parent = root

local barOuterCorner = Instance.new("UICorner")
barOuterCorner.CornerRadius = UDim.new(0, 10)
barOuterCorner.Parent = barOuter

local barOuterStroke = Instance.new("UIStroke")
barOuterStroke.Color = Color3.fromRGB(255, 255, 255)
barOuterStroke.Transparency = 0.65
barOuterStroke.Thickness = 1.5
barOuterStroke.Parent = barOuter

local barFill = Instance.new("ImageLabel")
barFill.Name = "ProgressBarFill"
barFill.Position = UDim2.fromScale(0, 0)
barFill.Size = UDim2.fromScale(0, 1)
barFill.BackgroundColor3 = Color3.fromRGB(64, 168, 255)
barFill.BackgroundTransparency = 0.1
barFill.BorderSizePixel = 0
barFill.ZIndex = 8
ClassicSkin.applyChrome(barFill, "progressFill", 28)
barFill.Parent = barOuter

local barFillCorner = Instance.new("UICorner")
barFillCorner.CornerRadius = UDim.new(0, 10)
barFillCorner.Parent = barFill

local pctLbl = Instance.new("TextLabel")
pctLbl.Name = "PercentLabel"
pctLbl.BackgroundTransparency = 1
pctLbl.Size = UDim2.fromScale(1, 1)
pctLbl.Font = ClassicSkin.FONT_TITLE
pctLbl.TextSize = 16
pctLbl.TextColor3 = Color3.fromRGB(255, 255, 255)
pctLbl.TextStrokeTransparency = 0.35
pctLbl.Text = "0%"
pctLbl.ZIndex = 9
pctLbl.Parent = barOuter

local statusLbl = Instance.new("TextLabel")
statusLbl.Name = "StatusLabel"
statusLbl.BackgroundTransparency = 1
statusLbl.AnchorPoint = Vector2.new(0.5, 0)
statusLbl.Position = UDim2.fromScale(0.5, 0.815)
statusLbl.Size = UDim2.fromScale(0.88, 0.045)
statusLbl.Font = ClassicSkin.FONT_BODY
statusLbl.TextScaled = true
statusLbl.TextColor3 = ClassicSkin.COLOR_TEXT_BRIGHT
statusLbl.TextStrokeTransparency = 0.4
statusLbl.Text = "Preparing track..."
statusLbl.ZIndex = 8
statusLbl.Parent = root

local statusLimit = Instance.new("UITextSizeConstraint")
statusLimit.MaxTextSize = 20
statusLimit.Parent = statusLbl

local activeBarTween: Tween? = nil
local activeFadeTween: Tween? = nil
local currentVisible = false

local function resolveTrackMeta(trackId: string): (string, string)
	for _, entry in ipairs(CatalogData.tracks) do
		if entry.id == trackId then
			return entry.name, entry.screenshotId
		end
	end
	local ok, cfg = pcall(function()
		return TrackRegistry.get(trackId)
	end)
	if ok and cfg ~= nil then
		return cfg.name, ""
	end
	return trackId, ""
end

local function cancelTweens()
	if activeBarTween ~= nil then
		activeBarTween:Cancel()
		activeBarTween = nil
	end
	if activeFadeTween ~= nil then
		activeFadeTween:Cancel()
		activeFadeTween = nil
	end
end

function LoadingScreen.isVisible(): boolean
	return currentVisible and gui.Enabled
end

function LoadingScreen.getTrackInfo(trackId: string): (string, string)
	return resolveTrackMeta(trackId)
end

local portraits: { LoadingModel.Portrait } = {}
local tiles: { { frame: Frame, image: ImageLabel, stroke: UIStroke } } = {}
local shownLit = -1
local tipGeneration = 0

local function catalogKarts(): { LoadingModel.CatalogKart }
	local out: { LoadingModel.CatalogKart } = {}
	for _, kart in CatalogData.karts do
		if kart.playable then
			table.insert(out, {
				id = kart.id,
				name = kart.name,
				iconId = kart.iconId,
				addon = (kart :: any).addon == true,
			})
		end
	end
	return out
end

local function addonKarts(): { LoadingModel.KartInfo }
	local out: { LoadingModel.KartInfo } = {}
	for _, entry in AddonClient.get().catalog.addons do
		if entry.type == "kart" and not entry.removed then
			table.insert(out, { id = entry.id, name = entry.name, iconAssetId = entry.iconAssetId })
		end
	end
	return out
end

local function highlight(fraction: number)
	local lit = LoadingModel.highlightedCount(fraction, #tiles)
	if lit == shownLit then
		return
	end
	shownLit = lit
	for index, tile in tiles do
		local on = index <= lit
		tile.image.ImageTransparency = if on then 0 else 0.65
		tile.stroke.Transparency = if on then 0 else 0.85
		tile.frame.BackgroundTransparency = if on then 0.1 else 0.6
	end
	-- A row wider than the screen follows the portrait that lit last.
	local overflow = kartRow.AbsoluteCanvasSize.X - kartRow.AbsoluteWindowSize.X
	if overflow > 0 and #tiles > 0 then
		kartRow.CanvasPosition = Vector2.new(overflow * math.clamp(lit / #tiles, 0, 1), 0)
	end
end

local function fitRow()
	local wide = kartLayout.AbsoluteContentSize.X > kartRow.AbsoluteWindowSize.X
	-- A centred list wider than its window would put the first portraits out of reach on the left.
	kartLayout.HorizontalAlignment = if wide then Enum.HorizontalAlignment.Left else Enum.HorizontalAlignment.Center
end
kartLayout:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(fitRow)
kartRow:GetPropertyChangedSignal("AbsoluteWindowSize"):Connect(fitRow)

local function buildRow(matchKarts: { string }?)
	for _, tile in tiles do
		tile.frame:Destroy()
	end
	table.clear(tiles)
	portraits = LoadingModel.buildKartList(matchKarts, catalogKarts(), addonKarts())
	for index, portrait in portraits do
		local frame = Instance.new("Frame")
		frame.Name = "Kart_" .. portrait.id
		frame.LayoutOrder = index
		frame.Size = UDim2.fromScale(0.76, 1)
		frame.SizeConstraint = Enum.SizeConstraint.RelativeYY
		frame.BackgroundColor3 = if portrait.isAddon then Color3.fromRGB(46, 36, 66) else Color3.fromRGB(28, 38, 60)
		frame.BorderSizePixel = 0
		frame.ZIndex = 7
		frame.Parent = kartRow
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(0, 8)
		corner.Parent = frame
		local stroke = Instance.new("UIStroke")
		stroke.Color = Color3.fromRGB(255, 214, 90)
		stroke.Thickness = 2
		stroke.Parent = frame
		local image = Instance.new("ImageLabel")
		image.Name = "Portrait"
		image.BackgroundTransparency = 1
		image.Position = UDim2.fromScale(0.06, 0.02)
		image.Size = UDim2.fromScale(0.88, 0.76)
		image.ScaleType = Enum.ScaleType.Fit
		-- An add-on without a thumbnail shows Tux, as kart select does.
		image.Image = if portrait.icon ~= "" then portrait.icon else SkinIconResolver.getKartIcon("tux")
		image.ZIndex = 8
		image.Parent = frame
		local name = Instance.new("TextLabel")
		name.Name = "KartName"
		name.BackgroundTransparency = 1
		name.Position = UDim2.fromScale(0.02, 0.78)
		name.Size = UDim2.fromScale(0.96, 0.2)
		name.Font = ClassicSkin.FONT_BODY
		name.TextScaled = true
		name.TextColor3 = Color3.fromRGB(235, 238, 245)
		name.Text = portrait.name
		name.ZIndex = 8
		name.Parent = frame
		table.insert(tiles, { frame = frame, image = image, stroke = stroke })
	end
	kartRow.CanvasPosition = Vector2.zero
	shownLit = -1
	highlight(0)
end

local function startTips()
	tipGeneration += 1
	local generation = tipGeneration
	local offset = math.random(0, #LoadingModel.TIPS - 1)
	task.spawn(function()
		local step = 0
		while generation == tipGeneration and currentVisible do
			tipLbl.Text = "Tip: " .. LoadingModel.tipAt(step, offset)
			step += 1
			task.wait(LoadingModel.TIP_SECONDS)
		end
	end)
end

-- Images the preloader should fetch for this screen and the race: the racers' portraits and the item icons.
function LoadingScreen.getPreloadImages(): { string }
	local out: { string } = {}
	for _, portrait in portraits do
		if portrait.icon ~= "" then
			table.insert(out, portrait.icon)
		end
	end
	local skin = ClassicSkin.getSkin() :: any
	for id = ItemTuning.POWERUP_FIRST, ItemTuning.POWERUP_LAST do
		table.insert(out, SkinIconResolver.getPowerupIcon(id, skin))
	end
	for _, attachment in { ItemTuning.ATTACHMENT_PARACHUTE, ItemTuning.ATTACHMENT_ANVIL, ItemTuning.ATTACHMENT_BOMB } do
		table.insert(out, SkinIconResolver.getAttachmentIcon(attachment, skin))
	end
	table.insert(out, SkinIconResolver.getLapFlagIcon(skin))
	table.insert(out, SkinIconResolver.getHudHighlightAsset(skin))
	return out
end

function LoadingScreen.show(trackId: string, matchKarts: { string }?)
	cancelTweens()
	local trackName, screenshotId = resolveTrackMeta(trackId)
	titleLbl.Text = trackName
	thumbImg.Image = screenshotId
	thumbFrame.Visible = (screenshotId ~= "")
	barFill.Size = UDim2.fromScale(0, 1)
	pctLbl.Text = "0%"
	titleLbl.Text = string.format("Loading %s...", trackName)
	statusLbl.Text = "Preparing track..."
	root.GroupTransparency = 0
	currentVisible = true
	gui.Enabled = true
	buildRow(matchKarts)
	startTips()
end

function LoadingScreen.setProgress(fraction: number, statusText: string)
	local clamped = math.clamp(fraction, 0.0, 1.0)
	local pct = math.floor(clamped * 100 + 0.5)
	pctLbl.Text = string.format("%d%%", pct)
	statusLbl.Text = statusText
	highlight(clamped)
	if activeBarTween ~= nil then
		activeBarTween:Cancel()
	end
	activeBarTween = TweenService:Create(
		barFill,
		TweenInfo.new(0.12, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ Size = UDim2.fromScale(clamped, 1) }
	)
	if activeBarTween ~= nil then
		activeBarTween:Play()
	end
end

function LoadingScreen.hide()
	if not currentVisible then
		return
	end
	currentVisible = false
	if activeFadeTween ~= nil then
		activeFadeTween:Cancel()
	end
	local fade = TweenService:Create(
		root,
		TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ GroupTransparency = 1 }
	)
	activeFadeTween = fade
	fade.Completed:Connect(function(playbackState)
		if playbackState == Enum.PlaybackState.Completed and not currentVisible then
			gui.Enabled = false
			root.GroupTransparency = 0
		end
	end)
	fade:Play()
end

function LoadingScreen.hideImmediate()
	cancelTweens()
	currentVisible = false
	gui.Enabled = false
	root.GroupTransparency = 0
end

return LoadingScreen
