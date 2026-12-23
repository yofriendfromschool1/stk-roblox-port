--!strict
-- src/client/menu/RaceSetupPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/track_info.stkgui and src/states_screens/track_info_screen.cpp (STK 1.5): the high scores
-- for exactly this race, the race options below, and on the right the screenshot, "Track by ..." and the green check that
-- starts the race. OpenKart adds the ghost list of a time trial beside the high scores.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CatalogData = require(Shared.menu.CatalogData)
local ClassicSkin = require("./ClassicSkin")
local ClientHighscoreState = require("../ClientHighscoreState")
local GhostPickerPanel = require("./GhostPickerPanel")
local HighscoreModel = require(Shared.records.HighscoreModel)
local MenuFlow = require(Shared.menu.MenuFlow)
local SkinWidgets = require("./SkinWidgets")

export type Args = {
	screen: Frame,
	header: TextLabel,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> (),
	menuState: MenuFlow.MenuState,
	onChanged: () -> (), -- the settings changed: draw again
	onStart: () -> (),
}

export type Handle = {
	refresh: (onScreen: boolean) -> (),
}

local RaceSetupPanel = {}

local ROW_PX = 44
local LEFT_WIDTH = 0.66
local TOP, HEIGHT = 0.11, 0.87

local function kartIcon(kartId: string): string?
	for _, kart in CatalogData.karts do
		if kart.id == kartId then
			return kart.iconId
		end
	end
	return nil
end

