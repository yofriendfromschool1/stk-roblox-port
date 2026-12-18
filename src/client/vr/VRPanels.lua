--!strict
-- src/client/vr/VRPanels.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_manager.cpp:L755-L860. While a VR headset is in use, OpenKart's menus
-- and race HUD are drawn on world-space SurfaceGuis (VRPanelMath says where). The 2D screens are still built as
-- ScreenGuis (ResponsiveUI.createContentGui); `mount` moves every child they get into a SurfaceGui parented to
-- LocalPlayer.PlayerGui whose Adornee is a client-only anchor Part (never replicated), and mirrors the ScreenGui's
-- Enabled flag. The ScreenGui keeps its attribute OpenKartVrCanvas so layout code measures the canvas instead of the
-- headset's viewport. Text fields on these panels open the VR keyboard.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local VRService = game:GetService("VRService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local VRKeyboard = require("./VRKeyboard")
local VRKeyboardLayout = require(Shared.vr.VRKeyboardLayout)
local VRPanelMath = require(Shared.vr.VRPanelMath)
local VRParts = require("./VRParts")
local VRPointer = require("./VRPointer")

local VRPanels = {}

export type Panel = {
	kind: VRPanelMath.Kind,
	gui: ScreenGui,
	surface: SurfaceGui,
	anchor: Part,
	backdrop: Frame,
	relative: CFrame?, -- floating menu: its place relative to the camera origin
	connections: { RBXScriptConnection },
}

-- What VRSession tells the panels while the player is driving.
export type Race = {
	origin: CFrame, -- the kart's frame
	eye: Vector3, -- kart-local
	k: number,
	hudMode: number, -- 0 dash, 1 floating, 2 off
	hudScale: number,
	hudHeight: number,
	hudDistance: number,
	hudOpacity: number,
	results: boolean, -- the results are up: dock the HUD
	puckPart: BasePart?, -- cockpit MENU puck (laser shows only when aimed at it)
}

local CANVAS_ATTRIBUTE = "OpenKartVrCanvas"
local STEP_NAME = "OpenKartVrPanels"
local RACE_STALE = 0.25
local HIDE_IN_OFF_MODE: { [string]: boolean } = {
	OpenKartGameHud = true,
	ArenaHud = true,
}
local NON_INTERACTIVE_GUI: { [string]: boolean } = {
	OpenKartAchievementToast = true,
	OpenKartAfkGui = true,
	OpenKartFpsGui = true,
}

local panels: { Panel } = {}
local container: Folder? = nil
local race: Race? = nil
local raceAt = 0
local bound = false
local active: () -> boolean = function()
	return VRService.VREnabled
end
local hands: ((Enum.UserCFrame) -> CFrame?)? = nil
local pointerStyle: () -> number = function()
	return 0
end

local function getContainer(): Folder
	local existing = container
	if existing ~= nil and existing.Parent ~= nil then
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartVrPanels"
	folder.Parent = Workspace -- created by this client: never replicated
	container = folder
	return folder
end

-- VRSession wires in the headset: `isActive` also covers the desktop preview, `pose` gives a tracked UserCFrame in the
-- camera origin's frame (already scaled by HeadScale), `style` the "Laser pointer" setting.
function VRPanels.configure(isActive: () -> boolean, pose: (Enum.UserCFrame) -> CFrame?, style: () -> number)
	active = isActive
	hands = pose
	pointerStyle = style
end

-- The canvas a mounted ScreenGui lays out in (nil for an ordinary ScreenGui).
function VRPanels.canvasOf(gui: Instance): Vector2?
	local value = gui:GetAttribute(CANVAS_ATTRIBUTE)
	if typeof(value) == "Vector2" then
		return value
	end
	return nil
end

local function rigScale(): number
	local camera = Workspace.CurrentCamera
	return if camera ~= nil then camera.HeadScale / 0.3 else 1
end

-- The head in the camera origin's frame.
local function headLocal(): CFrame
	local pose = hands
	local cf = if pose ~= nil then pose(Enum.UserCFrame.Head) else nil
	return cf or CFrame.identity
end

