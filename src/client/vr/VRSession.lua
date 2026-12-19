--!strict
-- src/client/vr/VRSession.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_manager.cpp:L600-L900 (per-frame order), src/vr/vr_camera.cpp:L60-L330
-- (eye anchor, chassis lock), src/vr/vr_wheel.cpp:L59-L263 (hands on the wheel) and src/vr/vr_input.cpp:L380-L715
-- (controls). Runs the local VR driver: cockpit camera, controller input, the arms of the chosen character, the 3D
-- dashboard, mirrors, comfort effects, haptics, wind and the replicated upper-body pose. Everything is inert unless
-- VRService.VREnabled (or the desktop preview is on).
--
-- Frame order (GreyboxKartClient.client.lua):
--   InputMapper.sample -> VRSession.map     steer / pedals / fire from the controllers, wheel stepped on fresh hands
--   KartPresentation.update                 kart + STK driver animation
--   VRSession.frame                         camera, rig, cockpit, mirrors, haptics, pose send
--   VRSession.applyRemote                   other VR drivers' poses, after their presentation update
--
-- Desktop preview (Studio, or the experience owner): F4 shows the cockpit on a flat screen. The keyboard or gamepad
-- still drives, both hands stay on the wheel, and holding the right mouse button looks around.

local HapticService = game:GetService("HapticService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VRService = game:GetService("VRService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local HudState = require("../HudState")
local InputMapper = require("../InputMapper")
local CameraGuard = require(Shared.camera.CameraGuard)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local VRCockpitLayout = require(Shared.vr.VRCockpitLayout)
local VRComfort = require(Shared.vr.VRComfort)
local VRComfortFx = require("./VRComfortFx")
local VRDash = require("./VRDash")
local VRDrift = require(Shared.vr.VRDrift)
local VRHands = require("./VRHands")
local VRHaptics = require(Shared.vr.VRHaptics)
local VRHeadTurn = require(Shared.vr.VRHeadTurn)
local VRHudBridge = require("./VRHudBridge")
local VRInput = require(Shared.vr.VRInput)
local VRKeyboard = require("./VRKeyboard")
local VRMirrors = require("./VRMirrors")
local VRPanels = require("./VRPanels")
local VRPose = require(Shared.vr.VRPose)
local VRRigApply = require("./VRRigApply")
local VRRules = require(Shared.vr.VRRules)
local VRSettingsModel = require(Shared.vr.VRSettingsModel)
local VRTuning = require(Shared.vr.VRTuning)
local VRWheel = require(Shared.vr.VRWheel)
local VRWind = require("./VRWind")

local VRSession = {}

export type MappedInput = InputMapper.MappedInput

export type FrameInput = {
	dt: number,
	visual: any, -- KartPresentation.VisualKart (after update)
	kartId: string,
	kartCf: CFrame,
	steer: number, -- the simulated kart's steering, -1..1
	onGround: boolean,
	speedMps: number,
	maxSpeedMps: number,
	skidTier: number,
	drifting: boolean,
	nitroActive: boolean,
	zipperTriggered: boolean,
	itemHit: boolean,
	kartAnimation: boolean, -- a rescue, explosion or cannon has the kart
	offRoad: number, -- 0..1: how much the surface is slowing it
	shielded: boolean,
	sfxVolume: number,
	remoteVisuals: { [string]: any },
	flyableInstances: { [number]: any },
}

type RemoteDriver = { pose: VRPose.Pose, at: number, shown: VRPose.Pose?, shownAt: number }

-- Test / diagnostics hook: a provider replaces the headset (Studio has none).
export type Provider = {
	getUserCFrame: (Enum.UserCFrame) -> CFrame,
	isEnabled: (Enum.UserCFrame) -> boolean,
}

local state = {
	forced = false,
	preview = false, -- desktop preview: forced, but the keyboard still drives
	provider = nil :: Provider?,
	getSettings = nil :: (() -> SettingsSchema.UserSettings)?,
	poseRemote = nil :: UnreliableRemoteEvent?,
	neutralPos = nil :: Vector3?,
	neutralYaw = 0,
	lastFrameAt = 0,
	lastKartCf = nil :: CFrame?,
	originLocal = nil :: CFrame?, -- camera origin in the kart's frame (no look-back flip)
	lastSampleAt = 0,
	lookBackButton = false,
	headTurn = VRHeadTurn.new(),
	wheel = VRWheel.new(),
	mount = nil :: VRWheel.Mount?,
	horn = VRWheel.newHorn(),
	hornTaps = { false, false }, -- waiting for this frame's haptics
	grabHand = { 0, 0 }, -- rim angle each hand took hold at
	grabWheel = { 0, 0 },
	wasHeld = { false, false },
	grips = { 0, 0 },
	triggers = { 0, 0 },
	recenterSince = nil :: number?,
	drift = VRDrift.new(),
	driftEngaged = false,
	comfort = VRComfort.new(),
	jolt = VRComfort.newJolt(),
	motion = 0,
	lastPos = nil :: Vector3?,
	lastLook = nil :: Vector3?,
	wasHit = false,
	haptics = VRHaptics.new(),
	headScale = 0.3,
	hands = nil :: VRHands.Hands?,
	dash = nil :: VRDash.Dash?,
	mirrors = nil :: VRMirrors.Mirrors?,
	fx = nil :: VRComfortFx.Fx?,
	puck = nil :: { part: Part, gui: SurfaceGui, armed: { boolean } }?,
	rigs = setmetatable({}, { __mode = "k" }) :: any,
	localRig = nil :: VRRigApply.Rig?,
	lastSent = nil :: VRPose.Pose?,
	lastSentAt = 0,
	remoteDrivers = {} :: { [string]: RemoteDriver },
	motors = nil :: { left: Enum.VibrationMotor, right: Enum.VibrationMotor }?,
	lastMotorLeft = 0,
	lastMotorRight = 0,
	inRace = false,
	previewYaw = 0,
	previewPitch = 0,
	previewGrab = true, -- F5 in desktop preview toggles holding vs releasing the wheel
}

-- Activation ---------------------------------------------------------------------------------------------------------

function VRSession.isActive(): boolean
	return state.forced or VRService.VREnabled
end

-- Whether the VR controller scheme replaces the flat one (InputMapper's hook).
function VRSession.isInputActive(): boolean
	return VRSession.isActive() and not state.preview
end

-- Studio / tests: pretend a headset is present, driven by `provider` (nil provider = a neutral seated pose).
function VRSession.force(enabled: boolean, provider: Provider?)
	state.forced = enabled
	state.provider = provider
	state.neutralPos = nil
end

local function previewProvider(): Provider
	local head = function(): CFrame
		return CFrame.new(0, 1.6, 0) * CFrame.fromEulerAnglesYXZ(state.previewPitch, state.previewYaw, 0)
	end
	return {
		getUserCFrame = function(kind: Enum.UserCFrame): CFrame
			if kind == Enum.UserCFrame.Head then
				return head()
			end
			local side = if kind == Enum.UserCFrame.LeftHand then -0.25 else 0.25
			return CFrame.new(side, 0.3, -0.45) -- replaced by the wheel while it is held
		end,
		isEnabled = function(_: Enum.UserCFrame): boolean
			return true
		end,
	}
end

-- The flat-screen cockpit preview (F4).
function VRSession.setPreview(enabled: boolean)
	if VRService.VREnabled or state.preview == enabled then
		return
	end
	if not enabled then
		VRSession.idle()
	end
	state.preview = enabled
	state.previewYaw, state.previewPitch = 0, 0
	state.previewGrab = true
	if enabled then
		VRPanels.ensureBound()
	end
	VRSession.force(enabled, if enabled then previewProvider() else nil)
	local camera = Workspace.CurrentCamera
	if camera ~= nil and not enabled then
		camera.FieldOfView = 70
	end
end

local function userCFrame(kind: Enum.UserCFrame): CFrame
	local provider = state.provider
	if provider ~= nil then
		return provider.getUserCFrame(kind)
	end
	if state.forced and not VRService.VREnabled then
		return if kind == Enum.UserCFrame.Head then CFrame.new(0, 1.6, 0) else CFrame.new(0, 1.1, -0.4)
	end
	return VRService:GetUserCFrame(kind)
end

local function userCFrameEnabled(kind: Enum.UserCFrame): boolean
	local provider = state.provider
	if provider ~= nil then
		return provider.isEnabled(kind)
	end
	if state.forced and not VRService.VREnabled then
		return true
	end
	return VRService:GetUserCFrameEnabled(kind)
end

local function settings(): VRSettingsModel.VrSettings
	local getter = state.getSettings
	if getter ~= nil then
		return getter().vr
	end
	return VRSettingsModel.defaults()
end

function VRSession.usesMenuHoldRecenter(): boolean
	return VRSession.isInputActive() and settings().vr_recenter_button == 2
end

-- A headset UserCFrame in the camera origin's frame: rotation as reported, translation scaled by HeadScale.
local function scaled(cf: CFrame): CFrame
	return cf.Rotation + cf.Position * state.headScale
end

local function vec(v: Vector3): vector
	return v :: any
end

local function v3(v: vector): Vector3
	return v :: any
end

-- Haptics ------------------------------------------------------------------------------------------------------------

local function setMotors(left: number, right: number)
	local motors = state.motors
	if motors == nil then
		local function pick(side: "left" | "right"): Enum.VibrationMotor
			local hand = if side == "left" then Enum.VibrationMotor.LeftHand else Enum.VibrationMotor.RightHand
			local ok, supported = pcall(function()
				return HapticService:IsMotorSupported(Enum.UserInputType.Gamepad1, hand)
			end)
			if ok and supported then
				return hand
			end
			return if side == "left" then Enum.VibrationMotor.Large else Enum.VibrationMotor.Small
		end
		motors = { left = pick("left"), right = pick("right") }
		state.motors = motors
	end
	local chosen = motors :: { left: Enum.VibrationMotor, right: Enum.VibrationMotor }
	local changed = math.abs(left - state.lastMotorLeft) > 0.03
		or math.abs(right - state.lastMotorRight) > 0.03
		or (left == 0) ~= (state.lastMotorLeft == 0)
		or (right == 0) ~= (state.lastMotorRight == 0)
	if not changed then
		return
	end
	state.lastMotorLeft, state.lastMotorRight = left, right
	pcall(function()
		if HapticService:IsVibrationSupported(Enum.UserInputType.Gamepad1) then
			HapticService:SetMotor(Enum.UserInputType.Gamepad1, chosen.left, left)
			HapticService:SetMotor(Enum.UserInputType.Gamepad1, chosen.right, right)
		end
	end)
end

-- Setup -----------------------------------------------------------------------------------------------------------------

local function listenForPreview()
	local player = Players.LocalPlayer
	-- Studio only: the place creator used to get F4/F5 in published servers too, which parked the camera in the
	-- preview view and looked like a detached free cam (CameraGuard.previewHotkeyAllowed).
	if player == nil or not CameraGuard.previewHotkeyAllowed(RunService:IsStudio()) then
		return
	end
	UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
		if processed then
			return
		end
		if input.KeyCode == Enum.KeyCode.F4 then
			VRSession.setPreview(not state.preview)
		elseif state.preview and input.KeyCode == Enum.KeyCode.F5 then
			state.previewGrab = not state.previewGrab
		end
	end)
	UserInputService.InputChanged:Connect(function(input: InputObject)
		if not state.preview or input.UserInputType ~= Enum.UserInputType.MouseMovement then
			return
		end
		local held = UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2)
		UserInputService.MouseBehavior = if held
			then Enum.MouseBehavior.LockCurrentPosition
			else Enum.MouseBehavior.Default
		if held then
			state.previewYaw = math.clamp(state.previewYaw - input.Delta.X * 0.005, -math.pi, math.pi)
			state.previewPitch = math.clamp(state.previewPitch - input.Delta.Y * 0.005, -1.2, 1.2)
		end
	end)
	-- Studio automation drives the preview through player attributes.
	player:GetAttributeChangedSignal("OpenKartVrPreview"):Connect(function()
		VRSession.setPreview(player:GetAttribute("OpenKartVrPreview") == true)
	end)
	player:GetAttributeChangedSignal("OpenKartVrPreviewLook"):Connect(function()
		local look = player:GetAttribute("OpenKartVrPreviewLook")
		if typeof(look) == "Vector2" then
			state.previewYaw, state.previewPitch = math.rad(look.X), math.rad(look.Y)
		end
	end)
