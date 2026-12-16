--!strict
-- src/client/vr/VRSession.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Runs the local VR driver: cockpit camera, controller input
-- (wheel grab + thumbsticks), haptics, the seated upper-body pose (local rig, local-only hands, replication to other
-- players) and the physical look-back. Everything is inert unless VRService.VREnabled.
--
-- Frame order (GreyboxKartClient.client.lua):
--   InputMapper.sample -> VRSession.map     steer / pedals / fire from the controllers, wheel stepped on fresh hands
--   KartPresentation.update                 kart + STK driver animation
--   VRSession.frame                         camera, rig, hands, haptics, pose send (after the presentation wrote Bones)
--   VRSession.applyRemote                   other VR drivers' poses, after their presentation update

local HapticService = game:GetService("HapticService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local VRService = game:GetService("VRService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local InputMapper = require("../InputMapper")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local VRCameraMotion = require(Shared.vr.VRCameraMotion)
local VRDrift = require(Shared.vr.VRDrift)
local VRHands = require("./VRHands")
local VRHaptics = require(Shared.vr.VRHaptics)
local VRHeadTurn = require(Shared.vr.VRHeadTurn)
local VRHornPad = require(Shared.vr.VRHornPad)
local VRInput = require(Shared.vr.VRInput)
local VRPanels = require("./VRPanels")
local VRPose = require(Shared.vr.VRPose)
local VRRigApply = require("./VRRigApply")
local VRRules = require(Shared.vr.VRRules)
local VRTuning = require(Shared.vr.VRTuning)
local VRWheel = require(Shared.vr.VRWheel)

local VRSession = {}

export type MappedInput = InputMapper.MappedInput

export type FrameInput = {
	dt: number,
	visual: any, -- KartPresentation.VisualKart (after update)
	kartCf: CFrame,
	steer: number,
	speedMps: number,
	maxSpeedMps: number,
	onGround: boolean,
	suspension: { number },
	skidTier: number,
	nitroActive: boolean,
	zipperTriggered: boolean,
	itemHit: boolean,
}

type HandSample = { cf: CFrame, kartPos: VRWheel.Vec3, tracked: boolean }

type RemotePose = { pose: VRPose.Pose, at: number }

-- Test / diagnostics hook: a provider replaces the headset (Studio has none).
export type Provider = {
	getUserCFrame: (Enum.UserCFrame) -> CFrame,
	isEnabled: (Enum.UserCFrame) -> boolean,
}

local state = {
	forced = false,
	provider = nil :: Provider?,
	getSettings = nil :: (() -> SettingsSchema.UserSettings)?,
	poseRemote = nil :: UnreliableRemoteEvent?,
	neutralPos = nil :: Vector3?,
	neutralYaw = 0,
	lastFrameAt = 0,
	lastKartCf = nil :: CFrame?,
	lastOrigin = nil :: CFrame?, -- camera origin of the previous frame (with the look-back flip)
	lastOriginNoFlip = nil :: CFrame?,
	lastRaw = nil :: VRInput.Raw?,
	lastSampleAt = 0,
	pendingDetents = 0,
	hornPad = VRHornPad.new(),
	pendingHornLeft = false, -- taps waiting for this frame's haptics
	pendingHornRight = false,
	lookBackButton = false,
	headTurn = VRHeadTurn.new(),
	wheel = VRWheel.new(),
	wheelSteer = 0,
	motion = VRCameraMotion.new(),
	haptics = VRHaptics.new(),
	lastY = nil :: number?,
	headScale = VRTuning.HEAD_SCALE,
	drift = VRDrift.new(),
	driftEngaged = false,
	prevRecenterButton = false,
	hands = nil :: VRHands.Hands?,
	rigs = setmetatable({}, { __mode = "k" }) :: any,
	localRig = nil :: VRRigApply.Rig?,
	lastSent = nil :: VRPose.Pose?,
	lastSentAt = 0,
	remotePoses = {} :: { [string]: RemotePose },
	remoteRigs = setmetatable({}, { __mode = "k" }) :: any,
	applying = false,
	motors = nil :: { left: Enum.VibrationMotor, right: Enum.VibrationMotor }?,
	lastMotorLeft = 0,
	lastMotorRight = 0,
	inRace = false,
	connections = {} :: { RBXScriptConnection },
}

-- Activation ---------------------------------------------------------------------------------------------------------

function VRSession.isActive(): boolean
	return state.forced or VRService.VREnabled
end

-- Studio-only: pretend a headset is present, driven by `provider` (nil provider = a neutral seated pose).
function VRSession.force(enabled: boolean, provider: Provider?)
	state.forced = enabled
	state.provider = provider
	state.neutralPos = nil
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

local function settings(): SettingsSchema.VrSettings
	local getter = state.getSettings
	if getter ~= nil then
		return getter().vr
	end
	return SettingsSchema.defaults().vr
end

-- The HeadScale in force: Options -> VR (default 0.30 = 1 stud ~ 1 m), re-read every sample / frame.
local function refreshHeadScale(): number
	state.headScale = SettingsSchema.sanitizeVrHeadScale(settings().headScale)
	return state.headScale
end

-- A headset UserCFrame in the camera origin's frame: rotation as reported, translation scaled by HeadScale.
local function scaled(cf: CFrame): CFrame
	return cf.Rotation + cf.Position * state.headScale
end

local function setupMotors()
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
	state.motors = { left = pick("left"), right = pick("right") }
end

local function setMotors(left: number, right: number)
	local motors = state.motors
	if motors == nil then
		setupMotors()
		motors = state.motors
	end
	if motors == nil then
		return
	end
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
			HapticService:SetMotor(Enum.UserInputType.Gamepad1, (motors :: any).left, left)
			HapticService:SetMotor(Enum.UserInputType.Gamepad1, (motors :: any).right, right)
		end
	end)
