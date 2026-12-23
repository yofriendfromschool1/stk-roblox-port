--!strict
-- src/client/GreyboxKartClient.client.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client-side 120 Hz KartSolver prediction, exact server state-reset + input-replay reconciliation,
-- unordered snapshot guard, STK CameraNormal port (shared/camera/CameraNormal),
-- Studio F8 bisect, Studio frame trace, & Nitro VFX.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local localPlayer = Players.LocalPlayer
local Shared = ReplicatedStorage:WaitForChild("Shared")
local AIController = require(Shared.ai.AIController)
local AssetPreloader = require("./AssetPreloader")
local CameraGuard = require(Shared.camera.CameraGuard)
local CameraNormal = require(Shared.camera.CameraNormal)
local CheckManager = require(Shared.race.CheckManager)
local CheckTrigger = require(Shared.race.CheckTrigger)
local EdgeRescue = require(Shared.sim.EdgeRescue)
local BallCamState = require("./BallCamState")
local ClientArenaBall = require("./ClientArenaBall")
local ClientNet = require("./net/ClientNet")
local ClientModeState = require("./ClientModeState")
local ClientRankingState = require("./ClientRankingState")
local ClientSessionState = require("./ClientSessionState")
local VRInput = require(Shared.vr.VRInput)
local VRSession = require("./vr/VRSession")
local ClientSettingsState = require("./ClientSettingsState")
local CorrectionSpring = require(Shared.net.CorrectionSpring)
local FixedStep = require(Shared.sim.FixedStep)
local Flyable = require(Shared.sim.Flyable)
local FlyableHitFx = require("./items/FlyableHitFx")
local FlyablePresentation = require("./items/FlyablePresentation")
local FrameTraceProbe = require("./diagnostics/FrameTraceProbe")
local GhostReplayClient = require("./GhostReplayClient")
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local HeadlightState = require(Shared.kart.HeadlightState)
local HudState = require("./HudState")
local InputLatch = require(Shared.input.InputLatch)
local InputMapper = require("./InputMapper")
local ArtistDebugClient = require("./debug/ArtistDebugClient")
local ItemEffectState = require(Shared.sim.ItemEffectState)
local EasterEggPresenter = require("./items/EasterEggPresenter")
local ItemPresentation = require("./items/ItemPresentation")
local ItemTuning = require(Shared.ItemTuning)
local ItemWorld = require(Shared.items.ItemWorld)
local LoadingScreen = require("./menu/LoadingScreen")
local LiveJoinHold = require(Shared.sim.LiveJoinHold)
local SpectateController = require("./spectate/SpectateController")
local KartPresentation = require("./kart/KartPresentation")
local KartEffects = require("./kart/KartEffects")
local RankingEngine = require(Shared.ranking.RankingEngine)
local RefereePresentation = require("./kart/RefereePresentation")
local KartSolver = require(Shared.sim.KartSolver)
local KartTuning = require(Shared.KartTuning)
local Math3D = require(Shared.sim.Math3D)
local ClientLeadClock = require(Shared.net.ClientLeadClock)
local FlyableReach = require(Shared.net.FlyableReach)
local NetCodec = require(Shared.net.NetCodec)
local Nitro = require(Shared.kart.Nitro)
local PredictionCheck = require(Shared.net.PredictionCheck)
local RewindGate = require(Shared.net.RewindGate)
local RaceHudMath = require(Shared.hud.RaceHudMath)
local RaceLoadState = require(Shared.race.RaceLoadState)
local RaceState = require(Shared.sim.RaceState)
local RemoteInterp = require(Shared.net.RemoteInterp)
local RemoteKartPrediction = require(Shared.net.RemoteKartPrediction)
local RobloxWorldQuery = require(Shared.sim.RobloxWorldQuery)
local SettingsApplier = require("./SettingsApplier")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SfxEvents = require(Shared.audio.SfxEvents)
local KartAudioProfile = require(Shared.audio.KartAudioProfile)
local MusicPlayer = require("./MusicPlayer")
local SfxPlayer = require("./SfxPlayer")
local SkidVisualSmoothing = require(Shared.net.SkidVisualSmoothing)
local Standings = require(Shared.race.Standings)
local SurfaceMaterials = require(Shared.track.SurfaceMaterials)
local TeamColorState = require(Shared.kart.TeamColorState)
local TouchControls = require("./TouchControls")
local TrackEnvironment = require("./TrackEnvironment")
local BillboardPresenter = require("./track/BillboardPresenter")
local AddonVisualEffects = require("./track/AddonVisualEffects")
local TrackObjectPresenter = require("./track/TrackObjectPresenter")
local TrackObjectWorld = require(Shared.sim.TrackObjectWorld)
local TrackSfxPresenter = require("./track/TrackSfxPresenter")
local TrackRegistry = require(Shared.track.TrackRegistry)
local Units = require(Shared.Units)

type TelemetryPacket = GreyboxProtocol.TelemetryPacket

type SnapshotPose = {
	pos: Math3D.Vec3,
	rot: Math3D.Quat,
	visualSkidYaw: number,
	hopHeight: number,
	speedMps: number,
	linVel: Math3D.Vec3,
	nitroEnergy: number,
}

type InputHistoryEntry = {
	seq: number,
	input: KartSolver.KartInput,
	-- Artist Debug flight sent with this tick (+1 / -1 / 0), replayed after a server correction
	flyAxis: number?,
	-- What this tick was predicted to produce, compared with the server's answer for the same seq
	pose: PredictionCheck.Pose?,
	digest: PredictionCheck.Digest?,
	ball: ClientArenaBall.Predicted?,
}

local remotesFolder = ReplicatedStorage:WaitForChild(GreyboxProtocol.REMOTES_FOLDER)
local inputRemote = remotesFolder:WaitForChild(GreyboxProtocol.INPUT_REMOTE) :: UnreliableRemoteEvent
local telemetryRemote = remotesFolder:WaitForChild(GreyboxProtocol.TELEMETRY_REMOTE) :: UnreliableRemoteEvent

local IS_STUDIO = RunService:IsStudio()
local INPUT_HEARTBEAT_SEC = 1 / GreyboxProtocol.SNAPSHOT_RATE_HZ
local MAX_INPUT_HISTORY = 240

local function createDebugHud()
	local playerGui = localPlayer:WaitForChild("PlayerGui")
	local gui = Instance.new("ScreenGui")
	gui.Name = "OpenKartDebugHud"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.Enabled = false -- toggled on/off via F3
	gui.Parent = playerGui

	local panel = Instance.new("Frame")
	panel.Name = "TelemetryPanel"
	panel.Position = UDim2.fromOffset(16, 56)
	-- Capped at the original 680x344 but never larger than the screen (phones are ~667x375)
	panel.Size = UDim2.new(1, -32, 1, -64)
	local panelCap = Instance.new("UISizeConstraint")
	panelCap.MaxSize = Vector2.new(680, 416)
	panelCap.Parent = panel
	panel.BackgroundColor3 = Color3.fromRGB(16, 18, 24)
	panel.BackgroundTransparency = 0.2
	panel.BorderSizePixel = 0
	panel.Parent = gui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = panel

	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 10)
	padding.PaddingBottom = UDim.new(0, 10)
	padding.PaddingLeft = UDim.new(0, 12)
	padding.PaddingRight = UDim.new(0, 12)
	padding.Parent = panel

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 4)
	layout.Parent = panel

	local function makeRow(name: string, order: number, size: number, color: Color3): TextLabel
		local lbl = Instance.new("TextLabel")
		lbl.Name = name
		lbl.LayoutOrder = order
		lbl.Size = UDim2.new(1, 0, 0, size + 6)
		lbl.BackgroundTransparency = 1
		lbl.Font = Enum.Font.Code
		lbl.TextSize = size
		lbl.TextColor3 = color
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.Text = ""
		lbl.Parent = panel
		return lbl
	end

	local title = makeRow("Title", 1, 15, Color3.fromRGB(160, 210, 255))
	title.Text = "OPENKART TELEMETRY (120 Hz)"

	local speedLbl = makeRow("Speed", 2, 16, Color3.fromRGB(245, 245, 250))
	local slipLbl = makeRow("SlipAngle", 3, 15, Color3.fromRGB(220, 230, 240))
	local skidLbl = makeRow("SkidTier", 4, 15, Color3.fromRGB(235, 235, 240))
	local nitroLbl = makeRow("Nitro", 5, 15, Color3.fromRGB(130, 200, 255))
	local itemLbl = makeRow("Item", 6, 15, Color3.fromRGB(255, 225, 115))
	local matLbl = makeRow("Material", 7, 15, Color3.fromRGB(240, 225, 155))
	local airLbl = makeRow("Airborne", 8, 15, Color3.fromRGB(115, 240, 145))
	local camDiagLbl = makeRow("CamDiag", 9, 14, Color3.fromRGB(195, 220, 255))

	local netLbl = makeRow("Net", 10, 14, Color3.fromRGB(140, 235, 215))
	local netBufferLbl = makeRow("NetBuffer", 10, 14, Color3.fromRGB(140, 235, 215))
	local netInputLbl = makeRow("NetInput", 10, 14, Color3.fromRGB(140, 235, 215))

	local controlsLbl = makeRow("Controls", 11, 12, Color3.fromRGB(165, 172, 185))
	controlsLbl.Text = if IS_STUDIO
		then "Arrows/WASD: Drive | V/Shift: Drift | N: Nitro | Space: Fire | B: Look-Back | H: Horn | G: +3 Nitro | [/]: Cycle Item | R: Reset | F3: Debug | F8: Local"
		else "Arrows/WASD: Drive | V/Shift: Drift | N: Nitro | Space: Fire | B: Look-Back | H: Horn | Backspace/R: Reset | F3: Debug HUD"

	local switcherFrame: Frame? = nil
	if IS_STUDIO then
		local sf = Instance.new("Frame")
		sf.Name = "DebugItemSwitcher"
		sf.LayoutOrder = 12
		sf.Size = UDim2.new(1, 0, 0, 50)
		sf.BackgroundTransparency = 1
		sf.Parent = panel

		local grid = Instance.new("UIGridLayout")
		grid.CellSize = UDim2.fromOffset(72, 22)
		grid.CellPadding = UDim2.fromOffset(4, 4)
		grid.Parent = sf
		switcherFrame = sf
	end

	local creditLbl = makeRow("Attribution", 13, 11, Color3.fromRGB(125, 132, 145))
	creditLbl.Text = "Unofficial SuperTuxKart 1.5 port (GPLv3-or-later)"

	return {
		gui = gui,
		title = title,
		speed = speedLbl,
		slip = slipLbl,
		skid = skidLbl,
		nitro = nitroLbl,
		item = itemLbl,
		mat = matLbl,
		air = airLbl,
		camDiag = camDiagLbl,
		net = netLbl,
		netBuffer = netBufferLbl,
		netInput = netInputLbl,
		switcherFrame = switcherFrame,
	}
end

local function capturePose(state: KartSolver.KartState): SnapshotPose
	return {
		pos = { x = state.pos.x, y = state.pos.y, z = state.pos.z },
		rot = { w = state.rot.w, x = state.rot.x, y = state.rot.y, z = state.rot.z },
		visualSkidYaw = state.skid.visualRotation,
		hopHeight = state.skid.hopHeight,
		speedMps = state.speed,
		linVel = { x = state.linVel.x, y = state.linVel.y, z = state.linVel.z },
		nitroEnergy = state.nitro.energy,
	}
end

local hud = createDebugHud()
local hydrateKartRemote = if remotesFolder then remotesFolder:FindFirstChild("HydrateKart") :: RemoteFunction? else nil

local profile = KartTuning.buildProfileForKart("tux", "best")
local visuals = KartPresentation.create(localPlayer, profile, "tux")
local startReferee = RefereePresentation.newStartReferee()
local camState = CameraNormal.createState()

local localKartId = if localPlayer.UserId ~= 0 then localPlayer.UserId else 2
local activeTrack = TrackRegistry.get(
	if type(Workspace:GetAttribute("OpenKartActiveTrack")) == "string"
		then Workspace:GetAttribute("OpenKartActiveTrack") :: string
		else TrackRegistry.DEFAULT_TRACK_ID
)
local localItemWorld = ItemWorld.fromArenaSpec(activeTrack :: any, "NORMAL_RACE")
local localFlyableWorld = Flyable.createWorld()
local localTrackObjects = TrackObjectWorld.create(activeTrack.trackObjects, activeTrack.reversed, "NORMAL_RACE")
local localTrackTriggers = CheckTrigger.create(activeTrack.actionTriggers)
local trackObjectVisuals = TrackObjectPresenter.create()
AddonVisualEffects.start()
local trackSfxVisuals = TrackSfxPresenter.create()
local trackBillboardVisuals = BillboardPresenter.create()
TrackSfxPresenter.mount(trackSfxVisuals, activeTrack.sfxEmitters)
BillboardPresenter.mount(trackBillboardVisuals, activeTrack.billboards)
local itemVisuals = ItemPresentation.create()
local eggVisuals = EasterEggPresenter.create()
local flyableVisuals = FlyablePresentation.create()
local flyableHitFx = FlyableHitFx.create()
local latestRemoteKarts: { GreyboxProtocol.RemoteKartState } = {}
local lastLocalRank = 1 -- previous frame's local rank, read by the driver animation when the kart finishes
local remotePrediction = RemoteKartPrediction.new("best")
local remoteKartStates = remotePrediction.states
local remoteKartVisuals: { [string]: KartPresentation.VisualKart } = {}
local remoteKartProfiles: { [string]: KartTuning.KartProfile } = {}
local headlightCtrl = HeadlightState.createController()

local function applyHeadlightsToAllKarts()
	local on = HeadlightState.isEnabled(headlightCtrl)
	KartPresentation.setHeadlights(visuals, on)
	for _, rv in remoteKartVisuals do
		KartPresentation.setHeadlights(rv, on)
	end
end

HeadlightState.onTrackChanged(headlightCtrl, activeTrack.trackId, activeTrack.environment)
applyHeadlightsToAllKarts()
local kartEffects = KartEffects.create()
local remoteInterpBuffers: { [string]: RemoteInterp.Buffer } = {}
type RemoteHitTimer = {
	explosionSec: number,
	lastExplosionTicks: number,
	invulnSec: number,
	lastInvulnTicks: number,
}
local remoteHitTimers: { [string]: RemoteHitTimer } = {}

local function syncRemoteHitTimer(rk: GreyboxProtocol.RemoteKartState, dt: number): RemoteHitTimer
	local expTicks = rk.explosionTicks or 0
	local invTicks = rk.invulnerableTicks or 0
	local timer = remoteHitTimers[rk.id]
	if timer == nil then
		timer = {
			explosionSec = expTicks * FixedStep.FIXED_DT,
			lastExplosionTicks = expTicks,
			invulnSec = invTicks * FixedStep.FIXED_DT,
			lastInvulnTicks = invTicks,
		}
		remoteHitTimers[rk.id] = timer
		return timer
	end
	if expTicks <= 0 then
		timer.explosionSec = 0
	elseif
		expTicks > timer.lastExplosionTicks + 2
		or math.abs(timer.explosionSec - expTicks * FixedStep.FIXED_DT) > 0.15
	then
		timer.explosionSec = expTicks * FixedStep.FIXED_DT
	else
		timer.explosionSec = math.max(0, timer.explosionSec - math.max(0, dt))
	end
	timer.lastExplosionTicks = expTicks

	if invTicks <= 0 then
		timer.invulnSec = 0
	elseif invTicks > timer.lastInvulnTicks + 2 or math.abs(timer.invulnSec - invTicks * FixedStep.FIXED_DT) > 0.15 then
		timer.invulnSec = invTicks * FixedStep.FIXED_DT
	else
		timer.invulnSec = math.max(0, timer.invulnSec - math.max(0, dt))
	end
	timer.lastInvulnTicks = invTicks
	return timer
end
local sfxPlayer = SfxPlayer.create()
MusicPlayer.start(sfxPlayer) -- title music from the first frame: the session starts in the menu
-- False from match teardown until the next race state exists, so stale state never drives race audio.
local matchAudioReady = true
-- False until a server snapshot lands on that state: a fresh one still reads as the track intro, so
-- a player joining mid-race would otherwise hear it.
local raceStateSynced = false
local localAudioTracker = SfxEvents.createTracker()
local localHornTracker = SfxEvents.createHornTracker()
local remoteAudioTrackers: { [string]: SfxEvents.AudioTracker } = {}
SfxPlayer.prepareKartHorn(sfxPlayer, "local", visuals.model.PrimaryPart or visuals.staticParts[1].part, true)

local localStepper = FixedStep.new()
local localState = KartSolver.createState(profile, activeTrack.startPos, activeTrack.startYawRad)
local initProgress =
	CheckManager.initKartProgress(activeTrack.checkpoints, activeTrack.startPos, activeTrack.startYawRad)
