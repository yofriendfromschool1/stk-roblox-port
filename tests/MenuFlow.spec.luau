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
		name = "catalog contains all 21 racing tracks, the arena tracks and all 18 official karts",
		fn = function()
			assertEqual(#CatalogData.tracks, 36, "track count (21 racing + 15 arenas/fields)")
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
				assertEqual(CatalogData.tracks[i].arena, nil, "racing track is not an arena: " .. expectedId)
			end
			assertEqual(CatalogData.tracks[22].id, "icy_soccer_field", "icy_soccer_field at 22")
			assertEqual(CatalogData.tracks[22].arena, "soccer", "icy is a soccer field")
			assertEqual(CatalogData.tracks[23].id, "alien_signal", "alien_signal at 23")
			assertEqual(CatalogData.tracks[23].arena, "battle", "alien_signal is a battle arena")
			assertEqual(CatalogData.tracks[24].id, "ancient_colosseum_labyrinth", "ancient_colosseum_labyrinth at 24")
			assertEqual(CatalogData.tracks[24].arena, "battle", "ancient_colosseum_labyrinth is a battle arena")
			assertEqual(CatalogData.tracks[25].id, "arena_candela_city", "arena_candela_city at 25")
			assertEqual(CatalogData.tracks[25].arena, "battle", "arena_candela_city is a battle arena")
			assertEqual(CatalogData.tracks[26].id, "battleisland", "battleisland at 26")
			assertEqual(CatalogData.tracks[26].arena, "battle", "battleisland is a battle arena")
			assertEqual(CatalogData.tracks[27].id, "cave", "cave at 27")
			assertEqual(CatalogData.tracks[27].arena, "battle", "cave is a battle arena")
			assertEqual(CatalogData.tracks[29].id, "pumpkin_park", "pumpkin_park at 29")
			assertEqual(CatalogData.tracks[29].arena, "battle", "pumpkin_park is a battle arena")
			assertEqual(CatalogData.tracks[30].id, "stadium", "stadium at 30")
			assertEqual(CatalogData.tracks[30].arena, "battle", "stadium is a battle arena")
			assertEqual(CatalogData.tracks[31].id, "temple", "temple at 31")
			assertEqual(CatalogData.tracks[31].arena, "battle", "temple is a battle arena")
			assertEqual(CatalogData.tracks[32].id, "hole_drop", "hole_drop at 32")
			assertEqual(CatalogData.tracks[32].arena, "soccer", "hole_drop is a soccer field")
			assertEqual(CatalogData.tracks[33].id, "lasdunassoccer", "lasdunassoccer at 33")
			assertEqual(CatalogData.tracks[33].arena, "soccer", "lasdunassoccer is a soccer field")
			assertEqual(CatalogData.tracks[34].id, "oasis", "oasis at 34")
			assertEqual(CatalogData.tracks[34].arena, "soccer", "oasis is a soccer field")
			assertEqual(CatalogData.tracks[35].id, "soccer_field", "soccer_field at 35")
			assertEqual(CatalogData.tracks[35].arena, "soccer", "soccer_field is a soccer field")
			assertEqual(CatalogData.tracks[36].id, "xr_soccer", "xr_soccer at 36")
			assertEqual(CatalogData.tracks[36].arena, "soccer", "xr_soccer is a soccer field")
			assertEqual(CatalogData.tracks[28].id, "lasdunasarena", "lasdunasarena at 28")
			assertEqual(CatalogData.tracks[28].arena, "battle", "lasdunasarena is a battle arena")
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
		name = "arena modes list only their arena kind and racing modes never list arenas",
		fn = function()
			local race = MenuFlow.tracksFor("NORMAL_RACE")
			assertEqual(#race, 21, "racing tracks")
			for _, t in race do
				assertTrue(t.arena == nil, "no arena in racing list: " .. t.id)
			end
			local soccer = MenuFlow.tracksFor("SOCCER")
			assertEqual(#soccer, 6, "soccer fields")
			assertEqual(soccer[1].id, "icy_soccer_field", "icy is the first soccer field")
			assertEqual(soccer[2].id, "hole_drop", "hole_drop is the second soccer field")
			assertEqual(soccer[3].id, "lasdunassoccer", "lasdunassoccer is the third soccer field")
			assertEqual(soccer[4].id, "oasis", "oasis is the fourth soccer field")
			assertEqual(soccer[5].id, "soccer_field", "soccer_field is the fifth soccer field")
			assertEqual(soccer[6].id, "xr_soccer", "xr_soccer is the sixth soccer field")
			local threeStrikes = MenuFlow.tracksFor("THREE_STRIKES")
			assertEqual(#threeStrikes, 9, "nine battle arenas ported")
			assertEqual(threeStrikes[1].id, "alien_signal", "alien_signal in 3-strikes")
			assertEqual(threeStrikes[2].id, "ancient_colosseum_labyrinth", "ancient_colosseum_labyrinth in 3-strikes")
			assertEqual(threeStrikes[3].id, "arena_candela_city", "arena_candela_city in 3-strikes")
			assertEqual(threeStrikes[4].id, "battleisland", "battleisland in 3-strikes")
			assertEqual(threeStrikes[5].id, "cave", "cave in 3-strikes")
			assertEqual(threeStrikes[6].id, "lasdunasarena", "lasdunasarena in 3-strikes")
			assertEqual(threeStrikes[7].id, "pumpkin_park", "pumpkin_park in 3-strikes")
			assertEqual(threeStrikes[8].id, "stadium", "stadium in 3-strikes")
			assertEqual(threeStrikes[9].id, "temple", "temple in 3-strikes")
			-- a racing config can never point at an arena, and soccer never at a racing track
			local cfg = MenuFlow.sanitizeSessionConfig({ raceType = "NORMAL_RACE", trackId = "icy_soccer_field" })
			assertEqual(cfg.trackId, "sandtrack", "arena rejected in a race")
			local soccerCfg = MenuFlow.sanitizeSessionConfig({ raceType = "SOCCER", trackId = "sandtrack" })
			assertEqual(soccerCfg.trackId, "icy_soccer_field", "racing track rejected in soccer")
			assertEqual(
				MenuFlow.pickRandomTrackId(function(_n: number): number
					return 1
				end, "SOCCER"),
				"icy_soccer_field",
				"random soccer track"
			)
		end,
	},
	{
		name = "soccer config: goal target XOR time limit, red AI split, clamped values",
		fn = function()
			local st = MenuFlow.create()
			MenuFlow.selectPlayMode(st, "SINGLEPLAYER")
			MenuFlow.selectRaceType(st, "SOCCER")
			assertEqual(st.screen, "TRACK", "soccer opens the track screen")
			assertEqual(st.config.trackId, "icy_soccer_field", "track list switched to soccer fields")
			local a = st.config.arena :: MenuFlow.ArenaConfig
			assertEqual(a.goalTarget, 3, "default goals (soccer_world.cpp default)")
			assertEqual(a.timeLimit, nil, "goal mode has no time limit")
			assertTrue(st.config.aiCount >= 1, "arena modes need at least one AI")
			MenuFlow.setConfig(st, { aiCount = 4, arena = { timeLimit = 5, redAi = 9, team = 1 } })
			a = st.config.arena :: MenuFlow.ArenaConfig
			assertEqual(a.timeLimit, 30, "time limit clamped to 30 s minimum")
			assertEqual(a.goalTarget, nil, "time mode drops the goal target")
			assertEqual(a.redAi, 4, "red AI count clamped to the AI total")
			assertEqual(a.team, 1, "human joins blue")
		end,
	},
	{
		name = "battle / CTF config: CTF is online only; FFA defaults to 180 s offline",
		fn = function()
			local ffa = MenuFlow.sanitizeSessionConfig({ raceType = "FREE_FOR_ALL" })
			assertEqual((ffa.arena :: MenuFlow.ArenaConfig).timeLimit, 180, "FFA default time")
			local ctfOffline =
				MenuFlow.sanitizeSessionConfig({ raceType = "CAPTURE_THE_FLAG", playMode = "SINGLEPLAYER" })
			assertEqual(ctfOffline.raceType, "CAPTURE_THE_FLAG", "CTF is allowed in singleplayer")
			assertEqual((ctfOffline.arena :: MenuFlow.ArenaConfig).captureLimit, 5, "default capture limit")
			local ctfOnline = MenuFlow.sanitizeSessionConfig({ raceType = "CAPTURE_THE_FLAG", playMode = "ONLINE" })
			assertEqual(ctfOnline.raceType, "CAPTURE_THE_FLAG", "CTF stays online")
			assertEqual((ctfOnline.arena :: MenuFlow.ArenaConfig).captureLimit, 5, "default capture limit")
			local two = MenuFlow.sanitizeSessionConfig({ raceType = "SOCCER", playMode = "LOCAL_2P" })
			assertEqual(two.playMode, "SINGLEPLAYER", "no split-screen arena modes")
			assertEqual(
				MenuFlow.sanitizeSessionConfig({ raceType = "NORMAL_RACE" }).arena,
				nil,
				"no arena config in a race"
			)
		end,
	},
	{
		name = "lobby: soccer offers only soccer fields; switching modes swaps the track; CTF also lists olivermath",
		fn = function()
			local LobbyState = require("../src/shared/net/LobbyState")
			local lobby = LobbyState.create({ raceType = "SOCCER", trackId = "sandtrack" })
			assertEqual(lobby.settings.trackId, "icy_soccer_field", "soccer lobby starts on a soccer field")
			assertEqual(lobby.settings.raceType, "SOCCER", "soccer is a valid lobby mode")
			assertTrue(LobbyState.addPlayer(lobby, 1, "host"), "host joins")
			assertTrue(LobbyState.setPlayerReady(lobby, 1, true), "host ready")
			assertTrue(LobbyState.beginVoting(lobby, 1, 0, 25), "voting starts")
			assertEqual(#lobby.voting.candidates, 7, "six soccer fields + Random")
			assertEqual(lobby.voting.candidates[1], "icy_soccer_field", "icy_soccer_field is offered")
			assertEqual(lobby.voting.candidates[2], "hole_drop", "hole_drop is offered")
			assertEqual(lobby.voting.candidates[3], "lasdunassoccer", "lasdunassoccer is offered")
			assertEqual(lobby.voting.candidates[4], "oasis", "oasis is offered")
			assertEqual(lobby.voting.candidates[5], "soccer_field", "soccer_field is offered")
			assertEqual(lobby.voting.candidates[6], "xr_soccer", "xr_soccer is offered")
			local back = LobbyState.create({ raceType = "NORMAL_RACE", trackId = "icy_soccer_field" })
			assertEqual(back.settings.trackId, "sandtrack", "an arena is never a racing lobby track")
			local ctfTracks = MenuFlow.tracksFor("CAPTURE_THE_FLAG")
			assertEqual(#ctfTracks, 7, "CTF track list")
			assertEqual(ctfTracks[1].id, "olivermath", "olivermath ships CTF flag bases")
			assertEqual(ctfTracks[2].id, "alien_signal", "alien_signal ships CTF flag bases")
			assertEqual(
				ctfTracks[3].id,
				"ancient_colosseum_labyrinth",
				"ancient_colosseum_labyrinth ships CTF flag bases"
			)
			assertEqual(ctfTracks[4].id, "arena_candela_city", "arena_candela_city ships CTF flag bases")
			assertEqual(ctfTracks[5].id, "lasdunasarena", "lasdunasarena ships CTF flag bases")
			assertEqual(ctfTracks[6].id, "stadium", "stadium ships CTF flag bases")
			assertEqual(ctfTracks[7].id, "temple", "temple ships CTF flag bases")
			assertEqual(MenuFlow.arenaHasNavmesh("olivermath"), false, "no navmesh -> no AI karts")
			assertEqual(MenuFlow.arenaHasNavmesh("alien_signal"), true, "alien_signal has navmesh")
			assertEqual(
				MenuFlow.arenaHasNavmesh("ancient_colosseum_labyrinth"),
				true,
				"ancient_colosseum_labyrinth has navmesh"
			)
			assertEqual(MenuFlow.arenaHasNavmesh("arena_candela_city"), true, "arena_candela_city has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("battleisland"), true, "battleisland has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("cave"), true, "cave has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("lasdunasarena"), true, "lasdunasarena has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("pumpkin_park"), true, "pumpkin_park has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("stadium"), true, "stadium has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("temple"), true, "temple has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("hole_drop"), true, "hole_drop has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("lasdunassoccer"), true, "lasdunassoccer has navmesh")
			assertEqual(MenuFlow.arenaHasNavmesh("oasis"), true, "oasis has navmesh")
		end,
	},
	{
		name = "arena config buttons: limit presets wrap, team cycles auto/red/blue, battle type toggles",
		fn = function()
			local st = MenuFlow.create()
			MenuFlow.selectPlayMode(st, "SINGLEPLAYER")
			MenuFlow.selectRaceType(st, "SOCCER")
			assertEqual(MenuFlow.arenaLimitLabel(st.config), "Goals: 3", "default soccer limit")
			local labels: { string } = {}
			for _ = 1, 6 do
				MenuFlow.cycleArenaLimit(st)
				table.insert(labels, MenuFlow.arenaLimitLabel(st.config))
			end
			assertEqual(
				table.concat(labels, ","),
				"Goals: 5,Goals: 10,Time: 3:00,Time: 5:00,Time: 10:00,Goals: 3",
				"preset cycle wraps"
			)
			assertEqual(MenuFlow.arenaTeamLabel(st.config), "Team: Auto", "default team")
			MenuFlow.cycleArenaTeam(st)
			assertEqual(MenuFlow.arenaTeamLabel(st.config), "Team: Red", "first press red")
			MenuFlow.cycleArenaTeam(st)
			assertEqual(MenuFlow.arenaTeamLabel(st.config), "Team: Blue", "second press blue")
			MenuFlow.cycleArenaTeam(st)
			assertEqual(MenuFlow.arenaTeamLabel(st.config), "Team: Auto", "third press auto")
			-- the soccer limit survives a re-sanitize (what the server does with the config)
			MenuFlow.cycleArenaLimit(st)
			MenuFlow.cycleArenaLimit(st)
			local server = MenuFlow.sanitizeSessionConfig(st.config :: any)
			assertEqual((server.arena :: MenuFlow.ArenaConfig).goalTarget, 10, "goal target sent to the server")
			-- the battle toggle only acts on battle modes
			MenuFlow.toggleBattleType(st)
			assertEqual(st.config.raceType, "SOCCER", "toggle ignored in soccer")
		end,
	},
	{
		name = "full menu -> kart -> mode -> track -> config -> loading -> racing -> menu flow",
		fn = function()
			local st = MenuFlow.create()
			assertEqual(st.screen, "MENU", "initial screen")
			MenuFlow.selectPlayMode(st, "SINGLEPLAYER")
			assertEqual(st.screen, "KART", "Singleplayer opens the kart selection")
			assertTrue(MenuFlow.selectKart(st, "tux"), "select tux")
			assertEqual(st.screen, "MODE", "after kart: difficulty and game mode")
			MenuFlow.selectRaceType(st, "NORMAL_RACE")
			assertEqual(st.screen, "TRACK", "after raceType")
			assertTrue(MenuFlow.selectTrack(st, "sandtrack"), "select sandtrack")
			assertEqual(st.screen, "CONFIG", "after track: race setup")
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
			assertEqual(st.screen, "KART", "back to KART")
			MenuFlow.back(st)
			assertEqual(st.screen, "MENU", "back to MENU")
			MenuFlow.openRaceSetup(st)
			assertEqual(st.screen, "MODE", "Setup New Race skips the kart selection")
			MenuFlow.openProfile(st)
			assertEqual(st.screen, "PROFILE", "online profile")
			MenuFlow.back(st)
			assertEqual(st.screen, "ONLINE_HUB", "back to the online screen")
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
		name = "menu flow: Grand Prix cup selection reaches the race setup",
		fn = function()
			local state = MenuFlow.create(nil)
			MenuFlow.selectPlayMode(state, "SINGLEPLAYER")
			MenuFlow.selectGrandPrixMode(state)
			assertEqual(state.screen, "TRACK", "cup list lives on the TRACK screen")
			assertEqual(state.config.gpId, "", "cup not chosen yet")
			assertTrue(not MenuFlow.selectGrandPrixCup(state, "nope"), "unknown cup rejected")
			assertTrue(MenuFlow.selectGrandPrixCup(state, "atworldsend"), "known cup accepted")
			assertEqual(state.screen, "CONFIG", "next is the race setup")
			assertEqual(state.config.trackId, "minigolf", "first track of At World's End")
			MenuFlow.back(state)
			assertEqual(state.screen, "TRACK", "back from the race setup returns to the cup list")
			assertEqual(state.config.gpId, "", "cup list is shown again")
			MenuFlow.back(state)
			assertEqual(state.screen, "MODE", "back from the cup list returns to the mode screen")
			assertTrue(state.config.gpId == nil, "leaving the cup list leaves Grand Prix")
			MenuFlow.selectRaceType(state, "TIME_TRIAL")
			assertTrue(state.config.gpId == nil, "choosing a plain race type leaves Grand Prix")
		end,
	},
}
