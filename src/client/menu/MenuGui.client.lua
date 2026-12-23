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
local ClassicSkin = require("./ClassicSkin")
local ClientRankingState = require("../ClientRankingState")
local ClientSessionState = require("../ClientSessionState")
local ClientSettingsState = require("../ClientSettingsState")
local KartSelectPanel = require("./KartSelectPanel")
local OnlineFlow = require("./online/OnlineFlow")
local MenuBackdrop = require("./MenuBackdrop")
local MenuFlow = require(Shared.menu.MenuFlow)
local MenuIcons = require(Shared.menu.MenuIcons)
local HelpContent = require(Shared.menu.HelpContent)
local OptionsPanel = require("./OptionsPanel")
local RankingEngine = require(Shared.ranking.RankingEngine)
local AchievementsPanel = require("./AchievementsPanel")
local RankingsPanel = require("./RankingsPanel")
local HighscoresPanel = require("./HighscoresPanel")
local NewsTicker = require("./NewsTicker")
local ProfilePanel = require("./ProfilePanel")
local RaceSetupPanel = require("./RaceSetupPanel")
local TrackSelectPanel = require("./TrackSelectPanel")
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
subtitle.Position = UDim2.fromScale(0.02, 0.16)
subtitle.Size = UDim2.fromScale(0.45, 0.30)
subtitle.Font = ClassicSkin.FONT_BODY
subtitle.TextSize = 14
subtitle.TextTruncate = Enum.TextTruncate.AtEnd
subtitle.TextXAlignment = Enum.TextXAlignment.Left
subtitle.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
subtitle.Text = "Unofficial SuperTuxKart 1.5 Port (GPLv3-or-later)"
subtitle.ZIndex = 10
subtitle:SetAttribute("OpenKartSkinRole", "BodyText")
subtitle:SetAttribute("OpenKartBaseTextSize", 14)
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

-- Screens 3-5: TRACK SELECT, KART SELECT and RACE SETUP are built by their own modules below
local trackScreen = makeScreenFrame("Screen_TRACK")
local trackHeader = makeHeader(trackScreen, "All Tracks")
local kartScreen = makeScreenFrame("Screen_KART")
makeHeader(kartScreen, "Choose a Kart")
local configScreen = makeScreenFrame("Screen_CONFIG")
local configHeader = makeHeader(configScreen, "Track")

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
local profileScreen = makeScreenFrame("Screen_PROFILE")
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
	PROFILE = profileScreen,
	LOADING = loadingScreen,
	OPTIONS = optionsScreen,
	ABOUT = aboutScreen,
	RANKINGS = rankingsScreen,
	HIGHSCORES = highscoresScreen,
	ACHIEVEMENTS = achievementsScreen,
	ADDONS = addonsScreen,
	HELP = helpScreen,
}

local trackPanel: TrackSelectPanel.Handle? = nil
local kartPanel: KartSelectPanel.Handle? = nil
local raceSetupPanel: RaceSetupPanel.Handle? = nil
local profilePanel: ProfilePanel.Handle? = nil
local updateModeGridLayout: () -> () = function() end
local difficultyCells: { [string]: SkinWidgets.IconCell } = {}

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
		local panel = kartPanel
		backdrop.setKart(if panel ~= nil then panel.highlighted() else menuState.config.kartId)
		local bottom = if panel ~= nil then panel.viewportBottom() else 0.53
		backdrop.setViewportRect(UDim2.fromScale(0.05, 0.09), UDim2.fromScale(0.42, bottom - 0.09))
		backdrop.setActive(true, true)
	else
		backdrop.setActive(true, false)
	end

	for name, frame in pairs(screens) do
		frame.Visible = (not isRacing) and (name == menuState.screen)
	end

	local cfg = menuState.config
	if trackPanel ~= nil and menuState.screen == "TRACK" then
		trackPanel.refresh(cfg)
	end
	if raceSetupPanel ~= nil then
		raceSetupPanel.refresh(menuState.screen == "CONFIG" and not isRacing)
	end
	if profilePanel ~= nil and menuState.screen == "PROFILE" then
		profilePanel.refresh()
	end
	if menuState.screen == "MODE" then
		updateModeGridLayout()
	end
	for id, cell in difficultyCells do
		cell.setSelected(cfg.difficulty == id)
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
makeMainTopCard("OnlineBtn", "Online", "MenuOnline", 2, function()
	if onlineFlow ~= nil then
		onlineFlow.openHub()
	end
end)
-- main_menu.stkgui:L16-L18: Add-Ons is a square tile of the top row.
makeMainTopCard("AddonsBtn", "Add-Ons", "MenuAddons", 3, function()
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

NewsTicker.create(bottomBar, UDim2.fromScale(0.02, 0.48), UDim2.fromScale(0.45, 0.40), trackConn, function()
	return gui.Enabled and menuState.screen == "MENU"
end, function()
	return responsive.info().scale
end, function()
	if onlineFlow ~= nil then
		onlineFlow.openHub()
	end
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
makeBackButton(profileScreen, goBack)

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
		uiScale = function()
			return responsive.info().scale
		end,
	},
	frames = {
		hub = onlineHubScreen,
		serverList = serverListScreen,
		create = createServerScreen,
		lobby = lobbyScreen,
		tracks = onlineTracksScreen,
		kart = kartScreen,
	},
	render = renderScreen,
	goBack = goBack,
	setKartOnlineLayout = function(online: boolean)
		if kartPanel ~= nil then
			kartPanel.setOnline(online)
		end
	end,
})