localState.race.lap = initProgress.lap
localState.race.nextCheckpoint = initProgress.nextCheckpoint
local localRaceTick = 0
local localDelayFinishStartTick = -1
local localTotalLaps = KartTuning.race.DEFAULT_LAPS
local localProgress = AIController.createState(activeTrack.drivelineQuadCenters, localState.pos)
local prevPose = capturePose(localState)
local currPose = capturePose(localState)

local cachedWorldQuery: KartSolver.WorldQuery? = nil
local function resolveWorldQuery(): KartSolver.WorldQuery?
	if cachedWorldQuery ~= nil then
		return cachedWorldQuery
	end
	local activeModel = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	local arena = if activeModel then activeModel else Workspace:FindFirstChild(GreyboxProtocol.ARENA_NAME)
	local surfaces = if arena then arena:FindFirstChild("Surfaces") else nil
	if surfaces then
		cachedWorldQuery = TrackObjectWorld.wrapQuery(RobloxWorldQuery.create(surfaces), function()
			return localTrackObjects
		end)
	end
	return cachedWorldQuery
end

local localOnlyMode = false

if IS_STUDIO and hud.switcherFrame then
	local debugItemRemote = remotesFolder:FindFirstChild("OpenKartDebugGrantItem")
	local allItems = {
		ItemTuning.POWERUP_BUBBLEGUM,
		ItemTuning.POWERUP_CAKE,
		ItemTuning.POWERUP_BOWLING,
		ItemTuning.POWERUP_ZIPPER,
		ItemTuning.POWERUP_PLUNGER,
		ItemTuning.POWERUP_SWITCH,
		ItemTuning.POWERUP_SWATTER,
		ItemTuning.POWERUP_RUBBERBALL,
		ItemTuning.POWERUP_PARACHUTE,
		ItemTuning.POWERUP_ANVIL,
	}
	local debugItemIdx = 1
	local function grantDebugItem(itemType: number)
		local count = if itemType == ItemTuning.POWERUP_CAKE or itemType == ItemTuning.POWERUP_BOWLING then 3 else 1
		if localOnlyMode then
			localState.heldPowerup = itemType
			localState.heldPowerupCount = count
		elseif debugItemRemote and debugItemRemote:IsA("RemoteEvent") then
			(debugItemRemote :: RemoteEvent):FireServer(itemType, count)
		end
	end
	for _, itemType in allItems do
		local btn = Instance.new("TextButton")
		btn.Name = "ItemBtn_" .. tostring(itemType)
		btn.BackgroundColor3 = Color3.fromRGB(35, 42, 58)
		btn.TextColor3 = Color3.fromRGB(240, 240, 245)
		btn.Font = Enum.Font.Code
		btn.TextSize = 11
		btn.Text = string.sub(ItemTuning.POWERUP_NAMES[itemType] or "?", 1, 8)
		btn.Parent = hud.switcherFrame
		btn.Activated:Connect(function()
			grantDebugItem(itemType)
		end)
	end
	local switchTrackRemote = remotesFolder:FindFirstChild("OpenKartSwitchTrack")
	if switchTrackRemote and switchTrackRemote:IsA("RemoteEvent") then
		local trackBtn = Instance.new("TextButton")
		trackBtn.Name = "TrackSwitchBtn"
		trackBtn.BackgroundColor3 = Color3.fromRGB(48, 72, 54)
		trackBtn.TextColor3 = Color3.fromRGB(240, 244, 250)
		trackBtn.Font = Enum.Font.Code
		trackBtn.TextSize = 11
		trackBtn.Text = "Arena"
		trackBtn.Parent = hud.switcherFrame
		trackBtn.Activated:Connect(function()
			local nextId = if activeTrack.trackId == "sandtrack" then "openkart_arena" else "sandtrack"
			trackBtn.Text = if nextId == "sandtrack" then "Arena" else "Sandtrk"
			(switchTrackRemote :: RemoteEvent):FireServer(nextId)
		end)
	end
	UserInputService.InputBegan:Connect(function(inputObj: InputObject, gameProcessed: boolean)
		if gameProcessed then
			return
		end
		if inputObj.KeyCode == Enum.KeyCode.RightBracket then
			debugItemIdx = (debugItemIdx % #allItems) + 1
			grantDebugItem(allItems[debugItemIdx])
		elseif inputObj.KeyCode == Enum.KeyCode.LeftBracket then
			debugItemIdx = ((debugItemIdx - 2) % #allItems) + 1
			grantDebugItem(allItems[debugItemIdx])
		end
	end)
end
local inputSeq = 0
local lastReceivedServerTick = 0
local lastAppliedServerTick = 0
local lastResetSeq = 0
-- Live join: a new kart hovers above its start for 3 s (kart.cpp:L1427-L1440). The server and this prediction
-- apply the same hold after each kart step, so a replay matches.
local liveJoin: { hold: LiveJoinHold.Hold?, pendingUntil: number? } = { hold = nil, pendingUntil = nil }
local function applyLiveJoinHold()
	local hold = liveJoin.hold
	if hold ~= nil and not LiveJoinHold.apply(hold, localState, localState.race.raceTick) then
		liveJoin.hold = nil
	end
end
local pendingSnapshot: TelemetryPacket? = nil
local reconciler = CorrectionSpring.new()
local skidSmoothing = SkidVisualSmoothing.new()
local wrongWayState = RaceHudMath.createWrongWayState()
local ghostReplay = GhostReplayClient.new()
local ghostLoadedForSeq = -1
-- Camera CFrame written last frame, to detect other writers (Studio trace)
local lastCamCFrame: CFrame? = nil
-- Camera ownership watchdog (CameraGuard): the render step that last wrote a pose, and the last spectated pose.
local cameraFrameId = 0
local cameraWrittenFrame = -1
local resetNoticeText = ""
local resetNoticeExpirySec = 0.0
local lastCorrectionErrMeters = 0.0
local lastReplayedTicks = 0
local inputHistory: { InputHistoryEntry } = {}

local function reloadOrientedTrack(overrideTrackId: string?, overrideReverse: boolean?)
	local rawId = Workspace:GetAttribute("OpenKartActiveTrack")
	local revAttr = Workspace:GetAttribute("OpenKartActiveTrackReverse")
	local trackId = if type(overrideTrackId) == "string"
		then overrideTrackId
		elseif type(rawId) == "string" then rawId
		else TrackRegistry.DEFAULT_TRACK_ID
	local isReverse = if overrideReverse ~= nil
		then overrideReverse
		else (revAttr == true) or (ClientSessionState.get().config.reverse == true)
	activeTrack = TrackRegistry.getOriented(trackId, isReverse)
	ItemEffectState.setActiveCannons(activeTrack.cannons)
	SurfaceMaterials.setActive(trackId)
	if TrackEnvironment.getActiveTrackId() ~= trackId then
		TrackEnvironment.apply(trackId)
	end
	HeadlightState.onTrackChanged(headlightCtrl, trackId, activeTrack.environment)
	applyHeadlightsToAllKarts()
	cachedWorldQuery = nil
	local dropModel = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	localItemWorld = ItemWorld.forMatch(
		activeTrack :: any,
		ClientSessionState.get().config.raceType or "NORMAL_RACE",
		-- CTF items drop onto this track's floor, never onto the one still being replaced
		if dropModel and dropModel:GetAttribute("TrackId") == activeTrack.trackId then resolveWorldQuery() else nil
	)
	localFlyableWorld = Flyable.createWorld()
	localTrackObjects = TrackObjectWorld.create(
		activeTrack.trackObjects,
		activeTrack.reversed,
		ClientSessionState.get().config.raceType
	)
	localTrackTriggers = CheckTrigger.create(activeTrack.actionTriggers)
	TrackObjectPresenter.reset(trackObjectVisuals)
	TrackSfxPresenter.mount(trackSfxVisuals, activeTrack.sfxEmitters)
	BillboardPresenter.mount(trackBillboardVisuals, activeTrack.billboards)
	localState = KartSolver.createState(profile, activeTrack.startPos, activeTrack.startYawRad)
	local p = CheckManager.initKartProgress(activeTrack.checkpoints, activeTrack.startPos, activeTrack.startYawRad)
	localState.race.lap = p.lap
	localState.race.nextCheckpoint = p.nextCheckpoint
	localRaceTick = 0
	localDelayFinishStartTick = -1
	localProgress = AIController.createState(activeTrack.drivelineQuadCenters, localState.pos)
	table.clear(inputHistory)
	CorrectionSpring.reset(reconciler)
	SkidVisualSmoothing.reset(skidSmoothing)
	RaceHudMath.resetWrongWayState(wrongWayState)
	CameraNormal.reset(camState)
	SettingsApplier.applyTrackDetail(ClientSettingsState.get().graphics.geometryDetail)
	prevPose = capturePose(localState)
	currPose = capturePose(localState)
end

Workspace:GetAttributeChangedSignal("OpenKartActiveTrack"):Connect(reloadOrientedTrack)
Workspace:GetAttributeChangedSignal("OpenKartActiveTrackReverse"):Connect(reloadOrientedTrack)

-- One-shot requests (fire taps, rescue, nitro grant) wait in `inputLatch` for the next simulated tick, so a frame that
-- runs no tick cannot swallow them. Epoch/rewind drive the reconcile gate.
local inputLatch = InputLatch.new()
local netGate = { epoch = -1, lastRewindAt = 0.0, why = "-", budget = RewindGate.newBudget() }
local inputMapper: any = nil
local touchControls: TouchControls.Controller? = nil
local function triggerPauseMenu()
	if ClientSessionState.get().phase ~= "RACING" then
		return
	end
	HudState.requestPause()
end

-- Follow the Leader: an eliminated kart leaves the world (follow_the_leader.cpp:L155). The server stops simulating
-- it, so the local kart is hidden and driving input is switched off.
local localEliminated = false
local localModelParent: Instance? = nil
local function applyLocalElimination()
	local eliminated = ClientModeState.isEliminated(tostring(localKartId))
	if eliminated == localEliminated then
		return
	end
	localEliminated = eliminated
	if eliminated then
		localModelParent = visuals.model.Parent
		visuals.model.Parent = nil
	elseif localModelParent ~= nil then
		visuals.model.Parent = localModelParent
	end
	if inputMapper ~= nil then
		inputMapper.setSuppressed(eliminated or HudState.get().isPaused or ClientSessionState.get().phase ~= "RACING")
	end
end
ClientModeState.init()
ClientModeState.subscribe(applyLocalElimination)

HudState.onPausedChanged(function(paused: boolean)
	if inputMapper ~= nil then
		inputMapper.setSuppressed(paused or localEliminated or ClientSessionState.get().phase ~= "RACING")
	end
	if touchControls ~= nil then
		touchControls.setPaused(paused)
	end
end)

local touch = TouchControls.create({
	onPause = triggerPauseMenu,
})
touchControls = touch
inputMapper = InputMapper.createLive({
	vr = {
		isActive = VRSession.isInputActive,
		map = VRSession.map,
		isFireButton = VRInput.isFireButton,
		isRescueButton = VRInput.isRescueButton,
		usesMenuHoldRecenter = VRSession.usesMenuHoldRecenter,
		recenterHoldSeconds = VRInput.RECENTER_HOLD_SECONDS,
	},
	isStudio = IS_STUDIO,
	getTouchState = touch.getState,
	onPause = triggerPauseMenu,
	onToggleBallCam = function()
		BallCamState.toggle()
	end,
	onToggleDebugHud = function()
		hud.gui.Enabled = not hud.gui.Enabled
	end,
	onToggleLocalMode = function()
		localOnlyMode = not localOnlyMode
		lastCorrectionErrMeters = 0.0
		lastReplayedTicks = 0
		pendingSnapshot = nil
		CorrectionSpring.reset(reconciler)
		SkidVisualSmoothing.reset(skidSmoothing)
		table.clear(inputHistory)
	end,
})

local function sampleInput(): (KartSolver.KartInput, boolean, boolean, boolean, number, number?, number)
	if ArtistDebugClient.isFreeFlyEngaged() then
		-- Artist Debug free-fly camera (solo only): W A S D / Q / E move the camera, not the kart
		local idle: KartSolver.KartInput =
			{ accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
		return idle, false, false, false, 0, nil, 0
	end
	return inputMapper.sample()
end

local activeCameraPreset: SettingsSchema.CameraPreset = "Standard"
local sessionCommandRemote = remotesFolder:WaitForChild("SessionCommand", 10) :: RemoteEvent?
local sessionStateRemote = remotesFolder:WaitForChild("SessionState", 10) :: RemoteEvent?
local clientAssetsLoadedRemote =
	remotesFolder:WaitForChild(GreyboxProtocol.CLIENT_ASSETS_LOADED_REMOTE, 10) :: RemoteEvent?

AssetPreloader.warmupSharedAssetsAsync()
local localP2InputRemote = remotesFolder:WaitForChild("LocalP2Input", 10) :: RemoteEvent?
local fastestLapRemote = remotesFolder:WaitForChild("FastestLap", 10) :: RemoteEvent?
local hornRemote = remotesFolder:WaitForChild(GreyboxProtocol.HORN_REMOTE, 10) :: RemoteEvent?
-- VR: cockpit camera, controller input and the replicated upper-body pose (docs/divergences.md "VR support").
VRSession.init(
	ClientSettingsState.get,
	remotesFolder:WaitForChild(GreyboxProtocol.VR_POSE_REMOTE, 10) :: UnreliableRemoteEvent?
)
local lastP2SentTime = 0.0
if hornRemote then
	hornRemote.OnClientEvent:Connect(function(kartKey: any)
		if type(kartKey) ~= "string" or not matchAudioReady then
			return
		end
		if kartKey == tostring(localPlayer.UserId) then
			return
		end
		local rv = remoteKartVisuals[kartKey]
		if rv ~= nil then
			local remotePart = rv.model.PrimaryPart or (rv.staticParts[1] and rv.staticParts[1].part)
			SfxPlayer.playHorn(sfxPlayer, kartKey, remotePart, false)
		end
	end)
end
local trackObjectsRemote = remotesFolder:WaitForChild("TrackObjects", 10) :: RemoteEvent?
if trackObjectsRemote then
	trackObjectsRemote.OnClientEvent:Connect(function(entries: any)
		if type(entries) == "table" then
			TrackObjectWorld.applySync(localTrackObjects, entries)
		end
	end)
end

if fastestLapRemote then
	fastestLapRemote.OnClientEvent:Connect(function(payload: any)
		if type(payload) == "table" and type(payload.timeTicks) == "number" and payload.timeTicks > 0 then
			HudState.setFastestLap({
				kartId = tonumber(payload.kartId) or 0,
				holderName = tostring(payload.holderName or ""),
				timeTicks = payload.timeTicks,
				receivedAtSec = os.clock(),
			})
		end
	end)
end

ClientSettingsState.subscribe(function(settings)
	inputMapper.setBindings(settings.input)
	touch.setMode(settings.input.touch.controls)
	SfxPlayer.applyAudioSettings(sfxPlayer, settings.audio)
	MusicPlayer.applyAudioSettings(settings.audio)
	activeCameraPreset = settings.ui.cameraPreset
	KartPresentation.applySkinVariant(visuals, settings.ui.skinVariant)
	local allVisuals: { [string]: any } = { ["local"] = visuals }
	for id, rv in remoteKartVisuals do
		allVisuals[id] = rv
	end
	SettingsApplier.applyGraphicsToWorkspace(settings, allVisuals, KartPresentation)
	-- Roblox renders at most 31 Highlights; kart outlines share that budget with item glow
	ItemPresentation.setGlowBudget(
		itemVisuals,
		if not settings.graphics.glow then 0 elseif settings.graphics.kartHighlight then 10 else 24
	)
end)
ClientSettingsState.loadFromServerAsync()

local function teardownClientMatch(destroyLocalVisuals: boolean)
	matchAudioReady = false
	raceStateSynced = false
	-- A new race starts at tick 0; a stale tick would skip its track intro before the first snapshot
	localRaceTick = 0
	localDelayFinishStartTick = -1
	touch.reset() -- leaving or rebuilding a race must not carry held touches over
	KartEffects.reset(kartEffects)
	if destroyLocalVisuals and visuals.model then
		KartPresentation.destroy(visuals)
	elseif visuals.model then
		KartPresentation.applyTeamColor(visuals, nil)
		KartPresentation.reset(visuals)
		visuals.model.Parent = nil
	end
	RefereePresentation.hideStartReferee(startReferee)
	for _, rv in remoteKartVisuals do
		KartPresentation.destroy(rv)
	end
	table.clear(remoteKartVisuals)
	table.clear(remoteKartProfiles)
	table.clear(remoteInterpBuffers)
	table.clear(remoteHitTimers)
	ClientNet.clearRemotes()
	RemoteKartPrediction.clear(remotePrediction)
	table.clear(latestRemoteKarts)
	local kartsFolder = Workspace:FindFirstChild(GreyboxProtocol.LOCAL_KARTS_FOLDER)
	if kartsFolder then
		for _, child in kartsFolder:GetChildren() do
			if destroyLocalVisuals or child ~= visuals.model then
				child:Destroy()
			end
		end
	end
	FlyablePresentation.clear(flyableVisuals)
	FlyableHitFx.clear(flyableHitFx)
	ClientArenaBall.clear()
	HudState.setBasketballs({})
	ItemPresentation.clear(itemVisuals)
	EasterEggPresenter.clear(eggVisuals)
	localFlyableWorld = Flyable.createWorld()
	localTrackObjects = TrackObjectWorld.create(
		activeTrack.trackObjects,
		activeTrack.reversed,
		ClientSessionState.get().config.raceType
	)
	localTrackTriggers = CheckTrigger.create(activeTrack.actionTriggers)
	TrackObjectPresenter.reset(trackObjectVisuals)
	TrackSfxPresenter.mount(trackSfxVisuals, activeTrack.sfxEmitters)
	BillboardPresenter.mount(trackBillboardVisuals, activeTrack.billboards)
	SfxPlayer.clearMatchSounds(sfxPlayer)
	for _, child in game:GetService("SoundService"):GetChildren() do
		if
			child:IsA("Sound")
			and (string.sub(child.Name, 1, 8) == "OneShot_" or string.sub(child.Name, 1, 5) == "Loop_")
		then
			child:Destroy()
		end
	end
	SfxEvents.resetTracker(localAudioTracker)
	SfxEvents.resetHornTracker(localHornTracker)
	table.clear(remoteAudioTrackers)
	table.clear(inputHistory)
	pendingSnapshot = nil
	lastAppliedServerTick = 0
	lastReceivedServerTick = 0
	liveJoin.hold = nil
	liveJoin.pendingUntil = nil
	ClientNet.reset()
	CameraNormal.reset(camState)
	CorrectionSpring.reset(reconciler)
	SkidVisualSmoothing.reset(skidSmoothing)
	RaceHudMath.resetWrongWayState(wrongWayState)
	lastCamCFrame = nil
	HudState.setPaused(false)
	HudState.setFastestLap(nil)
end

local activeLoadSeq = 0
local preparedForLoadSeq = -1

local function prepareMatchWorldForRace(cfg: any)
	-- Keep input/render suppressed while hydrating and rebuilding models (prevents re-entrant yield/Parent-locked errors)
	inputMapper.setSuppressed(true)
	teardownClientMatch(true)
	reloadOrientedTrack(
		if cfg and type(cfg.trackId) == "string" then cfg.trackId else nil,
		if cfg then cfg.reverse == true else nil
	)
	ClientArenaBall.initForTrack(activeTrack.trackId, if cfg then cfg.raceType else nil)
	local dropModel = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	localItemWorld = ItemWorld.forMatch(
		activeTrack :: any,
		if cfg and cfg.raceType then cfg.raceType else "NORMAL_RACE",
		if dropModel and dropModel:GetAttribute("TrackId") == activeTrack.trackId then resolveWorldQuery() else nil
	)
	localTotalLaps = if cfg and type(cfg.laps) == "number" then cfg.laps else KartTuning.race.DEFAULT_LAPS
	local selectedKartId = if cfg and type(cfg.kartId) == "string" then cfg.kartId else "tux"
	local selectedDiff = if cfg and cfg.difficulty then cfg.difficulty else "intermediate"
	local assetsFolder = ReplicatedStorage:FindFirstChild("Assets")
	local kartsFolder = if assetsFolder then assetsFolder:FindFirstChild("Karts") else nil
	local existingTemplate = if kartsFolder then kartsFolder:FindFirstChild(selectedKartId) else nil
	local hasMesh = false
	if existingTemplate then
		for _, d in existingTemplate:GetDescendants() do
			if d:IsA("MeshPart") then
				hasMesh = true
				break
			end
		end
	end
	if not hasMesh and hydrateKartRemote then
		pcall(function()
			hydrateKartRemote:InvokeServer(selectedKartId)
		end)
	end
	profile = KartTuning.buildProfileForKart(selectedKartId, selectedDiff)
	remotePrediction.difficulty = selectedDiff
	SfxPlayer.applyAudioSettings(sfxPlayer, ClientSettingsState.get().audio)
	visuals =
		KartPresentation.create(localPlayer, profile, selectedKartId, nil, ClientSettingsState.get().ui.skinVariant)
	KartPresentation.applyVisualSettings(visuals, ClientSettingsState.get().graphics)
	KartPresentation.setHeadlights(visuals, HeadlightState.isEnabled(headlightCtrl))
	SfxPlayer.prepareKartHorn(sfxPlayer, "local", visuals.model.PrimaryPart or visuals.staticParts[1].part, true)
	visuals.model.Parent = Workspace
	localState = KartSolver.createState(profile, activeTrack.startPos, activeTrack.startYawRad)
	local defPowerup, defCount =
		ItemTuning.getDefaultCollectibles(if cfg then cfg.raceType else "NORMAL_RACE", localTotalLaps)
	if defCount > 0 then
		KartSolver.setPowerup(localState, defPowerup, defCount)
	end
	localProgress = AIController.createState(activeTrack.drivelineQuadCenters, localState.pos)
	RaceHudMath.resetWrongWayState(wrongWayState)
	prevPose = capturePose(localState)
	currPose = capturePose(localState)
	SfxEvents.resetTracker(localAudioTracker)
	SfxEvents.resetHornTracker(localHornTracker)
	matchAudioReady = true
	raceStateSynced = false
end

SpectateController.init(
	remotesFolder:WaitForChild("LobbyCommand", 10) :: RemoteEvent?,
	remotesFolder:WaitForChild("LobbyState", 10) :: RemoteEvent?
)

if sessionStateRemote then
	sessionStateRemote.OnClientEvent:Connect(function(payload: any)
		if type(payload) ~= "table" then
			return
		end
		local phase = if payload.phase == "RACING"
			then "RACING"
			elseif payload.phase == "LOADING" then "LOADING"
			elseif payload.phase == "LOBBY" then "LOBBY"
			else "MENU"
		local cfg = payload.config
		local loadSeq = if type(payload.loadSeq) == "number" then payload.loadSeq else 0

		if phase == "LOADING" then
			activeLoadSeq = loadSeq
			localPlayer:SetAttribute("OpenKartSessionPhase", "LOADING")
			local trackId = if cfg and type(cfg.trackId) == "string"
				then cfg.trackId
				else TrackRegistry.DEFAULT_TRACK_ID
			LoadingScreen.show(trackId, payload.matchKarts)
			ClientSessionState.set({
				phase = "LOADING",
				config = cfg,
				localP2Active = payload.localP2Active == true,
				inLobbySession = payload.inLobbySession == true,
				hostUserId = if type(payload.hostUserId) == "number" then payload.hostUserId else nil,
				isReservedServer = payload.isReservedServer == true,
				spectator = payload.spectator == true,
			})
			prepareMatchWorldForRace(cfg)
			preparedForLoadSeq = loadSeq
			ghostReplay:loadForSession(cfg, activeTrack)
			ghostLoadedForSeq = loadSeq
			local trackDisplayName = LoadingScreen.getTrackInfo(trackId)
			task.spawn(function()
				local res = AssetPreloader.preloadForRace(
					trackId,
					trackDisplayName,
					function(_loaded: number, _total: number, frac: number, statusText: string)
						if activeLoadSeq == loadSeq and ClientSessionState.get().phase == "LOADING" then
							LoadingScreen.setProgress(frac, statusText)
						end
					end,
					RaceLoadState.DEFAULT_PRELOAD_TIMEOUT_SEC,
					function()
						return activeLoadSeq ~= loadSeq or ClientSessionState.get().phase ~= "LOADING"
					end,
					LoadingScreen.getPreloadImages()
				)
				if not res.cancelled and activeLoadSeq == loadSeq and ClientSessionState.get().phase == "LOADING" then
					local loadingGui = localPlayer:FindFirstChild("PlayerGui")
						and localPlayer.PlayerGui:FindFirstChild("OpenKartLoadingGui")
					if loadingGui then
						loadingGui:SetAttribute("CachedAssetCount", AssetPreloader.getCachedCount())
						loadingGui:SetAttribute("LastTotalAssets", res.totalCount)
						loadingGui:SetAttribute("LastLoadedAssets", res.loadedCount)
						loadingGui:SetAttribute("LastPreloadSec", res.elapsedSec)
					end
					if clientAssetsLoadedRemote then
						clientAssetsLoadedRemote:FireServer(loadSeq)
					end
				end
			end)
		elseif phase == "RACING" then
			localPlayer:SetAttribute("OpenKartSessionPhase", "RACING")
			MusicPlayer.setSession("RACING")
			if preparedForLoadSeq ~= loadSeq then
				prepareMatchWorldForRace(cfg)
				preparedForLoadSeq = loadSeq
			else
				SfxEvents.resetTracker(localAudioTracker)
				SfxEvents.resetHornTracker(localHornTracker)
				matchAudioReady = true
				raceStateSynced = false
			end
			local wasSpectator = ClientSessionState.get().spectator == true
			local isSpectator = payload.spectator == true
			local hoverUntil = if type(payload.liveJoinUntilTick) == "number" then payload.liveJoinUntilTick else nil
			ClientSessionState.set({
				phase = "RACING",
				config = cfg,
				localP2Active = payload.localP2Active == true,
				inLobbySession = payload.inLobbySession == true,
				hostUserId = if type(payload.hostUserId) == "number" then payload.hostUserId else nil,
				isReservedServer = payload.isReservedServer == true,
				spectator = isSpectator,
				liveJoinUntilTick = hoverUntil,
			})
			SpectateController.onSessionState(payload)
			if isSpectator then
				-- A spectator owns no kart: the local one stays hidden and takes no input.
				visuals.model.Parent = nil
			elseif wasSpectator then
				-- Live join: the local kart takes over; the first snapshot places it (reset path) and starts the hover.
				visuals.model.Parent = Workspace
				lastResetSeq = 0
				raceStateSynced = false
				pendingSnapshot = nil
				table.clear(inputHistory)
				liveJoin.hold = nil
				liveJoin.pendingUntil = hoverUntil
				CameraNormal.reset(camState)
				CorrectionSpring.reset(reconciler)
			end
			if ghostLoadedForSeq ~= loadSeq then
				ghostReplay:loadForSession(cfg, activeTrack)
				ghostLoadedForSeq = loadSeq
			end
			inputMapper.setLocalTwoPlayer(cfg ~= nil and cfg.playMode == "LOCAL_2P")
			inputMapper.setSuppressed(isSpectator)
			LoadingScreen.hide()
		else
			activeLoadSeq += 1
			preparedForLoadSeq = -1
			SpectateController.onSessionState(payload)
			localPlayer:SetAttribute("OpenKartSessionPhase", phase)
			LoadingScreen.hideImmediate()
			MusicPlayer.setSession(phase :: any)
			ClientSessionState.set({
				phase = phase :: any,
				config = cfg,
				localP2Active = payload.localP2Active == true,
				inLobbySession = payload.inLobbySession == true,
				hostUserId = if type(payload.hostUserId) == "number" then payload.hostUserId else nil,
				isReservedServer = payload.isReservedServer == true,
			})
			inputMapper.setSuppressed(true)
			if ghostLoadedForSeq ~= loadSeq then
				ghostReplay:loadForSession(cfg, activeTrack)
				ghostLoadedForSeq = loadSeq
			end
			inputMapper.setLocalTwoPlayer(cfg ~= nil and cfg.playMode == "LOCAL_2P")
			ClientModeState.clear()
			ghostReplay:clear()
			ghostLoadedForSeq = -1
			teardownClientMatch(false)
			HudState.get().ready = false
		end
	end)
end

if sessionCommandRemote then
	sessionCommandRemote:FireServer("REQUEST_STATE")
end
inputMapper.setSuppressed(ClientSessionState.get().phase ~= "RACING")
if ClientSessionState.get().phase ~= "RACING" then
	visuals.model.Parent = nil
end

telemetryRemote.OnClientEvent:Connect(function(rawPayload: any, rawNotice: any)
	if localOnlyMode then
		return
	end
	local snapshot = ClientNet.onPacket(rawPayload, rawNotice, Workspace:GetServerTimeNow())
	if snapshot == nil then
		return
	end
	-- UnreliableRemoteEvent can deliver packets out of order; discard stale ticks immediately
	if snapshot.tick <= lastReceivedServerTick then
		return
	end
	lastReceivedServerTick = snapshot.tick
	pendingSnapshot = snapshot
end)

local function formatKartDisplayName(kartId: string?): string
	local k = kartId or "tux"
	return string.upper(string.sub(k, 1, 1)) .. string.sub(k, 2)
end

-- A snapshot entry's position never changes, so its driveline search runs once, not twice per
-- replayed tick (long replay frames judder at high frame rates on a published server).
local remoteLapDistances: { [any]: { track: any, distance: number, lapLength: number } } = setmetatable(
	{},
	{ __mode = "k" }
) :: any
local function remoteLapDistance(rk: GreyboxProtocol.RemoteKartState): number
	local cached = remoteLapDistances[rk]
	if cached == nil or cached.track ~= activeTrack then
		local pos = { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] }
		local _, distance, lapLength = AIController.computeTrackProgress(pos, activeTrack.drivelineQuadCenters)
		cached = { track = activeTrack, distance = distance, lapLength = lapLength }
		remoteLapDistances[rk] = cached
	end
	local c = cached :: { track: any, distance: number, lapLength: number }
	-- lap -1: still behind the start line (linear_world.hpp:L113). Required here: the script is at its local limit.
	local LapDistance = require(Shared.race.LapDistance)
	return LapDistance.signed(c.distance, c.lapLength, (rk.lap or -1) >= 0)
end

local function buildClientStandingsAndProxies(): ({ Standings.StandingsEntry }, number, { Flyable.KartProxy })
	local localName = localPlayer.Name
	local localTel = KartSolver.getTelemetry(localState)
	local entries: { Standings.StandingsEntry } = {
		{
			id = "local",
			kartId = profile.kartId,
			displayName = localName,
			lap = localState.race.lap,
			checkpoint = CheckManager.getMonotonicCheckpoint(
				localState.race.lap,
				localState.race.nextCheckpoint,
				activeTrack.checkpoints
			),
			distance = localProgress.lapDistance,
			initialPosition = 2,
			finished = localState.race.raceFinished,
			finishTime = if localState.race.raceFinished and localState.race.finishTick >= 0
				then RaceState.getRaceElapsedSec(localState.race.finishTick)
				else nil,
			bestLapTicks = localState.race.bestLapTicks,
			lapStartTick = localState.race.lapStartTick,
			heldPowerup = localState.heldPowerup,
			heldPowerupCount = localState.heldPowerupCount,
			attachmentType = localState.attachmentType,
			plungerTicks = localState.itemEffect.plungerFaceTicks,
			isSquashed = localTel.isSquashed,
			rescueTicks = localState.rescueTicks,
			explosionTicks = if localTel.effectType == ItemEffectState.EFFECT_EXPLOSION
				then localTel.effectTicksRemaining
				else 0,
		},
	}
	for idx, rk in latestRemoteKarts do
		local rDist = remoteLapDistance(rk)
		local rLap = rk.lap or -1
		local rNextChk = rk.nextCheckpoint or 0
		local rFin = rk.raceFinished == true
		local rFinTick = rk.finishTick or -1
		local remotePlayer = Players:GetPlayerByUserId(tonumber(rk.id) or -1)
		local rName = if rk.id == "local_p2"
			then "Player 2"
			elseif
				rk.id == "dummy"
				or string.sub(rk.id, 1, 3) == "ai_"
				or string.sub(rk.id, 1, 6) == "Dummy_"
			then formatKartDisplayName(rk.kartId)
			elseif remotePlayer ~= nil then remotePlayer.Name
			else rk.id
		table.insert(entries, {
			id = rk.id,
			kartId = rk.kartId,
			displayName = rName,
			lap = rLap,
			checkpoint = CheckManager.getMonotonicCheckpoint(rLap, rNextChk, activeTrack.checkpoints),
			distance = rDist,
			initialPosition = idx,
			finished = rFin,
			finishTime = if rFin and rFinTick >= 0 then RaceState.getRaceElapsedSec(rFinTick) else nil,
			bestLapTicks = rk.bestLapTicks,
			lapStartTick = rk.lapStartTick,
			heldPowerup = rk.heldPowerup or 0,
			heldPowerupCount = rk.heldPowerupCount or 0,
			attachmentType = rk.attachmentType,
			plungerTicks = rk.plungerFaceTicks,
			isSquashed = rk.isSquashed == true,
			rescueTicks = rk.rescueTicks or 0,
			explosionTicks = if (rk.explosionTicks or 0) <= 0
				then 0
				elseif
					remoteHitTimers[rk.id] ~= nil
					and remoteHitTimers[rk.id].explosionSec > 0
					and (rk.explosionTicks or 0) <= remoteHitTimers[rk.id].lastExplosionTicks + 2
				then math.round(remoteHitTimers[rk.id].explosionSec / FixedStep.FIXED_DT)
				else (rk.explosionTicks or 0),
		})
	end
	local myRank = Standings.getRankForId(entries, "local")
	local modeSnapForTeams = ClientModeState.get()
	local arenaSnapForTeams = if modeSnapForTeams ~= nil then modeSnapForTeams.arena else nil
	local phaseForTeams = ClientSessionState.get().phase
	localState.team = TeamColorState.resolve(phaseForTeams, arenaSnapForTeams, tostring(localKartId))
	local proxies: { Flyable.KartProxy } = {
		KartSolver.makeFlyableProxy(localKartId, localState, myRank, "best"),
	}
	for idx, rk in latestRemoteKarts do
		local numericId = GreyboxProtocol.resolveNumericKartId(rk.id, idx)
		local rTeam = TeamColorState.resolve(phaseForTeams, arenaSnapForTeams, rk.id)
		local rs = remoteKartStates[rk.id]
		if rs ~= nil then
			rs.team = rTeam
			table.insert(proxies, KartSolver.makeFlyableProxy(numericId, rs, rk.rank, "best"))
		else
			local fbProf = KartTuning.buildProfileForKart(rk.kartId or "tux", "best")
			table.insert(proxies, {
				id = numericId,
				team = rTeam,
				pos = { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] },
				prevPos = { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] },
				rot = { w = rk.rot[1], x = rk.rot[2], y = rk.rot[3], z = rk.rot[4] },
				linVel = { x = 0, y = 0, z = rk.speed },
				speed = rk.speed,
				width = fbProf.width,
				height = fbProf.collisionHeight,
				length = fbProf.length,
				explosionRadius = fbProf.explosionRadius,
				rank = rk.rank,
				baseMaxSpeed = fbProf.maxSpeed,
				isInvulnerable = (rk.invulnerableTicks or 0) > 0,
				isInAnimation = rk.isExploding == true or rk.isCannon == true or (rk.rescueTicks or 0) > 0,
				isShielded = (rk.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD),
				hasBomb = (rk.attachmentType == ItemTuning.ATTACHMENT_BOMB),
				onExplode = function() end,
				onSquash = function() end,
				onShieldHit = function() end,
				onPlungerFace = function() end,
				onRubberBandPull = function() end,
			})
		end
	end
	return entries, myRank, proxies
