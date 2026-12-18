--!strict
-- src/client/menu/RacePausedDialog.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/dialogs/race_paused_dialog.cpp:L67-L442 and
-- data/gui/dialogs/{race_paused_dialog,online/network_ingame_dialog}.stkgui (STK 1.5)
-- Faithful STK 1.5 in-race pause dialog (omitting chat box and emoji picker).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./ClassicSkin")
local ClientSessionState = require("../ClientSessionState")
local ClientSettingsState = require("../ClientSettingsState")
local HelpPanel = require("./HelpPanel")
local HudState = require("../HudState")
local MenuIcons = require(Shared.menu.MenuIcons)
local OptionsPanel = require("./OptionsPanel")
local PauseMenuState = require(Shared.menu.PauseMenuState)
local ResponsiveUI = require("../ui/ResponsiveUI")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SfxCatalog = require(Shared.audio.SfxCatalog)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local VRKeyboard = require("../vr/VRKeyboard")
local VRSession = require("../vr/VRSession")
local VRSettingsPanel = require("./VRSettingsPanel")

export type Callbacks = {
	onExitRace: () -> (),
	onBackToLobby: () -> (),
	onSetupNewRace: () -> (),
	onRestartRace: () -> (),
}

export type DialogHandle = {
	gui: ScreenGui,
	toggle: () -> (),
	open: (inLobbyOverride: boolean?) -> (),
	forceClose: () -> (),
	isOpen: () -> boolean,
	destroy: () -> (),
}

type ButtonRefs = {
	spec: PauseMenuState.PauseButtonSpec,
	btn: TextButton,
	halo: ImageLabel,
	icon: ImageLabel,
	label: TextLabel,
}

local RacePausedDialog = {}

