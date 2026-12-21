--!strict
-- src/client/GameHud.client.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_gui.cpp:L171-L266, L300-L487, L564-L784, L795-L1131,
-- src/states_screens/race_gui_base.cpp:L785-L1256 (STK 1.5)
-- Faithful mode-conditional STK RaceGUI port bound strictly to interpolated render state (HudState).
-- Blocked elements/sub-elements per docs/hud-spec.md remain explicitly inactive.

local GuiService = game:GetService("GuiService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local localPlayer = Players.LocalPlayer
local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaData = require(Shared.track.ArenaData)
local ArenaMinimap = require(Shared.hud.ArenaMinimap)
local ClassicSkin = require("./menu/ClassicSkin")
local ClientModeState = require("./ClientModeState")
local ClientRankingState = require("./ClientRankingState")
local ClientSessionState = require("./ClientSessionState")
local ClientSettingsState = require("./ClientSettingsState")
local FixedStep = require(Shared.sim.FixedStep)
local HudNotifications = require(Shared.hud.HudNotifications)
local HudState = require("./HudState")
local RadialGauge = require("./ui/RadialGauge")
local VRHudBridge = require("./vr/VRHudBridge")
local VRPanels = require("./vr/VRPanels")
local ItemTuning = require(Shared.ItemTuning)
local MatchResultsModel = require(Shared.hud.MatchResultsModel)
local MenuIcons = require(Shared.menu.MenuIcons)
local MusicCreditPopup = require("./MusicCreditPopup")
local RaceHudMath = require(Shared.hud.RaceHudMath)
local RaceModeTuning = require(Shared.race.modes.RaceModeTuning)
local RankingEngine = require(Shared.ranking.RankingEngine)
local ResponsiveUI = require("./ui/ResponsiveUI")
local RacePausedDialog = require("./menu/RacePausedDialog")
local RaceState = require(Shared.sim.RaceState)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local Standings = require(Shared.race.Standings)
local TeamColorState = require(Shared.kart.TeamColorState)
local TimeGapMath = require(Shared.hud.TimeGapMath)
local TrackRegistry = require(Shared.track.TrackRegistry)

local function getKartIconAsset(kartId: string?): string
	return SkinIconResolver.getKartIcon(kartId, ClientSettingsState.get().ui.skin)
end

-- Verified CC0 GUI icons (author: Alayan, stk-code data/gui/icons/licenses.txt:L193-L198; audited in assets/CREDITS.md)
local SPEED_BACK_ASSET = "rbxassetid://118820075105703"
local SPEED_FORE_ASSET = "rbxassetid://76789188667868"
local GAUGE_EMPTY_ASSET = "rbxassetid://86943125927894"
local GAUGE_FULL_ASSET = "rbxassetid://125310951299234"
local GAUGE_FULL_BRIGHT_ASSET = "rbxassetid://103689241713508"

-- Verified GPL 2.0 frame icon (Classic) / Cartoon bubble highlight routed via SkinIconResolver.getHudHighlightAsset(skin).
local ICONS_FRAME_ASSET = SkinIconResolver.getHudHighlightAsset("Classic")

-- Verified CC-BY-SA-3.0 plunger-in-face overlay (stk-assets/textures/plungerface.png rev 18627; credits in assets/CREDITS.md)
local PLUNGER_FACE_ASSET = "rbxassetid://86029430083812"

local RANK_ANIM_DURATION_SEC = 0.4 -- race_gui.cpp:L953
local RANK_MIN_SHRINK = 0.3 -- race_gui.cpp:L954

local makeRadialSlice = RadialGauge.slice

local function createBlockedSlot(parent: Instance, name: string, reason: string): Frame
	local slot = Instance.new("Frame")
	slot.Name = name
	slot.BackgroundTransparency = 1
	slot.Size = UDim2.fromOffset(0, 0)
	slot.Visible = false
	slot.Active = false
	slot:SetAttribute("BlockedReason", reason)
	slot.Parent = parent
	return slot
end

local function applyRect(frame: GuiObject, rect: RaceHudMath.HudRect)
	frame.Position = UDim2.fromOffset(rect.x, rect.y)
	frame.Size = UDim2.fromOffset(rect.width, rect.height)
end

local function setLineSegment(line: Frame, x0: number, y0: number, x1: number, y1: number, thickness: number)
	local dx = x1 - x0
	local dy = y1 - y0
	local len = math.sqrt(dx * dx + dy * dy)
	line.Position = UDim2.fromOffset(0.5 * (x0 + x1), 0.5 * (y0 + y1))
	line.Size = UDim2.fromOffset(math.max(1, math.floor(len + 0.5)), thickness)
	line.Rotation = math.deg(math.atan2(dy, dx))
end

local playerGui = localPlayer:WaitForChild("PlayerGui")
-- CoreUISafeInsets layer: the engine keeps the HUD clear of the Roblox top bar and device cutouts.
local gui = ResponsiveUI.createContentGui("OpenKartGameHud", 6) -- above the touch controls (5): STK draws the nitro meter over its button
gui.Parent = playerGui

local hudSafeRoot = Instance.new("Frame")
hudSafeRoot.Name = "HudSafeRoot"
hudSafeRoot.BackgroundTransparency = 1
hudSafeRoot.BorderSizePixel = 0
hudSafeRoot.Size = UDim2.fromScale(1, 1)
hudSafeRoot.Parent = gui

-- Usable HUD area (width, height) plus the top-bar height that sits above it. Falls back to the
-- legacy inset maths before the gui has been laid out.
local function getSafeArea(safeGui: ScreenGui): (number, number, number)
	local vrCanvas = VRPanels.canvasOf(safeGui)
	if vrCanvas ~= nil then
		return vrCanvas.X, vrCanvas.Y, 0 -- VR dash panel: the canvas is the whole usable area
	end
	local topBar = GuiService:GetGuiInset().Y
	local size = if safeGui.Enabled then safeGui.AbsoluteSize else Vector2.zero
	if size.X > 0 and size.Y > 0 then
		return size.X, size.Y, topBar
	end
	local camera = Workspace.CurrentCamera
	local vp = if camera then camera.ViewportSize else Vector2.new(1920, 1080)
	return vp.X, vp.Y - topBar, topBar
end

-- RaceGUIBase::drawPlungerInFace overlay (race_gui_base.cpp:L1263-L1335)
local plungerFaceOverlay = Instance.new("ImageLabel")
plungerFaceOverlay.Name = "PlungerInFaceOverlay"
plungerFaceOverlay.BackgroundTransparency = 1
plungerFaceOverlay.AnchorPoint = Vector2.new(0.5, 0.5)
plungerFaceOverlay.Position = UDim2.fromScale(0.5, 0.5)
plungerFaceOverlay.Size = UDim2.fromScale(0.45, 0.6)
plungerFaceOverlay.ScaleType = Enum.ScaleType.Fit
plungerFaceOverlay.Image = PLUNGER_FACE_ASSET
plungerFaceOverlay.ZIndex = 50
plungerFaceOverlay.Visible = false
plungerFaceOverlay.Parent = gui

-- VR: the head is turned past the "Rear fire angle", so shots now go backwards (stk-vr-1.5 vr_hud.cpp:L170-L181).
local rearFireLabel = Instance.new("TextLabel")
rearFireLabel.Name = "VrRearFire"
rearFireLabel.AnchorPoint = Vector2.new(0.5, 0)
rearFireLabel.Position = UDim2.fromScale(0.5, 0.35)
rearFireLabel.Size = UDim2.fromScale(0.3, 0.07)
rearFireLabel.BackgroundColor3 = Color3.fromRGB(230, 120, 0)
rearFireLabel.BackgroundTransparency = 0.33
rearFireLabel.BorderSizePixel = 0
rearFireLabel.Font = Enum.Font.GothamBold
rearFireLabel.Text = "REAR FIRE"
rearFireLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
rearFireLabel.TextScaled = true
rearFireLabel.ZIndex = 49
rearFireLabel.Visible = false
rearFireLabel.Parent = gui

-- Bindable Element #1: Speedometer (speedback.png + 8-segment speedfore.png, race_gui.cpp:L1011-L1131)
local speedRoot = Instance.new("Frame")
speedRoot.Name = "Speedometer"
speedRoot.BackgroundTransparency = 1
speedRoot.BorderSizePixel = 0
speedRoot.Parent = hudSafeRoot

local speedBack = Instance.new("ImageLabel")
speedBack.Name = "Background"
speedBack.BackgroundTransparency = 1
speedBack.BorderSizePixel = 0
speedBack.Size = UDim2.fromScale(1, 1)
speedBack.Image = SPEED_BACK_ASSET
speedBack.ScaleType = Enum.ScaleType.Stretch
speedBack.ZIndex = 1
speedBack.Parent = speedRoot

local speedHalf1 = makeRadialSlice(
	speedRoot,
	"ForegroundHalf1",
	SPEED_FORE_ASSET,
	RaceHudMath.SPEED_CENTER_X,
	RaceHudMath.SPEED_CENTER_Y,
	2
)
local speedHalf2 = makeRadialSlice(
	speedRoot,
	"ForegroundHalf2",
	SPEED_FORE_ASSET,
	RaceHudMath.SPEED_CENTER_X,
	RaceHudMath.SPEED_CENTER_Y,
	2
)

-- Bindable Element #2: Gauge-Center Rank Digit (race_gui.cpp:L914-L1001, Standings.lua)
local rankLabel = Instance.new("TextLabel")
rankLabel.Name = "RankDigit"
rankLabel.BackgroundTransparency = 1
rankLabel.BorderSizePixel = 0
rankLabel.AnchorPoint = Vector2.new(0.5, 0.5)
rankLabel.Font = Enum.Font.GothamBlack
rankLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
rankLabel.TextStrokeColor3 = Color3.fromRGB(12, 14, 18)
rankLabel.TextStrokeTransparency = 0.0
rankLabel.TextScaled = false
rankLabel.Text = "1"
rankLabel.ZIndex = 4
rankLabel.Parent = hudSafeRoot

-- Bindable Element #3: Nitro Energy Meter (gauge_empty.png + 5-segment gauge_full[_bright].png, race_gui.cpp:L795-L886)
local energyRoot = Instance.new("Frame")
energyRoot.Name = "EnergyMeter"
energyRoot.BackgroundTransparency = 1
energyRoot.BorderSizePixel = 0
energyRoot.Parent = hudSafeRoot

local energyBack = Instance.new("ImageLabel")
energyBack.Name = "Background"
energyBack.BackgroundTransparency = 1
energyBack.BorderSizePixel = 0
energyBack.Size = UDim2.fromScale(1, 1)
energyBack.Image = GAUGE_EMPTY_ASSET
energyBack.ScaleType = Enum.ScaleType.Stretch
energyBack.ZIndex = 1
energyBack.Parent = energyRoot

local energyFill = makeRadialSlice(
	energyRoot,
	"ForegroundFill",
	GAUGE_FULL_ASSET,
	RaceHudMath.NITRO_CENTER_X,
	RaceHudMath.NITRO_CENTER_Y,
	2
)
createBlockedSlot(energyRoot, "NitroCoinTargetSlot", "Blocked: Challenge coin target mode unbuilt (P3)")

-- Bindable Element #4: Global Elapsed Race Timer (top right, race_gui.cpp:L415-L487)
local timerLabel = Instance.new("TextLabel")
timerLabel.Name = "GlobalTimer"
timerLabel.BackgroundTransparency = 1
timerLabel.BorderSizePixel = 0
timerLabel.Font = Enum.Font.Code
timerLabel.TextXAlignment = Enum.TextXAlignment.Right
timerLabel.TextYAlignment = Enum.TextYAlignment.Center
timerLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
timerLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
timerLabel.TextStrokeTransparency = 0.0
timerLabel.TextScaled = true
timerLabel.Text = "00:00.000"
timerLabel.ZIndex = 4
timerLabel.Parent = hudSafeRoot

-- Lap Counter (top right under timer, race_gui.cpp:L1287-L1292)
local lapLabel = Instance.new("TextLabel")
lapLabel.Name = "LapCounter"
lapLabel.BackgroundTransparency = 1
lapLabel.BorderSizePixel = 0
lapLabel.Font = Enum.Font.GothamBlack
lapLabel.TextXAlignment = Enum.TextXAlignment.Right
lapLabel.TextYAlignment = Enum.TextYAlignment.Center
lapLabel.TextColor3 = Color3.fromRGB(255, 232, 130)
lapLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
lapLabel.TextStrokeTransparency = 0.0
lapLabel.TextScaled = true
lapLabel.Text = "Lap 1 / 5"
lapLabel.Visible = false
lapLabel.ZIndex = 4
lapLabel.Parent = hudSafeRoot

local localRankPill = Instance.new("TextLabel")
localRankPill.Name = "LocalRankPill"
localRankPill.BackgroundColor3 = Color3.fromRGB(16, 22, 34)
localRankPill.BackgroundTransparency = 0.25
localRankPill.BorderSizePixel = 0
localRankPill.Font = Enum.Font.GothamBold
localRankPill.TextColor3 = Color3.fromRGB(255, 222, 105)
localRankPill.TextStrokeColor3 = Color3.fromRGB(10, 12, 18)
localRankPill.TextStrokeTransparency = 0.2
localRankPill.TextSize = 13
localRankPill.Text = ""
localRankPill.ZIndex = 4
localRankPill.Visible = false
localRankPill.Parent = hudSafeRoot
local localRankCorner = Instance.new("UICorner")
localRankCorner.CornerRadius = UDim.new(0.4, 0)
localRankCorner.Parent = localRankPill

-- Mode banner under the timer: "Follow the leader!" at GO, elimination notice, egg hunt result (HUD text only,
-- no off-site references; strings from follow_the_leader.cpp / race_gui_base.cpp:L771).
local modeMessageLabel = Instance.new("TextLabel")
modeMessageLabel.Name = "ModeMessage"
modeMessageLabel.BackgroundTransparency = 1
modeMessageLabel.BorderSizePixel = 0
modeMessageLabel.Font = Enum.Font.GothamBlack
modeMessageLabel.TextScaled = true
modeMessageLabel.TextColor3 = Color3.fromRGB(255, 232, 130)
modeMessageLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
modeMessageLabel.TextStrokeTransparency = 0.0
modeMessageLabel.AnchorPoint = Vector2.new(0.5, 0)
modeMessageLabel.Position = UDim2.fromScale(0.5, 0.16)
modeMessageLabel.Size = UDim2.fromScale(0.6, 0.07)
modeMessageLabel.Text = ""
modeMessageLabel.Visible = false
modeMessageLabel.ZIndex = 21
modeMessageLabel.Parent = hudSafeRoot
local modeMessageLimit = Instance.new("UITextSizeConstraint")
modeMessageLimit.MaxTextSize = 44
modeMessageLimit.MinTextSize = 12
modeMessageLimit.Parent = modeMessageLabel

-- Ready/Set/Go + Start Boost / Lap Toast Banner (race_gui_base.cpp:L734-L779, linear_world.cpp:L414-L461)
local countdownLabel = Instance.new("TextLabel")
countdownLabel.Name = "ReadySetGoBanner"
countdownLabel.BackgroundTransparency = 1
countdownLabel.BorderSizePixel = 0
countdownLabel.Font = Enum.Font.GothamBlack
countdownLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
countdownLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 18)
countdownLabel.TextStrokeTransparency = 0.0
countdownLabel.TextScaled = true
countdownLabel.Text = ""
countdownLabel.Visible = false
countdownLabel.ZIndex = 20
countdownLabel.Parent = hudSafeRoot

local subBannerLabel = Instance.new("TextLabel")
subBannerLabel.Name = "RaceSubBanner"
subBannerLabel.BackgroundTransparency = 1
subBannerLabel.BorderSizePixel = 0
subBannerLabel.Font = Enum.Font.GothamBold
subBannerLabel.TextColor3 = Color3.fromRGB(255, 220, 75)
subBannerLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 18)
subBannerLabel.TextStrokeTransparency = 0.0
subBannerLabel.TextScaled = true
subBannerLabel.Text = ""
subBannerLabel.Visible = false
subBannerLabel.ZIndex = 20
subBannerLabel.Parent = hudSafeRoot

-- Centered "WRONG WAY!" banner (race_gui_base.cpp:L298-L350, linear_world.cpp:L1094-L1101)
local wrongWayLabel = Instance.new("TextLabel")
wrongWayLabel.Name = "WrongWayBanner"
wrongWayLabel.BackgroundTransparency = 1
wrongWayLabel.BorderSizePixel = 0
wrongWayLabel.TextScaled = true
wrongWayLabel.TextXAlignment = Enum.TextXAlignment.Center
wrongWayLabel.TextYAlignment = Enum.TextYAlignment.Center
wrongWayLabel.Text = RaceHudMath.WRONG_WAY_TEXT
wrongWayLabel.Visible = false
wrongWayLabel.ZIndex = 22
ClassicSkin.applyHeaderGradient(wrongWayLabel)
wrongWayLabel.Parent = hudSafeRoot

local wrongWayOutline = Instance.new("UIStroke")
wrongWayOutline.Name = "Outline"
wrongWayOutline.ApplyStrokeMode = Enum.ApplyStrokeMode.Contextual
wrongWayOutline.Color = Color3.fromRGB(28, 12, 0)
wrongWayOutline.Thickness = 2.5
wrongWayOutline.Parent = wrongWayLabel

local function applyWrongWayTheme(skin: SettingsSchema.SkinName, variant: SettingsSchema.SkinVariantName)
	local pal = ClassicSkin.getPalette(variant)
	if (skin :: string) == "Cartoon" then
		wrongWayLabel.Font = Enum.Font.Cartoon
		wrongWayLabel.TextStrokeColor3 = Color3.fromRGB(12, 12, 16)
		wrongWayLabel.TextStrokeTransparency = 0.0
		wrongWayOutline.Color = Color3.fromRGB(12, 12, 16)
		wrongWayOutline.Thickness = 3.5
	else
		wrongWayLabel.Font = ClassicSkin.FONT_TITLE
		wrongWayLabel.TextStrokeColor3 = Color3.fromRGB(45, 18, 0)
		wrongWayLabel.TextStrokeTransparency = 0.0
		wrongWayOutline.Color = Color3.fromRGB(28, 12, 0)
		wrongWayOutline.Thickness = 2.5
	end
	local grad = wrongWayLabel:FindFirstChildOfClass("UIGradient")
	if grad then
		grad.Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, pal.headerTop),
			ColorSequenceKeypoint.new(1, pal.headerBottom),
		})
		grad.Rotation = 90
	end
end

local function sendReturnToMenu()
	ClientModeState.clear()
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local cmd = if remotes then remotes:FindFirstChild("SessionCommand") else nil
	if cmd and cmd:IsA("RemoteEvent") then
		cmd:FireServer("RETURN_TO_MENU")
	end
end

local function sendLeaveLobby()
	ClientModeState.clear()
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local lobbyCmd = if remotes then remotes:FindFirstChild("LobbyCommand") else nil
	if lobbyCmd and lobbyCmd:IsA("RemoteEvent") then
		lobbyCmd:FireServer("LEAVE_LOBBY")
	else
		sendReturnToMenu()
	end
end

local function sendReturnToLobby()
	ClientModeState.clear()
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local lobbyCmd = if remotes then remotes:FindFirstChild("LobbyCommand") else nil
	if lobbyCmd and lobbyCmd:IsA("RemoteEvent") then
		lobbyCmd:FireServer("RETURN_TO_LOBBY")
	else
		sendReturnToMenu()
	end
end

local function sendRestartRace()
	if ClientSessionState.get().inLobbySession then
		return
	end
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local cmd = if remotes then remotes:FindFirstChild("SessionCommand") else nil
	if cmd and cmd:IsA("RemoteEvent") then
		cmd:FireServer("START_RACE", ClientSessionState.get().config)
	end
end

-- STK bottom-center 2-line fastest-lap banner (linear_world.cpp:L561-L567, race_gui_base.cpp:L270-L320)
local fastestLapBanner = Instance.new("TextLabel")
fastestLapBanner.Name = "FastestLapBanner"
fastestLapBanner.BackgroundTransparency = 1
fastestLapBanner.AnchorPoint = Vector2.new(0.5, 1)
fastestLapBanner.Position = UDim2.new(0.5, 0, 1, -34)
fastestLapBanner.Size = UDim2.fromOffset(540, 58)
fastestLapBanner.Font = ClassicSkin.FONT_BODY
fastestLapBanner.TextSize = 22
fastestLapBanner.TextColor3 = Color3.fromRGB(255, 255, 255)
fastestLapBanner.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
fastestLapBanner.TextStrokeTransparency = 0.0
fastestLapBanner.TextYAlignment = Enum.TextYAlignment.Bottom
fastestLapBanner.Visible = false
fastestLapBanner.ZIndex = 18
fastestLapBanner.Parent = hudSafeRoot

