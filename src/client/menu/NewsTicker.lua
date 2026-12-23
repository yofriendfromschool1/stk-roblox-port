--!strict
-- src/client/menu/NewsTicker.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from the "info_addons" label of data/gui/screens/main_menu.stkgui:L27-L30 and
-- src/states_screens/main_menu_screen.cpp:L240-L260 (STK 1.5): the news headlines running along the bottom bar of the
-- main menu. Clicking them opens the news page.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./ClassicSkin")
local NewsData = require(Shared.menu.NewsData)

local NewsTicker = {}

local SPEED = 70 -- design pixels per second; about a headline every five seconds
local GAP = 120 -- between the end of the text and its next start

function NewsTicker.create(
	parent: Instance,
	position: UDim2,
	size: UDim2,
	trackConn: (RBXScriptConnection) -> (),
	isVisible: () -> boolean,
	uiScale: () -> number,
	onClick: () -> ()
)
	local window = Instance.new("TextButton")
	window.Name = "NewsTicker"
	window.Position = position
	window.Size = size
	window.BackgroundTransparency = 1
	window.Text = ""
	window.ClipsDescendants = true
	window.ZIndex = 10
	window.Parent = parent
	trackConn(window.Activated:Connect(onClick))

	local labels: { TextLabel } = {}
	for index = 1, 2 do
		local label = Instance.new("TextLabel")
		label.Name = "Headlines" .. index
		label.AutomaticSize = Enum.AutomaticSize.X
		label.Size = UDim2.fromScale(0, 1)
		label.BackgroundTransparency = 1
		label.Font = ClassicSkin.FONT_BODY
		label.TextSize = 18
		label.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.Text = NewsData.tickerText()
		label.ZIndex = 10
		label:SetAttribute("OpenKartSkinRole", "BodyText")
		label:SetAttribute("OpenKartBaseTextSize", 18)
		label.Parent = window
		labels[index] = label
	end

	local offset = 0.0
	trackConn(RunService.RenderStepped:Connect(function(dt: number)
		if not isVisible() then
			return
		end
		-- two copies chase each other, so the text never runs out
		local width = labels[1].AbsoluteSize.X / math.max(uiScale(), 0.01) + GAP
		if width <= GAP then
			return
		end
		offset = (offset + SPEED * dt) % width
		labels[1].Position = UDim2.fromOffset(-offset, 0)
		labels[2].Position = UDim2.fromOffset(width - offset, 0)
	end))
end

return NewsTicker
