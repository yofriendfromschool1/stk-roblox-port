--!strict
-- src/client/menu/online/ServerConfigDialog.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/dialogs/online/server_configuration_dialog.stkgui:L9-L47 (STK 1.5): centered dialog
-- with difficulty and game mode ribbons, an AI karts spinner and Cancel (red cross) / OK (green check).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local CreateServerScreen = require("./CreateServerScreen")
local OnlineNet = require("./OnlineNet")
local OnlineWidgets = require("./OnlineWidgets")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MenuFlow = require(Shared.menu.MenuFlow)
local MenuIcons = require(Shared.menu.MenuIcons)
local OnlineLayoutMath = require(Shared.ui.OnlineLayoutMath)

local ServerConfigDialog = {}

export type Handle = {
	open: (
		settings: {
			difficulty: string,
			raceType: string,
			aiCount: number,
			maxPlayers: number,
			ranked: boolean?,
			hasPassword: boolean?,
		}
	) -> (),
	close: () -> (),
	isOpen: () -> boolean,
}

function ServerConfigDialog.build(scope: Frame, ctx: OnlineWidgets.Ctx): Handle
	local modal = OnlineWidgets.modal(scope, "ConfigModal", UDim2.fromScale(0.70, 0.84))
	local card = modal.card

	OnlineWidgets.label(
		card,
		"Title",
		"Server Configuration",
		UDim2.fromScale(0.05, 0.03),
		UDim2.fromScale(0.9, 0.11),
		{ align = Enum.TextXAlignment.Center, title = true, maxSize = 24 }
	)

	local difficulty: MenuFlow.Difficulty = "intermediate"
	local raceType: MenuFlow.RaceType = "NORMAL_RACE"
	local aiCount = 0
	local maxPlayers = 8
	local ranked = true
	local hasPassword = false

	OnlineWidgets.label(
		card,
		"DifficultyCaption",
		"Difficulty",
		UDim2.fromScale(0.05, 0.14),
		UDim2.fromScale(0.4, 0.06),
		{ maxSize = 16 }
	)
	local diffRibbon: OnlineWidgets.Ribbon
	diffRibbon = OnlineWidgets.ribbon(
		card,
		"DifficultyRibbon",
		CreateServerScreen.DIFFICULTIES,
		UDim2.fromScale(0.05, 0.18),
		UDim2.fromScale(0.90, 0.20),
		ctx,
		function(id: string)
			difficulty = id :: MenuFlow.Difficulty
			diffRibbon.select(id)
		end
	)

	OnlineWidgets.label(
		card,
		"ModeCaption",
		"Game mode",
		UDim2.fromScale(0.05, 0.39),
		UDim2.fromScale(0.4, 0.055),
		{ maxSize = 16 }
	)
	local aiSpinner: SkinWidgets.Spinner
	local aiCaption: TextLabel
	local battleSpinner: SkinWidgets.Spinner
	local battleCaption: TextLabel
	local battleIndex = 1
	local rankedCheck: SkinWidgets.Checkbox
	local rankedCaption: TextLabel

	local function canBeRanked(): boolean
		return (not hasPassword) and (raceType == "NORMAL_RACE" or raceType == "TIME_TRIAL")
	end

	local function refreshAi()
		local _, aiMax = OnlineLayoutMath.aiRange(maxPlayers)
		aiCount = math.clamp(
			aiCount,
			if raceType == "FOLLOW_THE_LEADER" then 2 else 0,
			if raceType == "FOLLOW_THE_LEADER" then math.max(2, aiMax) else aiMax
		)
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
		rankedCaption.Text = if hasPassword
			then "Unranked (private server)"
			elseif raceType ~= "NORMAL_RACE" and raceType ~= "TIME_TRIAL" then "Unranked (mode not ranked)"
			elseif ranked then "Ranked Match (affects rating)"
			else "Unranked Match"
		rankedCaption.TextColor3 = if eligible then OnlineWidgets.WHITE else OnlineWidgets.DIM
	end
	local modeRibbon: OnlineWidgets.Ribbon
	modeRibbon = OnlineWidgets.ribbon(
		card,
		"GameModeRibbon",
		CreateServerScreen.MODES,
		UDim2.fromScale(0.05, 0.445),
		UDim2.fromScale(0.90, 0.20),
		ctx,
		function(id: string)
			raceType = if id == OnlineLayoutMath.BATTLE_RIBBON_ID
				then OnlineLayoutMath.BATTLE_MODES[battleIndex].id :: MenuFlow.RaceType
				else id :: MenuFlow.RaceType
			modeRibbon.select(OnlineLayoutMath.modeRibbonId(raceType))
			refreshAi()
		end
	)
	aiCaption = OnlineWidgets.label(
		card,
		"AiCaption",
		"Number of AI karts",
		UDim2.fromScale(0.05, 0.655),
		UDim2.fromScale(0.40, 0.05),
		{ maxSize = 15 }
	)
	battleCaption = OnlineWidgets.label(
		card,
		"BattleCaption",
		"Battle mode",
		UDim2.fromScale(0.55, 0.655),
		UDim2.fromScale(0.40, 0.05),
		{ maxSize = 15 }
	)
	battleSpinner = SkinWidgets.makeSpinner(
		card,
		"BattleModeSpinner",
		UDim2.fromScale(0.55, 0.705),
		UDim2.new(0.40, 0, 0, 38),
		false,
		ctx.trackConn,
		function(step: number)
			battleIndex = OnlineLayoutMath.stepBattleIndex(battleIndex, step)
			raceType = OnlineLayoutMath.BATTLE_MODES[battleIndex].id :: MenuFlow.RaceType
			refreshAi()
		end
	)
	ctx.enforceMinTarget(battleSpinner.root)
	aiSpinner = SkinWidgets.makeSpinner(
		card,
		"AiKartsSpinner",
		UDim2.fromScale(0.05, 0.705),
		UDim2.new(0.40, 0, 0, 38),
		false,
		ctx.trackConn,
		function(step: number)
			local _, aiMax = OnlineLayoutMath.aiRange(maxPlayers)
			aiCount = math.clamp(aiCount + step, 0, aiMax)
			refreshAi()
		end
	)
	ctx.enforceMinTarget(aiSpinner.root)
	rankedCheck = SkinWidgets.makeCheckbox(
		card,
		"RankedCheckbox",
		UDim2.fromScale(0.05, 0.815),
		28,
		ctx.trackConn,
		function()
			if not canBeRanked() then
				return
			end
			ranked = not ranked
			refreshAi()
		end
	)
	ctx.enforceMinTarget(rankedCheck.button)
	rankedCaption = OnlineWidgets.label(
		card,
		"RankedCaption",
		"Ranked Match (affects rating)",
		UDim2.new(0.05, 36, 0.81, 0),
		UDim2.new(0.90, -36, 0, 32),
		{ maxSize = 15 }
	)

	local function close()
		modal.hide()
	end
	OnlineWidgets.circleButton(
		card,
		"CancelButton",
		MenuIcons.RedX,
		"Cancel",
		UDim2.new(0.08, 0, 1, -62),
		80,
		ctx,
		close
	)
	local okBtn = OnlineWidgets.circleButton(
		card,
		"OkButton",
		MenuIcons.GreenCheck,
		"OK",
		UDim2.new(0.56, 0, 1, -62),
		80,
		ctx,
		function()
			OnlineNet.fire("UPDATE_SETTINGS", {
				difficulty = difficulty,
				raceType = raceType,
				aiCount = aiCount,
				ranked = canBeRanked() and ranked,
			})
			close()
		end
	)

	return {
		open = function(settings)
			difficulty = settings.difficulty :: MenuFlow.Difficulty
			raceType = settings.raceType :: MenuFlow.RaceType
			aiCount = settings.aiCount
			maxPlayers = settings.maxPlayers
			ranked = settings.ranked ~= false
			hasPassword = settings.hasPassword == true
			battleIndex = OnlineLayoutMath.battleIndex(raceType)
			diffRibbon.select(difficulty)
			modeRibbon.select(OnlineLayoutMath.modeRibbonId(raceType))
			refreshAi()
			modal.show(okBtn.button)
		end,
		close = close,
		isOpen = modal.isOpen,
	}
end

return ServerConfigDialog