-- STK 1.5 RacePausedDialog (replaces legacy pauseModal)
local noopConn = function(_c: RBXScriptConnection) end
local pauseDialog = RacePausedDialog.create({
	onExitRace = function()
		if ClientSessionState.get().inLobbySession then
			sendLeaveLobby()
		else
			sendReturnToMenu()
		end
	end,
	onBackToLobby = sendReturnToLobby,
	onSetupNewRace = function()
		ClientSessionState.setPendingMenuScreen("MODE")
		sendReturnToMenu()
	end,
	onRestartRace = sendRestartRace,
})

HudState.setPauseHandler(function()
	local sess = ClientSessionState.get()
	if sess.phase ~= "RACING" or sess.spectator == true or HudState.get().raceFinished then
		return
	end
	pauseDialog.toggle()
end)
local lastPauseResetSeq = -1

-- 1:1 STK Race Results Screen (data/gui/screens/race_result.stkgui + src/states_screens/race_result_gui.cpp)
local finishCard = Instance.new("Frame")
finishCard.Name = "FinishBanner"
finishCard.AnchorPoint = Vector2.new(0.5, 0.5)
finishCard.Position = UDim2.fromScale(0.5, 0.5)
finishCard.Size = UDim2.fromScale(0.86, 0.80)
finishCard.BackgroundTransparency = 1
finishCard.BorderSizePixel = 0
finishCard.Visible = false
finishCard.ZIndex = 25
finishCard.Parent = hudSafeRoot

local finishTitle = Instance.new("TextLabel")
finishTitle.Name = "Title"
finishTitle.BackgroundTransparency = 1
finishTitle.Position = UDim2.fromOffset(0, 0)
finishTitle.Size = UDim2.new(1, 0, 0, 38)
finishTitle.TextScaled = true
finishTitle.Text = "Race Results"
finishTitle.ZIndex = 26
ClassicSkin.applyHeaderGradient(finishTitle)
finishTitle.Parent = finishCard

local finishOutcomeBanner = Instance.new("TextLabel")
finishOutcomeBanner.Name = "OutcomeBanner"
finishOutcomeBanner.BackgroundTransparency = 1
finishOutcomeBanner.Position = UDim2.fromOffset(0, 40)
finishOutcomeBanner.Size = UDim2.new(1, 0, 0, 38)
finishOutcomeBanner.Font = ClassicSkin.FONT_TITLE
finishOutcomeBanner.TextScaled = true
finishOutcomeBanner.TextColor3 = Color3.fromRGB(255, 255, 255)
finishOutcomeBanner.TextStrokeColor3 = Color3.fromRGB(16, 18, 26)
finishOutcomeBanner.TextStrokeTransparency = 0.1
finishOutcomeBanner.Text = ""
finishOutcomeBanner.Visible = false
finishOutcomeBanner.ZIndex = 27
finishOutcomeBanner.Parent = finishCard

local resultsTableBox =
	ClassicSkin.makeGlassBox(finishCard, "ResultsTableBox", UDim2.fromOffset(0, 52), UDim2.new(0.66, -8, 1, -114), 25)

local resultsHeader = Instance.new("Frame")
resultsHeader.Name = "HeaderRow"
resultsHeader.BackgroundTransparency = 1
resultsHeader.Position = UDim2.fromOffset(12, 8)
resultsHeader.Size = UDim2.new(1, -24, 0, 26)
resultsHeader.ZIndex = 26
resultsHeader.Parent = resultsTableBox

local function makeHeaderCell(
	name: string,
	text: string,
	xScale: number,
	wScale: number,
	align: Enum.TextXAlignment
): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.Name = name
	lbl.BackgroundTransparency = 1
	lbl.Position = UDim2.fromScale(xScale, 0)
	lbl.Size = UDim2.fromScale(wScale, 1)
	lbl.Font = ClassicSkin.FONT_TITLE
	lbl.TextSize = 15
	lbl.TextColor3 = ClassicSkin.COLOR_HEADER_BOTTOM
	lbl.TextStrokeColor3 = Color3.fromRGB(45, 18, 0)
	lbl.TextStrokeTransparency = 0.2
	lbl.TextXAlignment = align
	lbl.Text = text
	lbl.ZIndex = 27
	lbl.Parent = resultsHeader
	return lbl
end
local posColHeader = makeHeaderCell("PosCol", "Pos", 0.00, 0.11, Enum.TextXAlignment.Left)
local nameColHeader = makeHeaderCell("NameCol", "Kart", 0.18, 0.36, Enum.TextXAlignment.Left)
local timeColHeader = makeHeaderCell("TimeCol", "Finish Time", 0.54, 0.24, Enum.TextXAlignment.Right)
local bestColHeader = makeHeaderCell("BestCol", "Best Lap", 0.78, 0.22, Enum.TextXAlignment.Right)
local ratingColHeader = makeHeaderCell("RatingCol", "Rating", 0.80, 0.20, Enum.TextXAlignment.Right)
ratingColHeader.Visible = false

-- Scrolls so a full grid of racers stays reachable on short phone screens (rows are 38 px apart).
local resultsRowsArea = Instance.new("ScrollingFrame")
resultsRowsArea.Name = "RowsArea"
resultsRowsArea.BackgroundTransparency = 1
resultsRowsArea.BorderSizePixel = 0
resultsRowsArea.ClipsDescendants = true
resultsRowsArea.ScrollingDirection = Enum.ScrollingDirection.Y
resultsRowsArea.ScrollBarThickness = 6
resultsRowsArea.ElasticBehavior = Enum.ElasticBehavior.Never
resultsRowsArea.CanvasSize = UDim2.fromOffset(0, 0)
resultsRowsArea.Position = UDim2.fromOffset(10, 38)
resultsRowsArea.Size = UDim2.new(1, -20, 1, -48)
resultsRowsArea.ZIndex = 26
resultsRowsArea.Parent = resultsTableBox

type ResultRowWidget = {
	container: Frame,
	bg: Frame,
	posLabel: TextLabel,
	icon: ImageLabel,
	nameLabel: TextLabel,
	timeLabel: TextLabel,
	bestLapLabel: TextLabel,
	ratingLabel: TextLabel,
}
local resultRows: { ResultRowWidget } = {}
local finishShownAtSec: number? = nil

local function getOrCreateResultRow(idx: number): ResultRowWidget
	local existing = resultRows[idx]
	if existing then
		return existing
	end
	local container = Instance.new("Frame")
	container.Name = "ResultRow_" .. tostring(idx)
	container.BackgroundTransparency = 1
	container.Size = UDim2.new(1, 0, 0, 34)
	container.ZIndex = 27
	container.Parent = resultsRowsArea

	local bg = Instance.new("Frame")
	bg.Name = "Bg"
	bg.Size = UDim2.fromScale(1, 1)
	bg.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	bg.BackgroundTransparency = 0.88
	bg.BorderSizePixel = 0
	bg.ZIndex = 27
	bg.Parent = container
	local bgCorner = Instance.new("UICorner")
	bgCorner.CornerRadius = UDim.new(0, 6)
	bgCorner.Parent = bg

	local posLabel = Instance.new("TextLabel")
	posLabel.Name = "Pos"
	posLabel.BackgroundTransparency = 1
	posLabel.Position = UDim2.fromScale(0.01, 0)
	posLabel.Size = UDim2.fromScale(0.10, 1)
	posLabel.Font = ClassicSkin.FONT_TITLE
	posLabel.TextSize = 16
	posLabel.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	posLabel.TextStrokeTransparency = 0.25
	posLabel.TextXAlignment = Enum.TextXAlignment.Left
	posLabel.ZIndex = 28
	posLabel.Parent = container

	local icon = Instance.new("ImageLabel")
	icon.Name = "KartIcon"
	icon.BackgroundTransparency = 1
	icon.Position = UDim2.new(0.11, 0, 0.5, -14)
	icon.Size = UDim2.fromOffset(28, 28)
	icon.ScaleType = Enum.ScaleType.Fit
	icon.ZIndex = 28
	icon.Parent = container

	local nameLabel = Instance.new("TextLabel")
	nameLabel.Name = "RacerName"
	nameLabel.BackgroundTransparency = 1
	nameLabel.Position = UDim2.fromScale(0.18, 0)
	nameLabel.Size = UDim2.fromScale(0.36, 1)
	nameLabel.Font = ClassicSkin.FONT_BODY
	nameLabel.TextSize = 16
	nameLabel.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	nameLabel.TextStrokeTransparency = 0.35
	nameLabel.TextXAlignment = Enum.TextXAlignment.Left
	nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
	nameLabel.ZIndex = 28
	nameLabel.Parent = container

	local timeLabel = Instance.new("TextLabel")
	timeLabel.Name = "FinishTime"
	timeLabel.BackgroundTransparency = 1
	timeLabel.Position = UDim2.fromScale(0.54, 0)
	timeLabel.Size = UDim2.fromScale(0.24, 1)
	timeLabel.Font = Enum.Font.Code
	timeLabel.TextSize = 15
	timeLabel.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	timeLabel.TextStrokeTransparency = 0.35
	timeLabel.TextXAlignment = Enum.TextXAlignment.Right
	timeLabel.ZIndex = 28
	timeLabel.Parent = container

	local bestLapLabel = Instance.new("TextLabel")
	bestLapLabel.Name = "BestLap"
	bestLapLabel.BackgroundTransparency = 1
	bestLapLabel.Position = UDim2.fromScale(0.78, 0)
	bestLapLabel.Size = UDim2.fromScale(0.21, 1)
	bestLapLabel.Font = Enum.Font.Code
	bestLapLabel.TextSize = 15
	bestLapLabel.TextColor3 = Color3.fromRGB(255, 225, 110)
	bestLapLabel.TextStrokeTransparency = 0.35
	bestLapLabel.TextXAlignment = Enum.TextXAlignment.Right
	bestLapLabel.ZIndex = 28
	bestLapLabel.Parent = container

	local ratingLabel = Instance.new("TextLabel")
	ratingLabel.Name = "RatingDelta"
	ratingLabel.BackgroundTransparency = 1
	ratingLabel.Position = UDim2.fromScale(0.80, 0)
	ratingLabel.Size = UDim2.fromScale(0.19, 1)
	ratingLabel.Font = ClassicSkin.FONT_TITLE
	ratingLabel.TextSize = 14
	ratingLabel.TextColor3 = Color3.fromRGB(235, 240, 250)
	ratingLabel.TextStrokeTransparency = 0.3
	ratingLabel.TextXAlignment = Enum.TextXAlignment.Right
	ratingLabel.TextTruncate = Enum.TextTruncate.AtEnd
	ratingLabel.Visible = false
	ratingLabel.ZIndex = 28
	ratingLabel.Parent = container

	local row: ResultRowWidget = {
		container = container,
		bg = bg,
		posLabel = posLabel,
		icon = icon,
		nameLabel = nameLabel,
		timeLabel = timeLabel,
		bestLapLabel = bestLapLabel,
		ratingLabel = ratingLabel,
	}
	resultRows[idx] = row
	return row
end

local resultsInfoBox =
	ClassicSkin.makeGlassBox(finishCard, "ResultsInfoBox", UDim2.new(0.66, 8, 0, 52), UDim2.new(0.34, -8, 1, -114), 25)

-- Team mode results container (Soccer & Capture The Flag), positioned strictly below OutcomeBanner (y = 86).
local teamResultsArea = Instance.new("Frame")
teamResultsArea.Name = "TeamResultsArea"
teamResultsArea.BackgroundTransparency = 1
teamResultsArea.BorderSizePixel = 0
teamResultsArea.Position = UDim2.fromOffset(0, 86)
teamResultsArea.Size = UDim2.new(1, 0, 1, -142)
teamResultsArea.Visible = false
teamResultsArea.ZIndex = 25
teamResultsArea.Parent = finishCard

local finalScoreBar =
	ClassicSkin.makeGlassBox(teamResultsArea, "FinalScoreBar", UDim2.fromOffset(0, 0), UDim2.new(1, 0, 0, 44), 26)
local redScoreSwatch = Instance.new("Frame")
redScoreSwatch.Name = "RedSwatch"
redScoreSwatch.BackgroundColor3 = Color3.fromRGB(196, 44, 40)
redScoreSwatch.BorderSizePixel = 0
redScoreSwatch.Position = UDim2.fromOffset(14, 10)
redScoreSwatch.Size = UDim2.fromOffset(24, 24)
redScoreSwatch.ZIndex = 27
redScoreSwatch.Parent = finalScoreBar
local redSwatchCorner = Instance.new("UICorner")
redSwatchCorner.CornerRadius = UDim.new(0, 5)
redSwatchCorner.Parent = redScoreSwatch

local blueScoreSwatch = Instance.new("Frame")
blueScoreSwatch.Name = "BlueSwatch"
blueScoreSwatch.BackgroundColor3 = Color3.fromRGB(40, 92, 204)
blueScoreSwatch.BorderSizePixel = 0
blueScoreSwatch.AnchorPoint = Vector2.new(1, 0)
blueScoreSwatch.Position = UDim2.new(1, -14, 0, 10)
blueScoreSwatch.Size = UDim2.fromOffset(24, 24)
blueScoreSwatch.ZIndex = 27
blueScoreSwatch.Parent = finalScoreBar
local blueSwatchCorner = Instance.new("UICorner")
blueSwatchCorner.CornerRadius = UDim.new(0, 5)
blueSwatchCorner.Parent = blueScoreSwatch

local finalScoreLabel = Instance.new("TextLabel")
finalScoreLabel.Name = "FinalScoreLabel"
finalScoreLabel.BackgroundTransparency = 1
finalScoreLabel.Position = UDim2.fromOffset(48, 0)
finalScoreLabel.Size = UDim2.new(1, -96, 1, 0)
finalScoreLabel.Font = ClassicSkin.FONT_TITLE
finalScoreLabel.TextSize = 24
finalScoreLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
finalScoreLabel.TextStrokeTransparency = 0.2
finalScoreLabel.Text = "Red 0  —  0 Blue"
finalScoreLabel.ZIndex = 27
finalScoreLabel.Parent = finalScoreBar

type TeamRowWidget = {
	container: Frame,
	bg: Frame,
	icon: ImageLabel,
	nameLabel: TextLabel,
	stat1Label: TextLabel,
	stat2Label: TextLabel,
	stat3Label: TextLabel,
}

type TeamPanelWidget = {
	box: ImageLabel,
	headerCol1: TextLabel,
	headerCol2: TextLabel,
	headerCol3: TextLabel,
	scroll: ScrollingFrame,
	rows: { TeamRowWidget },
}

local function makeTeamPanel(name: string, titleText: string, accentColor: Color3, xScale: number): TeamPanelWidget
	local box =
		ClassicSkin.makeGlassBox(teamResultsArea, name, UDim2.new(xScale, 0, 0, 52), UDim2.new(0.49, 0, 1, -52), 25)
	local banner = Instance.new("Frame")
	banner.Name = "TeamHeader"
	banner.BackgroundColor3 = accentColor
	banner.BackgroundTransparency = 0.15
	banner.BorderSizePixel = 0
	banner.Position = UDim2.fromOffset(8, 8)
	banner.Size = UDim2.new(1, -16, 0, 28)
	banner.ZIndex = 26
	banner.Parent = box
	local bCorner = Instance.new("UICorner")
	bCorner.CornerRadius = UDim.new(0, 6)
	bCorner.Parent = banner

	local bLbl = Instance.new("TextLabel")
	bLbl.Name = "TeamName"
	bLbl.BackgroundTransparency = 1
	bLbl.Size = UDim2.fromScale(1, 1)
	bLbl.Font = ClassicSkin.FONT_TITLE
	bLbl.TextSize = 16
	bLbl.TextColor3 = Color3.fromRGB(255, 255, 255)
	bLbl.TextStrokeTransparency = 0.25
	bLbl.Text = titleText
	bLbl.ZIndex = 27
	bLbl.Parent = banner

	local colRow = Instance.new("Frame")
	colRow.Name = "Cols"
	colRow.BackgroundTransparency = 1
	colRow.Position = UDim2.fromOffset(10, 40)
	colRow.Size = UDim2.new(1, -20, 0, 20)
	colRow.ZIndex = 26
	colRow.Parent = box

	local function colLbl(cName: string, text: string, x: number, w: number, align: Enum.TextXAlignment): TextLabel
		local l = Instance.new("TextLabel")
		l.Name = cName
		l.BackgroundTransparency = 1
		l.Position = UDim2.fromScale(x, 0)
		l.Size = UDim2.fromScale(w, 1)
		l.Font = ClassicSkin.FONT_TITLE
		l.TextSize = 13
		l.TextColor3 = ClassicSkin.COLOR_HEADER_BOTTOM
		l.TextXAlignment = align
		l.Text = text
		l.ZIndex = 27
		l.Parent = colRow
		return l
	end
	colLbl("KartCol", "Kart", 0.00, 0.48, Enum.TextXAlignment.Left)
	local headerCol1 = colLbl("Stat1Col", "Goals", 0.48, 0.16, Enum.TextXAlignment.Right)
	local headerCol2 = colLbl("Stat2Col", "Ret/Tag", 0.64, 0.18, Enum.TextXAlignment.Right)
	local headerCol3 = colLbl("Stat3Col", "Pts", 0.82, 0.18, Enum.TextXAlignment.Right)

	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "Rows"
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ClipsDescendants = true
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.ScrollBarThickness = 5
	scroll.CanvasSize = UDim2.fromOffset(0, 0)
	scroll.Position = UDim2.fromOffset(8, 62)
	scroll.Size = UDim2.new(1, -16, 1, -68)
	scroll.ZIndex = 26
	scroll.Parent = box

	return {
		box = box,
		headerCol1 = headerCol1,
		headerCol2 = headerCol2,
		headerCol3 = headerCol3,
		scroll = scroll,
		rows = {},
	}
end

local redTeamPanel = makeTeamPanel("RedTeamPanel", "Red Team", Color3.fromRGB(196, 44, 40), 0.00)
local blueTeamPanel = makeTeamPanel("BlueTeamPanel", "Blue Team", Color3.fromRGB(40, 92, 204), 0.51)

local function getOrCreateTeamRow(panel: TeamPanelWidget, idx: number): TeamRowWidget
	local existing = panel.rows[idx]
	if existing then
		return existing
	end
	local container = Instance.new("Frame")
	container.Name = "TeamRow_" .. tostring(idx)
	container.BackgroundTransparency = 1
	container.Position = UDim2.fromOffset(0, (idx - 1) * 32)
	container.Size = UDim2.new(1, 0, 0, 30)
	container.ZIndex = 27
	container.Parent = panel.scroll

	local bg = Instance.new("Frame")
	bg.Name = "Bg"
	bg.Size = UDim2.fromScale(1, 1)
	bg.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	bg.BackgroundTransparency = 0.88
	bg.BorderSizePixel = 0
	bg.ZIndex = 27
	bg.Parent = container
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, 5)
	c.Parent = bg

	local icon = Instance.new("ImageLabel")
	icon.Name = "KartIcon"
	icon.BackgroundTransparency = 1
	icon.Position = UDim2.new(0, 4, 0.5, -11)
	icon.Size = UDim2.fromOffset(22, 22)
	icon.ScaleType = Enum.ScaleType.Fit
	icon.ZIndex = 28
	icon.Parent = container

	local nameLabel = Instance.new("TextLabel")
	nameLabel.Name = "PlayerName"
	nameLabel.BackgroundTransparency = 1
	nameLabel.Position = UDim2.fromOffset(30, 0)
	nameLabel.Size = UDim2.new(0.48, -30, 1, 0)
	nameLabel.Font = ClassicSkin.FONT_BODY
	nameLabel.TextSize = 14
	nameLabel.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	nameLabel.TextXAlignment = Enum.TextXAlignment.Left
	nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
	nameLabel.ZIndex = 28
	nameLabel.Parent = container

	local function statLbl(sName: string, x: number, w: number): TextLabel
		local l = Instance.new("TextLabel")
		l.Name = sName
		l.BackgroundTransparency = 1
		l.Position = UDim2.fromScale(x, 0)
		l.Size = UDim2.fromScale(w, 1)
		l.Font = Enum.Font.Code
		l.TextSize = 14
		l.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
		l.TextXAlignment = Enum.TextXAlignment.Right
		l.ZIndex = 28
		l.Parent = container
		return l
	end
	local row: TeamRowWidget = {
		container = container,
		bg = bg,
		icon = icon,
		nameLabel = nameLabel,
		stat1Label = statLbl("Stat1", 0.48, 0.16),
		stat2Label = statLbl("Stat2", 0.64, 0.18),
		stat3Label = statLbl("Stat3", 0.82, 0.18),
	}
	panel.rows[idx] = row
	return row