end

-- Wire the session to its settings and the pose remote. Safe to call once at client start.
function VRSession.init(getSettings: () -> SettingsSchema.UserSettings, poseRemote: UnreliableRemoteEvent?)
	state.getSettings = getSettings
	state.poseRemote = poseRemote
	-- Roblox's automatic avatar scaling would force an R15-sized HeadScale; OpenKart sets its own (Options -> VR).
	pcall(function()
		VRService.AutomaticScaling = Enum.VRScaling.Off
	end)
	if poseRemote ~= nil then
		table.insert(
			state.connections,
			poseRemote.OnClientEvent:Connect(function(kartKey: any, packet: any)
				if type(kartKey) ~= "string" then
					return
				end
				local pose = VRPose.decode(packet)
				if pose ~= nil then
					state.remotePoses[kartKey] = { pose = pose, at = os.clock() }
				end
			end)
		)
	end
end

-- Re-seat: the headset's current position becomes the driver's seat.
function VRSession.recenter()
	local head = userCFrame(Enum.UserCFrame.Head)
	local look = head.LookVector
	state.neutralPos = head.Position
	-- Yaw of the gaze about +Y; the camera origin is turned by the opposite angle so the neutral gaze is kart-forward.
	state.neutralYaw = math.atan2(-look.X, -look.Z)
	VRWheel.reset(state.wheel)
	VRCameraMotion.reset(state.motion)
	VRHaptics.reset(state.haptics)
	state.headTurn = VRHeadTurn.new()
	VRPanels.recenter()
end

-- Rigs -------------------------------------------------------------------------------------------------------------------

local function rigFor(cache: { [any]: VRRigApply.Rig }, visual: any): VRRigApply.Rig
	local rig = cache[visual]
	if rig == nil then
		rig = VRRigApply.create(visual)
		cache[visual] = rig
	end
	return rig
end

-- The rig class of a kart visual, for diagnostics and tests.
function VRSession.classOf(visual: any): VRRules.RigClass
	return rigFor(state.rigs, visual).class
end

function VRSession.rigOf(visual: any): VRRigApply.Rig
	return rigFor(state.rigs, visual)
end

-- The driver's eye anchor in the kart's frame, for the floating VR mirror; nil unless VR is active.
function VRSession.seatOf(visual: any): Vector3?
	if not VRSession.isActive() then
		return nil
	end
	return rigFor(state.rigs, visual).seatLocal
end

-- The Camera.HeadScale in force (Options -> VR).
function VRSession.headScale(): number
	return refreshHeadScale()
end

-- Input ----------------------------------------------------------------------------------------------------------------------