end

local function toVec3(v: Vector3): Math3D.Vec3
	return { x = v.X, y = v.Y, z = v.Z }
end

local function signedYawAngleDeg(fromDir: Vector3, toDir: Vector3): number
	local crossY = fromDir.X * toDir.Z - fromDir.Z * toDir.X
	local dot = math.clamp(fromDir.X * toDir.X + fromDir.Z * toDir.Z, -1.0, 1.0)
	return math.deg(math.atan2(crossY, dot))
end

-- Display name of a remote kart: bot number, leader tag or the player's name.
local function resolveRemoteNametag(remoteId: string): string
	local modeSnap = ClientModeState.get()
	if modeSnap ~= nil and modeSnap.ftl ~= nil and modeSnap.ftl.leaderId == remoteId then
		return "Leader" -- follow_the_leader.cpp:L64 setOnScreenText(_("Leader"))
	end
	if remoteId == "dummy" then
		return "Bot 1"
	elseif remoteId == "local_p2" then
		return "Player 2"
	end
	local dummyNum = string.match(remoteId, "^Dummy_(%d+)$")
	if dummyNum ~= nil then
		return "Bot " .. dummyNum
	end
	local aiNum = string.match(remoteId, "^ai_(%d+)$")
	if aiNum ~= nil then
		return "Bot " .. aiNum
	end
	local uid = tonumber(remoteId)
	if uid ~= nil then
		local p = Players:GetPlayerByUserId(uid)
		if p ~= nil then
			return p.Name
		end
	end
	return remoteId