local function currentRace(): Race?
	if race ~= nil and os.clock() - raceAt <= RACE_STALE then
		return race
	end
	return nil
end

-- Put a floating menu in front of the player's current gaze.
local function placeMenu(panel: Panel)
	local head = headLocal()
	local floating = VRPanelMath.floatingMenu(rigScale())
	local at = head.Position
	local centre = VRParts.vec(VRPanelMath.menuCenter(at :: any, head.LookVector :: any, floating.distance))
	panel.relative = CFrame.lookAt(centre, at, Vector3.yAxis)
end

-- Re-seat every floating menu in front of the player (Recenter VR View, or a menu opening).
function VRPanels.recenter()
	for _, panel in panels do
		panel.relative = nil
	end
end

function VRPanels.setRace(value: Race?)
	race = value
	raceAt = os.clock()
end

local function step(dt: number)
	local camera = Workspace.CurrentCamera
	if camera == nil or not active() then
		return
	end
	local live = currentRace()
	local k = if live ~= nil then live.k else rigScale()
	local headWorld = camera.CFrame * headLocal()
	local screens: { BasePart } = {}
	local menuPanel: Panel? = nil

	for _, panel in panels do
		local shown = panel.gui.Enabled
		local backdrop = 1
		local cf: CFrame, width: number, height: number
		if panel.kind == "menu" then
			if live ~= nil then
				local plane = VRPanelMath.dock("menu", live.eye :: any, k)
				cf = live.origin * VRParts.planeCFrame(plane)
				width, height = plane.width, plane.height
				panel.relative = nil
			else
				if panel.relative == nil and shown then
					placeMenu(panel)
				elseif not shown then
					panel.relative = nil
				end
				local floating = VRPanelMath.floatingMenu(k)
				-- lookAt's front face (-Z) is toward the player
				cf = camera.CFrame * (panel.relative or CFrame.new(0, -1000, 0))
				width, height = floating.width, floating.height
			end
			if shown then
				menuPanel = panel
				table.insert(screens, panel.anchor)
			end
		elseif live ~= nil and live.results and panel.gui.Name == "OpenKartGameHud" then
			local plane = VRPanelMath.dock("hud", live.eye :: any, k)
			cf = live.origin * VRParts.planeCFrame(plane)
			width, height = plane.width, plane.height
			if shown then
				table.insert(screens, panel.anchor)
			end
		elseif live ~= nil and live.hudMode == 0 then
			local plane = VRPanelMath.headUp(live.eye :: any, k, live.hudScale, live.hudHeight, live.hudDistance)
			local layerOffset = (panel.gui.DisplayOrder - 10) * 0.0004 * k
			cf = live.origin * VRParts.planeCFrame(plane) * CFrame.new(0, 0, -layerOffset)
			width, height = plane.width, plane.height
		else
			local locked = VRPanelMath.headLocked(
				k,
				if live ~= nil then live.hudScale else 1,
				if live ~= nil then live.hudHeight else 0,
				if live ~= nil then live.hudDistance else 0
			)
			local layerOffset = (panel.gui.DisplayOrder - 10) * 0.0004 * k
			local at = headWorld:PointToWorldSpace(VRParts.vec(locked.offset) + Vector3.new(0, 0, layerOffset))
			cf = CFrame.lookAt(at, headWorld.Position, headWorld.UpVector)
			width, height = locked.width, locked.height
			if live ~= nil then
				if live.hudMode == 2 and HIDE_IN_OFF_MODE[panel.gui.Name] then
					shown = false
				end
				if panel.gui.Name == "OpenKartGameHud" then
					backdrop = 1 - live.hudOpacity
				end
			end
		end
		panel.surface.Enabled = shown
		panel.backdrop.BackgroundTransparency = backdrop
		panel.anchor.Size = Vector3.new(width, height, 0.02)
		panel.anchor.CFrame = cf
	end

	-- the keyboard hangs below the menu it types into (or where a docked menu would be, for race chat)
	local board = VRKeyboard.part()
	if board ~= nil then
		local frame: CFrame
		local distance, bottom: number
		if live ~= nil then
			local plane = VRPanelMath.dock("menu", live.eye :: any, k)
			frame = live.origin * CFrame.new(live.eye)
			local rel = plane.center - (live.eye :: any)
			distance, bottom = -rel.z, rel.y - plane.height * 0.5
		else
			local anchor = if menuPanel ~= nil then menuPanel.anchor else nil
			local floating = VRPanelMath.floatingMenu(k)
			distance, bottom = floating.distance, -floating.height * 0.5
			local eye = camera.CFrame * headLocal().Position
			local toward = if anchor ~= nil then anchor.Position else headWorld.Position + headWorld.LookVector
			local flat = Vector3.new(toward.X - eye.X, 0, toward.Z - eye.Z)
			frame = if flat.Magnitude > 1e-3 then CFrame.lookAt(eye, eye + flat) else CFrame.new(eye)
		end
		local place = VRKeyboardLayout.place(distance, bottom, k)
		local at = Vector3.new(0, place.centerY, -place.distance)
		VRKeyboard.step(frame * CFrame.lookAt(at, Vector3.zero, Vector3.yAxis), place.width, place.height)
		table.insert(screens, board)
	end

	-- the laser: over menus, results and the keyboard (plus hover-only on the cockpit MENU puck while driving)
	local pose = hands
	local aim = if pose ~= nil and pointerStyle() == 0 then pose(Enum.UserCFrame.RightHand) else nil
	local hoverOnly: { BasePart }? = if live ~= nil
			and live.puckPart ~= nil
			and #screens == 0
		then { live.puckPart }
		else nil
	VRPointer.update(if aim ~= nil then camera.CFrame * aim else nil, screens, k, dt, hoverOnly)