end

local goalTimelinePanel = ClassicSkin.makeGlassBox(
	teamResultsArea,
	"GoalTimelinePanel",
	UDim2.new(0, 0, 0.66, 6),
	UDim2.new(1, 0, 0.34, -6),
	25
)
goalTimelinePanel.Visible = false

local goalTimelineHeader = Instance.new("TextLabel")
goalTimelineHeader.Name = "Header"
goalTimelineHeader.BackgroundTransparency = 1
goalTimelineHeader.Position = UDim2.fromOffset(12, 6)
goalTimelineHeader.Size = UDim2.new(1, -24, 0, 22)
goalTimelineHeader.Font = ClassicSkin.FONT_TITLE
goalTimelineHeader.TextSize = 15
goalTimelineHeader.TextColor3 = ClassicSkin.COLOR_HEADER_BOTTOM
goalTimelineHeader.TextXAlignment = Enum.TextXAlignment.Left
goalTimelineHeader.Text = "Goal Scorers"
goalTimelineHeader.ZIndex = 26
goalTimelineHeader.Parent = goalTimelinePanel

local goalTimelineScroll = Instance.new("ScrollingFrame")
goalTimelineScroll.Name = "Rows"
goalTimelineScroll.BackgroundTransparency = 1
goalTimelineScroll.BorderSizePixel = 0
goalTimelineScroll.ClipsDescendants = true
goalTimelineScroll.ScrollingDirection = Enum.ScrollingDirection.Y
goalTimelineScroll.ScrollBarThickness = 5
goalTimelineScroll.CanvasSize = UDim2.fromOffset(0, 0)
goalTimelineScroll.Position = UDim2.fromOffset(10, 30)
goalTimelineScroll.Size = UDim2.new(1, -20, 1, -36)
goalTimelineScroll.ZIndex = 26
goalTimelineScroll.Parent = goalTimelinePanel

local goalTimelineRows: { { container: Frame, icon: ImageLabel, text: TextLabel, time: TextLabel } } = {}
local function getOrCreateGoalRow(idx: number)
	local existing = goalTimelineRows[idx]
	if existing then
		return existing
	end
	local container = Instance.new("Frame")
	container.Name = "GoalRow_" .. tostring(idx)
	container.BackgroundTransparency = 1
	container.Position = UDim2.fromOffset(0, (idx - 1) * 26)
	container.Size = UDim2.new(1, 0, 0, 24)
	container.ZIndex = 27
	container.Parent = goalTimelineScroll

	local icon = Instance.new("ImageLabel")
	icon.Name = "KartIcon"
	icon.BackgroundTransparency = 1
	icon.Position = UDim2.fromOffset(2, 2)
	icon.Size = UDim2.fromOffset(20, 20)
	icon.ScaleType = Enum.ScaleType.Fit
	icon.ZIndex = 28
	icon.Parent = container

	local text = Instance.new("TextLabel")
	text.Name = "ScorerText"
	text.BackgroundTransparency = 1
	text.Position = UDim2.fromOffset(28, 0)
	text.Size = UDim2.new(0.75, -28, 1, 0)
	text.Font = ClassicSkin.FONT_BODY
	text.TextSize = 14
	text.TextColor3 = Color3.fromRGB(255, 255, 255)
	text.TextXAlignment = Enum.TextXAlignment.Left
	text.TextTruncate = Enum.TextTruncate.AtEnd
	text.ZIndex = 28
	text.Parent = container

	local timeLbl = Instance.new("TextLabel")
	timeLbl.Name = "GoalTime"
	timeLbl.BackgroundTransparency = 1
	timeLbl.Position = UDim2.fromScale(0.75, 0)
	timeLbl.Size = UDim2.fromScale(0.25, 1)
	timeLbl.Font = Enum.Font.Code
	timeLbl.TextSize = 14
	timeLbl.TextColor3 = Color3.fromRGB(235, 240, 250)
	timeLbl.TextXAlignment = Enum.TextXAlignment.Right
	timeLbl.ZIndex = 28
	timeLbl.Parent = container

	local row = { container = container, icon = icon, text = text, time = timeLbl }
	goalTimelineRows[idx] = row
	return row
end

local bestLapHeaderLabel = Instance.new("TextLabel")
bestLapHeaderLabel.Name = "BestLapHeader"
bestLapHeaderLabel.BackgroundTransparency = 1
bestLapHeaderLabel.Position = UDim2.fromOffset(14, 16)
bestLapHeaderLabel.Size = UDim2.new(1, -28, 0, 28)
bestLapHeaderLabel.Font = ClassicSkin.FONT_TITLE
bestLapHeaderLabel.TextSize = 18
bestLapHeaderLabel.TextColor3 = ClassicSkin.COLOR_HEADER_BOTTOM
bestLapHeaderLabel.TextStrokeTransparency = 0.2
bestLapHeaderLabel.TextXAlignment = Enum.TextXAlignment.Left
bestLapHeaderLabel.Text = "Best lap time:"
bestLapHeaderLabel.ZIndex = 27
bestLapHeaderLabel.Parent = resultsInfoBox

local bestLapValueLabel = Instance.new("TextLabel")
bestLapValueLabel.Name = "BestLapValue"
bestLapValueLabel.BackgroundTransparency = 1
bestLapValueLabel.Position = UDim2.fromOffset(14, 48)
bestLapValueLabel.Size = UDim2.new(1, -28, 0, 64)
bestLapValueLabel.Font = ClassicSkin.FONT_BODY
bestLapValueLabel.TextSize = 20
bestLapValueLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
bestLapValueLabel.TextStrokeTransparency = 0.25
bestLapValueLabel.TextXAlignment = Enum.TextXAlignment.Left
bestLapValueLabel.TextYAlignment = Enum.TextYAlignment.Top
bestLapValueLabel.TextWrapped = true
bestLapValueLabel.Text = "--:--.--"
bestLapValueLabel.ZIndex = 27
bestLapValueLabel.Parent = resultsInfoBox

local resultsSummaryLabel = Instance.new("TextLabel")
resultsSummaryLabel.Name = "Summary"
resultsSummaryLabel.BackgroundTransparency = 1
resultsSummaryLabel.Position = UDim2.fromOffset(14, 126)
resultsSummaryLabel.Size = UDim2.new(1, -28, 0, 76)
resultsSummaryLabel.Font = ClassicSkin.FONT_BODY
resultsSummaryLabel.TextSize = 15
resultsSummaryLabel.TextColor3 = Color3.fromRGB(235, 240, 250)
resultsSummaryLabel.TextStrokeTransparency = 0.35
resultsSummaryLabel.TextXAlignment = Enum.TextXAlignment.Left
resultsSummaryLabel.TextYAlignment = Enum.TextYAlignment.Top
resultsSummaryLabel.TextWrapped = true
resultsSummaryLabel.Text = ""
resultsSummaryLabel.ZIndex = 27
resultsSummaryLabel.Parent = resultsInfoBox

local ghostResultBadgeLabel = Instance.new("TextLabel")
ghostResultBadgeLabel.Name = "GhostResultBadges"
ghostResultBadgeLabel.BackgroundTransparency = 1
ghostResultBadgeLabel.Position = UDim2.fromOffset(14, 206)
ghostResultBadgeLabel.Size = UDim2.new(1, -28, 1, -214)
ghostResultBadgeLabel.Font = ClassicSkin.FONT_TITLE
ghostResultBadgeLabel.TextSize = 14
ghostResultBadgeLabel.TextColor3 = Color3.fromRGB(255, 225, 95)
ghostResultBadgeLabel.TextStrokeTransparency = 0.25
ghostResultBadgeLabel.TextXAlignment = Enum.TextXAlignment.Left
ghostResultBadgeLabel.TextYAlignment = Enum.TextYAlignment.Top
ghostResultBadgeLabel.TextWrapped = true
ghostResultBadgeLabel.RichText = true
ghostResultBadgeLabel.Text = ""
ghostResultBadgeLabel.Visible = false
ghostResultBadgeLabel.ZIndex = 27
ghostResultBadgeLabel.Parent = resultsInfoBox

local rankingResultBadgeLabel = Instance.new("TextLabel")
rankingResultBadgeLabel.Name = "RankingResultBadge"
rankingResultBadgeLabel.BackgroundTransparency = 1
rankingResultBadgeLabel.Position = UDim2.fromOffset(14, 204)
rankingResultBadgeLabel.Size = UDim2.new(1, -28, 0, 44)
rankingResultBadgeLabel.Font = ClassicSkin.FONT_TITLE
rankingResultBadgeLabel.TextSize = 14
rankingResultBadgeLabel.TextColor3 = Color3.fromRGB(255, 225, 95)
rankingResultBadgeLabel.TextStrokeTransparency = 0.25
rankingResultBadgeLabel.TextXAlignment = Enum.TextXAlignment.Left
rankingResultBadgeLabel.TextYAlignment = Enum.TextYAlignment.Top
rankingResultBadgeLabel.TextWrapped = true
rankingResultBadgeLabel.RichText = true
rankingResultBadgeLabel.Text = ""
rankingResultBadgeLabel.Visible = false
rankingResultBadgeLabel.ZIndex = 27
rankingResultBadgeLabel.Parent = resultsInfoBox

local resultsBtnBar = Instance.new("Frame")
resultsBtnBar.Name = "BottomButtons"
resultsBtnBar.BackgroundTransparency = 1
resultsBtnBar.Position = UDim2.new(0, 0, 1, -48)
resultsBtnBar.Size = UDim2.new(1, 0, 0, 48)
resultsBtnBar.ZIndex = 26
resultsBtnBar.Parent = finishCard

local finishMenuBtn = ClassicSkin.makeGlassButton(
	resultsBtnBar,
	"FinishBackToMenuBtn",
	"Back to the menu",
	UDim2.fromScale(0.00, 0),
	UDim2.fromScale(0.32, 1),
	noopConn
)
finishMenuBtn.ZIndex = 27
finishMenuBtn.Activated:Connect(function()
	if ClientSessionState.get().inLobbySession then
		sendLeaveLobby()
	else
		sendReturnToMenu()
	end
end)

local finishSetupBtn = ClassicSkin.makeGlassButton(
	resultsBtnBar,
	"FinishSetupNewRaceBtn",
	"Setup New Race",
	UDim2.fromScale(0.34, 0),
	UDim2.fromScale(0.32, 1),
	noopConn
)
finishSetupBtn.ZIndex = 27
finishSetupBtn.Activated:Connect(function()
	if ClientSessionState.get().inLobbySession then
		sendReturnToLobby()
	else
		ClientSessionState.setPendingMenuScreen("MODE")
		sendReturnToMenu()
	end
end)

local finishRestartBtn = ClassicSkin.makeGlassButton(
	resultsBtnBar,
	"FinishRestartBtn",
	"Restart",
	UDim2.fromScale(0.68, 0),
	UDim2.fromScale(0.32, 1),
	noopConn
)
finishRestartBtn.ZIndex = 27
finishRestartBtn.Activated:Connect(sendRestartRace)

local raceMenuBtn = Instance.new("TextButton")
raceMenuBtn.Name = "RaceBackToMenuBtn"
raceMenuBtn.Position = UDim2.fromOffset(8, 8)
raceMenuBtn.Size = UDim2.fromOffset(92, 28)
raceMenuBtn.BackgroundColor3 = Color3.fromRGB(20, 30, 52)
raceMenuBtn.BackgroundTransparency = 0.2
raceMenuBtn.BorderSizePixel = 0
raceMenuBtn.Font = Enum.Font.GothamBold
raceMenuBtn.TextSize = 13
raceMenuBtn.TextColor3 = Color3.fromRGB(240, 244, 252)
raceMenuBtn.Text = "Menu"
raceMenuBtn.ZIndex = 12
raceMenuBtn.Parent = hudSafeRoot

local raceMenuBtnCorner = Instance.new("UICorner")
raceMenuBtnCorner.CornerRadius = UDim.new(0, 6)
raceMenuBtnCorner.Parent = raceMenuBtn
raceMenuBtn.Activated:Connect(function()
	HudState.requestPause()
end)

-- Global Display FPS overlay (engine.cpp:L1424, irr_driver.cpp:L1892-L1907)
local fpsGui = ResponsiveUI.createContentGui("OpenKartFpsGui", 35)
fpsGui.Parent = playerGui

local fpsLabel = Instance.new("TextLabel")
fpsLabel.Name = "FpsCounter"
fpsLabel.BackgroundColor3 = Color3.fromRGB(16, 22, 36)
fpsLabel.BackgroundTransparency = 0.35
fpsLabel.BorderSizePixel = 0
fpsLabel.AnchorPoint = Vector2.new(0, 0)
fpsLabel.Position = UDim2.fromOffset(0, 6)
fpsLabel.Size = UDim2.fromOffset(88, 26)
fpsLabel.Font = Enum.Font.Code
fpsLabel.TextSize = 13
fpsLabel.TextColor3 = Color3.fromRGB(145, 240, 170)
fpsLabel.Text = "60 FPS"
fpsLabel.ZIndex = 12
fpsLabel.Visible = false
fpsLabel.Parent = fpsGui

local fpsCorner = Instance.new("UICorner")
fpsCorner.CornerRadius = UDim.new(0, 6)
fpsCorner.Parent = fpsLabel

local fpsSampleAccum = 0.0
local fpsSampleFrames = 0

-- Bindable Element #5: Top-Left Player Icon List (race_gui_base.cpp:L785-L1096)
local playerIconRoot = Instance.new("Frame")
playerIconRoot.Name = "PlayerIconsList"
playerIconRoot.BackgroundTransparency = 1
playerIconRoot.BorderSizePixel = 0
playerIconRoot.Parent = hudSafeRoot

type ExplosionQuad = {
	clip: Frame,
	img: ImageLabel,
}

type PlayerIconRow = {
	rowFrame: Frame,
	highlightFrame: ImageLabel,
	icon: ImageLabel,
	explosionQuads: { ExplosionQuad },
	squashScale: number,
	flagBadge: Frame,
	powerupIcon: ImageLabel,
	powerupCount: TextLabel,
	timeGapLabel: TextLabel,
	statusBadges: { [string]: ImageLabel }, -- keyed by RaceHudMath.PlayerStatusBadge.kind
}
local playerIconRows: { PlayerIconRow } = {}
local timeGapCache = TimeGapMath.createCache()

local function getOrCreatePlayerIconRow(idx: number): PlayerIconRow
	local existing = playerIconRows[idx]
	if existing then
		return existing
	end
	local rowFrame = Instance.new("Frame")
	rowFrame.Name = "PlayerRow_" .. tostring(idx)
	rowFrame.BackgroundTransparency = 1
	rowFrame.BorderSizePixel = 0
	rowFrame.ZIndex = idx -- entries are drawn by position, so lower ones overlap (race_gui_base.cpp:L875-L1025)
	rowFrame.Parent = playerIconRoot

	local highlight = Instance.new("ImageLabel")
	highlight.Name = "LocalHighlight"
	highlight.BackgroundTransparency = 1
	highlight.BorderSizePixel = 0
	highlight.Position = UDim2.fromOffset(-6, -6)
	highlight.Size = UDim2.new(1, 12, 1, 12)
	highlight.Image = ICONS_FRAME_ASSET
	highlight.ImageColor3 = Color3.fromRGB(255, 70, 70)
	highlight.ScaleType = Enum.ScaleType.Fit
	highlight.ZIndex = 2
	highlight.Visible = false
	highlight.Parent = rowFrame

	local icon = Instance.new("ImageLabel")
	icon.Name = "KartIcon"
	icon.BackgroundTransparency = 1
	icon.BorderSizePixel = 0
	icon.AnchorPoint = Vector2.zero -- placed by RaceHudMath.computePlayerPortraitRect every frame
	icon.Position = UDim2.fromScale(0, 0)
	icon.Size = UDim2.fromScale(1, 1)
	icon.Image = getKartIconAsset("tux")
	icon.ScaleType = Enum.ScaleType.Fit
	icon.ZIndex = 3
	icon.Parent = rowFrame

	local cartoonStroke = Instance.new("UIStroke")
	cartoonStroke.Name = "CartoonBorder"
	cartoonStroke.Color = Color3.fromRGB(18, 18, 22)
	cartoonStroke.Thickness = 2
	cartoonStroke.Enabled = false
	cartoonStroke.Parent = icon

	-- Four clipped portrait quadrants for explosion hit split (race_gui_base.cpp:L1153-L1187)
	local explosionQuads: { ExplosionQuad } = table.create(4)
	for qIdx = 1, 4 do
		local clip = Instance.new("Frame")
		clip.Name = "ExplosionQuad_" .. tostring(qIdx)
		clip.BackgroundTransparency = 1
		clip.BorderSizePixel = 0
		clip.ClipsDescendants = true
		clip.ZIndex = 3
		clip.Visible = false
		clip.Parent = rowFrame

		local img = Instance.new("ImageLabel")
		img.Name = "QuadImg"
		img.BackgroundTransparency = 1
		img.BorderSizePixel = 0
		img.ScaleType = Enum.ScaleType.Fit
		img.ZIndex = 3
		img.Parent = clip

		explosionQuads[qIdx] = { clip = clip, img = img }
	end

	-- CTF flag-carrier badge (race_gui_base.cpp:L1043-L1051)
	local flagBadge = Instance.new("Frame")
	flagBadge.Name = "CtfFlagBadge"
	flagBadge.BackgroundTransparency = 1
	flagBadge.BorderSizePixel = 0
	flagBadge.Position = UDim2.fromOffset(-12, -4)
	flagBadge.Size = UDim2.fromOffset(16, 18)
	flagBadge.ZIndex = 9
	flagBadge.Visible = false
	flagBadge.Parent = rowFrame

	local fbPole = Instance.new("Frame")
	fbPole.Name = "Pole"
	fbPole.BackgroundColor3 = Color3.fromRGB(235, 235, 240)
	fbPole.BorderSizePixel = 0
	fbPole.Position = UDim2.fromOffset(1, 0)
	fbPole.Size = UDim2.fromOffset(2, 18)
	fbPole.ZIndex = 9
	fbPole.Parent = flagBadge

	local fbCloth = Instance.new("Frame")
	fbCloth.Name = "Cloth"
	fbCloth.BackgroundColor3 = Color3.fromRGB(226, 42, 38)
	fbCloth.BorderSizePixel = 0
	fbCloth.Position = UDim2.fromOffset(3, 1)
	fbCloth.Size = UDim2.fromOffset(12, 9)
	fbCloth.ZIndex = 10
	fbCloth.Parent = flagBadge

	local fbStroke = Instance.new("UIStroke")
	fbStroke.Color = Color3.fromRGB(15, 18, 24)
	fbStroke.Thickness = 1
	fbStroke.Parent = fbCloth

	-- Held powerup badge beside portrait (race_gui_base.cpp:L1190-L1210)
	local powerupIcon = Instance.new("ImageLabel")
	powerupIcon.Name = "HeldPowerupIcon"
	powerupIcon.BackgroundTransparency = 1
	powerupIcon.BorderSizePixel = 0
	powerupIcon.ScaleType = Enum.ScaleType.Fit
	powerupIcon.ZIndex = 4
	powerupIcon.Visible = false
	powerupIcon.Parent = rowFrame

	local powerupCount = Instance.new("TextLabel")
	powerupCount.Name = "HeldPowerupCount"
	powerupCount.BackgroundTransparency = 1
	powerupCount.Font = Enum.Font.GothamBlack
	powerupCount.TextColor3 = Color3.fromRGB(255, 255, 255)
	powerupCount.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
	powerupCount.TextStrokeTransparency = 0.0
	powerupCount.TextScaled = true
	powerupCount.Text = ""
	powerupCount.ZIndex = 5
	powerupCount.Visible = false
	powerupCount.Parent = rowFrame

	local timeGapLabel = Instance.new("TextLabel")
	timeGapLabel.Name = "TimeGapLabel"
	timeGapLabel.BackgroundTransparency = 1
	timeGapLabel.Font = Enum.Font.FredokaOne
	timeGapLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
	timeGapLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
	timeGapLabel.TextStrokeTransparency = 0.0
	timeGapLabel.TextXAlignment = Enum.TextXAlignment.Left
	timeGapLabel.TextYAlignment = Enum.TextYAlignment.Center
	timeGapLabel.TextSize = 18
	timeGapLabel.Text = ""
	timeGapLabel.ZIndex = 4
	timeGapLabel.Visible = false
	timeGapLabel.Parent = rowFrame

	-- Plunger / attachment / finish-flag badges over the portrait (race_gui_base.cpp:L1212-L1254)
	local statusBadges: { [string]: ImageLabel } = {}
	local badgeNames: { [string]: string } =
		{ plunger = "PlungerBadge", attachment = "AttachmentBadge", lapFlag = "LapFlagBadge" }
	for kind, name in badgeNames do
		local badge = Instance.new("ImageLabel")
		badge.Name = name
		badge.BackgroundTransparency = 1
		badge.BorderSizePixel = 0
		badge.ScaleType = Enum.ScaleType.Stretch -- upstream stretches into a square rect
		badge.Visible = false
		badge.Parent = rowFrame
		statusBadges[kind] = badge
	end

	local row: PlayerIconRow = {
		rowFrame = rowFrame,
		highlightFrame = highlight,
		icon = icon,
		explosionQuads = explosionQuads,
		squashScale = 1.0,
		flagBadge = flagBadge,
		powerupIcon = powerupIcon,
		powerupCount = powerupCount,
		timeGapLabel = timeGapLabel,
		statusBadges = statusBadges,
	}
	playerIconRows[idx] = row
	return row