end

-- Creates, poses and removes the visuals of every remote kart (players, bots, the test dummy) from the latest
-- snapshots, and returns what the HUD and projectile visuals need. Shared by the racing and spectating frames.
local function syncRemoteKarts(
	dt: number,
	sessionState: ClientSessionState.ReplicatedSessionState,
	worldQuery: KartSolver.WorldQuery?
): ({ [number]: Vector3 }, { HudState.RemoteMinimapPose }, {
	[string]: RemoteKartPrediction.Pose,
}, any)
	-- Sync remote karts (including TestDummyKart) and Flyable projectiles
	local kartPositionsById: { [number]: Vector3 } = {}
	local remoteMinimapPoses: { HudState.RemoteMinimapPose } = {}
	local seenRemotes: { [string]: boolean } = {}
	local defaultSusp = {
		KartTuning.suspension.rest,
		KartTuning.suspension.rest,
		KartTuning.suspension.rest,
		KartTuning.suspension.rest,
	}
	local remoteRenderTime = Workspace:GetServerTimeNow() - ClientNet.stepInterpDelay(dt)
	-- Nearby remotes are drawn on the local kart's predicted time base so separated karts never look overlapped
	RemoteKartPrediction.decaySmoothers(remotePrediction, dt)
	local remoteRenderAlpha = localStepper:getAlpha()
	local localPredictedPos = Math3D.vecLerp(prevPose.pos, currPose.pos, remoteRenderAlpha)
	local drawnRemotes: { [string]: RemoteKartPrediction.Pose } = {}
	local activeModeSnap = ClientModeState.get()
	local activeArenaSnap = if activeModeSnap ~= nil then activeModeSnap.arena else nil
	for idx, rk in latestRemoteKarts do
		seenRemotes[rk.id] = true
		local rv = remoteKartVisuals[rk.id]
		if rv == nil then
			local rKartId = rk.kartId or "tux"
			local rProf = KartTuning.buildProfileForKart(rKartId, "best")
			rv = KartPresentation.create(
				rk.id,
				rProf,
				rKartId,
				resolveRemoteNametag(rk.id),
				rk.skinVariantIdx,
				KartEffects.isAIKart(rk.id)
			)
			remoteKartVisuals[rk.id] = rv
			remoteKartProfiles[rk.id] = rProf
			KartPresentation.applyVisualSettings(rv, ClientSettingsState.get().graphics)
			KartPresentation.setHeadlights(rv, HeadlightState.isEnabled(headlightCtrl))
		else
			KartPresentation.applySkinVariant(rv, rk.skinVariantIdx)
		end
		local rankPillText: string? = nil
		if not KartEffects.isAIKart(rk.id) and rk.id ~= "local_p2" then
			local rUid = tonumber(rk.id)
			if rUid ~= nil then
				local prof = ClientRankingState.getProfile(rUid)
				if prof ~= nil then
					rankPillText = RankingEngine.formatCompactPill(prof.rank, prof.points)
				end
			end
		end
		KartPresentation.setNametagRank(rv, rankPillText)
		KartPresentation.applyTeamColor(rv, TeamColorState.resolve(sessionState.phase, activeArenaSnap, rk.id))
		KartPresentation.setHeadlights(rv, HeadlightState.isEnabled(headlightCtrl))
		local ibuf = remoteInterpBuffers[rk.id]
		-- Karts sent less often are drawn further back, by their own arrival interval.
		local sampled = if ibuf
			then RemoteInterp.sample(ibuf, remoteRenderTime - RemoteInterp.stepLag(ibuf, dt))
			else nil
		local drawn: RemoteKartPrediction.Pose = {
			pos = if sampled then sampled.pos else { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] },
			rot = if sampled then sampled.rot else { w = rk.rot[1], x = rk.rot[2], y = rk.rot[3], z = rk.rot[4] },
		}
		local predicted = if localOnlyMode
			then nil
			else RemoteKartPrediction.predictedPose(remotePrediction, rk.id, remoteRenderAlpha)
		if predicted ~= nil then
			drawn = RemoteKartPrediction.blendRenderPose(drawn, predicted, localPredictedPos)
		end
		drawnRemotes[rk.id] = drawn
		local rPos, rRot = drawn.pos, drawn.rot
		local rSpeed = if sampled then sampled.speed else rk.speed
		local rSteer = if sampled then sampled.steer else rk.steer
		local rCf = RobloxWorldQuery.stkPoseToRobloxCFrame(rPos, rRot, 0, 0)
		local rPredictedState = remoteKartStates[rk.id]
		local rHitTimer = syncRemoteHitTimer(rk, dt)
		local rEffects = KartEffects.remoteInput(
			kartEffects,
			rv,
			rk,
			idx,
			remoteKartProfiles[rk.id] or profile,
			if rPredictedState then rPredictedState.isOnGround else true,
			#latestRemoteKarts + 1,
			worldQuery,
			if rHitTimer.invulnSec > 0 then math.round(rHitTimer.invulnSec / FixedStep.FIXED_DT) else 0
		)
		KartPresentation.update(
			rv,
			rCf,
			rSpeed,
			dt,
			rSteer,
			defaultSusp,
			rk.skidTier or 0,
			rk.skidState or "SKID_NONE",
			rk.nitroActive == true,
			rk.attachmentType,
			rk.isSquashed,
			rk.plungerFaceTicks,
			rEffects,
			rk.attachmentTicksLeft,
			if rk.attachmentType == ItemTuning.ATTACHMENT_SWATTER
				then {
					phase = rk.swatterPhase or 0,
					animTicks = rk.swatterAnimTicks or 0,
					bombMode = rk.swatterBombMode == true,
					hasTarget = rk.swatterHasTarget == true,
					targetYawRad = rk.swatterTargetYawRad or 0.0,
				}
				else nil,
			rk.rescueTicks,
			{
				finished = (rk.finishTick or -1) >= 0,
				rank = rk.rank or 1,
				hit = rk.isExploding == true,
			}
		)
		VRSession.applyRemote(rv, rk.id, rk.kartId or "tux")
		local numericId = GreyboxProtocol.resolveNumericKartId(rk.id, idx)
		kartPositionsById[numericId] =
			Vector3.new(Units.metersToStuds(rPos.x), Units.metersToStuds(rPos.y), Units.metersToStuds(-rPos.z))
		table.insert(remoteMinimapPoses, { id = rk.id, kartId = rk.kartId, x = rPos.x, z = rPos.z })

		local rTr = remoteAudioTrackers[rk.id]
		if not rTr then
			rTr = SfxEvents.createTracker()
			remoteAudioTrackers[rk.id] = rTr
		end
		local rRs = remoteKartStates[rk.id]
		local rStep = SfxEvents.step(rTr, {
			speedMps = rk.speed,
			maxSpeedMps = profile.maxSpeed,
			isOnGround = if rRs then rRs.isOnGround else true,
			skidState = rk.skidState or "SKID_NONE",
			skidJumping = rRs ~= nil and rRs.skid.remainingJumpTime > 0,
			nitroActive = rk.nitroActive == true,
			nitroEnergy = 0.0,
			nitroMax = profile.nitro.max,
			heldPowerup = 0,
			heldPowerupCount = 0,
			attachmentType = rk.attachmentType,
			swatterPhase = rk.swatterPhase,
			swatterBombMode = rk.swatterBombMode,
			kartIdent = rk.kartId,
			engineEnabled = KartAudioProfile.forKart(rk.kartId).engineEnabled,
			engineSfxId = KartAudioProfile.forKart(rk.kartId).engineSfxId,
			skidSfxId = KartAudioProfile.forKart(rk.kartId).skidSfxId,
			itemEffectType = if rk.isExploding
				then ItemEffectState.EFFECT_EXPLOSION
				elseif rk.isSquashed then ItemEffectState.EFFECT_SQUASH
				elseif rRs then rRs.itemEffect.effectType
				else 0,
			plungerFaceTicks = rk.plungerFaceTicks,
			bounceBackTicks = if rRs then rRs.bounceBackTicks else 0,
		}, dt, false)
		SfxPlayer.applyStep(sfxPlayer, rk.id, rStep, rv.model.PrimaryPart or rv.staticParts[1].part)
	end
	for id, rv in remoteKartVisuals do
		if not seenRemotes[id] then
			SfxPlayer.removeKartLoops(sfxPlayer, id)
			KartPresentation.destroy(rv)
			remoteKartVisuals[id] = nil
			remoteKartProfiles[id] = nil
			kartEffects.wakes[id] = nil
			remoteAudioTrackers[id] = nil
			remoteInterpBuffers[id] = nil
			remoteHitTimers[id] = nil
		end
	end
	return kartPositionsById, remoteMinimapPoses, drawnRemotes, activeArenaSnap
end

-- Watching a match without a kart. Karts, items, projectiles and the ball come from the spectator snapshots and
-- nothing is predicted; the camera follows the kart chosen in SpectateController (client_lobby.cpp:L1541-L1624).
local spectatorClock = { snapshotAt = 0.0, raceTick = 0 }
local SPECTATOR_SNAPSHOT_SEC = 1 / GreyboxProtocol.SNAPSHOT_RATE_HZ

local function describeSpectated(id: string): string
	local name = resolveRemoteNametag(id)
	local modeSnap = ClientModeState.get()
	local team = TeamColorState.resolve("RACING", if modeSnap ~= nil then modeSnap.arena else nil, id)
	if team ~= nil then
		return string.format("%s (%s)", name, if team == TeamColorState.TEAM_RED then "Red" else "Blue")
	end
	for _, rk in latestRemoteKarts do
		if rk.id == id and rk.rank ~= nil then
			return string.format("%s (P%d)", name, rk.rank)
		end
	end
	return name
end

--- Takes the camera back when no frame pose is available (CameraGuard): a chase view of the local kart when its
--- model exists, else the last pose OpenKart wrote, else an overview of the first start slot. Runs every render step
--- until the real camera code can write again, so a kart that replicates late is picked up without a retry timer.
local function bindFallbackCamera(camera: Camera, localKartCf: CFrame?)
	if CameraGuard.needsScriptableType(camera.CameraType.Name) then
		camera.CameraType = Enum.CameraType.Scriptable
	end
	local kart = if localKartCf ~= nil
		then {
			pos = { x = localKartCf.Position.X, y = localKartCf.Position.Y, z = localKartCf.Position.Z },
			look = { x = localKartCf.LookVector.X, y = localKartCf.LookVector.Y, z = localKartCf.LookVector.Z },
		}
		else nil
	local slot = activeTrack.startPos
	local anchor = {
		x = Units.metersToStuds(slot.x),
		y = Units.metersToStuds(slot.y),
		z = Units.metersToStuds(-slot.z),
	}
	local pose = CameraGuard.fallbackPose(kart, anchor)
	if pose ~= nil then
		camera.CFrame = CFrame.lookAt(
			Vector3.new(pose.position.x, pose.position.y, pose.position.z),
			Vector3.new(pose.target.x, pose.target.y, pose.target.z),
			Vector3.new(pose.up.x, pose.up.y, pose.up.z)
		)
		lastCamCFrame = camera.CFrame
	elseif lastCamCFrame ~= nil then
		camera.CFrame = lastCamCFrame
	end
	cameraWrittenFrame = cameraFrameId
end

