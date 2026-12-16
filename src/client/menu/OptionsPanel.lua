--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported from data/gui/screens/options/options_{video,audio,ui,input}.stkgui, options_screen_video.cpp,
-- data/gui/dialogs/custom_video_settings.stkgui & options_screen_ui.cpp (STK 1.5).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./ClassicSkin")
local ClientSettingsState = require("../ClientSettingsState")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinWidgets = require("./SkinWidgets")
local TouchControls = require("../TouchControls")
local VRSession = require("../vr/VRSession")

export type Panel = {
	root: Frame,
	refresh: () -> (),
	destroy: () -> (),
}

local OptionsPanel = {}

local function makeRowLabel(parent: Instance, text: string, y: number, x: number?, role: string?): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.BackgroundTransparency = 1
	lbl.Position = UDim2.fromOffset(x or 18, y)
	lbl.Size = UDim2.fromOffset(236, 34)
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextSize = 15
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	lbl.Text = text
	lbl.ZIndex = 12
	lbl:SetAttribute("OpenKartSkinRole", role or "BodyText")
	lbl:SetAttribute("OpenKartBaseTextSize", 15)
	lbl.Parent = parent
	return lbl
end

local function stepInList<T>(list: { T }, current: T, step: number): T
	local index = table.find(list, current) or 1
	return list[(index - 1 + step) % #list + 1]
end

-- One settings row: control on the left, its label filling the rest (options_video.stkgui:L45-L55)
local CONTROL_WIDTH = 220
local ROW_HEIGHT = 40

local function makePage(parent: Instance, name: string): ScrollingFrame
	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = name
	scroll.Size = UDim2.fromScale(1, 1)
	scroll.CanvasSize = UDim2.fromOffset(0, 0)
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.ScrollBarThickness = 6
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ZIndex = 10
	scroll.Parent = parent
	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 6)
	layout.Parent = scroll
	return scroll
end

local function makeRow(page: Instance, order: number, height: number?): Frame
	local row = Instance.new("Frame")
	row.Name = "Row" .. order
	row.LayoutOrder = order
	row.Size = UDim2.new(1, -10, 0, height or ROW_HEIGHT)
	row.BackgroundTransparency = 1
	row.BorderSizePixel = 0
	row.ZIndex = 10
	row.Parent = page
	return row
end

local function makeControlLabel(row: Instance, text: string, x: number): TextLabel
	local label = makeRowLabel(row, text, 0, x)
	label.Size = UDim2.new(1, -x, 1, 0)
	label.TextWrapped = true
	return label
end

