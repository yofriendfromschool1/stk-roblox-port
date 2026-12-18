--!strict
-- src/client/vr/VRPointer.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_pointer.cpp:L40-L260: a tapered laser from the right controller's aim
-- pose with a glowing reticle where it meets a menu or the keyboard. Only drawn over those, never while driving.
-- Clicking stays with Roblox's own VR pointer (a script cannot press a GuiButton); this is the STK look on top of the
-- same aim (docs/divergences.md "VR support").

local HapticService = game:GetService("HapticService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local VRParts = require("./VRParts")

local VRPointer = {}

local COLOR = Color3.new(0.45, 0.78, 1.0)
local COLOR_DOWN = Color3.new(0.95, 0.95, 1.0)
local DOT = Color3.new(0.92, 0.97, 1.0)
local DOT_DOWN = Color3.new(1.0, 0.72, 0.25)

type State = {
	folder: Folder,
	anchor: Part,
	from: Attachment,
	to: Attachment,
	beam: Beam,
	dot: Part,
	down: boolean,
	pulse: number,
	over: BasePart?,
}

local state: State? = nil

-- A short buzz on one hand (the menus' hover tick and click).
function VRPointer.pulse(amplitude: number, seconds: number)
	pcall(function()
		if HapticService:IsVibrationSupported(Enum.UserInputType.Gamepad1) then
			local motor = if HapticService:IsMotorSupported(Enum.UserInputType.Gamepad1, Enum.VibrationMotor.RightHand)
				then Enum.VibrationMotor.RightHand
				else Enum.VibrationMotor.Small
			HapticService:SetMotor(Enum.UserInputType.Gamepad1, motor, amplitude)
			task.delay(seconds, function()
				HapticService:SetMotor(Enum.UserInputType.Gamepad1, motor, 0)
			end)
		end
	end)
end

local function create(): State
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartVrPointer"
	folder.Parent = Workspace
	local anchor = VRParts.new(folder, "Origin")
	anchor.Transparency = 1
	anchor.Size = Vector3.one * 0.01
	local from, to = Instance.new("Attachment"), Instance.new("Attachment")
	from.Parent, to.Parent = anchor, anchor
	local beam = Instance.new("Beam")
	beam.Attachment0, beam.Attachment1 = from, to
	beam.FaceCamera = true
	beam.LightEmission = 1
	beam.LightInfluence = 0
	beam.Segments = 12
	beam.Parent = anchor
	local dot = VRParts.new(folder, "Reticle", nil, Enum.PartType.Ball)
	dot.Material = Enum.Material.Neon
	return {
		folder = folder,
		anchor = anchor,
		from = from,
		to = to,
		beam = beam,
		dot = dot,
		down = false,
		pulse = 0,
		over = nil,
	}
end

local function triggerValue(): number
	local ok, inputs = pcall(function()
		return UserInputService:GetGamepadState(Enum.UserInputType.Gamepad1)
	end)
	if ok then
		for _, input in inputs do
			if input.KeyCode == Enum.KeyCode.ButtonR2 then
				return input.Position.Z
			end
		end
	end
	return 0
end

-- Where `origin + t * direction` meets the front face of a screen part, if inside it.
local function hit(part: BasePart, origin: Vector3, direction: Vector3): number?
	local o = part.CFrame:PointToObjectSpace(origin)
	local d = part.CFrame:VectorToObjectSpace(direction)
	if d.Z <= 1e-4 then
		return nil -- pointing away from, or along, the face (Front = -Z)
	end
	local t = (-part.Size.Z * 0.5 - o.Z) / d.Z
	if t <= 0 then
		return nil
	end
	local at = o + d * t
	if math.abs(at.X) > part.Size.X * 0.5 or math.abs(at.Y) > part.Size.Y * 0.5 then
		return nil
	end
	return t
end

function VRPointer.hide()
	local s = state
	if s ~= nil then
		state = nil
		s.folder:Destroy()
	end
end

-- Once per render frame while a menu, keyboard, or hover-only cockpit button is up. `aim` is the right controller's
-- aim pose (world), nil when untracked. `hoverOnly` parts only reveal the beam when the ray directly hits one.
function VRPointer.update(aim: CFrame?, screens: { BasePart }, k: number, dt: number, hoverOnly: { BasePart }?)
	local hasHoverOnly = hoverOnly ~= nil and #hoverOnly > 0
	if aim == nil or (#screens == 0 and not hasHoverOnly) then
		VRPointer.hide()
		return
	end
	local origin, direction = aim.Position, aim.LookVector
	local length = 3.5 * k
	local over: BasePart? = nil
	for _, screen in screens do
		local t = hit(screen, origin, direction)
		if t ~= nil and t < length then
			length, over = t, screen
		end
	end
	if hoverOnly ~= nil then
		for _, screen in hoverOnly do
			local t = hit(screen, origin, direction)
			if t ~= nil and t < length then
				length, over = t, screen
			end
		end
	end
	local hasHit = over ~= nil
	if #screens == 0 and not hasHit then
		VRPointer.hide()
		return
	end
	local s = state or create()
	state = s
	local trigger = triggerValue()
	local was = s.down
	s.down = if was then trigger > 0.3 else trigger > 0.7
	if hasHit and over ~= s.over then
		VRPointer.pulse(0.12, 0.01)
	end
	if hasHit and s.down and not was then
		VRPointer.pulse(0.3, 0.025)
		s.pulse = 0.12
	end
	s.over = over
	s.pulse = math.max(0, s.pulse - dt)

	s.anchor.CFrame = aim
	s.from.Position = Vector3.new(0, 0, -0.03 * k)
	s.to.Position = Vector3.new(0, 0, -math.max(0.04 * k, length))
	s.beam.Width0 = 0.011 * k
	s.beam.Width1 = 0.008 * k
	s.beam.Color = ColorSequence.new(if s.down then COLOR_DOWN else COLOR)
	-- brighter towards what it hits, fading out into nothing on a miss; stronger while pressed
	local strength = (if hasHit then 1 else 0.35) * (if s.down then 1.25 else 1)
	local points = {}
	for i = 0, 4 do
		local u = i / 4
		local alpha = if hasHit then 0.20 + 0.70 * u * u else 0.55 * (1 - u) * (1 - u)
		table.insert(points, NumberSequenceKeypoint.new(u, 1 - math.clamp(alpha * strength, 0, 1)))
	end
	s.beam.Transparency = NumberSequence.new(points)

	local radius = 0.013 * math.clamp(length / k, 0.6, 1.8) * k
	radius *= if s.down then 0.75 else 1 + 2.5 * s.pulse
	if not hasHit then
		radius *= 0.7
	end
	s.dot.Size = Vector3.one * (radius * 2)
	s.dot.Color = if s.down then DOT_DOWN else DOT
	s.dot.Transparency = if hasHit then 0 else 0.6
	s.dot.CFrame = CFrame.new(origin + direction * math.max(0, length - 0.0025 * k))
end

return VRPointer
