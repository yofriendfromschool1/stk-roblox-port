--!strict
-- tests/run.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local suites = {
	{ name = "Units", tests = require("./Units.spec") },
	{ name = "NetCodec", tests = require("./NetCodec.spec") },
	{ name = "NetLatency", tests = require("./NetLatency.spec") },
	{ name = "InputLatch", tests = require("./InputLatch.spec") },
	{ name = "RewindGate", tests = require("./RewindGate.spec") },
	{ name = "GoalHold", tests = require("./GoalHold.spec") },
	{ name = "SnapshotThrottle", tests = require("./SnapshotThrottle.spec") },
	{ name = "BallCam", tests = require("./BallCam.spec") },
	{ name = "ArenaGraph", tests = require("./ArenaGraph.spec") },
	{ name = "ArenaNavGen", tests = require("./ArenaNavGen.spec") },
	{ name = "MovingDeck", tests = require("./MovingDeck.spec") },
	{ name = "AddonDriving", tests = require("./AddonDriving.spec") },
	{ name = "SoccerBall", tests = require("./SoccerBall.spec") },
	{ name = "SoccerWorld", tests = require("./SoccerWorld.spec") },
	{ name = "BattleModes", tests = require("./BattleModes.spec") },
	{ name = "ArenaAI", tests = require("./ArenaAI.spec") },
	{ name = "ArenaSession", tests = require("./ArenaSession.spec") },
	{ name = "FixedStep", tests = require("./FixedStep.spec") },
	{ name = "KartSolver", tests = require("./KartSolver.spec") },
	{ name = "KartVisualMath", tests = require("./KartVisualMath.spec") },
	{ name = "KartAnimMath", tests = require("./KartAnimMath.spec") },
	{ name = "KartSkeletonMath", tests = require("./KartSkeletonMath.spec") },
	{ name = "RaceHudMath", tests = require("./RaceHudMath.spec") },
	{ name = "ArenaMinimap", tests = require("./ArenaMinimap.spec") },
	{ name = "Standings", tests = require("./Standings.spec") },
	{ name = "Items", tests = require("./Items.spec") },
	{ name = "Flyable", tests = require("./Flyable.spec") },
	{ name = "FlyableBall", tests = require("./FlyableBall.spec") },
	{ name = "MultiKart", tests = require("./MultiKart.spec") },
	{ name = "Reconciliation", tests = require("./Reconciliation.spec") },
	{ name = "InputMapper", tests = require("./InputMapper.spec") },
	{ name = "GamepadSelect", tests = require("./GamepadSelect.spec") },
	{ name = "SfxEvents", tests = require("./SfxEvents.spec") },
	{ name = "MusicInformation", tests = require("./MusicInformation.spec") },
	{ name = "CreditsData", tests = require("./CreditsData.spec") },
	{ name = "RemoteInterp", tests = require("./RemoteInterp.spec") },
	{ name = "ItemVisuals", tests = require("./ItemVisuals.spec") },
	{ name = "FlyableCollision", tests = require("./FlyableCollision.spec") },
	{ name = "Slipstream", tests = require("./Slipstream.spec") },
	{ name = "RaceFlow", tests = require("./RaceFlow.spec") },
	{ name = "MenuFlow", tests = require("./MenuFlow.spec") },
	{ name = "PauseMenuState", tests = require("./PauseMenuState.spec") },
	{ name = "Settings", tests = require("./Settings.spec") },
	{ name = "AIController", tests = require("./AIController.spec") },
	{ name = "Difficulty", tests = require("./Difficulty.spec") },
	{ name = "FortmagmaLaps", tests = require("./FortmagmaLaps.spec") },
	{ name = "CheckRescueGroups", tests = require("./CheckRescueGroups.spec") },
	{ name = "MovablePropDamping", tests = require("./MovablePropDamping.spec") },
	{ name = "AIRoutes", tests = require("./AIRoutes.spec") },
	{ name = "LobbyState", tests = require("./LobbyState.spec") },
	{ name = "SwatterAndRescue", tests = require("./SwatterAndRescue.spec") },
	{ name = "RescueGroundSnap", tests = require("./RescueGroundSnap.spec") },
	{ name = "LightSphereBeachBall", tests = require("./LightSphereBeachBall.spec") },
	{ name = "LandingMomentum", tests = require("./LandingMomentum.spec") },
	{ name = "SwatterVisual", tests = require("./SwatterVisual.spec") },
	{ name = "KartRoster", tests = require("./KartRoster.spec") },
	{ name = "PhaseABFixes", tests = require("./PhaseABFixes.spec") },
	{ name = "CameraProjectileAnim", tests = require("./CameraProjectileAnim.spec") },
	{ name = "HudAndProtocol", tests = require("./HudAndProtocol.spec") },
	{ name = "EdgeRescueVoteAndGaps", tests = require("./EdgeRescueVoteAndGaps.spec") },
	{ name = "CocoaCannonRescue", tests = require("./CocoaCannonRescue.spec") },
	{ name = "NametagAndCartoonSkin", tests = require("./NametagAndCartoonSkin.spec") },
	{ name = "MatchLifecycleAndBomb", tests = require("./MatchLifecycleAndBomb.spec") },
	{ name = "CollisionAndBowling", tests = require("./CollisionAndBowling.spec") },
	{ name = "CameraHighFps", tests = require("./CameraHighFps.spec") },
	{ name = "KartContactHighSpeed", tests = require("./KartContactHighSpeed.spec") },
	{ name = "KartContactLatency", tests = require("./KartContactLatency.spec") },
	{ name = "CameraNormal", tests = require("./CameraNormal.spec") },
	{ name = "CorrectionSpring", tests = require("./CorrectionSpring.spec") },
	{ name = "TouchControls", tests = require("./TouchControls.spec") },
	{ name = "Nitro", tests = require("./Nitro.spec") },
	{ name = "BankedWallItems", tests = require("./BankedWallItems.spec") },
	{ name = "KartGfx", tests = require("./KartGfx.spec") },
	{ name = "SkidMarks", tests = require("./SkidMarks.spec") },
	{ name = "VfxAssets", tests = require("./VfxAssets.spec") },
	{ name = "MultiTrack", tests = require("./MultiTrack.spec") },
	{ name = "AttachmentZoom", tests = require("./AttachmentZoom.spec") },
	{ name = "RefereeVisual", tests = require("./RefereeVisual.spec") },
	{ name = "KartAnimToggle", tests = require("./KartAnimToggle.spec") },
	{ name = "Ipo", tests = require("./Ipo.spec") },
	{ name = "CannonAnimation", tests = require("./CannonAnimation.spec") },
	{ name = "TrackObjectWorld", tests = require("./TrackObjectWorld.spec") },
	{ name = "TrackObjectReload", tests = require("./TrackObjectReload.spec") },
	{ name = "CannonAI", tests = require("./CannonAI.spec") },
	{ name = "CheckTrigger", tests = require("./CheckTrigger.spec") },
	{ name = "RaceLoadState", tests = require("./RaceLoadState.spec") },
	{ name = "LibraryTrackObjects", tests = require("./LibraryTrackObjects.spec") },
	{ name = "ZipperRescueBowlingParity", tests = require("./ZipperRescueBowlingParity.spec") },
	{ name = "ResponsiveMath", tests = require("./ResponsiveMath.spec") },
	{ name = "LobbyVoting", tests = require("./LobbyVoting.spec") },
	{ name = "OnlineLayoutMath", tests = require("./OnlineLayoutMath.spec") },
	{ name = "FollowTheLeader", tests = require("./FollowTheLeader.spec") },
	{ name = "EasterEggHunt", tests = require("./EasterEggHunt.spec") },
	{ name = "GrandPrix", tests = require("./GrandPrix.spec") },
	{ name = "ModeDirector", tests = require("./ModeDirector.spec") },
	{ name = "WrongWayEggHunt", tests = require("./WrongWayEggHunt.spec") },
	{ name = "ModeGatedObjects", tests = require("./ModeGatedObjects.spec") },
	{ name = "MinigolfEggRescue", tests = require("./MinigolfEggRescue.spec") },
	{ name = "ArenaFixes", tests = require("./ArenaFixes.spec") },
	{ name = "TeamModeParity", tests = require("./TeamModeParity.spec") },
	{ name = "ResultsAndHeadlights", tests = require("./ResultsAndHeadlights.spec") },
	{ name = "GhostReplay", tests = require("./GhostReplay.spec") },
	{ name = "Ranking", tests = require("./Ranking.spec") },
	{ name = "OnlineParity", tests = require("./OnlineParity.spec") },
	{ name = "LiveJoin", tests = require("./LiveJoin.spec") },
	{ name = "SpectateTargets", tests = require("./SpectateTargets.spec") },
	{ name = "SpectatorRoster", tests = require("./SpectatorRoster.spec") },
	{ name = "Addons", tests = require("./Addons.spec") },
	{ name = "Achievements", tests = require("./Achievements.spec") },
	{ name = "NoPluginWrites", tests = require("./NoPluginWrites.spec") },
	{ name = "AddonVisualGaps", tests = require("./AddonVisualGaps.spec") },
	{ name = "AddonLapLoop", tests = require("./AddonLapLoop.spec") },
	{ name = "WaphinLaps", tests = require("./WaphinLaps.spec") },
	{ name = "PlaytestWave3", tests = require("./PlaytestWave3.spec") },
	{ name = "PlaytestWave4", tests = require("./PlaytestWave4.spec") },
	{ name = "BananaMarkerAndSky", tests = require("./BananaMarkerAndSky.spec") },
}

local passed = 0
local failed = 0

for _, suite in suites do
	for _, testCase in suite.tests do
		local ok, err = pcall(testCase.fn)
		if ok then
			passed += 1
			print(string.format("PASS [%s] %s", suite.name, testCase.name))
		else
			failed += 1
			print(string.format("FAIL [%s] %s: %s", suite.name, testCase.name, tostring(err)))
		end
	end
end

print(string.format("Summary: %d passed, %d failed", passed, failed))

if failed > 0 then
	error(string.format("%d test(s) failed", failed))
end
