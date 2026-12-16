--!strict
-- src/client/vr/VRPanels.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). While a VR headset is in use, OpenKart's menus and race HUD are
-- drawn on world-space SurfaceGuis instead of the engine's flat screen-edge layer:
--   "menu"  a large readable panel ~1.1 studs in front of the player at eye height (main menu, add-ons, options, pause,
--           post-race), with big laser / touch targets;
--   "dash"  a compact panel below the steering wheel for the race HUD, so the windshield stays clear.
-- The 2D screens are still built as ScreenGuis (ResponsiveUI.createContentGui); `mount` moves every child they get into
-- a SurfaceGui parented to LocalPlayer.PlayerGui whose Adornee is a client-only anchor Part (never replicated), and
-- mirrors the ScreenGui's Enabled flag. The ScreenGui keeps its attribute OpenKartVrCanvas so layout code measures the
-- canvas instead of the headset's viewport.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local VRService = game:GetService("VRService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local VRPanelMath = require(Shared.vr.VRPanelMath)
local VRTuning = require(Shared.vr.VRTuning)

local VRPanels = {}

export type Panel = {
	kind: VRPanelMath.Kind,
	gui: ScreenGui,
	surface: SurfaceGui,
	anchor: Part,
	connections: { RBXScriptConnection },
}

local CONTAINER_NAME = "OpenKartVrPanels"
local CANVAS_ATTRIBUTE = "OpenKartVrCanvas"

local panels: { Panel } = {}
local container: Folder? = nil

local function getContainer(): Folder
	local existing = container
	if existing ~= nil and existing.Parent ~= nil then
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = CONTAINER_NAME
	folder.Parent = Workspace -- created by this client: never replicated
	container = folder
	return folder
end

-- The canvas a mounted ScreenGui lays out in (nil for an ordinary ScreenGui).
function VRPanels.canvasOf(gui: Instance): Vector2?
	local value = gui:GetAttribute(CANVAS_ATTRIBUTE)
	if typeof(value) == "Vector2" then
		return value
	end
	return nil
end

local function headScale(): number
	local camera = Workspace.CurrentCamera
	return if camera ~= nil then camera.HeadScale else VRTuning.HEAD_SCALE
end

-- World CFrame of the player's head: the camera origin plus the headset's tracked offset (scaled by HeadScale).
local function headWorld(): CFrame
	local camera = Workspace.CurrentCamera
	if camera == nil then
		return CFrame.new(0, 5, 0)
	end
	local ok, head = pcall(function()
		return VRService:GetUserCFrame(Enum.UserCFrame.Head)
	end)
	if not ok then
		return camera.CFrame
	end
	return camera.CFrame * (head.Rotation + head.Position * camera.HeadScale)
end

local function sizeAnchor(panel: Panel)
	local spec = VRPanelMath.spec(panel.kind, headScale())
	panel.anchor.Size = Vector3.new(spec.width, spec.height, 0.02)
end

-- Put a menu panel in front of the player's current gaze (called whenever it opens).
function VRPanels.placeMenu(panel: Panel)
	sizeAnchor(panel)
	local spec = VRPanelMath.spec("menu", headScale())
	local head = headWorld()
	local pos = head.Position
	local look = head.LookVector
	local centre = VRPanelMath.menuCenter(
		{ x = pos.X, y = pos.Y, z = pos.Z },
		{ x = look.X, y = look.Y, z = look.Z },
		spec.distance,
		{ x = 0, y = 0, z = -1 }
	)
	local centreV = Vector3.new(centre.x, centre.y, centre.z)
	-- Front face (-Z) toward the player.
	panel.anchor.CFrame = CFrame.lookAt(centreV, pos, Vector3.yAxis)
end

-- Re-seat every open menu panel in front of the player (Recenter VR View).
function VRPanels.recenter()
	for _, panel in panels do
		if panel.kind == "menu" and panel.surface.Enabled then
			VRPanels.placeMenu(panel)
		end
	end
end

