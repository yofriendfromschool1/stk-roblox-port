--!strict
-- src/client/AchievementToast.client.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Non-blocking unlock toast (icon, tier colour, title, description, sound). It never takes input focus (Interactable =
-- false, Active = false) and sits top-centre, clear of the scoreboard (top-left) and minimap (bottom-left).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")
local TweenService = game:GetService("TweenService")

local ClassicSkin = require("./menu/ClassicSkin")
local ClientAchievementState = require("./ClientAchievementState")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local AchievementViewModel = require(Shared.achievements.AchievementViewModel)
local MenuIcons = require(Shared.menu.MenuIcons)
local SfxCatalog = require(Shared.audio.SfxCatalog)

local SHOW_SEC = 4.0
local SLIDE_SEC = 0.35

local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui")

local gui = Instance.new("ScreenGui")
gui.Name = "OpenKartAchievementToast"
gui.ResetOnSpawn = false
gui.DisplayOrder = 90
gui.IgnoreGuiInset = false
gui.ScreenInsets = Enum.ScreenInsets.DeviceSafeInsets
gui.Parent = playerGui

local card = Instance.new("Frame")
card.Name = "Toast"
card.AnchorPoint = Vector2.new(0.5, 0)
card.Size = UDim2.new(0.5, 0, 0, 72)
card.BackgroundColor3 = Color3.fromRGB(14, 20, 34)
card.BackgroundTransparency = 0.08
card.BorderSizePixel = 0
card.Active = false
card.Interactable = false
card.Visible = false
card.Parent = gui
local limit = Instance.new("UISizeConstraint")
limit.MinSize = Vector2.new(220, 60)
limit.MaxSize = Vector2.new(380, 84)
limit.Parent = card
local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 10)
corner.Parent = card
local stroke = Instance.new("UIStroke")
stroke.Thickness = 2
stroke.Parent = card

local icon = Instance.new("ImageLabel")
icon.Name = "Icon"
icon.BackgroundTransparency = 1
icon.Position = UDim2.new(0, 8, 0.5, 0)
icon.AnchorPoint = Vector2.new(0, 0.5)
icon.Size = UDim2.fromOffset(52, 52)
icon.ScaleType = Enum.ScaleType.Fit
icon.Parent = card

local function label(name: string, y: number, h: number, maxText: number, bold: boolean): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.Position = UDim2.new(0, 68, y, 0)
	l.Size = UDim2.new(1, -76, h, 0)
	l.Font = if bold then ClassicSkin.FONT_BODY else ClassicSkin.FONT_BODY
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextScaled = true
	l.TextWrapped = true
	l.TextColor3 = Color3.fromRGB(245, 245, 250)
	l.Parent = card
	local c = Instance.new("UITextSizeConstraint")
	c.MaxTextSize = maxText
	c.MinTextSize = 8
	c.Parent = l
	return l
end
local heading = label("Heading", 0.06, 0.24, 12, false)
heading.Text = "ACHIEVEMENT UNLOCKED"
local title = label("Title", 0.30, 0.34, 20, true)
local desc = label("Desc", 0.66, 0.30, 13, false)
desc.TextColor3 = Color3.fromRGB(200, 205, 220)

local queue: { { [string]: any } } = {}
local playing = false

local function show(payload: { [string]: any })
	local tier = if type(payload.tier) == "string" then payload.tier else "bronze"
	local rgb = AchievementViewModel.TIER_RGB[tier] or AchievementViewModel.TIER_RGB.bronze
	local tint = Color3.fromRGB(rgb[1], rgb[2], rgb[3])
	stroke.Color = tint
	heading.TextColor3 = tint
	icon.Image = (MenuIcons :: any)[AchievementViewModel.TIER_ICON_KEY[tier] or "CupBronze"] or ""
	title.Text = tostring(payload.name or "")
	desc.Text = tostring(payload.description or "")
	local sfx = SfxCatalog.get("grab_collectable")
	if sfx ~= nil and sfx.assetId ~= "" then
		local s = Instance.new("Sound")
		s.SoundId = sfx.assetId
		s.Volume = 0.8
		s.Parent = SoundService
		s.Ended:Once(function()
			s:Destroy()
		end)
		s:Play()
	end
	card.Position = UDim2.new(0.5, 0, 0, -100)
	card.Visible = true
	local info = TweenInfo.new(SLIDE_SEC, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
	TweenService:Create(card, info, { Position = UDim2.new(0.5, 0, 0, 10) }):Play()
	task.wait(SLIDE_SEC + SHOW_SEC)
	local out = TweenService:Create(
		card,
		TweenInfo.new(SLIDE_SEC, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
		{ Position = UDim2.new(0.5, 0, 0, -100) }
	)
	out:Play()
	task.wait(SLIDE_SEC)
	card.Visible = false
end

local function pump()
	if playing then
		return
	end
	playing = true
	while #queue > 0 do
		show(table.remove(queue, 1) :: any)
	end
	playing = false
end

ClientAchievementState.onUnlocked(function(payload)
	table.insert(queue, payload)
	task.spawn(pump)
end)
ClientAchievementState.init()