end

-- Wire the session to its settings and the pose remote. Safe to call once at client start.
function VRSession.init(getSettings: () -> SettingsSchema.UserSettings, poseRemote: UnreliableRemoteEvent?)
	state.getSettings = getSettings
	state.poseRemote = poseRemote
	-- Roblox's automatic avatar scaling would force an R15-sized HeadScale; OpenKart sets its own ("World scale").
	pcall(function()
		VRService.AutomaticScaling = Enum.VRScaling.Off
	end)
	VRPanels.configure(VRSession.isActive, function(kind: Enum.UserCFrame): CFrame?
		if not userCFrameEnabled(kind) then
			return nil
		end
		local camera = Workspace.CurrentCamera
		if camera ~= nil then
			state.headScale = camera.HeadScale
		end
		return scaled(userCFrame(kind))
	end, function()
		return settings().vr_laser_pointer
	end)
	listenForPreview()
	if poseRemote ~= nil then
		poseRemote.OnClientEvent:Connect(function(kartKey: any, packet: any)
			if type(kartKey) ~= "string" then
				return
			end
			local pose = VRPose.decode(packet)
			if pose ~= nil then
				local driver = state.remoteDrivers[kartKey]
				if driver == nil then
					driver = { pose = pose, at = 0, shown = nil, shownAt = 0 }
					state.remoteDrivers[kartKey] = driver
				end
				driver.pose, driver.at = pose, os.clock()
			end
		end)
	end
