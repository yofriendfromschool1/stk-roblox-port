--!strict
-- src/client/menu/HighscoresPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/high_score_selection.stkgui and src/states_screens/high_score_selection.cpp
-- (STK 1.5): a list of the player's best times with the mode tabs along the bottom.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("./ClassicSkin")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local CatalogData = require(Shared.menu.CatalogData)
local GrandPrixData = require(Shared.race.modes.GrandPrixData)
local HighscoreModel = require(Shared.records.HighscoreModel)

export type Handle = {
	refresh: () -> (),
}

local HighscoresPanel = {}

-- high_score_selection.cpp:L143-L161 column proportions.
local WEIGHTS: { [string]: number } = {
	Track = 7,
	["Grand Prix"] = 7,
	Difficulty = 4,
	["Number of karts"] = 4,
	Laps = 3,
	Reverse = 3,
	Time = 4,
}

local function trackName(id: string): string
	for _, entry in CatalogData.tracks do
		if entry.id == id then
			return entry.name
		end
	end
	for _, cup in GrandPrixData do
		if cup.id == id then
			return cup.name
		end
	end
	return id
end

function HighscoresPanel.create(
	screenFrame: Frame,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> ()
): Handle
	local tableBox = ClassicSkin.makeGlassBox(
		screenFrame,
		"HighscoresBox",
		UDim2.fromScale(0.02, 0.11),
		UDim2.fromScale(0.96, 0.72),
		8
	)

	local header = Instance.new("Frame")
	header.Name = "HeaderRow"
	header.BackgroundTransparency = 1
	header.Position = UDim2.fromOffset(12, 8)
	header.Size = UDim2.new(1, -24, 0, 26)
	header.ZIndex = 12
	header.Parent = tableBox

	local rows = Instance.new("ScrollingFrame")
	rows.Name = "RowsScroll"
	rows.Position = UDim2.fromOffset(12, 40)
	rows.Size = UDim2.new(1, -24, 1, -48)
	rows.BackgroundTransparency = 1
	rows.BorderSizePixel = 0
	rows.ScrollBarThickness = 6
	rows.ScrollingDirection = Enum.ScrollingDirection.Y
	rows.AutomaticCanvasSize = Enum.AutomaticSize.Y
	rows.CanvasSize = UDim2.fromScale(0, 0)
	rows.ZIndex = 12
	rows.Parent = tableBox
	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 3)
	layout.Parent = rows

	local empty = Instance.new("TextLabel")
	empty.Name = "EmptyLabel"
	empty.BackgroundTransparency = 1
	empty.Position = UDim2.fromScale(0.05, 0.4)
	empty.Size = UDim2.new(0.9, 0, 0, 56)
	empty.Font = ClassicSkin.FONT_BODY
	empty.TextSize = 17
	empty.TextWrapped = true
	empty.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	empty.ZIndex = 13
	empty.Parent = tableBox

	local function makeRow(parent: Frame, cells: { string }, titles: { string }, isHeader: boolean)
		local total = 0
		for _, title in titles do
			total += WEIGHTS[title] or 4
		end
		local x = 0
		for index, text in cells do
			local weight = WEIGHTS[titles[index]] or 4
			local cell = Instance.new("TextLabel")
			cell.Name = "Cell_" .. tostring(index)
			cell.BackgroundTransparency = 1
			cell.Position = UDim2.fromScale(x / total, 0)
			cell.Size = UDim2.new(weight / total, -6, 1, 0)
			cell.Font = if isHeader then ClassicSkin.FONT_TITLE else ClassicSkin.FONT_BODY
			cell.TextSize = 15
			cell.TextScaled = true
			cell.TextXAlignment = if index == 1 then Enum.TextXAlignment.Left else Enum.TextXAlignment.Center
			cell.TextColor3 = if isHeader then ClassicSkin.COLOR_HEADER_BOTTOM else ClassicSkin.COLOR_TEXT_FOCUSED
			cell.TextStrokeTransparency = 0.35
			cell.Text = text
			cell.ZIndex = 14
			local limit = Instance.new("UITextSizeConstraint")
			limit.MaxTextSize = 16
			limit.Parent = cell
			cell.Parent = parent
			x += weight
		end
	end

	local selected: HighscoreModel.Mode = "NORMAL_RACE"
	local records: { HighscoreModel.Record } = {}
	local loading = false
	local tabs: { [string]: TextButton } = {}

	local function render()
		header:ClearAllChildren()
		for _, child in rows:GetChildren() do
			if child:IsA("Frame") then
				child:Destroy()
			end
		end
		local titles = HighscoreModel.columns(selected)
		makeRow(header, titles, titles, true)
		local list = HighscoreModel.list(records, selected, trackName)
		for index, record in list do
			local row = Instance.new("Frame")
			row.Name = "Row_" .. tostring(index)
			row.LayoutOrder = index
			row.Size = UDim2.new(1, -8, 0, 30)
			row.BorderSizePixel = 0
			row.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
			row.BackgroundTransparency = if index % 2 == 0 then 0.88 else 0.94
			row.ZIndex = 13
			row.Parent = rows
			makeRow(row, HighscoreModel.row(record, trackName(record.track)), titles, false)
		end
		empty.Visible = #list == 0
		empty.Text = if loading and selected ~= "LAP_TRIAL"
			then "Loading high scores..."
			else HighscoreModel.emptyText(selected)
		for mode, button in tabs do
			ClassicSkin.setButtonSelected(button, mode == selected)
		end
	end

	local count = #HighscoreModel.TABS
	for index, tab in HighscoreModel.TABS do
		local button = ClassicSkin.makeGlassButton(
			screenFrame,
			"Tab_" .. tab.mode,
			"",
			UDim2.fromScale(0.02 + (index - 1) * 0.96 / count, 0.845),
			UDim2.fromScale(0.96 / count - 0.008, 0.14),
			trackConn
		)
		enforceMinTarget(button)
		local icon = Instance.new("ImageLabel")
		icon.Name = "Icon"
		icon.BackgroundTransparency = 1
		icon.Position = UDim2.fromScale(0.1, 0.04)
		icon.Size = UDim2.fromScale(0.8, 0.62)
		icon.ScaleType = Enum.ScaleType.Fit
		icon.ZIndex = 13
		ClassicSkin.setMenuIcon(icon, tab.icon)
		icon.Parent = button
		local label = Instance.new("TextLabel")
		label.Name = "Title"
		label.BackgroundTransparency = 1
		label.Position = UDim2.fromScale(0.04, 0.68)
		label.Size = UDim2.fromScale(0.92, 0.28)
		label.Font = ClassicSkin.FONT_BODY
		label.TextScaled = true
		label.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		label.Text = tab.label
		label.ZIndex = 13
		label.Parent = button
		tabs[tab.mode] = button
		trackConn(button.Activated:Connect(function()
			selected = tab.mode
			render()
		end))
	end

	local function refresh()
		render()
		if loading then
			return
		end
		loading = true
		render()
		task.spawn(function()
			local remotes = ReplicatedStorage:WaitForChild("OpenKartRemotes", 10)
			local remote = if remotes then remotes:WaitForChild("HighscoreSync", 10) else nil
			local ok, result = pcall(function(): any
				return if remote and remote:IsA("RemoteFunction") then remote:InvokeServer() else nil
			end)
			loading = false
			if ok and type(result) == "table" then
				local out: { HighscoreModel.Record } = {}
				for _, raw in result :: any do
					local record = HighscoreModel.sanitize(raw)
					if record ~= nil then
						table.insert(out, record)
					end
				end
				records = out
			end
			render()
		end)
	end

	return { refresh = refresh }
end

return HighscoresPanel
