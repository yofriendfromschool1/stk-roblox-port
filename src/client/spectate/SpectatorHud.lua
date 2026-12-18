--!strict
-- src/client/spectate/SpectatorHud.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original (no STK counterpart; STK shows a bare name line, race_gui_base.cpp spectator text).
-- The spectator bar: who is watched, target buttons, Back to Lobby, the match status line and, on servers that
-- allow it, Join Match. Built on the responsive safe-area layers (docs/decisions.md section 29): every control is
-- at least 44 px high so it can be tapped on a phone.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ResponsiveMath = require(Shared.ui.ResponsiveMath)
local ResponsiveUI = require("../ui/ResponsiveUI")

export type Callbacks = {
	onPrev: () -> (),
	onNext: () -> (),
	onBack: () -> (),
	onJoin: () -> (),
}

export type Hud = {
	setTitle: (text: string) -> (),
	setHint: (text: string) -> (),
	setStatus: (text: string) -> (),
	setJoinVisible: (visible: boolean) -> (),
	setTargetCount: (count: number) -> (),
	destroy: () -> (),
	gui: ScreenGui,
}

local SpectatorHud = {}

local PANEL_COLOR = Color3.fromRGB(18, 22, 36)
local TEXT_COLOR = Color3.fromRGB(245, 247, 255)
local MUTED_COLOR = Color3.fromRGB(176, 186, 214)
local BUTTON_COLOR = Color3.fromRGB(52, 62, 96)
local JOIN_COLOR = Color3.fromRGB(46, 170, 84)
local BACK_COLOR = Color3.fromRGB(150, 56, 56)
local MIN_TARGET = ResponsiveMath.MIN_TOUCH_TARGET

local function styled(frame: GuiObject, radius: number)
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, radius)
	corner.Parent = frame
end

local function makeButton(parent: Instance, name: string, text: string, color: Color3, size: UDim2): TextButton
	local b = Instance.new("TextButton")
	b.Name = name
	b.Text = text
	b.Font = Enum.Font.GothamBold
	b.TextScaled = true
	b.TextColor3 = TEXT_COLOR
	b.BackgroundColor3 = color
	b.AutoButtonColor = true
	b.Size = size
	b.Selectable = true
	b.Parent = parent
	styled(b, 10)
	local limit = Instance.new("UITextSizeConstraint")
	limit.MaxTextSize = 22
	limit.MinTextSize = 10
	limit.Parent = b
	return b
end

local function makeLabel(
	parent: Instance,
	name: string,
	text: string,
	size: UDim2,
	color: Color3,
	maxText: number
): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.Text = text
	l.Font = Enum.Font.GothamBold
	l.TextScaled = true
	l.TextColor3 = color
	l.BackgroundTransparency = 1
	l.Size = size
	l.Parent = parent
	local limit = Instance.new("UITextSizeConstraint")
	limit.MaxTextSize = maxText
	limit.MinTextSize = 8
	limit.Parent = l
	return l
end

