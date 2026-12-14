--!strict
-- tests/HelpAndTutorial.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The Help screen's tabs and the Hacienda tutorial's session config and step transitions.

local CatalogData = require("../src/shared/menu/CatalogData")
local HelpContent = require("../src/shared/menu/HelpContent")
local ItemTuning = require("../src/shared/ItemTuning")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local PauseMenuState = require("../src/shared/menu/PauseMenuState")
local PowerupManager = require("../src/shared/items/PowerupManager")
local TrackRegistry = require("../src/shared/track/TrackRegistry")
local TutorialState = require("../src/shared/race/TutorialState")

export type TestCase = { name: string, fn: () -> () }

local function check(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local LAP_M, CURVE_M = 400, 50

-- One frame of a kart `lapDistanceM` along the lap, with nothing happening unless `extra` says so.
local function frame(state: TutorialState.State, lapDistanceM: number, extra: { [string]: any }?): TutorialState.Result
	local obs: any = {
		lapDistanceM = lapDistanceM % LAP_M,
		skidAccumulating = false,
		skidTier = 0,
		skidBoosting = false,
		heldCount = 0,
		nitroEnergy = 0,
		nitroActive = false,
		hasAttachment = false,
	}
	for k, v in extra or {} do
		obs[k] = v
	end
	return TutorialState.observe(state, obs)
end

-- Drives from `from` to `to` in frame-sized steps.
local function drive(state: TutorialState.State, from: number, to: number, extra: { [string]: any }?)
	for d = from, to, 5 do
		frame(state, d, extra)
	end
end

local function stepId(state: TutorialState.State): string
	local step = TutorialState.current(state)
	return if step ~= nil then step.id else "DONE"
end

local function atStep(id: TutorialState.StepId): TutorialState.State
	local state = TutorialState.create(LAP_M, CURVE_M)
	for index, step in TutorialState.STEPS do
		if step.id == id then
			state.index = index
		end
	end
	return state
end

local tests: { TestCase } = {
	{
		name = "help: the six STK tabs without Story Mode, each with its rows",
		fn = function()
			local labels = {}
			for _, tab in HelpContent.TABS do
				table.insert(labels, tab.label)
			end
			check(
				table.concat(labels, "|") == "General|Game Modes|Powerups|Bananas|Kart classes|Multiplayer",
				"tabs: " .. table.concat(labels, "|")
			)
			local counts = { 6, 8, 9, 3, 5, 4 }
			for index, tab in HelpContent.TABS do
				check(#tab.rows == counts[index], `{tab.label} has {#tab.rows} rows`)
				for _, row in tab.rows do
					check(row.iconKey ~= nil or row.powerupId ~= nil, "a row has an icon: " .. row.title)
					check(string.find(string.lower(row.title .. row.text), "story") == nil, "no story mode")
					check(string.find(row.text, "http") == nil and string.find(row.text, "%.net") == nil, "no URLs")
				end
			end
			check(HelpContent.TABS[1].footer ~= nil, "key bindings footer")
		end,
	},
	{
		name = "tutorial: Start the tutorial asks for Hacienda with Pidgin and no opponents",
		fn = function()
			local menu = MenuFlow.create({ kartId = "tux", trackId = "sandtrack", aiCount = 5 })
			MenuFlow.openHelp(menu)
			check(menu.screen == "HELP", "help screen")
			local request = MenuFlow.startTutorial(menu)
			local cfg = MenuFlow.sanitizeSessionConfig(request :: any)
			check(cfg.tutorial == true, "tutorial flag survives the server's sanitizer")
			check(cfg.trackId == "hacienda" and cfg.kartId == "pidgin", "hacienda and pidgin")
			check(cfg.aiCount == 0 and cfg.raceType == "NORMAL_RACE" and cfg.difficulty == "novice", "alone, easy")
			check(menu.config.trackId == "sandtrack" and menu.config.tutorial == nil, "the menu keeps its choices")
			local found = false
			for _, kart in CatalogData.karts do
				found = found or (kart.id == "pidgin" and kart.playable)
			end
			check(found and TrackRegistry.has("hacienda"), "both exist")
			-- a spoofed tutorial request cannot pick its own field
			local spoof = MenuFlow.sanitizeSessionConfig({ tutorial = true, aiCount = 9, trackId = "sandtrack" })
			check(spoof.trackId == "hacienda" and spoof.aiCount == 0, "fixed settings")
			menu.screen = "HELP"
			menu.previousScreen = "MENU"
			MenuFlow.back(menu)
			check(menu.screen == "MENU", "help goes back to the menu")
		end,
	},
	{
		name = "tutorial: items are bowling balls three at a time (powerup.xml:L259-L265)",
		fn = function()
			local mgr = PowerupManager.new("TUTORIAL", 1, ItemTuning.IMPLEMENTED_POWERUPS, "novice")
			for seed = 1, 50 do
				local id, count = mgr:getRandomPowerup(1, seed, 1.0)
				check(id == ItemTuning.POWERUP_BOWLING and count == 3, "3 bowling balls")
			end
		end,
	},
	{
		name = "tutorial: the five objectives advance in order, only on the action asked for",
		fn = function()
			local state = TutorialState.create(LAP_M, CURVE_M)
			check(stepId(state) == "DRIVE", "starts with driving")
			drive(state, LAP_M - 10, LAP_M + 35) -- starts behind the line: the wrap counts forwards
			check(stepId(state) == "DRIVE", "not through the curve yet")
			drive(state, LAP_M + 40, LAP_M + 45)
			check(stepId(state) == "DRIFT", "curve driven")

			-- a skid let go before sparks, or one that breaks, earns nothing
			frame(state, 45, { skidAccumulating = true, skidTier = 0 })
			frame(state, 45, { skidBoosting = true })
			frame(state, 45, { skidAccumulating = true, skidTier = 1 })
			frame(state, 45)
			frame(state, 45, { skidBoosting = true })
			check(stepId(state) == "DRIFT", "no sparks, no boost")
			frame(state, 45, { skidAccumulating = true, skidTier = 1 })
			frame(state, 45, { skidBoosting = true })
			check(stepId(state) == "ITEM", "sparks then release")

			frame(state, 45)
			check(stepId(state) == "ITEM", "no box yet")
			frame(state, 45, { heldCount = 3 })
			check(stepId(state) == "ITEM", "holding is not using")
			frame(state, 45, { heldCount = 2 })
			check(stepId(state) == "NITRO", "fired")

			local first = frame(state, 45)
			check(first.wantsBanana, "asks for a peel")
			check(not frame(state, 45).wantsBanana, "only once")
			frame(state, 45, { nitroEnergy = 2 })
			frame(state, 45, { nitroEnergy = 1, nitroActive = true })
			check(stepId(state) == "NITRO", "the peel is still ahead")
			drive(state, 45, 85)
			check(stepId(state) == "LAP", "steered past it")

			local start = 85
			drive(state, start, start + LAP_M - 10)
			check(stepId(state) == "LAP", "not a full lap")
			frame(state, start + LAP_M - 5)
			frame(state, start + LAP_M + 5)
			check(state.done and stepId(state) == "DONE", "one lap finishes the tutorial")
		end,
	},
	{
		name = "tutorial: hitting the peel drops another once the kart is free; a rescue jump is not driving",
		fn = function()
			local state = atStep("NITRO")
			check(frame(state, 0).wantsBanana, "first peel")
			drive(state, 0, 25)
			check(not frame(state, 30, { hasAttachment = true }).wantsBanana, "hit: nothing while attached")
			drive(state, 30, 80, { hasAttachment = true })
			check(not state.bananaCleared, "the hit peel does not count")
			check(frame(state, 80).wantsBanana, "a new one when free")

			local driven = atStep("DRIVE")
			frame(driven, 0)
			frame(driven, 150)
			check(driven.travelledM == 0 and stepId(driven) == "DRIVE", "teleport ignored")
		end,
	},
	{
		name = "tutorial: the first curve and the peel come from Hacienda's driveline",
		fn = function()
			local track = TrackRegistry.get("hacienda")
			local curve = TutorialState.firstCurveDistance(track.drivelineQuadCenters :: any, track.startPos)
			check(curve > 20 and curve < 400, `first curve at {curve} m`)
			local ahead = TutorialState.pointAhead(track.drivelineQuadCenters :: any, track.startPos, 30)
			assert(ahead ~= nil, "a point ahead")
			local dx, dz = ahead.x - track.startPos.x, ahead.z - track.startPos.z
			local far = math.sqrt(dx * dx + dz * dz)
			check(far > 15 and far < 45, `peel {far} m from the start`)
			check(TutorialState.pointAhead({}, track.startPos, 30) == nil, "no driveline")
		end,
	},
	{
		name = "tutorial: the pause menu offers Skip / Exit Tutorial",
		fn = function()
			local function exitLabel(tutorial: boolean): string
				for _, spec in PauseMenuState.getButtons(false, tutorial) do
					if spec.id == "exit" then
						return spec.label
					end
				end
				return ""
			end
			check(exitLabel(true) == "Skip / Exit Tutorial", exitLabel(true))
			check(exitLabel(false) == "Exit Race", "other races unchanged")
		end,
	},
}

return tests