end

-- Rows are pooled and re-filled in standings order every frame, so a badge follows its kart and is
-- hidden on the first frame its state ends.
local function applyPlayerStatusBadges(
	row: PlayerIconRow,
	badges: { RaceHudMath.PlayerStatusBadge },
	skin: SettingsSchema.SkinName
)
	local shown: { [string]: boolean } = {}
	for _, badge in badges do
		local image = if badge.kind == "plunger"
			then SkinIconResolver.getPowerupIcon(ItemTuning.POWERUP_PLUNGER, skin)
			elseif badge.kind == "attachment" then SkinIconResolver.getAttachmentIcon(badge.attachmentType, skin)
			else SkinIconResolver.getLapFlagIcon(skin)
		if image ~= "" then
			local label = row.statusBadges[badge.kind]
			label.Position = UDim2.fromOffset(badge.x, badge.y)
			label.Size = UDim2.fromOffset(badge.size, badge.size)
			label.ZIndex = badge.zIndex
			label.Image = image
			label.Visible = true
			shown[badge.kind] = true
		end
	end
	for kind, label in row.statusBadges do
		if not shown[kind] then
			label.Visible = false
		end
	end
end

-- "Top N" caption when not every kart fits (race_gui_base.cpp:L944-L961)
local playerListTopLabel = Instance.new("TextLabel")
playerListTopLabel.Name = "PlayerListTop"
playerListTopLabel.BackgroundTransparency = 1
playerListTopLabel.Position = UDim2.fromOffset(0, -20)
playerListTopLabel.Size = UDim2.fromOffset(80, 18)
playerListTopLabel.Font = Enum.Font.GothamBold
playerListTopLabel.TextSize = 15
playerListTopLabel.TextXAlignment = Enum.TextXAlignment.Left
playerListTopLabel.TextColor3 = Color3.new(1, 1, 1)
playerListTopLabel.TextStrokeTransparency = 0
playerListTopLabel.Visible = false
playerListTopLabel.ZIndex = 100 -- above every row (drawn after the icons, race_gui_base.cpp:L944-L961)
playerListTopLabel.Parent = playerIconRoot

-- Bindable Element #9: Top-Center Held Powerup Icons & Count (race_gui_base.cpp:L380-L456)
local powerupRoot = Instance.new("Frame")
powerupRoot.Name = "PowerupIconsRoot"
powerupRoot.BackgroundTransparency = 1
powerupRoot.BorderSizePixel = 0
powerupRoot.Size = UDim2.fromScale(1, 1)
powerupRoot.Visible = false
powerupRoot.ZIndex = 4
powerupRoot.Parent = hudSafeRoot

type PowerupSlotWidget = {
	frame: Frame,
	frameBg: ImageLabel,
	image: ImageLabel,
	fallbackLabel: TextLabel,
}
local powerupSlots: { PowerupSlotWidget } = table.create(RaceHudMath.POWERUP_MAX_STACK)
for i = 1, RaceHudMath.POWERUP_MAX_STACK do
	local slotFrame = Instance.new("Frame")
	slotFrame.Name = "PowerupIcon_" .. tostring(i)
	slotFrame.BackgroundColor3 = Color3.fromRGB(22, 28, 42)
	slotFrame.BackgroundTransparency = 0.25
	slotFrame.BorderSizePixel = 0
	slotFrame.Visible = false
	slotFrame.ZIndex = 4 + i
	slotFrame.Parent = powerupRoot

	local frameBg = Instance.new("ImageLabel")
	frameBg.Name = "IconsFrame"
	frameBg.BackgroundTransparency = 1
	frameBg.BorderSizePixel = 0
	frameBg.Size = UDim2.fromScale(1, 1)
	frameBg.Image = ICONS_FRAME_ASSET
	frameBg.ScaleType = Enum.ScaleType.Fit
	frameBg.ZIndex = 4 + i
	frameBg.Parent = slotFrame

	local img = Instance.new("ImageLabel")
	img.Name = "Icon"
	img.BackgroundTransparency = 1
	img.BorderSizePixel = 0
	img.Size = UDim2.fromScale(1, 1)
	img.ScaleType = Enum.ScaleType.Fit
	img.ZIndex = 5 + i
	img.Parent = slotFrame

	local lbl = Instance.new("TextLabel")
	lbl.Name = "FallbackName"
	lbl.BackgroundTransparency = 1
	lbl.Size = UDim2.fromScale(0.9, 0.9)
	lbl.Position = UDim2.fromScale(0.05, 0.05)
	lbl.Font = Enum.Font.GothamBold
	lbl.TextColor3 = Color3.fromRGB(255, 235, 130)
	lbl.TextStrokeTransparency = 0.2
	lbl.TextScaled = true
	lbl.Text = ""
	lbl.ZIndex = 6 + i
	lbl.Parent = slotFrame

	powerupSlots[i] = {
		frame = slotFrame,
		frameBg = frameBg,
		image = img,
		fallbackLabel = lbl,
	}
end

local powerupCountLabel = Instance.new("TextLabel")
powerupCountLabel.Name = "PowerupManyCount"
powerupCountLabel.BackgroundTransparency = 1
powerupCountLabel.Font = Enum.Font.GothamBlack
powerupCountLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
powerupCountLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
powerupCountLabel.TextStrokeTransparency = 0.0
powerupCountLabel.TextXAlignment = Enum.TextXAlignment.Left
powerupCountLabel.TextYAlignment = Enum.TextYAlignment.Center
powerupCountLabel.TextScaled = true
powerupCountLabel.Visible = false
powerupCountLabel.ZIndex = 12
powerupCountLabel.Parent = powerupRoot

-- Bindable Element #6: Bottom-Left Minimap (race_gui.cpp:L171-L266, L564-L784, graph.cpp:L590-L595)
local minimapRoot = Instance.new("Frame")
minimapRoot.Name = "MiniMap"
minimapRoot.BackgroundTransparency = 1 -- native STK draws only the floating track outline + icons (no panel)
minimapRoot.BorderSizePixel = 0
minimapRoot.ClipsDescendants = false
minimapRoot.Parent = hudSafeRoot

-- Subtle dark halo keeps the white track legible over snow / bright sand without a backing panel.
local function addMinimapHalo(target: GuiObject, thickness: number?)
	local halo = Instance.new("UIStroke")
	halo.Name = "Halo"
	halo.Color = Color3.fromRGB(8, 10, 16)
	halo.Transparency = 0.2
	halo.Thickness = thickness or 1.5
	halo.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	halo.Parent = target
end

local function getActiveTrack()
	local rawId = Workspace:GetAttribute("OpenKartActiveTrack")
	return TrackRegistry.get(if type(rawId) == "string" then rawId else TrackRegistry.DEFAULT_TRACK_ID)
end

local activeHudTrack = getActiveTrack()
local drivelineSegments: { Frame } = {}
local branchSegments: { { seg: Frame, a: { x: number, y: number?, z: number }, b: { x: number, y: number?, z: number } } } =
	{}
local quadDots: { Frame } = {}
-- Arena / soccer / CTF tracks have no driveline: their mini map is the filled navmesh with the goal nodes in red and
-- blue (arena_graph.cpp:L61-L86, L301-L341), rebuilt per track from ArenaData (src/shared/hud/ArenaMinimap.lua).
local arenaFloorFrames: { { frame: Frame, rect: ArenaMinimap.Rect } } = {}
local activeArenaMinimap: ArenaMinimap.Built? = nil
local ARENA_FLOOR_COLORS: { [string]: Color3 } = {
	floor = Color3.fromRGB(196, 208, 226),
	red = Color3.fromRGB(232, 64, 58),
	blue = Color3.fromRGB(64, 108, 238),
}
local ARENA_FLOOR_TRANSPARENCY: { [string]: number } = { floor = 0.5, red = 0.3, blue = 0.3 }

VRHudBridge.registerMinimap(minimapRoot, minimapRoot.Parent :: Instance)

