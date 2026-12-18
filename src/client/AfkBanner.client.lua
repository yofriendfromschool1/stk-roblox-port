--!strict
-- src/client/AfkBanner.client.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Banner of the online AFK check (src/shared/net/AfkPolicy.lua). The server decides; this only shows it.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AfkPolicy = require(Shared.net.AfkPolicy)
local ClientSessionState = require("./ClientSessionState")
local ResponsiveUI = require("./ui/ResponsiveUI")

local REMOVED_SHOW_SEC = 6

local remotes = ReplicatedStorage:WaitForChild("OpenKartRemotes")
local notice = remotes:WaitForChild("AfkNotice") :: RemoteEvent

local gui = ResponsiveUI.createContentGui("OpenKartAfkGui", 95) -- over the pause dialog and the lobby screens
gui.Enabled = false
gui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")

local label = Instance.new("TextLabel")
label.Name = "AfkBanner"
label.AnchorPoint = Vector2.new(0.5, 0)
label.Position = UDim2.fromScale(0.5, 0.18)
label.Size = UDim2.new(0.7, 0, 0, 48)
label.BackgroundColor3 = Color3.fromRGB(20, 20, 24)
label.BackgroundTransparency = 0.2
label.BorderSizePixel = 0
label.Font = Enum.Font.GothamBold
label.TextColor3 = Color3.fromRGB(255, 214, 80)
label.TextScaled = true
label.Parent = gui

local padding = Instance.new("UIPadding")
padding.PaddingTop = UDim.new(0, 10)
padding.PaddingBottom = UDim.new(0, 10)
padding.PaddingLeft = UDim.new(0, 12)
padding.PaddingRight = UDim.new(0, 12)
padding.Parent = label

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 8)
corner.Parent = label

local kickAt: number? = nil
local hideAt: number? = nil

local function hide()
	kickAt, hideAt = nil, nil
	gui.Enabled = false
end

notice.OnClientEvent:Connect(function(payload: any)
	if type(payload) ~= "table" then
		return
	end
	if payload.state == "WARN" and type(payload.secondsLeft) == "number" then
		kickAt, hideAt = os.clock() + payload.secondsLeft, nil
		label.Text = AfkPolicy.warningText(payload.secondsLeft)
		gui.Enabled = true
	elseif payload.state == "REMOVED" then
		kickAt, hideAt = nil, os.clock() + REMOVED_SHOW_SEC
		label.Text = AfkPolicy.REMOVED_TEXT
		gui.Enabled = true
	else
		hide()
	end
end)

-- The match can end while the warning is up.
ClientSessionState.subscribe(function(session)
	if kickAt ~= nil and session.phase ~= "RACING" then
		hide()
	end
end)

RunService.Heartbeat:Connect(function()
	if kickAt ~= nil then
		label.Text = AfkPolicy.warningText(math.max(1, kickAt - os.clock()))
	elseif hideAt ~= nil and os.clock() >= hideAt then
		hide()
	end
end)
