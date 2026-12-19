--!strict
-- src/client/BoostStatsPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart addition (docs/divergences.md "Boost stats panel"): a three-row text panel for the local kart's
-- nitro / skid / zipper usage, fed by BoostStats.lua through HudState. Created lazily on the first render() call so
-- GameHud needs no extra top-level state; positioned by RaceHudMath.computeBoostStatsRect (desktop: left of the
-- speedometer; touch and narrow screens: under the lap counter). Off unless Options > Interface turns it on.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local BoostStats = require(Shared.hud.BoostStats)
local RaceHudMath = require(Shared.hud.RaceHudMath)

export type Params = {
	visible: boolean,
	viewportW: number,
	viewportH: number,
	isTouch: boolean,
	fontScale: number,
}

type RowGui = {
	bar: Frame,
	label: TextLabel,
	value: TextLabel,
	lastValueText: string,
	lastActive: boolean?,
}

type Panel = {
	root: Frame,
	rows: { [string]: RowGui },
	lastRect: string,
	lastFontScale: number,
}

local BoostStatsPanel = {}

local panel: Panel? = nil

local function color(rgb: { number }): Color3
	return Color3.fromRGB(rgb[1], rgb[2], rgb[3])
end

local function create(parent: Instance): Panel
	local root = Instance.new("Frame")
	root.Name = "BoostStats"
	root.BackgroundColor3 = Color3.fromRGB(12, 14, 18)
	root.BackgroundTransparency = 0.4
	root.BorderSizePixel = 0
	root.Visible = false
	root.ZIndex = 3
	root.Active = false
	root.Parent = parent
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 6)
	corner.Parent = root

	local rows: { [string]: RowGui } = {}
	local count = #BoostStats.ROW_KEYS
	local padFrac = RaceHudMath.BOOST_STATS_PAD
		/ (RaceHudMath.BOOST_STATS_ROW_HEIGHT * count + RaceHudMath.BOOST_STATS_PAD * 2)
	local rowFrac = (1 - padFrac * 2) / count
	for i, key in BoostStats.ROW_KEYS do
		local rgb = BoostStats.COLORS[key]
		local top = padFrac + (i - 1) * rowFrac

		local bar = Instance.new("Frame")
		bar.Name = key .. "Bar"
		bar.BackgroundColor3 = color(rgb)
		bar.BorderSizePixel = 0
		bar.Position = UDim2.fromScale(0.02, top + rowFrac * 0.12)
		bar.Size = UDim2.fromScale(0.014, rowFrac * 0.76)
		bar.ZIndex = 4
		bar.Parent = root

		local label = Instance.new("TextLabel")
		label.Name = key .. "Label"
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.GothamBold
		label.Text = BoostStats.ROW_LABELS[key]
		label.TextColor3 = color(rgb)
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextScaled = true
		label.Position = UDim2.fromScale(0.06, top)
		label.Size = UDim2.fromScale(0.25, rowFrac)
		label.ZIndex = 4
		label.Parent = root
		local labelCap = Instance.new("UITextSizeConstraint")
		labelCap.MaxTextSize = 16
		labelCap.MinTextSize = 6
		labelCap.Parent = label

		local value = Instance.new("TextLabel")
		value.Name = key .. "Value"
		value.BackgroundTransparency = 1
		value.Font = Enum.Font.GothamMedium
		value.Text = ""
		value.TextColor3 = Color3.fromRGB(240, 240, 245)
		value.TextXAlignment = Enum.TextXAlignment.Right
		value.TextScaled = true
		value.Position = UDim2.fromScale(0.31, top)
		value.Size = UDim2.fromScale(0.67, rowFrac)
		value.ZIndex = 4
		value.Parent = root
		local valueCap = Instance.new("UITextSizeConstraint")
		valueCap.MaxTextSize = 15
		valueCap.MinTextSize = 6
		valueCap.Parent = value

		rows[key] = { bar = bar, label = label, value = value, lastValueText = "", lastActive = nil }
	end
	return { root = root, rows = rows, lastRect = "", lastFontScale = 0 }
end

-- Draws the panel once per frame; cheap when nothing changed (text and rect are cached).
function BoostStatsPanel.render(parent: Instance, params: Params, stats: BoostStats.State?)
	if panel == nil then
		if not params.visible or stats == nil then
			return
		end
		panel = create(parent)
	end
	local p = panel :: Panel
	if p.root.Parent ~= parent then
		p.root.Parent = parent
	end
	local show = params.visible and stats ~= nil
	if p.root.Visible ~= show then
		p.root.Visible = show
	end
	if not show or stats == nil or params.viewportW <= 0 or params.viewportH <= 0 then
		return
	end

	local rect = RaceHudMath.computeBoostStatsRect(params.viewportW, params.viewportH, params.isTouch)
	local rectKey = string.format("%d,%d,%d,%d", rect.x, rect.y, rect.width, rect.height)
	if rectKey ~= p.lastRect then
		p.lastRect = rectKey
		p.root.Position = UDim2.fromOffset(rect.x, rect.y)
		p.root.Size = UDim2.fromOffset(rect.width, rect.height)
	end

	for _, row in BoostStats.rows(stats) do
		local gui = p.rows[row.key]
		local text = string.format("%s  last %s", row.totalText, row.lastText)
		if text ~= gui.lastValueText then
			gui.lastValueText = text
			gui.value.Text = text
		end
		if gui.lastActive ~= row.active then
			gui.lastActive = row.active
			local alpha = if row.active then 0.0 else 0.35
			gui.bar.BackgroundTransparency = alpha
			gui.label.TextTransparency = alpha
			gui.value.TextTransparency = if row.active then 0.0 else 0.15
		end
	end
end

return BoostStatsPanel
