--!strict
-- src/client/TouchControls.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_gui_multitouch.cpp:L95-L123, L182-L272, L377-L438 and
-- src/input/input_manager.cpp:L1085-L1107, L1231-L1266 (STK 1.5).
-- On-screen touch layouts with real STK Android textures (audited in assets/CREDITS.md,
-- CC-BY-SA 4.0), shown only when TouchEnabled and no gamepad connected. Hit-testing and button
-- state live in Shared.input.TouchControlsMath.

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local BallCamState = require("./BallCamState")
local ClientSessionState = require("./ClientSessionState")
local ClientSettingsState = require("./ClientSettingsState")
local HudState = require("./HudState")
local InputMapper = require("./InputMapper")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RaceHudMath = require(Shared.hud.RaceHudMath)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local TouchControlsMath = require(Shared.input.TouchControlsMath)

type Mode = SettingsSchema.TouchControlsMode
type ButtonKind = TouchControlsMath.ButtonKind

local TouchControls = {}

-- Verified CC-BY-SA 4.0 STK 1.5 Android multitouch textures (data/gui/icons/android/licenses.txt)
local TEX_STEERING_WHEEL = "rbxassetid://121527397863037"
local TEX_WHEEL_MASK_UP = "rbxassetid://106020955046968"
local TEX_WHEEL_MASK_DOWN = "rbxassetid://88639413454443"
local TEX_BG_BUTTON = "rbxassetid://138056251155457"
local TEX_BG_BUTTON_FOCUS = "rbxassetid://95283772383405"
local TEX_DRIFT = "rbxassetid://130967942117194"
local TEX_NITRO = "rbxassetid://83998478837258"
local TEX_NITRO_EMPTY = "rbxassetid://73013047029096"
local TEX_WING_MIRROR = "rbxassetid://96145198722298"
local TEX_RESET = "rbxassetid://87263946566326"
local TEX_PAUSE = "rbxassetid://86852632601328"
local TEX_ACCELERATOR = "rbxassetid://137205787253998"

-- STK multitouch layout constants (race_gui_multitouch.cpp:L203-L238, user_config.hpp:L584 scale=1.2)
local SCALE = 1.2
local BTN_SIZE = 0.125 * SCALE -- 0.15 of screen height
local BTN2_SIZE = 0.35 * SCALE -- 0.42 of screen height (steering wheel)
local MARGIN = 0.075 * SCALE -- 0.09 of screen height
local COL_SIZE = BTN_SIZE + MARGIN -- 0.24 of screen height
local SMALL_RATIO = 0.75
local BTN_SMALL_SIZE = SMALL_RATIO * BTN_SIZE -- 0.1125 of screen height
local MARGIN_SMALL = SMALL_RATIO * MARGIN -- 0.0675 of screen height
local WHEEL_MARGIN = 0.6 * MARGIN -- 0.054 of screen height
local MASK_ALPHA = 128 / 255 -- race_gui_multitouch.cpp:L391-L395

-- Studio-only simulated fingers use ids outside the real 0..MAX_FINGERS-1 range
local SIM_FINGER_OFFSET = 100

export type Options = {
	onPause: (() -> ())?,
}

export type Controller = {
	gui: ScreenGui,
	getState: () -> InputMapper.TouchState?,
	setMode: (mode: Mode) -> (),
	getMode: () -> Mode,
	setPaused: (paused: boolean) -> (),
	reset: () -> (),
	destroy: () -> (),
}

local function isForcePreview(): boolean
	return RunService:IsStudio() and Players.LocalPlayer:GetAttribute("ForceTouchPreview") == true
end

-- Which motion sensors the tilt layouts can use. The Studio preview exposes every layout.
function TouchControls.getSensorAvailability(): (boolean, boolean)
	if isForcePreview() then
		return true, true
	end
	return UserInputService.AccelerometerEnabled, UserInputService.GyroscopeEnabled
end

