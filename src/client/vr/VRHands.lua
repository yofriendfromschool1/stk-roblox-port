--!strict
-- src/client/vr/VRHands.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). First-person karting mittens and a cockpit steering wheel for karts
-- whose character cannot be posed (no head / arm bones, or no character at all). Every part is created by this client
-- and parented under the local camera, so the server and other players never see them: nothing here replicates.

local Workspace = game:GetService("Workspace")

local VRHands = {}

export type Glove = {
	palm: Part, -- featureless mitten: a single block
}

export type Hands = {
	folder: Folder,
	left: Glove,
	right: Glove,
	wheelParts: { Part },
	wheelRadius: number,
	wheelVisible: boolean,
}

-- Controller grip frame -> mitten frame; adjust here if a headset's grip frame differs (needs a human VR check; docs/divergences.md).
VRHands.GRIP_TO_GLOVE = CFrame.identity
local GLOVE_COLOR = Color3.fromRGB(58, 60, 68)
local WHEEL_COLOR = Color3.fromRGB(40, 42, 48)
local WHEEL_SEGMENTS = 18

local function newPart(parent: Instance, name: string, size: Vector3, color: Color3): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Size = size
	p.Color = color
	p.Material = Enum.Material.SmoothPlastic
	p.Anchored = true
	p.CanCollide = false
	p.CanTouch = false
	p.CanQuery = false
	p.CastShadow = false
	p.Massless = true
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	p.Parent = parent
	return p
end

local function makeGlove(folder: Folder, side: string): Glove
	return { palm = newPart(folder, side .. "Mitten", Vector3.new(0.09, 0.05, 0.11), GLOVE_COLOR) }
end

function VRHands.create(): Hands
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartVrHands"
	-- A child of the camera is client-only; Workspace instances made by a LocalScript are never replicated either.
	folder.Parent = Workspace.CurrentCamera or Workspace
	local wheelParts: { Part } = {}
	for i = 1, WHEEL_SEGMENTS do
		table.insert(wheelParts, newPart(folder, "WheelRim" .. i, Vector3.new(0.05, 0.05, 0.1), WHEEL_COLOR))
	end
	for i = 1, 3 do
		table.insert(wheelParts, newPart(folder, "WheelSpoke" .. i, Vector3.new(0.04, 0.04, 0.2), WHEEL_COLOR))
	end
	return {
		folder = folder,
		left = makeGlove(folder, "Left"),
		right = makeGlove(folder, "Right"),
		wheelParts = wheelParts,
		wheelRadius = 0.26,
		wheelVisible = false,
	}
end

function VRHands.setVisible(hands: Hands, handsVisible: boolean, wheelVisible: boolean)
	hands.folder:SetAttribute("OpenKartVrHandsVisible", handsVisible)
	for _, glove in { hands.left, hands.right } do
		local t = if handsVisible then 0 else 1
		glove.palm.Transparency = t
	end
	hands.wheelVisible = wheelVisible
	for _, part in hands.wheelParts do
		part.Transparency = if wheelVisible then 0.15 else 1
	end
end

local function poseGlove(glove: Glove, gripWorld: CFrame)
	glove.palm.CFrame = gripWorld * VRHands.GRIP_TO_GLOVE
end

-- grips are world CFrames of the controllers' grip frames.
function VRHands.updateHands(hands: Hands, leftGrip: CFrame?, rightGrip: CFrame?)
	if leftGrip ~= nil then
		poseGlove(hands.left, leftGrip)
	end
	if rightGrip ~= nil then
		poseGlove(hands.right, rightGrip)
	end
end

-- wheelCf: world CFrame of the wheel (Z is the axis, facing the driver); angleDeg turns it about that axis.
function VRHands.updateWheel(hands: Hands, wheelCf: CFrame, angleDeg: number, radius: number)
	if not hands.wheelVisible then
		return
	end
	local turned = wheelCf * CFrame.Angles(0, 0, -math.rad(angleDeg))
	local segLen = 2 * math.pi * radius / WHEEL_SEGMENTS * 1.08
	for i = 1, WHEEL_SEGMENTS do
		local a = (i - 1) / WHEEL_SEGMENTS * 2 * math.pi
		local part = hands.wheelParts[i]
		part.Size = Vector3.new(0.05, 0.05, segLen)
		part.CFrame = turned * CFrame.Angles(0, 0, a) * CFrame.new(0, radius, 0) * CFrame.Angles(0, math.pi / 2, 0)
	end
	for i = 1, 3 do
		local a = (i - 1) / 3 * 2 * math.pi + math.pi / 2
		local part = hands.wheelParts[WHEEL_SEGMENTS + i]
		part.Size = Vector3.new(0.04, 0.04, radius)
		part.CFrame = turned * CFrame.Angles(0, 0, a) * CFrame.new(0, radius / 2, 0) * CFrame.Angles(math.pi / 2, 0, 0)
	end
end

function VRHands.destroy(hands: Hands)
	hands.folder:Destroy()
end

return VRHands
