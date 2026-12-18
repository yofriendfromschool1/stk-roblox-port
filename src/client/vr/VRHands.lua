--!strict
-- src/client/vr/VRHands.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_avatar.cpp:L961-L1022 (drawFallback) and src/vr/vr_wheel.cpp:L364-L440
-- (the drawn wheel). Only for karts whose character cannot be posed (no arm bones, or no character): leather gloves
-- with fingers, a cuff and a racing-suit sleeve, plus a steering wheel where the model has none. Client only.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local VRCockpitLayout = require(Shared.vr.VRCockpitLayout)
local VRParts = require("./VRParts")
local VRWheel = require(Shared.vr.VRWheel)

local VRHands = {}

export type Hands = {
	folder: Folder,
	gloves: { VRParts.Segments }, -- [1] left, [2] right
	wheel: VRParts.Segments,
	hub: Part,
	palette: { [string]: Color3 }?,
}

function VRHands.create(): Hands
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartVrHands"
	folder.Parent = Workspace.CurrentCamera or Workspace
	local hub = VRParts.new(folder, "WheelHub", "wheel")
	hub.Transparency = 1
	return {
		folder = folder,
		gloves = { VRParts.newSegments(folder, "LeftGlove"), VRParts.newSegments(folder, "RightGlove") },
		wheel = VRParts.newSegments(folder, "Wheel"),
		hub = hub,
		palette = nil,
	}
end

-- Tint the fallback racing-suit sleeves and cuffs to match a characterless kart's body colour.
function VRHands.setKartTint(hands: Hands, accent: Color3?)
	if accent == nil then
		hands.palette = nil
		return
	end
	local h, s, v = accent:ToHSV()
	hands.palette = {
		suit = Color3.fromHSV(h, math.clamp(s, 0.25, 0.85), math.clamp(v * 0.72, 0.22, 0.68)),
		trim = Color3.fromHSV(h, math.clamp(s * 0.65, 0.15, 0.7), math.clamp(v * 0.95 + 0.15, 0.55, 0.95)),
	}
end

local function setVisible(pool: VRParts.Segments, visible: boolean)
	for _, part in pool.folder:GetChildren() do
		if part:IsA("BasePart") then
			part.Transparency = if visible then 0 else 1
		end
	end
end

-- `poses` = kart-local hand poses (nil = hidden), `origin` the kart's frame, `eye` the driver's eye anchor.
function VRHands.update(
	hands: Hands,
	origin: CFrame,
	poses: { [number]: VRCockpitLayout.HandPose? },
	eye: Vector3,
	k: number
)
	for side = 1, 2 do
		local pose = poses[side]
		local pool = hands.gloves[side]
		if pose ~= nil then
			VRParts.setSegments(
				pool,
				VRCockpitLayout.glove(if side == 1 then -1 else 1, pose, eye :: any, k),
				origin,
				hands.palette
			)
		end
		setVisible(pool, pose ~= nil)
	end
end

-- The wheel for karts without one of their own; `mount` nil hides it.
function VRHands.updateWheel(hands: Hands, origin: CFrame, mount: VRWheel.Mount?, angleDeg: number)
	if mount ~= nil then
		VRParts.setSegments(
			hands.wheel,
			VRCockpitLayout.wheel(mount.center, mount.right, mount.up, mount.radius, angleDeg, mount.scale),
			origin
		)
		local pad = VRWheel.hornRadius(mount) * 0.6
		hands.hub.Size = Vector3.new(pad * 2, pad * 1.5, 0.044 * mount.scale)
		hands.hub.CFrame = origin
			* CFrame.fromMatrix(VRParts.vec(mount.center), VRParts.vec(mount.right), VRParts.vec(mount.up))
			* CFrame.Angles(0, 0, -math.rad(angleDeg))
	end
	setVisible(hands.wheel, mount ~= nil)
	hands.hub.Transparency = if mount ~= nil then 0 else 1
end

function VRHands.destroy(hands: Hands)
	hands.folder:Destroy()
end

return VRHands
