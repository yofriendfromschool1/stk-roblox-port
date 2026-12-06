--!strict
-- src/client/menu/online/CreateServerScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/create_server.stkgui:L60-L125 and
-- src/states_screens/online/create_server_screen.cpp:L111-L116, L201-L211, L299, L313-L318 (STK 1.5):
-- name, max players spinner, optional password, difficulty and game mode ribbons, AI karts spinner,
-- Cancel (back arrow) / Create (green check). Only Normal Race and Time Trial exist in OpenKart.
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

CreateServerScreen.MODES = {
	{ id = "NORMAL_RACE", label = "Normal Race", icon = MenuIcons.ModeNormal },
	{ id = "TIME_TRIAL", label = "Time Trial", icon = MenuIcons.ModeTimeTrial },
	-- Follow the Leader runs online with an AI leader; Easter Egg Hunt and Grand Prix are offline-only (docs/divergences.md)
	{ id = "FOLLOW_THE_LEADER", label = "Follow the Leader", icon = MenuIcons.ModeFTL },
	-- Battle and soccer reuse the existing mode icons (docs/divergences.md). Capture the Flag is online-only upstream.
	{ id = "SOCCER", label = "Soccer", icon = MenuIcons.ModeTimeTrial },
	{ id = "FREE_FOR_ALL", label = "Free For All", icon = MenuIcons.ModeNormal },
	{ id = "THREE_STRIKES", label = "3 Strikes Battle", icon = MenuIcons.ModeNormal },
	{ id = "CAPTURE_THE_FLAG", label = "Capture The Flag", icon = MenuIcons.ModeFTL },
} :: { OnlineWidgets.RibbonEntry }

function CreateServerScreen.build(frame: Frame, ctx: OnlineWidgets.Ctx, onCancel: () -> ()): Handle
	ctx.makeBack(frame, onCancel)
	ctx.makeHeader(frame, "Create Server")

	local robloxMax = Players.MaxPlayers
	local maxPlayers = OnlineLayoutMath.defaultMaxPlayers(robloxMax)
	local aiCount = 3
	local difficulty: MenuFlow.Difficulty = "intermediate"
	local raceType: MenuFlow.RaceType = "NORMAL_RACE"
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
		UDim2.fromScale(0.52, 0.03),
		UDim2.fromScale(0.45, 0.075),
		{ maxSize = 16 }
	)
	local diffRibbon: OnlineWidgets.Ribbon
	diffRibbon = OnlineWidgets.ribbon(
		panel,
		"DifficultyRibbon",
		CreateServerScreen.DIFFICULTIES,
		UDim2.fromScale(0.52, 0.11),
		UDim2.fromScale(0.45, 0.33),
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
		UDim2.fromScale(0.52, 0.47),
		UDim2.fromScale(0.45, 0.075),
		{ maxSize = 16 }
	)
	local modeRibbon: OnlineWidgets.Ribbon
	modeRibbon = OnlineWidgets.ribbon(
		panel,
		"GameModeRibbon",
		CreateServerScreen.MODES,
		UDim2.fromScale(0.52, 0.55),
		UDim2.fromScale(0.30, 0.33),
		ctx,
		function(id: string)
			raceType = id :: MenuFlow.RaceType
			modeRibbon.select(id)
			refreshSpinners()
		end
	)
	local info = OnlineWidgets.label(
		panel,
		"InfoLabel",
		"",
		UDim2.fromScale(0.52, 0.90),
		UDim2.fromScale(0.45, 0.08),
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
			})
		end
	)
	local _ = cancelBtn

	diffRibbon.select(difficulty)
	modeRibbon.select(raceType)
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