end

local function bind()
	if not bound then
		bound = true
		RunService:BindToRenderStep(STEP_NAME, Enum.RenderPriority.Camera.Value + 3, step)
	end
end

-- Ensure the render step is running (used by desktop F4 preview where ScreenGuis were not mounted at startup).
function VRPanels.ensureBound()
	bind()
end

local function adoptTextBoxes(root: Instance)
	if root:IsA("TextBox") then
		VRKeyboard.attach(root)
	end
	for _, d in root:GetDescendants() do
		if d:IsA("TextBox") then
			VRKeyboard.attach(d)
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
	local canvas = VRPanelMath.CANVAS[kind]

	local anchor = VRParts.new(getContainer(), gui.Name .. "VrAnchor")
	anchor.Transparency = 1
	anchor.CFrame = CFrame.new(0, -1000, 0)

	local surface = Instance.new("SurfaceGui")
	surface.Name = gui.Name .. "VrPanel"
	surface.Face = Enum.NormalId.Front
	surface.Adornee = anchor
	surface.LightInfluence = 0
	surface.AlwaysOnTop = true -- the HUD must never hide behind the kart; menus sit in front of everything
	surface.Active = not NON_INTERACTIVE_GUI[gui.Name] -- laser / touch input (toasts stay click-through)
	surface.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	surface.CanvasSize = Vector2.new(canvas.width, canvas.height)
	surface.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	surface.ResetOnSpawn = false
	surface.Enabled = gui.Enabled

	local backdrop = Instance.new("Frame")
	backdrop.Name = "VrBackdrop"
	backdrop.Size = UDim2.fromScale(1, 1)
	backdrop.BackgroundColor3 = Color3.new(0, 0, 0)
	backdrop.BackgroundTransparency = 1
	backdrop.BorderSizePixel = 0
	backdrop.ZIndex = -10
	backdrop.Parent = surface
	surface.Parent = playerGui

	gui:SetAttribute(CANVAS_ATTRIBUTE, Vector2.new(canvas.width, canvas.height))
	local panel: Panel = {
		kind = kind,
		gui = gui,
		surface = surface,
		anchor = anchor,
		backdrop = backdrop,
		relative = nil,
		connections = {},
	}

	local function adopt(child: Instance)
		child.Parent = surface
		adoptTextBoxes(child)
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
		surface.DescendantAdded:Connect(function(d: Instance)
			if d:IsA("TextBox") then
				task.defer(VRKeyboard.attach, d)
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
	table.insert(panels, panel)
	bind()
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

function VRPanels.count(): number
	return #panels
end

return VRPanels