-- race_setup.stkgui:L9-L19: the difficulty ribbon, the chosen one on a soft glow
local diffs: { { id: MenuFlow.Difficulty, label: string, icon: string } } = {
	{ id = "novice", label = "Novice", icon = "DifficultyEasy" },
	{ id = "intermediate", label = "Intermediate", icon = "DifficultyMedium" },
	{ id = "expert", label = "Expert", icon = "DifficultyHard" },
	{ id = "best", label = "SuperTux", icon = "DifficultyBest" },
}
for index, d in diffs do
	local cell = SkinWidgets.makeIconCell(diffBox, "Diff_" .. d.id, d.icon, d.label, 0.24)
	cell.button.Position = UDim2.fromScale(0.11 + (index - 1) * 0.2, 0.09)
	cell.button.Size = UDim2.fromScale(0.18, 0.84)
	difficultyCells[d.id] = cell
	trackConn(cell.button.Activated:Connect(function()
		MenuFlow.setConfig(menuState, { difficulty = d.id })
		renderScreen()
	end))
end

-- race_setup.stkgui:L31-L35: every singleplayer game mode in a centred grid that never clips sideways
local modeGrid = Instance.new("ScrollingFrame")
modeGrid.Name = "ModeGrid"
modeGrid.Size = UDim2.fromScale(1, 1)
modeGrid.BackgroundTransparency = 1
modeGrid.BorderSizePixel = 0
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
modeLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
modeLayout.VerticalAlignment = Enum.VerticalAlignment.Center
modeLayout.SortOrder = Enum.SortOrder.LayoutOrder
modeLayout.Parent = modeGrid

local modeCount = 0
local function addMode(name: string, title: string, iconKey: string, choose: () -> ())
	modeCount += 1
	local cell = SkinWidgets.makeIconCell(modeGrid, name, iconKey, title, 0.26)
	cell.button.LayoutOrder = modeCount
	trackConn(cell.button.Activated:Connect(function()
		choose()
		renderScreen()
	end))
end
local function addRaceType(name: string, title: string, iconKey: string, raceType: MenuFlow.RaceType)
	if #MenuFlow.tracksFor(raceType) > 0 then
		addMode(name, title, iconKey, function()
			MenuFlow.selectRaceType(menuState, raceType)
		end)
	end
end
addRaceType("NormalRaceBtn", "Normal Race", "ModeNormal", "NORMAL_RACE")
addRaceType("TimeTrialBtn", "Time Trial", "ModeTimeTrial", "TIME_TRIAL")
-- Follow the Leader / Easter Egg Hunt / Grand Prix (race_setup_screen.cpp:L110, L133; Grand Prix uses the gold cup).
addRaceType("FollowLeaderBtn", "Follow the Leader", "ModeFTL", "FOLLOW_THE_LEADER")
addRaceType("EggHuntBtn", "Easter Egg Hunt", "ModeEaster", "EASTER_EGG_HUNT")
addMode("GrandPrixBtn", "Grand Prix", "ModeGP", function()
	MenuFlow.selectGrandPrixMode(menuState)
end)
addRaceType("SoccerBtn", "Soccer", "ModeSoccer", "SOCCER")
addRaceType("BattleBtn", "3 Strikes Battle", "Mode3Strikes", "THREE_STRIKES")
addRaceType("FreeForAllBtn", "Free For All", "ModeWeapons", "FREE_FOR_ALL")
addRaceType("CaptureFlagBtn", "Capture The Flag", "ModeWeapons", "CAPTURE_THE_FLAG")

updateModeGridLayout = function()
	local abs = modeGrid.AbsoluteSize
	local scale = math.max(responsive.info().scale, 0.01)
	local w = if abs.X > 0 then abs.X / scale else 920
	local h = if abs.Y > 0 then abs.Y / scale else 320
	local layout = ResponsiveMath.computeModeGridLayout(w, h, modeCount)
	modeLayout.CellSize = UDim2.fromOffset(layout.cellW, layout.cellH)
	modeLayout.CellPadding = UDim2.fromOffset(layout.padX, layout.padY)
	modeLayout.FillDirectionMaxCells = layout.cols
	modeLayout.VerticalAlignment = if layout.scrollVertical
		then Enum.VerticalAlignment.Top
		else Enum.VerticalAlignment.Center
	modeGrid.ScrollingEnabled = layout.scrollVertical
