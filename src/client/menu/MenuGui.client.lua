--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported 1:1 from data/gui/screens/{main_menu,race_setup,tracks_and_gp,karts,track_info}.stkgui (STK 1.5).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AboutPanel = require("./AboutPanel")
local AddonClient = require("../AddonClient")
local AddonsPanel = require("./AddonsPanel")
local AddonRegistry = require(Shared.addons.AddonRegistry)
local CatalogData = require(Shared.menu.CatalogData)
local ClassicSkin = require("./ClassicSkin")
local ClientRankingState = require("../ClientRankingState")
local ClientSessionState = require("../ClientSessionState")
local ClientSettingsState = require("../ClientSettingsState")
local KartSelectMath = require(Shared.menu.KartSelectMath)
local KartTuning = require(Shared.KartTuning)
local OnlineFlow = require("./online/OnlineFlow")
local MenuBackdrop = require("./MenuBackdrop")
local GrandPrixData = require(Shared.race.modes.GrandPrixData)
local GhostPickerPanel = require("./GhostPickerPanel")
local MenuFlow = require(Shared.menu.MenuFlow)
local AchievementViewModel = require(Shared.achievements.AchievementViewModel)
local MenuIcons = require(Shared.menu.MenuIcons)
local HelpContent = require(Shared.menu.HelpContent)
local OptionsPanel = require("./OptionsPanel")
local RankingEngine = require(Shared.ranking.RankingEngine)
local AchievementsPanel = require("./AchievementsPanel")
local ClientAchievementState = require("../ClientAchievementState")
local RankingsPanel = require("./RankingsPanel")
local HighscoresPanel = require("./HighscoresPanel")
local HelpPanel = require("./HelpPanel")
local ResponsiveMath = require(Shared.ui.ResponsiveMath)
local ResponsiveUI = require("../ui/ResponsiveUI")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinWidgets = require("./SkinWidgets")
local VRKeyboard = require("../vr/VRKeyboard")

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui") :: PlayerGui

-- Two layers: full-bleed art (ScreenInsets=None) below, interactive content (CoreUISafeInsets) above.
local backdropGui = ResponsiveUI.createBackdropGui("OpenKartMenuBackdropGui", 19)
backdropGui.Parent = playerGui
local gui = ResponsiveUI.createContentGui("OpenKartMenuGui", 20)
gui.Parent = playerGui

