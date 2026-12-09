--!strict
-- src/client/menu/online/CreateServerScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/create_server.stkgui:L60-L125 and
-- src/states_screens/online/create_server_screen.cpp:L111-L116, L201-L211, L299, L313-L318 (STK 1.5):
-- name, max players spinner, optional password, difficulty and game mode ribbons, AI karts spinner,
-- Cancel (back arrow) / Create (green check), plus a "Battle mode" spinner for the Battle button's variants.
-- The typed name is filtered by the server (TextService) before anyone else sees it.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local OnlineGamepad = require("./OnlineGamepad")
local OnlineNet = require("./OnlineNet")
local OnlineWidgets = require("./OnlineWidgets")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MenuFlow = require(Shared.menu.MenuFlow)
local MenuIcons = require(Shared.menu.MenuIcons)
local OnlineLayoutMath = require(Shared.ui.OnlineLayoutMath)

local CreateServerScreen = {}

export type Handle = {
	show: () -> (),
	hide: () -> (),
	onMessage: (any) -> (),
}

CreateServerScreen.DIFFICULTIES = {
	{ id = "novice", label = "Novice", icon = MenuIcons.DifficultyEasy },
	{ id = "intermediate", label = "Intermediate", icon = MenuIcons.DifficultyMedium },
	{ id = "expert", label = "Expert", icon = MenuIcons.DifficultyHard },
	{ id = "best", label = "SuperTux", icon = MenuIcons.DifficultyBest },
} :: { OnlineWidgets.RibbonEntry }

