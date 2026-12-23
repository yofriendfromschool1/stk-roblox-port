--!strict
-- src/client/menu/online/CreateServerScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/create_server.stkgui:L60-L125 and
-- src/states_screens/online/create_server_screen.cpp:L111-L116, L201-L211, L299, L313-L318 (STK 1.5):
-- one grey box of rows with the label on the left and the field on the right: name, max players, password, difficulty and
-- game mode ribbons, then OpenKart's AI karts and either the "Battle mode" spinner or the ranked checkbox; Cancel (back
-- arrow) and Create (green check) below them.
-- The typed name is filtered by the server (TextService) before anyone else sees it.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local OnlineGamepad = require("./OnlineGamepad")
local OnlineNet = require("./OnlineNet")
local OnlineWidgets = require("./OnlineWidgets")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MenuFlow = require(Shared.menu.MenuFlow)
local OnlineLayoutMath = require(Shared.ui.OnlineLayoutMath)

local CreateServerScreen = {}

export type Handle = {
	show: () -> (),
	hide: () -> (),
	onMessage: (any) -> (),
}

CreateServerScreen.DIFFICULTIES = {
	{ id = "novice", label = "Novice", icon = "DifficultyEasy" },
	{ id = "intermediate", label = "Intermediate", icon = "DifficultyMedium" },
	{ id = "expert", label = "Expert", icon = "DifficultyHard" },
	{ id = "best", label = "SuperTux", icon = "DifficultyBest" },
} :: { OnlineWidgets.RibbonEntry }

-- create_server.stkgui:L51-L60: Normal Race, Time Trial, Battle (mode_weapons.png) and Soccer (mode_soccer.png). The
-- Battle button's variants (Free-For-All, Capture The Flag, 3 Strikes) are chosen with the "Battle mode" spinner.
-- Follow the Leader runs online with an AI leader; Easter Egg Hunt and Grand Prix are offline-only (docs/divergences.md).
CreateServerScreen.MODES = {
	{ id = "NORMAL_RACE", label = "Normal Race", icon = "ModeNormal" },
	{ id = "TIME_TRIAL", label = "Time Trial", icon = "ModeTimeTrial" },
	{ id = "FOLLOW_THE_LEADER", label = "Follow the Leader", icon = "ModeFTL" },
	{ id = OnlineLayoutMath.BATTLE_RIBBON_ID, label = "Battle", icon = "ModeWeapons" },
	{ id = "SOCCER", label = "Soccer", icon = "ModeSoccer" },
} :: { OnlineWidgets.RibbonEntry }

