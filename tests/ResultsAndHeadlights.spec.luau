--!strict
-- tests/ResultsAndHeadlights.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Deterministic Lune tests for:
--   a) Mode-specific post-match results formatting & winner determination (Soccer, CTF, 3-Strikes, FFA)
--   b) ArenaHudState hiding live HUD overlays when match is over (zero overlap with Results Screen)
--   c) 100% automatic headlight logic on dark/night vs. daylight tracks, XML spec resolution, and zero manual toggle API

local AncientColosseumData = require("../src/shared/track/AncientColosseumLabyrinthData")
local ArenaCandelaCityData = require("../src/shared/track/ArenaCandelaCityData")
local ArenaHudState = require("../src/shared/hud/ArenaHudState")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local BlackForestData = require("../src/shared/track/BlackForestData")
local CandelaCityData = require("../src/shared/track/CandelaCityData")
local GranParadisoData = require("../src/shared/track/GranParadisoIslandData")
local HaciendaData = require("../src/shared/track/HaciendaData")
local HeadlightState = require("../src/shared/kart/HeadlightState")
local MatchResultsModel = require("../src/shared/hud/MatchResultsModel")
local MinesData = require("../src/shared/track/MinesData")
local OlivermathData = require("../src/shared/track/OlivermathData")
local SandtrackData = require("../src/shared/track/SandtrackData")
local Xr591Data = require("../src/shared/track/Xr591Data")
local ZengardenData = require("../src/shared/track/ZengardenData")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local tests: { TestCase } = {
	{
		name = "MatchResultsModel: Soccer 1-3 yields BLUE TEAM WINS, accurate rosters, and goal timeline",
		fn = function()
			local snap = {
				kind = "SOCCER",
				over = true,
				redScore = 1,
				blueScore = 3,
				ids = { "1", "2", "ai_2", "ai_3" },
				teams = {
					["1"] = ArenaModeTuning.TEAM_RED,
					["2"] = ArenaModeTuning.TEAM_BLUE,
					["ai_2"] = ArenaModeTuning.TEAM_RED,
					["ai_3"] = ArenaModeTuning.TEAM_BLUE,
				},
				names = {
					["1"] = "Player1",
					["2"] = "Puffy",
					["ai_2"] = "Tux",
					["ai_3"] = "Nolok",
				},
				kartIds = {
					["1"] = "tux",
					["2"] = "puffy",
					["ai_2"] = "tux",
					["ai_3"] = "nolok",
				},
				scorers = {
					{ id = "1", team = 0, correct = true, time = 12.5 },
					{ id = "2", team = 1, correct = true, time = 24.0 },
					{ id = "ai_3", team = 1, correct = true, time = 38.2 },
					{ id = "2", team = 1, correct = true, time = 51.4 },
				},
			}
			local view = MatchResultsModel.build({
				raceType = "SOCCER",
				arenaSnap = snap,
				localSid = "1",
				localDisplayName = "Player1",
				localKartId = "tux",
				trackName = "Icy Soccer Field",
			})
			check(view.layoutKind == "SOCCER", "layoutKind SOCCER")
			check(view.title == "Soccer Results", "title Soccer Results")
			check(view.bannerText == "BLUE TEAM WINS", "1-3 must display BLUE TEAM WINS")
			check(view.finalScore ~= nil and view.finalScore.label == "Red 1  —  3 Blue", "finalScore label")
			check(#view.redRoster == 2 and #view.blueRoster == 2, "two rosters with 2 players each")
			check(view.blueRoster[1].id == "2" and view.blueRoster[1].goals == 2, "top blue scorer has 2 goals")
			check(view.redRoster[1].id == "1" and view.redRoster[1].goals == 1, "top red scorer has 1 goal")
			check(#view.goalTimeline == 4, "4 goals in timeline")
			for _, col in view.columns do
				check(col ~= "Best Lap" and col ~= "Finish Time", "no Best Lap / Finish Time in Soccer")
			end
		end,
	},
	{
		name = "MatchResultsModel & ArenaSession: CTF 0-5 displays BLUE TEAM WINS (not DRAW) and 3-3 displays DRAW",
		fn = function()
			-- 1) Even if winner field is missing in snapshot, 0-5 must compute BLUE TEAM WINS
			local snap05 = {
				kind = "CAPTURE_THE_FLAG",
				over = true,
				redScore = 0,
				blueScore = 5,
				ids = { "1", "ai_2" },
				teams = { ["1"] = ArenaModeTuning.TEAM_RED, ["ai_2"] = ArenaModeTuning.TEAM_BLUE },
				names = { ["1"] = "Player1", ["ai_2"] = "Nolok" },
				values = { ["1"] = 2, ["ai_2"] = 54 },
				captures = { ["1"] = 0, ["ai_2"] = 5 },
				returns = { ["1"] = 1, ["ai_2"] = 0 },
				tags = { ["1"] = 2, ["ai_2"] = 4 },
			}
			local view05 = MatchResultsModel.build({
				raceType = "CAPTURE_THE_FLAG",
				arenaSnap = snap05,
				localSid = "1",
				trackName = "Ancient Colosseum Labyrinth",
			})
			check(view05.layoutKind == "CAPTURE_THE_FLAG", "layoutKind CTF")
			check(view05.title == "Capture The Flag Results", "title CTF")
			check(
				view05.bannerText == "BLUE TEAM WINS",
				"0-5 must display BLUE TEAM WINS, got " .. tostring(view05.bannerText)
			)
			check(view05.finalScore ~= nil and view05.finalScore.label == "Red 0  —  5 Blue", "CTF score label")
			check(view05.blueRoster[1].captures == 5 and view05.blueRoster[1].tags == 4, "CTF stats preserved")
			for _, col in view05.columns do
				check(col ~= "Best Lap" and col ~= "Finish Time", "no Best Lap / Finish Time in CTF")
			end

			-- 2) 3-3 tie displays DRAW
			local snap33 = {
				kind = "CAPTURE_THE_FLAG",
				over = true,
				redScore = 3,
				blueScore = 3,
				ids = { "1", "ai_2" },
				teams = { ["1"] = ArenaModeTuning.TEAM_RED, ["ai_2"] = ArenaModeTuning.TEAM_BLUE },
				values = { ["1"] = 30, ["ai_2"] = 30 },
				captures = { ["1"] = 3, ["ai_2"] = 3 },
				returns = {},
				tags = {},
			}
			local view33 = MatchResultsModel.build({
				raceType = "CAPTURE_THE_FLAG",
				arenaSnap = snap33,
				localSid = "1",
				trackName = "Ancient Colosseum Labyrinth",
			})
			check(view33.bannerText == "DRAW", "3-3 must display DRAW")

			-- 3) ArenaSession.forceFinishForTest(0, 5) populates winner = TEAM_BLUE in snapshot
			local arenaStub: any = {
				trackId = "ancient_colosseum_labyrinth",
				battleStarts = { { pos = { x = 0, y = 0, z = 0 }, yaw = 0 } },
				ctfStarts = { { pos = { x = 0, y = 0, z = 0 }, yaw = 0 }, { pos = { x = 10, y = 0, z = 0 }, yaw = 0 } },
				redFlag = { pos = { x = -10, y = 0, z = 0 }, yaw = 0 },
				blueFlag = { pos = { x = 10, y = 0, z = 0 }, yaw = 0 },
				goals = {},
			}
			local sess = ArenaSession.new({
				arena = arenaStub,
				raceType = "CAPTURE_THE_FLAG",
				difficulty = "best",
				ids = { "ai_2", "1" },
				humans = { "1" },
				teams = { ["1"] = ArenaModeTuning.TEAM_RED, ["ai_2"] = ArenaModeTuning.TEAM_BLUE },
				config = { captureLimit = 5 },
			})
			ArenaSession.forceFinishForTest(sess, 0, 5)
			local ctfSnap = ArenaSession.snapshot(sess)
			check(ctfSnap.over == true, "CTF session over")
			check(ctfSnap.winner == ArenaModeTuning.TEAM_BLUE, "ArenaSession.snapshot must include CTF winner")
			check(ctfSnap.redScore == 0 and ctfSnap.blueScore == 5, "CTF scores 0-5")
		end,
	},
	{
		name = "MatchResultsModel: 3-Strikes ranks by lives/survival and FFA ranks strictly by score",
		fn = function()
			local tsSnap = {
				kind = "THREE_STRIKES",
				over = true,
				matchDuration = 75.5,
				ids = { "1", "ai_2", "ai_3" },
				values = { ["1"] = 2, ["ai_2"] = 0, ["ai_3"] = 0 },
				eliminated = { ["1"] = false, ["ai_2"] = true, ["ai_3"] = true },
				elimTimes = { ["ai_2"] = 42.0, ["ai_3"] = 18.0 },
				names = { ["1"] = "Player1", ["ai_2"] = "Nolok", ["ai_3"] = "Tux" },
			}
			local tsView = MatchResultsModel.build({
				raceType = "THREE_STRIKES",
				arenaSnap = tsSnap,
				localSid = "1",
				trackName = "Ancient Colosseum Labyrinth",
			})
			check(tsView.title == "Battle Results", "3-Strikes title")
			check(tsView.bannerText == "VICTORY", "survivor local player gets VICTORY")
			check(tsView.columns[3] == "Lives Left" and tsView.columns[4] == "Survival Time", "3-Strikes columns")
			check(
				tsView.rows[1].id == "1" and tsView.rows[2].id == "ai_2" and tsView.rows[3].id == "ai_3",
				"3-Strikes ranking"
			)

			local ffaSnap = {
				kind = "FREE_FOR_ALL",
				over = true,
				ids = { "1", "ai_2", "ai_3" },
				values = { ["1"] = 10, ["ai_2"] = 4, ["ai_3"] = 7 },
				names = { ["1"] = "Player1", ["ai_2"] = "Nolok", ["ai_3"] = "Tux" },
			}
			local ffaView = MatchResultsModel.build({
				raceType = "FREE_FOR_ALL",
				arenaSnap = ffaSnap,
				localSid = "1",
				trackName = "Ancient Colosseum Labyrinth",
			})
			check(ffaView.title == "Battle Results", "FFA title")
			check(ffaView.bannerText == "VICTORY", "top scorer gets VICTORY")
			check(ffaView.columns[3] == "Score / Hits" and ffaView.columns[4] == "", "FFA columns")
			check(
				ffaView.rows[1].id == "1" and ffaView.rows[2].id == "ai_3" and ffaView.rows[3].id == "ai_2",
				"FFA sorted strictly by score desc"
			)
		end,
	},
	{
		name = "ArenaHudState hides live HUD completely when match is over (a.over == true)",
		fn = function()
			local hudState = ArenaHudState.createState()
			local overSnap = {
				sentAt = 10,
				arena = {
					kind = "CAPTURE_THE_FLAG",
					over = true,
					redScore = 0,
					blueScore = 5,
					winner = ArenaModeTuning.TEAM_BLUE,
				},
			}
			local view = ArenaHudState.compute("RACING", overSnap, "1", 10, 10, hudState)
			check(view.enabled == false, "ArenaHud disabled when match over")
			check(
				view.barVisible == false and view.listVisible == false and view.bannerVisible == false,
				"all overlays hidden"
			)
		end,
	},
	{
		name = "HeadlightState: a dim daytime add-on arena turns headlights on, a bright-sun one does not",
		fn = function()
			local pipeArena = { isDuringDay = true, ambient = { 64, 98, 107 }, sunDiffuse = { 165, 167, 87 } }
			assert(HeadlightState.shouldAutoEnable("addon_pipe_arena", pipeArena), "pipe-arena")
			local sunny = { isDuringDay = true, ambient = { 85, 85, 85 }, sunDiffuse = { 255, 255, 255 } }
			assert(not HeadlightState.shouldAutoEnable("addon_sunny", sunny), "full sun stays off")
			assert(not HeadlightState.shouldAutoEnable("addon_bare", { isDuringDay = true }), "no <sun> node")
		end,
	},
	{
		name = "HeadlightState is 100% automatic per track lighting (dark/night ON, daylight OFF, zero manual toggle)",
		fn = function()
			check(
				HeadlightState.shouldAutoEnable("ancient_colosseum_labyrinth", AncientColosseumData.environment) == true,
				"ancient_colosseum_labyrinth auto-enables headlights"
			)
			check(
				HeadlightState.shouldAutoEnable("arena_candela_city", ArenaCandelaCityData.environment) == true,
				"arena_candela_city auto-enables headlights"
			)
			check(
				HeadlightState.shouldAutoEnable("candela_city", CandelaCityData.environment) == true,
				"candela_city auto-enables headlights"
			)
			check(
				HeadlightState.shouldAutoEnable("mines", MinesData.environment) == true,
				"mines auto-enables headlights"
			)
			check(
				HeadlightState.shouldAutoEnable("zengarden", ZengardenData.environment) == true,
				"zengarden auto-enables headlights"
			)
			check(
				HeadlightState.shouldAutoEnable("black_forest", BlackForestData.environment) == true,
				"black_forest auto-enables headlights"
			)
			check(
				HeadlightState.shouldAutoEnable("xr591", Xr591Data.environment) == true,
				"xr591 auto-enables headlights"
			)
			check(HeadlightState.shouldAutoEnable("cave", nil) == true, "cave auto-enables headlights")
			check(
				HeadlightState.shouldAutoEnable("olivermath", OlivermathData.environment) == false,
				"olivermath keeps headlights OFF"
			)
			check(
				HeadlightState.shouldAutoEnable("hacienda", HaciendaData.environment) == false,
				"hacienda keeps headlights OFF"
			)
			check(
				HeadlightState.shouldAutoEnable("sandtrack", SandtrackData.environment) == false,
				"sandtrack keeps headlights OFF"
			)
			check(
				HeadlightState.shouldAutoEnable("gran_paradiso_island", GranParadisoData.environment) == false,
				"gran_paradiso_island keeps headlights OFF"
			)

			-- Zero manual toggle API
			check((HeadlightState :: any).toggle == nil, "HeadlightState.toggle removed")
			check((HeadlightState :: any).setManual == nil, "HeadlightState.setManual removed")

			local ctrl = HeadlightState.createController()
			local onMines = HeadlightState.onTrackChanged(ctrl, "mines", MinesData.environment)
			check(onMines == true and HeadlightState.isEnabled(ctrl) == true, "ON on mines")

			local onOliver = HeadlightState.onTrackChanged(ctrl, "olivermath", OlivermathData.environment)
			check(onOliver == false and HeadlightState.isEnabled(ctrl) == false, "OFF on olivermath")

			local onColosseum =
				HeadlightState.onTrackChanged(ctrl, "ancient_colosseum_labyrinth", AncientColosseumData.environment)
			check(onColosseum == true and HeadlightState.isEnabled(ctrl) == true, "ON on ancient_colosseum_labyrinth")

			-- XML specs + fallback (clean forward SpotLights with sensible brightness & downward pitch)
			check(HeadlightState.SPOT_PITCH_DEG < 0, "SpotLights pitch downward onto road")
			check(HeadlightState.SPOT_FORWARD_OFFSET > 0, "SpotLights clear the front bumper")
			local tuxLamps = HeadlightState.resolveSpecs("tux", 1.0, 0.8, 1.5)
			check(#tuxLamps == 2 and tuxLamps[1].pos[3] < 0, "tux has 2 forward headlight lamps")
			check(
				tuxLamps[1].brightness <= 1.8 and tuxLamps[1].angleDeg <= 75,
				"tux SpotLight brightness & angle stay natural"
			)
			local fallbackLamps = HeadlightState.resolveSpecs("gavroche", 1.0, 0.8, 1.5)
			check(#fallbackLamps == 2 and fallbackLamps[1].pos[3] < 0, "gavroche falls back to 2 front-bumper lamps")
			check(
				fallbackLamps[1].brightness <= 1.8 and fallbackLamps[1].angleDeg <= 75,
				"fallback SpotLight brightness & angle stay natural"
			)
		end,
	},
}

return tests