end

-- Re-seat: the headset's current position becomes the driver's seat, its heading the kart's forward.
function VRSession.recenter()
	if VRService.VREnabled then
		pcall(function()
			VRService:RecenterUserHeadCFrame()
		end)
	end
	state.neutralPos = nil -- captured from the next frame's headset pose
	VRWheel.reset(state.wheel)
	state.comfort = VRComfort.new()
	VRHaptics.reset(state.haptics)
	state.headTurn = VRHeadTurn.new()
	VRPanels.recenter()
end

local function captureNeutral()
	local head = userCFrame(Enum.UserCFrame.Head)
	-- the preview's mouse look must not become the new forward
	local look = if state.preview then Vector3.new(0, 0, -1) else head.LookVector
	state.neutralPos = head.Position
	state.neutralYaw = math.atan2(-look.X, -look.Z)
end

-- Rigs -------------------------------------------------------------------------------------------------------------------

local function rigFor(visual: any, kartId: string): VRRigApply.Rig
	local rig = state.rigs[visual]
	if rig == nil then
		rig = VRRigApply.create(visual, kartId)
		state.rigs[visual] = rig
	end
	return rig
end

function VRSession.rigOf(visual: any, kartId: string): VRRigApply.Rig
	return rigFor(visual, kartId)
end

-- Input ----------------------------------------------------------------------------------------------------------------------

local SIDES = { Enum.UserCFrame.LeftHand, Enum.UserCFrame.RightHand }

