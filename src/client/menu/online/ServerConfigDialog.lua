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
	open: (settings: { difficulty: string, raceType: string, aiCount: number, maxPlayers: number }) -> (),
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

	OnlineWidgets.label(
		card,
		"DifficultyCaption",
		"Difficulty",
		UDim2.fromScale(0.05, 0.15),
		UDim2.fromScale(0.4, 0.07),
		{ maxSize = 16 }
	)
	local diffRibbon: OnlineWidgets.Ribbon
	diffRibbon = OnlineWidgets.ribbon(
		card,
		"DifficultyRibbon",
		CreateServerScreen.DIFFICULTIES,
		UDim2.fromScale(0.05, 0.22),
		UDim2.fromScale(0.90, 0.23),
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
		UDim2.fromScale(0.05, 0.47),
		UDim2.fromScale(0.4, 0.07),
		{ maxSize = 16 }
	)
	local aiSpinner: SkinWidgets.Spinner
	local aiCaption: TextLabel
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
	end
	local modeRibbon: OnlineWidgets.Ribbon
	modeRibbon = OnlineWidgets.ribbon(
		card,
		"GameModeRibbon",
		CreateServerScreen.MODES,
		UDim2.fromScale(0.05, 0.54),
		UDim2.fromScale(0.45, 0.23),
		ctx,
		function(id: string)
			raceType = id :: MenuFlow.RaceType
			modeRibbon.select(id)
			refreshAi()
		end
	)
	aiCaption = OnlineWidgets.label(
		card,
		"AiCaption",
		"Number of AI karts",
		UDim2.fromScale(0.55, 0.54),
		UDim2.fromScale(0.40, 0.07),
		{ maxSize = 16 }
	)
	aiSpinner = SkinWidgets.makeSpinner(
		card,
		"AiKartsSpinner",
		UDim2.fromScale(0.55, 0.63),
		UDim2.new(0.40, 0, 0, 42),
		false,
		ctx.trackConn,
		function(step: number)
			local _, aiMax = OnlineLayoutMath.aiRange(maxPlayers)
			aiCount = math.clamp(aiCount + step, 0, aiMax)
			refreshAi()
		end
	)
	ctx.enforceMinTarget(aiSpinner.root)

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
			OnlineNet.fire("UPDATE_SETTINGS", { difficulty = difficulty, raceType = raceType, aiCount = aiCount })
			close()
		end
	)

	return {
		open = function(settings)
			difficulty = settings.difficulty :: MenuFlow.Difficulty
			raceType = settings.raceType :: MenuFlow.RaceType
			aiCount = settings.aiCount
			maxPlayers = settings.maxPlayers
			diffRibbon.select(difficulty)
			modeRibbon.select(raceType)
			refreshAi()
			modal.show(okBtn.button)
		end,
		close = close,
		isOpen = modal.isOpen,
	}
end

return ServerConfigDialog