-- Mount a ScreenGui as a world-space panel when VR is active. Returns the panel, or nil for a flat-screen player or a
-- gui that keeps the engine's layer.
function VRPanels.mount(gui: ScreenGui, vrEnabled: boolean?): Panel?
	local kind: VRPanelMath.Kind? =
		VRPanelMath.kindFor(gui.Name, if vrEnabled == nil then VRService.VREnabled else vrEnabled)
	local player = Players.LocalPlayer
	if kind == nil or player == nil then
		return nil
	end
	local playerGui = player:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return nil
	end
	local spec = VRPanelMath.spec(kind, headScale())

	local anchor = Instance.new("Part")
	anchor.Name = gui.Name .. "VrAnchor"
	anchor.Size = Vector3.new(spec.width, spec.height, 0.02)
	anchor.Transparency = 1
	anchor.Anchored = true
	anchor.CanCollide = false
	anchor.CanTouch = false
	anchor.CanQuery = false
	anchor.CastShadow = false
	anchor.Massless = true
	anchor.CFrame = CFrame.new(0, 5, 0)
	anchor.Parent = getContainer()

	local surface = Instance.new("SurfaceGui")
	surface.Name = gui.Name .. "VrPanel"
	surface.Face = Enum.NormalId.Front
	surface.Adornee = anchor
	surface.LightInfluence = 0
	surface.AlwaysOnTop = true -- the HUD must never hide behind the kart; menus sit in front of everything
	surface.Active = true -- laser / touch input
	surface.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	surface.CanvasSize = Vector2.new(spec.canvasWidth, spec.canvasHeight)
	surface.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	surface.ResetOnSpawn = false
	surface.Enabled = gui.Enabled
	surface.Parent = playerGui

	gui:SetAttribute(CANVAS_ATTRIBUTE, Vector2.new(spec.canvasWidth, spec.canvasHeight))
	local panel: Panel = { kind = kind, gui = gui, surface = surface, anchor = anchor, connections = {} }

	local function adopt(child: Instance)
		child.Parent = surface
	end
	for _, child in gui:GetChildren() do
		adopt(child)
	end
	table.insert(
		panel.connections,
		gui.ChildAdded:Connect(function(child: Instance)
			-- Reparenting inside ChildAdded is refused while the first parent change is still being applied.
			task.defer(function()
				if child.Parent == gui then
					adopt(child)
				end
			end)
		end)
	)
	table.insert(
		panel.connections,
		gui:GetPropertyChangedSignal("Enabled"):Connect(function()
			local wasEnabled = surface.Enabled
			surface.Enabled = gui.Enabled
			if gui.Enabled and not wasEnabled and kind == "menu" then
				VRPanels.placeMenu(panel)
			end
		end)
	)
	table.insert(
		panel.connections,
		gui.AncestryChanged:Connect(function()
			if gui.Parent == nil then
				VRPanels.unmount(panel)
			end
		end)
	)
	if kind == "menu" then
		VRPanels.placeMenu(panel)
	end
	table.insert(panels, panel)
	return panel
end

function VRPanels.unmount(panel: Panel)
	local index = table.find(panels, panel)
	if index ~= nil then
		table.remove(panels, index)
	end
	for _, conn in panel.connections do
		conn:Disconnect()
	end
	table.clear(panel.connections)
	panel.surface:Destroy()
	panel.anchor:Destroy()
end

-- Per render frame while racing: seat the dash below the steering wheel in the kart's frame. `seat` / `wheel` are the
-- kart-local eye and wheel positions of the VR rig.
function VRPanels.placeDash(kartCf: CFrame, seat: Vector3, wheel: Vector3)
	local scale = headScale()
	local centre = VRPanelMath.dashCenter({ x = wheel.X, y = wheel.Y, z = wheel.Z }, scale)
	local centreV = Vector3.new(centre.x, centre.y, centre.z)
	local localCf = CFrame.lookAt(centreV, seat, Vector3.yAxis)
	for _, panel in panels do
		if panel.kind == "dash" then
			sizeAnchor(panel)
			panel.anchor.CFrame = kartCf * localCf
		end
	end
end

function VRPanels.count(): number
	return #panels
end

return VRPanels
