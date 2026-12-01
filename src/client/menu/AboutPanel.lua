--!strict
-- src/client/menu/AboutPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/credits.stkgui and src/states_screens/credits.cpp (STK 1.5), as a
-- scrollable list instead of the auto-scrolling animation (docs/divergences.md).
-- The About screen's attributions; all text comes from CreditsData, generated from assets/CREDITS.md.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./ClassicSkin")
local CreditsData = require(Shared.about.CreditsData)

local HEADING_SIZE = 20
local BODY_SIZE = 15

local AboutPanel = {}

function AboutPanel.create(parent: Instance): ScrollingFrame
	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "CreditsScroll"
	scroll.Position = UDim2.fromOffset(16, 14)
	scroll.Size = UDim2.new(1, -32, 1, -28)
	scroll.CanvasSize = UDim2.fromOffset(0, 0)
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.ScrollBarThickness = 10
	scroll.VerticalScrollBarInset = Enum.ScrollBarInset.Always
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ZIndex = 12
	scroll.Parent = parent
	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 8)
	layout.Parent = scroll

	local order = 0
	-- Every row is selectable so a gamepad can step through the list, which scrolls to follow
	local function addRow(name: string, text: string, role: string, textSize: number)
		order += 1
		local label = Instance.new("TextLabel")
		label.Name = name
		label.LayoutOrder = order
		label.Size = UDim2.new(1, -8, 0, 0)
		label.AutomaticSize = Enum.AutomaticSize.Y
		label.BackgroundTransparency = 1
		label.BorderSizePixel = 0
		label.Selectable = true
		label.Font = ClassicSkin.FONT_BODY
		label.TextSize = textSize
		label.TextWrapped = true
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextYAlignment = Enum.TextYAlignment.Top
		label.TextColor3 = if role == "EmphasisText"
			then ClassicSkin.COLOR_TEXT_EMPHASIS
			else ClassicSkin.COLOR_TEXT_CREDITS
		label:SetAttribute("OpenKartSkinRole", role)
		label:SetAttribute("OpenKartBaseTextSize", textSize)
		label.Text = text
		label.ZIndex = 12
		label.Parent = scroll
	end

	local function heading(name: string, text: string)
		addRow(name, text, "EmphasisText", HEADING_SIZE)
	end
	local function body(name: string, text: string)
		addRow(name, text, "CreditsText", BODY_SIZE)
	end

	for index, section in CreditsData.CORE do
		heading("CoreHeading" .. index, section.heading)
		body("CoreBody" .. index, section.body)
	end
	body(
		"LocalPlayNote",
		"Local 2-Player Mode: shared dynamic camera with 2 gamepads (P1 keyboard + P2 gamepad supported)."
	)

	heading("MusicHeading", "Music")
	for _, track in CreditsData.MUSIC do
		-- The licence's author line usually just extends the .music composer ("Claude Werner (bollen)")
		local author = if string.find(track.attribution, track.composer, 1, true)
			then track.attribution
			else track.composer .. " (" .. track.attribution .. ")"
		body(
			"Music_" .. track.id,
			string.format('"%s" by %s\n%s  |  License: %s', track.title, author, track.file, track.license)
		)
	end

	heading("LedgerHeading", "Sound effects and art")
	for index, row in CreditsData.LEDGER do
		body(
			"Ledger" .. index,
			string.format("%s\nBy: %s\nLicense: %s  |  Coverage: %s", row.asset, row.author, row.license, row.scope)
		)
	end
	return scroll
end

return AboutPanel