-- Controller poses in the kart's frame (physical: the look-back flip never moves the hands).
local function handPoses(): { CFrame }
	local origin = state.originLocal or CFrame.identity
	return {
		origin * scaled(userCFrame(SIDES[1])),
		origin * scaled(userCFrame(SIDES[2])),
	}
end

-- Called by InputMapper every sample while VR is active. `raw` is the controller state; returns the kart input.
function VRSession.map(raw: VRInput.Raw): MappedInput
	local now = os.clock()
	local dt = math.clamp(now - state.lastSampleAt, 0, 0.1)
	state.lastSampleAt = now
	local cfg = settings()
	local rawGripL = raw.gripL1 or 0
	local rawGripR = raw.gripR1 or 0
	state.grips = {
		if rawGripL > 0.01 then math.clamp(rawGripL, 0, 1) elseif raw.buttons.ButtonL1 then 1 else 0,
		if rawGripR > 0.01 then math.clamp(rawGripR, 0, 1) elseif raw.buttons.ButtonR1 then 1 else 0,
	}
	state.triggers = { raw.triggerL2, raw.triggerR2 }

	local honk = false
	local mount = state.mount
	if mount ~= nil and state.originLocal ~= nil then
		local poses = handPoses()
		local positions = { vec(poses[1].Position), vec(poses[2].Position) }
		local tracked = { userCFrameEnabled(SIDES[1]), userCFrameEnabled(SIDES[2]) }
		if cfg.vr_steering_mode == 0 then
			local hands = {
				VRWheel.projectHand(mount, positions[1], tracked[1], state.grips[1]),
				VRWheel.projectHand(mount, positions[2], tracked[2], state.grips[2]),
			}
			VRWheel.solve(state.wheel, mount, hands, dt, {
				lock = cfg.vr_wheel_lock,
				sensitivity = cfg.vr_wheel_sensitivity,
				deadzone = cfg.vr_wheel_deadzone,
			})
			for side = 1, 2 do
				local held = state.wheel.held[side]
				if held and not state.wasHeld[side] then
					-- a hand stays where it took hold and goes round with the wheel
					state.grabHand[side] = math.deg(math.atan2(hands[side].y, hands[side].x))
					state.grabWheel[side] = state.wheel.angleDeg
				end
				state.wasHeld[side] = held
			end
		else
			VRWheel.reset(state.wheel)
			state.wasHeld = { false, false }
		end
		-- After the wheel: a hand holding the rim does not tap the horn pad.
		local left, right = VRWheel.stepHorn(state.horn, state.wheel, mount, positions, tracked, dt)
		honk = left or right
		state.hornTaps[1] = state.hornTaps[1] or left
		state.hornTaps[2] = state.hornTaps[2] or right
	end

	local context: VRInput.Context = {
		steeringMode = cfg.vr_steering_mode,
		recenterButton = cfg.vr_recenter_button,
		wheelSteer = state.wheel.steer, -- includes the spring back after letting go
		headTurnedBack = state.headTurn.lookingBack,
	}
	local out = VRInput.map(raw, context)
	if out.recenterHeld then
		local since = state.recenterSince or now
		state.recenterSince = since
		if now - since >= VRInput.RECENTER_HOLD_SECONDS then
			state.recenterSince = math.huge -- once per hold
			VRSession.recenter()
		end
	else
		state.recenterSince = nil
	end
	-- Drift is its own button (X); a press made just before steering into the corner is buffered (VRDrift).
	local drift = VRDrift.step(state.drift, out.driftHeld, out.steer, now)
	state.driftEngaged = drift
	state.lookBackButton = out.lookBackButton
	return {
		kartInput = {
			accel = out.accel,
			brake = out.brake,
			steer = out.steer,
			drift = drift,
			nitro = out.nitro,
			fire = out.fire,
			lookBack = out.lookBackItems,
		},
		reset = out.rescue,
		grantNitro = false,
		lookBack = out.lookBackButton,
		honk = honk,
	}
end

-- Frame ----------------------------------------------------------------------------------------------------------------------

local function eulerOf(cf: CFrame): { number }
	local x, y, z = cf:ToEulerAnglesYXZ()
	return { math.deg(y), math.deg(x), math.deg(z) }
end

local function applyHardware(pointing: boolean, drawsHands: boolean)
	pcall(function()
		VRService.AutomaticScaling = Enum.VRScaling.Off
		VRService.LaserPointer = if pointing then Enum.VRLaserPointerMode.Pointer else Enum.VRLaserPointerMode.Disabled
		VRService.ControllerModels = if not pointing and drawsHands
			then Enum.VRControllerModelMode.Disabled
			else Enum.VRControllerModelMode.Transparent
		VRService.FadeOutViewOnCollision = false -- the seated head is inside the kart
	end)
end

-- Where a hand holding the rim is, in the kart's frame: locked to the wheel, palm wrapping cleanly around the rim.
local function gripCFrame(mount: VRWheel.Mount, side: number, angleDeg: number): CFrame
	local rimDeg = VRWheel.grabAngle(state.grabHand[side], state.grabWheel[side], angleDeg)
	local point = VRWheel.rimPoint(mount, rimDeg)
	local radial = v3(vector.normalize(point - mount.center))
	local normal = v3(mount.normal)
	local at = v3(point) + normal * (0.012 * mount.scale)
	local forward = (-normal - radial * 0.15).Unit
	return CFrame.lookAt(at, at + forward, radial)