function TouchControls.create(options: Options?): Controller
	local localPlayer = Players.LocalPlayer
	local playerGui = localPlayer:WaitForChild("PlayerGui")

	-- Full-height gui (the layout is in STK screen-height units) that still keeps the controls out
	-- from under device cutouts and home indicators: DeviceSafeInsets, no top-bar inset.
	local gui = Instance.new("ScreenGui")
	gui.Name = "OpenKartTouchControls"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.ScreenInsets = Enum.ScreenInsets.DeviceSafeInsets
	gui.DisplayOrder = 5
	gui.Parent = playerGui

	local requestedMode: Mode = "steering_wheel"
	local activeMode: Mode = "steering_wheel"
	local isPaused = false
	local touchModel = TouchControlsMath.new(TouchControlsMath.buttonsForMode(activeMode))
	local fingers: { [InputObject]: number } = {}
	local resetPulse = false
	local firePresses = 0
	local hornPresses = 0
	local tiltAxisX = 0.0
	local orientation = 0.0
	local lastDeviceCFrame: CFrame? = nil
	local lastGyroClock = 0.0
	local lastAccelClock = 0.0
	local sensorConns: { RBXScriptConnection } = {}
	local connections: { RBXScriptConnection } = {}

	local frames: { [string]: GuiObject } = {}
	local backgrounds: { [string]: ImageLabel } = {}

	local function makeFrame(parent: Instance, name: string): Frame
		local frame = Instance.new("Frame")
		frame.Name = name
		frame.BackgroundTransparency = 1
		frame.BorderSizePixel = 0
		frame.Parent = parent
		return frame
	end

	local function makeImage(parent: Instance, name: string, asset: string, zIndex: number): ImageLabel
		local image = Instance.new("ImageLabel")
		image.Name = name
		image.AnchorPoint = Vector2.new(0.5, 0.5)
		image.Position = UDim2.fromScale(0.5, 0.5)
		image.Size = UDim2.fromScale(1, 1)
		image.BackgroundTransparency = 1
		image.BorderSizePixel = 0
		image.Image = asset
		image.ScaleType = Enum.ScaleType.Fit
		image.ZIndex = zIndex
		image.Parent = parent
		return image
	end

	local function makeButton(
		parent: Instance,
		kind: ButtonKind,
		name: string,
		pos: UDim2,
		size: UDim2,
		anchor: Vector2
	): Frame
		local btn = makeFrame(parent, name)
		btn.AnchorPoint = anchor
		btn.Position = pos
		btn.Size = size
		-- race_gui_multitouch.cpp:L372-L375, L507-L513: bg is 1.4x button size centered behind icon
		local bg = makeImage(btn, "Bg", TEX_BG_BUTTON, 1)
		bg.Size = UDim2.fromScale(1.4, 1.4)
		frames[kind] = btn
		backgrounds[kind] = bg
		return btn
	end

	local function addGlyph(btn: Frame, glyph: string)
		local label = Instance.new("TextLabel")
		label.Name = "Glyph"
		label.AnchorPoint = Vector2.new(0.5, 0.5)
		label.Position = UDim2.fromScale(0.5, 0.5)
		label.Size = UDim2.fromScale(0.85, 0.85)
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.GothamBold
		label.Text = glyph
		label.TextScaled = true
		label.TextColor3 = Color3.new(1, 1, 1)
		label.TextStrokeTransparency = 0
		label.TextStrokeColor3 = Color3.fromRGB(30, 30, 30)
		label.ZIndex = 2
		label.Parent = btn
	end

	local bottomRight = Vector2.new(1, 1)
	local bottomLeft = Vector2.new(0, 1)

	-- Steering wheel layout (race_gui_multitouch.cpp:L221-L224, L249-L251, L377-L396)
	local wheelFrame = makeFrame(gui, "SteeringWheel")
	wheelFrame.SizeConstraint = Enum.SizeConstraint.RelativeYY
	wheelFrame.AnchorPoint = bottomLeft
	wheelFrame.Position = UDim2.fromScale(0.03, 1.0 - WHEEL_MARGIN)
	wheelFrame.Size = UDim2.fromScale(BTN2_SIZE, BTN2_SIZE)
	frames.steering = wheelFrame

	local wheelImage = makeImage(wheelFrame, "WheelImage", TEX_STEERING_WHEEL, 2)
	local wheelMaskUp = makeImage(wheelImage, "MaskUp", TEX_WHEEL_MASK_UP, 3)
	wheelMaskUp.ImageTransparency = 1.0
	local wheelMaskDown = makeImage(wheelImage, "MaskDown", TEX_WHEEL_MASK_DOWN, 3)
	wheelMaskDown.ImageTransparency = 1.0

	-- Accelerator slider used by the tilt layouts (race_gui_multitouch.cpp:L240-L247, L413-L438)
	local sliderFrame = makeFrame(gui, "UpDownSlider")
	sliderFrame.SizeConstraint = Enum.SizeConstraint.RelativeYY
	sliderFrame.AnchorPoint = bottomLeft
	sliderFrame.Position = UDim2.fromScale(0.05, 1.0 - MARGIN)
	sliderFrame.Size = UDim2.fromScale(BTN2_SIZE / 2, BTN2_SIZE)
	frames.upDown = sliderFrame
	local sliderImage = makeImage(sliderFrame, "Track", TEX_ACCELERATOR, 1)
	sliderImage.ScaleType = Enum.ScaleType.Stretch

	-- accelerator_handle.png is not uploaded yet, so the handle is a native frame (docs/divergences.md)
	local sliderHandle = Instance.new("Frame")
	sliderHandle.Name = "Handle"
	sliderHandle.Size = UDim2.fromScale(0.5, 0.25)
	sliderHandle.BackgroundColor3 = Color3.fromRGB(110, 110, 110)
	sliderHandle.BorderSizePixel = 0
	sliderHandle.ZIndex = 2
	sliderHandle.Parent = sliderFrame
	local handleCorner = Instance.new("UICorner")
	handleCorner.CornerRadius = UDim.new(0.25, 0)
	handleCorner.Parent = sliderHandle
	local handleStroke = Instance.new("UIStroke")
	handleStroke.Color = Color3.fromRGB(50, 50, 50)
	handleStroke.Thickness = 2
	handleStroke.Parent = sliderHandle

	-- Right-hand columns in RelativeYY coordinates (race_gui_multitouch.cpp:L219-L271)
	local gridW = COL_SIZE * 3.0
	local gridH = COL_SIZE * 2.0
	local cellBtnSize = UDim2.fromScale(BTN_SIZE / gridW, BTN_SIZE / gridH)
	local colStepX = COL_SIZE / gridW
	local rowStepY = COL_SIZE / gridH

	local function makeGrid(parent: Instance, name: string): Frame
		local grid = makeFrame(parent, name)
		grid.SizeConstraint = Enum.SizeConstraint.RelativeYY
		grid.AnchorPoint = bottomRight
		grid.Position = UDim2.fromScale(0.97, 1.0 - MARGIN)
		grid.Size = UDim2.fromScale(gridW, gridH)
		return grid
	end

	local rightGrid = makeGrid(gui, "RightButtons")
	local function makeAction(kind: ButtonKind, name: string, icon: string, column: number, row: number)
		local pos = UDim2.fromScale(1.0 - column * colStepX, 1.0 - row * rowStepY)
		local btn = makeButton(rightGrid, kind, name, pos, cellBtnSize, bottomRight)
		makeImage(btn, "Icon", icon, 2)
	end
	makeAction("nitro", "Nitro", TEX_NITRO, 0, 1)
	makeAction("drift", "Drift", TEX_DRIFT, 0, 0)
	makeAction("fire", "Fire", "", 1, 1)
	makeAction("lookBack", "LookBack", TEX_WING_MIRROR, 1, 0)

	-- The fire button shows the held powerup (or a HORN prompt when empty-handed) and stays visible
	-- and tappable at all times so players can honk with no item held.
	local fireButton = frames.fire
	fireButton.Active = true
	fireButton.Visible = true
	local fireIcon = fireButton:FindFirstChild("Icon") :: ImageLabel
	local nitroIcon = frames.nitro:FindFirstChild("Icon") :: ImageLabel
	local fireHornLabel = Instance.new("TextLabel")
	fireHornLabel.Name = "HornLabel"
	fireHornLabel.AnchorPoint = Vector2.new(0.5, 0.5)
	fireHornLabel.Position = UDim2.fromScale(0.5, 0.5)
	fireHornLabel.Size = UDim2.fromScale(0.78, 0.42)
	fireHornLabel.BackgroundTransparency = 1
	fireHornLabel.Font = Enum.Font.GothamBold
	fireHornLabel.Text = "HORN"
	fireHornLabel.TextScaled = true
	fireHornLabel.TextColor3 = Color3.fromRGB(240, 245, 255)
	fireHornLabel.TextTransparency = 0.15
	fireHornLabel.TextStrokeTransparency = 0.25
	fireHornLabel.TextStrokeColor3 = Color3.fromRGB(20, 24, 34)
	fireHornLabel.ZIndex = 2
	fireHornLabel.Parent = fireButton
	local fireCount = Instance.new("TextLabel")
	fireCount.Name = "Count"
	fireCount.Size = UDim2.fromScale(0.5, 0.5)
	fireCount.BackgroundTransparency = 1
	fireCount.Font = Enum.Font.GothamBlack
	fireCount.TextScaled = true
	fireCount.TextColor3 = Color3.new(1, 1, 1)
	fireCount.TextStrokeTransparency = 0
	fireCount.ZIndex = 3
	fireCount.Parent = fireButton

	local function refreshHudButtons()
		local hud = HudState.get()
		local skin = ClientSettingsState.get().ui.skin :: any
		local st = TouchControlsMath.computeFireButtonState(hud.heldPowerup, hud.heldPowerupCount, hud.raceFinished)
		fireButton.Visible = st.visible
		fireButton.Active = st.active
		backgrounds.fire.Visible = st.showBackground
		backgrounds.fire.ImageTransparency = st.backgroundTransparency
		fireIcon.Visible = st.showItemIcon
		if st.showItemIcon then
			fireIcon.Image = SkinIconResolver.getPowerupIcon(hud.heldPowerup, skin)
		end
		fireHornLabel.Visible = st.showHornGlyph
		fireCount.Visible = st.showCount
		fireCount.Text = tostring(hud.heldPowerupCount)
		nitroIcon.Image = if hud.nitroEnergy > 0 then TEX_NITRO else TEX_NITRO_EMPTY
	end
	refreshHudButtons()

	-- "Buttons" layout: OpenKart only (docs/divergences.md)
	local arrowGroup = makeFrame(gui, "ArrowButtons")
	arrowGroup.Size = UDim2.fromScale(1, 1)

	local steerPad = makeFrame(arrowGroup, "Steer")
	steerPad.SizeConstraint = Enum.SizeConstraint.RelativeYY
	steerPad.AnchorPoint = bottomLeft
	steerPad.Position = UDim2.fromScale(0.03, 1.0 - MARGIN)
	steerPad.Size = UDim2.fromScale(BTN2_SIZE, BTN2_SIZE * 0.46)
	local arrowSize = UDim2.fromScale(0.46, 1)
	addGlyph(makeButton(steerPad, "left", "Left", UDim2.fromScale(0, 1), arrowSize, bottomLeft), "◀")
	addGlyph(makeButton(steerPad, "right", "Right", UDim2.fromScale(1, 1), arrowSize, bottomRight), "▶")

	local pedalGrid = makeGrid(arrowGroup, "Pedals")
	local pedalX = 1.0 - 2.0 * colStepX
	local accelPos = UDim2.fromScale(pedalX, 1.0 - rowStepY)
	local brakePos = UDim2.fromScale(pedalX, 1.0)
	addGlyph(makeButton(pedalGrid, "up", "Accel", accelPos, cellBtnSize, bottomRight), "▲")
	addGlyph(makeButton(pedalGrid, "down", "Brake", brakePos, cellBtnSize, bottomRight), "▼")

	-- Top pause and rescue buttons (race_gui_multitouch.cpp:L254-L259)
	local function makeTopButton(kind: ButtonKind, name: string, icon: string, x: number): Frame
		local pos = UDim2.fromScale(x, MARGIN_SMALL + BTN_SMALL_SIZE)
		local size = UDim2.fromScale(BTN_SMALL_SIZE, BTN_SMALL_SIZE)
		local btn = makeButton(gui, kind, name, pos, size, bottomLeft)
		btn.SizeConstraint = Enum.SizeConstraint.RelativeYY
		makeImage(btn, "Icon", icon, 2)
		return btn
	end
	local pauseBtn = makeTopButton("escape", "Pause", TEX_PAUSE, 0.30)
	makeTopButton("rescue", "Reset", TEX_RESET, 0.30 + COL_SIZE * SMALL_RATIO)
	-- OpenKart: honks while an item is held (the Fire button only honks empty-handed)
	addGlyph(makeTopButton("horn", "Horn", "", 0.30 + 2 * COL_SIZE * SMALL_RATIO), "HORN")

	-- Soccer ball camera toggle (OpenKart), in the right grid next to Fire
	local ballCamBtn = makeButton(
		rightGrid,
		"ballCam",
		"BallCam",
		UDim2.fromScale(1, 1),
		UDim2.fromScale(BTN_SMALL_SIZE / gridW, BTN_SMALL_SIZE / gridH),
		bottomRight
	)
	addGlyph(ballCamBtn, "BALL\nCAM")
	ballCamBtn.Visible = false
	local ballCamGlyph = ballCamBtn:FindFirstChild("Glyph") :: TextLabel

	local function refreshBallCamButton()
		local column = RaceHudMath.ballCamTouchColumn(activeMode)
		ballCamBtn.Position = UDim2.fromScale(1.0 - column * colStepX, 1.0 - rowStepY)
		ballCamBtn.Visible = BallCamState.available()
		local active = BallCamState.isOn()
		backgrounds.ballCam.Image = if active then TEX_BG_BUTTON_FOCUS else TEX_BG_BUTTON
		ballCamGlyph.TextColor3 = if active then Color3.fromRGB(255, 214, 64) else Color3.new(1, 1, 1)
		gui:SetAttribute("BallCamActive", active)
	end

	local function applyVisuals()
		local readout = TouchControlsMath.readout(touchModel)
		for _, button in touchModel.buttons do
			local bg: ImageLabel? = backgrounds[button.kind]
			if bg ~= nil then
				bg.Image = if button.pressed then TEX_BG_BUTTON_FOCUS else TEX_BG_BUTTON
			end
		end

		-- The wheel turns the other way when held in its lower half (race_gui_multitouch.cpp:L385-L386)
		local direction = if readout.wheelAxisY >= 0 then -1 else 1
		local rotation = math.deg(direction * readout.wheelAxisX)
		wheelImage.Rotation = rotation
		local accel, brake = InputMapper.touchPedalsFromAxis(readout.wheelAxisY)
		wheelMaskUp.ImageTransparency = 1.0 - accel * MASK_ALPHA
		wheelMaskDown.ImageTransparency = if brake then 1.0 - MASK_ALPHA else 1.0

		-- Handle travel in slider heights (race_gui_multitouch.cpp:L420-L433)
		local sliderAccel, sliderBrake = InputMapper.touchPedalsFromAxis(readout.upDownAxisY)
		sliderHandle.Position = UDim2.fromScale(0, if sliderBrake then 0.75 else 0.375 * (1.0 - sliderAccel))

		gui:SetAttribute("LastWheelSteer", InputMapper.touchSteerFromAxis(readout.wheelAxisX))
		gui:SetAttribute("LastWheelRotationDeg", rotation)
		if RunService:IsStudio() then
			local held = {}
			for _, button in touchModel.buttons do
				if button.pressed then
					table.insert(held, button.kind)
				end
			end
			gui:SetAttribute("PressedButtons", table.concat(held, ","))
		end
	end

	-- Hit rects follow what is drawn, so they stay right across rotation and viewport changes
	local function refreshRects()
		for _, button in touchModel.buttons do
			local frame = frames[button.kind]
			local pos = frame.AbsolutePosition
			local size = frame.AbsoluteSize
			local hidden = button.kind == "ballCam" and not frame.Visible
			TouchControlsMath.setRect(
				touchModel,
				button.kind,
				if hidden then nil else { x = pos.X, y = pos.Y, width = size.X, height = size.Y }
			)
		end
	end

	local function feed(fingerId: number, x: number, y: number, touched: boolean)
		refreshRects()
		local edges = TouchControlsMath.update(touchModel, fingerId, x, y, touched)
		if edges.pressed.rescue then
			resetPulse = true
		end
		if edges.pressed.fire then
			firePresses += 1
		end
		if edges.pressed.horn then
			hornPresses += 1
		end
		if edges.pressed.ballCam then
			BallCamState.toggle()
			refreshBallCamButton()
		end
		applyVisuals()
		-- Last, because pausing resets these controls
		if edges.pressed.escape and options ~= nil and options.onPause ~= nil then
			options.onPause()
		end
	end

	local function reset()
		table.clear(fingers)
		TouchControlsMath.reset(touchModel)
		resetPulse = false
		firePresses = 0
		tiltAxisX = 0.0
		orientation = 0.0
		lastDeviceCFrame = nil
		applyVisuals()
	end

	local function disconnectSensors()
		for _, conn in sensorConns do
			conn:Disconnect()
		end
		table.clear(sensorConns)
	end

	-- input_manager.cpp:L1231-L1266. Not verified on hardware (docs/divergences.md).
	local function connectSensors()
		disconnectSensors()
		if not TouchControlsMath.usesTilt(activeMode) then
			return
		end
		table.insert(
			sensorConns,
			UserInputService.DeviceGravityChanged:Connect(function(gravity: InputObject)
				local g = gravity.Position
				local stkX, stkY = TouchControlsMath.gravityToStkAccel(g.X, g.Y, g.Z)
				if activeMode == "accelerometer" then
					tiltAxisX = TouchControlsMath.axisXFromAccelerometer(stkY)
					return
				end
				local now = os.clock()
				if now - lastAccelClock >= TouchControlsMath.ACCEL_SAMPLE_SEC then
					lastAccelClock = now
					orientation = TouchControlsMath.orientationFromAccelerometer(orientation, stkX, stkY)
					tiltAxisX = TouchControlsMath.axisXFromOrientation(orientation)
				end
			end)
		)
		if activeMode == "gyroscope" then
			table.insert(
				sensorConns,
				UserInputService.DeviceRotationChanged:Connect(function(_rotation: InputObject, cframe: CFrame)
					local now = os.clock()
					local previous = lastDeviceCFrame
					local dt = now - lastGyroClock
					lastDeviceCFrame = cframe
					lastGyroClock = now
					if previous == nil or dt <= 0 then
						return
					end
					-- Turn about the out-of-screen axis (+Y) since the previous sample
					local axis, angle = previous:ToObjectSpace(cframe):ToAxisAngle()
					local rate = axis.Y * angle / dt
					orientation = TouchControlsMath.orientationFromGyroscope(orientation, rate, dt)
					tiltAxisX = TouchControlsMath.axisXFromOrientation(orientation)
				end)
			)
		end
	end

	-- Equivalent of RaceGUIMultitouch::recreate (race_gui_multitouch.cpp:L95-L123)
	local function applyMode()
		local hasAccel, hasGyro = TouchControls.getSensorAvailability()
		local resolved = SettingsSchema.resolveTouchControls(requestedMode, hasAccel, hasGyro)
		if resolved ~= activeMode then
			reset()
			activeMode = resolved :: any
			touchModel = TouchControlsMath.new(TouchControlsMath.buttonsForMode(activeMode))
			connectSensors()
		end
		local visible = TouchControlsMath.groupVisibility(activeMode)
		wheelFrame.Visible = visible.steeringWheel
		sliderFrame.Visible = visible.upDownSlider
		arrowGroup.Visible = visible.arrowButtons
		gui:SetAttribute("TouchControlsMode", activeMode)
		refreshHudButtons()
		refreshBallCamButton()
		applyVisuals()
	end

	local function updateVisibility()
		local hasGamepad = #UserInputService:GetConnectedGamepads() > 0
		-- Only while racing: in menus and on results the controls would sit under the menu and a tap
		-- on an empty menu gap would steer the kart.
		local racing = ClientSessionState.get().phase == "RACING"
		gui.Enabled = racing
			and not isPaused
			and (isForcePreview() or (UserInputService.TouchEnabled and not hasGamepad))
		if not gui.Enabled then
			reset()
		end
		applyMode()
	end

	local function allocateFinger(): number?
		local used: { [number]: boolean } = {}
		for inputObj, id in fingers do
			-- Drop touches the engine finished without a TouchEnded
			local ended = inputObj.UserInputState == Enum.UserInputState.End
				or inputObj.UserInputState == Enum.UserInputState.Cancel
			if ended then
				fingers[inputObj] = nil
				TouchControlsMath.update(touchModel, id, 0, 0, false)
			else
				used[id] = true
			end
		end
		for id = 0, TouchControlsMath.MAX_FINGERS - 1 do
			if not used[id] then
				return id
			end
		end
		return nil
	end

	table.insert(
		connections,
		fireButton.InputBegan:Connect(function(inputObj: InputObject)
			if not gui.Enabled or inputObj.UserInputType ~= Enum.UserInputType.Touch then
				return
			end
			local id = fingers[inputObj] or allocateFinger()
			if id == nil then
				return
			end
			fingers[inputObj] = id
			feed(id, inputObj.Position.X, inputObj.Position.Y, true)
		end)
	)
	table.insert(
		connections,
		UserInputService.TouchStarted:Connect(function(inputObj: InputObject, gameProcessed: boolean)
			if not gui.Enabled or gameProcessed then
				return
			end
			local id = fingers[inputObj] or allocateFinger()
			if id == nil then
				return
			end
			fingers[inputObj] = id
			feed(id, inputObj.Position.X, inputObj.Position.Y, true)
		end)
	)
	table.insert(
		connections,
		UserInputService.TouchMoved:Connect(function(inputObj: InputObject)
			local id = fingers[inputObj]
			if id ~= nil and gui.Enabled then
				feed(id, inputObj.Position.X, inputObj.Position.Y, true)
			end
		end)
	)
	table.insert(
		connections,
		UserInputService.TouchEnded:Connect(function(inputObj: InputObject)
			local id = fingers[inputObj]
			if id ~= nil then
				fingers[inputObj] = nil
				feed(id, inputObj.Position.X, inputObj.Position.Y, false)
			end
		end)
	)
	table.insert(connections, UserInputService.WindowFocusReleased:Connect(reset))
	table.insert(connections, UserInputService.GamepadConnected:Connect(updateVisibility))
	table.insert(connections, UserInputService.GamepadDisconnected:Connect(updateVisibility))
	table.insert(connections, UserInputService:GetPropertyChangedSignal("TouchEnabled"):Connect(updateVisibility))
	table.insert(connections, localPlayer:GetAttributeChangedSignal("ForceTouchPreview"):Connect(updateVisibility))

	if RunService:IsStudio() then
		-- Offset from the wheel centre holds a simulated finger there; any other value lifts it
		local simWheelPos: Vector2? = nil
		table.insert(
			connections,
			gui:GetAttributeChangedSignal("SimulatedDragOffset"):Connect(function()
				local offset = gui:GetAttribute("SimulatedDragOffset")
				if typeof(offset) == "Vector2" then
					local centre = wheelFrame.AbsolutePosition + wheelFrame.AbsoluteSize * 0.5
					local pos = centre + offset
					simWheelPos = pos
					feed(SIM_FINGER_OFFSET - 1, pos.X, pos.Y, true)
				elseif simWheelPos ~= nil then
					feed(SIM_FINGER_OFFSET - 1, simWheelPos.X, simWheelPos.Y, false)
					simWheelPos = nil
				end
			end)
		)
		-- JSON list of {f, phase = "down"|"move"|"up", b = button kind | x, y}
		table.insert(
			connections,
			gui:GetAttributeChangedSignal("SimulatedTouchEvents"):Connect(function()
				local raw = gui:GetAttribute("SimulatedTouchEvents")
				if type(raw) ~= "string" or raw == "" then
					return
				end
				for _, event in HttpService:JSONDecode(raw) :: { any } do
					local x, y = event.x, event.y
					local frame: GuiObject? = frames[event.b]
					if frame ~= nil then
						local centre = frame.AbsolutePosition + frame.AbsoluteSize * 0.5
						x, y = centre.X, centre.Y
					end
					feed(SIM_FINGER_OFFSET + event.f, x or -1, y or -1, event.phase ~= "up")
				end
				gui:SetAttribute("SimulatedTouchEvents", nil)
			end)
		)
	end

	table.insert(
		connections,
		pauseBtn:GetAttributeChangedSignal("SimulatedPauseClick"):Connect(function()
			if pauseBtn:GetAttribute("SimulatedPauseClick") == true then
				pauseBtn:SetAttribute("SimulatedPauseClick", false)
				if options ~= nil and options.onPause ~= nil then
					options.onPause()
				end
			end
		end)
	)

	table.insert(
		connections,
		RunService.RenderStepped:Connect(function()
			if gui.Enabled then
				refreshHudButtons()
				refreshBallCamButton()
			end
		end)
	)

	updateVisibility()
	local unsubscribeSession = ClientSessionState.subscribe(function()
		updateVisibility()
	end)

	local function getState(): InputMapper.TouchState?
		if not gui.Enabled then
			-- Taps made while the controls are hidden must not fire when they come back.
			resetPulse = false
			firePresses = 0
			hornPresses = 0
			return nil
		end
		local readout = TouchControlsMath.readout(touchModel)
		local usesTilt = TouchControlsMath.usesTilt(activeMode)
		local snapshot: InputMapper.TouchState = {
			wheelAxisX = readout.wheelAxisX,
			wheelAxisY = readout.wheelAxisY,
			wheelActive = readout.wheelActive,
			accel = readout.accel,
			brake = readout.brake,
			steerLeft = readout.steerLeft,
			steerRight = readout.steerRight,
			tiltAxisX = if usesTilt then tiltAxisX else nil,
			upDownAxisY = if usesTilt then readout.upDownAxisY else nil,
			drift = readout.drift,
			nitro = readout.nitro,
			fire = readout.fire,
			firePresses = firePresses,
			hornPresses = hornPresses,
			lookBack = readout.lookBack,
			reset = resetPulse,
		}
		resetPulse = false
		firePresses = 0
		hornPresses = 0
		return snapshot
	end

	local function setMode(mode: Mode)
		requestedMode = mode
		applyMode()
	end

	local function getMode(): Mode
		return activeMode
	end

	local function setPaused(paused: boolean)
		isPaused = paused == true
		updateVisibility()
	end

	local function destroy()
		reset()
		disconnectSensors()
		for _, conn in connections do
			conn:Disconnect()
		end
		unsubscribeSession()
		gui:Destroy()
	end

	return {
		gui = gui,
		getState = getState,
		setMode = setMode,
		getMode = getMode,
		setPaused = setPaused,
		reset = reset,
		destroy = destroy,
	}
end

return TouchControls
