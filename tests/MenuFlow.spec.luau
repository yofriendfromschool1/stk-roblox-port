--!strict
-- tests/MenuFlow.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local CatalogData = require("../src/shared/menu/CatalogData")
local MenuFlow = require("../src/shared/menu/MenuFlow")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

return {
	{
		name = "catalog contains all 21 playable tracks and all 18 official karts",
		fn = function()
			assertEqual(#CatalogData.tracks, 21, "track count")
			local expectedTracks = {
				"sandtrack",
				"zengarden",
				"abyss",
				"lighthouse",
				"snowmountain",
				"xr591",
				"scotland",
				"ravenbridge_mansion",
				"snowtuxpeak",
				"olivermath",
				"mines",
				"fortmagma",
				"minigolf",
				"stk_enterprise",
				"volcano_island",
				"black_forest",
				"hacienda",
				"cornfield_crossing",
				"gran_paradiso_island",
				"candela_city",
				"cocoa_temple",
			}
			for i, expectedId in ipairs(expectedTracks) do
				assertEqual(CatalogData.tracks[i].id, expectedId, "track order " .. i)
				assertTrue(CatalogData.tracks[i].playable, "track playable: " .. expectedId)
				assertTrue(CatalogData.tracks[i].screenshotId ~= "", "track screenshotId: " .. expectedId)
			end
			assertEqual(#CatalogData.karts, 18, "kart count")
			local byId: { [string]: boolean } = {}
			for _, k in ipairs(CatalogData.karts) do
				assertTrue(k.playable, "kart playable: " .. k.id)
				byId[k.id] = true
			end
			assertTrue(byId["tux"] == true, "tux present")
			assertTrue(byId["hexley"] == true, "hexley present")
			assertTrue(byId["pidgin"] == true, "pidgin present")
		end,
	},
	{
		name = "full menu -> mode -> track -> kart -> config -> loading -> racing -> menu flow",
		fn = function()
			local st = MenuFlow.create()
			assertEqual(st.screen, "MENU", "initial screen")
			MenuFlow.selectPlayMode(st, "SINGLEPLAYER")
			assertEqual(st.screen, "MODE", "after playMode")
			MenuFlow.selectRaceType(st, "NORMAL_RACE")
			assertEqual(st.screen, "TRACK", "after raceType")
			assertTrue(MenuFlow.selectTrack(st, "sandtrack"), "select sandtrack")
			assertEqual(st.screen, "KART", "after track")
			assertTrue(MenuFlow.selectKart(st, "tux"), "select tux")
			assertEqual(st.screen, "CONFIG", "after kart")
			MenuFlow.setConfig(st, { difficulty = "expert", laps = 7, aiCount = 5 })
			assertEqual(st.config.difficulty, "expert", "difficulty")
			assertEqual(st.config.laps, 7, "laps")
			assertEqual(st.config.aiCount, 5, "aiCount")
			MenuFlow.startRace(st)
			assertEqual(st.screen, "LOADING", "after startRace")
			MenuFlow.onRaceLoaded(st)
			assertEqual(st.screen, "RACING", "after onRaceLoaded")
			MenuFlow.returnToMenu(st)
			assertEqual(st.screen, "MENU", "after returnToMenu")
		end,
	},
	{
		name = "back navigation and options/about return properly",
		fn = function()
			local st = MenuFlow.create()
			MenuFlow.selectPlayMode(st, "ONLINE")
			MenuFlow.selectRaceType(st, "NORMAL_RACE")
			MenuFlow.openOptions(st)
			assertEqual(st.screen, "OPTIONS", "openOptions")
			MenuFlow.back(st)
			assertEqual(st.screen, "TRACK", "back from options returns to TRACK")
			MenuFlow.openAbout(st)
			assertEqual(st.screen, "ABOUT", "openAbout")
			MenuFlow.back(st)
			assertEqual(st.screen, "TRACK", "back from about returns to TRACK")
			MenuFlow.back(st)
			assertEqual(st.screen, "MODE", "back to MODE")
			MenuFlow.back(st)
			assertEqual(st.screen, "MENU", "back to MENU")
		end,
	},
	{
		name = "a trip through the options screen keeps the race setup choices",
		fn = function()
			local st = MenuFlow.create()
			MenuFlow.selectPlayMode(st, "SINGLEPLAYER")
			MenuFlow.setConfig(st, { difficulty = "best" })
			MenuFlow.selectRaceType(st, "TIME_TRIAL")
			MenuFlow.openOptions(st)
			assertEqual(st.screen, "OPTIONS", "options open over race setup")
			MenuFlow.back(st)
			assertEqual(st.screen, "TRACK", "returns to the screen that opened options")
			assertEqual(st.config.difficulty, "best", "difficulty kept")
			assertEqual(st.config.raceType, "TIME_TRIAL", "race type kept")
		end,
	},
	{
		name = "sanitizeSessionConfig rejects invalid track/kart and clamps laps & time trial AI",
		fn = function()
			assertTrue(not MenuFlow.selectTrack(MenuFlow.create(), "openkart_arena"), "reject arena")
			assertTrue(not MenuFlow.selectKart(MenuFlow.create(), "nonexistent"), "reject unknown kart")
			local sanitized = MenuFlow.sanitizeSessionConfig({
				playMode = "BOGUS",
				raceType = "TIME_TRIAL",
				trackId = "openkart_arena",
				kartId = "badkart",
				difficulty = "godmode",
				laps = 99,
				aiCount = 8,
			})
			assertEqual(sanitized.playMode, "SINGLEPLAYER", "fallback playMode")
			assertEqual(sanitized.raceType, "TIME_TRIAL", "raceType")
			assertEqual(sanitized.trackId, "sandtrack", "fallback track")
			assertEqual(sanitized.kartId, "tux", "fallback kart")
			assertEqual(sanitized.difficulty, "intermediate", "fallback difficulty")
			assertEqual(sanitized.laps, 20, "clamped laps")
			assertEqual(sanitized.aiCount, 0, "time trial forces 0 AI")
		end,
	},
	{
		name = "Follow the Leader needs at least 3 karts and Easter Egg Hunt has no AI",
		fn = function()
			local ftl = MenuFlow.sanitizeSessionConfig({ raceType = "FOLLOW_THE_LEADER", aiCount = 0 })
			assertEqual(ftl.raceType, "FOLLOW_THE_LEADER", "FTL accepted")
			assertEqual(ftl.aiCount, 2, "FTL needs the leader plus one more AI (>= 3 karts with the player)")
			local egg = MenuFlow.sanitizeSessionConfig({
				raceType = "EASTER_EGG_HUNT",
				trackId = "black_forest",
				aiCount = 5,
				playMode = "LOCAL_2P",
			})
			assertEqual(egg.aiCount, 0, "egg hunt has no AI (easter_egg_hunt.cpp:L53-L57)")
			assertEqual(egg.playMode, "SINGLEPLAYER", "egg hunt is single seat")
			assertEqual(egg.trackId, "black_forest", "black_forest has eggs")
		end,
	},
	{
		name = "Easter Egg Hunt falls back to a track with eggs",
		fn = function()
			assertTrue(not MenuFlow.trackHasEasterEggs("abyss"), "abyss file is empty")
			assertTrue(not MenuFlow.trackHasEasterEggs("candela_city"), "candela has no easter_eggs.xml")
			assertTrue(MenuFlow.trackHasEasterEggs("gran_paradiso_island"), "gran paradiso has eggs")
			local egg = MenuFlow.sanitizeSessionConfig({ raceType = "EASTER_EGG_HUNT", trackId = "abyss" })
			assertTrue(MenuFlow.trackHasEasterEggs(egg.trackId), "fell back to an egg track: " .. egg.trackId)
		end,
	},
	{
		name = "Grand Prix config takes its first race from the cup and is offline-only",
		fn = function()
			local gp = MenuFlow.sanitizeSessionConfig({ gpId = "penguinplayground", trackId = "hacienda", laps = 9 })
			assertEqual(gp.gpId, "penguinplayground", "cup kept")
			assertEqual(gp.trackId, "sandtrack", "first track of Penguin Playground")
			assertEqual(gp.laps, 3, "laps from the cup")
			local bad = MenuFlow.sanitizeSessionConfig({ gpId = "nope" })
			assertTrue(bad.gpId == nil, "unknown cup dropped")
			local online = MenuFlow.sanitizeSessionConfig({ gpId = "penguinplayground", playMode = "ONLINE" })
			assertTrue(online.gpId == nil, "no online Grand Prix")
			local egg = MenuFlow.sanitizeSessionConfig({ gpId = "penguinplayground", raceType = "EASTER_EGG_HUNT" })
			assertTrue(egg.gpId == nil, "no Grand Prix egg hunt")
		end,
	},
	{
		name = "menu flow: Grand Prix cup selection reaches the kart screen",
		fn = function()
			local state = MenuFlow.create(nil)
			MenuFlow.selectPlayMode(state, "SINGLEPLAYER")
			MenuFlow.selectGrandPrixMode(state)
			assertEqual(state.screen, "TRACK", "cup list lives on the TRACK screen")
			assertEqual(state.config.gpId, "", "cup not chosen yet")
			assertTrue(not MenuFlow.selectGrandPrixCup(state, "nope"), "unknown cup rejected")
			assertTrue(MenuFlow.selectGrandPrixCup(state, "atworldsend"), "known cup accepted")
			assertEqual(state.screen, "KART", "next is kart selection")
			assertEqual(state.config.trackId, "minigolf", "first track of At World's End")
			MenuFlow.back(state)
			assertEqual(state.screen, "TRACK", "back from KART returns to the cup list")
			assertEqual(state.config.gpId, "", "cup list is shown again")
			MenuFlow.back(state)
			assertEqual(state.screen, "MODE", "back from the cup list returns to the mode screen")
			assertTrue(state.config.gpId == nil, "leaving the cup list leaves Grand Prix")
			MenuFlow.selectRaceType(state, "TIME_TRIAL")
			assertTrue(state.config.gpId == nil, "choosing a plain race type leaves Grand Prix")
		end,
	},
}