end

-- The wheel the hands work: the model's own when it is a plausible cockpit wheel, else one in front of the driver.
local function mountFor(rig: VRRigApply.Rig, eye: Vector3, k: number): (VRWheel.Mount, boolean)
	local center, radius = VRRigApply.kartWheel(rig, eye, k)
	local own = center ~= nil
	local ring = radius or VRWheel.RADIUS * k
	local at = center
		or VRRigApply.reachableWheel(rig, eye + Vector3.new(0, -VRWheel.WHEEL_DOWN, -VRWheel.WHEEL_FWD) * k, ring)
	return VRWheel.mount(vec(at), vec(eye), ring, k), own
end

local function makePuck(): { part: Part, gui: SurfaceGui, armed: { boolean } }?
	local player = Players.LocalPlayer
	local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return nil
	end
	local part = Instance.new("Part")
	part.Name = "OpenKartVrMenuButton"
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Color = Color3.new(0.11, 0.115, 0.135)
	part.Parent = Workspace
	local gui = Instance.new("SurfaceGui")
	gui.Name = "OpenKartVrMenuButton"
	gui.Adornee = part
	gui.Face = Enum.NormalId.Front
	gui.LightInfluence = 0
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(160, 96)
	gui.ResetOnSpawn = false
	local button = Instance.new("TextButton")
	button.Size = UDim2.fromScale(1, 1)
	button.BackgroundColor3 = Color3.new(0.085, 0.105, 0.155)
	button.BorderSizePixel = 0
	button.Font = Enum.Font.GothamBold
	button.Text = "MENU"
	button.TextColor3 = Color3.new(0.95, 0.97, 1.0)
	button.TextSize = 44
	button.Activated:Connect(function()
		HudState.requestPause()
	end)
	button.Parent = gui
	gui.Parent = playerGui
	return { part = part, gui = gui, armed = { false, false } }
end

-- A "MENU" button left of the dashboard: Roblox keeps the Quest's menu button for itself, so a hand tap (or the
-- laser) opens the pause menu.
local function updatePuck(origin: CFrame, eye: Vector3, k: number, hands: { CFrame }, tracked: { boolean })
	local puck = state.puck or makePuck()
	state.puck = puck
	if puck == nil then
		return
	end
	local at = eye + Vector3.new(-0.22, -0.19, -0.46) * k
	puck.part.Size = Vector3.new(0.065, 0.04, 0.012) * k
	puck.part.CFrame = origin * CFrame.lookAt(at, eye)
	for side = 1, 2 do
		local distance = (hands[side].Position - at).Magnitude
		if not tracked[side] or state.wheel.held[side] then
			puck.armed[side] = false
		elseif distance > 0.09 * k then
			puck.armed[side] = true
		elseif distance < 0.045 * k and puck.armed[side] then
			puck.armed[side] = false
			HudState.requestPause()
		end
	end
end

local function destroyCockpit()
	VRHudBridge.set("flat", nil) -- takes the mini-map back before the dashboard goes
	VRHudBridge.setRearFire(false)
	if state.dash ~= nil then
		VRDash.destroy(state.dash)
		state.dash = nil
	end
	state.mirrors = VRMirrors.update(state.mirrors, nil)
	if state.hands ~= nil then
		VRHands.destroy(state.hands)
		state.hands = nil
	end
	if state.fx ~= nil then
		VRComfortFx.destroy(state.fx)
		state.fx = nil
	end
	if state.puck ~= nil then
		state.puck.gui:Destroy()
		state.puck.part:Destroy()
		state.puck = nil
	end
end