function RacePausedDialog.create(callbacks: Callbacks): DialogHandle
	local localPlayer = Players.LocalPlayer
	local playerGui = localPlayer:WaitForChild("PlayerGui") :: PlayerGui

	-- Dimmer is non-interactive art (full-bleed layer); the modal and its buttons live on the
	-- safe-area layer so notches and the top bar never cover them.
	local dimGui = ResponsiveUI.createBackdropGui("OpenKartPauseDimGui", 29)
	dimGui.Enabled = false
	dimGui.Parent = playerGui
	local gui = ResponsiveUI.createContentGui("OpenKartPauseGui", 30)
	gui.Enabled = false
	gui.Parent = playerGui

	local connections: { RBXScriptConnection } = {}
	local function trackConn(conn: RBXScriptConnection)
		table.insert(connections, conn)
	end

	local state = PauseMenuState.create(ClientSessionState.get().inLobbySession)

	-- UI sound ("plopp") respecting UI volume and master mute
	local uiSound = Instance.new("Sound")
	uiSound.Name = "PauseUiPlopp"
	local ploppEntry = SfxCatalog.get("plopp")
	if ploppEntry then
		uiSound.SoundId = ploppEntry.assetId
	end
	uiSound.Parent = SoundService

	local function playUiPlopp()
		if uiSound.SoundId == "" then
			return
		end
		local audio = ClientSettingsState.get().audio
		if audio.masterMuted or audio.uiVolume <= 0 then
			return
		end
		uiSound.Volume = audio.uiVolume * 0.65
		uiSound:Play()
	end

	-- Full-screen dim backdrop (stkskin.xml:L260 dialog_background a=120/255)
	local dimFrame = Instance.new("Frame")
	dimFrame.Name = "DimFrame"
	dimFrame.Size = UDim2.fromScale(1, 1)
	dimFrame.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
	dimFrame.BackgroundTransparency = 0.53
	dimFrame.BorderSizePixel = 0
	dimFrame.Active = false
	dimFrame.Parent = dimGui

	-- Input sink: invisible, modal, covers the safe area so nothing underneath gets the tap.
	local backdropBtn = Instance.new("TextButton")
	backdropBtn.Name = "BackdropBtn"
	backdropBtn.Size = UDim2.fromScale(1, 1)
	backdropBtn.BackgroundTransparency = 1
	backdropBtn.BorderSizePixel = 0
	backdropBtn.Text = ""
	backdropBtn.AutoButtonColor = false
	backdropBtn.Active = true
	backdropBtn.Modal = true
	backdropBtn.ZIndex = 1
	backdropBtn.Parent = gui

	-- Centered dark translucent modal (world.cpp:L1529 -> 0.8f x 0.6f)
	local modalPanel = Instance.new("Frame")
	modalPanel.Name = "ModalPanel"
	modalPanel.AnchorPoint = Vector2.new(0.5, 0.5)
	modalPanel.Position = UDim2.fromScale(0.5, 0.5)
	modalPanel.Size = UDim2.fromScale(0.80, 0.60)
	modalPanel.BackgroundColor3 = Color3.fromRGB(40, 40, 42)
	modalPanel.BackgroundTransparency = 0.14
	modalPanel.BorderSizePixel = 0
	modalPanel.Active = true
	modalPanel.ZIndex = 10
	modalPanel.Parent = gui

	local modalSizeLimit = Instance.new("UISizeConstraint")
	modalSizeLimit.MinSize = Vector2.new(320, 220)
	modalSizeLimit.MaxSize = Vector2.new(960, 480)
	modalSizeLimit.Parent = modalPanel

	local modalCorner = Instance.new("UICorner")
	modalCorner.CornerRadius = UDim.new(0, 10)
	modalCorner.Parent = modalPanel

	local modalStroke = Instance.new("UIStroke")
	modalStroke.Name = "OuterBorder"
	modalStroke.Color = Color3.fromRGB(165, 165, 172)
	modalStroke.Thickness = 1.5
	modalStroke.Transparency = 0.25
	modalStroke.Parent = modalPanel

	local insetBorder = Instance.new("Frame")
	insetBorder.Name = "InsetBorder"
	insetBorder.Position = UDim2.fromOffset(3, 3)
	insetBorder.Size = UDim2.new(1, -6, 1, -6)
	insetBorder.BackgroundTransparency = 1
	insetBorder.ZIndex = 10
	insetBorder.Parent = modalPanel

	local insetCorner = Instance.new("UICorner")
	insetCorner.CornerRadius = UDim.new(0, 8)
	insetCorner.Parent = insetBorder

	local insetStroke = Instance.new("UIStroke")
	insetStroke.Color = Color3.fromRGB(22, 22, 24)
	insetStroke.Thickness = 1
	insetStroke.Transparency = 0.35
	insetStroke.Parent = insetBorder

	-- Top row (centered Back to Race)
	local topRibbon = Instance.new("Frame")
	topRibbon.Name = "TopRibbon"
	topRibbon.Position = UDim2.fromScale(0.04, 0.10)
	topRibbon.Size = UDim2.fromScale(0.92, 0.36)
	topRibbon.BackgroundTransparency = 1
	topRibbon.ZIndex = 11
	topRibbon.Parent = modalPanel

	-- Bottom row (evenly spaced horizontal ribbon)
	local choiceRibbon = Instance.new("Frame")
	choiceRibbon.Name = "ChoiceRibbon"
	choiceRibbon.Position = UDim2.fromScale(0.04, 0.54)
	choiceRibbon.Size = UDim2.fromScale(0.92, 0.38)
	choiceRibbon.BackgroundTransparency = 1
	choiceRibbon.ZIndex = 11
	choiceRibbon.Parent = modalPanel

	-- Sub-panel safe-area root (Options / Help overlays)
	local subPanelRoot = Instance.new("Frame")
	subPanelRoot.Name = "SubPanelRoot"
	subPanelRoot.BackgroundTransparency = 1
	subPanelRoot.BorderSizePixel = 0
	subPanelRoot.Visible = false
	subPanelRoot.ZIndex = 15
	subPanelRoot.Parent = gui

	-- Engine applies the safe-area inset to `gui`; this adds the clamped UIScale and live resize.
	local subPanelBinding = ResponsiveUI.bindScaledRoot(subPanelRoot, gui, nil)

	local subBg = Instance.new("Frame")
	subBg.Name = "SubPanelBackdrop"
	subBg.Size = UDim2.fromScale(1, 1)
	subBg.BackgroundColor3 = Color3.fromRGB(16, 20, 28)
	subBg.BackgroundTransparency = 0.18
	subBg.BorderSizePixel = 0
	subBg.Active = true
	subBg.ZIndex = 15
	subBg.Parent = subPanelRoot

	local function makeSubOverlay(name: string, headerText: string, backName: string): (Frame, ImageButton)
		local overlay = Instance.new("Frame")
		overlay.Name = name
		overlay.Size = UDim2.fromScale(1, 1)
		overlay.BackgroundTransparency = 1
		overlay.Visible = false
		overlay.ZIndex = 16
		overlay.Parent = subPanelRoot

		local header = Instance.new("TextLabel")
		header.Name = "Header"
		header.BackgroundTransparency = 1
		header.Position = UDim2.fromScale(0.10, 0.01)
		header.Size = UDim2.fromScale(0.80, 0.08)
		header.TextScaled = true
		header.TextXAlignment = Enum.TextXAlignment.Center
		header.Text = headerText
		header.ZIndex = 18
		ClassicSkin.applyHeaderGradient(header)
		header.Parent = overlay

		local backBtn = Instance.new("ImageButton")
		backBtn.Name = backName
		backBtn.Position = UDim2.fromScale(0.01, 0.01)
		backBtn.Size = UDim2.fromScale(0.09, 0.09)
		backBtn.SizeConstraint = Enum.SizeConstraint.RelativeYY
		backBtn.BackgroundTransparency = 1
		backBtn.BorderSizePixel = 0
		ClassicSkin.setMenuIcon(backBtn, "Back")
		backBtn.ScaleType = Enum.ScaleType.Fit
		backBtn.ZIndex = 19
		backBtn.Parent = overlay

		return overlay, backBtn
	end

	local optionsOverlay, optionsBackBtn = makeSubOverlay("OptionsOverlay", "OpenKart Options", "SubPanelBackBtn")
	local optionsPanel = OptionsPanel.create(optionsOverlay, trackConn)

	local helpOverlay, helpBackBtn = makeSubOverlay("HelpOverlay", "OpenKart Help", "HelpBackBtn")
	local helpPanel = HelpPanel.create(helpOverlay, trackConn)

	-- VR: the full VR settings screen and the in-world keyboard for chat, without leaving the race (stk-vr-1.5
	-- reaches its VR settings from the pause menu). Neither touches the music.
	local vrOverlay, vrBackBtn = makeSubOverlay("VrOverlay", "VR Settings", "VrBackBtn")
	local vrScroll = Instance.new("ScrollingFrame")
	vrScroll.Name = "VrScroll"
	vrScroll.Position = UDim2.fromScale(0.02, 0.11)
	vrScroll.Size = UDim2.fromScale(0.96, 0.87)
	vrScroll.CanvasSize = UDim2.fromOffset(0, 0)
	vrScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	vrScroll.ScrollingDirection = Enum.ScrollingDirection.Y
	vrScroll.ScrollBarThickness = 8
	vrScroll.BackgroundTransparency = 1
	vrScroll.BorderSizePixel = 0
	vrScroll.ZIndex = 17
	vrScroll.Parent = vrOverlay
	local vrPanel: VRSettingsPanel.Panel? = nil
	local vrOpen = false

	local vrBar = Instance.new("Frame")
	vrBar.Name = "VrBar"
	vrBar.AnchorPoint = Vector2.new(0.5, 0)
	vrBar.Position = UDim2.fromScale(0.5, 0.82)
	vrBar.Size = UDim2.fromOffset(340, 40)
	vrBar.BackgroundTransparency = 1
	vrBar.Visible = false
	vrBar.ZIndex = 20
	vrBar.Parent = gui
	local vrSettingsBtn = ClassicSkin.makeGlassButton(
		vrBar,
		"VrSettingsBtn",
		"VR Settings",
		UDim2.fromOffset(0, 0),
		UDim2.fromOffset(200, 40),
		trackConn
	)
	local vrChatBtn = ClassicSkin.makeGlassButton(
		vrBar,
		"VrChatBtn",
		"Chat",
		UDim2.fromOffset(212, 0),
		UDim2.fromOffset(128, 40),
		trackConn
	)

	local buttonRefs: { [string]: ButtonRefs } = {}
	local buttonConns: { RBXScriptConnection } = {}
	local builtLobbyMode: string? = nil

	local function clearBuiltButtons()
		for _, c in ipairs(buttonConns) do
			c:Disconnect()
		end
		table.clear(buttonConns)
		table.clear(buttonRefs)
		for _, child in ipairs(topRibbon:GetChildren()) do
			child:Destroy()
		end
		for _, child in ipairs(choiceRibbon:GetChildren()) do
			child:Destroy()
		end
	end

	local function refreshFocusVisuals()
		local settings = ClientSettingsState.get()
		local skin = settings.ui.skin :: SettingsSchema.SkinName
		local isCartoon = (skin :: string) == "Cartoon"
		local bodyFont = if isCartoon then Enum.Font.Cartoon else Enum.Font.Ubuntu

		if isCartoon then
			modalPanel.BackgroundColor3 = Color3.fromRGB(30, 32, 38)
			modalPanel.BackgroundTransparency = 0.10
			modalCorner.CornerRadius = UDim.new(0, 14)
			modalStroke.Color = Color3.fromRGB(16, 16, 20)
			modalStroke.Thickness = 3.5
			modalStroke.Transparency = 0
			insetBorder.Visible = false
		else
			modalPanel.BackgroundColor3 = Color3.fromRGB(40, 40, 42)
			modalPanel.BackgroundTransparency = 0.14
			modalCorner.CornerRadius = UDim.new(0, 10)
			modalStroke.Color = Color3.fromRGB(165, 165, 172)
			modalStroke.Thickness = 1.5
			modalStroke.Transparency = 0.25
			insetBorder.Visible = true
		end

		for id, ref in pairs(buttonRefs) do
			local focused = (state.view == "PAUSE") and (state.focusedId == id)
			ref.halo.Visible = focused
			ref.icon.Image = SkinIconResolver.getMenuIcon(ref.spec.iconKey, skin :: any)
			ref.label.Font = bodyFont
			ref.label.TextColor3 = if focused then Color3.fromRGB(255, 255, 255) else Color3.fromRGB(228, 232, 238)
			ref.label.TextStrokeTransparency = if focused then 0.35 else 0.65
		end
	end

	local applyView: () -> ()

	local function runEffect(effect: string)
		if effect == "RESUME" then
			applyView()
			HudState.setPaused(false)
		elseif effect == "OPEN_OPTIONS" then
			optionsPanel.refresh()
			applyView()
		elseif effect == "OPEN_HELP" then
			helpPanel.refresh()
			applyView()
		elseif effect == "RETURN_TO_PAUSE" then
			applyView()
		elseif effect == "EXIT_TO_MENU" then
			applyView()
			HudState.setPaused(false)
			callbacks.onExitRace()
		elseif effect == "BACK_TO_LOBBY" then
			applyView()
			HudState.setPaused(false)
			callbacks.onBackToLobby()
		elseif effect == "SETUP_NEW_RACE" then
			applyView()
			HudState.setPaused(false)
			callbacks.onSetupNewRace()
		elseif effect == "RESTART_RACE" then
			applyView()
			HudState.setPaused(false)
			callbacks.onRestartRace()
		end
	end

	local function createIconCard(
		parent: Instance,
		spec: PauseMenuState.PauseButtonSpec,
		pos: UDim2,
		size: UDim2,
		anchor: Vector2
	)
		local btn = Instance.new("TextButton")
		btn.Name = "PauseBtn_" .. spec.id
		btn.AnchorPoint = anchor
		btn.Position = pos
		btn.Size = size
		btn.BackgroundTransparency = 1
		btn.BorderSizePixel = 0
		btn.Text = ""
		btn.AutoButtonColor = false
		btn.ZIndex = 12
		btn.Parent = parent

		-- STK soft white radial halo behind the bottom edge of the icon & label (skin.cpp:L1644-L1658)
		local halo = Instance.new("ImageLabel")
		halo.Name = "FocusHalo"
		halo.BackgroundTransparency = 1
		halo.AnchorPoint = Vector2.new(0.5, 0.5)
		halo.Position = UDim2.fromScale(0.5, 0.72)
		halo.Size = UDim2.fromScale(0.90, 0.44)
		halo.Image = MenuIcons.SkinGlassIconFocusHalo
		halo.ImageColor3 = Color3.fromRGB(255, 255, 255)
		halo.ImageTransparency = 0.08
		halo.ScaleType = Enum.ScaleType.Stretch
		halo.Visible = false
		halo.ZIndex = 11
		halo.Parent = btn

		local icon = Instance.new("ImageLabel")
		icon.Name = "Icon"
		icon.BackgroundTransparency = 1
		icon.AnchorPoint = Vector2.new(0.5, 0)
		icon.Position = UDim2.fromScale(0.5, 0.02)
		icon.Size = UDim2.fromScale(0.84, 0.66)
		icon.ScaleType = Enum.ScaleType.Fit
		icon.ZIndex = 13
		icon.Parent = btn

		local label = Instance.new("TextLabel")
		label.Name = "Label"
		label.BackgroundTransparency = 1
		label.Position = UDim2.fromScale(0.04, 0.72)
		label.Size = UDim2.fromScale(0.92, 0.26)
		label.Font = Enum.Font.Ubuntu
		label.TextScaled = true
		label.TextWrapped = true
		label.TextColor3 = Color3.fromRGB(240, 242, 246)
		label.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
		label.TextStrokeTransparency = 0.65
		label.Text = spec.label
		label.ZIndex = 14
		label.Parent = btn

		local textLimit = Instance.new("UITextSizeConstraint")
		textLimit.MaxTextSize = 20
		textLimit.MinTextSize = 11
		textLimit.Parent = label

		buttonRefs[spec.id] = {
			spec = spec,
			btn = btn,
			halo = halo,
			icon = icon,
			label = label,
		}

		table.insert(
			buttonConns,
			btn.MouseEnter:Connect(function()
				if state.view == "PAUSE" and state.focusedId ~= spec.id then
					PauseMenuState.setFocus(state, spec.id)
					refreshFocusVisuals()
				end
			end)
		)
		table.insert(
			buttonConns,
			btn.Activated:Connect(function()
				if state.view == "PAUSE" then
					playUiPlopp()
					local effect = PauseMenuState.activate(state, spec.id)
					runEffect(effect)
				end
			end)
		)
	end

	local function rebuildButtonsIfNeeded()
		local tutorial = ClientSessionState.get().config.tutorial == true
		local isHost = if state.inLobbySession then ClientSessionState.isLocalHost() else nil
		local mode = tostring(state.inLobbySession) .. ":" .. tostring(tutorial) .. ":" .. tostring(isHost)
		if builtLobbyMode == mode then
			return
		end
		builtLobbyMode = mode
		clearBuiltButtons()

		local specs = PauseMenuState.getButtons(state.inLobbySession, tutorial, isHost)
		local bottomSpecs: { PauseMenuState.PauseButtonSpec } = {}
		for _, spec in ipairs(specs) do
			if spec.row == "TOP" then
				createIconCard(
					topRibbon,
					spec,
					UDim2.fromScale(0.5, 0.5),
					UDim2.fromScale(0.32, 0.96),
					Vector2.new(0.5, 0.5)
				)
			else
				table.insert(bottomSpecs, spec)
			end
		end

		local count = math.max(1, #bottomSpecs)
		local slotWidth = 1.0 / count
		for idx, spec in ipairs(bottomSpecs) do
			createIconCard(
				choiceRibbon,
				spec,
				UDim2.fromScale((idx - 1) * slotWidth, 0.02),
				UDim2.fromScale(slotWidth, 0.96),
				Vector2.new(0, 0)
			)
		end
	end

	applyView = function()
		local open = PauseMenuState.isOpen(state)
		gui.Enabled = open
		dimGui.Enabled = open
		if not open then
			vrOpen = false
			VRKeyboard.close()
			vrBar.Visible = false
			vrOverlay.Visible = false
			modalPanel.Visible = false
			subPanelRoot.Visible = false
			optionsOverlay.Visible = false
			helpOverlay.Visible = false
			return
		end

		rebuildButtonsIfNeeded()
		modalPanel.Visible = (state.view == "PAUSE")
		subPanelRoot.Visible = (state.view == "OPTIONS" or state.view == "HELP")
		optionsOverlay.Visible = (state.view == "OPTIONS")
		helpOverlay.Visible = (state.view == "HELP")
		vrOpen = vrOpen and state.view == "PAUSE"
		vrOverlay.Visible = vrOpen
		vrBar.Visible = state.view == "PAUSE" and not vrOpen and VRSession.isActive()
		if vrOpen then
			modalPanel.Visible = false
			subPanelRoot.Visible = true
		end
		refreshFocusVisuals()
	end

	trackConn(backdropBtn.Activated:Connect(function()
		if state.view == "PAUSE" then
			playUiPlopp()
			runEffect(PauseMenuState.back(state))
		end
	end))

	local function showVrSettings(show: boolean)
		if state.view ~= "PAUSE" then
			return
		end
		vrOpen = show
		if show then
			local panel = vrPanel or VRSettingsPanel.create(vrScroll, trackConn)
			vrPanel = panel
			panel.refresh()
		end
		applyView()
	end
	trackConn(vrSettingsBtn.Activated:Connect(function()
		playUiPlopp()
		showVrSettings(true)
	end))
	trackConn(vrBackBtn.Activated:Connect(function()
		playUiPlopp()
		showVrSettings(false)
	end))
	trackConn(vrChatBtn.Activated:Connect(function()
		playUiPlopp()
		VRKeyboard.openChat()
	end))

	trackConn(optionsBackBtn.Activated:Connect(function()
		if state.view == "OPTIONS" then
			playUiPlopp()
			runEffect(PauseMenuState.back(state))
		end
	end))

	trackConn(helpBackBtn.Activated:Connect(function()
		if state.view == "HELP" then
			playUiPlopp()
			runEffect(PauseMenuState.back(state))
		end
	end))

	trackConn(UserInputService.InputBegan:Connect(function(inputObj: InputObject, _gameProcessed: boolean)
		if not PauseMenuState.isOpen(state) then
			return
		end
		if UserInputService:GetFocusedTextBox() ~= nil then
			return
		end

		local kc = inputObj.KeyCode
		if vrOpen then
			if kc == Enum.KeyCode.ButtonB or kc == Enum.KeyCode.Backspace then
				playUiPlopp()
				showVrSettings(false)
			end
			return
		end
		if kc == Enum.KeyCode.ButtonB or kc == Enum.KeyCode.Backspace then
			playUiPlopp()
			runEffect(PauseMenuState.back(state))
			return
		end

		if state.view ~= "PAUSE" then
			return
		end

		if kc == Enum.KeyCode.Up or kc == Enum.KeyCode.W or kc == Enum.KeyCode.DPadUp then
			PauseMenuState.moveFocus(state, "UP")
			playUiPlopp()
			refreshFocusVisuals()
		elseif kc == Enum.KeyCode.Down or kc == Enum.KeyCode.S or kc == Enum.KeyCode.DPadDown then
			PauseMenuState.moveFocus(state, "DOWN")
			playUiPlopp()
			refreshFocusVisuals()
		elseif kc == Enum.KeyCode.Left or kc == Enum.KeyCode.A or kc == Enum.KeyCode.DPadLeft then
			PauseMenuState.moveFocus(state, "LEFT")
			playUiPlopp()
			refreshFocusVisuals()
		elseif kc == Enum.KeyCode.Right or kc == Enum.KeyCode.D or kc == Enum.KeyCode.DPadRight then
			PauseMenuState.moveFocus(state, "RIGHT")
			playUiPlopp()
			refreshFocusVisuals()
		elseif kc == Enum.KeyCode.Return or kc == Enum.KeyCode.Space or kc == Enum.KeyCode.ButtonA then
			playUiPlopp()
			runEffect(PauseMenuState.activate(state, state.focusedId))
		end
	end))

	local unsubSession = ClientSessionState.subscribe(function()
		if PauseMenuState.isOpen(state) then
			rebuildButtonsIfNeeded()
			refreshFocusVisuals()
		end
	end)

	local unsubSettings = ClientSettingsState.subscribe(function(s: SettingsSchema.UserSettings)
		local fontScale = SettingsSchema.getFontSizeScale(s.ui.fontSize)
		ClassicSkin.applyTheme(subPanelRoot, s.ui.skin, s.ui.skinVariant, fontScale)
		if PauseMenuState.isOpen(state) then
			optionsPanel.refresh()
			helpPanel.refresh()
			refreshFocusVisuals()
		end
	end)

	local function open(inLobbyOverride: boolean?)
		local isLobby = if inLobbyOverride ~= nil then inLobbyOverride else ClientSessionState.get().inLobbySession
		PauseMenuState.open(state, isLobby)
		playUiPlopp()
		applyView()
		HudState.setPaused(true)
	end

	local function toggle()
		local isLobby = ClientSessionState.get().inLobbySession
		local effect = PauseMenuState.toggle(state, isLobby)
		playUiPlopp()
		if effect == "NONE" then
			applyView()
			HudState.setPaused(true)
		else
			runEffect(effect)
		end
	end

	local function forceClose()
		local wasOpen = PauseMenuState.isOpen(state)
		PauseMenuState.onLifecycleReset(state)
		applyView()
		if wasOpen or HudState.get().isPaused then
			HudState.setPaused(false)
		end
	end

	if RunService:IsStudio() then
		local hook = Instance.new("BindableFunction")
		hook.Name = "StudioPauseHook"
		hook.OnInvoke = function(op: string, arg: any): any
			if op == "toggle" then
				toggle()
			elseif op == "open" then
				open(nil)
			elseif op == "open_lobby_preview" then
				open(true)
			elseif op == "activate" and type(arg) == "string" then
				local effect = PauseMenuState.activate(state, arg :: PauseMenuState.PauseActionId)
				runEffect(effect)
				return effect
			elseif op == "back" then
				local effect = PauseMenuState.back(state)
				runEffect(effect)
				return effect
			elseif op == "vr_settings" then
				showVrSettings(arg == true)
			elseif op == "force_close" then
				forceClose()
			end
			return {
				view = state.view,
				inLobbySession = state.inLobbySession,
				focusedId = state.focusedId,
				guiEnabled = gui.Enabled,
				isPaused = HudState.get().isPaused,
			}
		end
		hook.Parent = gui
	end

	return {
		gui = gui,
		toggle = toggle,
		open = open,
		forceClose = forceClose,
		isOpen = function()
			return PauseMenuState.isOpen(state)
		end,
		destroy = function()
			unsubSession()
			unsubSettings()
			clearBuiltButtons()
			for _, conn in ipairs(connections) do
				conn:Disconnect()
			end
			table.clear(connections)
			optionsPanel.destroy()
			helpPanel.destroy()
			if vrPanel ~= nil then
				vrPanel.destroy()
			end
			uiSound:Destroy()
			subPanelBinding.destroy()
			dimGui:Destroy()
			gui:Destroy()
		end,
	}
end

return RacePausedDialog
