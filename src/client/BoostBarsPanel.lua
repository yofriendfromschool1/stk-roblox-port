--!strict
-- src/client/BoostBarsPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart addition (docs/divergences.md "Boost bars"): three thin bars for the local kart's skid charge / skid boost,
-- nitro tank and zipper boost, fed by BoostBars.lua through HudState. No backing slab: each bar is a subtle outlined
-- track with a coloured fill, plus a tiny label. The layout is fixed (no resizing when idle). Created lazily on the
-- first render() call so GameHud needs no extra top-level state; positioned by RaceHudMath.computeBoostBarsRect
-- (desktop: left of the speedometer; touch and narrow screens: under the lap counter). Off when Options > Interface
-- turns it off.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local BoostBars = require(Shared.hud.BoostBars)
local RaceHudMath = require(Shared.hud.RaceHudMath)

export type Params = {
	visible: boolean,
	viewportW: number,
	viewportH: number,
	isTouch: boolean,
	fontScale: number,
}

type RowGui = {
	label: TextLabel,
	fill: Frame,
	lastFraction: number,
	lastColor: Color3?,
	lastActive: boolean?,
}

type Panel = {
	root: Frame,
	rows: { [string]: RowGui },
	lastRect: string,
}

local BoostBarsPanel = {}

local LABEL_FRACTION = 0.27 -- share of the width taken by the tiny label
local panel: Panel? = nil

local function create(parent: Instance): Panel
	local root = Instance.new("Frame")
	root.Name = "BoostBars"
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.Visible = false
	root.ZIndex = 3
	root.Active = false
	root.Parent = parent

	local rows: { [string]: RowGui } = {}
	local count = #BoostBars.ROW_KEYS
	local gapFrac = RaceHudMath.BOOST_BARS_GAP
		/ (RaceHudMath.BOOST_BARS_ROW_HEIGHT * count + RaceHudMath.BOOST_BARS_GAP * (count - 1))
	local rowFrac = (1 - gapFrac * (count - 1)) / count
	for i, key in BoostBars.ROW_KEYS do
		local top = (i - 1) * (rowFrac + gapFrac)

		local label = Instance.new("TextLabel")
		label.Name = key .. "Label"
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.GothamBold
		label.Text = BoostBars.ROW_LABELS[key]
		label.TextColor3 = Color3.fromRGB(225, 228, 235)
		label.TextTransparency = 0.35
		label.TextStrokeColor3 = Color3.new(0, 0, 0)
		label.TextStrokeTransparency = 0.6
		label.TextXAlignment = Enum.TextXAlignment.Right
		label.TextScaled = true
		label.Position = UDim2.fromScale(0, top)
		label.Size = UDim2.fromScale(LABEL_FRACTION - 0.04, rowFrac)
		label.ZIndex = 4
		label.Parent = root
		local cap = Instance.new("UITextSizeConstraint")
		cap.MaxTextSize = 11
		cap.MinTextSize = 6
		cap.Parent = label

		local track = Instance.new("Frame")
		track.Name = key .. "Track"
		track.BackgroundColor3 = Color3.fromRGB(10, 12, 16)
		track.BackgroundTransparency = 0.55
		track.BorderSizePixel = 0
		track.Position = UDim2.fromScale(LABEL_FRACTION, top)
		track.Size = UDim2.fromScale(1 - LABEL_FRACTION, rowFrac)
		track.ZIndex = 4
		track.Parent = root
		local trackCorner = Instance.new("UICorner")
		trackCorner.CornerRadius = UDim.new(0.5, 0)
		trackCorner.Parent = track
		local stroke = Instance.new("UIStroke")
		stroke.Color = Color3.fromRGB(255, 255, 255)
		stroke.Transparency = 0.72
		stroke.Thickness = 1
		stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
		stroke.Parent = track

		local fill = Instance.new("Frame")
		fill.Name = "Fill"
		fill.BackgroundColor3 = Color3.new(1, 1, 1)
		fill.BorderSizePixel = 0
		fill.Size = UDim2.fromScale(0, 1)
		fill.ZIndex = 5
		fill.Parent = track
		local fillCorner = Instance.new("UICorner")
		fillCorner.CornerRadius = UDim.new(0.5, 0)
		fillCorner.Parent = fill

		if key == "skid" then
			-- Tier 1 threshold (1.0 s of the 3.0 s the bar spans).
			local mark = Instance.new("Frame")
			mark.Name = "Tier1Mark"
			mark.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
			mark.BackgroundTransparency = 0.45
			mark.BorderSizePixel = 0
			mark.AnchorPoint = Vector2.new(0.5, 0)
			mark.Position = UDim2.fromScale(BoostBars.TIER1_MARK, 0.15)
			mark.Size = UDim2.new(0, 1, 0.7, 0)
			mark.ZIndex = 6
			mark.Parent = track
		end

		rows[key] = { label = label, fill = fill, lastFraction = -1, lastColor = nil, lastActive = nil }
	end
	return { root = root, rows = rows, lastRect = "" }
end

-- Draws the bars once per frame; cheap when nothing changed (rect, fill, colour and label state are cached).
function BoostBarsPanel.render(parent: Instance, params: Params, bars: BoostBars.State?)
	if panel == nil then
		if not params.visible or bars == nil then
			return
		end
		panel = create(parent)
	end
	local p = panel :: Panel
	if p.root.Parent ~= parent then
		p.root.Parent = parent
	end
	local show = params.visible and bars ~= nil
	if p.root.Visible ~= show then
		p.root.Visible = show
	end
	if not show or bars == nil or params.viewportW <= 0 or params.viewportH <= 0 then
		return
	end

	local rect = RaceHudMath.computeBoostBarsRect(params.viewportW, params.viewportH, params.isTouch)
	local rectKey = string.format("%d,%d,%d,%d", rect.x, rect.y, rect.width, rect.height)
	if rectKey ~= p.lastRect then
		p.lastRect = rectKey
		p.root.Position = UDim2.fromOffset(rect.x, rect.y)
		p.root.Size = UDim2.fromOffset(rect.width, rect.height)
	end

	for _, row in BoostBars.rows(bars) do
		local gui = p.rows[row.key]
		if math.abs(row.fraction - gui.lastFraction) > 0.0005 then
			gui.lastFraction = row.fraction
			gui.fill.Size = UDim2.fromScale(row.fraction, 1)
		end
		local color = Color3.fromRGB(row.color[1], row.color[2], row.color[3])
		if color ~= gui.lastColor then
			gui.lastColor = color
			gui.fill.BackgroundColor3 = color
		end
		if gui.lastActive ~= row.active then
			gui.lastActive = row.active
			gui.label.TextTransparency = if row.active then 0.05 else 0.35
		end
	end
end

return BoostBarsPanel
