--!strict
-- src/client/menu/LoadingScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- STK 1.5-styled pre-race loading screen overlay with track thumbnail, progress bar, and smooth fade-out.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CatalogData = require(Shared.menu.CatalogData)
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

local card = ClassicSkin.makeGlassBox(root, "LoadingCard", UDim2.fromScale(0.5, 0.5), UDim2.fromScale(0.56, 0.58), 5)
card.AnchorPoint = Vector2.new(0.5, 0.5)
local cardSizeLimit = Instance.new("UISizeConstraint")
cardSizeLimit.MinSize = Vector2.new(360, 280)
cardSizeLimit.MaxSize = Vector2.new(720, 460)
cardSizeLimit.Parent = card

local titleLbl = Instance.new("TextLabel")
titleLbl.Name = "TrackTitle"
titleLbl.BackgroundTransparency = 1
titleLbl.AnchorPoint = Vector2.new(0.5, 0)
titleLbl.Position = UDim2.fromScale(0.5, 0.05)
titleLbl.Size = UDim2.fromScale(0.90, 0.14)
titleLbl.TextScaled = true
titleLbl.TextXAlignment = Enum.TextXAlignment.Center
titleLbl.Text = "Loading..."
titleLbl.ZIndex = 8
ClassicSkin.applyHeaderGradient(titleLbl)
titleLbl.Parent = card

local titleLimit = Instance.new("UITextSizeConstraint")
titleLimit.MaxTextSize = 42
titleLimit.Parent = titleLbl

local thumbFrame = Instance.new("Frame")
thumbFrame.Name = "ThumbnailFrame"
thumbFrame.AnchorPoint = Vector2.new(0.5, 0)
thumbFrame.Position = UDim2.fromScale(0.5, 0.22)
thumbFrame.Size = UDim2.fromScale(0.68, 0.44)
thumbFrame.BackgroundColor3 = Color3.fromRGB(18, 24, 38)
thumbFrame.BorderSizePixel = 0
thumbFrame.ClipsDescendants = true
thumbFrame.ZIndex = 7
thumbFrame.Parent = card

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

local barOuter = Instance.new("Frame")
barOuter.Name = "ProgressBarOuter"
barOuter.AnchorPoint = Vector2.new(0.5, 0)
barOuter.Position = UDim2.fromScale(0.5, 0.72)
barOuter.Size = UDim2.fromScale(0.84, 0.085)
barOuter.BackgroundColor3 = Color3.fromRGB(16, 22, 36)
barOuter.BackgroundTransparency = 0.15
barOuter.BorderSizePixel = 0
barOuter.ClipsDescendants = true
barOuter.ZIndex = 7
barOuter.Parent = card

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
statusLbl.Position = UDim2.fromScale(0.5, 0.83)
statusLbl.Size = UDim2.fromScale(0.88, 0.10)
statusLbl.Font = ClassicSkin.FONT_BODY
statusLbl.TextScaled = true
statusLbl.TextColor3 = ClassicSkin.COLOR_TEXT_BRIGHT
statusLbl.TextStrokeTransparency = 0.4
statusLbl.Text = "Preparing track..."
statusLbl.ZIndex = 8
statusLbl.Parent = card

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

function LoadingScreen.show(trackId: string)
	cancelTweens()
	local trackName, screenshotId = resolveTrackMeta(trackId)
	titleLbl.Text = trackName
	thumbImg.Image = screenshotId
	thumbFrame.Visible = (screenshotId ~= "")
	barFill.Size = UDim2.fromScale(0, 1)
	pctLbl.Text = "0%"
	statusLbl.Text = string.format("Loading %s...", trackName)
	root.GroupTransparency = 0
	currentVisible = true
	gui.Enabled = true
end

function LoadingScreen.setProgress(fraction: number, statusText: string)
	local clamped = math.clamp(fraction, 0.0, 1.0)
	local pct = math.floor(clamped * 100 + 0.5)
	pctLbl.Text = string.format("%d%%", pct)
	statusLbl.Text = statusText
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