local function rebuildMinimapGeometry()
	for _, entry in arenaFloorFrames do
		entry.frame:Destroy()
	end
	table.clear(arenaFloorFrames)
	activeArenaMinimap = nil
	local rawTrackId = Workspace:GetAttribute("OpenKartActiveTrack")
	local arena = if type(rawTrackId) == "string" then ArenaData.get(rawTrackId) else nil
	if arena ~= nil and arena.navmesh ~= nil then
		local built = ArenaMinimap.build(arena.navmesh, arena.goals)
		activeArenaMinimap = built
		for i, rect in built.rects do
			local frame = Instance.new("Frame")
			frame.Name = "ArenaFloor_" .. tostring(i)
			frame.BackgroundColor3 = ARENA_FLOOR_COLORS[rect.kind]
			frame.BackgroundTransparency = ARENA_FLOOR_TRANSPARENCY[rect.kind]
			frame.BorderSizePixel = 0
			frame.ZIndex = 2
			frame.Parent = minimapRoot
			table.insert(arenaFloorFrames, { frame = frame, rect = rect })
		end
	end
	for _, seg in drivelineSegments do
		seg:Destroy()
	end
	table.clear(drivelineSegments)
	for _, b in branchSegments do
		b.seg:Destroy()
	end
	table.clear(branchSegments)
	for _, qd in quadDots do
		qd:Destroy()
	end
	table.clear(quadDots)

	-- An arena draws no driveline (its 4-point diamond would show as a stray "V").
	local isArenaMap = activeArenaMinimap ~= nil
	local outlineCount = if isArenaMap then 0 else math.max(0, #activeHudTrack.drivelineQuadCenters - 1)
	for i = 1, outlineCount do
		local seg = Instance.new("Frame")
		seg.Name = "DrivelineSeg_" .. tostring(i)
		seg.AnchorPoint = Vector2.new(0.5, 0.5)
		seg.BackgroundColor3 = Color3.fromRGB(220, 226, 238)
		seg.BackgroundTransparency = 0.25
		seg.BorderSizePixel = 0
		seg.ZIndex = 2
		addMinimapHalo(seg)
		seg.Parent = minimapRoot
		drivelineSegments[i] = seg
	end

	local branches = if isArenaMap then nil else activeHudTrack.drivelineBranches
	if branches ~= nil then
		for bIdx, br in branches do
			for sIdx = 1, math.max(0, #br.points - 1) do
				local seg = Instance.new("Frame")
				seg.Name = string.format("BranchSeg_%d_%d", bIdx, sIdx)
				seg.AnchorPoint = Vector2.new(0.5, 0.5)
				seg.BackgroundColor3 = Color3.fromRGB(220, 226, 238)
				seg.BackgroundTransparency = 0.25
				seg.BorderSizePixel = 0
				seg.ZIndex = 2
				addMinimapHalo(seg)
				seg.Parent = minimapRoot
				table.insert(branchSegments, {
					seg = seg,
					a = br.points[sIdx],
					b = br.points[sIdx + 1],
				})
			end
		end
	end

	for i = 1, if isArenaMap then 0 else #activeHudTrack.drivelineQuadCenters do
		local qdot = Instance.new("Frame")
		qdot.Name = "QuadCenter_" .. tostring(i)
		qdot.AnchorPoint = Vector2.new(0.5, 0.5)
		qdot.Size = UDim2.fromOffset(4, 4)
		qdot.BackgroundColor3 = Color3.fromRGB(185, 195, 212)
		qdot.BackgroundTransparency = 0.25
		qdot.BorderSizePixel = 0
		qdot.ZIndex = 2
		qdot.Parent = minimapRoot
		local qc = Instance.new("UICorner")
		qc.CornerRadius = UDim.new(1, 0)
		qc.Parent = qdot
		addMinimapHalo(qdot, 1)
		quadDots[i] = qdot
	end
end

rebuildMinimapGeometry()

-- Start/Finish quad-0 marker (graph.cpp:L229-L273)
local startTick = Instance.new("Frame")
startTick.Name = "LapLineTick"
startTick.AnchorPoint = Vector2.new(0.5, 0.5)
startTick.Size = UDim2.fromOffset(10, 3)
startTick.BackgroundColor3 = Color3.fromRGB(235, 70, 70)
startTick.BorderSizePixel = 0
startTick.ZIndex = 3
addMinimapHalo(startTick, 1)
startTick.Parent = minimapRoot

-- Player kart dot + icon projected from interpolated renderHud.pos
local mmKartMarker = Instance.new("Frame")
mmKartMarker.Name = "PlayerKartDot"
mmKartMarker.AnchorPoint = Vector2.new(0.5, 0.5)
mmKartMarker.BackgroundColor3 = Color3.fromRGB(255, 65, 65)
mmKartMarker.BorderSizePixel = 0
mmKartMarker.ZIndex = 4
addMinimapHalo(mmKartMarker, 1)
mmKartMarker.Parent = minimapRoot

local mmKartCorner = Instance.new("UICorner")
mmKartCorner.CornerRadius = UDim.new(1, 0)
mmKartCorner.Parent = mmKartMarker

local mmKartStroke = Instance.new("UIStroke")
mmKartStroke.Color = Color3.fromRGB(255, 255, 255)
mmKartStroke.Thickness = 1.5
mmKartStroke.Parent = mmKartMarker

local mmKartIcon = Instance.new("ImageLabel")
mmKartIcon.Name = "PlayerKartIcon"
mmKartIcon.BackgroundTransparency = 1
mmKartIcon.BorderSizePixel = 0
mmKartIcon.Size = UDim2.fromScale(1, 1)
mmKartIcon.Image = getKartIconAsset("tux")
mmKartIcon.ScaleType = Enum.ScaleType.Fit
mmKartIcon.ZIndex = 5
mmKartIcon.Parent = mmKartMarker

local remoteMinimapMarkers: { [string]: Frame } = {}

local function getOrCreateRemoteMinimapMarker(id: string): Frame
	local existing = remoteMinimapMarkers[id]
	if existing then
		return existing
	end
	local marker = Instance.new("Frame")
	marker.Name = "RemoteKartDot_" .. id
	marker.AnchorPoint = Vector2.new(0.5, 0.5)
	marker.BackgroundColor3 = Color3.fromRGB(115, 195, 255)
	marker.BorderSizePixel = 0
	marker.ZIndex = 4
	marker.Parent = minimapRoot

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(1, 0)
	corner.Parent = marker

	local icon = Instance.new("ImageLabel")
	icon.Name = "KartIcon"
	icon.BackgroundTransparency = 1
	icon.BorderSizePixel = 0
	icon.Size = UDim2.fromScale(1, 1)
	icon.Image = getKartIconAsset("tux")
	icon.ScaleType = Enum.ScaleType.Fit
	icon.ZIndex = 5
	icon.Parent = marker

	remoteMinimapMarkers[id] = marker
	return marker
end

-- CTF flag icons on the minimap (race_gui.cpp:L596-L645): procedural pole + pennant, zero texture upload.
local function makeMinimapFlagWidget(name: string, colorRgb: Color3, zIndex: number): (Frame, Frame, Frame)
	local root = Instance.new("Frame")
	root.Name = name
	root.AnchorPoint = Vector2.new(0.5, 0.5)
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.Size = UDim2.fromOffset(16, 18)
	root.ZIndex = zIndex
	root.Visible = false
	root.Parent = minimapRoot

	local pole = Instance.new("Frame")
	pole.Name = "Pole"
	pole.BackgroundColor3 = Color3.fromRGB(240, 242, 248)
	pole.BorderSizePixel = 0
	pole.Position = UDim2.fromOffset(2, 1)
	pole.Size = UDim2.fromOffset(2, 16)
	pole.ZIndex = zIndex
	pole.Parent = root

	local cloth = Instance.new("Frame")
	cloth.Name = "Cloth"
	cloth.BackgroundColor3 = colorRgb
	cloth.BorderSizePixel = 0
	cloth.Position = UDim2.fromOffset(4, 1)
	cloth.Size = UDim2.fromOffset(11, 8)
	cloth.ZIndex = zIndex + 1
	cloth.Parent = root

	local clothStroke = Instance.new("UIStroke")
	clothStroke.Color = Color3.fromRGB(14, 16, 22)
	clothStroke.Thickness = 1.2
	clothStroke.Parent = cloth

	return root, pole, cloth
end

local CTF_RED_COLOR = Color3.fromRGB(232, 46, 42)
local CTF_BLUE_COLOR = Color3.fromRGB(46, 112, 240)
local redFlagBaseGhost, redBasePole, redBaseCloth = makeMinimapFlagWidget("RedFlagBaseGhost", CTF_RED_COLOR, 3)
local blueFlagBaseGhost, blueBasePole, blueBaseCloth = makeMinimapFlagWidget("BlueFlagBaseGhost", CTF_BLUE_COLOR, 3)
local redFlagMarker, redFlagPole, redFlagCloth = makeMinimapFlagWidget("RedFlagMarker", CTF_RED_COLOR, 6)
local blueFlagMarker, blueFlagPole, blueFlagCloth = makeMinimapFlagWidget("BlueFlagMarker", CTF_BLUE_COLOR, 6)

-- Soccer ball / hockey puck icon on the mini map (race_gui.cpp:L105, L770-L781: soccer_ball_normal.png).
local soccerBallMarker = Instance.new("ImageLabel")
soccerBallMarker.Name = "SoccerBallMarker"
soccerBallMarker.AnchorPoint = Vector2.new(0.5, 0.5)
soccerBallMarker.BackgroundTransparency = 1
soccerBallMarker.BorderSizePixel = 0
soccerBallMarker.Image = MenuIcons.SoccerBall
soccerBallMarker.ScaleType = Enum.ScaleType.Fit
soccerBallMarker.ZIndex = 6
soccerBallMarker.Visible = false
soccerBallMarker.Parent = minimapRoot
local soccerBallPart: BasePart? = nil

-- One icon per airborne basketball, drawn over the kart icons (race_gui.cpp:L751-L768).
-- Markers exist only while their ball does, so match teardown leaves no GUI elements behind.
local basketballMinimapMarkers: { ImageLabel } = {}

local function syncBasketballMarkers(markers: { RaceHudMath.MinimapMarker }, iconAsset: string)
	for index, data in markers do
		local marker: ImageLabel? = basketballMinimapMarkers[index]
		if marker == nil then
			local created = Instance.new("ImageLabel")
			created.Name = "BasketballMarker_" .. index
			created.AnchorPoint = Vector2.new(0.5, 0.5)
			created.BackgroundTransparency = 1
			created.BorderSizePixel = 0
			created.ScaleType = Enum.ScaleType.Stretch
			created.ZIndex = 6
			created.Parent = minimapRoot
			basketballMinimapMarkers[index] = created
			marker = created
		end
		local active = marker :: ImageLabel
		active.Image = iconAsset
		active.Size = UDim2.fromOffset(data.size, data.size)
		active.Position = UDim2.fromOffset(data.x, data.y)
	end
	for index = #basketballMinimapMarkers, #markers + 1, -1 do
		basketballMinimapMarkers[index]:Destroy()
		basketballMinimapMarkers[index] = nil
	end
end

-- Attribution & debug telemetry key hint (AGENTS.md Identity requirement)
local FOOTER_ATTRIBUTION = "OpenKart (unofficial SuperTuxKart 1.5 port)"
local footer = Instance.new("TextLabel")
footer.Name = "AttributionFooter"
footer.BackgroundTransparency = 1
footer.AnchorPoint = Vector2.new(0, 1)
footer.Position = UDim2.new(0, 12, 1, -8)
footer.Size = UDim2.fromOffset(480, 18)
footer.Font = Enum.Font.Code
footer.TextSize = 12
footer.TextXAlignment = Enum.TextXAlignment.Left
footer.TextColor3 = Color3.fromRGB(220, 226, 236)
footer.TextStrokeTransparency = 0.4
footer.Text = FOOTER_ATTRIBUTION .. " | F3: Telemetry"
footer.Parent = hudSafeRoot

-- Live split-time difference against active Time Trial ghost (race_gui.cpp:L493-L559)
local liveDiffLabel = Instance.new("TextLabel")
liveDiffLabel.Name = "LiveDifference"
liveDiffLabel.BackgroundTransparency = 1
liveDiffLabel.BorderSizePixel = 0
liveDiffLabel.Font = Enum.Font.Code
liveDiffLabel.TextXAlignment = Enum.TextXAlignment.Right
liveDiffLabel.TextYAlignment = Enum.TextYAlignment.Center
liveDiffLabel.TextColor3 = Color3.fromRGB(105, 255, 0)
liveDiffLabel.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
liveDiffLabel.TextStrokeTransparency = 0.0
liveDiffLabel.TextScaled = true
liveDiffLabel.Text = ""
liveDiffLabel.Visible = false
liveDiffLabel.ZIndex = 4
liveDiffLabel.Parent = hudSafeRoot

-- Explicitly inactive blocked RaceGUI / RaceGUIBase elements per docs/hud-spec.md & docs/port-map.md
local blockedSlots = {
	{ "GoalBannerSlot", "Blocked: SoccerWorld unbuilt" },
	{ "MessagesSlot", "Blocked: World / Item event feed unbuilt" },
	{ "MusicDescriptionSlot", "Blocked: MusicManager presentation unbuilt" },
	{ "PlungerFaceSlot", "Blocked: Plunger / Attachment + external plungerface.png" },
}
for _, spec in blockedSlots do
	createBlockedSlot(gui, spec[1], spec[2])
end

-- Mini map extent: the navmesh bounds on an arena, the driveline bounds on a race track.
local function resolveMinimapBounds(): RaceHudMath.MinimapBounds
	local arenaMap = activeArenaMinimap
	if arenaMap ~= nil then
		return arenaMap.bounds
	end
	return {
		minX = activeHudTrack.minimapBounds.minX,
		maxX = activeHudTrack.minimapBounds.maxX,
		minZ = activeHudTrack.minimapBounds.minZ,
		maxZ = activeHudTrack.minimapBounds.maxZ,
		range = activeHudTrack.minimapBounds.range,
	}
end
local arenaBounds: RaceHudMath.MinimapBounds = resolveMinimapBounds()

local lastBridgeGeneration = 0
local lastViewportW = -1
local lastViewportH = -1

Workspace:GetAttributeChangedSignal("OpenKartActiveTrack"):Connect(function()
	activeHudTrack = getActiveTrack()
	rebuildMinimapGeometry()
	arenaBounds = resolveMinimapBounds()
	lastViewportW = -1
end)
local lastMinimapMode = -1
local lastTotalKarts = -1
local cachedSpeedRect: RaceHudMath.HudRect = RaceHudMath.computeSpeedometerRect(800, 450)
local cachedRankAnchor: RaceHudMath.RankAnchor = RaceHudMath.computeRankAnchor(cachedSpeedRect)
local cachedMinimapLayout: RaceHudMath.MinimapLayout = RaceHudMath.computeMinimapLayout(800, 450, 0)

local rankAnimState: "NONE" | "SMALLER" | "BIGGER" = "NONE"
local rankAnimDuration = 0.0
local lastRank = 1
local shownRank = 1

local timerUpdateAccum = 0.1
local lastTimerText = ""
local lastSpeedRatio = -1.0
local lastNitroRatio = -1.0
local lastNitroUsing: boolean? = nil
local lastNitroGateOpen: boolean? = nil
local lastRankText = ""
local lastRankSizePx = -1
local lastMmX = math.huge
local lastMmY = math.huge
local lastPowerupId = -1
local lastPowerupCount = -1
local lastPowerupW = -1
local lastPowerupH = -1
local lastPowerupSkin = ""
local lastVisTimer: boolean? = nil
local lastVisLaps: boolean? = nil
local lastVisSpeedEnergy: boolean? = nil
local lastVisRankDigit: boolean? = nil
local lastVisPlayerIcons: boolean? = nil
local lastVisMiniMap: boolean? = nil
local lastVisPowerups: boolean? = nil
local notifState = HudNotifications.createState()
local lastHudFontSize = -1
local musicCredit = MusicCreditPopup.create(gui)

local function getIsTouchLayout(): boolean
	if RunService:IsStudio() and localPlayer:GetAttribute("ForceTouchPreview") == true then
		return true
	end
	return UserInputService.TouchEnabled and #UserInputService:GetConnectedGamepads() == 0
end

local lastTouchLayout: boolean? = nil
local cachedPlayerListMargin = 0
local lastThemeKey = ""

local function layoutStaticElements(vw: number, vh: number, minimapVisible: boolean, totalKarts: number, _rank: number)
	cachedSpeedRect = RaceHudMath.computeSpeedometerRect(vw, vh)
	cachedRankAnchor = RaceHudMath.computeRankAnchor(cachedSpeedRect)
	applyRect(speedRoot, cachedSpeedRect)
	applyRect(timerLabel, RaceHudMath.computeTimerRect(vw, vh))
	local lapRect = RaceHudMath.computeLapRect(vw, vh)
	applyRect(lapLabel, lapRect)
	local pillW = math.min(132, math.max(96, lapRect.width))
	localRankPill.Position = UDim2.fromOffset(lapRect.x + lapRect.width - pillW, lapRect.y + lapRect.height + 4)
	localRankPill.Size = UDim2.fromOffset(pillW, 20)
	applyRect(liveDiffLabel, RaceHudMath.computeLiveDiffRect(vw, vh))
	local cdRect = RaceHudMath.computeCountdownAnchor(vw, vh)
	applyRect(countdownLabel, cdRect)
	subBannerLabel.Position = UDim2.fromOffset(cdRect.x, cdRect.y + cdRect.height + 6)
	subBannerLabel.Size = UDim2.fromOffset(cdRect.width, math.max(24, math.floor(cdRect.height * 0.36)))
	local fontScale = SettingsSchema.getFontSizeScale(ClientSettingsState.get().ui.fontSize)
	applyRect(wrongWayLabel, RaceHudMath.computeWrongWayRect(vw, vh, fontScale))
	-- Results card: nearly the whole safe area on short phone screens (rows scroll inside it)
	finishCard.Size = if vh < 420 then UDim2.fromScale(0.96, 0.96) else UDim2.fromScale(0.86, 0.80)

	local isTouchMode = getIsTouchLayout()
	lastTouchLayout = isTouchMode
	local mmMode = ClientSettingsState.get().ui.minimapDisplay
	-- The safe area is the full viewport minus the top bar (device side insets apply equally to the
	-- touch gui, so widths match).
	local insetTL = Vector2.new(0, GuiService:GetGuiInset().Y)
	local insetBR = Vector2.zero
	if isTouchMode then
		-- Touch rects are full-viewport coordinates; shift them into the safe root
		local meter = RaceHudMath.computeTouchEnergyMeterRect(vw + insetTL.X + insetBR.X, vh + insetTL.Y + insetBR.Y)
		meter.x -= insetTL.X
		meter.y -= insetTL.Y
		applyRect(energyRoot, meter)
	else
		applyRect(energyRoot, RaceHudMath.computeEnergyMeterRect(vw, vh))
	end
	cachedMinimapLayout = RaceHudMath.computeMinimapLayout(vw, vh, mmMode, isTouchMode, insetTL.Y)
	-- VR Dash mode: the map lives on the dashboard's map screen and fills it.
	local mapHost = VRHudBridge.minimapHost()
	if mapHost ~= nil then
		local side = math.max(1, math.floor(math.min(mapHost.Size.X.Offset, mapHost.Size.Y.Offset)))
		cachedMinimapLayout = table.clone(cachedMinimapLayout)
		cachedMinimapLayout.x, cachedMinimapLayout.y = 0, 0
		cachedMinimapLayout.width, cachedMinimapLayout.height = side, side
		cachedMinimapLayout.playerIconSize = math.floor(side * 0.14)
		cachedMinimapLayout.aiIconSize = math.floor(side * 0.10)
	end
	minimapRoot.Position = UDim2.fromOffset(cachedMinimapLayout.x, cachedMinimapLayout.y)
	minimapRoot.Size = UDim2.fromOffset(cachedMinimapLayout.width, cachedMinimapLayout.height)
	mmKartMarker.Size = UDim2.fromOffset(cachedMinimapLayout.playerIconSize, cachedMinimapLayout.playerIconSize)

	local bottomMargin = if isTouchMode
		then RaceHudMath.computeTouchControlsHeight(vh + insetTL.Y + insetBR.Y)
		elseif minimapVisible and mmMode == 0 then cachedMinimapLayout.height + cachedMinimapLayout.mapBottom
		else 0
	-- Touch screens use STK's own top offset so more of the list fits above the controls. Otherwise
	-- the list starts lower (under the desktop Menu button), which costs the same space at the bottom.
	local listTop = if isTouchMode then RaceHudMath.PLAYER_LIST_Y_BASE else math.max(RaceHudMath.PLAYER_LIST_Y_BASE, 44)
	cachedPlayerListMargin = bottomMargin + (listTop - RaceHudMath.PLAYER_LIST_Y_BASE)
	-- The held-item badge hangs a quarter icon below its row (race_gui_base.cpp:L1199)
	local widest = RaceHudMath.computePlayerIconRect(vw, vh, totalKarts, cachedPlayerListMargin, 1, true).width
	cachedPlayerListMargin += math.ceil(widest * 0.25)
	local topRect = RaceHudMath.computePlayerIconRect(vw, vh, totalKarts, cachedPlayerListMargin, 1, true)
	playerIconRoot.Position = UDim2.fromOffset(topRect.x, listTop)
	playerIconRoot.Size = UDim2.fromOffset(topRect.width, math.max(topRect.height, totalKarts * (topRect.height + 2)))

	-- Arena / soccer tracks: filled navmesh rectangles projected like any other world point
	-- (Track::mapPoint2MiniMap); no driveline, no start tick.
	if activeArenaMinimap ~= nil then
		startTick.Visible = false
		for _, entry in arenaFloorFrames do
			local r = entry.rect
			local ax, ay = RaceHudMath.projectToMinimap(
				r.x0,
				r.z0,
				arenaBounds,
				cachedMinimapLayout.width,
				cachedMinimapLayout.height,
				false
			)
			local bx, by = RaceHudMath.projectToMinimap(
				r.x1,
				r.z1,
				arenaBounds,
				cachedMinimapLayout.width,
				cachedMinimapLayout.height,
				false
			)
			-- the map's Y axis is flipped, so the top-left corner is the smaller of each pair
			entry.frame.Position = UDim2.fromOffset(math.min(ax, bx), math.min(ay, by))
			entry.frame.Size = UDim2.fromOffset(math.abs(bx - ax) + 0.5, math.abs(by - ay) + 0.5)
		end
	else
		startTick.Visible = true
		-- Project canonical driveline quad centers through RaceHudMath.projectToMinimap
		local centers = activeHudTrack.drivelineQuadCenters
		local projected: { { number } } = table.create(#centers)
		for i, c in centers do
			local px, py = RaceHudMath.projectToMinimap(
				c.x,
				c.z,
				arenaBounds,
				cachedMinimapLayout.width,
				cachedMinimapLayout.height,
				false
			)
			projected[i] = { px, py }
			quadDots[i].Position = UDim2.fromOffset(px, py)
		end
		for i = 1, #drivelineSegments do
			setLineSegment(
				drivelineSegments[i],
				projected[i][1],
				projected[i][2],
				projected[i + 1][1],
				projected[i + 1][2],
				3
			)
		end
		for _, bs in branchSegments do
			local ax, ay = RaceHudMath.projectToMinimap(
				bs.a.x,
				bs.a.z,
				arenaBounds,
				cachedMinimapLayout.width,
				cachedMinimapLayout.height,
				false
			)
			local bx, by = RaceHudMath.projectToMinimap(
				bs.b.x,
				bs.b.z,
				arenaBounds,
				cachedMinimapLayout.width,
				cachedMinimapLayout.height,
				false
			)
			setLineSegment(bs.seg, ax, ay, bx, by, 2)
		end
		local sx, sy = RaceHudMath.projectToMinimap(
			activeHudTrack.startPos.x,
			activeHudTrack.startPos.z,
			arenaBounds,
			cachedMinimapLayout.width,
			cachedMinimapLayout.height,
			false
		)
		startTick.Position = UDim2.fromOffset(sx, sy)
	end
end

RunService:BindToRenderStep("OpenKartGameHud", Enum.RenderPriority.Camera.Value + 2, function(dt: number)
	local userSettings = ClientSettingsState.get()
	do
		local safeW, safeH, topBar = getSafeArea(fpsGui)
		local phase = ClientSessionState.get().phase
		local menuGui = playerGui:FindFirstChild("OpenKartMenuGui")
		local context: RaceHudMath.FpsPillContext = if phase ~= "RACING" and phase ~= "LOADING"
			then (if menuGui ~= nil and menuGui:GetAttribute("MenuScreen") == "MENU" then "menuMain" else "menu")
			elseif getIsTouchLayout() then "touchRace"
			elseif RaceHudMath.isArenaMode(ClientSessionState.get().config.raceType) then "arenaRace"
			else "race"
		local pill = RaceHudMath.computeFpsPillRect(safeW, safeH, context, topBar)
		fpsLabel.Position = UDim2.fromOffset(pill.x, pill.y)
		fpsLabel.Size = UDim2.fromOffset(pill.width, pill.height)
	end
	fpsLabel.Visible = userSettings.ui.showFps
	if userSettings.ui.showFps and dt > 0 then
		fpsSampleAccum += dt
		fpsSampleFrames += 1
		if fpsSampleAccum >= 0.25 then
			local fps = math.floor(fpsSampleFrames / fpsSampleAccum + 0.5)
			fpsLabel.Text = string.format("%d FPS", fps)
			fpsSampleAccum = 0.0
			fpsSampleFrames = 0
		end
	end
	if userSettings.ui.fontSize ~= lastHudFontSize then
		lastHudFontSize = userSettings.ui.fontSize
		local fScale = SettingsSchema.getFontSizeScale(lastHudFontSize)
		fpsLabel.TextSize = math.max(10, math.round(13 * fScale))
		bestLapValueLabel.TextSize = math.max(12, math.round(16 * fScale))
		resultsSummaryLabel.TextSize = math.max(11, math.round(14 * fScale))
		if lastViewportW > 0 and lastViewportH > 0 then
			applyRect(wrongWayLabel, RaceHudMath.computeWrongWayRect(lastViewportW, lastViewportH, fScale))
		end
	end
	local activeSkin: SettingsSchema.SkinName = userSettings.ui.skin :: SettingsSchema.SkinName
	local isCartoonSkin = (activeSkin :: string) == "Cartoon"
	local themeKey = userSettings.ui.skin .. "/" .. userSettings.ui.skinVariant
	if themeKey ~= lastThemeKey then
		lastThemeKey = themeKey
		ClassicSkin.applyTheme(finishCard, activeSkin, userSettings.ui.skinVariant, 1)
		applyWrongWayTheme(activeSkin, userSettings.ui.skinVariant)
	end

	-- A spectator has no kart HUD: the spectator bar replaces it (docs/decisions.md section 35).
	local inRacing = ClientSessionState.get().phase == "RACING" and ClientSessionState.get().spectator ~= true
	if gui.Enabled ~= inRacing then
		gui.Enabled = inRacing
	end
	if not inRacing then
		pauseDialog.forceClose()
		lastPauseResetSeq = -1
		syncBasketballMarkers({}, "")
		HudNotifications.reset(notifState, nil)
		MusicCreditPopup.hide(musicCredit)
		speedRoot.Visible = false
		energyRoot.Visible = false
		rankLabel.Visible = false
		timerLabel.Visible = false
		timerLabel.Text = "00:00.000"
		lastTimerText = ""
		lapLabel.Visible = false
		lapLabel.Text = ""
		liveDiffLabel.Visible = false
		playerIconRoot.Visible = false
		minimapRoot.Visible = false
		powerupRoot.Visible = false
		modeMessageLabel.Visible = false
		modeMessageLabel.Text = ""
		countdownLabel.Visible = false
		countdownLabel.Text = ""
		subBannerLabel.Visible = false
		subBannerLabel.Text = ""
		fastestLapBanner.Visible = false
		fastestLapBanner.Text = ""
		finishCard.Visible = false
		finishShownAtSec = nil
		plungerFaceOverlay.Visible = false
		soccerBallMarker.Visible = false
		redFlagBaseGhost.Visible = false
		blueFlagBaseGhost.Visible = false
		redFlagMarker.Visible = false
		blueFlagMarker.Visible = false
		wrongWayLabel.Visible = false
		lastVisSpeedEnergy = nil
		lastVisTimer = nil
		lastVisLaps = nil
		lastVisRankDigit = nil
		lastVisPlayerIcons = nil
		lastVisMiniMap = nil
		lastVisPowerups = nil
		return
	end
	debug.profilebegin("OpenKart_GameHud")
	local renderHud = HudState.get()
	local standingsInput: { Standings.StandingsEntry } = if renderHud.standingsEntries ~= nil
			and #renderHud.standingsEntries > 0
		then renderHud.standingsEntries
		else {
			{
				id = "local",
				lap = renderHud.lap,
				checkpoint = renderHud.checkpoint,
				distance = renderHud.distance,
				initialPosition = 1,
			},
		}
	local rank, totalKarts = Standings.getRankForId(standingsInput, "local")
	local inRacePhase = renderHud.ready and RaceState.isRacePhase(renderHud.racePhase :: RaceState.RacePhase)
	local isMultitouch = getIsTouchLayout()
	local hasGhostKarts = renderHud.ghostPoses ~= nil and #renderHud.ghostPoses > 0
	local ghostCount = if renderHud.ghostPoses ~= nil then #renderHud.ghostPoses else 0
	local vis = RaceHudMath.getModeVisibility(renderHud.raceMode, {
		isRacePhase = inRacePhase,
		hasGhostKarts = hasGhostKarts,
		numKarts = math.max(totalKarts, 1 + ghostCount),
		hasNavMesh = true,
		isMultitouch = isMultitouch,
	})
	vis.showMiniMap = vis.showMiniMap and (userSettings.ui.minimapDisplay ~= 2)
	local cfgRaceType = ClientSessionState.get().config.raceType
	local modeFtl = cfgRaceType == "FOLLOW_THE_LEADER"
	local modeEgg = cfgRaceType == "EASTER_EGG_HUNT"
	local modeSnap = ClientModeState.get()
	if modeEgg then
		vis.showLaps = true -- the lap slot carries the egg counter in this mode
	end
	if ClientSessionState.get().config.tutorial == true then
		vis.showLaps = false -- the tutorial's lap limit is never the goal
		vis.showTimer = false -- TutorialWorld::shouldDrawTimer (tutorial_world.hpp)
	end

	local currentTouchLayout = getIsTouchLayout()
	local camera = Workspace.CurrentCamera
	if camera then
		MusicCreditPopup.update(musicCredit, {
			racePhase = if renderHud.ready then renderHud.racePhase else "",
			raceTick = renderHud.raceTick,
			musicId = getActiveTrack().musicId,
			audio = userSettings.audio,
			skin = activeSkin,
			fontScale = SettingsSchema.getFontSizeScale(userSettings.ui.fontSize),
			viewport = camera.ViewportSize,
		})
		local safeW, safeH = getSafeArea(gui)
		local vw = math.max(1, math.floor(safeW))
		local vh = math.max(1, math.floor(safeH))
		local mmFlag = if vis.showMiniMap then userSettings.ui.minimapDisplay else 2
		if
			vw > 0
			and vh > 0
			and (
				vw ~= lastViewportW
				or vh ~= lastViewportH
				or mmFlag ~= lastMinimapMode
				or totalKarts ~= lastTotalKarts
				or currentTouchLayout ~= lastTouchLayout
				or VRHudBridge.generation() ~= lastBridgeGeneration
			)
		then
			if VRHudBridge.generation() ~= lastBridgeGeneration then
				lastBridgeGeneration = VRHudBridge.generation()
				-- Whatever the cockpit hid has to be shown again when the HUD takes it back.
				lastVisSpeedEnergy, lastVisTimer, lastVisLaps = nil, nil, nil
				lastVisRankDigit, lastVisPlayerIcons, lastVisMiniMap, lastVisPowerups = nil, nil, nil, nil
				lastMmX, lastMmY = -1, -1
			end
			lastViewportW = vw
			lastViewportH = vh
			lastMinimapMode = mmFlag
			lastTotalKarts = totalKarts
			layoutStaticElements(vw, vh, vis.showMiniMap, totalKarts, rank)
		end
	end

	local arenaSnap = if modeSnap ~= nil then modeSnap.arena else nil
	local arenaOver = arenaSnap ~= nil and arenaSnap.over == true
	local showResults = renderHud.raceFinished or arenaOver

	-- Touch layouts pause from their own button; the desktop one would cover the player list.
	-- Hide all live HUD overlays while the post-match results screen is open.
	if showResults then
		speedRoot.Visible = false
		energyRoot.Visible = false
		rankLabel.Visible = false
		timerLabel.Visible = false
		lapLabel.Visible = false
		liveDiffLabel.Visible = false
		playerIconRoot.Visible = false
		minimapRoot.Visible = false
		powerupRoot.Visible = false
		raceMenuBtn.Visible = false
		modeMessageLabel.Visible = false
		countdownLabel.Visible = false
		subBannerLabel.Visible = false
		wrongWayLabel.Visible = false
		fastestLapBanner.Visible = false
		lastVisSpeedEnergy = nil
		lastVisTimer = nil
		lastVisLaps = nil
		lastVisRankDigit = nil
		lastVisPlayerIcons = nil
		lastVisMiniMap = nil
		lastVisPowerups = nil
	else
		local showSpeedEnergy = vis.showSpeedAndEnergy
		if lastVisSpeedEnergy ~= showSpeedEnergy then
			lastVisSpeedEnergy = showSpeedEnergy
			speedRoot.Visible = showSpeedEnergy
		end
		if raceMenuBtn.Visible == currentTouchLayout then
			raceMenuBtn.Visible = not currentTouchLayout
			local touchX = if currentTouchLayout then 0.5 else 0
			footer.AnchorPoint = Vector2.new(touchX, 1)
			footer.Position =
				UDim2.new(touchX, if currentTouchLayout then 0 else 12, 1, if currentTouchLayout then -2 else -8)
			footer.Size = if currentTouchLayout then UDim2.new(0.36, 0, 0, 14) else UDim2.fromOffset(480, 18)
			footer.TextScaled = currentTouchLayout
			footer.TextXAlignment = if currentTouchLayout then Enum.TextXAlignment.Center else Enum.TextXAlignment.Left
			footer.Text = if currentTouchLayout then FOOTER_ATTRIBUTION else FOOTER_ATTRIBUTION .. " | F3: Telemetry"
		end
		-- Multitouch hides the speedometer but keeps the nitro meter beside its button
		local showEnergy = showSpeedEnergy or (currentTouchLayout and inRacePhase)
		if energyRoot.Visible ~= showEnergy then
			energyRoot.Visible = showEnergy
		end
		if lastVisTimer ~= vis.showTimer then
			lastVisTimer = vis.showTimer
			timerLabel.Visible = vis.showTimer
		end
		if lastVisLaps ~= vis.showLaps then
			lastVisLaps = vis.showLaps
			lapLabel.Visible = vis.showLaps
		end
		local showRank = showSpeedEnergy and vis.showRankDigit
		if lastVisRankDigit ~= showRank then
			lastVisRankDigit = showRank
			rankLabel.Visible = showRank
		end
		if lastVisPlayerIcons ~= vis.showPlayerIcons then
			lastVisPlayerIcons = vis.showPlayerIcons
			playerIconRoot.Visible = vis.showPlayerIcons
		end
		if lastVisMiniMap ~= vis.showMiniMap then
			lastVisMiniMap = vis.showMiniMap
			minimapRoot.Visible = vis.showMiniMap
		end
	end

	local showSpeedEnergy = not showResults and vis.showSpeedAndEnergy
	local showEnergy = not showResults and (showSpeedEnergy or (currentTouchLayout and inRacePhase))
	local showRank = not showResults and showSpeedEnergy and vis.showRankDigit

	if not renderHud.ready then
		wrongWayLabel.Visible = false
		if lastSpeedRatio ~= 0.0 then
			lastSpeedRatio = 0.0
			speedHalf1.container.Visible = false
			speedHalf2.container.Visible = false
		end
		if lastNitroRatio ~= 0.0 then
			lastNitroRatio = 0.0
			energyFill.container.Visible = false
		end
		debug.profileend()
		return
	end

	-- 1) Elapsed race timer (deterministic from raceTick / finishTimeSec) + Lap Counter + Countdown / Finish Banners
	local nowSec = os.clock()
	if not showResults and vis.showTimer then
		timerUpdateAccum += dt
		if timerUpdateAccum >= 0.05 then
			timerUpdateAccum %= 0.05
			local elapsedSec = renderHud.finishTimeSec or renderHud.raceElapsedSec
			local timerColor = Color3.fromRGB(255, 255, 255)
			if modeFtl then
				-- FTL shows the countdown to the next elimination (CLOCK_COUNTDOWN); orange <= 3 s, yellow <= 8 s
				local left = ClientModeState.ftlTimeLeft()
				if left ~= nil then
					elapsedSec = left
					if left <= RaceModeTuning.FTL_TIMER_ORANGE_SEC then
						timerColor = Color3.fromRGB(255, 140, 30)
					elseif left <= RaceModeTuning.FTL_TIMER_YELLOW_SEC then
						timerColor = Color3.fromRGB(255, 230, 60)
					end
				end
			elseif modeEgg then
				local chrono = ClientModeState.eggElapsed()
				if chrono ~= nil then
					elapsedSec = chrono
				end
			end
			timerLabel.TextColor3 = timerColor
			local nextText = RaceHudMath.formatRaceTime(elapsedSec)
			if nextText ~= lastTimerText then
				lastTimerText = nextText
				timerLabel.Text = nextText
			end
		end
	end
	if not showResults and vis.showLaps then
		if modeEgg then
			local egg = if modeSnap ~= nil then modeSnap.egg else nil
			lapLabel.Text = if egg ~= nil then string.format("Eggs: %d / %d", egg.found, egg.total) else "Eggs: 0 / 0"
		else
			lapLabel.Text = RaceHudMath.formatLapText(renderHud.lap, renderHud.totalLaps)
		end
	end
	local sessionSnap = ClientSessionState.get()
	local myRankProf = ClientRankingState.getLocalProfile()
	if not showResults and inRacePhase and sessionSnap.inLobbySession and myRankProf ~= nil then
		localRankPill.Text = RankingEngine.formatCompactPill(myRankProf.rank, myRankProf.points)
		localRankPill.Visible = true
	else
		localRankPill.Visible = false
	end

	-- Mode banner
	local modeMessage = ""
	local modeMessageColor = Color3.fromRGB(255, 232, 130)
	if modeFtl and modeSnap ~= nil and modeSnap.ftl ~= nil then
		if ClientModeState.isEliminated(tostring(renderHud.localKartId)) then
			modeMessage = "You were eliminated!"
			modeMessageColor = Color3.fromRGB(255, 120, 100)
		elseif inRacePhase and renderHud.raceElapsedSec < 4 then
			modeMessage = "Follow the leader!"
		end
	elseif modeEgg and modeSnap ~= nil and modeSnap.egg ~= nil and modeSnap.egg.complete then
		modeMessage = "All eggs found! " .. RaceHudMath.formatStkTime(modeSnap.egg.finishTime)
		if modeSnap.egg.newBest == true then
			modeMessage ..= "  New best!"
		elseif modeSnap.egg.best ~= nil then
			modeMessage ..= "  Best " .. RaceHudMath.formatStkTime(modeSnap.egg.best)
		end
	end
	modeMessageLabel.Visible = not showResults and modeMessage ~= ""
	if modeMessage ~= "" then
		modeMessageLabel.Text = modeMessage
		modeMessageLabel.TextColor3 = modeMessageColor
	end

	if
		not showResults
		and vis.showLiveDifference
		and renderHud.ghostLiveDelta ~= nil
		and renderHud.ghostLiveDelta.valid
	then
		local dSec = renderHud.ghostLiveDelta.deltaSec
		local dr, dg, db = RaceHudMath.computeLiveDiffColor(dSec)
		liveDiffLabel.TextColor3 = Color3.fromRGB(dr, dg, db)
		liveDiffLabel.Text = RaceHudMath.formatLiveDelta(dSec)
		liveDiffLabel.Visible = true
	else
		liveDiffLabel.Visible = false
	end

	-- Edge-triggered lap & false-start notifications (start boost is VFX-only, no text toast)
	HudNotifications.step(notifState, {
		inRacing = inRacing,
		racePhase = renderHud.racePhase,
		raceTick = renderHud.raceTick,
		resetSeq = renderHud.resetSeq,
		lap = renderHud.lap,
		totalLaps = renderHud.totalLaps,
		raceFinished = renderHud.raceFinished,
		startupPenaltyTicks = renderHud.startupPenaltyTicks,
		rescueTicks = renderHud.rescueTicks,
	}, nowSec)

	local cdText = RaceState.getCountdownText(renderHud.racePhase :: RaceState.RacePhase)
	if not showResults and cdText ~= nil then
		countdownLabel.Visible = true
		countdownLabel.Text = cdText
		if cdText == "Go!" then
			countdownLabel.TextColor3 = Color3.fromRGB(95, 255, 130)
		elseif cdText == "Set!" then
			countdownLabel.TextColor3 = Color3.fromRGB(255, 225, 80)
		else
			countdownLabel.TextColor3 = Color3.fromRGB(255, 100, 80)
		end
	elseif not showResults and nowSec < notifState.lapToastExpirySec and notifState.lapToastText ~= "" then
		countdownLabel.Visible = true
		countdownLabel.Text = notifState.lapToastText
		countdownLabel.TextColor3 = if notifState.lapToastText == "FINAL LAP!"
			then Color3.fromRGB(255, 120, 95)
			else Color3.fromRGB(255, 235, 140)
	else
		countdownLabel.Visible = false
	end

	if not showResults and nowSec < notifState.subToastExpirySec and notifState.subToastText ~= "" then
		subBannerLabel.Visible = true
		subBannerLabel.Text = notifState.subToastText
		subBannerLabel.TextColor3 = Color3.fromRGB(255, 95, 95)
	else
		subBannerLabel.Visible = false
	end

	wrongWayLabel.Visible = not showResults
		and renderHud.wrongWay
		and not renderHud.raceFinished
		and not renderHud.isPaused

	if lastPauseResetSeq == -1 then
		lastPauseResetSeq = renderHud.resetSeq
	elseif renderHud.resetSeq ~= lastPauseResetSeq then
		lastPauseResetSeq = renderHud.resetSeq
		pauseDialog.forceClose()
	end
	if showResults and pauseDialog.isOpen() then
		pauseDialog.forceClose()
	end

	local fl = renderHud.fastestLap
	if fl ~= nil and fl.timeTicks > 0 and (nowSec - fl.receivedAtSec) < 4.0 and not showResults then
		fastestLapBanner.Visible = true
		fastestLapBanner.Text = string.format(
			"New fastest lap\n%s by %s",
			RaceHudMath.formatStkTime(FixedStep.ticksToTime(fl.timeTicks)),
			fl.holderName
		)
	else
		fastestLapBanner.Visible = false
	end

	if showResults then
		if finishShownAtSec == nil then
			finishShownAtSec = nowSec
		end
		finishCard.Visible = true
		-- In multiplayer, hide Restart / Setup New Race so nobody can unilaterally restart the match;
		-- offer Leave Server + host Return to Lobby / guest Back to Lobby instead.
		local inMpLobby = ClientSessionState.get().inLobbySession
		if inMpLobby then
			finishRestartBtn.Visible = false
			finishMenuBtn.Position = UDim2.fromScale(0.00, 0)
			finishMenuBtn.Size = UDim2.fromScale(0.48, 1)
			ClassicSkin.setButtonText(finishMenuBtn, "Leave Server")
			finishSetupBtn.Position = UDim2.fromScale(0.52, 0)
			finishSetupBtn.Size = UDim2.fromScale(0.48, 1)
			ClassicSkin.setButtonText(
				finishSetupBtn,
				if ClientSessionState.isLocalHost() then "Return to Lobby" else "Back to Lobby"
			)
		else
			finishRestartBtn.Visible = true
			finishMenuBtn.Position = UDim2.fromScale(0.00, 0)
			finishMenuBtn.Size = UDim2.fromScale(0.32, 1)
			ClassicSkin.setButtonText(finishMenuBtn, "Back to the menu")
			finishSetupBtn.Position = UDim2.fromScale(0.34, 0)
			finishSetupBtn.Size = UDim2.fromScale(0.32, 1)
			ClassicSkin.setButtonText(finishSetupBtn, "Setup New Race")
			ClassicSkin.setButtonText(finishRestartBtn, "Restart")
		end
		local animElapsed = nowSec - (finishShownAtSec :: number)
		local localSid = tostring(if localPlayer.UserId ~= 0 then localPlayer.UserId else renderHud.localKartId)
		local resultsModel = MatchResultsModel.build({
			raceType = cfgRaceType,
			arenaSnap = arenaSnap,
			localSid = localSid,
			localDisplayName = localPlayer.Name,
			localKartId = renderHud.localKartSpecId,
			trackName = activeHudTrack.name or ClientSessionState.get().config.trackId,
		})
		finishTitle.Text = resultsModel.title

		if resultsModel.layoutKind == "SOCCER" or resultsModel.layoutKind == "CAPTURE_THE_FLAG" then
			finishOutcomeBanner.Visible = true
			finishOutcomeBanner.Text = resultsModel.bannerText or "MATCH OVER"
			if resultsModel.bannerColor ~= nil then
				finishOutcomeBanner.TextColor3 = Color3.fromRGB(
					resultsModel.bannerColor[1],
					resultsModel.bannerColor[2],
					resultsModel.bannerColor[3]
				)
			end
			resultsTableBox.Visible = false
			resultsInfoBox.Visible = false
			teamResultsArea.Visible = true
			if resultsModel.finalScore ~= nil then
				finalScoreLabel.Text = resultsModel.finalScore.label
			end

			local isSoccer = resultsModel.layoutKind == "SOCCER"
			local panelHeight = if isSoccer then UDim2.new(0.49, 0, 0.64, -52) else UDim2.new(0.49, 0, 1, -52)
			redTeamPanel.box.Size = panelHeight
			blueTeamPanel.box.Size = panelHeight
			goalTimelinePanel.Visible = isSoccer

			local function populateTeamPanel(panel: TeamPanelWidget, roster: { MatchResultsModel.TeamRosterEntry })
				panel.headerCol1.Text = if isSoccer then "Goals" else "Cap"
				panel.headerCol2.Visible = not isSoccer
				panel.headerCol3.Visible = not isSoccer
				panel.headerCol2.Text = "Ret/Tag"
				panel.headerCol3.Text = "Pts"
				for idx, entry in roster do
					local row = getOrCreateTeamRow(panel, idx)
					row.container.Visible = true
					row.icon.Image = SkinIconResolver.getKartIcon(entry.kartId, activeSkin)
					row.nameLabel.Font = if isCartoonSkin then Enum.Font.Cartoon else ClassicSkin.FONT_BODY
					row.nameLabel.Text = entry.name
					row.stat1Label.Text = if isSoccer then tostring(entry.goals) else tostring(entry.captures)
					row.stat2Label.Visible = not isSoccer
					row.stat3Label.Visible = not isSoccer
					row.stat2Label.Text = string.format("%d/%d", entry.returns, entry.tags)
					row.stat3Label.Text = tostring(entry.score)
					if entry.isLocal then
						row.bg.BackgroundColor3 = Color3.fromRGB(80, 170, 255)
						row.bg.BackgroundTransparency = 0.72
					else
						row.bg.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
						row.bg.BackgroundTransparency = 0.88
					end
				end
				for idx = #roster + 1, #panel.rows do
					panel.rows[idx].container.Visible = false
				end
				panel.scroll.CanvasSize = UDim2.fromOffset(0, #roster * 32)
			end
			populateTeamPanel(redTeamPanel, resultsModel.redRoster)
			populateTeamPanel(blueTeamPanel, resultsModel.blueRoster)

			if isSoccer then
				local timeline = resultsModel.goalTimeline
				if #timeline == 0 then
					local row = getOrCreateGoalRow(1)
					row.container.Visible = true
					row.icon.Image = ""
					row.text.Text = "No goals scored"
					row.text.TextColor3 = Color3.fromRGB(205, 212, 226)
					row.time.Text = ""
					for idx = 2, #goalTimelineRows do
						goalTimelineRows[idx].container.Visible = false
					end
					goalTimelineScroll.CanvasSize = UDim2.fromOffset(0, 26)
				else
					for idx, g in timeline do
						local row = getOrCreateGoalRow(idx)
						row.container.Visible = true
						row.icon.Image = SkinIconResolver.getKartIcon(g.kartId, activeSkin)
						local teamTag = if g.team == 0 then "[Red]" else "[Blue]"
						local ogTag = if g.ownGoal then " (Own Goal)" else ""
						row.text.Text = string.format("%s %s%s", teamTag, g.name, ogTag)
						row.text.TextColor3 = if g.ownGoal
							then Color3.fromRGB(255, 110, 100)
							elseif g.team == 0 then Color3.fromRGB(255, 165, 160)
							else Color3.fromRGB(150, 195, 255)
						row.time.Text = g.timeText
					end
					for idx = #timeline + 1, #goalTimelineRows do
						goalTimelineRows[idx].container.Visible = false
					end
					goalTimelineScroll.CanvasSize = UDim2.fromOffset(0, #timeline * 26)
				end
			end
		elseif resultsModel.layoutKind == "THREE_STRIKES" or resultsModel.layoutKind == "FREE_FOR_ALL" then
			finishOutcomeBanner.Visible = true
			finishOutcomeBanner.Text = resultsModel.bannerText or "MATCH OVER"
			if resultsModel.bannerColor ~= nil then
				finishOutcomeBanner.TextColor3 = Color3.fromRGB(
					resultsModel.bannerColor[1],
					resultsModel.bannerColor[2],
					resultsModel.bannerColor[3]
				)
			end
			teamResultsArea.Visible = false
			resultsInfoBox.Visible = false
			resultsTableBox.Visible = true
			resultsTableBox.Position = UDim2.fromOffset(0, 86)
			resultsTableBox.Size = UDim2.new(1, 0, 1, -142)

			local showCol4 = resultsModel.layoutKind == "THREE_STRIKES"
			posColHeader.Text = resultsModel.columns[1] or "Pos"
			nameColHeader.Text = resultsModel.columns[2] or "Kart"
			timeColHeader.Text = resultsModel.columns[3] or "Score / Hits"
			bestColHeader.Visible = showCol4
			bestColHeader.Text = resultsModel.columns[4] or ""

			for idx, bRow in resultsModel.rows do
				local row = getOrCreateResultRow(idx)
				row.container.Visible = true
				local tSlide = math.clamp((animElapsed - (idx - 1) * 0.1) / 0.2, 0.0, 1.0)
				local xSlide = -320 * (1.0 - tSlide)
				row.container.Position = UDim2.fromOffset(math.round(xSlide), (idx - 1) * 38)
				row.posLabel.Text = RaceHudMath.formatOrdinal(bRow.rank)
				row.icon.Image = SkinIconResolver.getKartIcon(bRow.kartId, activeSkin)
				row.nameLabel.Font = if isCartoonSkin then Enum.Font.Cartoon else ClassicSkin.FONT_BODY
				row.nameLabel.Text = bRow.name
				row.timeLabel.Text = bRow.col3Text
				row.bestLapLabel.Visible = showCol4
				row.bestLapLabel.Text = bRow.col4Text
				if bRow.isLocal then
					row.bg.BackgroundColor3 = Color3.fromRGB(80, 170, 255)
					row.bg.BackgroundTransparency = 0.72
				elseif bRow.eliminated then
					row.bg.BackgroundColor3 = Color3.fromRGB(160, 160, 170)
					row.bg.BackgroundTransparency = 0.92
				else
					row.bg.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
					row.bg.BackgroundTransparency = 0.88
				end
			end
			for idx = #resultsModel.rows + 1, #resultRows do
				resultRows[idx].container.Visible = false
			end
			resultsRowsArea.CanvasSize = UDim2.fromOffset(0, #resultsModel.rows * 38)
		else
			finishOutcomeBanner.Visible = false
			teamResultsArea.Visible = false
			resultsTableBox.Visible = true
			resultsTableBox.Position = UDim2.fromOffset(0, 52)
			resultsTableBox.Size = UDim2.new(0.66, -8, 1, -114)
			resultsInfoBox.Visible = true
			local rankRes = renderHud.rankingRaceResult or ClientRankingState.getLastRaceResult()
			local isRankedRace = rankRes ~= nil and rankRes.ranked == true
			local narrowPhone = hudSafeRoot.AbsoluteSize.X > 0 and hudSafeRoot.AbsoluteSize.X < 600
			posColHeader.Text = "Pos"
			nameColHeader.Text = "Kart"
			timeColHeader.Text = "Finish Time"
			bestColHeader.Text = "Best Lap"
			ratingColHeader.Text = "Rating"

			if isRankedRace then
				if narrowPhone then
					posColHeader.Position = UDim2.fromScale(0.00, 0)
					posColHeader.Size = UDim2.fromScale(0.10, 1)
					nameColHeader.Position = UDim2.fromScale(0.17, 0)
					nameColHeader.Size = UDim2.fromScale(0.36, 1)
					timeColHeader.Position = UDim2.fromScale(0.53, 0)
					timeColHeader.Size = UDim2.fromScale(0.22, 1)
					bestColHeader.Visible = false
					ratingColHeader.Position = UDim2.fromScale(0.75, 0)
					ratingColHeader.Size = UDim2.fromScale(0.25, 1)
					ratingColHeader.Visible = true
				else
					posColHeader.Position = UDim2.fromScale(0.00, 0)
					posColHeader.Size = UDim2.fromScale(0.09, 1)
					nameColHeader.Position = UDim2.fromScale(0.15, 0)
					nameColHeader.Size = UDim2.fromScale(0.30, 1)
					timeColHeader.Position = UDim2.fromScale(0.45, 0)
					timeColHeader.Size = UDim2.fromScale(0.19, 1)
					bestColHeader.Position = UDim2.fromScale(0.64, 0)
					bestColHeader.Size = UDim2.fromScale(0.16, 1)
					bestColHeader.Visible = true
					ratingColHeader.Position = UDim2.fromScale(0.80, 0)
					ratingColHeader.Size = UDim2.fromScale(0.20, 1)
					ratingColHeader.Visible = true
				end
			else
				posColHeader.Position = UDim2.fromScale(0.00, 0)
				posColHeader.Size = UDim2.fromScale(0.11, 1)
				nameColHeader.Position = UDim2.fromScale(0.18, 0)
				nameColHeader.Size = UDim2.fromScale(0.36, 1)
				timeColHeader.Position = UDim2.fromScale(0.54, 0)
				timeColHeader.Size = UDim2.fromScale(0.24, 1)
				bestColHeader.Position = UDim2.fromScale(0.78, 0)
				bestColHeader.Size = UDim2.fromScale(0.22, 1)
				bestColHeader.Visible = true
				ratingColHeader.Visible = false
			end

			local standingsForResults: { Standings.StandingsEntry } = table.clone(standingsInput)
			local ghostIds: { [string]: boolean } = {}
			if renderHud.ghostFinishRows ~= nil then
				for _, gr in ipairs(renderHud.ghostFinishRows) do
					ghostIds[gr.id] = true
					table.insert(standingsForResults, {
						id = gr.id,
						kartId = gr.kartId,
						displayName = gr.displayName,
						lap = renderHud.totalLaps,
						checkpoint = 0,
						distance = 0,
						finished = true,
						finishTime = gr.totalTimeMs / 1000.0,
						bestLapTicks = math.max(1, math.round((gr.bestLapMs / 1000.0) * FixedStep.PHYSICS_FPS)),
					})
				end
			end
			local sortedFinish = Standings.compute(standingsForResults)
			local bestLapOverallTicks = if fl ~= nil and fl.timeTicks > 0 then fl.timeTicks else renderHud.bestLapTicks
			local bestLapHolder = if fl ~= nil and fl.timeTicks > 0 then fl.holderName else "You"
			if bestLapOverallTicks > 0 then
				bestLapValueLabel.Text = string.format(
					"%s\nby %s",
					RaceHudMath.formatStkTime(FixedStep.ticksToTime(bestLapOverallTicks)),
					bestLapHolder
				)
			else
				bestLapValueLabel.Text = "--:--.--"
			end

			local finSec = renderHud.finishTimeSec or renderHud.raceElapsedSec
			resultsSummaryLabel.Text = string.format(
				"Your Rank: %s\nYour Time: %s\nTrack: %s",
				RaceHudMath.formatOrdinal(rank),
				RaceHudMath.formatStkTime(finSec),
				activeHudTrack.name or ClientSessionState.get().config.trackId
			)
			local grRes = renderHud.ghostRunResult
			if rankRes ~= nil then
				if rankRes.ranked == true then
					local myUid = if localPlayer.UserId ~= 0 then localPlayer.UserId else 1
					local myDelta = rankRes.results[myUid]
					if myDelta ~= nil then
						local dStr = RankingEngine.formatDelta(myDelta.delta)
						local colorHex = if math.round(myDelta.delta) > 0
							then "#5CE87A"
							elseif math.round(myDelta.delta) < 0 then "#FF6B6B"
							else "#DCE4F0"
						rankingResultBadgeLabel.Text = string.format(
							'<font color="#FFD84D"><b>RANKED MATCH</b></font>\n<font color="%s"><b>%d pts (%s)</b></font>',
							colorHex,
							RankingEngine.displayPoints(myDelta.newPoints),
							dStr
						)
						rankingResultBadgeLabel.Visible = true
					else
						rankingResultBadgeLabel.Visible = false
					end
				else
					local why = rankRes.reasonText or "Unranked"
					rankingResultBadgeLabel.Text =
						string.format('<font color="#B0B8C8"><b>UNRANKED MATCH</b>\n(%s)</font>', why)
					rankingResultBadgeLabel.Visible = true
				end
			else
				rankingResultBadgeLabel.Visible = false
			end
			if rankingResultBadgeLabel.Visible then
				ghostResultBadgeLabel.Position = UDim2.fromOffset(14, 252)
				ghostResultBadgeLabel.Size = UDim2.new(1, -28, 1, -260)
			else
				ghostResultBadgeLabel.Position = UDim2.fromOffset(14, 206)
				ghostResultBadgeLabel.Size = UDim2.new(1, -28, 1, -214)
			end
			if grRes ~= nil and cfgRaceType == "TIME_TRIAL" then
				local badgeLines: { string } = {}
				if grRes.rejectedReason ~= nil then
					table.insert(badgeLines, '<font color="#C0C8D8">Ghost not saved (debug/invalid run)</font>')
				else
					if grRes.isNewPB then
						local imp = ""
						if grRes.prevPbMs ~= nil and grRes.totalTimeMs ~= nil then
							imp = string.format(" (-%.2fs)", (grRes.prevPbMs - grRes.totalTimeMs) / 1000.0)
						end
						table.insert(badgeLines, '<font color="#FFD84D"><b>NEW PERSONAL BEST!' .. imp .. "</b></font>")
					end
					if grRes.isNewTop10 then
						local rankStr = if grRes.globalRank ~= nil
							then string.format(" (#%d)", grRes.globalRank)
							else ""
						table.insert(
							badgeLines,
							'<font color="#5FE1FF"><b>NEW TOP 10 GLOBAL GHOST UPLOADED!' .. rankStr .. "</b></font>"
						)
					end
					if grRes.storageMode == "session" then
						table.insert(badgeLines, '<font color="#B0B8C8">Saved locally (this session)</font>')
					elseif grRes.storageMode == "cloud" then
						table.insert(badgeLines, '<font color="#8CE8A0">Saved to Cloud</font>')
					end
				end
				ghostResultBadgeLabel.Text = table.concat(badgeLines, "\n")
				ghostResultBadgeLabel.Visible = #badgeLines > 0
			else
				ghostResultBadgeLabel.Visible = false
			end

			for idx, r in sortedFinish do
				local row = getOrCreateResultRow(idx)
				row.container.Visible = true
				local tSlide = math.clamp((animElapsed - (idx - 1) * 0.1) / 0.2, 0.0, 1.0)
				local xSlide = -320 * (1.0 - tSlide)
				row.container.Position = UDim2.fromOffset(math.round(xSlide), (idx - 1) * 38)

				local isLocal = (r.id == "local" or r.id == tostring(renderHud.localKartId))
				local rBestTicks = r.entry.bestLapTicks or -1
				local holdsFastest = bestLapOverallTicks > 0 and rBestTicks == bestLapOverallTicks
				row.posLabel.Text = RaceHudMath.formatOrdinal(r.rank)
				row.icon.Image = SkinIconResolver.getKartIcon(r.entry.kartId, activeSkin)
				row.nameLabel.Font = if isCartoonSkin then Enum.Font.Cartoon else ClassicSkin.FONT_BODY
				local displayName = r.entry.displayName or (if isLocal then "You" else r.id)
				row.nameLabel.Text = if holdsFastest then ("★ " .. displayName) else displayName
				row.timeLabel.Text = if modeFtl
					then ""
					elseif r.entry.finished == true and r.entry.finishTime ~= nil then RaceHudMath.formatStkTime(
						r.entry.finishTime
					)
					else string.format(
						"Lap %d/%d",
						math.clamp(r.entry.lap + 1, 1, renderHud.totalLaps),
						renderHud.totalLaps
					)
				row.bestLapLabel.Visible = (not isRankedRace) or not narrowPhone
				row.bestLapLabel.Text = if rBestTicks > 0
					then RaceHudMath.formatStkTime(FixedStep.ticksToTime(rBestTicks))
					else "--:--.--"
				if isRankedRace then
					if narrowPhone then
						row.posLabel.Size = UDim2.fromScale(0.10, 1)
						row.icon.Position = UDim2.new(0.10, 0, 0.5, -14)
						row.nameLabel.Position = UDim2.fromScale(0.17, 0)
						row.nameLabel.Size = UDim2.fromScale(0.36, 1)
						row.timeLabel.Position = UDim2.fromScale(0.53, 0)
						row.timeLabel.Size = UDim2.fromScale(0.22, 1)
						row.ratingLabel.Position = UDim2.fromScale(0.75, 0)
						row.ratingLabel.Size = UDim2.fromScale(0.24, 1)
					else
						row.posLabel.Size = UDim2.fromScale(0.09, 1)
						row.icon.Position = UDim2.new(0.09, 0, 0.5, -14)
						row.nameLabel.Position = UDim2.fromScale(0.15, 0)
						row.nameLabel.Size = UDim2.fromScale(0.30, 1)
						row.timeLabel.Position = UDim2.fromScale(0.45, 0)
						row.timeLabel.Size = UDim2.fromScale(0.19, 1)
						row.bestLapLabel.Position = UDim2.fromScale(0.64, 0)
						row.bestLapLabel.Size = UDim2.fromScale(0.16, 1)
						row.ratingLabel.Position = UDim2.fromScale(0.80, 0)
						row.ratingLabel.Size = UDim2.fromScale(0.19, 1)
					end
					local lookupUid = if isLocal
						then (if localPlayer.UserId ~= 0 then localPlayer.UserId else 1)
						else tonumber(r.id)
					local pDelta = if lookupUid ~= nil and rankRes ~= nil then rankRes.results[lookupUid] else nil
					if pDelta ~= nil then
						local dStr = RankingEngine.formatDelta(pDelta.delta)
						local roundedDelta = math.round(pDelta.delta)
						row.ratingLabel.Text =
							string.format("%d (%s)", RankingEngine.displayPoints(pDelta.newPoints), dStr)
						row.ratingLabel.TextColor3 = if roundedDelta > 0
							then Color3.fromRGB(92, 232, 122)
							elseif roundedDelta < 0 then Color3.fromRGB(255, 107, 107)
							else Color3.fromRGB(220, 228, 240)
					else
						row.ratingLabel.Text = "--"
						row.ratingLabel.TextColor3 = Color3.fromRGB(165, 175, 190)
					end
					row.ratingLabel.Visible = true
				else
					row.posLabel.Size = UDim2.fromScale(0.10, 1)
					row.icon.Position = UDim2.new(0.11, 0, 0.5, -14)
					row.nameLabel.Position = UDim2.fromScale(0.18, 0)
					row.nameLabel.Size = UDim2.fromScale(0.36, 1)
					row.timeLabel.Position = UDim2.fromScale(0.54, 0)
					row.timeLabel.Size = UDim2.fromScale(0.24, 1)
					row.bestLapLabel.Position = UDim2.fromScale(0.78, 0)
					row.bestLapLabel.Size = UDim2.fromScale(0.21, 1)
					row.ratingLabel.Visible = false
				end
				local isGhostRow = ghostIds[r.id] == true
				if isGhostRow then
					row.bg.BackgroundColor3 = Color3.fromRGB(95, 200, 255)
					row.bg.BackgroundTransparency = 0.80
				elseif holdsFastest then
					row.bg.BackgroundColor3 = Color3.fromRGB(255, 200, 60)
					row.bg.BackgroundTransparency = 0.65
				elseif isLocal then
					row.bg.BackgroundColor3 = Color3.fromRGB(80, 170, 255)
					row.bg.BackgroundTransparency = 0.72
				else
					row.bg.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
					row.bg.BackgroundTransparency = 0.88
				end
			end
			for idx = #sortedFinish + 1, #resultRows do
				resultRows[idx].container.Visible = false
			end
			resultsRowsArea.CanvasSize = UDim2.fromOffset(0, #sortedFinish * 38)
		end
	else
		finishShownAtSec = nil
		finishCard.Visible = false
	end

	-- 2) Speedometer CanvasGroup masks updated only when snapped ratio changes
	if showSpeedEnergy then
		local speedRatio = RaceHudMath.snapSpeedRatio(renderHud.speedMps)
		if math.abs(speedRatio - lastSpeedRatio) > 1e-4 then
			lastSpeedRatio = speedRatio
			if speedRatio <= 0.0 then
				speedHalf1.container.Visible = false
				speedHalf2.container.Visible = false
			else
				speedHalf1.container.Visible = true
				local half1Ratio = math.min(speedRatio, 0.5)
				local half1EndDeg = RaceHudMath.computeSpeedSweepAngleDeg(half1Ratio)
				speedHalf1.gradStart.Rotation = RaceHudMath.SPEED_START_DEG - 90.0
				speedHalf1.gradEnd.Rotation = half1EndDeg + 90.0

				if speedRatio > 0.5 then
					speedHalf2.container.Visible = true
					local fullEndDeg = RaceHudMath.computeSpeedSweepAngleDeg(speedRatio)
					speedHalf2.gradStart.Rotation = RaceHudMath.SPEED_MID_DEG - 90.0
					speedHalf2.gradEnd.Rotation = fullEndDeg + 90.0
				else
					speedHalf2.container.Visible = false
				end
			end
		end
	end

	-- 3) Nitro Energy Meter CanvasGroup mask updated only when ratio, nitroUsing, or nitroGateOpen toggles
	if showEnergy then
		local nitroRatio = RaceHudMath.snapNitroRatio(renderHud.nitroEnergy, renderHud.nitroMaxEnergy)
		if
			math.abs(nitroRatio - lastNitroRatio) > 1e-4
			or renderHud.nitroUsing ~= lastNitroUsing
			or renderHud.nitroGateOpen ~= lastNitroGateOpen
		then
			lastNitroRatio = nitroRatio
			lastNitroUsing = renderHud.nitroUsing
			lastNitroGateOpen = renderHud.nitroGateOpen
			if nitroRatio <= 0.0 then
				energyFill.container.Visible = false
			else
				energyFill.container.Visible = true
				local isGatedClosed = (not renderHud.nitroUsing) and not renderHud.nitroGateOpen
				if isGatedClosed then
					energyFill.image.Image = GAUGE_FULL_ASSET
					energyFill.image.ImageTransparency = 0.55
					energyFill.image.ImageColor3 = Color3.fromRGB(145, 160, 180)
				else
					energyFill.image.Image = if renderHud.nitroUsing then GAUGE_FULL_BRIGHT_ASSET else GAUGE_FULL_ASSET
					energyFill.image.ImageTransparency = 0
					energyFill.image.ImageColor3 = Color3.fromRGB(255, 255, 255)
				end
				local currDeg = RaceHudMath.computeNitroSweepAngleDeg(nitroRatio)
				energyFill.gradStart.Rotation = currDeg - 90.0
				energyFill.gradEnd.Rotation = RaceHudMath.NITRO_START_DEG + 90.0
			end
		end
	end

	-- 4) Gauge-center rank digit + STK shrink/expand animation (updated only on change)
	if showRank then
		if rankAnimState == "NONE" then
			if lastRank ~= rank then
				rankAnimDuration = 0.0
				rankAnimState = "SMALLER"
			else
				shownRank = rank
			end
		else
			rankAnimDuration += dt
		end

		local scale = 1.0
		if rankAnimState == "SMALLER" then
			scale = 1.0 - rankAnimDuration / RANK_ANIM_DURATION_SEC
			shownRank = lastRank
			if scale < RANK_MIN_SHRINK then
				rankAnimState = "BIGGER"
				rankAnimDuration = 0.0
				lastRank = rank
				shownRank = rank
				scale = RANK_MIN_SHRINK
			end
		elseif rankAnimState == "BIGGER" then
			scale = rankAnimDuration / RANK_ANIM_DURATION_SEC + RANK_MIN_SHRINK
			shownRank = lastRank
			if scale > 1.0 then
				rankAnimState = "NONE"
				scale = 1.0
			end
		end

		local sizePx = math.max(10, math.floor(cachedRankAnchor.fontSize * scale))
		local rankText = tostring(shownRank)
		if sizePx ~= lastRankSizePx or rankText ~= lastRankText then
			lastRankSizePx = sizePx
			lastRankText = rankText
			rankLabel.Position = UDim2.fromOffset(cachedRankAnchor.x, cachedRankAnchor.y)
			rankLabel.Size = UDim2.fromOffset(sizePx * 2, sizePx)
			rankLabel.TextSize = sizePx
			rankLabel.Text = rankText
		end
	end

	-- 5) Minimap interpolated kart dots (local + RemoteInterp remote karts)
	local isTeamMode = arenaSnap ~= nil and TeamColorState.isTeamMode(arenaSnap.kind)
	if not showResults and vis.showMiniMap then
		mmKartIcon.Image = SkinIconResolver.getKartIcon(renderHud.localKartSpecId, activeSkin)
		mmKartStroke.Color = if isCartoonSkin then Color3.fromRGB(20, 20, 24) else Color3.fromRGB(255, 255, 255)
		mmKartStroke.Thickness = if isCartoonSkin then 2.5 else 1.5
		local localTeam = if isTeamMode
			then TeamColorState.resolve("RACING", arenaSnap, tostring(localPlayer.UserId))
			else nil
		if localTeam ~= nil then
			local ring = TeamColorState.getPalette(localTeam).minimapRing
			mmKartMarker.BackgroundColor3 = Color3.fromRGB(ring[1], ring[2], ring[3])
		else
			mmKartMarker.BackgroundColor3 = if isCartoonSkin
				then Color3.fromRGB(255, 195, 45)
				else Color3.fromRGB(255, 65, 65)
		end
		local kx, ky = RaceHudMath.projectToMinimap(
			renderHud.pos.x,
			renderHud.pos.z,
			arenaBounds,
			cachedMinimapLayout.width,
			cachedMinimapLayout.height,
			false
		)
		if math.abs(kx - lastMmX) >= 0.25 or math.abs(ky - lastMmY) >= 0.25 then
			lastMmX = kx
			lastMmY = ky
			mmKartMarker.Position = UDim2.fromOffset(kx, ky)
		end

		local seenRemoteMm: { [string]: boolean } = {}
		if renderHud.remotePoses ~= nil then
			for _, rp in renderHud.remotePoses do
				seenRemoteMm[rp.id] = true
				local marker = getOrCreateRemoteMinimapMarker(rp.id)
				marker.Visible = true
				-- FTL leader: larger gold-backed marker (follow_the_leader.cpp:L64 "Leader")
				local isLeaderMarker = modeFtl
					and modeSnap ~= nil
					and modeSnap.ftl ~= nil
					and modeSnap.ftl.leaderId == rp.id
				local markerSize = if isLeaderMarker
					then cachedMinimapLayout.aiIconSize * 1.5
					else cachedMinimapLayout.aiIconSize
				marker.Size = UDim2.fromOffset(markerSize, markerSize)
				local rTeam = if isTeamMode then TeamColorState.resolve("RACING", arenaSnap, rp.id) else nil
				if rTeam ~= nil then
					local ring = TeamColorState.getPalette(rTeam).minimapRing
					marker.BackgroundColor3 = Color3.fromRGB(ring[1], ring[2], ring[3])
				else
					marker.BackgroundColor3 = if isLeaderMarker
						then Color3.fromRGB(255, 205, 40)
						else Color3.fromRGB(115, 195, 255)
				end
				marker.BackgroundTransparency = 0.0
				local rIcon = marker:FindFirstChild("KartIcon")
				if rIcon and rIcon:IsA("ImageLabel") then
					rIcon.Image = SkinIconResolver.getKartIcon(rp.kartId, activeSkin)
					rIcon.ImageTransparency = 0.0
				end
				local rx, ry = RaceHudMath.projectToMinimap(
					rp.x,
					rp.z,
					arenaBounds,
					cachedMinimapLayout.width,
					cachedMinimapLayout.height,
					false
				)
				marker.Position = UDim2.fromOffset(rx, ry)
			end
		end
		if renderHud.ghostPoses ~= nil then
			for _, gp in renderHud.ghostPoses do
				seenRemoteMm[gp.id] = true
				local marker = getOrCreateRemoteMinimapMarker(gp.id)
				marker.Visible = true
				local gSize = cachedMinimapLayout.aiIconSize
				marker.Size = UDim2.fromOffset(gSize, gSize)
				marker.BackgroundColor3 = if gp.isPb then Color3.fromRGB(95, 225, 255) else Color3.fromRGB(255, 200, 75)
				marker.BackgroundTransparency = 0.35
				local gIcon = marker:FindFirstChild("KartIcon")
				if gIcon and gIcon:IsA("ImageLabel") then
					gIcon.Image = SkinIconResolver.getKartIcon(gp.kartId, activeSkin)
					gIcon.ImageTransparency = 0.25
				end
				local gx, gy = RaceHudMath.projectToMinimap(
					gp.x,
					gp.z,
					arenaBounds,
					cachedMinimapLayout.width,
					cachedMinimapLayout.height,
					false
				)
				marker.Position = UDim2.fromOffset(gx, gy)
			end
		end
		for rid, marker in remoteMinimapMarkers do
			if not seenRemoteMm[rid] then
				marker.Visible = false
			end
		end

		-- Soccer ball / puck: the interpolated LocalArena part (ArenaPresenter; world = sim x, y, -z), drawn at the
		-- player icon size (race_gui.cpp:L770-L781).
		local ballPart = soccerBallPart
		if ballPart ~= nil and ballPart.Parent == nil then
			ballPart = nil
			soccerBallPart = nil
		end
		if ballPart == nil and activeArenaMinimap ~= nil then
			local arenaFolder = Workspace:FindFirstChild("LocalArena")
			local found = if arenaFolder ~= nil then arenaFolder:FindFirstChild("SoccerBall") else nil
			if found ~= nil and found:IsA("BasePart") then
				ballPart = found
				soccerBallPart = found
			end
		end
		if ballPart ~= nil and activeArenaMinimap ~= nil then
			local bx, by = RaceHudMath.projectToMinimap(
				ballPart.Position.X,
				-ballPart.Position.Z,
				arenaBounds,
				cachedMinimapLayout.width,
				cachedMinimapLayout.height,
				false
			)
			soccerBallMarker.Size =
				UDim2.fromOffset(cachedMinimapLayout.playerIconSize, cachedMinimapLayout.playerIconSize)
			soccerBallMarker.Position = UDim2.fromOffset(bx, by)
			soccerBallMarker.Visible = true
		else
			soccerBallMarker.Visible = false
		end

		syncBasketballMarkers(
			RaceHudMath.computeBasketballMarkers(
				renderHud.basketballs,
				arenaBounds,
				cachedMinimapLayout.width,
				cachedMinimapLayout.height,
				false,
				cachedMinimapLayout.playerIconSize
			),
			SkinIconResolver.getPowerupIcon(ItemTuning.POWERUP_RUBBERBALL, activeSkin)
		)

		local ctfFlags = ArenaMinimap.computeCtfFlags(
			arenaSnap,
			tostring(localPlayer.UserId),
			renderHud.pos,
			renderHud.remotePoses,
			arenaBounds,
			cachedMinimapLayout.width,
			cachedMinimapLayout.height,
			os.clock()
		)
		local function syncFlagPair(
			data: ArenaMinimap.CtfFlagMarker?,
			marker: Frame,
			pole: Frame,
			cloth: Frame,
			ghost: Frame,
			gPole: Frame,
			gCloth: Frame
		)
			if data == nil then
				marker.Visible = false
				ghost.Visible = false
				return
			end
			if data.showBaseGhost then
				ghost.Position = UDim2.fromOffset(data.baseMapX, data.baseMapY)
				gPole.BackgroundTransparency = 0.55
				gCloth.BackgroundTransparency = 0.55
				ghost.Visible = true
			else
				ghost.Visible = false
			end
			local offX = if data.carried then -4 else 0
			local offY = if data.carried then -5 else 0
			local zBase = if data.carried then 7 else 6
			marker.ZIndex = zBase
			pole.ZIndex = zBase
			cloth.ZIndex = zBase + 1
			marker.Position = UDim2.fromOffset(data.mapX + offX, data.mapY + offY)
			local t = 1.0 - data.alpha
			pole.BackgroundTransparency = t
			cloth.BackgroundTransparency = t
			marker.Visible = true
		end
		syncFlagPair(
			if ctfFlags ~= nil then ctfFlags.red else nil,
			redFlagMarker,
			redFlagPole,
			redFlagCloth,
			redFlagBaseGhost,
			redBasePole,
			redBaseCloth
		)
		syncFlagPair(
			if ctfFlags ~= nil then ctfFlags.blue else nil,
			blueFlagMarker,
			blueFlagPole,
			blueFlagCloth,
			blueFlagBaseGhost,
			blueBasePole,
			blueBaseCloth
		)
	else
		soccerBallMarker.Visible = false
		redFlagBaseGhost.Visible = false
		blueFlagBaseGhost.Visible = false
		redFlagMarker.Visible = false
		blueFlagMarker.Visible = false
		syncBasketballMarkers({}, "")
	end

	-- 5b) PlayerIconsList ordered by Standings.compute rank (1st at top) with local-player highlight
	if not showResults and vis.showPlayerIcons and lastViewportW > 0 and lastViewportH > 0 then
		local sortedEntries = if renderHud.standingsEntries then Standings.compute(renderHud.standingsEntries) else nil
		local count = if sortedEntries then #sortedEntries else 1
		local isTouchMode = getIsTouchLayout()
		if lastTouchLayout ~= isTouchMode then
			layoutStaticElements(lastViewportW, lastViewportH, vis.showMiniMap, count, shownRank)
		end
		local bottomMargin = cachedPlayerListMargin
		local playerW =
			RaceHudMath.computePlayerIconRect(lastViewportW, lastViewportH, count, bottomMargin, 1, true).width
		local shownCount = if isTouchMode
			then RaceHudMath.computePlayerListCount(lastViewportH, bottomMargin, playerW, count)
			else count
		playerListTopLabel.Visible = shownCount < count
		playerListTopLabel.Text = "Top " .. shownCount
		local aiW = math.floor(playerW * 5 / 6)
		local yOff = 0
		local showOthersPowerup = userSettings.ui.showOtherPowerups
		local gapsById = if sortedEntries ~= nil
			then TimeGapMath.computeGaps(sortedEntries, renderHud.raceTick, renderHud.totalLaps, timeGapCache)
			else {}
		for idx = 1, shownCount do
			local entry = if sortedEntries then sortedEntries[idx] else nil
			local isLocal = if entry then (entry.id == "local" or entry.id == tostring(renderHud.localKartId)) else true
			local w = if isLocal then playerW else aiW
			local row = getOrCreatePlayerIconRow(idx)
			row.rowFrame.Visible = true
			row.rowFrame.Position = UDim2.fromOffset(0, yOff)
			row.rowFrame.Size = UDim2.fromOffset(w, w)
			local iconAsset = SkinIconResolver.getKartIcon(
				if entry then entry.entry.kartId else renderHud.localKartSpecId,
				activeSkin
			)
			local rescueTicks = if entry ~= nil then (entry.entry.rescueTicks or 0) else (renderHud.rescueTicks or 0)
			-- race_gui_base.cpp:L1126-L1136: the portrait slides left while the kart is being rescued
			local rescueRemainingSec = if rescueTicks > 0 then rescueTicks * FixedStep.FIXED_DT else nil
			local explosionTicks = if entry ~= nil
				then (entry.entry.explosionTicks or 0)
				else (renderHud.explosionTicks or 0)
			-- race_gui_base.cpp:L1153-L1187: explosion splits portrait into 4 corner quadrants; mutually exclusive with rescue slide
			local explosionRemainingSec = if rescueRemainingSec == nil and explosionTicks > 0
				then explosionTicks * FixedStep.FIXED_DT
				else nil
			local isRowSquashed = entry ~= nil
				and entry.entry.isSquashed == true
				and rescueRemainingSec == nil
				and explosionRemainingSec == nil
			row.squashScale = RaceHudMath.stepIconSquashScale(row.squashScale, isRowSquashed, dt)
			local quads = RaceHudMath.computeExplosionQuadrants(w, explosionRemainingSec)
			if quads ~= nil then
				row.icon.Visible = false
				for qIdx = 1, 4 do
					local q = quads[qIdx]
					local slot = row.explosionQuads[qIdx]
					slot.clip.Position = UDim2.fromOffset(q.x, q.y)
					slot.clip.Size = UDim2.fromOffset(q.width, q.height)
					slot.clip.Visible = true
					slot.img.Image = iconAsset
					slot.img.Position = UDim2.fromOffset(q.imageOffsetX, q.imageOffsetY)
					slot.img.Size = UDim2.fromOffset(w, w)
				end
			else
				for qIdx = 1, 4 do
					row.explosionQuads[qIdx].clip.Visible = false
				end
				row.icon.Visible = true
				row.icon.Image = iconAsset
				row.icon.ScaleType = if row.squashScale < 0.999 then Enum.ScaleType.Stretch else Enum.ScaleType.Fit
				local portrait = RaceHudMath.computePlayerPortraitRect(w, row.squashScale, rescueRemainingSec)
				row.icon.Position = UDim2.fromOffset(portrait.x, portrait.y)
				row.icon.Size = UDim2.fromOffset(portrait.width, portrait.height)
				local cb = row.icon:FindFirstChild("CartoonBorder")
				if cb and cb:IsA("UIStroke") then
					cb.Enabled = isCartoonSkin
				end
			end
			row.highlightFrame.Image = SkinIconResolver.getHudHighlightAsset(activeSkin)
			row.highlightFrame.Visible = isLocal
			if isLocal then
				local pulse = 0.5 + 0.5 * math.cos(os.clock() * 2.0)
				row.highlightFrame.ImageTransparency = 0.05 + 0.30 * (1.0 - pulse)
			end
			local heldType = if entry then (entry.entry.heldPowerup or 0) else renderHud.heldPowerup
			local heldCount = if entry then (entry.entry.heldPowerupCount or 0) else renderHud.heldPowerupCount
			local rowKartSid = if isLocal then tostring(localPlayer.UserId) elseif entry ~= nil then entry.id else ""
			local ctfRedHolder = if arenaSnap ~= nil
					and arenaSnap.kind == "CAPTURE_THE_FLAG"
					and type(arenaSnap.red) == "table"
				then arenaSnap.red.holder
				else nil
			local ctfBlueHolder = if arenaSnap ~= nil
					and arenaSnap.kind == "CAPTURE_THE_FLAG"
					and type(arenaSnap.blue) == "table"
				then arenaSnap.blue.holder
				else nil
			if rowKartSid ~= "" and (rowKartSid == ctfRedHolder or rowKartSid == ctfBlueHolder) then
				local cloth = row.flagBadge:FindFirstChild("Cloth")
				if cloth and cloth:IsA("Frame") then
					cloth.BackgroundColor3 = if rowKartSid == ctfRedHolder then CTF_RED_COLOR else CTF_BLUE_COLOR
				end
				row.flagBadge.Visible = true
			else
				row.flagBadge.Visible = false
			end
			local isFin = if entry then (entry.entry.finished == true) else renderHud.raceFinished
			local pAsset = SkinIconResolver.getPowerupIcon(heldType, activeSkin)
			local badgeVisible = showOthersPowerup and heldType > 0 and heldCount > 0 and not isFin and pAsset ~= ""
			if badgeVisible then
				local pSize = math.max(12, math.floor(w * 0.75))
				row.powerupIcon.Position = UDim2.fromOffset(math.floor(w * 0.5), math.floor(w * 0.5))
				row.powerupIcon.Size = UDim2.fromOffset(pSize, pSize)
				row.powerupIcon.Image = pAsset
				row.powerupIcon.Visible = true
				if heldCount > 1 then
					row.powerupCount.Position = UDim2.fromOffset(w, math.floor(w * 0.25))
					row.powerupCount.Size = UDim2.fromOffset(math.max(12, math.floor(w * 0.75)), pSize)
					row.powerupCount.Text = tostring(heldCount)
					row.powerupCount.Visible = true
				else
					row.powerupCount.Visible = false
				end
			else
				row.powerupIcon.Visible = false
				row.powerupCount.Visible = false
			end
			applyPlayerStatusBadges(
				row,
				RaceHudMath.computePlayerStatusBadges(
					w,
					if entry then entry.entry.attachmentType else nil,
					if entry then entry.entry.plungerTicks else nil,
					isFin
				),
				activeSkin
			)
			local gapId = if entry then entry.id else "local"
			local gap = gapsById[gapId]
			if gap ~= nil and gap.visible and #gap.text > 0 then
				local gapX = if badgeVisible then (w + math.floor(w * 0.45) + 8) else (w + 8)
				row.timeGapLabel.Position = UDim2.fromOffset(gapX, 2)
				row.timeGapLabel.Size = UDim2.fromOffset(140, math.max(20, w - 4))
				row.timeGapLabel.TextSize = math.max(13, math.floor(playerW * 0.44))
				row.timeGapLabel.TextColor3 = Color3.fromRGB(gap.r, gap.g, gap.b)
				row.timeGapLabel.Text = gap.text
				row.timeGapLabel.Visible = true
			else
				row.timeGapLabel.Visible = false
			end
			yOff += playerW + 2
		end
		for idx = shownCount + 1, #playerIconRows do
			local hiddenRow = playerIconRows[idx]
			hiddenRow.rowFrame.Visible = false
			for qIdx = 1, 4 do
				hiddenRow.explosionQuads[qIdx].clip.Visible = false
			end
		end
	end

	-- 6) Held Powerup Icons & Count (updated only when item/count/viewport/skin changes)
	local showHeldPowerups = not showResults
		and vis.showPowerups
		and renderHud.heldPowerup > 0
		and renderHud.heldPowerupCount > 0
	if lastVisPowerups ~= showHeldPowerups then
		lastVisPowerups = showHeldPowerups
		powerupRoot.Visible = showHeldPowerups
	end
	if
		showHeldPowerups
		and lastViewportW > 0
		and lastViewportH > 0
		and (
			renderHud.heldPowerup ~= lastPowerupId
			or renderHud.heldPowerupCount ~= lastPowerupCount
			or lastViewportW ~= lastPowerupW
			or lastViewportH ~= lastPowerupH
			or activeSkin ~= lastPowerupSkin
		)
	then
		lastPowerupId = renderHud.heldPowerup
		lastPowerupCount = renderHud.heldPowerupCount
		lastPowerupW = lastViewportW
		lastPowerupH = lastViewportH
		lastPowerupSkin = activeSkin
		local layout = RaceHudMath.computePowerupLayout(lastViewportW, lastViewportH, renderHud.heldPowerupCount, 0)
		local iconAsset = SkinIconResolver.getPowerupIcon(renderHud.heldPowerup, activeSkin)
		local powerupName = ItemTuning.POWERUP_NAMES[renderHud.heldPowerup] or "ITEM"
		for i = 1, RaceHudMath.POWERUP_MAX_STACK do
			local slot = powerupSlots[i]
			local r = layout.rects[i]
			slot.frameBg.Image = SkinIconResolver.getHudHighlightAsset(activeSkin)
			if r ~= nil then
				slot.frame.Visible = true
				slot.frame.Position = UDim2.fromOffset(r.x, r.y)
				slot.frame.Size = UDim2.fromOffset(r.width, r.height)
				if iconAsset ~= "" then
					slot.image.Image = iconAsset
					slot.image.Visible = true
					slot.fallbackLabel.Visible = false
					slot.frame.BackgroundTransparency = 1.0
				else
					slot.image.Visible = false
					slot.fallbackLabel.Text = powerupName
					slot.fallbackLabel.Visible = true
					slot.frame.BackgroundTransparency = 0.25
				end
			else
				slot.frame.Visible = false
			end
		end
		if layout.manyText ~= nil and layout.manyRect ~= nil then
			local mr = layout.manyRect
			powerupCountLabel.Visible = true
			powerupCountLabel.Position = UDim2.fromOffset(mr.x, mr.y)
			powerupCountLabel.Size = UDim2.fromOffset(mr.width, mr.height)
			powerupCountLabel.Text = layout.manyText
		else
			powerupCountLabel.Visible = false
		end
	end

	-- 7) Plunger-in-face screen obstruction (RaceGUIBase::drawPlungerInFace, race_gui_base.cpp:L1263-L1335)
	local plungerTicks = renderHud.plungerFaceTicks
	if plungerTicks > 0 then
		plungerFaceOverlay.Visible = true
		local remSec = plungerTicks / 120.0
		local yOff = if remSec < 0.5 then -(1.0 - remSec * 2.0) * 0.65 else math.sin(remSec * 7.0) * 0.02
		local xOff = math.cos(remSec * 5.0) * 0.02
		plungerFaceOverlay.Position = UDim2.fromScale(0.5 + xOff, 0.5 + yOff)
	else
		plungerFaceOverlay.Visible = false
	end

	-- Skid / nitro / zipper bars (Options > Interface; BoostBars.lua). Hidden on the VR dash and when the headset
	-- hides the flat HUD, like the speedometer.
	require("./BoostBarsPanel").render(hudSafeRoot, {
		visible = userSettings.ui.showBoostStats
			and showEnergy
			and not showResults
			and VRHudBridge.mode() ~= "dash"
			and VRHudBridge.mode() ~= "off",
		viewportW = lastViewportW,
		viewportH = lastViewportH,
		isTouch = currentTouchLayout,
		fontScale = SettingsSchema.getFontSizeScale(userSettings.ui.fontSize),
	}, renderHud.boostBars)

	-- VR Dash mode: the instruments are on the dashboard, so only centre messages, pause and results stay here.
	if VRHudBridge.mode() == "dash" then
		for _, item in
			{ speedRoot, energyRoot, rankLabel, timerLabel, lapLabel, localRankPill, playerIconRoot, powerupRoot } :: { GuiObject }
		do
			item.Visible = false
		end
		raceMenuBtn.Visible = false
		footer.Visible = false
		minimapRoot.Visible = vis.showMiniMap and not showResults
		-- The same values the HUD shows, for the dashboard's gauges.
		VRHudBridge.setReadout({
			rank = if vis.showSpeedAndEnergy and vis.showRankDigit then rank else nil,
			lapText = if vis.showLaps and not renderHud.raceFinished then lapLabel.Text else nil,
			timeText = if vis.showTimer then timerLabel.Text else nil,
			nitro = if renderHud.nitroMaxEnergy > 0 then renderHud.nitroEnergy / renderHud.nitroMaxEnergy else 0,
			item = renderHud.heldPowerup,
			itemCount = renderHud.heldPowerupCount,
			speedMps = renderHud.speedMps,
			finished = renderHud.raceFinished,
			skin = activeSkin,
		})
	elseif VRHudBridge.mode() == "off" and not showResults then
		for _, item in
			{
				speedRoot,
				energyRoot,
				rankLabel,
				timerLabel,
				lapLabel,
				localRankPill,
				playerIconRoot,
				powerupRoot,
				minimapRoot,
				raceMenuBtn,
			} :: { GuiObject }
		do
			item.Visible = false
		end
		footer.Visible = false
	elseif VRHudBridge.mode() ~= "flat" then
		footer.Visible = false
	else
		footer.Visible = true
	end
	rearFireLabel.Visible = VRHudBridge.rearFire() and not showResults
	debug.profileend()
end)
