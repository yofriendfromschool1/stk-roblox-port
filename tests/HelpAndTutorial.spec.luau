--!strict
-- tests/HelpAndTutorial.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The Help screen's tabs and the tutorial: its session, its track layout and its trigger-driven messages.

local CatalogData = require("../src/shared/menu/CatalogData")
local HelpContent = require("../src/shared/menu/HelpContent")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local PauseMenuState = require("../src/shared/menu/PauseMenuState")
local PowerupManager = require("../src/shared/items/PowerupManager")
local TrackIndex = require("../src/shared/track/TrackIndex")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")
local TrackRegistry = require("../src/shared/track/TrackRegistry")
local TutorialState = require("../src/shared/race/TutorialState")

export type TestCase = { name: string, fn: () -> () }

local function check(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

-- Drives the main loop of the tutorial's own driveline from the start, a metre at a time, and lists each change of
-- the banner as it happens ("" when it is discarded), ending with "exit".
local function driveTutorial(): ({ string }, number)
	local track = TrackRegistry.get("tutorial")
	local state = TutorialState.create(track.actionTriggers)
	local seen = { state.current :: string }
	local path: { any } = { track.startPos }
	for _, point in track.drivelineQuadCenters do
		if #path > 1 or (point.z :: number) > track.startPos.z then
			table.insert(path, point)
		end
	end
	-- the loop closes behind the start line
	table.insert(path, track.drivelineQuadCenters[1])
	local prev = track.startPos :: any
	local tick, travelled = 0, 0
	for index = 2, #path do
		local a, b = path[index - 1], path[index]
		local dx, dy, dz = b.x - a.x, (b.y or 0) - (a.y or 0), b.z - a.z
		local length = math.sqrt(dx * dx + dy * dy + dz * dz)
		local steps = math.max(1, math.ceil(length))
		for step = 1, steps do
			local t = step / steps
			local pos = { x = a.x + dx * t, y = (a.y or 0) + dy * t, z = a.z + dz * t }
			tick += 6
			travelled += length / steps
			local result = TutorialState.observe(state, prev, pos, tick)
			prev = pos
			if result.changed then
				table.insert(seen, state.current or "")
			end
			if result.exit then
				table.insert(seen, "exit")
				return seen, travelled
			end
		end
	end
	return seen, travelled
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
		name = "tutorial: Start the tutorial asks for the tutorial track with Pidgin and no opponents",
		fn = function()
			local menu = MenuFlow.create({ kartId = "tux", trackId = "sandtrack", aiCount = 5 })
			MenuFlow.openHelp(menu)
			check(menu.screen == "HELP", "help screen")
			local request = MenuFlow.startTutorial(menu)
			local cfg = MenuFlow.sanitizeSessionConfig(request :: any)
			check(cfg.tutorial == true, "tutorial flag survives the server's sanitizer")
			check(cfg.trackId == "tutorial" and cfg.kartId == "pidgin", "tutorial track and pidgin")
			check(cfg.aiCount == 0 and cfg.raceType == "NORMAL_RACE" and cfg.difficulty == "novice", "alone, easy")
			check(menu.config.trackId == "sandtrack" and menu.config.tutorial == nil, "the menu keeps its choices")
			local found = false
			for _, kart in CatalogData.karts do
				found = found or (kart.id == "pidgin" and kart.playable)
			end
			check(found and TrackRegistry.has("tutorial"), "both exist")
			check(table.find(TrackRegistry.trackIds(), "tutorial") == nil, "hidden from the track list")
			check(TrackIndex.hidden.tutorial ~= nil, "registered as hidden")
			for _, entry in CatalogData.tracks do
				check(entry.id ~= "tutorial", "not in any menu")
			end
			-- a spoofed tutorial request cannot pick its own field
			local spoof = MenuFlow.sanitizeSessionConfig({ tutorial = true, aiCount = 9, trackId = "sandtrack" })
			check(spoof.trackId == "tutorial" and spoof.aiCount == 0, "fixed settings")
			local normal = MenuFlow.sanitizeSessionConfig({ trackId = "tutorial" })
			check(normal.trackId ~= "tutorial", "a normal race cannot pick the internal track")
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
		name = "tutorial track: banana row near the start, two rows of gift boxes, crates and a finish gate",
		fn = function()
			local track = TrackRegistry.get("tutorial")
			local bananas, boxes = {}, {}
			for _, item in track.items :: any do
				-- item positions are stored with +Z flipped (Roblox axes)
				if item.itemType == "banana" then
					table.insert(bananas, { x = item.pos[1], z = -item.pos[3] })
				elseif item.itemType == "item" then
					table.insert(boxes, { x = item.pos[1], z = -item.pos[3] })
				end
			end
			check(#bananas == 3, `{#bananas} bananas`)
			for _, peel in bananas do
				check(peel.z > 60 and peel.z < 90, `peel at z {peel.z} is on the first straight`)
			end
			check(#boxes == 8, `{#boxes} gift boxes`)
			check(#TrackObjectWorld.create(track.trackObjects).dynamic == 5, "five crates to shoot")
			check(#(track.rescuePoints :: any) == 15, "scene.xml start positions")
			local exitZ, endZ = nil :: number?, nil :: number?
			for _, trigger in track.actionTriggers do
				if trigger.action == "tutorial_exit" then
					exitZ = trigger.pos[3]
				elseif trigger.action == "tutorial_endmessage" then
					endZ = trigger.pos[3]
				end
			end
			-- the gate (chess.png, z = -59) stands 59 m short of the lap line, the exit just past it
			check(exitZ ~= nil and endZ ~= nil and endZ < exitZ and exitZ < -40, "finish before the lap line")
		end,
	},
	{
		name = "tutorial: driving the loop shows STK's script in order and leaves before the lap ends",
		fn = function()
			local seen, travelled = driveTutorial()
			local order = {
				"onStart",
				"tutorial_bananas",
				"tutorial_giftboxes",
				"tutorial_backgiftboxes",
				"tutorial_nitro_collect",
				"tutorial_nitro_use",
				"tutorial_rescue",
				"tutorial_skidding",
				"tutorial_skidding2",
				"tutorial_endmessage",
				"exit",
			}
			local at = 0
			for _, id in order do
				local found = table.find(seen, id, at + 1)
				check(found ~= nil, `{id} after step {at}: {table.concat(seen, " > ")}`)
				at = found :: number
			end
			check(table.find(seen, "") ~= nil, "messages are discarded between lessons")
			check(travelled > 500 and travelled < 1100, `lap of {travelled} m`)
		end,
	},
	{
		name = "tutorial: the script's words, with the bound keys and the touch wording",
		fn = function()
			local keys = {
				accelerate = "W",
				steerLeft = "A",
				steerRight = "D",
				drift = "Space",
				fire = "F",
				nitro = "LeftShift",
				lookBack = "B",
				rescue = "R",
			}
			check(
				TutorialState.text("onStart", "keys", keys) == "Accelerate with <W>, and steer with <A> and <D>.",
				TutorialState.text("onStart", "keys", keys)
			)
			check(
				TutorialState.text("tutorial_skidding2", "wheel", keys)
					== "Note that if you manage to skid for several seconds, you will receive a bonus speedup as a reward!",
				"skid reward line"
			)
			check(TutorialState.text("tutorial_bananas", "keys", keys) == "Avoid bananas!", "bananas")
			check(string.find(TutorialState.text("onStart", "tilt", keys), "tilting") ~= nil, "tilt wording")
			check(string.find(TutorialState.START_BOOST, "startup boost") ~= nil, "startup boost line")
			for id in TutorialState.MESSAGES do
				for _, controls in { "keys", "wheel", "tilt", "gyro" } do
					local text = TutorialState.text(id, controls :: TutorialState.Controls, keys)
					check(#text > 0 and not string.find(text, "[{}]"), `{id} {controls}: {text}`)
				end
			end
		end,
	},
	{
		name = "tutorial: a blast pushes the crates, and rescue picks the nearest start position",
		fn = function()
			local track = TrackRegistry.get("tutorial")
			local world = TrackObjectWorld.create(track.trackObjects)
			local objects = TrackObjectWorld.flyableObjects(world)
			check(#objects == 5, "every crate can be shot")
			local body = world.dynamic[1]
			objects[1].onExplosion(body.pos, true)
			-- physical_object.cpp: a direct hit is 500 Ns along +Z; 10 kg -> 50 m/s
			check(math.abs(body.linVel.z - 50) < 1e-6 and not body.asleep, `crate speed {body.linVel.z}`)

			local profile = KartTuning.buildProfileForKart("pidgin", "novice")
			local state = KartSolver.createState(profile, { x = 120, y = 0, z = 101 }, 0)
			KartSolver.useNearestRescuePoint(state, track.rescuePoints)
			check(math.abs(state.lastRescuePos.x - 125.2) < 1e-6, "the start by the second gift row")
			local before = state.lastRescuePos.x
			KartSolver.useNearestRescuePoint(state, nil)
			check(state.lastRescuePos.x == before, "tracks without fixed points are untouched")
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