function SpectatorHud.create(callbacks: Callbacks): Hud
	local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui")
	local gui = ResponsiveUI.createContentGui("OpenKartSpectatorHud", 7)
	local root = Instance.new("Frame")
	root.Name = "Root"
	root.BackgroundTransparency = 1
	root.Size = UDim2.fromScale(1, 1)
	root.Parent = gui
	local binding = ResponsiveUI.bindScaledRoot(root, gui, nil)

	-- Top bar: watched player and the two target buttons.
	local bar = Instance.new("Frame")
	bar.Name = "Bar"
	bar.AnchorPoint = Vector2.new(0.5, 0)
	bar.Position = UDim2.new(0.5, 0, 0, 8)
	bar.Size = UDim2.fromOffset(460, MIN_TARGET + 40)
	bar.BackgroundColor3 = PANEL_COLOR
	bar.BackgroundTransparency = 0.25
	bar.Parent = root
	styled(bar, 12)
	local sizeLimit = Instance.new("UISizeConstraint")
	sizeLimit.MaxSize = Vector2.new(460, MIN_TARGET + 40)
	sizeLimit.Parent = bar

	local title = makeLabel(bar, "Title", "Spectating", UDim2.new(1, -16, 0, 26), TEXT_COLOR, 22)
	title.Position = UDim2.fromOffset(8, 4)
	local prev = makeButton(bar, "Prev", "< Prev", BUTTON_COLOR, UDim2.fromOffset(110, MIN_TARGET))
	prev.Position = UDim2.new(0, 8, 1, -(MIN_TARGET + 6))
	local nextBtn = makeButton(bar, "Next", "Next >", BUTTON_COLOR, UDim2.fromOffset(110, MIN_TARGET))
	nextBtn.AnchorPoint = Vector2.new(1, 0)
	nextBtn.Position = UDim2.new(1, -8, 1, -(MIN_TARGET + 6))
	local hint = makeLabel(bar, "Hint", "", UDim2.new(1, -250, 0, MIN_TARGET), MUTED_COLOR, 16)
	hint.Position = UDim2.new(0, 125, 1, -(MIN_TARGET + 6))

	-- Back to Lobby, top right of the safe area.
	local back = makeButton(root, "Back", "Back to Lobby", BACK_COLOR, UDim2.fromOffset(150, MIN_TARGET))
	back.AnchorPoint = Vector2.new(1, 0)
	back.Position = UDim2.new(1, -8, 0, 8)

	-- Bottom: match status line and the Join Match button.
	local bottom = Instance.new("Frame")
	bottom.Name = "Bottom"
	bottom.AnchorPoint = Vector2.new(0.5, 1)
	bottom.Position = UDim2.new(0.5, 0, 1, -12)
	bottom.Size = UDim2.fromOffset(520, MIN_TARGET + 50)
	bottom.BackgroundTransparency = 1
	bottom.Parent = root
	local status = makeLabel(bottom, "Status", "", UDim2.new(1, 0, 0, 30), TEXT_COLOR, 20)
	status.AnchorPoint = Vector2.new(0, 1)
	status.Position = UDim2.fromOffset(0, 34)
	local statusBack = Instance.new("Frame")
	statusBack.Name = "StatusBack"
	statusBack.BackgroundColor3 = PANEL_COLOR
	statusBack.BackgroundTransparency = 0.35
	statusBack.Size = UDim2.new(1, 0, 0, 34)
	statusBack.Visible = false
	statusBack.ZIndex = 0
	statusBack.Parent = bottom
	styled(statusBack, 10)
	status.Parent = statusBack
	status.Position = UDim2.fromOffset(0, 2)
	status.AnchorPoint = Vector2.new(0, 0)
	status.Size = UDim2.new(1, 0, 1, -4)
	local join = makeButton(bottom, "JoinMatch", "Join Match", JOIN_COLOR, UDim2.fromOffset(240, MIN_TARGET + 6))
	join.AnchorPoint = Vector2.new(0.5, 0)
	join.Position = UDim2.new(0.5, 0, 0, 42)
	join.Visible = false

	local connections: { RBXScriptConnection } = {
		prev.Activated:Connect(callbacks.onPrev),
		nextBtn.Activated:Connect(callbacks.onNext),
		back.Activated:Connect(callbacks.onBack),
		join.Activated:Connect(callbacks.onJoin),
	}
	gui.Parent = playerGui

	local hud: Hud
	hud = {
		gui = gui,
		setTitle = function(text: string)
			title.Text = text
		end,
		setHint = function(text: string)
			hint.Text = text
		end,
		setStatus = function(text: string)
			statusBack.Visible = text ~= ""
			status.Text = text
		end,
		setJoinVisible = function(visible: boolean)
			join.Visible = visible
		end,
		setTargetCount = function(count: number)
			local enabled = count > 1
			prev.Active = enabled
			nextBtn.Active = enabled
			prev.BackgroundTransparency = if enabled then 0 else 0.6
			nextBtn.BackgroundTransparency = if enabled then 0 else 0.6
		end,
		destroy = function()
			for _, c in connections do
				c:Disconnect()
			end
			binding.destroy()
			gui:Destroy()
		end,
	}
	return hud
end

return SpectatorHud