-- Per render frame while racing. Writes the camera, poses the driver, lays out the cockpit and sends the pose.
function VRSession.frame(input: FrameInput)
	if not VRSession.isActive() then
		return
	end
	local camera = Workspace.CurrentCamera
	if camera == nil then
		return
	end
	local now = os.clock()
	local dt = math.clamp(input.dt, 1 / 240, 0.1)
	local cfg = settings()
	local k = VRSettingsModel.rigScale(cfg)
	state.headScale = VRSettingsModel.headScale(cfg)
	local rig = rigFor(input.visual, input.kartId)
	if state.localRig ~= nil and state.localRig ~= rig then
		VRWheel.reset(state.wheel)
	end
	state.localRig = rig
	state.inRace = true
	local kartCf = input.kartCf

	if now - state.lastFrameAt > 0.5 then
		state.neutralPos = nil
		state.comfort = VRComfort.new()
		state.jolt = VRComfort.newJolt()
		state.lastPos, state.lastLook = nil, nil
	end
	state.lastFrameAt = now
	if state.neutralPos == nil then
		captureNeutral()
	end
	local neutralPos = state.neutralPos :: Vector3

	-- Chassis motion, from the drawn kart (teleports such as rescues are not motion).
	local velocity = Vector3.zero
	local yawRate = 0
	local lastPos, lastLook = state.lastPos, state.lastLook
	if lastPos ~= nil and (kartCf.Position - lastPos).Magnitude < 20 then
		velocity = (kartCf.Position - lastPos) / dt
	end
	local look = kartCf.LookVector
	if lastLook ~= nil then
		local a, b = Vector2.new(lastLook.X, lastLook.Z), Vector2.new(look.X, look.Z)
		if a.Magnitude > 0.1 and b.Magnitude > 0.1 then
			yawRate = math.asin(math.clamp(a.Unit:Cross(b.Unit), -1, 1)) / dt
		end
	end
	state.lastPos, state.lastLook = kartCf.Position, look

	VRComfort.stepJolt(state.jolt, {
		forwardSpeed = velocity:Dot(look),
		verticalSpeed = velocity.Y,
		grounded = input.onGround,
		offRoad = input.offRoad,
	}, dt)

	local eye = VRRigApply.eye(rig, cfg.vr_seat_height, k, cfg.vr_seat_forward)
	local eyeWorld = kartCf:PointToWorldSpace(eye)
	local view = VRComfort.update(state.comfort, dt, {
		velocity = vec(velocity),
		animation = input.kartAnimation,
		right = vec(kartCf.RightVector),
		up = vec(kartCf.UpVector),
		forward = vec(look),
		origin = vec(kartCf.Position),
		anchor = vec(eyeWorld),
	}, cfg)
	local jolt = VRComfort.joltOffset(state.jolt, cfg.vr_bumps, cfg.vr_reduce_effects, k)
	local seat = CFrame.fromMatrix(eyeWorld + v3(view.offset), v3(view.right), v3(view.up), -v3(view.forward))
		* CFrame.new(0, jolt, 0)

	-- Camera origin: the real head sits at the driver's eye, its neutral heading along the kart. The look-back
	-- button adds half a turn about the eye (the rig below never sees it).
	local headset = CFrame.Angles(0, -state.neutralYaw, 0) * CFrame.new(-neutralPos * state.headScale)
	local originNoFlip = seat * headset
	local origin = if state.lookBackButton then seat * CFrame.Angles(0, math.pi, 0) * headset else originNoFlip
	camera.CameraType = Enum.CameraType.Scriptable
	camera.HeadLocked = true
	camera.HeadScale = state.headScale
	local headCf = scaled(userCFrame(Enum.UserCFrame.Head))
	if state.preview then
		camera.FieldOfView = 90
		camera.CFrame = origin * headCf -- a flat screen does not apply the head itself
	else
		camera.CFrame = origin
	end
	state.lastKartCf = kartCf
	state.originLocal = kartCf:ToObjectSpace(originNoFlip)

	local headWorld = originNoFlip * headCf
	local headTracked = userCFrameEnabled(Enum.UserCFrame.Head)
	local gaze = headWorld.LookVector
	VRHeadTurn.step(
		state.headTurn,
		{ x = look.X, y = look.Y, z = look.Z },
		if headTracked then { x = gaze.X, y = gaze.Y, z = gaze.Z } else nil,
		cfg.vr_lookback_yaw
	)
	VRHudBridge.setRearFire(state.headTurn.lookingBack)

	-- Wheel and hands, in the kart frame.
	local mount, ownWheel = mountFor(rig, eye, k)
	if state.mount == nil or not VRWheel.sameMount(state.mount, mount) then
		VRWheel.reset(state.wheel)
		state.wasHeld = { false, false }
	end
	state.mount = mount
	local wheelMode = cfg.vr_steering_mode == 0
	local hands = handPoses()
	local tracked = { userCFrameEnabled(SIDES[1]), userCFrameEnabled(SIDES[2]) }
	if state.preview then
		state.wheel.angleDeg = input.steer * cfg.vr_wheel_lock
		state.wheel.held = { state.previewGrab, state.previewGrab }
		state.grabHand, state.grabWheel = { 180, 0 }, { 0, 0 }
	end

	local pose = VRPose.new()
	pose.headTracked = headTracked
	pose.head = eulerOf(kartCf:ToObjectSpace(headWorld).Rotation)
	local shownHands: { CFrame } = {}
	for side, hand in { pose.left, pose.right } do
		local held = wheelMode and state.wheel.held[side] == true
		local cf = if held then gripCFrame(mount, side, state.wheel.angleDeg) else hands[side]
		shownHands[side] = cf
		local rel = cf.Position - rig.seatLocal
		hand.tracked = held or tracked[side]
		hand.onWheel = held
		hand.pos = { rel.X, rel.Y, rel.Z }
		hand.rot = eulerOf(cf.Rotation)
		hand.grip = state.grips[side]
		hand.trigger = state.triggers[side]
	end
	pose.wheelDeg = if wheelMode then state.wheel.angleDeg else 0
	local clean = VRPose.sanitize(pose)

	local hud = HudState.get()
	local isPointing = hud.isPaused or hud.raceFinished or VRKeyboard.isOpen()
	-- The driver: pose the character (its head hidden from this camera), or draw gloves where there are no arms.
	local headOffset = kartCf:PointToObjectSpace(headWorld.Position) - eye
	VRRigApply.apply(rig, {
		pose = clean,
		seatLocal = rig.seatLocal,
		lean = Vector3.new(
			math.clamp(headOffset.X * 0.35, -0.04, 0.04),
			0,
			math.clamp(headOffset.Z * 0.25, -0.04, 0.04)
		),
		hideHead = true,
		turnHead = false,
		steerWheel = wheelMode,
		pointing = isPointing,
	})
	VRRigApply.setLocalHidden(rig, true)

	local drawsGloves = VRRules.showLocalHands(rig.result, true)
	local drawsWheel = wheelMode and not ownWheel
	if drawsGloves or drawsWheel then
		local gloves = state.hands or VRHands.create()
		state.hands = gloves
		-- Tint fallback sleeves to match the selected kart's primary body colour when available.
		local accent: Color3? = nil
		if input.visual ~= nil and type(input.visual.staticParts) == "table" then
			local largestVol = 0
			for _, sp in input.visual.staticParts do
				local part = sp.part
				if part ~= nil and part.Transparency < 0.9 then
					local vol = part.Size.X * part.Size.Y * part.Size.Z
					if vol > largestVol then
						largestVol = vol
						accent = part.Color
					end
				end
			end
		end
		VRHands.setKartTint(gloves, accent)
		local poses: { [number]: VRCockpitLayout.HandPose? } = {}
		if drawsGloves then
			for side = 1, 2 do
				if tracked[side] or state.wheel.held[side] then
					local cf = shownHands[side]
					local onWheel = state.wheel.held[side] == true
					local grip = if onWheel then 1 else state.grips[side]
					local handPointing = isPointing and side == 2 and not onWheel
					local thumbCurl = if handPointing then math.max(grip * 0.55, 0.35) else grip * 0.55
					local indexCurl = if onWheel
						then math.max(state.triggers[side], 0.9)
						elseif handPointing then math.max(state.triggers[side] * 0.6, 0.05)
						else math.max(state.triggers[side], grip)
					local lowerCurl = if handPointing then math.max(grip, 0.72) else grip
					poses[side] = {
						pos = vec(cf.Position),
						right = vec(cf.RightVector),
						up = vec(cf.UpVector),
						fwd = vec(cf.LookVector),
						curl = { thumbCurl, indexCurl, lowerCurl, lowerCurl, lowerCurl },
					}
				end
			end
		end
		VRHands.update(gloves, kartCf, poses, eye, k)
		VRHands.updateWheel(gloves, kartCf, if drawsWheel then mount else nil, state.wheel.angleDeg)
	elseif state.hands ~= nil then
		VRHands.destroy(state.hands)
		state.hands = nil
	end

	-- Cockpit: dashboard, menu button, mirrors, HUD panels.
	if cfg.vr_hud_mode == 0 then
		local dash = state.dash or VRDash.create()
		state.dash = dash
		if dash ~= nil then
			VRDash.update(dash, kartCf, {
				eye = vec(eye),
				k = k,
				scale = cfg.vr_hud_scale,
				height = cfg.vr_hud_height,
				distance = cfg.vr_hud_distance,
				wheelCenter = mount.center,
				fitDistance = rig.dashFit.distance,
				fitRaise = rig.dashFit.raise,
			}, hud.raceElapsedSec)
			VRHudBridge.set("dash", dash.mapHost)
		end
	else
		VRHudBridge.set(if cfg.vr_hud_mode == 1 then "floating" else "off", nil)
		if state.dash ~= nil then
			VRDash.destroy(state.dash)
			state.dash = nil
		end
	end
	updatePuck(kartCf, eye, k, hands, tracked)
	state.mirrors = VRMirrors.update(state.mirrors, {
		mode = cfg.vr_mirrors,
		quality = cfg.vr_mirror_quality,
		rate = cfg.vr_mirror_update,
		layout = {
			eye = vec(eye),
			k = k,
			height = cfg.vr_mirror_height,
			tilt = cfg.vr_mirror_tilt,
			kartWidth = rig.kartWidth,
			kartLength = rig.kartLength,
		},
		origin = kartCf,
		localKart = input.visual,
		remoteVisuals = input.remoteVisuals,
		flyableInstances = input.flyableInstances,
	})
	VRPanels.setRace({
		origin = kartCf,
		eye = eye,
		k = k,
		hudMode = cfg.vr_hud_mode,
		hudScale = cfg.vr_hud_scale,
		hudHeight = cfg.vr_hud_height,
		hudDistance = cfg.vr_hud_distance,
		hudOpacity = cfg.vr_hud_opacity,
		results = hud.raceFinished,
		puckPart = (if state.puck ~= nil and not isPointing then state.puck.part else nil) :: BasePart?,
	})

	-- Comfort.
	local speedFraction = input.speedMps / math.max(1, input.maxSpeedMps)
	state.motion = VRComfort.stepMotion(state.motion, {
		speedFraction = speedFraction,
		yawRate = yawRate,
		drifting = input.drifting,
		grounded = input.onGround,
		bumpSpeed = state.jolt.vy,
	}, dt)
	local fx = state.fx or VRComfortFx.create()
	state.fx = fx
	local shownHead = origin * headCf
	VRComfortFx.update(
		fx,
		shownHead,
		k,
		VRComfort.vignette(cfg.vr_vignette, state.motion, state.comfort.spinDarkness),
		VRComfort.blink(state.comfort, cfg.vr_crash_fade)
	)
	VRComfortFx.updateMarks(fx, cfg.vr_reference_marks, seat.Position, v3(view.forward), k)
	VRWind.update(dt, math.abs(speedFraction), cfg.vr_wind_volume * input.sfxVolume, input.shielded)

	applyHardware(hud.isPaused or hud.raceFinished or VRKeyboard.isOpen(), rig.result ~= nil or drawsGloves)

	-- Haptics.
	local impact = state.jolt.impact
	state.jolt.impact = 0
	if input.itemHit and not state.wasHit then
		impact = 1
	end
	state.wasHit = input.itemHit
	local left, right = VRHaptics.step(state.haptics, {
		wheelMode = wheelMode,
		held = state.wheel.held,
		wheelAngle = state.wheel.angleDeg,
		wheelLock = cfg.vr_wheel_lock,
		roughness = state.jolt.roughness,
		drifting = input.drifting,
		driftReady = input.skidTier > 0,
		speedMps = input.speedMps,
		boosting = input.nitroActive or input.zipperTriggered,
		impact = impact,
		horn = state.hornTaps,
	}, dt, cfg.vr_haptics)
	state.hornTaps = { false, false }
	setMotors(left, right)

	-- Replicate the pose of a character that can be posed.
	local remote = state.poseRemote
	if remote ~= nil and VRRules.replicatesPose(rig.class) then
		local interval = 1 / VRTuning.POSE_SEND_HZ
		if now - state.lastSentAt >= interval then
			local last = state.lastSent
			if last == nil or VRPose.differs(last, clean) or now - state.lastSentAt > 0.5 then
				state.lastSent = clean
				state.lastSentAt = now
				remote:FireServer(VRPose.encode(clean))
			end
		end
	end
