--!strict
-- src/client/vr/VRComfortFx.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_stereo.cpp:L40-L200 (vignette, blink and horizon marks drawn over each
-- eye) and src/vr/vr_comfort.cpp (their strengths, from VRComfort). A vignette that closes in as the world rushes, a
-- black blink for rescues and hits, and three faint static marks. All drawn client side on parts locked to the head;
-- nothing is built while every one of them is off.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local VRCockpitLayout = require(Shared.vr.VRCockpitLayout)
local VRComfort = require(Shared.vr.VRComfort)
local VRParts = require("./VRParts")

local VRComfortFx = {}

local CANVAS = 1024
local RINGS = 8
local DISTANCE = 0.4 -- studs at rig scale 1
local HALF_VIEW = math.tan(math.rad(50)) -- a headset eye sees about 100 degrees
local COVER = 2.2 -- the panel reaches this far past the edge of view

type Overlay = {
	part: Part,
	gui: SurfaceGui,
	rings: { { frame: Frame, stroke: UIStroke } },
	black: Frame,
}

export type Fx = {
	folder: Folder,
	overlay: Overlay?,
	marks: { { part: Part, gui: SurfaceGui } },
}

function VRComfortFx.create(): Fx
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartVrComfort"
	folder.Parent = Workspace
	return { folder = folder, overlay = nil, marks = {} }
end

local function surface(part: Part, name: string, canvas: number): SurfaceGui?
	local player = Players.LocalPlayer
	local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return nil
	end
	local gui = Instance.new("SurfaceGui")
	gui.Name = name
	gui.Adornee = part
	gui.Face = Enum.NormalId.Front
	gui.LightInfluence = 0
	gui.AlwaysOnTop = true
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(canvas, canvas)
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.ResetOnSpawn = false
	gui.Parent = playerGui
	return gui
end

local function buildOverlay(folder: Folder): Overlay?
	local part = VRParts.new(folder, "Vignette")
	part.Transparency = 1
	local gui = surface(part, "OpenKartVrVignette", CANVAS)
	if gui == nil then
		part:Destroy()
		return nil
	end
	gui.ZOffset = 1
	local rings = {}
	for i = 1, RINGS do
		local frame = Instance.new("Frame")
		frame.AnchorPoint = Vector2.new(0.5, 0.5)
		frame.Position = UDim2.fromScale(0.5, 0.5)
		frame.BackgroundTransparency = 1
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(1, 0)
		corner.Parent = frame
		local stroke = Instance.new("UIStroke")
		stroke.Color = Color3.new(0, 0, 0)
		stroke.Thickness = CANVAS
		stroke.Parent = frame
		frame.Parent = gui
		rings[i] = { frame = frame, stroke = stroke }
	end
	local black = Instance.new("Frame")
	black.Size = UDim2.fromScale(1, 1)
	black.BackgroundColor3 = Color3.new(0, 0, 0)
	black.BackgroundTransparency = 1
	black.BorderSizePixel = 0
	black.ZIndex = 2
	black.Parent = gui
	return { part = part, gui = gui, rings = rings, black = black }
end

-- `head` is the headset's world CFrame.
function VRComfortFx.update(fx: Fx, head: CFrame, k: number, vignette: VRComfort.Vignette, blink: number)
	local wanted = vignette.alpha > 0.01 or blink > 0.01
	local overlay = fx.overlay
	if wanted and overlay == nil then
		overlay = buildOverlay(fx.folder)
		fx.overlay = overlay
	end
	if overlay == nil then
		return
	end
	overlay.gui.Enabled = wanted
	if not wanted then
		return
	end
	local distance = DISTANCE * k
	local size = 2 * HALF_VIEW * distance * COVER
	overlay.part.Size = Vector3.new(size, size, 0.001)
	overlay.part.CFrame = head * CFrame.new(0, 0, -distance) * CFrame.Angles(0, math.pi, 0)

	local halfViewPx = CANVAS * 0.5 / COVER
	-- the rings stack from the clear radius to the dark one, so the edge is soft
	local each = 1 - (1 - math.clamp(vignette.alpha, 0, 0.98)) ^ (1 / RINGS)
	for i, ring in overlay.rings do
		local radius = vignette.inner + (vignette.outer - vignette.inner) * (i - 1) / (RINGS - 1)
		local diameter = math.max(2, 2 * radius * halfViewPx)
		ring.frame.Size = UDim2.fromOffset(diameter, diameter)
		ring.stroke.Transparency = 1 - (if vignette.alpha > 0.01 then each else 0)
	end
	overlay.black.BackgroundTransparency = 1 - blink
end

-- "Horizon marks": level with the world, facing where the kart heads.
function VRComfortFx.updateMarks(fx: Fx, show: boolean, eye: Vector3, forward: Vector3, k: number)
	local marks: { VRCockpitLayout.Plane } = if show
		then VRCockpitLayout.referenceMarks(eye :: any, forward :: any, k)
		else {}
	for i, plane in marks do
		local mark = fx.marks[i]
		if mark == nil then
			local part = VRParts.new(fx.folder, "Mark" .. i)
			part.Transparency = 1
			local gui = surface(part, "OpenKartVrMark" .. i, 32)
			if gui == nil then
				part:Destroy()
				return
			end
			local frame = Instance.new("Frame")
			frame.Size = UDim2.fromScale(1, 1)
			frame.BackgroundColor3 = Color3.new(1, 1, 1)
			frame.BackgroundTransparency = 0.6
			frame.BorderSizePixel = 0
			frame.Parent = gui
			mark = { part = part, gui = gui }
			fx.marks[i] = mark
		end
		mark.gui.Enabled = true
		mark.part.Size = Vector3.new(plane.width, plane.height, 0.001)
		mark.part.CFrame = VRParts.planeCFrame(plane)
	end
	for i = #marks + 1, #fx.marks do
		fx.marks[i].gui.Enabled = false
	end
end

function VRComfortFx.destroy(fx: Fx)
	if fx.overlay ~= nil then
		fx.overlay.gui:Destroy()
	end
	for _, mark in fx.marks do
		mark.gui:Destroy()
	end
	fx.folder:Destroy()
end

return VRComfortFx