local function handKartPos(cf: CFrame, kartCf: CFrame): VRWheel.Vec3
	local p = kartCf:PointToObjectSpace(cf.Position)
	return { x = p.X, y = p.Y, z = p.Z }
end

-- Controller poses in the kart's frame, from the previous frame's camera origin (no flip: the physical hands).
local function sampleHands(): { left: HandSample, right: HandSample }?
	local kartCf, origin = state.lastKartCf, state.lastOriginNoFlip
	if kartCf == nil or origin == nil then
		return nil
	end
	local function sample(kind: Enum.UserCFrame): HandSample
		local world = origin * scaled(userCFrame(kind))
		return { cf = world, kartPos = handKartPos(world, kartCf), tracked = userCFrameEnabled(kind) }
	end
	return { left = sample(Enum.UserCFrame.LeftHand), right = sample(Enum.UserCFrame.RightHand) }
end

-- Called by InputMapper every sample while VR is active. `raw` is the controller state; returns the kart input.
function VRSession.map(raw: VRInput.Raw): MappedInput
	local now = os.clock()
	local dt = math.clamp(now - state.lastSampleAt, 0, 0.1)
	state.lastSampleAt = now
	state.lastRaw = raw
	local cfg = settings()
	refreshHeadScale()
	local recenterHeld = raw.buttons.ButtonR3 == true
	if recenterHeld and not state.prevRecenterButton then
		VRSession.recenter()
	end
	state.prevRecenterButton = recenterHeld
	local mode: VRRules.SteeringMode = if cfg.steeringMode == "wheel"
		then "wheel"
		elseif cfg.steeringMode == "stick" then "stick"
		else "both"

	local rig = state.localRig
	local wheelSteer, wheelHeld = 0, false
	local honk = false
	local hands = sampleHands()
	if rig ~= nil and hands ~= nil then
		local frame = VRWheel.makeFrame({ x = rig.wheelLocal.X, y = rig.wheelLocal.Y, z = rig.wheelLocal.Z })
		local sides: { [string]: VRWheel.Hand? } = {
			left = { pos = hands.left.kartPos, gripHeld = raw.buttons.ButtonL1 == true and hands.left.tracked },
			right = { pos = hands.right.kartPos, gripHeld = raw.buttons.ButtonR1 == true and hands.right.tracked },
		}
		local steer, held, crossed = VRWheel.step(state.wheel, frame, sides, VRRules.allowsWheel(mode), dt)
		wheelSteer, wheelHeld = steer, held
		state.pendingDetents += math.abs(crossed)
		-- After the wheel: a hand holding the rim does not tap the horn pad.
		local tapLeft, tapRight = VRHornPad.step(state.hornPad, frame, {
			left = {
				pos = hands.left.kartPos,
				tracked = hands.left.tracked,
				grabbing = state.wheel.grabs.left ~= nil,
			},
			right = {
				pos = hands.right.kartPos,
				tracked = hands.right.tracked,
				grabbing = state.wheel.grabs.right ~= nil,
			},
		}, now)
		honk = tapLeft or tapRight
		state.pendingHornLeft = state.pendingHornLeft or tapLeft
		state.pendingHornRight = state.pendingHornRight or tapRight
	else
		VRWheel.reset(state.wheel)
	end
	state.wheelSteer = wheelSteer

	local context: VRInput.Context = {
		mode = mode,
		wheelSteer = wheelSteer,
		wheelHeld = wheelHeld,
		headTurnedBack = state.headTurn.lookingBack,
	}
	local out = VRInput.map(raw, context)
	-- Drift is its own button (A); a press made just before steering into the corner is buffered (VRDrift).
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

local function applyHardware(racing: boolean, drawsHands: boolean)
	pcall(function()
		VRService.AutomaticScaling = Enum.VRScaling.Off
		VRService.LaserPointer = if racing then Enum.VRLaserPointerMode.Disabled else Enum.VRLaserPointerMode.Pointer
		VRService.ControllerModels = if racing and drawsHands
			then Enum.VRControllerModelMode.Disabled
			else Enum.VRControllerModelMode.Transparent
	end)
end