function CreateServerScreen.build(frame: Frame, ctx: OnlineWidgets.Ctx, onCancel: () -> ()): Handle
	ctx.makeBack(frame, onCancel)
	ctx.makeHeader(frame, "Create Server")

	local robloxMax = Players.MaxPlayers
	local maxPlayers = OnlineLayoutMath.defaultMaxPlayers(robloxMax)
	local aiCount = 3
	local difficulty: MenuFlow.Difficulty = "intermediate"
	local raceType: MenuFlow.RaceType = "NORMAL_RACE"
	local ranked = true
	local creating = false

	-- create_server.stkgui:L6-L61: a centred box 89 % wide
	local panel =
		OnlineWidgets.panel(frame, "FormPanel", UDim2.fromScale(0.055, OnlineWidgets.TOP), UDim2.fromScale(0.89, 0.87))
	local form = Instance.new("ScrollingFrame") -- only phones are too short to show every row at once
	form.Name = "Form"
	form.Position = UDim2.new(0.02, 0, 0, 10)
	form.BackgroundTransparency = 1
	form.BorderSizePixel = 0
	form.ScrollBarThickness = 6
	form.ScrollBarImageColor3 = Color3.fromRGB(90, 90, 90)
	form.ScrollingDirection = Enum.ScrollingDirection.Y
	form.AutomaticCanvasSize = Enum.AutomaticSize.Y
	form.CanvasSize = UDim2.new()
	form.ZIndex = 9
	form.Parent = panel
	local rowLayout = Instance.new("UIListLayout")
	rowLayout.SortOrder = Enum.SortOrder.LayoutOrder
	rowLayout.VerticalFlex = Enum.UIFlexAlignment.SpaceBetween
	rowLayout.Padding = UDim.new(0, 5)
	rowLayout.Parent = form

	local rowCount = 0
	local FIELD_X, FIELD_W = 0.5, 0.485
	local plainRows: { Frame }, ribbonRows: { Frame } = {}, {}
	local function formRow(id: string, text: string, ribbon: boolean?): (Frame, TextLabel)
		rowCount += 1
		local row = Instance.new("Frame")
		row.Name = "Row_" .. id
		row.LayoutOrder = rowCount
		row.BackgroundTransparency = 1
		row.ZIndex = 9
		row.Parent = form
		table.insert(if ribbon == true then ribbonRows else plainRows, row)
		local label = OnlineWidgets.label(
			row,
			"Caption_" .. id,
			text,
			UDim2.fromScale(0.005, 0),
			UDim2.fromScale(FIELD_X - 0.02, 1),
			{ maxSize = 21 }
		)
		return row, label
	end
	local fieldPos, fieldSize = UDim2.new(FIELD_X, 0, 0.5, -18), UDim2.new(FIELD_W, 0, 0, 36)
	local spinnerPos, spinnerSize = UDim2.new(FIELD_X, 0, 0.5, -20), UDim2.new(FIELD_W, 0, 0, 40)

	local nameRow = formRow("Name", "Name of the server")
	local nameBox = OnlineWidgets.textBox(nameRow, "ServerNameBox", "Server name", fieldPos, fieldSize)
	nameBox.Text = OnlineLayoutMath.defaultServerName(Players.LocalPlayer.Name)

	local maxRow = formRow("MaxPlayers", "Max. number of players")
	local passwordRow = formRow("Password", "Password for private server (optional)")
	local passwordBox = OnlineWidgets.textBox(passwordRow, "PasswordBox", "No password", fieldPos, fieldSize)

	local maxSpinner: SkinWidgets.Spinner
	local aiSpinner: SkinWidgets.Spinner
	local battleSpinner: SkinWidgets.Spinner
	local battleIndex = 1
	local rankedCheck: SkinWidgets.Checkbox

	local diffRow = formRow("Difficulty", "Difficulty", true)
	local modeRow = formRow("Mode", "Game mode", true)
	local aiRow = formRow("AiKarts", "Number of AI karts")
	local lastRow, lastCaption = formRow("BattleOrRanked", "Battle mode")

	local function canBeRanked(): boolean
		return #passwordBox.Text == 0 and (raceType == "NORMAL_RACE" or raceType == "TIME_TRIAL")
	end

	local function refreshSpinners()
		local _, aiMax = OnlineLayoutMath.aiRange(maxPlayers)
		-- FTL needs the leader plus at least one more AI (race_setup_screen.cpp:L225-L227)
		local aiMin = if raceType == "FOLLOW_THE_LEADER" then 2 else 0
		aiCount = math.clamp(aiCount, aiMin, math.max(aiMin, aiMax))
		maxSpinner.setText(tostring(maxPlayers))
		maxSpinner.setFraction(
			(maxPlayers - OnlineLayoutMath.MAX_PLAYERS_MIN)
				/ math.max(OnlineLayoutMath.clampMaxPlayers(1000, robloxMax) - OnlineLayoutMath.MAX_PLAYERS_MIN, 1)
		)
		local hasAi = raceType ~= "TIME_TRIAL"
		aiSpinner.setText(if hasAi then tostring(aiCount) else "None")
		aiSpinner.setEnabled(hasAi)
		-- battles are never ranked, so the last row holds either their variant or the ranked choice
		local isBattle = OnlineLayoutMath.isBattleType(raceType)
		battleSpinner.root.Visible = isBattle
		battleSpinner.setText(OnlineLayoutMath.BATTLE_MODES[battleIndex].label)
		rankedCheck.button.Visible = not isBattle
		local eligible = canBeRanked()
		rankedCheck.setChecked(eligible and ranked)
		rankedCheck.setEnabled(eligible)
		rankedCheck.button.Selectable = eligible
		lastCaption.Text = if isBattle
			then "Battle mode"
			elseif eligible then "Ranked match (affects your rating)"
			elseif #passwordBox.Text > 0 then "Ranked match (not for private servers)"
			else "Ranked match (not in this mode)"
	end

	maxSpinner = SkinWidgets.makeSpinner(
		maxRow,
		"MaxPlayersSpinner",
		spinnerPos,
		spinnerSize,
		true,
		ctx.trackConn,
		function(step: number)
			maxPlayers = OnlineLayoutMath.clampMaxPlayers(maxPlayers + step, robloxMax)
			refreshSpinners()
		end
	)
	aiSpinner = SkinWidgets.makeSpinner(
		aiRow,
		"AiKartsSpinner",
		spinnerPos,
		spinnerSize,
		false,
		ctx.trackConn,
		function(step: number)
			local _, aiMax = OnlineLayoutMath.aiRange(maxPlayers)
			aiCount = math.clamp(aiCount + step, 0, aiMax)
			refreshSpinners()
		end
	)

	local ribbonPos, ribbonSize = UDim2.fromScale(FIELD_X - 0.13, 0), UDim2.fromScale(FIELD_W + 0.13, 1)
	local diffRibbon: OnlineWidgets.Ribbon
	diffRibbon = OnlineWidgets.ribbon(
		diffRow,
		"DifficultyRibbon",
		CreateServerScreen.DIFFICULTIES,
		ribbonPos,
		ribbonSize,
		ctx,
		function(id: string)
			difficulty = id :: MenuFlow.Difficulty
			diffRibbon.select(id)
		end
	)
	local modeRibbon: OnlineWidgets.Ribbon
	modeRibbon = OnlineWidgets.ribbon(
		modeRow,
		"GameModeRibbon",
		CreateServerScreen.MODES,
		ribbonPos,
		ribbonSize,
		ctx,
		function(id: string)
			raceType = if id == OnlineLayoutMath.BATTLE_RIBBON_ID
				then OnlineLayoutMath.BATTLE_MODES[battleIndex].id :: MenuFlow.RaceType
				else id :: MenuFlow.RaceType
			modeRibbon.select(OnlineLayoutMath.modeRibbonId(raceType))
			refreshSpinners()
		end
	)
	-- "Battle mode" spinner (create_server_screen.cpp:L234-L245), shown only while the Battle button is selected.
	battleSpinner = SkinWidgets.makeSpinner(
		lastRow,
		"BattleModeSpinner",
		spinnerPos,
		spinnerSize,
		false,
		ctx.trackConn,
		function(step: number)
			battleIndex = OnlineLayoutMath.stepBattleIndex(battleIndex, step)
			raceType = OnlineLayoutMath.BATTLE_MODES[battleIndex].id :: MenuFlow.RaceType
			refreshSpinners()
		end
	)
	rankedCheck = SkinWidgets.makeCheckbox(
		lastRow,
		"RankedCheckbox",
		UDim2.new(FIELD_X, 0, 0.5, -19),
		38,
		ctx.trackConn,
		function()
			if canBeRanked() then
				ranked = not ranked
				refreshSpinners()
			end
		end
	)
	ctx.enforceMinTarget(rankedCheck.button)
	ctx.trackConn(passwordBox:GetPropertyChangedSignal("Text"):Connect(refreshSpinners))

	local info = OnlineWidgets.label(
		panel,
		"InfoLabel",
		"",
		UDim2.fromScale(0.04, 0.8),
		UDim2.new(0.92, 0, 0, 24),
		{ align = Enum.TextXAlignment.Center, color = OnlineWidgets.ERROR, maxSize = 18 }
	)
	local function setInfo(text: string, isError: boolean)
		info.Text = text
		info.TextColor3 = if isError then OnlineWidgets.ERROR else OnlineWidgets.DIM
	end

	-- create_server.stkgui:L54-L59: icon buttons with the caption below
	local cancel = SkinWidgets.makeIconCell(panel, "CancelButton", "Back", "Cancel", 0.24, 20)
	ctx.trackConn(cancel.button.Activated:Connect(onCancel))
	local create = SkinWidgets.makeIconCell(panel, "CreateButton", "GreenCheck", "Create", 0.24, 20)
	ctx.trackConn(create.button.Activated:Connect(function()
		if creating then
			return
		end
		local nameOk, nameMsg = OnlineLayoutMath.validateServerName(nameBox.Text)
		if not nameOk then
			setInfo(nameMsg or "Invalid name.", true)
			return
		end
		local pwOk, pwMsg = OnlineLayoutMath.validatePassword(passwordBox.Text)
		if not pwOk then
			setInfo(pwMsg or "Invalid password.", true)
			return
		end
		creating = true
		create.setEnabled(false)
		setInfo("Creating the server...", false)
		OnlineNet.fire("CREATE_SERVER", {
			serverName = nameBox.Text,
			password = passwordBox.Text,
			maxPlayers = maxPlayers,
			difficulty = difficulty,
			raceType = raceType,
			aiCount = if raceType == "TIME_TRIAL" then 0 else aiCount,
			ranked = canBeRanked() and ranked,
		})
	end))

	local function relayout()
		local phone = ctx.deviceClass() == "phone"
		local buttonsPx = if phone then 66 else 124
		form.Size = UDim2.new(0.96, 0, 1, -buttonsPx - 40)
		info.Position = UDim2.new(0.04, 0, 1, -buttonsPx - 30)
		for _, row in plainRows do
			row.Size = UDim2.new(1, -8, 0, if phone then 44 else 40)
		end
		for _, row in ribbonRows do
			row.Size = if phone then UDim2.new(1, -8, 0, 96) else UDim2.new(1, -8, 0.22, 0)
		end
		for x, cell in { [0.38] = cancel, [0.62] = create } do
			cell.button.Position = UDim2.new(x, -60, 1, -buttonsPx - 8)
			cell.button.Size = UDim2.fromOffset(120, buttonsPx)
		end
	end
	ctx.trackConn(panel:GetPropertyChangedSignal("AbsoluteSize"):Connect(relayout))
	relayout()

	diffRibbon.select(difficulty)
	modeRibbon.select(OnlineLayoutMath.modeRibbonId(raceType))
	refreshSpinners()

	local unbindBack: (() -> ())? = nil
	return {
		show = function()
			relayout() -- the device class may have changed without the panel changing size
			creating = false
			create.setEnabled(true)
			setInfo("", false)
			if unbindBack == nil then
				unbindBack = OnlineGamepad.bindBack("OpenKartCreateServerBack", onCancel)
			end
			OnlineGamepad.focus(create.button)
		end,
		hide = function()
			if unbindBack ~= nil then
				unbindBack()
				unbindBack = nil
			end
		end,
		onMessage = function(msg: any)
			if msg.type == "CREATE_RESULT" then
				creating = false
				create.setEnabled(true)
				if msg.ok == true then
					setInfo(
						if msg.mode == "TELEPORT" then "Teleporting to your new server..." else "Server created!",
						false
					)
				else
					setInfo(tostring(msg.reason or "Could not create the server."), true)
				end
			elseif msg.type == "TELEPORT_ERROR" then
				creating = false
				create.setEnabled(true)
				setInfo(tostring(msg.message or "Teleport failed."), true)
			end
		end,
	}
end

return CreateServerScreen