local function spectatorFrame(dt: number, sessionState: ClientSessionState.ReplicatedSessionState)
	local now = os.clock()
	local worldQuery = resolveWorldQuery()
	local snapshot = pendingSnapshot
	pendingSnapshot = nil
	if snapshot ~= nil and snapshot.spectator == true and snapshot.tick > lastAppliedServerTick then
		lastAppliedServerTick = snapshot.tick
		raceStateSynced = true
		local snapServerTime = snapshot.serverTime or Workspace:GetServerTimeNow()
		local knownRemoteKarts = ClientNet.remotes(snapServerTime)
		latestRemoteKarts = {}
		for _, rk in knownRemoteKarts do
			if not ClientModeState.isEliminated(rk.id) then
				table.insert(latestRemoteKarts, rk)
			end
		end
		for _, sample in ClientNet.takeRemoteSamples() do
			local rk = sample.kart
			local ibuf = remoteInterpBuffers[rk.id]
			if not ibuf then
				ibuf = RemoteInterp.createBuffer()
				remoteInterpBuffers[rk.id] = ibuf
			end
			RemoteInterp.push(ibuf, {
				serverTime = sample.serverTime,
				pos = { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] },
				rot = { w = rk.rot[1], x = rk.rot[2], y = rk.rot[3], z = rk.rot[4] },
				vel = if rk.linVel then { x = rk.linVel[1], y = rk.linVel[2], z = rk.linVel[3] } else nil,
				speed = rk.speed,
				steer = rk.steer,
			})
		end
		local net = snapshot.netState
		if net.itemWorldSnapshot ~= nil then
			ItemWorld.applySnapshot(localItemWorld, net.itemWorldSnapshot)
		end
		if net.flyableSnapshot ~= nil then
			Flyable.applySnapshot(localFlyableWorld, net.flyableSnapshot)
		end
		ClientArenaBall.pushAuthoritative(snapshot.ball)
		spectatorClock.snapshotAt = now
		if net.race ~= nil then
			spectatorClock.raceTick = net.race.raceTick
		end
	end
	-- The race clock only moves track objects: the server's tick plus the time since that snapshot arrived.
	localRaceTick = spectatorClock.raceTick + math.floor((now - spectatorClock.snapshotAt) * FixedStep.PHYSICS_FPS)
	TrackObjectWorld.setMoverTick(localTrackObjects, TrackObjectWorld.moverTicks(localTrackObjects, localRaceTick))
	TrackObjectPresenter.update(trackObjectVisuals, localTrackObjects, localRaceTick)
	if Workspace.CurrentCamera ~= nil then
		BillboardPresenter.update(trackBillboardVisuals, Workspace.CurrentCamera.CFrame.Position)
	end
	ItemPresentation.sync(itemVisuals, localItemWorld, now)

	local kartPositionsById, _, drawnRemotes, _ = syncRemoteKarts(dt, sessionState, worldQuery)
	FlyablePresentation.sync(flyableVisuals, localFlyableWorld, now, kartPositionsById)
	ClientArenaBall.stepVisual(dt, math.clamp((now - spectatorClock.snapshotAt) / SPECTATOR_SNAPSHOT_SEC, 0, 1))

	local karts: { { id: string, rank: number? } } = {}
	for _, rk in latestRemoteKarts do
		table.insert(karts, { id = rk.id, rank = rk.rank })
	end
	local targetId = SpectateController.update(karts, ClientModeState.isEliminated, describeSpectated)
	local pose = if targetId ~= nil then drawnRemotes[targetId] else nil
	local camera = Workspace.CurrentCamera
	if camera == nil then
		return
	end
	if pose == nil then
		-- The watched kart has not replicated yet (or nobody is left to watch): keep OpenKart's camera on the
		-- last watched pose, or on the start line, instead of leaving Roblox's detached default camera showing.
		bindFallbackCamera(camera, nil)
		return
	end
	local target: GreyboxProtocol.RemoteKartState? = nil
	for _, rk in latestRemoteKarts do
		if rk.id == targetId then
			target = rk
			break
		end
	end
	if camera.CameraType ~= Enum.CameraType.Scriptable then
		camera.CameraType = Enum.CameraType.Scriptable
	end
	local preset = SettingsSchema.getCameraPreset(activeCameraPreset)
	camera.FieldOfView = SettingsSchema.getCameraFov(activeCameraPreset, ClientSettingsState.get().ui.fov)
	if SpectateController.consumeCameraReset() then
		CameraNormal.reset(camState)
	end
	local targetProfile = if targetId ~= nil then remoteKartProfiles[targetId] else nil
	local camOut = CameraNormal.step(camState, {
		kartPos = pose.pos,
		kartRot = pose.rot,
		speedMps = if target ~= nil then target.speed else 0,
		engineMaxSpeed = if targetProfile ~= nil then targetProfile.maxSpeed else profile.maxSpeed,
		visualSkidRotation = 0,
		lookBack = false,
		exploding = target ~= nil and target.isExploding == true,
		raycast = if worldQuery ~= nil then worldQuery.raycast else nil,
	}, dt, KartTuning.camera, preset)
	camera.CFrame = CFrame.lookAt(
		Vector3.new(camOut.position.x, camOut.position.y, camOut.position.z),
		Vector3.new(camOut.target.x, camOut.target.y, camOut.target.z),
		Vector3.new(camOut.up.x, camOut.up.y, camOut.up.z)
	)
	lastCamCFrame = camera.CFrame
	cameraWrittenFrame = cameraFrameId