function OptionsPanel.create(parent: Instance, trackConn: (RBXScriptConnection) -> ()): Panel
	-- options_*.stkgui:L8-L31 -> 20% left vertical-tabs, 2% spacer, 78% right box
	local root = Instance.new("Frame")
	root.Name = "OptionsPanel"
	root.Position = UDim2.fromScale(0.02, 0.11)
	root.Size = UDim2.fromScale(0.96, 0.86)
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.ZIndex = 8
	root.Parent = parent

	local tabCol = Instance.new("Frame")
	tabCol.Name = "TabBar"
	tabCol.Position = UDim2.fromScale(0, 0)
	tabCol.Size = UDim2.fromScale(0.20, 1)
	tabCol.BackgroundTransparency = 1
	tabCol.ZIndex = 10
	tabCol.Parent = root
	local tabLayout = Instance.new("UIListLayout")
	tabLayout.SortOrder = Enum.SortOrder.LayoutOrder
	tabLayout.Padding = UDim.new(0, 8)
	tabLayout.Parent = tabCol

	local contentBox =
		ClassicSkin.makeGlassBox(root, "ContentBox", UDim2.fromScale(0.22, 0), UDim2.fromScale(0.78, 1), 9)

	local tabs = {
		{ id = "video", label = "Graphics", icon = "OptionsVideo" },
		{ id = "audio", label = "Audio", icon = "OptionsAudio" },
		{ id = "ui", label = "Interface", icon = "OptionsUi" },
		{ id = "input", label = "Controls", icon = "OptionsInput" },
		{ id = "vr", label = "VR", icon = "OptionsInput" },
	}
	local activeTab = "video"
	local tabButtons: { [string]: TextButton } = {}
	local tabBgs: { [string]: ImageLabel } = {}
	local pages: { [string]: Frame } = {}

	for idx, t in ipairs(tabs) do
		local btn = Instance.new("TextButton")
		btn.Name = "Tab_" .. t.id
		btn.LayoutOrder = idx
		btn.Size = UDim2.fromScale(1, 0.88 / #tabs) -- 0.22 each with four tabs
		btn.BackgroundTransparency = 1
		btn.BorderSizePixel = 0
		btn.Text = ""
		btn.ZIndex = 12
		btn.Parent = tabCol
		local maxHeight = Instance.new("UISizeConstraint")
		maxHeight.MaxSize = Vector2.new(math.huge, 66)
		maxHeight.Parent = btn

		local bg = Instance.new("ImageLabel")
		bg.Size = UDim2.fromScale(1, 1)
		bg.BackgroundTransparency = 1
		ClassicSkin.applyChrome(bg, "tabVert", 66)
		bg.ZIndex = 11
		bg.Parent = btn

		local ico = Instance.new("ImageLabel")
		ico.BackgroundTransparency = 1
		ico.AnchorPoint = Vector2.new(0, 0.5)
		ico.Position = UDim2.new(0, 10, 0.5, 0)
		ico.Size = UDim2.fromScale(0.6, 0.6)
		ico.SizeConstraint = Enum.SizeConstraint.RelativeYY
		ClassicSkin.setMenuIcon(ico, t.icon)
		ico.ZIndex = 13
		ico.Parent = btn

		local tabLbl = Instance.new("TextLabel")
		tabLbl.Name = "TabText"
		tabLbl.BackgroundTransparency = 1
		tabLbl.Position = UDim2.new(0, 50, 0.2, 0)
		tabLbl.Size = UDim2.new(1, -70, 0.6, 0) -- clear of the slanted right edge of the tab art
		tabLbl.Font = ClassicSkin.FONT_BODY
		tabLbl.TextScaled = true -- phone-width tabs shrink the caption instead of cutting it
		tabLbl.TextXAlignment = Enum.TextXAlignment.Left
		tabLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		tabLbl.Text = t.label
		tabLbl.ZIndex = 13
		tabLbl.Parent = btn
		local tabTextLimit = Instance.new("UITextSizeConstraint")
		tabTextLimit.MaxTextSize = 16
		tabTextLimit.Parent = tabLbl

		local page = Instance.new("Frame")
		page.Name = "Page_" .. t.id
		page.Position = UDim2.fromOffset(14, 14)
		page.Size = UDim2.new(1, -28, 1, -28)
		page.BackgroundTransparency = 1
		page.BorderSizePixel = 0
		page.Visible = (t.id == activeTab)
		page.ZIndex = 10
		page.Parent = contentBox

		tabButtons[t.id] = btn
		tabBgs[t.id] = bg
		pages[t.id] = page
	end

	-- 1) Graphics page (options_video.stkgui + custom_video_settings.stkgui)
	local videoPage = makePage(pages.video, "VideoScroll")

	local lastPresetLevel = SettingsSchema.DEFAULT_GFX_LEVEL
	local levelRow = makeRow(videoPage, 1)
	local gfxGauge = SkinWidgets.makeSpinner(
		levelRow,
		"GfxLevel",
		UDim2.fromOffset(8, 2),
		UDim2.fromOffset(CONTROL_WIDTH, 36),
		true,
		trackConn,
		function(step)
			ClientSettingsState.update(function(s)
				local level = s.graphics.gfxLevel
				-- From "Custom" an arrow starts from the last level shown
				local base = if level == SettingsSchema.GFX_LEVEL_CUSTOM then lastPresetLevel else level
				s.graphics = SettingsSchema.applyGfxLevel(s.graphics, base + step)
			end)
		end
	)
	makeControlLabel(levelRow, "Graphical Effects Level", CONTROL_WIDTH + 24)

	-- STK shows these lines as the gauge's tooltip (options_screen_video.cpp:L505-L556)
	local summaryRow = makeRow(videoPage, 2, 80)
	local summaryColumns: { TextLabel } = {}
	for column = 1, 2 do
		local label = makeRowLabel(summaryRow, "", 0, 18, "EmphasisText")
		label.Name = "GfxSummary" .. column
		label.Position = UDim2.new((column - 1) * 0.5, if column == 1 then 18 else 4, 0, 0)
		label.Size = UDim2.new(0.5, -22, 1, 0)
		label.TextSize = 13
		label:SetAttribute("OpenKartBaseTextSize", 13)
		label.TextYAlignment = Enum.TextYAlignment.Top
		label.TextTruncate = Enum.TextTruncate.AtEnd
		summaryColumns[column] = label
	end

	local customRow = makeRow(videoPage, 3)
	local advancedShown = false
	local customBtn = ClassicSkin.makeGlassButton(
		customRow,
		"CustomSettingsBtn",
		"Custom settings...",
		UDim2.fromOffset(8, 2),
		UDim2.fromOffset(CONTROL_WIDTH, 36),
		trackConn
	)

	local advanced = Instance.new("Frame")
	advanced.Name = "AdvancedSettings"
	advanced.LayoutOrder = 4
	advanced.Size = UDim2.new(1, -10, 0, 0)
	advanced.AutomaticSize = Enum.AutomaticSize.Y
	advanced.BackgroundTransparency = 1
	advanced.BorderSizePixel = 0
	advanced.Visible = false
	advanced.ZIndex = 10
	advanced.Parent = videoPage
	local advancedLayout = Instance.new("UIListLayout")
	advancedLayout.SortOrder = Enum.SortOrder.LayoutOrder
	advancedLayout.Padding = UDim.new(0, 6)
	advancedLayout.Parent = advanced

	type CheckEntry = { field: string, label: string, gated: boolean }
	local gfxChecks: { { CheckEntry } } = {
		{ { field = "dynamicLights", label = "Advanced pipeline (lights, etc.)", gated = false } },
		{
			{ field = "lightScatter", label = "Light Scattering", gated = true },
			{ field = "glow", label = "Glow (Outlines)", gated = true },
		},
		{
			{ field = "ibl", label = "Image-based lighting", gated = true },
			{ field = "lightShaft", label = "Light shaft (God rays)", gated = true },
		},
		{
			{ field = "bloom", label = "Bloom", gated = true },
			{ field = "depthOfField", label = "Depth of field", gated = true },
		},
		{
			{ field = "kartHighlight", label = "Kart outline highlight", gated = false },
			{ field = "kartAnimations", label = "Kart animations", gated = false },
		},
	}
	local checkboxes: { [string]: { box: SkinWidgets.Checkbox, label: TextLabel, gated: boolean } } = {}
	for rowIndex, cells in gfxChecks do
		local row = makeRow(advanced, rowIndex, 36)
		for column, entry in cells do
			local cell = Instance.new("Frame")
			cell.Name = "Cell_" .. entry.field
			cell.Position = UDim2.fromScale((column - 1) * 0.5, 0)
			cell.Size = UDim2.fromScale(if #cells == 1 then 1 else 0.5, 1)
			cell.BackgroundTransparency = 1
			cell.ZIndex = 10
			cell.Parent = row
			local box = SkinWidgets.makeCheckbox(
				cell,
				"Chk_" .. entry.field,
				UDim2.fromOffset(18, 3),
				30,
				trackConn,
				function()
					ClientSettingsState.update(function(s)
						local graphics = s.graphics :: any
						graphics[entry.field] = not graphics[entry.field]
					end)
				end
			)
			local label = makeControlLabel(cell, entry.label, 56)
			checkboxes[entry.field] = { box = box, label = label, gated = entry.gated }
		end
	end

	local gfxSpinners: { { field: string, label: string, max: number, gated: boolean } } = {
		{ field = "shadows", label = "Shadows", max = 4, gated = true },
		{ field = "particles", label = "Particle effects", max = 2, gated = false },
		{ field = "geometryDetail", label = "Geometry detail", max = 5, gated = false },
	}
	local gfxSpinnerWidgets: { [string]: SkinWidgets.Spinner } = {}
	for index, entry in gfxSpinners do
		local row = makeRow(advanced, #gfxChecks + index)
		gfxSpinnerWidgets[entry.field] = SkinWidgets.makeSpinner(
			row,
			"Gfx_" .. entry.field,
			UDim2.fromOffset(8, 2),
			UDim2.fromOffset(CONTROL_WIDTH, 36),
			true,
			trackConn,
			function(step)
				ClientSettingsState.update(function(s)
					local graphics = s.graphics :: any
					graphics[entry.field] = math.clamp(graphics[entry.field] + step, 0, entry.max)
				end)
			end
		)
		makeControlLabel(row, entry.label, CONTROL_WIDTH + 24)
	end

	-- OpenKart-only floating VR rear-view mirror (docs/divergences.md "Rear-view mirror"): VR page only; flat-screen
	-- players never get a mirror.
	local mirrorSpinners: { SkinWidgets.Spinner } = {}
	local function addMirrorSpinner(row: Frame, name: string)
		local spinner = SkinWidgets.makeSpinner(
			row,
			name,
			UDim2.fromOffset(8, 2),
			UDim2.fromOffset(CONTROL_WIDTH, 36),
			false,
			trackConn,
			function(step)
				ClientSettingsState.update(function(s)
					s.graphics.rearViewMirror =
						stepInList(SettingsSchema.REAR_VIEW_MIRROR_ORDER, s.graphics.rearViewMirror, step) :: any
				end)
			end
		)
		makeControlLabel(row, "Rear-View Mirror", CONTROL_WIDTH + 24)
		table.insert(mirrorSpinners, spinner)
	end

	local persistNote = makeRowLabel(makeRow(videoPage, 5, 28), "Persistence: Checking...", 0, 18, "EmphasisText")
	persistNote.Size = UDim2.new(1, -36, 1, 0)

	trackConn(customBtn.Activated:Connect(function()
		advancedShown = not advancedShown
		advanced.Visible = advancedShown
		ClassicSkin.setButtonText(customBtn, if advancedShown then "Hide custom settings" else "Custom settings...")
	end))

	-- 2) Audio page (options_audio.stkgui)
	local audioPage = makePage(pages.audio, "AudioScroll")
	local muteRow = makeRow(audioPage, 1)
	local muteCheck = SkinWidgets.makeCheckbox(
		muteRow,
		"MasterMuteBtn",
		UDim2.fromOffset(18, 4),
		32,
		trackConn,
		function()
			ClientSettingsState.update(function(s)
				s.audio.masterMuted = not s.audio.masterMuted
			end)
		end
	)
	makeControlLabel(muteRow, "Master Mute", 62)

	local function makeVolumeRow(order: number, label: string, name: string, field: string): SkinWidgets.Spinner
		local row = makeRow(audioPage, order)
		local spinner = SkinWidgets.makeSpinner(
			row,
			name,
			UDim2.fromOffset(8, 2),
			UDim2.fromOffset(CONTROL_WIDTH, 36),
			true,
			trackConn,
			function(step)
				ClientSettingsState.update(function(s)
					local audio = s.audio :: any
					audio[field] = math.clamp(audio[field] + step * 0.15, 0, 1)
				end)
			end
		)
		makeControlLabel(row, label, CONTROL_WIDTH + 24)
		return spinner
	end
	local musicGauge = makeVolumeRow(2, "Music Volume", "MusicVol", "musicVolume")
	local engineGauge = makeVolumeRow(3, "Engine Volume", "EngineVol", "engineVolume")
	local sfxGauge = makeVolumeRow(4, "SFX Volume", "SfxVol", "sfxVolume")
	local uiGauge = makeVolumeRow(5, "UI Volume", "UiVol", "uiVolume")

	-- 3) Interface page (options_ui.stkgui + options_screen_ui.cpp)
	local uiPage = makePage(pages.ui, "InterfaceScroll")
	local function makeUiSpinner(
		order: number,
		label: string,
		name: string,
		gauge: boolean,
		onStep: (number) -> ()
	): SkinWidgets.Spinner
		local row = makeRow(uiPage, order)
		local spinner = SkinWidgets.makeSpinner(
			row,
			name,
			UDim2.fromOffset(8, 2),
			UDim2.fromOffset(CONTROL_WIDTH + 40, 36),
			gauge,
			trackConn,
			onStep
		)
		makeControlLabel(row, label, CONTROL_WIDTH + 64)
		return spinner
	end
	local function makeUiCheck(order: number, label: string, name: string, onToggle: () -> ()): SkinWidgets.Checkbox
		local row = makeRow(uiPage, order)
		local box = SkinWidgets.makeCheckbox(row, name, UDim2.fromOffset(18, 4), 32, trackConn, onToggle)
		makeControlLabel(row, label, 62)
		return box
	end

	local skinSpinner = makeUiSpinner(1, "Skin", "Skin", false, function(step)
		ClientSettingsState.update(function(s)
			s.ui.skin = stepInList(SettingsSchema.SKIN_ORDER, s.ui.skin, step) :: any
		end)
	end)
	local variantSpinner = makeUiSpinner(2, "Skin variant", "SkinVariant", false, function(step)
		ClientSettingsState.update(function(s)
			s.ui.skinVariant = stepInList(SettingsSchema.SKIN_VARIANT_ORDER, s.ui.skinVariant, step) :: any
		end)
	end)
	local minimapSpinner = makeUiSpinner(3, "Minimap", "Minimap", false, function(step)
		ClientSettingsState.update(function(s)
			s.ui.minimapDisplay = (s.ui.minimapDisplay + step) % 4
		end)
	end)
	local fontGauge = makeUiSpinner(4, "Font size", "FontSize", true, function(step)
		ClientSettingsState.update(function(s)
			s.ui.fontSize = math.clamp(s.ui.fontSize + step, 1, 5)
		end)
	end)
	local fpsCheck = makeUiCheck(5, "Display FPS", "ShowFpsToggleBtn", function()
		ClientSettingsState.update(function(s)
			s.ui.showFps = not s.ui.showFps
		end)
	end)
	local otherPowCheck = makeUiCheck(6, "Show other karts' held powerups", "OtherPowerupsToggleBtn", function()
		ClientSettingsState.update(function(s)
			s.ui.showOtherPowerups = not s.ui.showOtherPowerups
		end)
	end)
	local camSpinner = makeUiSpinner(7, "Camera Preset", "CameraPreset", false, function(_step)
		ClientSettingsState.update(function(s)
			s.ui.cameraPreset = if s.ui.cameraPreset == "Standard" then "Drone" else "Standard"
		end)
	end)

	local fovGauge = makeUiSpinner(8, "Field of view", "Fov", true, function(step)
		ClientSettingsState.update(function(s)
			s.ui.fov = SettingsSchema.sanitizeFov(s.ui.fov + step * SettingsSchema.FOV_STEP)
		end)
	end)

	-- 5) VR page (OpenKart-only; docs/divergences.md "VR support")
	local vrPage = makePage(pages.vr, "VrScroll")
	local vrNote = makeRowLabel(makeRow(vrPage, 1, 44), "Applies while a VR headset is in use.", 0, 18, "EmphasisText")
	vrNote.Size = UDim2.new(1, -36, 0, 40)
	vrNote.TextWrapped = true
	local vrSteerRow = makeRow(vrPage, 2)
	local vrSteerSpinner = SkinWidgets.makeSpinner(
		vrSteerRow,
		"VrSteeringMode",
		UDim2.fromOffset(8, 2),
		UDim2.fromOffset(CONTROL_WIDTH + 40, 36),
		false,
		trackConn,
		function(step)
			ClientSettingsState.update(function(s)
				s.vr.steeringMode = stepInList(SettingsSchema.VR_STEERING_ORDER, s.vr.steeringMode, step) :: any
			end)
		end
	)
	makeControlLabel(vrSteerRow, "VR Steering Mode", CONTROL_WIDTH + 64)
	local vrHapticsRow = makeRow(vrPage, 3)
	local vrHapticsCheck = SkinWidgets.makeCheckbox(
		vrHapticsRow,
		"VrHapticsToggleBtn",
		UDim2.fromOffset(18, 4),
		32,
		trackConn,
		function()
			ClientSettingsState.update(function(s)
				s.vr.haptics = not s.vr.haptics
			end)
		end
	)
	makeControlLabel(vrHapticsRow, "VR Haptics", 62)
	local vrMotionRow = makeRow(vrPage, 4)
	local vrMotionCheck = SkinWidgets.makeCheckbox(
		vrMotionRow,
		"VrCameraMotionToggleBtn",
		UDim2.fromOffset(18, 4),
		32,
		trackConn,
		function()
			ClientSettingsState.update(function(s)
				s.vr.cameraMotion = not s.vr.cameraMotion
			end)
		end
	)
	makeControlLabel(vrMotionRow, "VR Camera Motion / Bumps (Off = clean 1:1 head tracking)", 62)
	addMirrorSpinner(makeRow(vrPage, 5), "VrRearViewMirror")
	local vrScaleRow = makeRow(vrPage, 6)
	local vrScaleGauge = SkinWidgets.makeSpinner(
		vrScaleRow,
		"VrHeadScale",
		UDim2.fromOffset(8, 2),
		UDim2.fromOffset(CONTROL_WIDTH, 36),
		true,
		trackConn,
		function(step)
			ClientSettingsState.update(function(s)
				s.vr.headScale =
					SettingsSchema.sanitizeVrHeadScale(s.vr.headScale + step * SettingsSchema.VR_HEAD_SCALE_STEP)
			end)
		end
	)
	makeControlLabel(vrScaleRow, "VR World Scale (HeadScale)", CONTROL_WIDTH + 24)
	local vrRecenterRow = makeRow(vrPage, 7)
	local vrRecenterBtn = ClassicSkin.makeGlassButton(
		vrRecenterRow,
		"VrRecenterBtn",
		"Recenter VR View",
		UDim2.fromOffset(8, 2),
		UDim2.fromOffset(CONTROL_WIDTH + 40, 36),
		trackConn
	)
	trackConn(vrRecenterBtn.Activated:Connect(function()
		VRSession.recenter()
	end))

	-- 4) Controls page (options_input.stkgui)
	local inputPage = pages.input
	local REBIND_PROMPT = "Click any action to rebind (Esc cancels)"
	local TOUCH_PROMPT = "Choose the on-screen touch layout"
	local capturePrompt = makeRowLabel(inputPage, REBIND_PROMPT, 8, 18, "EmphasisText")
	capturePrompt.Position = UDim2.fromOffset(8, 4)
	capturePrompt.Size = UDim2.new(1, -310, 0, 36)
	capturePrompt.TextSize = 13
	capturePrompt:SetAttribute("OpenKartBaseTextSize", 13)
	capturePrompt.TextWrapped = true

	local kbSubTabBtn = ClassicSkin.makeGlassButton(
		inputPage,
		"InputSub_Keyboard",
		"Keyboard",
		UDim2.new(1, -294, 0, 6),
		UDim2.fromOffset(90, 32),
		trackConn
	)
	local gpSubTabBtn = ClassicSkin.makeGlassButton(
		inputPage,
		"InputSub_Gamepad",
		"Gamepad",
		UDim2.new(1, -198, 0, 6),
		UDim2.fromOffset(90, 32),
		trackConn
	)
	local touchSubTabBtn = ClassicSkin.makeGlassButton(
		inputPage,
		"InputSub_Touch",
		"Touch",
		UDim2.new(1, -102, 0, 6),
		UDim2.fromOffset(90, 32),
		trackConn
	)

	local kbActions: { { key: string, label: string } } = {
		{ key = "accelerate", label = "Accelerate" },
		{ key = "brake", label = "Brake" },
		{ key = "steerLeft", label = "Steer Left" },
		{ key = "steerRight", label = "Steer Right" },
		{ key = "drift", label = "Drift" },
		{ key = "fire", label = "Fire Item" },
		{ key = "nitro", label = "Nitro" },
		{ key = "lookBack", label = "Look Back" },
		{ key = "rescue", label = "Rescue" },
		{ key = "ballCam", label = "Ball Cam" },
		{ key = "horn", label = "Horn" },
	}
	local gpActions: { { key: string, label: string } } = {
		{ key = "accelerate", label = "Accelerate" },
		{ key = "brake", label = "Brake" },
		{ key = "drift", label = "Drift" },
		{ key = "fire", label = "Fire Item" },
		{ key = "nitro", label = "Nitro" },
		{ key = "lookBack", label = "Look Back" },
		{ key = "rescue", label = "Rescue" },
		{ key = "ballCam", label = "Ball Cam" },
		{ key = "horn", label = "Horn" },
	}
	local inputDeviceTab: "keyboard" | "gamepad" | "touch" = "keyboard"
	local kbGroup = Instance.new("Frame")
	kbGroup.Name = "KeyboardGroup"
	kbGroup.BackgroundTransparency = 1
	kbGroup.Position = UDim2.fromOffset(0, 44)
	kbGroup.Size = UDim2.new(1, 0, 1, -44)
	kbGroup.Parent = inputPage

	local gpGroup = Instance.new("Frame")
	gpGroup.Name = "GamepadGroup"
	gpGroup.BackgroundTransparency = 1
	gpGroup.Position = UDim2.fromOffset(0, 44)
	gpGroup.Size = UDim2.new(1, 0, 1, -44)
	gpGroup.Visible = false
	gpGroup.Parent = inputPage

	local kbBindButtons: { [string]: TextButton } = {}
	local gpBindButtons: { [string]: TextButton } = {}
	local capturingAction: string? = nil
	local capturingDevice: "keyboard" | "gamepad" = "keyboard"

	-- Two proportional columns so phone widths do not clip the bind buttons
	local function makeBindRow(group: Frame, name: string, text: string, col: number, row: number): TextButton
		-- 6 keyboard rows have to end above the Reset Defaults button (y 244)
		local compact = group.Name == "KeyboardGroup"
		local height = if compact then 30 else 34
		local y = 4 + row * (if compact then 32 else 40)
		local lbl = makeRowLabel(group, text, y, 0)
		lbl.Position = UDim2.new(col * 0.5, 8, 0, y)
		lbl.Size = UDim2.new(0.22, -8, 0, height)
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		return ClassicSkin.makeGlassButton(
			group,
			name,
			"?",
			UDim2.new(col * 0.5 + 0.22, 0, 0, y),
			UDim2.new(0.26, 0, 0, height),
			trackConn
		)
	end

	for i, item in ipairs(kbActions) do
		local col = if i <= 6 then 0 else 1
		local row = if i <= 6 then (i - 1) else (i - 7)
		local btn = makeBindRow(kbGroup, "Bind_" .. item.key, item.label, col, row)
		kbBindButtons[item.key] = btn
		trackConn(btn.Activated:Connect(function()
			capturingDevice = "keyboard"
			capturingAction = item.key
			capturePrompt.Text = "Press a key for " .. item.label .. " (Esc cancels)..."
		end))
	end

	for i, item in ipairs(gpActions) do
		local col = if i <= 5 then 0 else 1
		local row = if i <= 5 then (i - 1) else (i - 6)
		local btn = makeBindRow(gpGroup, "BindGP_" .. item.key, item.label, col, row)
		gpBindButtons[item.key] = btn
		trackConn(btn.Activated:Connect(function()
			capturingDevice = "gamepad"
			capturingAction = item.key
			capturePrompt.Text = "Press a gamepad button for " .. item.label .. " (Esc cancels)..."
		end))
	end

	local touchGroup = Instance.new("Frame")
	touchGroup.Name = "TouchGroup"
	touchGroup.BackgroundTransparency = 1
	touchGroup.Position = UDim2.fromOffset(0, 44)
	touchGroup.Size = UDim2.new(1, 0, 0, 176)
	touchGroup.Visible = false
	touchGroup.Parent = inputPage

	makeRowLabel(touchGroup, "Touch controls", 4)
	local touchControlsBtn = ClassicSkin.makeGlassButton(
		touchGroup,
		"TouchControlsBtn",
		"Steering wheel",
		UDim2.fromOffset(260, 4),
		UDim2.fromOffset(220, 34),
		trackConn
	)
	local touchHint = makeRowLabel(touchGroup, "", 50, 18, "EmphasisText")
	touchHint.Size = UDim2.new(1, -36, 0, 90)
	touchHint.TextWrapped = true
	touchHint.TextYAlignment = Enum.TextYAlignment.Top

	local resetBindsBtn = ClassicSkin.makeGlassButton(
		inputPage,
		"ResetBindingsBtn",
		"Reset Defaults",
		UDim2.new(0.5, 8, 0, 244),
		UDim2.new(0.48, -8, 0, 34),
		trackConn
	)

	local function isGamepadType(uit: Enum.UserInputType): boolean
		return uit.Value >= Enum.UserInputType.Gamepad1.Value and uit.Value <= Enum.UserInputType.Gamepad8.Value
	end

	trackConn(UserInputService.InputBegan:Connect(function(inputObj: InputObject)
		if capturingAction == nil then
			return
		end
		if inputObj.UserInputType == Enum.UserInputType.Keyboard and inputObj.KeyCode == Enum.KeyCode.Escape then
			capturingAction = nil
			capturePrompt.Text = REBIND_PROMPT
			return
		end
		if capturingDevice == "keyboard" and inputObj.UserInputType == Enum.UserInputType.Keyboard then
			local actionKey = capturingAction :: string
			capturingAction = nil
			local keyName = inputObj.KeyCode.Name
			local bound = false
			ClientSettingsState.update(function(s)
				bound = SettingsSchema.assignBinding(s.input.keyboard :: any, "keyboard", actionKey, keyName)
			end)
			capturePrompt.Text = if bound
				then "Bound KB " .. actionKey .. " -> " .. keyName
				else keyName .. " cannot be bound"
		elseif capturingDevice == "gamepad" and isGamepadType(inputObj.UserInputType) then
			local actionKey = capturingAction :: string
			capturingAction = nil
			local btnName = inputObj.KeyCode.Name
			local bound = false
			ClientSettingsState.update(function(s)
				bound = SettingsSchema.assignBinding(s.input.gamepad :: any, "gamepad", actionKey, btnName)
			end)
			capturePrompt.Text = if bound
				then "Bound GP " .. actionKey .. " -> " .. btnName
				else btnName .. " cannot be bound"
		end
	end))

	local function refresh()
		local s = ClientSettingsState.get()
		for id, btn in pairs(tabButtons) do
			local selected = (id == activeTab)
			ClassicSkin.applyChrome(tabBgs[id], if selected then "tabVertFocus" else "tabVert")
			local tabText = btn:FindFirstChild("TabText")
			if tabText and tabText:IsA("TextLabel") then
				tabText.TextColor3 = if selected then ClassicSkin.COLOR_TEXT_FOCUSED else ClassicSkin.COLOR_TEXT_NEUTRAL
			end
			pages[id].Visible = selected
		end

		local graphics = s.graphics :: any
		local level = s.graphics.gfxLevel
		if level ~= SettingsSchema.GFX_LEVEL_CUSTOM then
			lastPresetLevel = level
		end
		gfxGauge.setText(if level == SettingsSchema.GFX_LEVEL_CUSTOM then "Custom" else tostring(level))
		gfxGauge.setFraction(level / SettingsSchema.GFX_LEVEL_COUNT)
		local lines = SettingsSchema.getGfxTooltip(s.graphics)
		local half = math.ceil(#lines / 2)
		summaryColumns[1].Text = table.concat(lines, "\n", 1, half)
		summaryColumns[2].Text = table.concat(lines, "\n", half + 1, #lines)
		for field, entry in checkboxes do
			local active = not entry.gated or s.graphics.dynamicLights
			entry.box.setChecked(graphics[field])
			entry.box.setEnabled(active)
			entry.label.TextTransparency = if active then 0 else 0.55
		end
		for _, entry in gfxSpinners do
			local spinner = gfxSpinnerWidgets[entry.field]
			local value: number = graphics[entry.field]
			local text = if entry.field == "shadows"
				then SettingsSchema.getShadowLabel(value)
				elseif entry.field == "particles" then SettingsSchema.getParticlesLabel(value)
				else SettingsSchema.getGeometryLabel(value)
			spinner.setText(text)
			spinner.setFraction(value / entry.max)
			spinner.setEnabled(not entry.gated or s.graphics.dynamicLights)
		end
		persistNote.Text = if ClientSettingsState.isPersisted()
			then "Persistence: Saved to Roblox DataStore"
			else "Persistence: Session-only (DataStore unavailable)"

		muteCheck.setChecked(s.audio.masterMuted)
		for _, entry in
			{
				{ gauge = musicGauge, value = s.audio.musicVolume },
				{ gauge = engineGauge, value = s.audio.engineVolume },
				{ gauge = sfxGauge, value = s.audio.sfxVolume },
				{ gauge = uiGauge, value = s.audio.uiVolume },
			}
		do
			entry.gauge.setText(string.format("%d%%", math.floor(entry.value * 100 + 0.5)))
			entry.gauge.setFraction(entry.value)
		end

		skinSpinner.setText(s.ui.skin)
		variantSpinner.setText(s.ui.skinVariant)
		minimapSpinner.setText(SettingsSchema.getMinimapLabel(s.ui.minimapDisplay))
		fontGauge.setText(SettingsSchema.getFontSizeLabel(s.ui.fontSize))
		fontGauge.setFraction(s.ui.fontSize / 5)
		fpsCheck.setChecked(s.ui.showFps)
		otherPowCheck.setChecked(s.ui.showOtherPowerups)
		camSpinner.setText(SettingsSchema.getCameraPresetLabel(s.ui.cameraPreset))
		fovGauge.setText(string.format("%d°", s.ui.fov))
		fovGauge.setFraction((s.ui.fov - SettingsSchema.FOV_MIN) / (SettingsSchema.FOV_MAX - SettingsSchema.FOV_MIN))

		vrSteerSpinner.setText(SettingsSchema.getVrSteeringLabel(s.vr.steeringMode))
		vrHapticsCheck.setChecked(s.vr.haptics)
		vrMotionCheck.setChecked(s.vr.cameraMotion)
		vrScaleGauge.setText(string.format("%.2f", s.vr.headScale))
		vrScaleGauge.setFraction(
			(s.vr.headScale - SettingsSchema.VR_HEAD_SCALE_MIN)
				/ (SettingsSchema.VR_HEAD_SCALE_MAX - SettingsSchema.VR_HEAD_SCALE_MIN)
		)
		for _, spinner in mirrorSpinners do
			spinner.setText(SettingsSchema.getRearViewMirrorLabel(s.graphics.rearViewMirror))
		end

		kbGroup.Visible = (inputDeviceTab == "keyboard")
		gpGroup.Visible = (inputDeviceTab == "gamepad")
		ClassicSkin.setButtonSelected(kbSubTabBtn, inputDeviceTab == "keyboard")
		ClassicSkin.setButtonSelected(gpSubTabBtn, inputDeviceTab == "gamepad")
		touchGroup.Visible = (inputDeviceTab == "touch")
		ClassicSkin.setButtonSelected(touchSubTabBtn, inputDeviceTab == "touch")

		local hasAccel, hasGyro = TouchControls.getSensorAvailability()
		local touchMode = SettingsSchema.resolveTouchControls(s.input.touch.controls, hasAccel, hasGyro)
		ClassicSkin.setButtonText(touchControlsBtn, SettingsSchema.getTouchControlsLabel(touchMode :: any))
		touchHint.Text = if hasAccel and hasGyro
			then "Accelerometer and Gyroscope steer by tilting the device."
			else "Tilt layouts that need a motion sensor this device lacks are skipped."

		for key, btn in pairs(kbBindButtons) do
			ClassicSkin.setButtonText(btn, (s.input.keyboard :: { [string]: string })[key] or "?")
		end
		for key, btn in pairs(gpBindButtons) do
			ClassicSkin.setButtonText(btn, (s.input.gamepad :: { [string]: string })[key] or "?")
		end
	end

	for id, btn in pairs(tabButtons) do
		trackConn(btn.Activated:Connect(function()
			activeTab = id
			refresh()
		end))
	end

	trackConn(resetBindsBtn.Activated:Connect(function()
		local tab = inputDeviceTab
		ClientSettingsState.update(function(s)
			local defaults = SettingsSchema.defaults().input
			if tab == "keyboard" then
				s.input.keyboard = defaults.keyboard
			elseif tab == "gamepad" then
				s.input.gamepad = defaults.gamepad
			else
				s.input.touch = defaults.touch
			end
		end)
	end))
	local function selectInputTab(tab: "keyboard" | "gamepad" | "touch")
		inputDeviceTab = tab
		capturingAction = nil
		capturePrompt.Text = if tab == "touch" then TOUCH_PROMPT else REBIND_PROMPT
		refresh()
	end
	trackConn(kbSubTabBtn.Activated:Connect(function()
		selectInputTab("keyboard")
	end))
	trackConn(gpSubTabBtn.Activated:Connect(function()
		selectInputTab("gamepad")
	end))
	trackConn(touchSubTabBtn.Activated:Connect(function()
		selectInputTab("touch")
	end))
	trackConn(touchControlsBtn.Activated:Connect(function()
		local hasAccel, hasGyro = TouchControls.getSensorAvailability()
		ClientSettingsState.update(function(s)
			local shown = SettingsSchema.resolveTouchControls(s.input.touch.controls, hasAccel, hasGyro)
			s.input.touch.controls = SettingsSchema.nextTouchControls(shown :: any, hasAccel, hasGyro) :: any
		end)
	end))

	local unsub = ClientSettingsState.subscribe(function()
		refresh()
	end)

	return {
		root = root,
		refresh = refresh,
		destroy = function()
			unsub()
			root:Destroy()
		end,
	}
end

return OptionsPanel