end

-- Remote drivers ---------------------------------------------------------------------------------------------------------------

-- Pose another player's kart from their last VR pose; gives the joints back to the animation once it goes stale.
function VRSession.applyRemote(visual: any, kartKey: string, kartId: string)
	local driver = state.remoteDrivers[kartKey]
	if driver == nil then
		return
	end
	local now = os.clock()
	local rig = rigFor(visual, kartId)
	if now - driver.at > VRTuning.POSE_STALE_SECONDS then
		VRRigApply.release(rig)
		state.remoteDrivers[kartKey] = nil
		return
	end
	if not VRRules.replicatesPose(rig.class) then
		return
	end
	-- follow the packets smoothly (unreliable, 25 Hz)
	local previous = driver.shown
	local alpha = 1 - math.exp(-VRTuning.POSE_SMOOTH_RATE * math.clamp(now - driver.shownAt, 0, 0.1))
	local shown = if previous ~= nil then VRPose.blend(previous, driver.pose, alpha) else driver.pose
	driver.shown, driver.shownAt = shown, now
	VRRigApply.apply(rig, {
		pose = shown,
		seatLocal = rig.seatLocal,
		lean = nil,
		hideHead = false,
		turnHead = true,
		steerWheel = shown.left.onWheel or shown.right.onWheel,
	})