local connections: { RBXScriptConnection } = {}
local function trackConn(conn: RBXScriptConnection)
	table.insert(connections, conn)
	gui:SetAttribute("ListenerCount", #connections)
end

local menuState = MenuFlow.create()
local backdrop = MenuBackdrop.create(backdropGui)

-- Container for all interactive menu widgets. The engine applies the device/top-bar insets to
-- `gui`; bindScaledRoot adds a clamped UIScale and tracks rotation/resize live.
local menuSafeRoot = Instance.new("Frame")
menuSafeRoot.Name = "MenuSafeRoot"
menuSafeRoot.BackgroundTransparency = 1
menuSafeRoot.BorderSizePixel = 0
menuSafeRoot.ZIndex = 5
menuSafeRoot.Parent = gui

-- Touch targets are 44 *screen* px minimum; UIScale shrinks them on phones, so the constraint is
-- expressed in unscaled units (44 / scale) and refreshed whenever the scale changes.
local minTargetConstraints: { UISizeConstraint } = {}
local function minTargetUnits(scale: number): Vector2
	local px = ResponsiveMath.MIN_TOUCH_TARGET / scale
	return Vector2.new(px, px)
end
local rankingsPanelApplyLayout: (() -> ())? = nil
local achievementsPanelApplyLayout: (() -> ())? = nil
local addonsPanelApplyLayout: (() -> ())? = nil
local responsive = ResponsiveUI.bindScaledRoot(menuSafeRoot, gui, function(info)
	for _, constraint in minTargetConstraints do
		constraint.MinSize = minTargetUnits(info.scale)
	end
	if achievementsPanelApplyLayout ~= nil then
		achievementsPanelApplyLayout()
	end
	if rankingsPanelApplyLayout ~= nil then
		rankingsPanelApplyLayout()
	end
	if addonsPanelApplyLayout ~= nil then
		addonsPanelApplyLayout()
	end
end)
local function enforceMinTarget(btn: GuiObject)
	local constraint = Instance.new("UISizeConstraint")
	constraint.MinSize = minTargetUnits(responsive.info().scale)
	constraint.Parent = btn
	table.insert(minTargetConstraints, constraint)
end

-- The screen's main-menu icon beside its centred title (main_menu.stkgui:L56-L63).
local function addHeaderIcon(title: TextLabel, iconKey: string)
	local icon = Instance.new("ImageLabel")
	icon.Name = "HeaderIcon"
	icon.BackgroundTransparency = 1
	icon.AnchorPoint = Vector2.new(1, 0)
	icon.Size = UDim2.fromScale(0.08, 0.08)
	icon.SizeConstraint = Enum.SizeConstraint.RelativeYY
	icon.ScaleType = Enum.ScaleType.Fit
	icon.ZIndex = 12
	ClassicSkin.setMenuIcon(icon, iconKey)
	icon.Parent = title.Parent
	local function place()
		local width = title.AbsoluteSize.X
		if width > 0 then
			local half = title.Size.X.Scale * (title.TextBounds.X / width) / 2
			icon.Position = UDim2.new(0.5 - half, -10, title.Position.Y.Scale, 0)
		end
	end
	trackConn(title:GetPropertyChangedSignal("TextBounds"):Connect(place))
	trackConn(title:GetPropertyChangedSignal("AbsoluteSize"):Connect(place))
	place()
end

local function makeHeader(parent: Instance, titleText: string): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.Name = "Header"
	lbl.BackgroundTransparency = 1
	-- 15 % side margins: the back button sits in the left one, the FPS pill in the right one
	lbl.Position = UDim2.fromScale(0.15, 0.01)
	lbl.Size = UDim2.fromScale(0.70, 0.08)
	lbl.TextScaled = true
	lbl.TextXAlignment = Enum.TextXAlignment.Center
	lbl.Text = titleText
	lbl.ZIndex = 12
	ClassicSkin.applyHeaderGradient(lbl)
	lbl.Parent = parent
	return lbl
end

local function makeScreenFrame(name: string): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.Size = UDim2.fromScale(1, 1)
	f.BackgroundTransparency = 1
	f.Visible = false
	f.ZIndex = 6
	f.Parent = menuSafeRoot
	return f
end

local function makeBackButton(parent: Instance, onBack: () -> ()): ImageButton
	-- .stkgui: <icon-button id="back" x="1%" y="0" height="9%" icon="gui/icons/back.png"/>
	local btn = Instance.new("ImageButton")
	btn.Name = "BackButton"
	btn.Position = UDim2.fromScale(0.01, 0.01)
	btn.Size = UDim2.fromScale(0.09, 0.09)
	btn.SizeConstraint = Enum.SizeConstraint.RelativeYY
	btn.BackgroundTransparency = 1
	btn.BorderSizePixel = 0
	ClassicSkin.setMenuIcon(btn, "Back")
	btn.ScaleType = Enum.ScaleType.Fit
	btn.ZIndex = 16
	btn.Parent = parent
	enforceMinTarget(btn)
	trackConn(btn.Activated:Connect(onBack))
	return btn
end

-- Screen 1: MAIN MENU (main_menu.stkgui)
local menuScreen = makeScreenFrame("Screen_MENU")
local logoTitle = Instance.new("TextLabel")
logoTitle.Name = "LogoHeader"
logoTitle.BackgroundTransparency = 1
logoTitle.AnchorPoint = Vector2.new(0.5, 0)
-- main_menu.stkgui:L4-L30 -> logo (proportion 5), icon row (proportion 3), spacer, bottom bar
logoTitle.Position = UDim2.fromScale(0.50, 0.10)
logoTitle.Size = UDim2.fromScale(0.50, 0.28)
logoTitle.TextScaled = true
logoTitle.TextXAlignment = Enum.TextXAlignment.Center
logoTitle.Text = "OpenKart"
logoTitle.ZIndex = 12
ClassicSkin.applyHeaderGradient(logoTitle)
logoTitle.Parent = menuScreen
local logoLimit = Instance.new("UITextSizeConstraint")
logoLimit.MaxTextSize = 100
logoLimit.Parent = logoTitle

-- main_menu.stkgui:L77 -> the player name sits in a skinned box at the top right
local playerNameBar =
	ClassicSkin.makeGlassBox(menuScreen, "PlayerNameBar", UDim2.new(1, -12, 0, 6), UDim2.fromOffset(230, 34), 14)
playerNameBar.AnchorPoint = Vector2.new(1, 0)

local playerNameLbl = Instance.new("TextLabel")
playerNameLbl.Name = "PlayerUsername"
playerNameLbl.BackgroundTransparency = 1
playerNameLbl.Size = UDim2.fromScale(1, 1)
playerNameLbl.Font = ClassicSkin.FONT_BODY
playerNameLbl.TextSize = 15
playerNameLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
playerNameLbl.TextXAlignment = Enum.TextXAlignment.Center
playerNameLbl.TextTruncate = Enum.TextTruncate.AtEnd
playerNameLbl.Text = localPlayer.Name
playerNameLbl.ZIndex = 15
playerNameLbl:SetAttribute("OpenKartSkinRole", "BodyText")
playerNameLbl:SetAttribute("OpenKartBaseTextSize", 15)
playerNameLbl.Parent = playerNameBar

local topRow = Instance.new("Frame")
topRow.Name = "TopRow"
topRow.AnchorPoint = Vector2.new(0.5, 0.5)
topRow.Position = UDim2.fromScale(0.50, 0.63)
topRow.Size = UDim2.fromScale(0.90, 0.29)
topRow.BackgroundTransparency = 1
topRow.ZIndex = 10
topRow.Parent = menuScreen
local topRowLayout = Instance.new("UIListLayout")
topRowLayout.FillDirection = Enum.FillDirection.Horizontal
topRowLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
topRowLayout.VerticalAlignment = Enum.VerticalAlignment.Center
topRowLayout.SortOrder = Enum.SortOrder.LayoutOrder
topRowLayout.Padding = UDim.new(0.03, 0)
topRowLayout.Parent = topRow

-- 128 px icon buttons with separate focus art (main_menu.stkgui:L6-L21)
local function makeMainTopCard(name: string, label: string, iconKey: string, idx: number, onClick: () -> ())
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.LayoutOrder = idx
	btn.Size = UDim2.fromScale(0.96, 1)
	btn.SizeConstraint = Enum.SizeConstraint.RelativeYY
	btn.BackgroundTransparency = 1
	btn.BorderSizePixel = 0
	btn.Text = ""
	btn.ZIndex = 10
	btn.Parent = topRow
	local limit = Instance.new("UISizeConstraint")
	limit.MaxSize = Vector2.new(160, 168)
	limit.Parent = btn

	local halo = Instance.new("ImageLabel")
	halo.BackgroundTransparency = 1
	halo.AnchorPoint = Vector2.new(0.5, 0.5)
	halo.Position = UDim2.fromScale(0.5, 0.40)
	halo.Size = UDim2.fromScale(1.08, 1.04)
	halo.Image = MenuIcons.SkinGlassIconFocusHalo
	halo.ScaleType = Enum.ScaleType.Fit
	halo.Visible = false
	halo.ZIndex = 9
	halo.Parent = btn

	local img = Instance.new("ImageLabel")
	img.BackgroundTransparency = 1
	img.AnchorPoint = Vector2.new(0.5, 0)
	img.Position = UDim2.fromScale(0.5, 0)
	img.Size = UDim2.fromScale(0.82, 0.80)
	ClassicSkin.setMenuIcon(img, iconKey)
	img.ScaleType = Enum.ScaleType.Fit
	img.ZIndex = 11
	img.Parent = btn

	local txt = Instance.new("TextLabel")
	txt.BackgroundTransparency = 1
	txt.Position = UDim2.fromScale(0, 0.81)
	txt.Size = UDim2.fromScale(1, 0.19)
	txt.Font = ClassicSkin.FONT_BODY
	txt.TextScaled = true
	txt.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	txt.TextStrokeTransparency = 0.2
	txt.Text = label
	txt.ZIndex = 12
	txt:SetAttribute("OpenKartSkinRole", "FocusedText")
	txt.Parent = btn
	local textLimit = Instance.new("UITextSizeConstraint")
	textLimit.MaxTextSize = 18
	textLimit.Parent = txt

	local function setFocus(focused: boolean)
		ClassicSkin.setMenuIcon(img, if focused then iconKey .. "Focus" else iconKey)
		halo.Visible = focused
	end
	trackConn(btn.MouseEnter:Connect(function()
		setFocus(true)
	end))
	trackConn(btn.MouseLeave:Connect(function()
		setFocus(false)
	end))
	trackConn(btn.Activated:Connect(onClick))
end

local bottomBar = Instance.new("ImageLabel")
bottomBar.Name = "BottomBar"
bottomBar.Position = UDim2.fromScale(0, 0.81)
bottomBar.Size = UDim2.fromScale(1, 0.19)
bottomBar.BackgroundTransparency = 1
bottomBar.Image = MenuIcons.SkinBottomBar
bottomBar.ScaleType = Enum.ScaleType.Stretch
bottomBar.ZIndex = 8
bottomBar:SetAttribute("OpenKartSkinRole", "BottomBar")
bottomBar.Parent = menuScreen

local subtitle = Instance.new("TextLabel")
subtitle.Name = "Attribution"
subtitle.BackgroundTransparency = 1
subtitle.Position = UDim2.fromScale(0.03, 0.22)
subtitle.Size = UDim2.fromScale(0.45, 0.62)
subtitle.Font = ClassicSkin.FONT_BODY
subtitle.TextSize = 15
subtitle.TextWrapped = true
subtitle.TextXAlignment = Enum.TextXAlignment.Left
subtitle.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
subtitle.Text = "Unofficial SuperTuxKart 1.5 Port (GPLv3-or-later)"
subtitle.ZIndex = 10
subtitle:SetAttribute("OpenKartSkinRole", "BodyText")
subtitle:SetAttribute("OpenKartBaseTextSize", 15)
subtitle.Parent = bottomBar

-- main_menu.stkgui:L41-L69 -> 42 % wide icon bar, 64 px icons, label on hover
local bottomRow = Instance.new("Frame")
bottomRow.Name = "BottomRow"
bottomRow.Position = UDim2.fromScale(0.49, 0.06)
bottomRow.Size = UDim2.fromScale(0.49, 0.90)
bottomRow.BackgroundTransparency = 1
bottomRow.ZIndex = 10
bottomRow.Parent = bottomBar
local bottomRowLayout = Instance.new("UIListLayout")
bottomRowLayout.FillDirection = Enum.FillDirection.Horizontal
bottomRowLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
bottomRowLayout.VerticalAlignment = Enum.VerticalAlignment.Center
bottomRowLayout.SortOrder = Enum.SortOrder.LayoutOrder
bottomRowLayout.Padding = UDim.new(0.015, 0)
bottomRowLayout.Parent = bottomRow

local function makeMainBottomBtn(name: string, label: string, iconKey: string, idx: number, onClick: () -> ())
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.LayoutOrder = idx
	btn.Size = UDim2.fromScale(1.0, 1)
	btn.SizeConstraint = Enum.SizeConstraint.RelativeYY
	btn.BackgroundTransparency = 1
	btn.BorderSizePixel = 0
	btn.Text = ""
	btn.ZIndex = 10
	btn.Parent = bottomRow
	local limit = Instance.new("UISizeConstraint")
	limit.MaxSize = Vector2.new(86, 90)
	limit.Parent = btn

	local img = Instance.new("ImageLabel")
	img.BackgroundTransparency = 1
	img.AnchorPoint = Vector2.new(0.5, 0)
	img.Position = UDim2.fromScale(0.5, 0)
	img.Size = UDim2.fromScale(0.76, 0.74)
	ClassicSkin.setMenuIcon(img, iconKey)
	img.ScaleType = Enum.ScaleType.Fit
	img.ZIndex = 11
	img.Parent = btn

	local txt = Instance.new("TextLabel")
	txt.BackgroundTransparency = 1
	txt.Position = UDim2.fromScale(0, 0.75)
	txt.Size = UDim2.fromScale(1, 0.24)
	txt.Font = ClassicSkin.FONT_BODY
	txt.TextScaled = true
	txt.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	txt.Text = label
	txt.ZIndex = 11
	-- Touch devices have no hover, so their labels stay visible
	txt.Visible = UserInputService.TouchEnabled
	txt:SetAttribute("OpenKartSkinRole", "BodyText")
	txt.Parent = btn
	local textLimit = Instance.new("UITextSizeConstraint")
	textLimit.MaxTextSize = 14
	textLimit.Parent = txt

	local function setFocus(focused: boolean)
		txt.Visible = focused or UserInputService.TouchEnabled
	end
	trackConn(btn.MouseEnter:Connect(function()
		setFocus(true)
	end))
	trackConn(btn.MouseLeave:Connect(function()
		setFocus(false)
	end))
	trackConn(btn.SelectionGained:Connect(function()
		setFocus(true)
	end))
	trackConn(btn.SelectionLost:Connect(function()
		setFocus(false)
	end))
	trackConn(btn.Activated:Connect(onClick))
end

-- Screen 2: RACE SETUP / MODE (race_setup.stkgui)
local modeScreen = makeScreenFrame("Screen_MODE")
makeHeader(modeScreen, "Race Setup")

local diffHeader = Instance.new("TextLabel")
diffHeader.BackgroundTransparency = 1
diffHeader.Position = UDim2.fromScale(0.02, 0.10)
diffHeader.Size = UDim2.fromScale(0.96, 0.04)
diffHeader.Font = ClassicSkin.FONT_BODY
diffHeader.TextScaled = true
diffHeader.TextXAlignment = Enum.TextXAlignment.Left
diffHeader.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
diffHeader.TextStrokeTransparency = 0.35
diffHeader.Text = "Select a difficulty"
diffHeader.ZIndex = 12
diffHeader.Parent = modeScreen

local diffBox =
	ClassicSkin.makeGlassBox(modeScreen, "DifficultyBox", UDim2.fromScale(0.02, 0.15), UDim2.fromScale(0.96, 0.23), 8)

local gameModeHeader = Instance.new("TextLabel")
gameModeHeader.BackgroundTransparency = 1
gameModeHeader.Position = UDim2.fromScale(0.02, 0.40)
gameModeHeader.Size = UDim2.fromScale(0.96, 0.04)
gameModeHeader.Font = ClassicSkin.FONT_BODY
gameModeHeader.TextScaled = true
gameModeHeader.TextXAlignment = Enum.TextXAlignment.Left
gameModeHeader.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
gameModeHeader.TextStrokeTransparency = 0.35
gameModeHeader.Text = "Select a game mode"
gameModeHeader.ZIndex = 12
gameModeHeader.Parent = modeScreen

local gameModeBox =
	ClassicSkin.makeGlassBox(modeScreen, "GameModeBox", UDim2.fromScale(0.02, 0.45), UDim2.fromScale(0.96, 0.51), 8)

-- Screen 3: TRACK SELECT (tracks_and_gp.stkgui)
local trackScreen = makeScreenFrame("Screen_TRACK")
makeHeader(trackScreen, "All Tracks")
local trackBox =
	ClassicSkin.makeGlassBox(trackScreen, "TrackBox", UDim2.fromScale(0.02, 0.12), UDim2.fromScale(0.96, 0.84), 8)

-- Screen 4: KART SELECT (karts.stkgui)
local kartScreen = makeScreenFrame("Screen_KART")
makeHeader(kartScreen, "Choose a Kart")
local kartBox =
	ClassicSkin.makeGlassBox(kartScreen, "KartBox", UDim2.fromScale(0.02, 0.59), UDim2.fromScale(0.96, 0.39), 8)

-- Screen 5: TRACK INFO / CONFIG (track_info.stkgui)
local configScreen = makeScreenFrame("Screen_CONFIG")
local configTrackHeader = makeHeader(configScreen, "Track")
local configCard =
	ClassicSkin.makeGlassBox(configScreen, "ConfigCard", UDim2.fromScale(0.02, 0.11), UDim2.fromScale(0.68, 0.85), 8)
local configRightCol = Instance.new("Frame")
configRightCol.Name = "RightPane"
configRightCol.Position = UDim2.fromScale(0.72, 0.11)
configRightCol.Size = UDim2.fromScale(0.26, 0.85)
configRightCol.BackgroundTransparency = 1
configRightCol.ZIndex = 8
configRightCol.Parent = configScreen

-- Screen 6: LOADING
local loadingScreen = makeScreenFrame("Screen_LOADING")
local loadingLbl = makeHeader(loadingScreen, "Loading...")

-- Screen 6B: ONLINE LOBBY
local lobbyScreen = makeScreenFrame("Screen_LOBBY")
-- Online networking screens (online/*.lua): hub, server list, create server, timed track vote
local onlineHubScreen = makeScreenFrame("Screen_ONLINE_HUB")
local serverListScreen = makeScreenFrame("Screen_SERVER_LIST")
local createServerScreen = makeScreenFrame("Screen_CREATE_SERVER")
local onlineTracksScreen = makeScreenFrame("Screen_ONLINE_TRACKS")
loadingLbl.Position = UDim2.fromScale(0.1, 0.44)
loadingLbl.Size = UDim2.fromScale(0.8, 0.12)

-- Screen 7: OPTIONS (options_*.stkgui)
local optionsScreen = makeScreenFrame("Screen_OPTIONS")
makeHeader(optionsScreen, "OpenKart Options")
local optionsPanel = OptionsPanel.create(optionsScreen, trackConn)

-- Screen 8: ABOUT
local aboutScreen = makeScreenFrame("Screen_ABOUT")
makeHeader(aboutScreen, "About OpenKart")
local aboutBox =
	ClassicSkin.makeGlassBox(aboutScreen, "AboutBox", UDim2.fromScale(0.06, 0.13), UDim2.fromScale(0.88, 0.80), 8)
AboutPanel.create(aboutBox)

-- Screen 9: GLOBAL RANKINGS
local rankingsScreen = makeScreenFrame("Screen_RANKINGS")
addHeaderIcon(makeHeader(rankingsScreen, "Rankings"), "ModeGP")
local rankingsPanel = RankingsPanel.create(rankingsScreen, trackConn, enforceMinTarget, function()
	return responsive.info().class
end)
rankingsPanelApplyLayout = rankingsPanel.applyLayout

-- Screen: the player's own best times (high_score_selection.stkgui)
local highscoresScreen = makeScreenFrame("Screen_HIGHSCORES")
addHeaderIcon(makeHeader(highscoresScreen, "Highscores"), "Crown")
local highscoresPanel = HighscoresPanel.create(highscoresScreen, trackConn, enforceMinTarget)

-- Screen: ACHIEVEMENTS & cup trophies (server-authoritative snapshot, src/server/AchievementService.lua)
local achievementsScreen = makeScreenFrame("Screen_ACHIEVEMENTS")
addHeaderIcon(makeHeader(achievementsScreen, "Achievements"), "Achievements")
local achievementsPanel = AchievementsPanel.create(achievementsScreen, trackConn, enforceMinTarget, function()
	return responsive.info().class
end)
achievementsPanelApplyLayout = achievementsPanel.applyLayout

-- Screen 10: ADD-ONS (official STK add-ons streamed on demand; src/server/AddonService.lua)
local addonsScreen = makeScreenFrame("Screen_ADDONS")
addHeaderIcon(makeHeader(addonsScreen, "Add-Ons"), "Addons")
local addonsPanel = AddonsPanel.create(addonsScreen, trackConn, enforceMinTarget)
addonsPanelApplyLayout = addonsPanel.applyLayout

-- Screen 11: HELP (help/help*.stkgui). "Start the tutorial" is wired up once renderScreen exists.
local helpScreen = makeScreenFrame("Screen_HELP")
addHeaderIcon(makeHeader(helpScreen, HelpContent.TITLE), "MainHelp")
local startTutorial: () -> ()
HelpPanel.create(helpScreen, trackConn, function()
	startTutorial()
end)

local screens: { [MenuFlow.Screen]: Frame } = {
	MENU = menuScreen,
	MODE = modeScreen,
	TRACK = trackScreen,
	KART = kartScreen,
	CONFIG = configScreen,
	LOBBY = lobbyScreen,
	ONLINE_HUB = onlineHubScreen,
	SERVER_LIST = serverListScreen,
	CREATE_SERVER = createServerScreen,
	ONLINE_TRACKS = onlineTracksScreen,
	LOADING = loadingScreen,
	OPTIONS = optionsScreen,
	ABOUT = aboutScreen,
	RANKINGS = rankingsScreen,
	HIGHSCORES = highscoresScreen,
	ACHIEVEMENTS = achievementsScreen,
	ADDONS = addonsScreen,
	HELP = helpScreen,
}

local summaryLabel: TextLabel
local trackPreview: ImageLabel
local authorLbl: TextLabel
local lapsSpinner: SkinWidgets.Spinner
local aiSpinner: SkinWidgets.Spinner
local aiRowFrame: Frame
local arenaLimitBtn: TextButton
local arenaOptionBtn: TextButton
local lapsRowFrame: Frame
local reverseRowLabel: TextLabel
local reverseToggleBtn: TextButton
local ghostPicker: GhostPickerPanel.Handle? = nil
local refreshTrackGrid: () -> () = function() end
local updateModeGridLayout: () -> () = function() end
local modeDiffButtons: { [string]: TextButton } = {}

local onlineFlow: OnlineFlow.Handle? = nil
local lastRenderedScreen: string? = nil

local function renderScreen()
	local phase = ClientSessionState.get().phase
	local isRacing = phase == "RACING" or phase == "LOADING"
	if isRacing or lastRenderedScreen ~= menuState.screen then
		VRKeyboard.close()
		lastRenderedScreen = if isRacing then nil else menuState.screen
	end
	gui.Enabled = not isRacing
	backdropGui.Enabled = not isRacing
	-- Read by GameHud to park the FPS pill where this screen has room
	gui:SetAttribute("MenuScreen", menuState.screen)

	if isRacing then
		backdrop.setActive(false, false)
	elseif menuState.screen == "MENU" then
		backdrop.setKart("tux")
		backdrop.setViewportRect(UDim2.fromScale(0.03, 0.16), UDim2.fromScale(0.26, 0.34))
		backdrop.setActive(true, true)
	elseif menuState.screen == "KART" then
		backdrop.setKart(menuState.config.kartId)
		backdrop.setViewportRect(UDim2.fromScale(0.05, 0.11), UDim2.fromScale(0.40, 0.42))
		backdrop.setActive(true, true)
	else
		backdrop.setActive(true, false)
	end

	for name, frame in pairs(screens) do
		frame.Visible = (not isRacing) and (name == menuState.screen)
	end

	local cfg = menuState.config
	refreshTrackGrid()
	if menuState.screen == "MODE" then
		updateModeGridLayout()
	end
	for diffId, btn in pairs(modeDiffButtons) do
		ClassicSkin.setButtonSelected(btn, cfg.difficulty == diffId)
	end

	if summaryLabel then
		local trackEntry: CatalogData.TrackEntry? = nil
		for _, entry in ipairs(CatalogData.tracks) do
			if entry.id == cfg.trackId then
				trackEntry = entry
			end
		end
		configTrackHeader.Text = if trackEntry then trackEntry.name else "Random Track"
		trackPreview.Image = if trackEntry then trackEntry.screenshotId else ""
		authorLbl.Text = if trackEntry
			then string.format("Track by %s\n%s (STK 1.5)", trackEntry.designer, trackEntry.name)
			else "A random track is chosen\nwhen the race starts"
		summaryLabel.Text = string.format(
			"Mode: %s (%s)  |  Difficulty: %s  |  Kart: %s",
			cfg.playMode,
			cfg.raceType,
			cfg.difficulty,
			cfg.kartId
		)
		lapsSpinner.setText(tostring(cfg.laps))
		aiSpinner.setText(tostring(cfg.aiCount))
		local isArenaMode = MenuFlow.isArenaRaceType(cfg.raceType)
		aiRowFrame.Visible = (cfg.raceType == "NORMAL_RACE" or cfg.raceType == "FOLLOW_THE_LEADER" or isArenaMode)
		-- FTL (follow_the_leader.cpp:L41) and egg hunts have no laps; a Grand Prix takes laps/direction from the cup
		local isGpConfig = cfg.gpId ~= nil and cfg.gpId ~= ""
		local noLaps = cfg.raceType == "FOLLOW_THE_LEADER" or cfg.raceType == "EASTER_EGG_HUNT" or isArenaMode
		lapsRowFrame.Visible = not noLaps and not isGpConfig
		reverseRowLabel.Visible = not isGpConfig and cfg.raceType ~= "EASTER_EGG_HUNT" and not isArenaMode
		reverseToggleBtn.Visible = reverseRowLabel.Visible
		-- arena options replace the reverse row: limit preset + (soccer: team | battle: 3-Strikes / Free For All)
		arenaLimitBtn.Visible = isArenaMode and cfg.raceType ~= "THREE_STRIKES"
		arenaOptionBtn.Visible = isArenaMode
		if isArenaMode then
			ClassicSkin.setButtonText(arenaLimitBtn, MenuFlow.arenaLimitLabel(cfg))
			ClassicSkin.setButtonText(
				arenaOptionBtn,
				if cfg.raceType == "SOCCER" or cfg.raceType == "CAPTURE_THE_FLAG"
					then MenuFlow.arenaTeamLabel(cfg)
					elseif cfg.raceType == "THREE_STRIKES" then "3 Strikes"
					else "Free For All"
			)
		end
		if reverseToggleBtn then
			ClassicSkin.setButtonText(reverseToggleBtn, if cfg.reverse then "On" else "Off")
			ClassicSkin.setButtonSelected(reverseToggleBtn, cfg.reverse == true)
		end
		local isTimeTrial = cfg.raceType == "TIME_TRIAL" and not isGpConfig
		if isTimeTrial then
			lapsRowFrame.Position = UDim2.new(0, 24, 0.14, 0)
			reverseRowLabel.Position = UDim2.new(0, 210, 0.27, 0)
			reverseToggleBtn.Position = UDim2.new(0, 24, 0.27, 0)
		else
			lapsRowFrame.Position = UDim2.new(0, 24, 0.22, 0)
			reverseRowLabel.Position = UDim2.new(0, 210, 0.62, 0)
			reverseToggleBtn.Position = UDim2.new(0, 24, 0.62, 0)
		end
		if ghostPicker ~= nil then
			ghostPicker.setVisible(isTimeTrial)
			if isTimeTrial and menuState.screen == "CONFIG" then
				ghostPicker.refresh(cfg)
			end
		end
	end
	if menuState.screen == "OPTIONS" then
		optionsPanel.refresh()
	elseif menuState.screen == "RANKINGS" then
		rankingsPanel.refresh(false)
	elseif menuState.screen == "HIGHSCORES" then
		highscoresPanel.refresh()
	elseif menuState.screen == "ACHIEVEMENTS" then
		achievementsPanel.refresh()
	elseif menuState.screen == "ADDONS" then
		addonsPanel.refresh(false)
	end
	if onlineFlow ~= nil then
		onlineFlow.onScreenChanged(menuState.screen)
	end
end

makeMainTopCard("SingleplayerBtn", "Singleplayer", "MenuRace", 1, function()
	MenuFlow.selectPlayMode(menuState, "SINGLEPLAYER")
	renderScreen()
end)
makeMainTopCard("Local2PBtn", "Local 2P", "MenuMulti", 2, function()
	MenuFlow.selectPlayMode(menuState, "LOCAL_2P")
	renderScreen()
end)
makeMainTopCard("OnlineBtn", "Online", "MenuOnline", 3, function()
	if onlineFlow ~= nil then
		onlineFlow.openHub()
	end
end)
-- main_menu.stkgui:L16-L18: Add-Ons is a square tile of the top row.
makeMainTopCard("AddonsBtn", "Add-Ons", "MenuAddons", 4, function()
	MenuFlow.openAddons(menuState)
	renderScreen()
end)

-- The bottom bar keeps the secondary screens, in main_menu.stkgui order (options, help, highscores, ...).
makeMainBottomBtn("OptionsBtn", "Options", "MainOptions", 1, function()
	MenuFlow.openOptions(menuState)
	renderScreen()
end)
makeMainBottomBtn("HighscoresBtn", "Highscores", "Crown", 2, function()
	MenuFlow.openHighscores(menuState)
	renderScreen()
end)
makeMainBottomBtn("RankingsBtn", "Rankings", "ModeGP", 3, function()
	MenuFlow.openRankings(menuState)
	renderScreen()
end)
makeMainBottomBtn("AchievementsBtn", "Achievements", "Achievements", 4, function()
	MenuFlow.openAchievements(menuState)
	renderScreen()
end)
makeMainBottomBtn("HelpBtn", "Help", "MainHelp", 5, function()
	MenuFlow.openHelp(menuState)
	renderScreen()
end)
makeMainBottomBtn("AboutBtn", "About", "MainAbout", 6, function()
	MenuFlow.openAbout(menuState)
	renderScreen()
end)

local function goBack()
	MenuFlow.back(menuState)
	renderScreen()
end

makeBackButton(modeScreen, goBack)
makeBackButton(trackScreen, goBack)
makeBackButton(addonsScreen, goBack)
makeBackButton(kartScreen, function()
	if menuState.onlineSelection and onlineFlow ~= nil then
		onlineFlow.backToLobby()
	else
		goBack()
	end
end)
makeBackButton(configScreen, goBack)
makeBackButton(optionsScreen, goBack)
makeBackButton(aboutScreen, goBack)
makeBackButton(rankingsScreen, goBack)
makeBackButton(highscoresScreen, goBack)
makeBackButton(achievementsScreen, goBack)
makeBackButton(helpScreen, goBack)

local function refreshPlayerNameBar()
	local prof = ClientRankingState.getLocalProfile()
	local baseName = localPlayer.Name
	if prof ~= nil then
		playerNameLbl.Text =
			string.format("%s  •  %s", baseName, RankingEngine.formatCompactPill(prof.rank, prof.points))
	else
		playerNameLbl.Text = baseName
	end
end
ClientRankingState.onChanged(refreshPlayerNameBar)
task.spawn(function()
	ClientRankingState.requestLocalSummary()
end)

local setKartOnlineLayout: (online: boolean) -> () = function(_online: boolean) end
onlineFlow = OnlineFlow.create({
	menuState = menuState,
	ctx = {
		trackConn = trackConn,
		enforceMinTarget = enforceMinTarget,
		makeBack = makeBackButton,
		makeHeader = makeHeader,
		deviceClass = function()
			return responsive.info().class
		end,
	},
	frames = {
		hub = onlineHubScreen,
		serverList = serverListScreen,
		create = createServerScreen,
		lobby = lobbyScreen,
		tracks = onlineTracksScreen,
		kart = kartScreen,
		kartBox = kartBox,
	},
	render = renderScreen,
	goBack = goBack,
	setKartOnlineLayout = function(online: boolean)
		setKartOnlineLayout(online)
	end,
})

-- race_setup.stkgui:L9-L19 -> centred 70 % x 96 % difficulty ribbon, icon over label
local diffs: { { id: MenuFlow.Difficulty, label: string, icon: string } } = {
	{ id = "novice", label = "Novice", icon = "DifficultyEasy" },
	{ id = "intermediate", label = "Intermediate", icon = "DifficultyMedium" },
	{ id = "expert", label = "Expert", icon = "DifficultyHard" },
	{ id = "best", label = "SuperTux", icon = "DifficultyBest" },
}

-- An STK ribbon item: square icon above its label, filling a glass button
local function fillRibbonButton(btn: TextButton, iconKey: string, title: string)
	local ico = Instance.new("ImageLabel")
	ico.Name = "Icon"
	ico.BackgroundTransparency = 1
	ico.Position = UDim2.fromScale(0.08, 0.06)
	ico.Size = UDim2.fromScale(0.84, 0.62)
	ClassicSkin.setMenuIcon(ico, iconKey)
	ico.ScaleType = Enum.ScaleType.Fit
	ico.ZIndex = 13
	ico.Parent = btn

	local lbl = Instance.new("TextLabel")
	lbl.Name = "Title"
	lbl.BackgroundTransparency = 1
	lbl.Position = UDim2.fromScale(0.05, 0.70)
	lbl.Size = UDim2.fromScale(0.90, 0.26)
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextScaled = true
	lbl.TextWrapped = true
	lbl.TextTruncate = Enum.TextTruncate.None
	lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	lbl.Text = title
	lbl.ZIndex = 13
	lbl:SetAttribute("OpenKartSkinRole", "BodyText")
	lbl.Parent = btn
	local textLimit = Instance.new("UITextSizeConstraint")
	textLimit.MinTextSize = 9
	textLimit.MaxTextSize = 18
	textLimit.Parent = lbl
end

for idx, d in ipairs(diffs) do
	local btn = ClassicSkin.makeGlassButton(
		diffBox,
		"Diff_" .. d.id,
		"",
		UDim2.fromScale(0.15 + (idx - 1) * 0.177, 0.04),
		UDim2.fromScale(0.169, 0.92),
		trackConn
	)
	fillRibbonButton(btn, d.icon, d.label)

	modeDiffButtons[d.id] = btn
	trackConn(btn.Activated:Connect(function()
		MenuFlow.setConfig(menuState, { difficulty = d.id })
		renderScreen()
	end))
end

-- Responsive centered UIGridLayout for all Singleplayer game modes (no horizontal clipping).
local modeGrid = Instance.new("ScrollingFrame")
modeGrid.Name = "ModeGrid"
modeGrid.Position = UDim2.fromScale(0, 0)
modeGrid.Size = UDim2.fromScale(1, 1)
modeGrid.BackgroundTransparency = 1
modeGrid.BorderSizePixel = 0
modeGrid.ClipsDescendants = true
modeGrid.ScrollBarThickness = 6
modeGrid.ScrollingDirection = Enum.ScrollingDirection.Y
modeGrid.AutomaticCanvasSize = Enum.AutomaticSize.Y
modeGrid.CanvasSize = UDim2.fromOffset(0, 0)
modeGrid.ZIndex = 9
modeGrid.Parent = gameModeBox

local modePadding = Instance.new("UIPadding")
modePadding.PaddingLeft = UDim.new(0, 12)
modePadding.PaddingRight = UDim.new(0, 12)
modePadding.PaddingTop = UDim.new(0, 10)
modePadding.PaddingBottom = UDim.new(0, 10)
modePadding.Parent = modeGrid

local modeLayout = Instance.new("UIGridLayout")
modeLayout.Name = "ModeGridLayout"
modeLayout.FillDirection = Enum.FillDirection.Horizontal
modeLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
modeLayout.VerticalAlignment = Enum.VerticalAlignment.Center
modeLayout.SortOrder = Enum.SortOrder.LayoutOrder
modeLayout.CellSize = UDim2.fromOffset(150, 120)
modeLayout.CellPadding = UDim2.fromOffset(12, 10)
modeLayout.Parent = modeGrid

local modeCardCount = 0

local function makeModeCard(name: string, title: string, iconKey: string, order: number, raceType: MenuFlow.RaceType)
	local btn =
		ClassicSkin.makeGlassButton(modeGrid, name, "", UDim2.fromOffset(0, 0), UDim2.fromOffset(150, 120), trackConn)
	btn.LayoutOrder = order
	fillRibbonButton(btn, iconKey, title)
	modeCardCount += 1

	trackConn(btn.Activated:Connect(function()
		MenuFlow.selectRaceType(menuState, raceType)
		renderScreen()
	end))
end

makeModeCard("NormalRaceBtn", "Normal Race", "ModeNormal", 1, "NORMAL_RACE")
makeModeCard("TimeTrialBtn", "Time Trial", "ModeTimeTrial", 2, "TIME_TRIAL")
-- Follow the Leader / Easter Egg Hunt / Grand Prix (race_setup_screen.cpp:L110, L133; Grand Prix uses the gold cup).
makeModeCard("FollowLeaderBtn", "Follow the Leader", "ModeFTL", 3, "FOLLOW_THE_LEADER")
makeModeCard("EggHuntBtn", "Easter Egg Hunt", "ModeEaster", 4, "EASTER_EGG_HUNT")
do
	local gpBtn = ClassicSkin.makeGlassButton(
		modeGrid,
		"GrandPrixBtn",
		"",
		UDim2.fromOffset(0, 0),
		UDim2.fromOffset(150, 120),
		trackConn
	)
	gpBtn.LayoutOrder = 5
	fillRibbonButton(gpBtn, "ModeGP", "Grand Prix")
	modeCardCount += 1
	trackConn(gpBtn.Activated:Connect(function()
		MenuFlow.selectGrandPrixMode(menuState)
		renderScreen()
	end))
end
makeModeCard("SoccerBtn", "Soccer", "ModeSoccer", 6, "SOCCER")
if #MenuFlow.tracksFor("THREE_STRIKES") > 0 then
	makeModeCard("BattleBtn", "3 Strikes Battle", "Mode3Strikes", 7, "THREE_STRIKES")
end
if #MenuFlow.tracksFor("FREE_FOR_ALL") > 0 then
	makeModeCard("FreeForAllBtn", "Free For All", "ModeWeapons", 8, "FREE_FOR_ALL")
end
if #MenuFlow.tracksFor("CAPTURE_THE_FLAG") > 0 then
	makeModeCard("CaptureFlagBtn", "Capture The Flag", "ModeWeapons", 9, "CAPTURE_THE_FLAG")
end

updateModeGridLayout = function()
	local abs = modeGrid.AbsoluteSize
	local w = if abs.X > 0 then abs.X else 920
	local h = if abs.Y > 0 then abs.Y else 320
	local layout = ResponsiveMath.computeModeGridLayout(w, h, modeCardCount)
	modeLayout.CellSize = UDim2.fromOffset(layout.cellW, layout.cellH)
	modeLayout.CellPadding = UDim2.fromOffset(layout.padX, layout.padY)
	modeLayout.VerticalAlignment = if layout.scrollVertical
		then Enum.VerticalAlignment.Top
		else Enum.VerticalAlignment.Center
	modeGrid.ScrollingEnabled = layout.scrollVertical
end

trackConn(modeGrid:GetPropertyChangedSignal("AbsoluteSize"):Connect(updateModeGridLayout))
updateModeGridLayout()

-- Populate tracks_and_gp.stkgui (176x132 track cards strictly from playable CatalogData.tracks) in a scrolling
-- grid, with a Random Track card first, so any number of tracks stays reachable.
local trackGrid = Instance.new("ScrollingFrame")
trackGrid.Name = "TrackGrid"
trackGrid.Position = UDim2.fromOffset(16, 16)
trackGrid.Size = UDim2.new(1, -32, 1, -32)
trackGrid.BackgroundTransparency = 1
trackGrid.BorderSizePixel = 0
trackGrid.ScrollBarThickness = 10
trackGrid.ScrollingDirection = Enum.ScrollingDirection.Y
trackGrid.AutomaticCanvasSize = Enum.AutomaticSize.Y
trackGrid.CanvasSize = UDim2.fromOffset(0, 0)
trackGrid.ZIndex = 9
trackGrid.Parent = trackBox
local trackGridLayout = Instance.new("UIGridLayout")
trackGridLayout.CellSize = UDim2.fromOffset(230, 222)
trackGridLayout.CellPadding = UDim2.fromOffset(18, 14)
trackGridLayout.SortOrder = Enum.SortOrder.LayoutOrder
trackGridLayout.Parent = trackGrid

local addonTrackPrepare: { [string]: boolean } = {}

local function makeTrackCard(
	trackId: string,
	titleText: string,
	metaText: string,
	image: string,
	order: number
): TextButton
	local card = ClassicSkin.makeGlassButton(
		trackGrid,
		"TrackCard_" .. trackId,
		"",
		UDim2.fromOffset(0, 0),
		UDim2.fromOffset(230, 222),
		trackConn
	)
	card.LayoutOrder = order
	-- Long names / author strings must never bleed past the card border.
	card.ClipsDescendants = true
	local shot = Instance.new("ImageLabel")
	shot.Name = "Screenshot"
	shot.BackgroundColor3 = Color3.fromRGB(16, 24, 38)
	shot.BorderSizePixel = 0
	shot.Position = UDim2.fromOffset(27, 16)
	shot.Size = UDim2.fromOffset(176, 132)
	shot.Image = image
	shot.ScaleType = Enum.ScaleType.Crop
	shot.ZIndex = 13
	shot.Parent = card
	if image == "" then
		local mark = Instance.new("TextLabel")
		mark.BackgroundTransparency = 1
		mark.Size = UDim2.fromScale(1, 1)
		mark.Font = ClassicSkin.FONT_BODY
		mark.TextSize = 64
		mark.TextColor3 = Color3.fromRGB(240, 240, 240)
		mark.Text = "?"
		mark.ZIndex = 14
		mark.Parent = shot
	end

	local title = Instance.new("TextLabel")
	title.Name = "TrackName"
	title.BackgroundTransparency = 1
	title.Position = UDim2.fromOffset(12, 156)
	title.Size = UDim2.fromOffset(206, 22)
	title.Font = ClassicSkin.FONT_BODY
	title.TextSize = 17
	title.TextTruncate = Enum.TextTruncate.AtEnd
	title.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	title.Text = titleText
	title.ZIndex = 13
	title:SetAttribute("OpenKartSkinRole", "BodyText")
	title.Parent = card

	local meta = Instance.new("TextLabel")
	meta.Name = "TrackMeta"
	meta.BackgroundTransparency = 1
	meta.Position = UDim2.fromOffset(12, 180)
	meta.Size = UDim2.fromOffset(206, 30) -- two wrapped lines; anything longer ends in an ellipsis
	meta.Font = ClassicSkin.FONT_BODY
	meta.TextSize = 12
	meta.TextWrapped = true
	meta.TextTruncate = Enum.TextTruncate.AtEnd
	meta.TextYAlignment = Enum.TextYAlignment.Top
	meta.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	meta:SetAttribute("OpenKartSkinRole", "BodyText")
	meta.Text = metaText
	meta.ZIndex = 13
	meta.Parent = card

	trackConn(card.Activated:Connect(function()
		local cupId = card:GetAttribute("OpenKartCup")
		if type(cupId) == "string" then
			MenuFlow.selectGrandPrixCup(menuState, cupId)
		elseif AddonClient.isAddonId(trackId) then
			if addonTrackPrepare[trackId] then
				return
			end
			addonTrackPrepare[trackId] = true
			local metaLabel = card:FindFirstChild("TrackMeta")
			local before = if metaLabel ~= nil and metaLabel:IsA("TextLabel") then metaLabel.Text else ""
			if metaLabel ~= nil and metaLabel:IsA("TextLabel") then
				metaLabel.Text = "Loading add-on..."
			end
			task.spawn(function()
				local ok, reason = AddonClient.prepare(trackId)
				addonTrackPrepare[trackId] = nil
				if metaLabel ~= nil and metaLabel:IsA("TextLabel") then
					metaLabel.Text = if ok then before else ("Could not load: " .. (reason or "try again"))
				end
				if ok then
					MenuFlow.selectTrack(menuState, trackId)
					renderScreen()
				end
			end)
			return
		else
			MenuFlow.selectTrack(menuState, trackId)
		end
		renderScreen()
	end))
	return card
end

local randomTrackCard = makeTrackCard(MenuFlow.RANDOM_TRACK_ID, "Random Track", "The server picks one", "", 0)
local trackCards: { [string]: TextButton } = {}

local function trackMetaText(track: CatalogData.TrackEntry): string
	local isAddon = (track :: any).addon == true
	local base = if track.arena ~= nil
		then string.format(
			"By %s | %s",
			track.designer,
			if track.arena == "soccer" then "Soccer Field" else "Battle Arena"
		)
		else string.format("By %s | %d Laps", track.designer, track.defaultLaps)
	return if isAddon then "Add-On | " .. base else base
end

local function addTrackCard(track: CatalogData.TrackEntry, idx: number)
	local card = makeTrackCard(track.id, track.name, trackMetaText(track), track.screenshotId, idx)
	trackCards[track.id] = card
	if (track :: any).addon == true then
		card:SetAttribute("OpenKartAddon", true)
	end
end
for idx, track in ipairs(CatalogData.tracks) do
	addTrackCard(track, idx)
end

-- Grand Prix cups (grandprix.stkgui): one card per official cup, shown instead of tracks while choosing a cup.
local cupCards: { [string]: TextButton } = {}
for cupIdx, cup in ipairs(GrandPrixData) do
	local firstTrack: CatalogData.TrackEntry? = nil
	local lines: { string } = {}
	for _, t in ipairs(cup.tracks) do
		for _, entry in ipairs(CatalogData.tracks) do
			if entry.id == t.trackId then
				if firstTrack == nil then
					firstTrack = entry
				end
				table.insert(lines, entry.name)
			end
		end
	end
	local card = makeTrackCard(
		"cup_" .. cup.id,
		cup.name,
		string.format("%d races: %s", #cup.tracks, table.concat(lines, ", ")),
		if firstTrack ~= nil then firstTrack.screenshotId else "",
		1000 + cupIdx
	)
	card:SetAttribute("OpenKartCup", cup.id)
	cupCards[cup.id] = card
end

-- Earned Bronze / Silver / Gold / Platinum cup icon on each cup card (best difficulty completed, never downgraded).
local function updateCupTierBadges()
	local cups = ClientAchievementState.getSnapshot().cups or {}
	for cupId, card in pairs(cupCards) do
		local tier = cups[cupId]
		local badge = card:FindFirstChild("CupTierBadge")
		if tier == nil then
			if badge ~= nil then
				badge:Destroy()
			end
		else
			if badge == nil or not badge:IsA("ImageLabel") then
				local img = Instance.new("ImageLabel")
				img.Name = "CupTierBadge"
				img.BackgroundTransparency = 1
				img.AnchorPoint = Vector2.new(1, 0)
				img.Position = UDim2.new(1, -6, 0, 6)
				img.Size = UDim2.fromOffset(44, 44)
				img.ScaleType = Enum.ScaleType.Fit
				img.ZIndex = 30
				img.Parent = card
				badge = img
			end
			local iconKey = AchievementViewModel.TIER_ICON_KEY[tier] or "CupBronze"
			ClassicSkin.setMenuIcon(badge :: ImageLabel, iconKey)
		end
	end
end
ClientAchievementState.onChanged(updateCupTierBadges)
ClientAchievementState.init()

local addonTracksOnly = false
local addonTrackPill = ClassicSkin.makeGlassButton(
	trackScreen,
	"AddonTrackFilterPill",
	"Add-Ons: All",
	UDim2.fromScale(0.84, 0.012),
	UDim2.fromScale(0.14, 0.07),
	trackConn
)
enforceMinTarget(addonTrackPill)
addonTrackPill.TextScaled = true
trackConn(addonTrackPill.Activated:Connect(function()
	addonTracksOnly = not addonTracksOnly
	addonTrackPill.Text = if addonTracksOnly then "Add-Ons: Only" else "Add-Ons: All"
	ClassicSkin.setButtonSelected(addonTrackPill, addonTracksOnly)
	renderScreen()
end))

refreshTrackGrid = function()
	local cfg = menuState.config
	local choosingCup = cfg.gpId ~= nil and cfg.gpId ~= ""
	local choosingCupPending = cfg.gpId == ""
	local eggMode = cfg.raceType == "EASTER_EGG_HUNT"
	-- racing modes list only racing tracks; Soccer / Battle list only their own arenas
	local allowed: { [string]: boolean } = {}
	for _, entry in ipairs(MenuFlow.tracksFor(cfg.raceType)) do
		allowed[entry.id] = true
	end
	randomTrackCard.Visible = not choosingCupPending and not eggMode and not addonTracksOnly
	for trackId, card in pairs(trackCards) do
		card.Visible = not choosingCupPending
			and allowed[trackId] == true
			and (not addonTracksOnly or card:GetAttribute("OpenKartAddon") == true)
			and (not eggMode or MenuFlow.trackHasEasterEggs(trackId))
	end
	for _, card in pairs(cupCards) do
		card.Visible = choosingCupPending
	end
	if choosingCupPending then
		updateCupTierBadges()
		ClientAchievementState.refresh()
	end
	local _ = choosingCup
end

-- Populate karts.stkgui: 4-bar KartStatsWidget + Class Filter (All/Light/Medium/Heavy) + Search + 2D Icon Grid + Random
local highlightedKartId = menuState.config.kartId
local activeClassFilter: KartSelectMath.KartClassFilter = "all"
local kartSearchQuery = ""
local addonKartsOnly = false
local randomPickCounter = 0

local statsPanel = Instance.new("Frame")
statsPanel.Name = "KartStatsPanel"
statsPanel.Position = UDim2.fromScale(0.48, 0.13)
statsPanel.Size = UDim2.fromScale(0.48, 0.38)
statsPanel.BackgroundTransparency = 1
statsPanel.ZIndex = 12
statsPanel.Parent = kartScreen

-- kart_stats_widget.cpp:L106-L127 order and icons
local statRows = {
	{ key = "mass", icon = "StatMass" },
	{ key = "speed", icon = "StatSpeed" },
	{ key = "accel", icon = "StatAccel" },
	{ key = "nitro", icon = "StatNitro" },
}
local statFills: { [string]: ImageLabel } = {}
local statValueLabels: { [string]: TextLabel } = {}

-- kart_stats_widget.cpp:L164-L203: rows start at 1/5 of the height and step 0.6 / count;
-- skill_level_widget.cpp:L123-L133: square icon, then the bar after a width / 32 gap
local STAT_TOP = 0.08
local STAT_STEP = 0.23

for idx, rowDef in ipairs(statRows) do
	local row = Instance.new("Frame")
	row.Name = "StatRow_" .. rowDef.key
	row.Position = UDim2.fromScale(0, STAT_TOP + (idx - 1) * STAT_STEP)
	row.Size = UDim2.fromScale(1, 0.19)
	row.BackgroundTransparency = 1
	row.ZIndex = 12
	row.Parent = statsPanel
	local rowLayout = Instance.new("UIListLayout")
	rowLayout.FillDirection = Enum.FillDirection.Horizontal
	rowLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	rowLayout.SortOrder = Enum.SortOrder.LayoutOrder
	rowLayout.Padding = UDim.new(1 / 32, 0)
	rowLayout.Parent = row

	local ico = Instance.new("ImageLabel")
	ico.Name = "Icon"
	ico.LayoutOrder = 1
	ico.Size = UDim2.fromScale(1, 1)
	ico.SizeConstraint = Enum.SizeConstraint.RelativeYY
	ico.BackgroundTransparency = 1
	ClassicSkin.setMenuIcon(ico, rowDef.icon)
	ico.ScaleType = Enum.ScaleType.Fit
	ico.ZIndex = 13
	ico.Parent = row

	local barBg = Instance.new("Frame")
	barBg.Name = "BarBg"
	barBg.LayoutOrder = 2
	barBg.Size = UDim2.fromScale(0.84, 0.62)
	barBg.BackgroundColor3 = Color3.fromRGB(40, 44, 52)
	barBg.BackgroundTransparency = 0.35
	barBg.BorderSizePixel = 0
	barBg.ZIndex = 12
	barBg.Parent = row

	local bgStroke = Instance.new("UIStroke")
	bgStroke.Color = Color3.fromRGB(24, 26, 32)
	bgStroke.Thickness = 2
	bgStroke.Parent = barBg

	local fill = Instance.new("ImageLabel")
	fill.Name = "StatBar_" .. rowDef.key
	fill.Size = UDim2.fromScale(0.5, 1)
	fill.BackgroundTransparency = 1
	fill.BorderSizePixel = 0
	ClassicSkin.applyChrome(fill, "progressFill")
	fill.ZIndex = 13
	fill.Parent = barBg
	ClassicSkin.trackChromeSize(fill, trackConn)

	local valLbl = Instance.new("TextLabel")
	valLbl.Name = "ValueLabel"
	valLbl.Position = UDim2.fromScale(0.02, 0)
	valLbl.Size = UDim2.fromScale(0.96, 1)
	valLbl.BackgroundTransparency = 1
	valLbl.Font = ClassicSkin.FONT_BODY
	valLbl.TextScaled = true
	valLbl.TextXAlignment = Enum.TextXAlignment.Right
	valLbl.TextColor3 = Color3.new(1, 1, 1)
	valLbl.TextStrokeTransparency = 0.2
	valLbl.Text = ""
	valLbl.ZIndex = 14
	valLbl.Parent = barBg
	local textLimit = Instance.new("UITextSizeConstraint")
	textLimit.MaxTextSize = 14
	textLimit.Parent = valLbl

	statFills[rowDef.key] = fill
	statValueLabels[rowDef.key] = valLbl
end

local highlightedKartLabel = Instance.new("TextLabel")
highlightedKartLabel.Name = "HighlightedKartName"
highlightedKartLabel.Position = UDim2.fromScale(0.25, 0.525)
highlightedKartLabel.Size = UDim2.fromScale(0.50, 0.055)
highlightedKartLabel.BackgroundTransparency = 1
highlightedKartLabel.Font = ClassicSkin.FONT_TITLE
highlightedKartLabel.TextScaled = true
highlightedKartLabel.TextColor3 = Color3.new(1, 1, 1)
highlightedKartLabel.TextStrokeColor3 = Color3.fromRGB(35, 20, 0)
highlightedKartLabel.TextStrokeTransparency = 0.2
highlightedKartLabel.Text = "Tux"
highlightedKartLabel.ZIndex = 13
highlightedKartLabel.Parent = kartScreen
ClassicSkin.applyHeaderGradient(highlightedKartLabel)

local kartFilterBar = Instance.new("Frame")
kartFilterBar.Name = "KartFilterBar"
kartFilterBar.Position = UDim2.fromScale(0.02, 0.04)
kartFilterBar.Size = UDim2.new(0.96, 0, 0.12, 20) -- the offset keeps the controls usable on phones
kartFilterBar.BackgroundTransparency = 1
kartFilterBar.ZIndex = 12
kartFilterBar.Parent = kartBox

local classLbl = Instance.new("TextLabel")
classLbl.Name = "KartClassLabel"
classLbl.Position = UDim2.fromOffset(0, 9)
classLbl.Size = UDim2.new(0.11, 0, 1, -18) -- short enough that phones keep it on one line
classLbl.BackgroundTransparency = 1
classLbl.Font = ClassicSkin.FONT_BODY
classLbl.TextScaled = true
classLbl.TextXAlignment = Enum.TextXAlignment.Left
classLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
classLbl.Text = "Kart Class"
classLbl.ZIndex = 13
classLbl.Parent = kartFilterBar

-- karts.stkgui:L21 class filter spinner
local onClassStep: (number) -> () = function(_step) end
local classSpinner = SkinWidgets.makeSpinner(
	kartFilterBar,
	"ClassFilter",
	UDim2.new(0.12, 0, 0.5, -17),
	UDim2.new(0.25, 0, 0, 34),
	false,
	trackConn,
	function(step)
		onClassStep(step)
	end
)

local kartSearchBox = Instance.new("TextBox")
kartSearchBox.Name = "KartSearchBox"
kartSearchBox.Position = UDim2.fromScale(0.40, 0.08)
kartSearchBox.Size = UDim2.fromScale(0.28, 0.84)
kartSearchBox.BackgroundColor3 = Color3.fromRGB(220, 226, 236)
kartSearchBox.BackgroundTransparency = 0.15
kartSearchBox.BorderSizePixel = 0
kartSearchBox.Font = ClassicSkin.FONT_BODY
kartSearchBox.TextSize = 15
kartSearchBox.PlaceholderText = "Search kart..."
kartSearchBox.PlaceholderColor3 = Color3.fromRGB(95, 105, 120)
kartSearchBox.TextColor3 = Color3.fromRGB(20, 24, 32)
kartSearchBox.ClearTextOnFocus = false
kartSearchBox.Text = ""
kartSearchBox.ZIndex = 13
kartSearchBox.Parent = kartFilterBar

local addonKartPill = ClassicSkin.makeGlassButton(
	kartFilterBar,
	"AddonKartFilterPill",
	"Add-Ons",
	UDim2.fromScale(0.69, 0.12),
	UDim2.fromScale(0.07, 0.76),
	trackConn
)
addonKartPill.TextScaled = true
local addonKartPillLimit = Instance.new("UITextSizeConstraint")
addonKartPillLimit.MaxTextSize = 13
addonKartPillLimit.Parent = addonKartPill
local onAddonKartPill: () -> () = function() end
trackConn(addonKartPill.Activated:Connect(function()
	onAddonKartPill()
end))

local kartConfirmBtn = ClassicSkin.makeGlassButton(
	kartFilterBar,
	"KartConfirmBtn",
	"Continue",
	UDim2.fromScale(0.76, 0.05),
	UDim2.fromScale(0.22, 0.90),
	trackConn
)

local kartGridScroll = Instance.new("ScrollingFrame")
kartGridScroll.Name = "KartGridScroll"
kartGridScroll.Position = UDim2.new(0.02, 0, 0.16, 24)
kartGridScroll.Size = UDim2.new(0.96, 0, 0.8, -24)
kartGridScroll.BackgroundTransparency = 1
kartGridScroll.BorderSizePixel = 0
kartGridScroll.ScrollBarThickness = 6
kartGridScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
kartGridScroll.CanvasSize = UDim2.fromScale(0, 0)
kartGridScroll.ZIndex = 12
kartGridScroll.Parent = kartBox

local kartGridLayout = Instance.new("UIGridLayout")
kartGridLayout.CellSize = UDim2.fromOffset(78, 78)
kartGridLayout.CellPadding = UDim2.fromOffset(10, 8)
kartGridLayout.SortOrder = Enum.SortOrder.LayoutOrder
kartGridLayout.Parent = kartGridScroll

-- Online kart select (timer bar below) has less height: smaller tiles keep one full row tappable.
setKartOnlineLayout = function(online: boolean)
	kartGridLayout.CellSize = if online then UDim2.fromOffset(54, 54) else UDim2.fromOffset(78, 78)
	kartGridLayout.CellPadding = if online then UDim2.fromOffset(8, 6) else UDim2.fromOffset(10, 8)
end

local kartTileStrokes: { [string]: UIStroke } = {}
local kartTileButtons: { [string]: TextButton } = {}

local function refreshHighlightedKartUI(kartId: string)
	highlightedKartId = kartId
	local stats = KartTuning.computeKartStatBars(kartId)
	highlightedKartLabel.Text = stats.name
	statFills.mass.Size = UDim2.fromScale(math.clamp(stats.massBar / 100.0, 0.02, 1.0), 1)
	statFills.speed.Size = UDim2.fromScale(math.clamp(stats.speedBar / 100.0, 0.02, 1.0), 1)
	statFills.accel.Size = UDim2.fromScale(math.clamp(stats.accelBar / 100.0, 0.02, 1.0), 1)
	statFills.nitro.Size = UDim2.fromScale(math.clamp(stats.nitroBar / 100.0, 0.02, 1.0), 1)
	statValueLabels.mass.Text = string.format("%.1f kg", stats.massKg)
	statValueLabels.speed.Text = string.format("%.2f m/s", stats.maxSpeedMps)
	statValueLabels.accel.Text = string.format("%.2f", stats.accelEff)
	statValueLabels.nitro.Text = string.format("%.2fx", stats.nitroConsumption)
	for id, stroke in pairs(kartTileStrokes) do
		stroke.Color = if id == kartId then Color3.fromRGB(255, 130, 30) else Color3.fromRGB(160, 175, 195)
		stroke.Thickness = if id == kartId then 3 else 1
	end
	if menuState.screen == "KART" then
		backdrop.setKart(kartId)
	end
end

local function refreshKartGridFilter()
	classSpinner.setText(KartSelectMath.CLASS_LABELS[activeClassFilter] or "All")
	local filtered = KartSelectMath.filterKarts(CatalogData.karts, activeClassFilter, kartSearchQuery, addonKartsOnly)
	local allowed: { [string]: boolean } = {}
	for _, entry in ipairs(filtered) do
		allowed[entry.id] = true
	end
	for id, btn in pairs(kartTileButtons) do
		btn.Visible = allowed[id] == true
	end
	if not allowed[highlightedKartId] and #filtered > 0 then
		refreshHighlightedKartUI(filtered[1].id)
	end
end

-- Online lobbies confirm the kart with the server and continue to the track vote (network_karts.stkgui).
local function confirmKart(kartId: string)
	if AddonClient.isAddonId(kartId) then
		-- Stream the add-on kart in on the server (and for every client) before it is chosen.
		local ok = AddonClient.prepare(kartId)
		if not ok then
			return
		end
	end
	if menuState.onlineSelection and onlineFlow ~= nil then
		onlineFlow.confirmKart(kartId)
	else
		MenuFlow.selectKart(menuState, kartId)
		renderScreen()
	end
end

local function makeKartTile(kart: CatalogData.KartEntry, idx: number)
	local card = Instance.new("TextButton")
	card.Name = "KartTile_" .. kart.id
	card:SetAttribute("OpenKartAddon", (kart :: any).addon == true)
	card.LayoutOrder = idx
	card.BackgroundColor3 = Color3.fromRGB(240, 244, 250)
	card.BackgroundTransparency = 0.85
	card.BorderSizePixel = 0
	card.Text = ""
	card.ZIndex = 13
	card.Parent = kartGridScroll

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(160, 175, 195)
	stroke.Thickness = 1
	stroke.Parent = card

	local ico = Instance.new("ImageLabel")
	ico.BackgroundTransparency = 1
	ico.Position = UDim2.fromOffset(5, 5)
	ico.Size = UDim2.new(1, -10, 1, -10)
	ico.Image = kart.iconId
	ico.ScaleType = Enum.ScaleType.Fit
	ico.ZIndex = 14
	ico.Parent = card

	kartTileButtons[kart.id] = card
	kartTileStrokes[kart.id] = stroke

	trackConn(card.Activated:Connect(function()
		if highlightedKartId == kart.id then
			confirmKart(kart.id)
		else
			refreshHighlightedKartUI(kart.id)
		end
	end))
end
for idx, kart in ipairs(CatalogData.karts) do
	makeKartTile(kart, idx)
end

-- Installed add-ons appear in / vanish from the select screens as AddonRegistry changes (install, uninstall,
-- the server streaming a Model in): cards and tiles are created or destroyed, never rebuilt wholesale.
local function syncAddonEntries()
	local nextOrder = 500
	local seenTracks: { [string]: boolean } = {}
	for _, track in ipairs(CatalogData.tracks) do
		-- A track streamed for an online race is registered without being installed; it gets no card.
		if (track :: any).addon == true and AddonClient.get().installed[track.id] == true then
			seenTracks[track.id] = true
			local existingCard: TextButton? = trackCards[track.id]
			if existingCard == nil then
				nextOrder += 1
				addTrackCard(track, nextOrder)
			end
		end
	end
	for id, card in pairs(trackCards) do
		if card:GetAttribute("OpenKartAddon") == true and not seenTracks[id] then
			card:Destroy()
			trackCards[id] = nil
		end
	end
	local seenKarts: { [string]: boolean } = {}
	for _, kart in ipairs(CatalogData.karts) do
		if (kart :: any).addon == true then
			seenKarts[kart.id] = true
			local existingTile: TextButton? = kartTileButtons[kart.id]
			if existingTile == nil then
				nextOrder += 1
				makeKartTile(kart, nextOrder)
			end
		end
	end
	for id, btn in pairs(kartTileButtons) do
		if btn:GetAttribute("OpenKartAddon") == true and not seenKarts[id] then
			btn:Destroy()
			kartTileButtons[id] = nil
			kartTileStrokes[id] = nil
			if highlightedKartId == id then
				highlightedKartId = menuState.config.kartId
			end
		end
	end
	refreshTrackGrid()
	refreshKartGridFilter()
end
AddonRegistry.onChanged(syncAddonEntries)
AddonClient.onChanged(syncAddonEntries) -- installing a track that is already streamed changes no registration
task.spawn(AddonClient.refresh, false) -- installed add-ons join the select screens without opening the browser

local randomTile = Instance.new("TextButton")
randomTile.Name = "KartRandomBtn"
randomTile.LayoutOrder = 999
randomTile.BackgroundColor3 = Color3.fromRGB(240, 244, 250)
randomTile.BackgroundTransparency = 0.85
randomTile.BorderSizePixel = 0
randomTile.Text = ""
randomTile.ZIndex = 13
randomTile.Parent = kartGridScroll
local randStroke = Instance.new("UIStroke")
randStroke.Color = Color3.fromRGB(160, 175, 195)
randStroke.Thickness = 1
randStroke.Parent = randomTile
local randIco = Instance.new("ImageLabel")
randIco.BackgroundTransparency = 1
randIco.Position = UDim2.fromOffset(5, 5)
randIco.Size = UDim2.new(1, -10, 1, -10)
ClassicSkin.setMenuIcon(randIco, "RandomKart")
randIco.ScaleType = Enum.ScaleType.Fit
randIco.ZIndex = 14
randIco.Parent = randomTile

trackConn(randomTile.Activated:Connect(function()
	randomPickCounter += 1
	local filtered = KartSelectMath.filterKarts(CatalogData.karts, activeClassFilter, kartSearchQuery, addonKartsOnly)
	local picked = KartSelectMath.pickRandomKartId(filtered, math.floor(os.clock() * 1000) + randomPickCounter)
	if picked ~= nil then
		refreshHighlightedKartUI(picked)
	end
end))
onAddonKartPill = function()
	addonKartsOnly = not addonKartsOnly
	ClassicSkin.setButtonSelected(addonKartPill, addonKartsOnly)
	refreshKartGridFilter()
end
onClassStep = function(step)
	activeClassFilter = KartSelectMath.stepClassFilter(activeClassFilter, step)
	refreshKartGridFilter()
end
trackConn(kartSearchBox:GetPropertyChangedSignal("Text"):Connect(function()
	kartSearchQuery = kartSearchBox.Text
	refreshKartGridFilter()
end))
trackConn(kartConfirmBtn.Activated:Connect(function()
	confirmKart(highlightedKartId)
end))

refreshKartGridFilter()
refreshHighlightedKartUI(highlightedKartId)

-- Populate track_info.stkgui (Left 68% spinners, Right 30% screenshot + author + 64x64 green_check Start Race)
summaryLabel = Instance.new("TextLabel")
summaryLabel.BackgroundTransparency = 1
summaryLabel.Position = UDim2.fromOffset(24, 20)
summaryLabel.Size = UDim2.new(1, -48, 0, 32)
summaryLabel.Font = ClassicSkin.FONT_BODY
summaryLabel.TextScaled = true -- shrinks to the card on phones
summaryLabel.TextXAlignment = Enum.TextXAlignment.Left
summaryLabel.TextColor3 = ClassicSkin.COLOR_TEXT_EMPHASIS
summaryLabel.ZIndex = 12
summaryLabel.Parent = configCard
local summaryTextLimit = Instance.new("UITextSizeConstraint")
summaryTextLimit.MaxTextSize = 16
summaryTextLimit.Parent = summaryLabel

-- track_info.stkgui spinner row: glass spinner on the left, label on the right
local function makeSpinnerRow(
	name: string,
	label: string,
	y: number,
	onStep: (number) -> ()
): (Frame, SkinWidgets.Spinner)
	local row = Instance.new("Frame")
	row.Name = name
	row.BackgroundTransparency = 1
	row.Position = UDim2.new(0, 24, y, 0)
	row.Size = UDim2.new(1, -48, 0, 40)
	row.ZIndex = 11
	row.Parent = configCard

	local spinner = SkinWidgets.makeSpinner(
		row,
		name .. "Spinner",
		UDim2.fromOffset(0, 0),
		UDim2.fromOffset(170, 40),
		false,
		trackConn,
		onStep
	)

	local lbl = Instance.new("TextLabel")
	lbl.BackgroundTransparency = 1
	lbl.Position = UDim2.fromOffset(186, 0)
	lbl.Size = UDim2.new(1, -186, 1, 0)
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextSize = 18
	lbl.TextWrapped = true
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	lbl.Text = label
	lbl.ZIndex = 12
	lbl:SetAttribute("OpenKartSkinRole", "BodyText")
	lbl:SetAttribute("OpenKartBaseTextSize", 18)
	lbl.Parent = row
	return row, spinner
end

local lapsRow, lapsWidget = makeSpinnerRow("LapsRow", "Number of laps", 0.22, function(delta)
	MenuFlow.setConfig(menuState, { laps = menuState.config.laps + delta })
	renderScreen()
end)
lapsSpinner = lapsWidget
lapsRowFrame = lapsRow

local aiRow, aiWidget = makeSpinnerRow("AiRow", "Number of AI karts", 0.42, function(delta)
	MenuFlow.setConfig(menuState, { aiCount = menuState.config.aiCount + delta })
	renderScreen()
end)
aiRowFrame = aiRow
aiSpinner = aiWidget

local revRowLbl = Instance.new("TextLabel")
revRowLbl.BackgroundTransparency = 1
revRowLbl.Position = UDim2.new(0, 210, 0.62, 0)
revRowLbl.Size = UDim2.new(1, -234, 0, 40)
revRowLbl.Font = ClassicSkin.FONT_BODY
revRowLbl.TextSize = 18
revRowLbl.TextXAlignment = Enum.TextXAlignment.Left
revRowLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
revRowLbl.Text = "Drive in reverse"
revRowLbl.ZIndex = 12
revRowLbl:SetAttribute("OpenKartSkinRole", "BodyText")
revRowLbl:SetAttribute("OpenKartBaseTextSize", 18)
revRowLbl.Parent = configCard
reverseRowLabel = revRowLbl

reverseToggleBtn = ClassicSkin.makeGlassButton(
	configCard,
	"ReverseToggleBtn",
	"Off",
	UDim2.new(0, 24, 0.62, 0),
	UDim2.fromOffset(170, 40),
	trackConn
)
trackConn(reverseToggleBtn.Activated:Connect(function()
	MenuFlow.setConfig(menuState, { reverse = not menuState.config.reverse })
	renderScreen()
end))

ghostPicker = GhostPickerPanel.create(configCard, trackConn, function(slots)
	MenuFlow.setConfig(menuState, { ghostSlots = slots })
	renderScreen()
end)

arenaLimitBtn = ClassicSkin.makeGlassButton(
	configCard,
	"ArenaLimitBtn",
	"",
	UDim2.new(0, 24, 0.62, 0),
	UDim2.fromOffset(170, 40),
	trackConn
)
arenaLimitBtn.Visible = false
trackConn(arenaLimitBtn.Activated:Connect(function()
	MenuFlow.cycleArenaLimit(menuState)
	renderScreen()
end))
arenaOptionBtn = ClassicSkin.makeGlassButton(
	configCard,
	"ArenaOptionBtn",
	"",
	UDim2.new(0, 210, 0.62, 0),
	UDim2.fromOffset(170, 40),
	trackConn
)
arenaOptionBtn.Visible = false
trackConn(arenaOptionBtn.Activated:Connect(function()
	if menuState.config.raceType == "SOCCER" or menuState.config.raceType == "CAPTURE_THE_FLAG" then
		MenuFlow.cycleArenaTeam(menuState)
	else
		MenuFlow.toggleBattleType(menuState)
	end
	renderScreen()
end))

local previewCard =
	ClassicSkin.makeGlassBox(configRightCol, "TrackPreviewCard", UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.38), 9)
trackPreview = Instance.new("ImageLabel")
trackPreview.Name = "TrackScreenshot"
trackPreview.Position = UDim2.fromOffset(8, 8)
trackPreview.Size = UDim2.new(1, -16, 1, -16)
trackPreview.BackgroundTransparency = 1
trackPreview.BorderSizePixel = 0
trackPreview.Image = ""
trackPreview.ScaleType = Enum.ScaleType.Fit
trackPreview.ZIndex = 10
trackPreview.Parent = previewCard

local infoBox =
	ClassicSkin.makeGlassBox(configRightCol, "InfoBox", UDim2.fromScale(0, 0.40), UDim2.fromScale(1, 0.37), 9)
authorLbl = Instance.new("TextLabel")
authorLbl.BackgroundTransparency = 1
authorLbl.Position = UDim2.fromScale(0.06, 0.10)
authorLbl.Size = UDim2.fromScale(0.88, 0.80)
authorLbl.Font = ClassicSkin.FONT_BODY
authorLbl.TextSize = 17
authorLbl.TextWrapped = true
authorLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
authorLbl:SetAttribute("OpenKartSkinRole", "BodyText")
authorLbl:SetAttribute("OpenKartBaseTextSize", 17)
authorLbl.Text = ""
authorLbl.ZIndex = 12
authorLbl.Parent = infoBox

local startRaceBtn = Instance.new("TextButton")
startRaceBtn.Name = "StartRaceBtn"
startRaceBtn.Position = UDim2.fromScale(0.15, 0.79)
startRaceBtn.Size = UDim2.fromScale(0.70, 0.20)
startRaceBtn.BackgroundTransparency = 1
startRaceBtn.BorderSizePixel = 0
startRaceBtn.Text = ""
startRaceBtn.ZIndex = 12
startRaceBtn.Parent = configRightCol

local startCheckIco = Instance.new("ImageLabel")
startCheckIco.BackgroundTransparency = 1
startCheckIco.AnchorPoint = Vector2.new(0.5, 0)
startCheckIco.Position = UDim2.fromScale(0.5, 0)
startCheckIco.Size = UDim2.fromScale(1, 0.66)
ClassicSkin.setMenuIcon(startCheckIco, "GreenCheck")
startCheckIco.ScaleType = Enum.ScaleType.Fit
startCheckIco.ZIndex = 13
startCheckIco.Parent = startRaceBtn

local startLbl = Instance.new("TextLabel")
startLbl.BackgroundTransparency = 1
startLbl.Position = UDim2.fromScale(0, 0.68)
startLbl.Size = UDim2.fromScale(1, 0.30)
startLbl.Font = ClassicSkin.FONT_BODY
startLbl.TextScaled = true
startLbl.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
startLbl.TextStrokeTransparency = 0.3
startLbl.Text = "Start Race"
startLbl.ZIndex = 13
startLbl.Parent = startRaceBtn

trackConn(startRaceBtn.Activated:Connect(function()
	MenuFlow.startRace(menuState)
	renderScreen()
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local cmd = if remotes then remotes:FindFirstChild("SessionCommand") else nil
	if cmd and cmd:IsA("RemoteEvent") then
		cmd:FireServer("START_RACE", menuState.config)
	end
end))

startTutorial = function()
	local config = MenuFlow.startTutorial(menuState)
	renderScreen()
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local cmd = if remotes then remotes:FindFirstChild("SessionCommand") else nil
	if cmd and cmd:IsA("RemoteEvent") then
		cmd:FireServer("START_RACE", config)
	end
end

ClientSessionState.subscribe(function(session)
	if session.phase == "RACING" then
		MenuFlow.onRaceLoaded(menuState)
	elseif session.phase == "LOBBY" then
		-- a snapshot-driven kart select / track vote must not be yanked back to the lobby room
		if not menuState.onlineSelection then
			MenuFlow.openLobby(menuState)
		end
	elseif session.phase == "MENU" and (menuState.screen == "RACING" or menuState.screen == "LOADING") then
		local pending = ClientSessionState.consumePendingMenuScreen()
		if pending == "MODE" then
			MenuFlow.selectPlayMode(menuState, menuState.config.playMode)
		else
			MenuFlow.returnToMenu(menuState)
		end
	end
	renderScreen()
end)

local function applyActiveMenuTheme(s: SettingsSchema.UserSettings)
	local fontScale = SettingsSchema.getFontSizeScale(s.ui.fontSize)
	local pal = ClassicSkin.applyTheme(gui, s.ui.skin, s.ui.skinVariant, fontScale)
	backdrop.setSkin(s.ui.skin)
	backdrop.setTint(pal.backdropTint)
	if menuState.screen == "OPTIONS" then
		optionsPanel.refresh()
	elseif menuState.screen == "RANKINGS" then
		rankingsPanel.refresh(false)
	end
end

ClientSettingsState.subscribe(applyActiveMenuTheme)
ClientSettingsState.loadFromServerAsync()

if RunService:IsStudio() then
	trackConn(localPlayer:GetAttributeChangedSignal("OpenKartDebugMenuScreen"):Connect(function()
		local req = localPlayer:GetAttribute("OpenKartDebugMenuScreen")
		if req == "OPTIONS" then
			MenuFlow.openOptions(menuState)
			renderScreen()
		elseif req == "MENU" then
			menuState.screen = "MENU"
			renderScreen()
		elseif req == "MODE" then
			MenuFlow.selectPlayMode(menuState, "SINGLEPLAYER")
			renderScreen()
		elseif req == "KART" then
			menuState.screen = "KART"
			renderScreen()
		elseif
			req == "ONLINE_HUB"
			or req == "SERVER_LIST"
			or req == "CREATE_SERVER"
			or req == "LOBBY"
			or req == "ONLINE_TRACKS"
		then
			menuState.config.playMode = "ONLINE"
			menuState.screen = req :: MenuFlow.Screen
			renderScreen()
		end
	end))
end

renderScreen()

if game:GetService("RunService"):IsStudio() then
	local navHook = Instance.new("BindableFunction")
	navHook.Name = "StudioKartSelectHook"
	navHook.OnInvoke = function(classFilter: any, kartId: any)
		MenuFlow.selectPlayMode(menuState, "SINGLEPLAYER")
		MenuFlow.selectRaceType(menuState, "NORMAL_RACE")
		MenuFlow.selectTrack(menuState, menuState.config.trackId)
		if classFilter == "all" or classFilter == "light" or classFilter == "medium" or classFilter == "heavy" then
			activeClassFilter = classFilter
		end
		kartSearchQuery = ""
		kartSearchBox.Text = ""
		renderScreen()
		refreshKartGridFilter()
		if type(kartId) == "string" and #kartId > 0 then
			refreshHighlightedKartUI(kartId)
		end
		return menuState.screen, activeClassFilter, highlightedKartId
	end
	navHook.Parent = gui
end
