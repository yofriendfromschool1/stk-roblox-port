--!strict
-- src/client/arena/BallCamHud.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Soccer ball camera widgets (OpenKart, no STK equivalent): the "BALL CAM" pill while it is on, and in
-- the follow camera an edge arrow pointing at the ball whenever the ball is off screen.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RaceHudMath = require(Shared.hud.RaceHudMath)

local BallCamState = require("../BallCamState")
local ClientArenaBall = require("../ClientArenaBall")

export type Widgets = {
	pill: TextLabel,
	arrow: TextLabel,
}

local BallCamHud = {}

local ARROW_SIZE = 44

function BallCamHud.create(gui: ScreenGui): Widgets
	local pill = Instance.new("TextLabel")
	pill.Name = "BallCamPill"
	pill.BackgroundColor3 = Color3.fromRGB(255, 204, 51)
	pill.BackgroundTransparency = 0.1
	pill.BorderSizePixel = 0
	pill.Font = Enum.Font.GothamBold
	pill.Text = "BALL CAM"
	pill.TextSize = 15
	pill.TextColor3 = Color3.fromRGB(24, 22, 16)
	pill.Visible = false
	pill.Parent = gui
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0.5, 0)
	corner.Parent = pill

	local arrow = Instance.new("TextLabel")
	arrow.Name = "BallArrow"
	arrow.AnchorPoint = Vector2.new(0.5, 0.5)
	arrow.Size = UDim2.fromOffset(ARROW_SIZE, ARROW_SIZE)
	arrow.BackgroundTransparency = 1
	arrow.Font = Enum.Font.GothamBlack
	arrow.Text = "▲"
	arrow.TextSize = 34
	arrow.TextColor3 = Color3.fromRGB(255, 214, 64)
	arrow.TextTransparency = 0.15
	arrow.TextStrokeTransparency = 0.3
	arrow.Visible = false
	arrow.Parent = gui

	return { pill = pill, arrow = arrow }
end

-- The active touch layout, or nil without on-screen controls.
local function touchMode(): string?
	local playerGui = Players.LocalPlayer:FindFirstChildOfClass("PlayerGui")
	local touch = if playerGui ~= nil then playerGui:FindFirstChild("OpenKartTouchControls") else nil
	if touch == nil or not touch:IsA("ScreenGui") or not touch.Enabled then
		return nil
	end
	local mode = touch:GetAttribute("TouchControlsMode")
	return if type(mode) == "string" then mode else "steering_wheel"
end

-- Last value written to each widget, so a frame that changes nothing writes nothing (every write enters the engine).
type Written = {
	pillVisible: boolean?,
	arrowVisible: boolean?,
	pillKey: string?,
	arrowX: number?,
	arrowY: number?,
	arrowRot: number?,
}
local written: { [Widgets]: Written } = setmetatable({}, { __mode = "k" }) :: any

local function setVisible(widget: TextLabel, cache: Written, key: "pillVisible" | "arrowVisible", visible: boolean)
	if cache[key] ~= visible then
		cache[key] = visible
		widget.Visible = visible
	end
end

function BallCamHud.step(widgets: Widgets, gui: ScreenGui)
	local cache = written[widgets]
	if cache == nil then
		cache = {}
		written[widgets] = cache
	end
	local last = cache :: Written
	local camera = Workspace.CurrentCamera
	local safe = gui.AbsoluteSize
	if not BallCamState.available() or camera == nil or safe.X <= 0 then
		setVisible(widgets.pill, last, "pillVisible", false)
		setVisible(widgets.arrow, last, "arrowVisible", false)
		return
	end
	local viewport = camera.ViewportSize
	local inset = math.max(0, viewport.Y - safe.Y)
	local mode = touchMode()

	local rightLimit: number? = nil
	local minY: number? = nil
	if mode ~= nil then
		rightLimit = RaceHudMath.computeMinimapLayout(safe.X, safe.Y, 0, true, inset).x
		local row = RaceHudMath.computeTouchTopRowBounds(safe.X, viewport.Y, inset)
		minY = row.y + row.height + 6
	end
	local rect = RaceHudMath.computeBallCamPillRect(safe.X, rightLimit, minY)
	local pillKey = string.format("%.2f,%.2f,%.2f,%.2f", rect.x, rect.y, rect.width, rect.height)
	if last.pillKey ~= pillKey then
		last.pillKey = pillKey
		widgets.pill.Position = UDim2.fromOffset(rect.x, rect.y)
		widgets.pill.Size = UDim2.fromOffset(rect.width, rect.height)
	end
	setVisible(widgets.pill, last, "pillVisible", BallCamState.isOn())

	local placement: RaceHudMath.BallArrow? = nil
	local ball = ClientArenaBall.getRenderPose()
	if ball ~= nil and not BallCamState.isOn() and ClientArenaBall.isActive() then
		local p = camera.CFrame:PointToObjectSpace(Vector3.new(ball.x, ball.y, ball.z))
		placement = RaceHudMath.computeBallArrow(
			p.X,
			p.Y,
			-p.Z,
			math.tan(math.rad(camera.FieldOfView / 2)),
			viewport.X / math.max(1, viewport.Y),
			RaceHudMath.computeBallArrowArea(safe.X, safe.Y, viewport.Y, mode)
		)
	end
	if placement ~= nil then
		if last.arrowX ~= placement.x or last.arrowY ~= placement.y then
			last.arrowX, last.arrowY = placement.x, placement.y
			widgets.arrow.Position = UDim2.fromOffset(placement.x, placement.y)
		end
		if last.arrowRot ~= placement.rotationDeg then
			last.arrowRot = placement.rotationDeg
			widgets.arrow.Rotation = placement.rotationDeg
		end
	end
	setVisible(widgets.arrow, last, "arrowVisible", placement ~= nil)
end

return BallCamHud