end
RunService:BindToRenderStep("OpenKartClientFrame", Enum.RenderPriority.Camera.Value + 1, function(dt: number)
	local sessionState = ClientSessionState.get()
	if sessionState.phase ~= "RACING" then
		SfxPlayer.stopAllLoops(sfxPlayer)
		KartPresentation.applyTeamColor(visuals, nil)
		VRSession.idle()
		lastCamCFrame = nil
		ClientNet.notePulsesDropped(InputLatch.drop(inputLatch))
		return
	end
	if sessionState.spectator == true then
		VRSession.idle()
		spectatorFrame(dt, sessionState)
		return
	end
	local now = os.clock()
	local tracing = FrameTraceProbe.beginFrame()
	local foreignCamWrite = false
	local frameCamera = Workspace.CurrentCamera
	if tracing and lastCamCFrame ~= nil and frameCamera ~= nil then
		local previous = lastCamCFrame :: CFrame
		foreignCamWrite = (frameCamera.CFrame.Position - previous.Position).Magnitude > 1e-3
			or frameCamera.CFrame.LookVector:Dot(previous.LookVector) < 0.99999
	end
	local frameReplayed = -1
	local solverInput, wantsReset, wantsGrantNitro, lookBack, firePresses, edgeAt, hornPresses = sampleInput()
	if inputMapper.isSuppressed() then
		ClientNet.notePulsesDropped(InputLatch.drop(inputLatch))
	end
	InputLatch.noteFrame(inputLatch, solverInput, firePresses, wantsReset, wantsGrantNitro, now, edgeAt)
	if matchAudioReady then
		local hornFired = SfxEvents.stepHorn(localHornTracker, {
			fireDown = solverInput.fire == true or firePresses > 0,
			honkPressed = hornPresses > 0,
			heldPowerup = localState.heldPowerup,
			heldPowerupCount = localState.heldPowerupCount,
			racePhase = localState.race.phase,
			inputSuppressed = ItemEffectState.isItemUseSuppressed(localState.itemEffect)
				or KartSolver.isRescuing(localState),
			raceFinished = localState.race.raceFinished,
			isPlaying = SfxPlayer.isHornPlaying(sfxPlayer, "local"),
		}, dt)
		if hornFired then
			local localPart = visuals.model.PrimaryPart or (visuals.staticParts[1] and visuals.staticParts[1].part)
			SfxPlayer.playHorn(sfxPlayer, "local", localPart, true)
			if hornRemote ~= nil and not localOnlyMode then
				hornRemote:FireServer()
			end
		end
	end
	if
		sessionState.config.playMode == "LOCAL_2P"
		and localP2InputRemote
		and (now - lastP2SentTime) >= INPUT_HEARTBEAT_SEC
	then
		local p2Input, p2Reset, p2Horn = inputMapper.samplePlayer2()
		lastP2SentTime = now
		localP2InputRemote:FireServer({
			seq = inputSeq + 1,
			accel = p2Input.accel,
			brake = p2Input.brake,
			steer = p2Input.steer,
			drift = p2Input.drift,
			nitro = p2Input.nitro,
			fire = p2Input.fire,
			horn = p2Horn,
			lookBack = p2Input.lookBack,
			reset = p2Reset,
			grantNitro = false,
		})
	end

	if wantsGrantNitro then
		KartSolver.addNitro(localState, profile.nitro.bigContainer)
	end
	local worldQuery = resolveWorldQuery()
	if wantsReset and localOnlyMode and worldQuery ~= nil and not KartSolver.isRescuing(localState) then
		local targetPos, targetYawRad, targetQuad, targetBranch = CheckManager.resolveClampedRescuePose(
			localState.lastRescueQuadIdx,
			localState.lastRescuePos,
			localState.lastRescueYawRad,
			activeTrack.checkpoints,
			localState.race.lap,
			localState.race.nextCheckpoint,
			activeTrack.drivelineQuadCenters,
			activeTrack.startPos,
			activeTrack.startYawRad,
			worldQuery,
			profile.collisionHeight,
			localState.pos,
			localState.lastRescueBranchIdx,
			activeTrack.drivelineBranches
		)
		local verifiedPos, verifiedYaw, _, _, verifiedUp = CheckManager.verifyRescuePlacement(
			targetPos,
			targetYawRad,
			activeTrack.drivelineQuadCenters,
			worldQuery,
			profile.collisionHeight,
			nil,
			activeTrack.drivelineBranches,
			targetBranch,
			CheckManager.getRescueNormal(
				activeTrack.drivelineQuadNormals,
				targetQuad,
				activeTrack.drivelineBranches,
				targetBranch
			),
			activeTrack.drivelineQuadNormals
		)
		KartSolver.triggerRescue(localState, verifiedPos, verifiedYaw, verifiedUp)
	end
	local simStart = os.clock()
	if pendingSnapshot ~= nil and not localOnlyMode and worldQuery ~= nil then
		local snapshot = pendingSnapshot :: TelemetryPacket
		pendingSnapshot = nil
		raceStateSynced = true
		if snapshot.tick > lastAppliedServerTick then
			lastAppliedServerTick = snapshot.tick
			-- Eliminated Follow-the-Leader karts leave the world (follow_the_leader.cpp:L155 eliminateKart)
			local snapServerTime = snapshot.serverTime or Workspace:GetServerTimeNow()
			local knownRemoteKarts, remoteAges = ClientNet.remotes(snapServerTime)
			latestRemoteKarts = {}
			for _, rk in knownRemoteKarts do
				if not ClientModeState.isEliminated(rk.id) then
					table.insert(latestRemoteKarts, rk)
				end
			end
			local remoteAlpha = localStepper:getAlpha()
			local remotesBefore = RemoteKartPrediction.captureRendered(remotePrediction, remoteAlpha)
			RemoteKartPrediction.sync(remotePrediction, latestRemoteKarts, remoteAges)
			-- Only karts actually sent: repeating an old state under a new time would freeze it.
			for _, sample in ClientNet.takeRemoteSamples() do
				local rk = sample.kart
				local ibuf = remoteInterpBuffers[rk.id]
				if not ibuf then
					ibuf = RemoteInterp.createBuffer()
					remoteInterpBuffers[rk.id] = ibuf
				end
				RemoteInterp.push(ibuf, {
					serverTime = sample.serverTime,
					pos = { x = rk.pos[1], y = rk.pos[2], z = rk.pos[3] },
					rot = { w = rk.rot[1], x = rk.rot[2], y = rk.rot[3], z = rk.rot[4] },
					vel = if rk.linVel then { x = rk.linVel[1], y = rk.linVel[2], z = rk.linVel[3] } else nil,
					speed = rk.speed,
					steer = rk.steer,
				})
			end
			local preAlpha = localStepper:getAlpha()
			local preInterpPos = Math3D.vecLerp(prevPose.pos, currPose.pos, preAlpha)
			local preInterpRot = Math3D.quatSlerp(prevPose.rot, currPose.rot, preAlpha)
			local renderedBeforePos, renderedBeforeRot = CorrectionSpring.apply(reconciler, preInterpPos, preInterpRot)
			local preVelocity = Math3D.vecLerp(prevPose.linVel, currPose.linVel, preAlpha)
			SkidVisualSmoothing.prepare(
				skidSmoothing,
				prevPose.visualSkidYaw + (currPose.visualSkidYaw - prevPose.visualSkidYaw) * preAlpha
			)

			if snapshot.resetSeq > lastResetSeq then
				lastResetSeq = snapshot.resetSeq
				ghostReplay:reset()
				KartSolver.applyNetState(localState, snapshot.netState, localItemWorld, localFlyableWorld)
				localRaceTick = localState.race.raceTick
				local hoverUntil = liveJoin.pendingUntil
				if hoverUntil ~= nil then
					liveJoin.pendingUntil = nil
					if localState.race.raceTick < hoverUntil then
						liveJoin.hold = LiveJoinHold.fromNet(snapshot.netState.pos, snapshot.netState.rot, hoverUntil)
					end
				end
				if
					(localState.race.phase == "DELAY_FINISH_PHASE" or localState.race.phase == "RESULT_DISPLAY_PHASE")
					and localDelayFinishStartTick < 0
				then
					localDelayFinishStartTick = localRaceTick
				elseif
					RaceState.isActiveRacePhase(localState.race.phase) or RaceState.isStartPhase(localState.race.phase)
				then
					localDelayFinishStartTick = -1
				end
				localProgress = AIController.createState(activeTrack.drivelineQuadCenters, localState.pos)
				table.clear(inputHistory)
				prevPose = capturePose(localState)
				currPose = capturePose(localState)
				CorrectionSpring.reset(reconciler)
				SkidVisualSmoothing.reset(skidSmoothing)
				RaceHudMath.resetWrongWayState(wrongWayState)
				-- Grid placement at a race start restarts the camera (camera.cpp:L254-L261)
				if RaceState.isStartPhase(localState.race.phase) then
					CameraNormal.reset(camState)
				end
				table.clear(remotePrediction.smoothers)
				ClientArenaBall.applyAuthoritative(snapshot.ball)
				ClientArenaBall.snap()
				ClientArenaBall.releaseGoalHold()
				lastCorrectionErrMeters = 0.0
				lastReplayedTicks = 0
				if snapshot.resetNotice ~= "" then
					resetNoticeText = snapshot.resetNotice
					resetNoticeExpirySec = now + 1.5
				end
			else
				local acked: InputHistoryEntry? = nil
				local retained: { InputHistoryEntry } = {}
				for _, entry in inputHistory do
					if entry.seq == snapshot.lastInputSeq then
						acked = entry
					elseif entry.seq > snapshot.lastInputSeq then
						table.insert(retained, entry)
					end
				end
				inputHistory = retained

				-- Keep the prediction when the server agrees with it. Anything the client cannot predict
				-- on its own (projectiles, a kart close enough to touch) still takes the full rewind, and a
				-- once-a-second rewind bounds any state the comparison does not cover.
				local netState = snapshot.netState
				local divergence = PredictionCheck.rewindReason(
					if acked ~= nil then acked.pose else nil,
					if acked ~= nil then acked.digest else nil,
					netState
				)
				local flyables = netState.flyableSnapshot
				local flyableAny = #localFlyableWorld.entries > 0 or (flyables ~= nil and #flyables.entries > 0)
				local flyableMandatory = false
				if flyableAny and divergence == nil then
					-- A projectile the kart owns (predicted here, not in the snapshot yet) or one that can reach it
					-- inside the replay window plus the rewinds the budget may defer needs the replay's hit timing.
					local horizonSec = #inputHistory * FixedStep.FIXED_DT
						+ RewindGate.PRECAUTION_MIN_SNAPSHOTS["projectile far"] / GreyboxProtocol.SNAPSHOT_RATE_HZ
					for _, e in localFlyableWorld.entries do
						if e.ownerId == localKartId then
							flyableMandatory = true
							break
						end
					end
					if not flyableMandatory and flyables ~= nil then
						for _, e in flyables.entries do
							if FlyableReach.mayInteract(e, localKartId, netState.pos, netState.linVel, horizonSec) then
								flyableMandatory = true
								break
							end
						end
					end
				end
				local kartNearby = false
				if divergence == nil then
					for _, rk in latestRemoteKarts do
						local dx, dz = rk.pos[1] - netState.pos[1], rk.pos[3] - netState.pos[3]
						if dx * dx + dz * dz < 25 then
							kartNearby = true
							break
						end
					end
				end
				local ballMismatch = divergence == nil
					and not ClientArenaBall.matches(if acked ~= nil then acked.ball else nil, snapshot.ball)
				local why = RewindGate.reason({
					divergence = divergence,
					epochChanged = netGate.epoch ~= ClientNet.epoch(),
					ballMismatch = ballMismatch,
					ballNear = not ballMismatch or RewindGate.ballWithinReach(
						netState.pos,
						netState.linVel,
						snapshot.ball,
						#inputHistory * FixedStep.FIXED_DT
							+ RewindGate.PRECAUTION_MIN_SNAPSHOTS["ball far"] / GreyboxProtocol.SNAPSHOT_RATE_HZ
					),
					flyableMandatory = flyableMandatory,
					flyableAny = flyableAny,
					kartNearby = kartNearby,
					secondsSinceRewind = now - netGate.lastRewindAt,
				})
				local doRewind, wasDeferred = RewindGate.decide(why, netGate.budget)
				local keep = not doRewind
				if why ~= nil then
					if wasDeferred then
						ClientNet.noteRewindAny(true)
					else
						netGate.why = why
					end
					if IS_STUDIO then
						local prefix = if wasDeferred then "OpenKartRewindDeferred_" else "OpenKartRewind_"
						local key = prefix .. string.gsub(string.match(why, "^[%a ]+") or "other", " ", "_")
						Workspace:SetAttribute(key, ((Workspace:GetAttribute(key) :: number?) or 0) + 1)
						if not wasDeferred then
							Workspace:SetAttribute("OpenKartRewindLast", why)
						end
					end
				end
				netGate.epoch = ClientNet.epoch()

				if keep then
					-- Remotes were rewound to the snapshot by sync(): bring them back up to the present.
					for _ = 1, #inputHistory do
						RemoteKartPrediction.advance(remotePrediction, FixedStep.FIXED_DT, localState.pos, worldQuery)
					end
					RemoteKartPrediction.recordCorrections(remotePrediction, remotesBefore, remoteAlpha)
					lastReplayedTicks = 0
					frameReplayed = 0
				else
					netGate.lastRewindAt = now
					local replayStart = os.clock()
					ClientNet.noteRewindAny(false)
					local pose = if acked ~= nil then acked.pose else nil
					if pose == nil or not PredictionCheck.poseWithinDeadband(pose, netState) then
						ClientNet.noteRewind()
					end
					local oldCurrPos = currPose.pos
					local oldCurrRot = currPose.rot
					local prePos = localState.pos
					ClientArenaBall.beginCorrection(preAlpha)
					ClientArenaBall.applyAuthoritative(snapshot.ball)
					KartSolver.applyNetState(localState, snapshot.netState, localItemWorld, localFlyableWorld)
					localRaceTick = localState.race.raceTick
					if
						(
							localState.race.phase == "DELAY_FINISH_PHASE"
							or localState.race.phase == "RESULT_DISPLAY_PHASE"
						) and localDelayFinishStartTick < 0
					then
						localDelayFinishStartTick = localRaceTick
					elseif
						RaceState.isActiveRacePhase(localState.race.phase)
						or RaceState.isStartPhase(localState.race.phase)
					then
						localDelayFinishStartTick = -1
					end
					local replayCount = #inputHistory
					if replayCount > 0 then
						RemoteKartPrediction.resetToSnapshotBase(remotePrediction)
						for idx, entry in inputHistory do
							if idx == replayCount then
								prevPose = capturePose(localState)
							end
							local rHold = ClientArenaBall.goalHold(localState)
							localRaceTick += 1
							TrackObjectWorld.setSimMoverTick(
								localTrackObjects,
								TrackObjectWorld.moverTicks(localTrackObjects, localRaceTick)
							)
							local rPhase: RaceState.RacePhase = RaceState.phaseAtTick(
								localRaceTick,
								if localDelayFinishStartTick >= 0 then localDelayFinishStartTick else nil
							) :: RaceState.RacePhase
							local rRawInput = if localState.race.raceFinished
								then AIController.computeCoastInput(
									localProgress,
									localState,
									activeTrack.drivelineQuadCenters,
									FixedStep.FIXED_DT
								)
								else entry.input
							local rFilteredInput =
								KartSolver.stepRaceInput(localState, rRawInput, localRaceTick, rPhase)
							local _, myRank, proxies = buildClientStandingsAndProxies()
							KartSolver.stepWithItems(
								localState,
								rFilteredInput,
								worldQuery,
								FixedStep.FIXED_DT,
								localItemWorld,
								{
									isServer = false,
									kartId = localKartId,
									flyableWorld = localFlyableWorld,
									allKartProxies = proxies,
									drivelineCenters = activeTrack.drivelineQuadCenters,
									rank = myRank,
									difficulty = "best",
								}
							)
							ArtistDebugClient.applyFlight(localState, entry.flyAxis or 0, FixedStep.FIXED_DT)
							applyLiveJoinHold()
							if not KartSolver.isRescuing(localState) and not localState.rescueJustFinished then
								CheckManager.stepKart(
									localState.race,
									activeTrack.checkpoints,
									KartSolver.getCheckPrevPos(localState),
									localState.pos,
									localRaceTick,
									localTotalLaps
								)
								if not RaceState.isStartPhase(rPhase) then
									KartSolver.stepCannons(localState, activeTrack.cannons)
									TrackObjectWorld.collideKart(
										localTrackObjects,
										localState,
										localItemWorld.elapsedTicks
									)
									CheckTrigger.stepKart(
										localTrackTriggers,
										"local",
										KartSolver.getCheckPrevPos(localState),
										localState.pos,
										localRaceTick
									)
								end
								KartSolver.updateLastRescuePose(
									localState,
									activeTrack.checkpoints,
									activeTrack.drivelineQuadCenters,
									worldQuery,
									activeTrack.drivelineBranches
								)
								KartSolver.useNearestRescuePoint(localState, activeTrack.rescuePoints)
							end
							RemoteKartPrediction.advance(
								remotePrediction,
								FixedStep.FIXED_DT,
								localState.pos,
								worldQuery
							)
							local rParticipants =
								RemoteKartPrediction.buildParticipants(remotePrediction, localKartId, localState)
							KartSolver.resolveKartKartCollisions(
								rParticipants,
								{ numKarts = #rParticipants, applyAttachments = false }
							)
							ClientArenaBall.stepAndCollideLocalKart(
								localState,
								localKartId,
								worldQuery,
								FixedStep.FIXED_DT,
								RaceState.isActiveRacePhase(rPhase)
							)
							if localState.attachmentType == ItemTuning.ATTACHMENT_SWATTER then
								KartSolver.checkSwatterHits(
									localState,
									rParticipants,
									localItemWorld.elapsedTicks,
									localItemWorld.isBattle or (sessionState.config.raceType == "SOCCER")
								)
							end
							AIController.updateProgress(localProgress, localState.pos, activeTrack.drivelineQuadCenters)
							-- Only projectiles read these proxies; with none in flight Flyable.step does nothing
							if #localFlyableWorld.entries > 0 then
								local _, _, postProxies = buildClientStandingsAndProxies()
								for _, proxy in postProxies do
									local pState = (proxy :: any)._state
									if pState ~= nil then
										KartSolver.refreshFlyableProxy(proxy, pState, proxy.rank)
									end
								end
								Flyable.step(
									localFlyableWorld,
									postProxies,
									worldQuery,
									FixedStep.FIXED_DT,
									activeTrack.drivelineQuadCenters,
									localItemWorld.elapsedTicks,
									TrackObjectWorld.flyableObjectsWith(
										localTrackObjects,
										ClientArenaBall.flyableObjects()
									)
								)
								TrackObjectWorld.stepMovables(localTrackObjects, worldQuery, FixedStep.FIXED_DT)
							end
							ClientArenaBall.applyGoalHold(localState, rHold)
							entry.pose = capturePose(localState)
							entry.digest = PredictionCheck.digestState(localState, localItemWorld)
							entry.ball = ClientArenaBall.capturePredicted()
						end
						currPose = capturePose(localState)
					else
						currPose = capturePose(localState)
						-- Preserve previous-tick span when 0 unacked ticks exist so alpha stays continuous
						local posShift = Math3D.sub(currPose.pos, oldCurrPos)
						local rotShift =
							Math3D.quatNormalize(Math3D.quatMul(currPose.rot, Math3D.quatConjugate(oldCurrRot)))
						prevPose.pos = Math3D.add(prevPose.pos, posShift)
						prevPose.rot = Math3D.quatNormalize(Math3D.quatMul(rotShift, prevPose.rot))
					end

					RemoteKartPrediction.recordCorrections(remotePrediction, remotesBefore, remoteAlpha)
					local postInterpPos = Math3D.vecLerp(prevPose.pos, currPose.pos, preAlpha)
					local postInterpRot = Math3D.quatSlerp(prevPose.rot, currPose.rot, preAlpha)
					CorrectionSpring.recordCorrection(
						reconciler,
						renderedBeforePos,
						renderedBeforeRot,
						postInterpPos,
						postInterpRot,
						preVelocity,
						Math3D.vecLerp(prevPose.linVel, currPose.linVel, preAlpha)
					)
					-- src/karts/kart_rewinder.cpp:L103-L106: no skid smoothing during kart animations
					if
						KartSolver.isRescuing(localState)
						or localState.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION
					then
						SkidVisualSmoothing.reset(skidSmoothing)
					else
						SkidVisualSmoothing.check(
							skidSmoothing,
							prevPose.visualSkidYaw + (currPose.visualSkidYaw - prevPose.visualSkidYaw) * preAlpha,
							KartTuning.turn.timeFullSteer
						)
					end
					ClientArenaBall.endCorrection(preAlpha)
					lastReplayedTicks = replayCount
					frameReplayed = replayCount
					ClientNet.noteReplay((os.clock() - replayStart) * 1000, replayCount)
					lastCorrectionErrMeters = Math3D.len(Math3D.sub(localState.pos, prePos))
				end
			end
		end
	end

	local steppedThisFrame = false
	local frameSteps = 0
	if worldQuery ~= nil then
		debug.profilebegin("OpenKart_ClientSim")
		local simRate = if localOnlyMode then 1.0 else ClientNet.leadRate()
		local droppedDebt
		frameSteps, droppedDebt = localStepper:advance(dt * simRate, function(fixedDt: number)
			steppedThisFrame = true
			local goalHold = ClientArenaBall.goalHold(localState)
			inputSeq += 1
			prevPose = capturePose(localState)
			local lPhase: RaceState.RacePhase = RaceState.phaseAtTick(
				localRaceTick,
				if localDelayFinishStartTick >= 0 then localDelayFinishStartTick else nil
			) :: RaceState.RacePhase
			local edgeRescueHit, nextDescentTicks = EdgeRescue.evaluate({
				numWheelsGrounded = KartSolver.countGroundedWheels(localState),
				pos = localState.pos,
				linVelY = localState.linVel.y,
				airborneDescentTicks = localState.airborneDescentTicks,
				racePhase = lPhase,
				isRescuing = KartSolver.isRescuing(localState),
				hasItemAnimation = ItemEffectState.isDriverInputSuppressed(localState.itemEffect),
				worldQuery = worldQuery,
				drivelineQuadCenters = activeTrack.drivelineQuadCenters,
				drivelineBranches = activeTrack.drivelineBranches,
				activeBranchIdx = localState.lastRescueBranchIdx,
				hintQuadIdx = localState.lastRescueQuadIdx,
				deferToResetContact = activeTrack.edgeRescueDefersToReset == true,
			})
			localState.airborneDescentTicks = nextDescentTicks
			if
				EdgeRescue.wantsAutoRescue({
					eggHunt = ClientSessionState.get().config.raceType == "EASTER_EGG_HUNT",
					posY = localState.pos.y,
					voidY = activeTrack.voidResetYMeters,
					resetTriggered = localState.resetTriggered,
					offTrack = edgeRescueHit,
				}) and not KartSolver.isRescuing(localState)
			then
				if localState.resetTriggered then
					resetNoticeText = "RESET (" .. localState.activeMaterialName .. ")"
					resetNoticeExpirySec = os.clock() + 1.5
				end
				local targetPos, targetYawRad, targetQuad, targetBranch = CheckManager.resolveClampedRescuePose(
					localState.lastRescueQuadIdx,
					localState.lastRescuePos,
					localState.lastRescueYawRad,
					activeTrack.checkpoints,
					localState.race.lap,
					localState.race.nextCheckpoint,
					activeTrack.drivelineQuadCenters,
					activeTrack.startPos,
					activeTrack.startYawRad,
					worldQuery,
					profile.collisionHeight,
					localState.pos,
					localState.lastRescueBranchIdx,
					activeTrack.drivelineBranches
				)
				if activeTrack.rescueStepsBack == true and targetQuad > 0 then
					targetPos, targetYawRad, targetQuad, targetBranch = CheckManager.stepRescueBack(
						targetPos,
						targetYawRad,
						targetQuad,
						targetBranch,
						localState.race.lap,
						localState.race.nextCheckpoint,
						activeTrack.checkpoints,
						activeTrack.drivelineQuadCenters,
						activeTrack.drivelineBranches,
						profile.collisionHeight
					)
				end
				if targetQuad > 0 then
					localState.lastRescueQuadIdx = targetQuad
					localState.lastRescueBranchIdx = targetBranch
				end
				local verifiedPos, verifiedYaw, groundOk, errReason, verifiedUp = CheckManager.verifyRescuePlacement(
					targetPos,
					targetYawRad,
					activeTrack.drivelineQuadCenters,
					worldQuery,
					profile.collisionHeight,
					nil,
					activeTrack.drivelineBranches,
					targetBranch,
					CheckManager.getRescueNormal(
						activeTrack.drivelineQuadNormals,
						targetQuad,
						activeTrack.drivelineBranches,
						targetBranch
					),
					activeTrack.drivelineQuadNormals
				)
				if not groundOk then
					warn(string.format("[OpenKart][Rescue] Post-rescue ground check failed: %s", tostring(errReason)))
				end
				KartSolver.triggerRescue(localState, verifiedPos, verifiedYaw, verifiedUp)
			end
			localRaceTick += 1
			TrackObjectWorld.setSimMoverTick(
				localTrackObjects,
				TrackObjectWorld.moverTicks(localTrackObjects, localRaceTick)
			)
			-- Held state from the newest frame plus any fire press / rescue / grant still waiting for a tick.
			local tickReset, tickGrant, tickLatencyMs
			solverInput, tickReset, tickGrant, tickLatencyMs = InputLatch.consumeTick(inputLatch, os.clock())
			if tickLatencyMs ~= nil then
				ClientNet.noteInputLatency(tickLatencyMs)
			end
			if
				IS_STUDIO
				and Workspace:GetAttribute("OpenKartAutopilot") == true
				and not localState.race.raceFinished
			then
				if (lPhase :: string) == "SET_PHASE" and localRaceTick >= RaceState.SET_START_TICK + 2 then
					solverInput = {
						accel = 1.0,
						brake = false,
						steer = 0.0,
						drift = false,
						nitro = false,
						fire = false,
						lookBack = false,
					}
				elseif RaceState.isRacePhase(lPhase) then
					solverInput = AIController.computeInput(
						localProgress,
						localState,
						activeTrack.drivelineQuadCenters,
						fixedDt,
						profile.maxSpeed
					)
				end
			end
			local debugThrottle = if IS_STUDIO then Workspace:GetAttribute("OpenKartDebugThrottle") else nil
			if
				type(debugThrottle) == "number"
				and not localState.race.raceFinished
				and RaceState.isRacePhase(lPhase)
			then
				solverInput = {
					accel = math.clamp(debugThrottle, 0.0, 1.0),
					brake = false,
					steer = 0.0,
					drift = false,
					nitro = false,
					fire = false,
					lookBack = false,
				}
			end
			local rawStepInput = if localState.race.raceFinished
				then AIController.computeCoastInput(
					localProgress,
					localState,
					activeTrack.drivelineQuadCenters,
					fixedDt
				)
				-- predict with exactly the values the server will receive
				else NetCodec.quantizeInput(solverInput)
			-- Artist Debug kart flight (solo only; 0 everywhere else). The request travels in the ordinary input packet;
			-- while flying, brake and nitro bits carry down / up, so the kart's own brake and nitro are cleared here too.
			local tickFlyAxis = if localState.race.raceFinished then 0 else ArtistDebugClient.kartFlyAxis()
			if tickFlyAxis ~= 0 then
				solverInput = table.clone(solverInput)
				solverInput.brake = false
				solverInput.nitro = false
				rawStepInput = NetCodec.quantizeInput(solverInput)
			end
			ClientNet.push(inputSeq, NetCodec.quantizeInput(solverInput), tickReset, tickGrant, tickFlyAxis)
			table.insert(inputHistory, {
				seq = inputSeq,
				flyAxis = tickFlyAxis,
				input = {
					accel = rawStepInput.accel,
					brake = rawStepInput.brake,
					steer = rawStepInput.steer,
					drift = rawStepInput.drift,
					nitro = rawStepInput.nitro,
					fire = rawStepInput.fire,
					lookBack = rawStepInput.lookBack,
				},
			})
			if #inputHistory > MAX_INPUT_HISTORY then
				table.remove(inputHistory, 1)
			end
			local filteredInput = KartSolver.stepRaceInput(localState, rawStepInput, localRaceTick, lPhase)
			local _, myRank, proxies = buildClientStandingsAndProxies()
			KartSolver.stepWithItems(localState, filteredInput, worldQuery, fixedDt, localItemWorld, {
				isServer = false,
				kartId = localKartId,
				flyableWorld = localFlyableWorld,
				allKartProxies = proxies,
				drivelineCenters = activeTrack.drivelineQuadCenters,
				rank = myRank,
				difficulty = "best",
			})
			ArtistDebugClient.applyFlight(localState, tickFlyAxis, fixedDt)
			applyLiveJoinHold()
			if not KartSolver.isRescuing(localState) and not localState.rescueJustFinished then
				local checkGroupBefore = localState.race.nextCheckpoint
				local checkChanged, checkLapCounted = CheckManager.stepKart(
					localState.race,
					activeTrack.checkpoints,
					KartSolver.getCheckPrevPos(localState),
					localState.pos,
					localRaceTick,
					localTotalLaps
				)
				if checkChanged then
					-- --check-debug: print the crossing (no-op unless Artist Debug's Check Debug is on)
					ArtistDebugClient.onLocalCheckCrossing(
						checkGroupBefore,
						KartSolver.getCheckPrevPos(localState),
						localState.pos,
						checkLapCounted
					)
				end
				if not RaceState.isStartPhase(lPhase) then
					KartSolver.stepCannons(localState, activeTrack.cannons)
					TrackObjectWorld.collideKart(localTrackObjects, localState, localItemWorld.elapsedTicks)
					local checkPrev = KartSolver.getCheckPrevPos(localState)
					CheckTrigger.stepKart(localTrackTriggers, "local", checkPrev, localState.pos, localRaceTick)
					TrackSfxPresenter.stepLocalKart(trackSfxVisuals, checkPrev, localState.pos, localRaceTick)
				end
				KartSolver.updateLastRescuePose(
					localState,
					activeTrack.checkpoints,
					activeTrack.drivelineQuadCenters,
					worldQuery,
					activeTrack.drivelineBranches
				)
				KartSolver.useNearestRescuePoint(localState, activeTrack.rescuePoints)
			end
			RemoteKartPrediction.advance(remotePrediction, fixedDt, localState.pos, worldQuery)
			local lParticipants = RemoteKartPrediction.buildParticipants(remotePrediction, localKartId, localState)
			-- Predict geometry, velocity and impulse only; attachment transfers arrive from the server.
			KartSolver.resolveKartKartCollisions(lParticipants, { numKarts = #lParticipants, applyAttachments = false })
			ClientArenaBall.stepAndCollideLocalKart(
				localState,
				localKartId,
				worldQuery,
				fixedDt,
				RaceState.isActiveRacePhase(lPhase)
			)
			if IS_STUDIO then
				Workspace:SetAttribute("OpenKartClientLastMaxPen", KartSolver.measureMaxKartPenetration(lParticipants))
			end
			if localState.attachmentType == ItemTuning.ATTACHMENT_SWATTER then
				KartSolver.checkSwatterHits(
					localState,
					lParticipants,
					localItemWorld.elapsedTicks,
					localItemWorld.isBattle or (sessionState.config.raceType == "SOCCER")
				)
			end
			AIController.updateProgress(localProgress, localState.pos, activeTrack.drivelineQuadCenters)
			local _, _, postProxies = buildClientStandingsAndProxies()
			for _, proxy in postProxies do
				local pState = (proxy :: any)._state
				if pState ~= nil then
					KartSolver.refreshFlyableProxy(proxy, pState, proxy.rank)
				end
			end
			Flyable.step(
				localFlyableWorld,
				postProxies,
				worldQuery,
				fixedDt,
				activeTrack.drivelineQuadCenters,
				localItemWorld.elapsedTicks,
				TrackObjectWorld.flyableObjectsWith(localTrackObjects, ClientArenaBall.flyableObjects())
			)
			TrackObjectWorld.stepMovables(localTrackObjects, worldQuery, fixedDt)
			ClientArenaBall.applyGoalHold(localState, goalHold)
			currPose = capturePose(localState)
			local predicted = inputHistory[#inputHistory]
			if predicted ~= nil then
				predicted.pose = capturePose(localState)
				predicted.digest = PredictionCheck.digestState(localState, localItemWorld)
				predicted.ball = ClientArenaBall.capturePredicted()
			end
			if tracing then
				local fwd = Math3D.quatRotateVec(currPose.rot, { x = 0, y = 0, z = 1 })
				FrameTraceProbe.pushTick({
					tick = inputSeq,
					x = currPose.pos.x,
					y = currPose.pos.y,
					z = currPose.pos.z,
					yaw = math.atan2(fwd.x, fwd.z),
				})
			end
		end)
		-- Dropped sim time still counts as input ticks, so the server mapping stays put.
		inputSeq += math.floor(droppedDebt * FixedStep.PHYSICS_FPS + 0.5)
		debug.profileend()
	end
	local simMs = (os.clock() - simStart) * 1000

	TrackObjectPresenter.update(trackObjectVisuals, localTrackObjects, localRaceTick + localStepper:getAlpha())
	if Workspace.CurrentCamera ~= nil then
		BillboardPresenter.update(trackBillboardVisuals, Workspace.CurrentCamera.CFrame.Position)
	end
	ItemPresentation.sync(itemVisuals, localItemWorld, now)
	do
		local sessionCfg = ClientSessionState.get().config
		EasterEggPresenter.sync(eggVisuals, ClientModeState.get() :: any, sessionCfg :: any, now, function()
			SfxPlayer.playOneShot(sfxPlayer, "grab_collectable", nil, 0.9)
		end)
	end

	local kartPositionsById, remoteMinimapPoses, drawnRemotes, activeArenaSnap =
		syncRemoteKarts(dt, sessionState, worldQuery)

	if steppedThisFrame and not localOnlyMode then
		ClientNet.send(inputRemote)
	end

	-- Accumulator-remainder interpolation (alpha in [0, 1]) split cleanly:
	-- renderPose = interpolated physical pose (no visualSkidYaw / no hop) -> camera ONLY
	-- bodyCFrame = renderPose + hop + visualSkidYaw -> kart chassis presentation ONLY
	local alpha = localStepper:getAlpha()
	ClientArenaBall.stepVisual(dt, alpha)
	local interpPos = Math3D.vecLerp(prevPose.pos, currPose.pos, alpha)
	local interpRot = Math3D.quatSlerp(prevPose.rot, currPose.rot, alpha)
	CorrectionSpring.step(reconciler, dt)
	local finalPos, finalRot = CorrectionSpring.apply(reconciler, interpPos, interpRot)
	SkidVisualSmoothing.advance(skidSmoothing, dt)
	local interpYaw = SkidVisualSmoothing.get(
		skidSmoothing,
		prevPose.visualSkidYaw + (currPose.visualSkidYaw - prevPose.visualSkidYaw) * alpha
	)
	local interpHop = prevPose.hopHeight + (currPose.hopHeight - prevPose.hopHeight) * alpha
	local interpSpeedMps = prevPose.speedMps + (currPose.speedMps - prevPose.speedMps) * alpha
	local interpNitroEnergy = prevPose.nitroEnergy + (currPose.nitroEnergy - prevPose.nitroEnergy) * alpha

	if IS_STUDIO then
		-- Overlap of the poses actually drawn, which can differ from the simulated ones
		local drawnLocal = table.clone(localState)
		drawnLocal.pos = finalPos
		drawnLocal.rot = finalRot
		local worstDrawn = 0.0
		for id, pose in drawnRemotes do
			local rs = remoteKartStates[id]
			if rs ~= nil then
				local drawnRemote = table.clone(rs)
				drawnRemote.pos = pose.pos
				drawnRemote.rot = pose.rot
				local pen = KartSolver.measureMaxKartPenetration({
					{ id = 1, state = drawnLocal },
					{ id = 2, state = drawnRemote },
				})
				worstDrawn = math.max(worstDrawn, pen)
			end
		end
		Workspace:SetAttribute("OpenKartRenderMaxPen", worstDrawn)
	end

	local renderPose = RobloxWorldQuery.stkPoseToRobloxCFrame(finalPos, finalRot, 0, 0)
	local bodyCFrame = RobloxWorldQuery.stkPoseToRobloxCFrame(finalPos, finalRot, 0, interpHop)
		* (if interpYaw ~= 0 then CFrame.Angles(0, -interpYaw, 0) else CFrame.identity)

	if sessionState.config.tutorial == true then
		require("./ui/TutorialOverlay").frame(
			localState.pos,
			localRaceTick,
			activeTrack,
			sessionCommandRemote,
			activeLoadSeq
		)
	end
	local tel = KartSolver.getTelemetry(localState)
	local wheelSuspensions = {
		localState.wheels[1].suspensionLength,
		localState.wheels[2].suspensionLength,
		localState.wheels[3].suspensionLength,
		localState.wheels[4].suspensionLength,
	}
	debug.profilebegin("OpenKart_KartPres")
	local localEffects = KartEffects.localInput(
		kartEffects,
		localKartId,
		visuals,
		localState,
		profile,
		interpSpeedMps,
		#latestRemoteKarts + 1,
		worldQuery,
		VRSession.isActive()
	)
	KartPresentation.applyTeamColor(
		visuals,
		TeamColorState.resolve(sessionState.phase, activeArenaSnap, tostring(localKartId))
	)
	KartPresentation.update(
		visuals,
		bodyCFrame,
		interpSpeedMps,
		dt,
		localState.steer,
		wheelSuspensions,
		tel.skidTier,
		tel.skidState,
		tel.nitroActive,
		tel.attachmentType,
		tel.isSquashed,
		tel.plungerFaceTicks,
		localEffects,
		tel.attachmentTicksLeft,
		if tel.attachmentType == ItemTuning.ATTACHMENT_SWATTER
			then {
				phase = tel.swatterPhase,
				animTicks = tel.swatterAnimTicks,
				bombMode = tel.swatterBombMode,
				hasTarget = tel.swatterTargetId ~= 0,
				targetYawRad = tel.swatterTargetYawRad,
			}
			else nil,
		tel.rescueTicks,
		{
			finished = localState.race.raceFinished,
			rank = lastLocalRank,
			hit = localState.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION,
		}
	)
	KartEffects.drawSlipstreams(kartEffects, profile, dt)
	RefereePresentation.updateStartReferee(
		startReferee,
		renderPose,
		localState.race.phase,
		localState.race.raceTick,
		ClientSettingsState.get().graphics.dynamicLights,
		os.clock()
	)
	kartPositionsById[localKartId] = bodyCFrame.Position
	local renderGhostElapsedSec = if localState.race.raceTick >= RaceState.GO_TICK
		then RaceState.getRaceElapsedSec(localState.race.raceTick) + alpha * FixedStep.FIXED_DT
		else 0.0
	ghostReplay:update(renderGhostElapsedSec, dt, localProgress.totalDistance)
	FlyablePresentation.sync(flyableVisuals, localFlyableWorld, now, kartPositionsById)
	if localFlyableWorld.cancelEffects and #localFlyableWorld.cancelEffects > 0 then
		FlyableHitFx.consume(
			flyableHitFx,
			localFlyableWorld.cancelEffects,
			sfxPlayer,
			SettingsSchema.getParticleRateMultiplier(ClientSettingsState.get().graphics.particles),
			now
		)
	end
	-- Minimap basketball markers (race_gui.cpp:L751-L768)
	local basketballs = {}
	for _, entry in localFlyableWorld.entries do
		if entry.kind == "rubber_ball" and not entry.hasHitSomething then
			table.insert(basketballs, { x = entry.pos.x, z = entry.pos.z })
		end
	end
	HudState.setBasketballs(basketballs)
	local standingsEntries, myRank, _ = buildClientStandingsAndProxies()
	lastLocalRank = myRank
	if matchAudioReady then
		local localAudioStep = SfxEvents.step(localAudioTracker, {
			speedMps = interpSpeedMps,
			maxSpeedMps = profile.maxSpeed,
			isOnGround = localState.isOnGround,
			skidState = tel.skidState,
			skidJumping = localState.skid.remainingJumpTime > 0,
			nitroActive = tel.nitroActive,
			nitroEnergy = interpNitroEnergy,
			nitroMax = profile.nitro.max,
			heldPowerup = localState.heldPowerup,
			heldPowerupCount = localState.heldPowerupCount,
			attachmentType = tel.attachmentType,
			swatterPhase = tel.swatterPhase,
			swatterBombMode = tel.swatterBombMode,
			kartIdent = profile.kartId,
			engineEnabled = KartAudioProfile.forKart(profile.kartId).engineEnabled,
			engineSfxId = KartAudioProfile.forKart(profile.kartId).engineSfxId,
			skidSfxId = KartAudioProfile.forKart(profile.kartId).skidSfxId,
			itemEffectType = localState.itemEffect.effectType,
			plungerFaceTicks = tel.plungerFaceTicks,
			bounceBackTicks = localState.bounceBackTicks,
			racePhase = localState.race.phase,
			startupBoostFired = localState.race.startupBoostFired,
			startupBoostMps = localState.race.startupBoostMps,
			startupPenaltyTicks = localState.race.startupPenaltyTicks,
			zipperTriggered = localEffects.zipperTriggered,
		}, dt, true)
		SfxPlayer.applyStep(
			sfxPlayer,
			"local",
			localAudioStep,
			visuals.model.PrimaryPart or visuals.staticParts[1].part
		)
		local leaderLap = localState.race.lap
		local localRanks = { myRank }
		for _, entry in standingsEntries do
			leaderLap = math.max(leaderLap, entry.lap)
		end
		for _, rk in latestRemoteKarts do
			if rk.id == "local_p2" then
				table.insert(localRanks, (Standings.getRankForId(standingsEntries, rk.id)))
			end
		end
		if raceStateSynced or localOnlyMode then
			MusicPlayer.setRaceInput(activeTrack.musicId, {
				racePhase = localState.race.phase,
				leaderLap = leaderLap,
				totalLaps = localTotalLaps,
				localRanks = localRanks,
				numKarts = #standingsEntries,
			})
		end
	end
	debug.profileend()

	local attrStart = Workspace:GetAttribute("OpenKartRaceStartTime")
	local raceStartServerTime = if type(attrStart) == "number" then attrStart else Workspace:GetServerTimeNow()
	-- race_gui.cpp:L882 lights the gauge on control || isOnMinNitroTime and never looks at the ground, so a burn
	-- that drains the reserve mid-air (kart.cpp:L2268 only withholds the speed) keeps the gauge open.
	local nitroGateOpen = Nitro.isControlEngaged(true, solverInput.accel, solverInput.brake) or tel.nitroBurning
	local finishTimeSec: number? = if localState.race.raceFinished and localState.race.finishTick >= 0
		then RaceState.getRaceElapsedSec(localState.race.finishTick)
		else nil
	local wwQuadIdx, wwBranchIdx = CheckManager.findNearestQuadOnGraph(
		activeTrack.drivelineQuadCenters,
		activeTrack.drivelineBranches,
		finalPos,
		wrongWayState.lastBranchIdx,
		wrongWayState.lastQuadIdx
	)
	wrongWayState.lastQuadIdx = if wwQuadIdx > 0 then wwQuadIdx else nil
	wrongWayState.lastBranchIdx = wwBranchIdx
	local trackDir, isForkNode = CheckManager.getDrivelineQuadDirection(
		activeTrack.drivelineQuadCenters,
		wwQuadIdx,
		activeTrack.drivelineBranches,
		wwBranchIdx
	)
	local kartForward = Math3D.quatRotateVec(finalRot, { x = 0, y = 0, z = 1 })
	local isInAnim = KartSolver.isRescuing(localState) or ItemEffectState.isDriverInputSuppressed(localState.itemEffect)
	local cfgRaceType = ClientSessionState.get().config.raceType
	-- Arena modes keep their own mode so the HUD hides the lap counter and the wrong-way sign there
	-- (race_gui.cpp:L1377 raceHasLaps; wrong-way checking is LinearWorld-only, linear_world.cpp:L304-L331).
	local hudRaceMode: RaceHudMath.RaceMode = if cfgRaceType == "FOLLOW_THE_LEADER"
			or cfgRaceType == "EASTER_EGG_HUNT"
			or cfgRaceType == "SOCCER"
			or cfgRaceType == "THREE_STRIKES"
			or cfgRaceType == "FREE_FOR_ALL"
			or cfgRaceType == "CAPTURE_THE_FLAG"
		then cfgRaceType
		else "NORMAL_RACE"
	local wrongWayActive = RaceHudMath.stepWrongWay(wrongWayState, {
		raceMode = hudRaceMode,
		dt = dt,
		linVel = localState.linVel,
		kartForward = kartForward,
		trackDir = trackDir,
		isForkNode = isForkNode,
		racePhase = localState.race.phase,
		raceFinished = localState.race.raceFinished,
		isInAnimation = isInAnim,
		isPaused = HudState.get().isPaused,
	})
	do
		local phase = localState.race.phase
		HudState.stepBoostBars(
			dt,
			phase == "TRACK_INTRO_PHASE" or phase == "READY_PHASE" or phase == "SET_PHASE",
			tel.skidState,
			tel.skidTier,
			tel.skidTimeSec,
			tel.nitroActive or tel.nitroBurning,
			profile.nitro.duration + profile.nitro.fadeOutTime,
			localState.maxSpeedState
		)
	end
	HudState.publish(
		finalPos.x,
		finalPos.z,
		interpSpeedMps,
		profile.maxSpeed,
		interpNitroEnergy,
		profile.nitro.max,
		tel.nitroActive or tel.nitroBurning,
		hudRaceMode,
		raceStartServerTime,
		localState.race.lap,
		CheckManager.getMonotonicCheckpoint(
			localState.race.lap,
			localState.race.nextCheckpoint,
			activeTrack.checkpoints
		),
		localProgress.lapDistance,
		localState.heldPowerup,
		localState.heldPowerupCount,
		nitroGateOpen,
		tel.plungerFaceTicks,
		standingsEntries,
		remoteMinimapPoses,
		localKartId,
		{
			racePhase = localState.race.phase,
			raceTick = localState.race.raceTick,
			raceElapsedSec = RaceState.getRaceElapsedSec(localState.race.raceTick),
			totalLaps = localTotalLaps,
			nextCheckpoint = localState.race.nextCheckpoint,
			raceFinished = localState.race.raceFinished,
			finishTimeSec = finishTimeSec,
			startupBoostMps = localState.race.startupBoostMps,
			startupBoostFired = localState.race.startupBoostFired,
			startupPenaltyTicks = localState.race.startupPenaltyTicks,
			rescueTicks = localState.rescueTicks,
			explosionTicks = if tel.effectType == ItemEffectState.EFFECT_EXPLOSION then tel.effectTicksRemaining else 0,
			resetSeq = lastResetSeq,
			wrongWay = wrongWayActive,
		},
		profile.kartId,
		localState.race.bestLapTicks
	)

	-- STK CameraNormal (src/graphics/camera/camera_normal.cpp:L77-L452) fed the same smoothed pose as
	-- the kart model, in STK space.
	local camera = Workspace.CurrentCamera
	local cameraDirFlat = Vector3.new(renderPose.LookVector.X, 0, renderPose.LookVector.Z)
	if camera then
		debug.profilebegin("OpenKart_Camera")
		local preset = SettingsSchema.getCameraPreset(activeCameraPreset)
		if camera.CameraType ~= Enum.CameraType.Scriptable then
			camera.CameraType = Enum.CameraType.Scriptable
		end
		camera.FieldOfView = SettingsSchema.getCameraFov(activeCameraPreset, ClientSettingsState.get().ui.fov)

		local camOut = CameraNormal.step(camState, {
			kartPos = finalPos,
			kartRot = finalRot,
			speedMps = interpSpeedMps,
			engineMaxSpeed = profile.maxSpeed,
			visualSkidRotation = interpYaw,
			lookBack = lookBack,
			ended = localState.race.raceFinished, -- local_player_controller.cpp:L265: CM_TYPE_END once finished
			exploding = localState.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION,
			raycast = if worldQuery ~= nil then worldQuery.raycast else nil,
		}, dt, KartTuning.camera, preset)
		local p2Visual = if sessionState.config.playMode == "LOCAL_2P" then remoteKartVisuals["local_p2"] else nil
		local p2Part = if p2Visual ~= nil then p2Visual.model.PrimaryPart else nil
		if p2Part ~= nil then
			camOut = CameraNormal.applyPartnerFraming(camOut, toVec3(renderPose.Position), toVec3(p2Part.Position))
		end
		-- Soccer ball camera (camera_normal.cpp:L371-L386), blended over the follow camera
		camOut = BallCamState.applyCamera(
			camOut,
			finalPos,
			finalRot,
			lookBack or localState.race.raceFinished,
			localState.itemEffect.effectType == ItemEffectState.EFFECT_EXPLOSION,
			if worldQuery ~= nil then worldQuery.raycast else nil,
			dt
		)
		local camPos = Vector3.new(camOut.position.x, camOut.position.y, camOut.position.z)
		camera.CFrame = CFrame.lookAt(
			camPos,
			Vector3.new(camOut.target.x, camOut.target.y, camOut.target.z),
			Vector3.new(camOut.up.x, camOut.up.y, camOut.up.z)
		)
		cameraWrittenFrame = cameraFrameId
		if VRSession.isActive() then
			-- Cockpit VR camera replaces the follow camera: the real head sits at the driver's eye.
			local effect = localState.itemEffect
			local terrain = localState.maxSpeedState.decreases["TERRAIN"]
			local audio = ClientSettingsState.get().audio
			VRSession.frame({
				dt = dt,
				visual = visuals,
				kartId = profile.kartId,
				kartCf = visuals.originCf,
				steer = localState.steer,
				onGround = localEffects.wheelsOnGround,
				speedMps = interpSpeedMps,
				maxSpeedMps = profile.maxSpeed,
				skidTier = tel.skidTier,
				drifting = tel.skidState == "SKID_ACCUMULATE_LEFT" or tel.skidState == "SKID_ACCUMULATE_RIGHT",
				nitroActive = tel.nitroActive,
				zipperTriggered = localEffects.zipperTriggered,
				itemHit = effect.effectType == ItemEffectState.EFFECT_EXPLOSION
					or tel.isSquashed == true
					or tel.plungerFaceTicks > 0,
				kartAnimation = KartSolver.isRescuing(localState)
					or (effect.effectType == ItemEffectState.EFFECT_EXPLOSION and effect.ticksRemaining > 0),
				offRoad = if terrain ~= nil and terrain.active then 1 - terrain.targetFraction else 0,
				shielded = tel.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD,
				sfxVolume = if audio.masterMuted then 0 else audio.sfxVolume,
				remoteVisuals = remoteKartVisuals,
				flyableInstances = flyableVisuals.instances,
			})
		end
		lastCamCFrame = camera.CFrame
		cameraDirFlat = Vector3.new(camera.CFrame.LookVector.X, 0, camera.CFrame.LookVector.Z)
		localPlayer:SetAttribute("DebugCamLookY", camOut.target.y)
		localPlayer:SetAttribute("DebugCamPitchDeg", math.deg(math.asin(math.clamp(camera.CFrame.LookVector.Y, -1, 1))))
		localPlayer:SetAttribute("DebugCamPosY", camera.CFrame.Position.Y)
		localPlayer:SetAttribute("DebugCamDistance", (camPos - renderPose.Position).Magnitude)
		localPlayer:SetAttribute("DebugKartPosY", renderPose.Position.Y)
		if tracing then
			local errPos = reconciler.errPos
			FrameTraceProbe.pushFrame({
				dt = dt,
				steps = frameSteps,
				alpha = alpha,
				tick = inputSeq,
				kartX = renderPose.Position.X,
				kartY = renderPose.Position.Y,
				kartZ = renderPose.Position.Z,
				camX = camPos.X,
				camY = camPos.Y,
				camZ = camPos.Z,
				camDistance = (camPos - renderPose.Position).Magnitude,
				fov = camera.FieldOfView,
				foreignCamWrite = foreignCamWrite,
				simMs = simMs,
				speed = Units.mpsToStudsPerSec(math.sqrt(localState.linVel.x ^ 2 + localState.linVel.z ^ 2)),
				correction = Math3D.len(errPos),
				replayed = frameReplayed,
			})
		end
		debug.profileend()
	end

	-- Debug HUD
	local modeLabel = if localOnlyMode
		then "LOCAL-ONLY [F8]"
		else string.format("REPLAY (err %.3fm | %dt)", lastCorrectionErrMeters, lastReplayedTicks)
	hud.title.Text = string.format("OPENKART TELEMETRY (120 Hz) | %s", modeLabel)
	local netStats = ClientNet.stats()
	hud.net.Text = string.format(
		"NET: RTT %3.0f ms | Reconciles/s %4.1f | Snapshot Rate %4.1f Hz (%4.0f B, loss %4.1f%%)",
		netStats.rttMs,
		netStats.rewindsPerSec,
		netStats.snapshotHz,
		netStats.snapshotBytes,
		netStats.lossPct
	)
	hud.netBuffer.Text = string.format(
		"Input Buffer %d ticks (target %d) | rate %.3f | input %d B | interp +%.0f ms | rewind: %s",
		netStats.minDepth,
		ClientLeadClock.TARGET_DEPTH_TICKS,
		netStats.leadRate,
		netStats.inputBytes,
		netStats.interpDelayMs,
		netGate.why
	)
	hud.netInput.Text = string.format(
		"Input->Sim %.1f/%.1f ms (p50/max) | Replay %.1f/%.1f ms (%dt) | Rewinds/s %.1f (deferred %.1f) | Late/Drop srv M%d L%d cli D%d",
		netStats.inputToSimMsP50,
		netStats.inputToSimMsMax,
		netStats.replayMsP50,
		netStats.replayMsMax,
		netStats.replayTicksMax,
		netStats.rewindsAllPerSec,
		netStats.deferredPerSec,
		netStats.srvMissed,
		netStats.srvLate,
		netStats.pulsesDropped
	)
	if IS_STUDIO then
		for key, value in netStats do
			Workspace:SetAttribute("OpenKartNet_" .. tostring(key), value :: number)
		end
	end

	local sps = Units.mpsToStudsPerSec(tel.speedMps)
	hud.speed.Text =
		string.format("SPEED: %6.2f m/s (%5.1f km/h | %5.1f st/s)", tel.speedMps, Units.mpsToKmh(tel.speedMps), sps)
	hud.slip.Text = string.format(
		"SLIP:  %5.1f deg  | CAP: %4.1f m/s | COMP: %.2f",
		math.deg(tel.maxSlipAngleRad),
		tel.currentMaxSpeed,
		tel.maxCompressionRatio
	)

	local tierLabel = if tel.skidTier == 2
		then "TIER 2 (RED)"
		elseif tel.skidTier == 1 then "TIER 1 (YELLOW)"
		else "TIER 0"
	hud.skid.Text = string.format("SKID:  %s | %s (%.2fs)", tierLabel, tel.skidState, tel.skidTimeSec)
	if tel.skidTier == 2 then
		hud.skid.TextColor3 = Color3.fromRGB(255, 85, 70)
	elseif tel.skidTier == 1 then
		hud.skid.TextColor3 = Color3.fromRGB(255, 215, 65)
	else
		hud.skid.TextColor3 = Color3.fromRGB(235, 235, 240)
	end

	local nitroTag = if tel.nitroActive then "ACTIVE" else "IDLE"
	hud.nitro.Text = string.format("NITRO: %4.1f / %4.1f [%s]", tel.nitroEnergy, tel.nitroMaxEnergy, nitroTag)
	if tel.nitroActive then
		hud.nitro.TextColor3 = Color3.fromRGB(90, 225, 255)
	elseif tel.nitroEnergy > 0 then
		hud.nitro.TextColor3 = Color3.fromRGB(165, 215, 255)
	else
		hud.nitro.TextColor3 = Color3.fromRGB(150, 158, 172)
	end

	local powerupName = ItemTuning.POWERUP_NAMES[localState.heldPowerup] or "NONE"
	local statusTags = ""
	if tel.attachmentType ~= ItemTuning.ATTACHMENT_NONE then
		local attName = ItemTuning.ATTACHMENT_NAMES[tel.attachmentType] or "ATTACH"
		statusTags ..= string.format(" [%s %.1fs]", attName, FixedStep.ticksToTime(tel.attachmentTicksLeft))
	end
	if tel.inputSuppressed then
		statusTags ..= string.format(" [EXPLODE %.1fs]", FixedStep.ticksToTime(tel.effectTicksRemaining))
	elseif tel.bubblegumTicks > 0 then
		statusTags ..= string.format(" [BUBBLE %.1fs]", FixedStep.ticksToTime(tel.bubblegumTicks))
	elseif tel.isSquashed then
		statusTags ..= string.format(" [SQUASH %.1fs]", FixedStep.ticksToTime(tel.effectTicksRemaining))
	end
	if tel.invulnerableTicks > 0 and not tel.inputSuppressed then
		statusTags ..= string.format(" [INVULN %.1fs]", FixedStep.ticksToTime(tel.invulnerableTicks))
	end
	if localItemWorld.switchTicks >= 0 then
		statusTags ..= string.format(" [SWITCH %.1fs]", FixedStep.ticksToTime(localItemWorld.switchTicks))
	end
	if tel.plungerFaceTicks > 0 then
		statusTags ..= string.format(" [PLUNGER_FACE %.1fs]", FixedStep.ticksToTime(tel.plungerFaceTicks))
	end
	if localState.heldPowerupCount > 0 then
		hud.item.Text = string.format("ITEM:  %s x%d%s", powerupName, localState.heldPowerupCount, statusTags)
		hud.item.TextColor3 = Color3.fromRGB(255, 225, 115)
	else
		hud.item.Text = string.format("ITEM:  NONE%s", statusTags)
		hud.item.TextColor3 = if statusTags ~= "" then Color3.fromRGB(255, 145, 220) else Color3.fromRGB(150, 158, 172)
	end

	local notice = if now < resetNoticeExpirySec then resetNoticeText else ""
	if notice ~= "" then
		hud.mat.Text = string.format("MAT:   %s | %s", tel.activeMaterialName, notice)
		hud.mat.TextColor3 = Color3.fromRGB(255, 95, 95)
	elseif tel.activeMaterialName == "sand.png" then
		hud.mat.Text = "MAT:   sand.png (50% SPEED CAP)"
		hud.mat.TextColor3 = Color3.fromRGB(255, 205, 90)
	elseif tel.activeMaterialName == "pyramidwall.jpg" then
		hud.mat.Text = "MAT:   pyramidwall.jpg (HIGH ADHESION)"
		hud.mat.TextColor3 = Color3.fromRGB(120, 230, 255)
	else
		hud.mat.Text = string.format("MAT:   %s", tel.activeMaterialName)
		hud.mat.TextColor3 = Color3.fromRGB(205, 225, 245)
	end

	if tel.isAirborne then
		hud.air.Text = string.format("STATE: AIRBORNE (0/4 wheels) | tick %d", localStepper:getTick())
		hud.air.TextColor3 = Color3.fromRGB(100, 215, 255)
	elseif tel.numWheelsOnGround < 4 then
		hud.air.Text =
			string.format("STATE: PARTIAL (%d/4 wheels) | tick %d", tel.numWheelsOnGround, localStepper:getTick())
		hud.air.TextColor3 = Color3.fromRGB(255, 185, 75)
	else
		hud.air.Text = string.format("STATE: GROUNDED (4/4 wheels) | tick %d", localStepper:getTick())
		hud.air.TextColor3 = Color3.fromRGB(115, 240, 145)
	end

	-- 3-vector / 3-angle camera drift diagnostic (heading, velocity with low-speed & reverse fallback, camera)
	local rawHdgFlat = Vector3.new(renderPose.LookVector.X, 0, renderPose.LookVector.Z)
	local headingDir = if rawHdgFlat.Magnitude > 1e-4 then rawHdgFlat.Unit else Vector3.new(0, 0, -1)
	local velRbx = Vector3.new(localState.linVel.x, 0, -localState.linVel.z)
	local velocityDir = headingDir
	local velMode = "VEL"
	if velRbx.Magnitude < KartTuning.physics.SLIP_SPEED_FLOOR then
		velMode = "LOW"
	elseif velRbx:Dot(headingDir) < 0 then
		velMode = "REV"
	else
		velocityDir = velRbx.Unit
	end
	local cameraDir = if cameraDirFlat.Magnitude > 1e-4 then cameraDirFlat.Unit else headingDir

	local angCamHdg = signedYawAngleDeg(headingDir, cameraDir)
	local angCamVel = signedYawAngleDeg(velocityDir, cameraDir)
	local skidHdgVel = signedYawAngleDeg(velocityDir, headingDir)
	hud.camDiag.Text = string.format(
		"CAM[%s]: a(C,H)=%+5.1f | a(C,V)=%+5.1f | a(H,V)=%+5.1f | vis=%+5.1f | err=%.2fm",
		velMode,
		angCamHdg,
		angCamVel,
		skidHdgVel,
		math.deg(interpYaw),
		Math3D.len(reconciler.errPos)
	)
end)

-- Camera ownership watchdog (CameraGuard). It runs right after the frame above every render step. If a race is live
-- and nothing wrote the camera this frame (a spectated kart still replicating, an error earlier in the frame, another
-- script switching the camera type), it takes the camera back and shows a safe view until the real code writes again.
RunService:BindToRenderStep("OpenKartCameraWatchdog", Enum.RenderPriority.Camera.Value + 2, function()
	local sessionState = ClientSessionState.get()
	local camera = Workspace.CurrentCamera
	if
		camera ~= nil
		and CameraGuard.needsRebind({
			phase = sessionState.phase,
			spectator = sessionState.spectator == true,
			vrActive = VRSession.isActive(),
			writtenThisFrame = cameraWrittenFrame == cameraFrameId,
			-- Stands down ONLY for a solo Artist Debug free-fly camera that is writing the camera itself
			artistFreeFly = ArtistDebugClient.watchdogPaused(),
		})
	then
		local part = visuals.model.PrimaryPart
		bindFallbackCamera(camera, if sessionState.spectator ~= true and part ~= nil then part.CFrame else nil)
	end
	cameraFrameId += 1
end)

-- Artist Debug mode (docs/artist-debug.md): the F7 menu, free-fly camera, kart flight request, check-line / driveline /
-- hidden-collision views and the quick-launch driver. Inert unless Artist Debug is on (or, for quick launch, in Studio).
ArtistDebugClient.init({
	getLocalRace = function()
		return localState.race
	end,
	getTrack = function()
		return activeTrack
	end,
	getTotalLaps = function()
		return localTotalLaps
	end,
})