end
trackConn(modeGrid:GetPropertyChangedSignal("AbsoluteSize"):Connect(updateModeGridLayout))
updateModeGridLayout()

local function uiScale(): number
	return responsive.info().scale
end

trackPanel = TrackSelectPanel.create({
	screen = trackScreen,
	header = trackHeader,
	trackConn = trackConn,
	enforceMinTarget = enforceMinTarget,
	uiScale = uiScale,
	onTrack = function(trackId)
		if menuState.screen == "TRACK" then -- not when the player went back while an add-on was loading
			MenuFlow.selectTrack(menuState, trackId)
			renderScreen()
		end
	end,
	onCup = function(cupId)
		MenuFlow.selectGrandPrixCup(menuState, cupId)
		renderScreen()
	end,
})

-- Online lobbies confirm the kart with the server and continue to the track vote (network_karts.stkgui).
local function chooseKart(kartId: string)
	if AddonClient.isAddonId(kartId) and not AddonClient.prepare(kartId) then
		return -- could not be streamed in on the server
	end
	if menuState.screen ~= "KART" then
		return
	end
	if menuState.onlineSelection and onlineFlow ~= nil then
		onlineFlow.confirmKart(kartId)
	else
		MenuFlow.selectKart(menuState, kartId)
		renderScreen()
	end
end
kartPanel = KartSelectPanel.create({
	screen = kartScreen,
	trackConn = trackConn,
	enforceMinTarget = enforceMinTarget,
	uiScale = uiScale,
	initialKart = menuState.config.kartId,
	onPreview = function(kartId)
		if menuState.screen == "KART" then
			backdrop.setKart(kartId)
		end
	end,
	onChoose = chooseKart,
})

-- Installed add-ons appear in and vanish from the select screens as AddonRegistry changes (install, uninstall, the
-- server streaming a Model in).
local function syncAddonEntries()
	if trackPanel ~= nil and kartPanel ~= nil then
		trackPanel.syncAddons()
		kartPanel.syncAddons()
	end
end
syncAddonEntries()
AddonRegistry.onChanged(syncAddonEntries)
AddonClient.onChanged(syncAddonEntries) -- installing a track that is already streamed changes no registration
task.spawn(AddonClient.refresh, false) -- installed add-ons join the select screens without opening the browser

local function sendStart(config: MenuFlow.SessionConfig)
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local cmd = if remotes then remotes:FindFirstChild("SessionCommand") else nil
	if cmd and cmd:IsA("RemoteEvent") then
		cmd:FireServer("START_RACE", config)
	end
end
raceSetupPanel = RaceSetupPanel.create({
	screen = configScreen,
	header = configHeader,
	trackConn = trackConn,
	enforceMinTarget = enforceMinTarget,
	menuState = menuState,
	onChanged = renderScreen,
	onStart = function()
		MenuFlow.startRace(menuState)
		renderScreen()
		sendStart(menuState.config)
	end,
})

startTutorial = function()
	local config = MenuFlow.startTutorial(menuState)
	renderScreen()
	sendStart(config)
end

profilePanel = ProfilePanel.create({
	screen = profileScreen,
	trackConn = trackConn,
	enforceMinTarget = enforceMinTarget,
	makeHeader = makeHeader,
	deviceClass = function()
		return responsive.info().class
	end,
	onOk = goBack,
})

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
			MenuFlow.openRaceSetup(menuState)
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
			MenuFlow.openRaceSetup(menuState)
			renderScreen()
		elseif req == "TRACK" then
			MenuFlow.openRaceSetup(menuState)
			MenuFlow.selectRaceType(menuState, menuState.config.raceType)
			renderScreen()
		elseif req == "CONFIG" then
			MenuFlow.selectTrack(menuState, menuState.config.trackId)
			renderScreen()
		elseif req == "KART" then
			MenuFlow.selectPlayMode(menuState, "SINGLEPLAYER")
			renderScreen()
		elseif
			req == "ONLINE_HUB"
			or req == "SERVER_LIST"
			or req == "CREATE_SERVER"
			or req == "LOBBY"
			or req == "ONLINE_TRACKS"
			or req == "PROFILE"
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
		local panel = kartPanel
		if panel == nil then
			return menuState.screen, "", ""
		end
		if classFilter == "all" or classFilter == "light" or classFilter == "medium" or classFilter == "heavy" then
			panel.setClass(classFilter)
		end
		renderScreen()
		if type(kartId) == "string" and #kartId > 0 then
			panel.highlight(kartId)
		end
		return menuState.screen, panel.getClass(), panel.highlighted()
	end
	navHook.Parent = gui
end