-- create_server.stkgui:L51-L60: Normal Race, Time Trial, Battle (mode_weapons.png) and Soccer (mode_soccer.png). The
-- Battle button's variants (Free-For-All, Capture The Flag, 3 Strikes) are chosen with the "Battle mode" spinner.
-- Follow the Leader runs online with an AI leader; Easter Egg Hunt and Grand Prix are offline-only (docs/divergences.md).
CreateServerScreen.MODES = {
	{ id = "NORMAL_RACE", label = "Normal Race", icon = MenuIcons.ModeNormal },
	{ id = "TIME_TRIAL", label = "Time Trial", icon = MenuIcons.ModeTimeTrial },
	{ id = "FOLLOW_THE_LEADER", label = "Follow the Leader", icon = MenuIcons.ModeFTL },
	{ id = OnlineLayoutMath.BATTLE_RIBBON_ID, label = "Battle", icon = MenuIcons.ModeWeapons },
	{ id = "SOCCER", label = "Soccer", icon = MenuIcons.ModeSoccer },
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

	local panel =
		OnlineWidgets.panel(frame, "FormPanel", UDim2.fromScale(0.02, OnlineWidgets.TOP), OnlineWidgets.bodySize(0.96))

	-- left column: name, password, max players, AI karts
	local function caption(text: string, x: number, y: number, w: number)
		OnlineWidgets.label(
			panel,
			"Caption_" .. text,
			text,
			UDim2.fromScale(x, y),
			UDim2.fromScale(w, 0.065),
			{ maxSize = 16 }
		)
	end

	caption("Name of the server", 0.03, 0.02, 0.46)
	local nameBox = OnlineWidgets.textBox(
		panel,
		"ServerNameBox",
		"Server name",
		UDim2.fromScale(0.03, 0.085),
		UDim2.new(0.46, 0, 0, 34)
	)
	nameBox.Text = OnlineLayoutMath.defaultServerName(Players.LocalPlayer.DisplayName)
	nameBox.TextTruncate = Enum.TextTruncate.AtEnd

	caption("Password for private server (optional)", 0.03, 0.255, 0.46)
	local passwordBox = OnlineWidgets.textBox(
		panel,
		"PasswordBox",
		"No password",
		UDim2.fromScale(0.03, 0.32),
		UDim2.new(0.46, 0, 0, 34)
	)

	caption("Max. number of players", 0.03, 0.49, 0.46)
	local maxSpinner: SkinWidgets.Spinner
	local aiSpinner: SkinWidgets.Spinner
	local aiCaption: TextLabel
	local battleSpinner: SkinWidgets.Spinner
	local battleCaption: TextLabel
	local battleIndex = 1
	local rankedCheck: SkinWidgets.Checkbox
	local rankedCaption: TextLabel

	local function canBeRanked(): boolean
		return #passwordBox.Text == 0 and (raceType == "NORMAL_RACE" or raceType == "TIME_TRIAL")
	end

	local function refreshSpinners()
		local _, aiMax = OnlineLayoutMath.aiRange(maxPlayers)
		-- FTL needs the leader plus at least one more AI (race_setup_screen.cpp:L225-L227)
		aiCount = math.clamp(
			aiCount,
			if raceType == "FOLLOW_THE_LEADER" then 2 else 0,
			if raceType == "FOLLOW_THE_LEADER" then math.max(2, aiMax) else aiMax
		)
		maxSpinner.setText(tostring(maxPlayers))
		aiSpinner.setText(tostring(aiCount))
		local isRace = raceType ~= "TIME_TRIAL"
		aiSpinner.root.Visible = isRace
		aiCaption.Visible = isRace
		local isBattle = OnlineLayoutMath.isBattleType(raceType)
		battleSpinner.root.Visible = isBattle
		battleCaption.Visible = isBattle
		battleSpinner.setText(OnlineLayoutMath.BATTLE_MODES[battleIndex].label)

		local eligible = canBeRanked()
		rankedCheck.button.Visible = true
		rankedCaption.Visible = true
		rankedCheck.setChecked(eligible and ranked)
		rankedCheck.button.Active = eligible
		rankedCheck.button.Selectable = eligible
		if #passwordBox.Text > 0 then
			rankedCaption.Text = "Unranked (private server)"
			rankedCaption.TextColor3 = OnlineWidgets.DIM
		elseif raceType ~= "NORMAL_RACE" and raceType ~= "TIME_TRIAL" then
			rankedCaption.Text = "Unranked (mode not ranked)"
			rankedCaption.TextColor3 = OnlineWidgets.DIM
		else
			rankedCaption.Text = if ranked then "Ranked Match (affects rating)" else "Unranked Match"
			rankedCaption.TextColor3 = OnlineWidgets.WHITE
		end
	end

	maxSpinner = SkinWidgets.makeSpinner(
		panel,
		"MaxPlayersSpinner",
		UDim2.fromScale(0.03, 0.555),
		UDim2.new(0.46, 0, 0, 42),
		false,
		ctx.trackConn,
		function(step: number)
			maxPlayers = OnlineLayoutMath.clampMaxPlayers(maxPlayers + step, robloxMax)
			refreshSpinners()
		end
	)
	ctx.enforceMinTarget(maxSpinner.root)

	aiCaption = OnlineWidgets.label(
		panel,
		"Caption_AI",
		"Number of AI karts",
		UDim2.fromScale(0.03, 0.725),
		UDim2.fromScale(0.46, 0.065),
		{ maxSize = 16 }
	)
	aiSpinner = SkinWidgets.makeSpinner(
		panel,
		"AiKartsSpinner",
		UDim2.fromScale(0.03, 0.79),
		UDim2.new(0.46, 0, 0, 42),
		false,
		ctx.trackConn,
		function(step: number)
			local _, aiMax = OnlineLayoutMath.aiRange(maxPlayers)
			aiCount = math.clamp(aiCount + step, 0, aiMax)
			refreshSpinners()
		end
	)
	ctx.enforceMinTarget(aiSpinner.root)

	-- right column: difficulty + game mode ribbons, info label
	OnlineWidgets.label(
		panel,
		"Caption_Difficulty",
		"Difficulty",
		UDim2.fromScale(0.52, 0.02),
		UDim2.fromScale(0.45, 0.06),
		{ maxSize = 16 }
	)
	local diffRibbon: OnlineWidgets.Ribbon
	diffRibbon = OnlineWidgets.ribbon(
		panel,
		"DifficultyRibbon",
		CreateServerScreen.DIFFICULTIES,
		UDim2.fromScale(0.52, 0.08),
		UDim2.fromScale(0.45, 0.21),
		ctx,
		function(id: string)
			difficulty = id :: MenuFlow.Difficulty
			diffRibbon.select(id)
		end
	)
	OnlineWidgets.label(
		panel,
		"Caption_Mode",
		"Game mode",
		UDim2.fromScale(0.52, 0.30),
		UDim2.fromScale(0.45, 0.055),
		{ maxSize = 16 }
	)
	local modeRibbon: OnlineWidgets.Ribbon
	modeRibbon = OnlineWidgets.ribbon(
		panel,
		"GameModeRibbon",
		CreateServerScreen.MODES,
		UDim2.fromScale(0.52, 0.355),
		UDim2.fromScale(0.45, 0.22),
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
	battleCaption = OnlineWidgets.label(
		panel,
		"Caption_BattleMode",
		"Battle mode",
		UDim2.fromScale(0.52, 0.585),
		UDim2.fromScale(0.45, 0.05),
		{ maxSize = 16 }
	)
	battleSpinner = SkinWidgets.makeSpinner(
		panel,
		"BattleModeSpinner",
		UDim2.fromScale(0.52, 0.64),
		UDim2.new(0.45, 0, 0, 38),
		false,
		ctx.trackConn,
		function(step: number)
			battleIndex = OnlineLayoutMath.stepBattleIndex(battleIndex, step)
			raceType = OnlineLayoutMath.BATTLE_MODES[battleIndex].id :: MenuFlow.RaceType
			refreshSpinners()
		end
	)
	ctx.enforceMinTarget(battleSpinner.root)
	rankedCheck = SkinWidgets.makeCheckbox(
		panel,
		"RankedCheckbox",
		UDim2.fromScale(0.52, 0.80),
		28,
		ctx.trackConn,
		function()
			if not canBeRanked() then
				return
			end
			ranked = not ranked
			refreshSpinners()
		end
	)
	ctx.enforceMinTarget(rankedCheck.button)
	rankedCaption = OnlineWidgets.label(
		panel,
		"Caption_Ranked",
		"Ranked Match (affects rating)",
		UDim2.new(0.52, 36, 0.795, 0),
		UDim2.new(0.45, -36, 0, 32),
		{ maxSize = 15 }
	)
	ctx.trackConn(passwordBox:GetPropertyChangedSignal("Text"):Connect(refreshSpinners))
	local info = OnlineWidgets.label(
		panel,
		"InfoLabel",
		"",
		UDim2.new(0.52, 0, 1, -18),
		UDim2.new(0.45, 0, 0, 16),
		{ color = OnlineWidgets.ERROR, maxSize = 15, wrap = true }
	)

	local function setInfo(text: string, isError: boolean)
		info.Text = text
		info.TextColor3 = if isError then OnlineWidgets.ERROR else OnlineWidgets.DIM
	end

	-- bottom: Cancel (green back arrow) and Create (green check) circular buttons
	local cancelBtn = OnlineWidgets.circleButton(
		frame,
		"CancelButton",
		MenuIcons.Back,
		"Cancel",
		UDim2.new(0.22, 0, 1, -56),
		80,
		ctx,
		onCancel
	)
	local createBtn: OnlineWidgets.CircleButton
	createBtn = OnlineWidgets.circleButton(
		frame,
		"CreateButton",
		MenuIcons.GreenCheck,
		"Create",
		UDim2.new(0.58, 0, 1, -56),
		80,
		ctx,
		function()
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
			createBtn.setEnabled(false)
			setInfo("Creating the server...", false)
			OnlineNet.fire("CREATE_SERVER", {
				serverName = nameBox.Text,
				password = passwordBox.Text,
				maxPlayers = maxPlayers,
				difficulty = difficulty,
				raceType = raceType,
				aiCount = aiCount,
				ranked = canBeRanked() and ranked,
			})
		end
	)
	local _ = cancelBtn

	diffRibbon.select(difficulty)
	modeRibbon.select(OnlineLayoutMath.modeRibbonId(raceType))
	refreshSpinners()

	local unbindBack: (() -> ())? = nil
	return {
		show = function()
			creating = false
			createBtn.setEnabled(true)
			setInfo("", false)
			if unbindBack == nil then
				unbindBack = OnlineGamepad.bindBack("OpenKartCreateServerBack", onCancel)
			end
			OnlineGamepad.focus(createBtn.button)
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
				createBtn.setEnabled(true)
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
				createBtn.setEnabled(true)
				setInfo(tostring(msg.message or "Teleport failed."), true)
			end
		end,
	}
end

return CreateServerScreen