-- Per render frame while racing. Writes the camera, poses the driver and sends the pose.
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
	local headScale = refreshHeadScale()
	local rig = rigFor(state.rigs, input.visual)
	state.localRig = rig
	state.inRace = true
	local kartCf = input.kartCf

	if state.neutralPos == nil or now - state.lastFrameAt > 0.5 then
		VRSession.recenter()
	end
	state.lastFrameAt = now
	local neutralPos = state.neutralPos :: Vector3

	-- Vertical speed of the kart body for the landing thud.
	local vy = if state.lastY ~= nil then (kartCf.Position.Y - state.lastY) / dt else 0
	state.lastY = kartCf.Position.Y

	local motion = VRCameraMotion.step(state.motion, {
		speedMps = input.speedMps,
		maxSpeedMps = input.maxSpeedMps,
		steer = input.steer,
		onGround = input.onGround,
		vyMps = vy,
		suspension = input.suspension,
		skidTier = input.skidTier,
	}, dt, cfg.cameraMotion)

	-- Camera origin: the real head sits at the driver's eye. Yaw so the neutral gaze is kart-forward; the look-back
	-- button adds half a turn about the eye (the rig below never sees it).
	local eye = CFrame.new(rig.seatLocal)
		* CFrame.Angles(math.rad(motion.pitchDeg), 0, math.rad(motion.rollDeg))
		* CFrame.new(0, motion.y, 0)
	local yaw = CFrame.Angles(0, -state.neutralYaw, 0) * CFrame.new(-neutralPos * headScale)
	local originNoFlip = kartCf * eye * yaw
	local origin = if state.lookBackButton then kartCf * eye * CFrame.Angles(0, math.pi, 0) * yaw else originNoFlip
	camera.CameraType = Enum.CameraType.Scriptable
	camera.HeadLocked = true
	camera.HeadScale = headScale
	camera.CFrame = origin
	state.lastKartCf = kartCf
	state.lastOrigin = origin
	state.lastOriginNoFlip = originNoFlip

	-- The race HUD rides on a compact dash below the steering wheel (windshield stays clear).
	VRPanels.placeDash(kartCf, rig.seatLocal, rig.wheelLocal)

	-- Head, hands, wheel in the kart frame (physical, unflipped).
	local headKartCf = kartCf:ToObjectSpace(originNoFlip * scaled(userCFrame(Enum.UserCFrame.Head)))
	local headTracked = userCFrameEnabled(Enum.UserCFrame.Head)
	local forward = kartCf.LookVector
	local look = (originNoFlip * scaled(userCFrame(Enum.UserCFrame.Head))).LookVector
	VRHeadTurn.step(
		state.headTurn,
		{ x = forward.X, y = forward.Y, z = forward.Z },
		if headTracked then { x = look.X, y = look.Y, z = look.Z } else nil
	)

	local leftCf = userCFrame(Enum.UserCFrame.LeftHand)
	local rightCf = userCFrame(Enum.UserCFrame.RightHand)
	local leftTracked = userCFrameEnabled(Enum.UserCFrame.LeftHand)
	local rightTracked = userCFrameEnabled(Enum.UserCFrame.RightHand)
	local leftKart = kartCf:ToObjectSpace(originNoFlip * scaled(leftCf))
	local rightKart = kartCf:ToObjectSpace(originNoFlip * scaled(rightCf))

	local pose = VRPose.new()
	pose.headTracked = headTracked
	pose.head = eulerOf(headKartCf.Rotation)
	local function fillHand(hand: VRPose.Hand, cf: CFrame, tracked: boolean, onWheel: boolean)
		local rel = cf.Position - rig.seatLocal
		hand.tracked = tracked
		hand.onWheel = onWheel
		hand.pos = { rel.X, rel.Y, rel.Z }
		hand.rot = eulerOf(cf.Rotation)
	end
	fillHand(pose.left, leftKart, leftTracked, state.wheel.grabs.left ~= nil)
	fillHand(pose.right, rightKart, rightTracked, state.wheel.grabs.right ~= nil)
	pose.wheelDeg = state.wheel.angleDeg
	local clean = VRPose.sanitize(pose)

	-- Local driver: pose the character (head hidden from the camera) or draw local-only gloves.
	local class: VRRules.RigClass = rig.class
	if class == "ik" or class == "headOnly" then
		VRRigApply.apply(rig, clean, kartCf, VRRules.hideLocalHead(class, true))
	elseif class == "rigidDriver" then
		VRRigApply.setRigidDriverHidden(rig, true)
	end
	local drawsHands = VRRules.showLocalHands(class, true)
	if drawsHands then
		local hands: VRHands.Hands = state.hands or VRHands.create()
		state.hands = hands
		VRHands.setVisible(hands, true, not rig.hasOwnWheel)
		VRHands.updateHands(
			hands,
			if leftTracked then origin * scaled(leftCf) else nil,
			if rightTracked then origin * scaled(rightCf) else nil
		)
		if not rig.hasOwnWheel then
			local wheelFrame = VRWheel.makeFrame({ x = rig.wheelLocal.X, y = rig.wheelLocal.Y, z = rig.wheelLocal.Z })
			local up = Vector3.new(wheelFrame.up.x, wheelFrame.up.y, wheelFrame.up.z)
			local wheelCf = kartCf
				* CFrame.fromMatrix(rig.wheelLocal, Vector3.new(1, 0, 0), up, Vector3.new(1, 0, 0):Cross(up))
			VRHands.updateWheel(hands, wheelCf, state.wheel.angleDeg, VRTuning.CHARACTERLESS_WHEEL_RADIUS)
		end
	elseif state.hands ~= nil then
		VRHands.setVisible(state.hands, false, false)
	end
	applyHardware(true, drawsHands or class == "ik")

	-- Haptics.
	local detents = state.pendingDetents
	state.pendingDetents = 0
	local left, right = VRHaptics.step(state.haptics, {
		skidTier = input.skidTier,
		driftEngaged = state.driftEngaged,
		nitroActive = input.nitroActive,
		zipperTriggered = input.zipperTriggered,
		itemHit = input.itemHit,
		hornLeft = state.pendingHornLeft,
		hornRight = state.pendingHornRight,
		roughness = motion.roughness,
		landingSpeed = motion.landingSpeed,
		wheelDetents = detents,
		leftOnWheel = state.wheel.grabs.left ~= nil,
		rightOnWheel = state.wheel.grabs.right ~= nil,
	}, dt, cfg.haptics)
	state.pendingHornLeft, state.pendingHornRight = false, false
	setMotors(left, right)

	-- Replicate the pose of a character that can be posed.
	local remote = state.poseRemote
	if remote ~= nil and VRRules.replicatesPose(class) and rig.class ~= "characterless" then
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
function VRSession.applyRemote(visual: any, kartKey: string)
	local entry = state.remotePoses[kartKey]
	local rig = state.remoteRigs[visual]
	if entry == nil then
		return
	end
	local now = os.clock()
	if now - entry.at > VRTuning.POSE_STALE_SECONDS then
		if rig ~= nil then
			VRRigApply.release(rig)
		end
		state.remotePoses[kartKey] = nil
		return
	end
	if rig == nil then
		rig = VRRigApply.create(visual)
		state.remoteRigs[visual] = rig
	end
	if VRRules.replicatesPose(rig.class) then
		VRRigApply.apply(rig, entry.pose, visual.originCf, false)
	end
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
		VRRigApply.setRigidDriverHidden(rig, false)
	end
	if state.hands ~= nil then
		VRHands.destroy(state.hands)
		state.hands = nil
	end
	VRHaptics.reset(state.haptics)
	VRHornPad.reset(state.hornPad)
	state.pendingHornLeft, state.pendingHornRight = false, false
	setMotors(0, 0)
	state.lookBackButton = false
	state.neutralPos = nil
	state.lastKartCf = nil
	state.lastOrigin = nil
	state.lastOriginNoFlip = nil
	state.lastSent = nil
	pcall(function()
		VRService.AutomaticScaling = Enum.VRScaling.Off
		VRService.LaserPointer = Enum.VRLaserPointerMode.Pointer
		VRService.ControllerModels = Enum.VRControllerModelMode.Transparent
	end)
end

-- Diagnostics: the pieces tests and Studio probes read.
function VRSession.debugState()
	return {
		lookingBack = state.headTurn.lookingBack,
		headYawDeg = state.headTurn.yawDeg,
		wheelDeg = state.wheel.angleDeg,
		wheelSteer = state.wheelSteer,
		grabbing = state.wheel.grabbing,
		inRace = state.inRace,
		rigClass = if state.localRig ~= nil then state.localRig.class else nil,
		lastSent = state.lastSent,
	}
end

return VRSession