end

-- Leaving the race (menus, results): hand everything back and restore the menu-friendly VR settings.
function VRSession.idle()
	if not state.inRace then
		return
	end
	state.inRace = false
	local rig = state.localRig
	if rig ~= nil then
		VRRigApply.release(rig)
		VRRigApply.setLocalHidden(rig, false)
	end
	state.localRig = nil
	destroyCockpit()
	VRPanels.setRace(nil)
	VRKeyboard.close()
	VRWind.stop()
	VRHaptics.reset(state.haptics)
	VRWheel.reset(state.wheel)
	state.mount = nil
	state.hornTaps = { false, false }
	setMotors(0, 0)
	state.lookBackButton = false
	state.neutralPos = nil
	state.lastKartCf = nil
	state.originLocal = nil
	state.lastSent = nil
	pcall(function()
		VRService.AutomaticScaling = Enum.VRScaling.Off
		VRService.LaserPointer = Enum.VRLaserPointerMode.Pointer
		VRService.ControllerModels = Enum.VRControllerModelMode.Transparent
	end)
end

-- Diagnostics: the pieces tests and Studio probes read.
function VRSession.debugState()
	local rig = state.localRig
	return {
		preview = state.preview,
		lookingBack = state.headTurn.lookingBack,
		headYawDeg = state.headTurn.yawDeg,
		wheelDeg = state.wheel.angleDeg,
		wheelSteer = state.wheel.steer,
		held = table.clone(state.wheel.held),
		inRace = state.inRace,
		rigClass = if rig ~= nil then rig.class else nil,
		fitResidual = if rig ~= nil then rig.fitResidual else nil,
		seatLocal = if rig ~= nil then rig.seatLocal else nil,
		ownWheel = state.mount ~= nil and rig ~= nil and rig.wheelMesh ~= nil,
		wheelCenter = if state.mount ~= nil then v3(state.mount.center) else nil,
		lastSent = state.lastSent,
	}
end

return VRSession
