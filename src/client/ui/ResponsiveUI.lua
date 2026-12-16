--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original (no STK counterpart): Roblox glue for the safe-area layers and UIScale.
-- Logged in docs/divergences.md ("Responsive UI layers"). Pure math lives in
-- src/shared/ui/ResponsiveMath.lua so it is unit-tested under lune.

local GuiService = game:GetService("GuiService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ResponsiveMath = require(Shared.ui.ResponsiveMath)
local VRPanels = require("../vr/VRPanels")
local VRService = game:GetService("VRService")

export type Info = {
	viewport: Vector2,
	safeSize: Vector2,
	class: ResponsiveMath.DeviceClass,
	scale: number,
}

export type Binding = {
	info: () -> Info,
	destroy: () -> (),
}

local ResponsiveUI = {}

-- Interactive layer: the engine keeps it clear of device cutouts AND Roblox's top-bar buttons
-- (ScreenInsets = CoreUISafeInsets, which requires IgnoreGuiInset = false).
function ResponsiveUI.createContentGui(name: string, displayOrder: number): ScreenGui
	local gui = Instance.new("ScreenGui")
	gui.Name = name
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = false
	gui.ScreenInsets = Enum.ScreenInsets.CoreUISafeInsets
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.DisplayOrder = displayOrder
	-- VR: menus and the HUD live on world-space SurfaceGui panels, not the engine's flat screen layer. (The panel
	-- adopts the children added later, so callers parent their roots under `gui` exactly as before.)
	if VRService.VREnabled then
		VRPanels.mount(gui, true)
	end
	return gui
end

-- Full-bleed layer for non-interactive art (backdrops, dimmers, flashes). Nothing a player must
-- press may live here: notches and the top bar can cover it.
function ResponsiveUI.createBackdropGui(name: string, displayOrder: number): ScreenGui
	local gui = Instance.new("ScreenGui")
	gui.Name = name
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.ScreenInsets = Enum.ScreenInsets.None
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.DisplayOrder = displayOrder
	return gui
end

local function measure(gui: ScreenGui): Info
	local camera = workspace.CurrentCamera
	local viewport = if camera then camera.ViewportSize else Vector2.new(1920, 1080)
	local vrCanvas = VRPanels.canvasOf(gui)
	if vrCanvas ~= nil then
		-- Mounted on a world-space VR panel: lay out in the panel's canvas, not the headset's per-eye viewport.
		return {
			viewport = vrCanvas,
			safeSize = vrCanvas,
			class = ResponsiveMath.classify(vrCanvas.X, vrCanvas.Y),
			scale = ResponsiveMath.uiScale(vrCanvas.X, vrCanvas.Y, vrCanvas.Y),
		}
	end
	-- A disabled gui keeps a stale 800x600 AbsoluteSize, so only trust it while enabled.
	local safe = if gui.Enabled then gui.AbsoluteSize else Vector2.zero
	if safe.X <= 0 or safe.Y <= 0 then
		-- Not parented yet (or not laid out): fall back to the legacy inset.
		local tl, br = GuiService:GetGuiInset()
		safe = Vector2.new(viewport.X - tl.X - br.X, viewport.Y - tl.Y - br.Y)
	end
	local class: ResponsiveMath.DeviceClass = ResponsiveMath.classify(viewport.X, viewport.Y)
	return {
		viewport = viewport,
		safeSize = safe,
		class = class,
		scale = ResponsiveMath.uiScale(viewport.X, viewport.Y, safe.Y),
	}
end

-- Makes `root` (a full-size child of the content gui) follow the safe area at a clamped UIScale.
-- root.Size becomes 1/scale so fromScale layouts inside it still fill the safe area while
-- fixed-pixel offsets shrink on phones. Re-runs on rotation, resize and camera swaps.
function ResponsiveUI.bindScaledRoot(root: GuiObject, gui: ScreenGui, onChanged: ((Info) -> ())?): Binding
	local uiScale = root:FindFirstChildOfClass("UIScale") or Instance.new("UIScale")
	uiScale.Parent = root
	root.Position = UDim2.fromScale(0, 0)

	local current = measure(gui)
	local connections: { RBXScriptConnection } = {}
	local cameraConn: RBXScriptConnection? = nil

	local function apply()
		current = measure(gui)
		uiScale.Scale = current.scale
		root.Size = UDim2.fromScale(1 / current.scale, 1 / current.scale)
		if onChanged then
			onChanged(current)
		end
	end

	local function hookCamera()
		if cameraConn then
			cameraConn:Disconnect()
			cameraConn = nil
		end
		local camera = workspace.CurrentCamera
		if camera then
			cameraConn = camera:GetPropertyChangedSignal("ViewportSize"):Connect(apply)
		end
		apply()
	end

	table.insert(connections, workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(hookCamera))
	table.insert(connections, gui:GetPropertyChangedSignal("AbsoluteSize"):Connect(apply))
	hookCamera()

	return {
		info = function()
			return current
		end,
		destroy = function()
			for _, conn in connections do
				conn:Disconnect()
			end
			if cameraConn then
				cameraConn:Disconnect()
			end
		end,
	}
end

return ResponsiveUI
