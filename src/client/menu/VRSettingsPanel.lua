--!strict
-- src/client/menu/VRSettingsPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) data/gui/screens/vr_settings.stkgui and
-- src/vr/vr_settings_screen.cpp:L114-L260: every VR option under its reference name, in its three columns
-- (Driving, Comfort, Mirror and HUD), with "Recenter view". Used by Options -> VR and by the pause menu's
-- VR Settings, so opening it mid race changes nothing but the settings.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./ClassicSkin")
local ClientSettingsState = require("../ClientSettingsState")
local SkinWidgets = require("./SkinWidgets")
local VRSession = require("../vr/VRSession")
local VRSettingsModel = require(Shared.vr.VRSettingsModel)

local VRSettingsPanel = {}

export type Panel = {
	root: Frame,
	refresh: () -> (),
	destroy: () -> (),
}

local ROW = 40
local HEADING = 34
local THREE_COLUMNS_FROM = 900 -- px of parent width

local function label(parent: Instance, name: string, text: string, role: string): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.Font = ClassicSkin.FONT_BODY
	l.TextSize = 15
	l.TextWrapped = true
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	l.Text = text
	l.ZIndex = 12
	l:SetAttribute("OpenKartSkinRole", role)
	l:SetAttribute("OpenKartBaseTextSize", 15)
	l.Parent = parent
	return l
end

-- `parent` sizes the panel's width; the panel reports its own height.
function VRSettingsPanel.create(parent: Instance, trackConn: (RBXScriptConnection) -> ()): Panel
	local root = Instance.new("Frame")
	root.Name = "VrSettingsPanel"
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.Size = UDim2.new(1, -10, 0, 0)
	root.ZIndex = 10
	root.Parent = parent

	local updaters: { (VRSettingsModel.VrSettings) -> () } = {}
	local columns: { Frame } = {}
	local rows = { 0, 0, 0 }
	for column = 1, 3 do
		local frame = Instance.new("Frame")
		frame.Name = "Column" .. column
		frame.BackgroundTransparency = 1
		frame.ZIndex = 10
		frame.Parent = root
		columns[column] = frame
		local heading = label(frame, "Heading", VRSettingsModel.COLUMN_TITLES[column], "EmphasisText")
		heading.Size = UDim2.new(1, -12, 0, HEADING)
		heading.Position = UDim2.fromOffset(8, 0)
		heading.TextSize = 18
		heading:SetAttribute("OpenKartBaseTextSize", 18)
	end

	local function set(key: string, value: any)
		ClientSettingsState.update(function(s)
			(s.vr :: any)[key] = value
		end)
	end
	local function get(key: string): any
		return (ClientSettingsState.get().vr :: any)[key]
	end

	for _, row in VRSettingsModel.ROWS do
		local column = row.column
		local holder = Instance.new("Frame")
		holder.Name = row.key
		holder.BackgroundTransparency = 1
		holder.Position = UDim2.fromOffset(0, HEADING + rows[column] * ROW)
		holder.Size = UDim2.new(1, 0, 0, ROW)
		holder.ZIndex = 10
		holder.Parent = columns[column]
		rows[column] += 1

		local title = label(holder, "Title", row.title, "BodyText")
		title.Position = UDim2.fromOffset(8, 0)
		title.Size = UDim2.new(0.44, -10, 1, 0)

		if row.kind == "bool" then
			local check = SkinWidgets.makeCheckbox(
				holder,
				row.key .. "Toggle",
				UDim2.new(0.44, 4, 0, 4),
				32,
				trackConn,
				function()
					set(row.key, not get(row.key))
				end
			)
			table.insert(updaters, function(vr)
				check.setChecked((vr :: any)[row.key] == true)
			end)
		else
			local gauge = row.kind == "float"
			local spinner = SkinWidgets.makeSpinner(
				holder,
				row.key,
				UDim2.new(0.44, 2, 0, 2),
				UDim2.new(0.56, -8, 0, 36),
				gauge,
				trackConn,
				function(step)
					set(row.key, VRSettingsModel.stepped(row, get(row.key), step))
				end
			)
			table.insert(updaters, function(vr)
				local value = (vr :: any)[row.key]
				spinner.setText(VRSettingsModel.label(row, value))
				if gauge then
					local scale = row.scale or 1
					local shown = value / scale
					local min, max = row.min or 0, row.max or 1
					spinner.setFraction(math.clamp((shown - min) / (max - min), 0, 1))
				end
			end)
		end
	end

	-- under the Driving column: recentre, and what the controls do
	local recenter = ClassicSkin.makeGlassButton(
		columns[1],
		"VrRecenterBtn",
		"Recenter view",
		UDim2.fromOffset(8, HEADING + rows[1] * ROW + 4),
		UDim2.new(1, -16, 0, 36),
		trackConn
	)
	trackConn(recenter.Activated:Connect(function()
		VRSession.recenter()
	end))
	rows[1] += 1
	local help = label(
		columns[1],
		"Controls",
		"Right trigger gas, left brake. A fire, B nitro, X drift, Y rescue. Grip to hold the wheel.",
		"BodyText"
	)
	help.Position = UDim2.fromOffset(8, HEADING + rows[1] * ROW + 2)
	help.Size = UDim2.new(1, -16, 0, 2 * ROW)
	help.TextYAlignment = Enum.TextYAlignment.Top
	rows[1] += 2

	local function arrange()
		-- AbsoluteSize includes every UIScale above; the layout is chosen in unscaled pixels
		local scale = 1
		local ancestor: Instance? = root.Parent
		while ancestor ~= nil do
			local uiScale = ancestor:FindFirstChildOfClass("UIScale")
			if uiScale ~= nil then
				scale *= uiScale.Scale
			end
			ancestor = ancestor.Parent
		end
		local width = root.AbsoluteSize.X / math.max(0.01, scale)
		local wide = width >= THREE_COLUMNS_FROM
		local y = 0
		for column, frame in columns do
			local height = HEADING + rows[column] * ROW
			if wide then
				frame.Position = UDim2.fromScale((column - 1) / 3, 0)
				frame.Size = UDim2.new(1 / 3, -4, 0, height)
				y = math.max(y, height)
			else
				frame.Position = UDim2.fromOffset(0, y)
				frame.Size = UDim2.new(1, 0, 0, height)
				y += height + 8
			end
		end
		root.Size = UDim2.new(1, -10, 0, y)
	end
	trackConn(root:GetPropertyChangedSignal("AbsoluteSize"):Connect(arrange))
	arrange()

	local function refresh()
		local vr = ClientSettingsState.get().vr
		for _, update in updaters do
			update(vr)
		end
	end
	refresh()
	local unsubscribe = ClientSettingsState.subscribe(function()
		refresh()
	end)

	return {
		root = root,
		refresh = refresh,
		destroy = function()
			unsubscribe()
			root:Destroy()
		end,
	}
end

return VRSettingsPanel