function RaceSetupPanel.create(args: Args): Handle
	local screen, trackConn, menuState = args.screen, args.trackConn, args.menuState

	-- High scores (track_info.stkgui:L10-L14)
	local scoreBox = ClassicSkin.makeGlassBox(
		screen,
		"HighscoreBox",
		UDim2.fromScale(0.02, TOP),
		UDim2.fromScale(LEFT_WIDTH, HEIGHT * 0.49),
		8
	)
	SkinWidgets.label(
		scoreBox,
		"HighscoreTitle",
		"High Scores",
		UDim2.fromScale(0.03, 0.04),
		UDim2.fromScale(0.94, 0.12),
		22,
		Enum.TextXAlignment.Center
	)
	type ScoreRow = { icon: ImageLabel, text: TextLabel, time: TextLabel }
	local rows: { ScoreRow } = {}
	for index = 1, HighscoreModel.ENTRIES_PER_KEY do
		local row = Instance.new("Frame")
		row.Name = "Score_" .. index
		row.Position = UDim2.fromScale(0.025, 0.18 + (index - 1) * 0.157)
		row.Size = UDim2.fromScale(0.95, 0.15)
		row.BackgroundColor3 = Color3.new(1, 1, 1)
		row.BackgroundTransparency = if index % 2 == 1 then 0.65 else 0.85
		row.BorderSizePixel = 0
		row.ZIndex = 9
		row.Parent = scoreBox
		local icon = Instance.new("ImageLabel")
		icon.Name = "KartIcon"
		icon.AnchorPoint = Vector2.new(0, 0.5)
		icon.Position = UDim2.fromScale(0.012, 0.5)
		icon.Size = UDim2.fromScale(0.94, 0.94)
		icon.SizeConstraint = Enum.SizeConstraint.RelativeYY
		icon.BackgroundTransparency = 1
		icon.ScaleType = Enum.ScaleType.Fit
		icon.ZIndex = 11
		icon.Parent = row
		rows[index] = {
			icon = icon,
			text = SkinWidgets.label(
				row,
				"Name",
				"(Empty)",
				UDim2.fromScale(0.11, 0.08),
				UDim2.fromScale(0.52, 0.84),
				18
			),
			time = SkinWidgets.label(
				row,
				"Time",
				"",
				UDim2.fromScale(0.64, 0.08),
				UDim2.fromScale(0.34, 0.84),
				18,
				Enum.TextXAlignment.Right
			),
		}
	end

	local ghosts = GhostPickerPanel.create(screen, trackConn, function(slots)
		MenuFlow.setConfig(menuState, { ghostSlots = slots })
		args.onChanged()
	end)

	-- Race options (track_info.stkgui:L17-L83): a spinner or checkbox on the left, what it sets on the right
	local optionBox = ClassicSkin.makeGlassBox(
		screen,
		"RaceOptionsBox",
		UDim2.fromScale(0.02, TOP + HEIGHT * 0.51),
		UDim2.fromScale(LEFT_WIDTH, HEIGHT * 0.49),
		8
	)
	local list = Instance.new("Frame")
	list.Name = "Options"
	list.Position = UDim2.fromScale(0.03, 0)
	list.Size = UDim2.fromScale(0.94, 1)
	list.BackgroundTransparency = 1
	list.ZIndex = 9
	list.Parent = optionBox
	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.VerticalAlignment = Enum.VerticalAlignment.Center
	layout.Padding = UDim.new(0.03, 0)
	layout.Parent = list

	local order = 0
	local function optionRow(name: string, text: string): (Frame, TextLabel)
		order += 1
		local row = Instance.new("Frame")
		row.Name = name
		row.LayoutOrder = order
		row.Size = UDim2.new(1, 0, 0, ROW_PX)
		row.BackgroundTransparency = 1
		row.ZIndex = 10
		row.Parent = list
		local label = SkinWidgets.label(row, "Text", text, UDim2.fromScale(0.44, 0.1), UDim2.fromScale(0.56, 0.8), 20)
		return row, label
	end
	local function spinnerRow(
		name: string,
		text: string,
		onStep: (number) -> ()
	): (Frame, SkinWidgets.Spinner, TextLabel)
		local row, label = optionRow(name, text)
		local spinner = SkinWidgets.makeSpinner(
			row,
			name .. "Spinner",
			UDim2.fromOffset(0, 0),
			UDim2.new(0.41, 0, 0, ROW_PX),
			false,
			trackConn,
			function(step)
				onStep(step)
				args.onChanged()
			end
		)
		return row, spinner, label
	end

	local typeRow, typeSpinner = spinnerRow("BattleTypeRow", "Battle type", function()
		MenuFlow.toggleBattleType(menuState)
	end)
	local limitRow, limitSpinner = spinnerRow("ArenaLimitRow", "The match ends at", function(step)
		MenuFlow.cycleArenaLimit(menuState, step)
	end)
	local teamRow, teamSpinner = spinnerRow("ArenaTeamRow", "Your team", function(step)
		MenuFlow.cycleArenaTeam(menuState, step)
	end)
	local lapsRow, lapsSpinner = spinnerRow("LapsRow", "Number of laps", function(step)
		MenuFlow.setConfig(menuState, { laps = menuState.config.laps + step })
	end)
	local aiRow, aiSpinner = spinnerRow("AiRow", "Number of AI karts", function(step)
		MenuFlow.setConfig(menuState, { aiCount = menuState.config.aiCount + step })
	end)
	local reverseRow = optionRow("ReverseRow", "Drive in reverse")
	local reverseCheck = SkinWidgets.makeCheckbox(
		reverseRow,
		"ReverseCheckbox",
		UDim2.new(0.205, -ROW_PX / 2, 0, 0),
		ROW_PX,
		trackConn,
		function()
			MenuFlow.setConfig(menuState, { reverse = not menuState.config.reverse })
			args.onChanged()
		end
	)
	args.enforceMinTarget(reverseCheck.button)
	local emptyRow = optionRow("NoOptionsRow", "")
	SkinWidgets.label(
		emptyRow,
		"NoOptions",
		"",
		UDim2.fromScale(0, 0.1),
		UDim2.fromScale(1, 0.8),
		20,
		Enum.TextXAlignment.Center
	)
	local noOptions = emptyRow:FindFirstChild("NoOptions") :: TextLabel

	-- Right pane (track_info.stkgui:L87-L104)
	local right = Instance.new("Frame")
	right.Name = "RightPane"
	right.Position = UDim2.fromScale(0.70, TOP)
	right.Size = UDim2.fromScale(0.28, HEIGHT)
	right.BackgroundTransparency = 1
	right.ZIndex = 8
	right.Parent = screen
	local preview = Instance.new("ImageLabel")
	preview.Name = "TrackScreenshot"
	preview.AnchorPoint = Vector2.new(0.5, 0)
	preview.Position = UDim2.fromScale(0.5, 0)
	preview.Size = UDim2.fromScale(1, 0.38)
	preview.BackgroundTransparency = 1
	preview.ScaleType = Enum.ScaleType.Stretch
	preview.ZIndex = 10
	preview.Parent = right
	local ratio = Instance.new("UIAspectRatioConstraint") -- custom_ratio="1.33333"
	ratio.AspectRatio = 4 / 3
	ratio.Parent = preview
	local infoBox = ClassicSkin.makeGlassBox(right, "InfoBox", UDim2.fromScale(0, 0.40), UDim2.fromScale(1, 0.36), 9)
	local author = SkinWidgets.label(
		infoBox,
		"Author",
		"",
		UDim2.fromScale(0.06, 0.12),
		UDim2.fromScale(0.88, 0.42),
		20,
		Enum.TextXAlignment.Center
	)
	author.TextWrapped = true
	local detail = SkinWidgets.label(
		infoBox,
		"Detail",
		"",
		UDim2.fromScale(0.06, 0.58),
		UDim2.fromScale(0.88, 0.32),
		18,
		Enum.TextXAlignment.Center
	)
	detail.TextWrapped = true

	local start = SkinWidgets.makeIconCell(right, "StartRaceBtn", "GreenCheck", "Start Race", 0.28, 22)
	start.button.Position = UDim2.fromScale(0.1, 0.78)
	start.button.Size = UDim2.fromScale(0.8, 0.21)
	start.label:SetAttribute("OpenKartSkinRole", "FocusedText")
	start.label.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	start.label.TextStrokeTransparency = 0.3
	trackConn(start.button.Activated:Connect(args.onStart))

	local function drawScores()
		local cfg = menuState.config
		local isGp = cfg.gpId ~= nil and cfg.gpId ~= ""
		local eggs = cfg.raceType == "EASTER_EGG_HUNT"
		local top = HighscoreModel.top(ClientHighscoreState.records(), {
			mode = if isGp then "GRAND_PRIX" else cfg.raceType,
			track = if isGp then cfg.gpId :: string else cfg.trackId,
			difficulty = cfg.difficulty,
			karts = cfg.aiCount + 1,
			laps = if isGp or eggs then 0 else cfg.laps,
			reverse = not isGp and not eggs and cfg.reverse == true,
		})
		local player = Players.LocalPlayer.Name
		for index, row in rows do
			local entry = top[index]
			local icon = if entry ~= nil then kartIcon(entry.kart) else nil
			if icon ~= nil then
				row.icon:SetAttribute("OpenKartMenuIconKey", "")
				row.icon.Image = icon
			else
				ClassicSkin.setMenuIcon(row.icon, "RandomKart")
			end
			row.text.Text = if entry ~= nil then player else "(Empty)"
			row.time.Text = if entry ~= nil then HighscoreModel.formatTime(entry.time) else ""
		end
	end

	local wasOnScreen = false
	local function refresh(onScreen: boolean)
		local cfg = menuState.config
		local raceType = cfg.raceType
		local track: CatalogData.TrackEntry? = nil
		for _, entry in CatalogData.tracks do
			if entry.id == cfg.trackId then
				track = entry
			end
		end
		local cup = if cfg.gpId ~= nil and cfg.gpId ~= "" then MenuFlow.getGrandPrix(cfg.gpId) else nil
		local isGp = cup ~= nil
		local isArena = MenuFlow.isArenaRaceType(raceType)
		local eggs = raceType == "EASTER_EGG_HUNT"
		local timeTrial = raceType == "TIME_TRIAL" and not isGp

		args.header.Text = if cup ~= nil then cup.name elseif track ~= nil then track.name else "Random Track"
		if track ~= nil then
			preview:SetAttribute("OpenKartMenuIconKey", "")
			preview.Image = track.screenshotId
		else
			ClassicSkin.setMenuIcon(preview, "TrackRandom")
		end
		if cup ~= nil then
			author.Text = string.format("Grand Prix with %d races", #cup.tracks)
			detail.Text = if track ~= nil then "First race: " .. track.name else ""
		elseif track ~= nil then
			author.Text = "Track by " .. track.designer
			detail.Text = if isArena then MenuFlow.arenaLabel(track) else ""
		else
			author.Text = "The track is drawn when the race starts"
			detail.Text = ""
		end

		-- STK keeps no high scores for the arena modes and Follow the Leader; the options move up instead.
		local hasScores = not isArena and raceType ~= "FOLLOW_THE_LEADER"
		scoreBox.Visible = hasScores
		scoreBox.Size = UDim2.fromScale(if timeTrial then LEFT_WIDTH * 0.46 else LEFT_WIDTH, HEIGHT * 0.49)
		for _, row in rows do -- the narrower box leaves the icon a larger share of the row
			row.text.Position = UDim2.fromScale(if timeTrial then 0.2 else 0.11, 0.08)
			row.text.Size = UDim2.fromScale(if timeTrial then 0.43 else 0.52, 0.84)
		end
		ghosts.frame.Position = UDim2.fromScale(0.02 + LEFT_WIDTH * 0.475, TOP)
		ghosts.frame.Size = UDim2.fromScale(LEFT_WIDTH * 0.525, HEIGHT * 0.49)
		ghosts.setVisible(timeTrial)
		optionBox.Position = UDim2.fromScale(0.02, if hasScores then TOP + HEIGHT * 0.51 else TOP)

		typeRow.Visible = raceType == "THREE_STRIKES" or raceType == "FREE_FOR_ALL"
		typeSpinner.setText(if raceType == "THREE_STRIKES" then "3 Strikes" else "Free For All")
		limitRow.Visible = isArena and raceType ~= "THREE_STRIKES"
		limitSpinner.setText(MenuFlow.arenaLimitLabel(cfg))
		teamRow.Visible = raceType == "SOCCER" or raceType == "CAPTURE_THE_FLAG"
		teamSpinner.setText((string.gsub(MenuFlow.arenaTeamLabel(cfg), "^Team: ", "")))
		-- FTL (follow_the_leader.cpp:L41) and egg hunts have no laps; a Grand Prix takes laps and direction from the cup
		lapsRow.Visible = not isArena and not isGp and not eggs and raceType ~= "FOLLOW_THE_LEADER"
		lapsSpinner.setText(tostring(cfg.laps))
		aiRow.Visible = not eggs and raceType ~= "TIME_TRIAL"
		aiSpinner.setText(tostring(cfg.aiCount))
		reverseRow.Visible = not isArena and not isGp and not eggs
		reverseCheck.setChecked(cfg.reverse == true)
		emptyRow.Visible = eggs
		noOptions.Text = "Find every egg as fast as you can"

		drawScores()
		if onScreen then
			if timeTrial then
				ghosts.refresh(cfg)
			end
			if not wasOnScreen then
				ClientHighscoreState.refresh(drawScores)
			end
		end
		wasOnScreen = onScreen
	end

	return { refresh = refresh }
end

return RaceSetupPanel
