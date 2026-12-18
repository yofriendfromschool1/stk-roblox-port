--!strict
-- src/client/vr/VRKeyboard.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_keyboard.cpp:L50-L400: an in-world keyboard that hangs below the menu
-- while a text field is being edited. The keys are ordinary TextButtons, so the VR laser, a mouse (desktop preview)
-- and touch all press them. Text fields are written directly; chat goes through TextChatService, which filters it.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")
local TextChatService = game:GetService("TextChatService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClientSettingsState = require("../ClientSettingsState")
local SfxCatalog = require(Shared.audio.SfxCatalog)
local VRKeyboardLayout = require(Shared.vr.VRKeyboardLayout)
local VRParts = require("./VRParts")

local VRKeyboard = {}

local CHAT_MAX = 200
local function rgb(r: number, g: number, b: number): Color3
	return Color3.new(r, g, b)
end
local BACKGROUND = rgb(0.035, 0.045, 0.065)
local CHAR = rgb(0.15, 0.18, 0.25)
local SPECIAL = rgb(0.10, 0.12, 0.17)
local ACTIVE = rgb(0.80, 0.45, 0.10)
local HOVER = rgb(0.24, 0.33, 0.50)
local OUTLINE = rgb(0.45, 0.80, 1.0)
local PRESSED = rgb(1.0, 0.62, 0.15)

type Target = { box: TextBox?, chat: string }

type Open = {
	part: Part,
	gui: SurfaceGui,
	preview: TextLabel,
	keys: Frame,
	state: VRKeyboardLayout.State,
	target: Target,
}

local open: Open? = nil
local sound: Sound? = nil
local attached: { [TextBox]: { button: TextButton, editable: boolean, clear: boolean } } = {}

local function plopp()
	local audio = ClientSettingsState.get().audio
	if audio.masterMuted or audio.uiVolume <= 0 then
		return
	end
	local existing = sound
	local s: Sound = existing or Instance.new("Sound")
	if existing == nil then
		s.Name = "VrKeyboardPlopp"
		local entry = SfxCatalog.get("plopp")
		if entry ~= nil then
			s.SoundId = entry.assetId
		end
		s.Parent = SoundService
		sound = s
	end
	s.Volume = 0.4 * math.clamp(audio.uiVolume, 0, 1)
	if s.SoundId ~= "" then
		SoundService:PlayLocalSound(s)
	end
end

function VRKeyboard.isOpen(): boolean
	return open ~= nil
end

-- The world part showing the keyboard (for the pointer), while open.
function VRKeyboard.part(): Part?
	local o = open
	return if o ~= nil then o.part else nil
end

local function currentText(o: Open): string
	local box = o.target.box
	return if box ~= nil then box.Text else o.target.chat
end

function VRKeyboard.close()
	local o = open
	if o ~= nil then
		open = nil
		o.gui:Destroy()
		o.part:Destroy()
	end
end

-- What screens listen for on Enter (FocusLost with enterPressed) has to come from the engine: focus the field for an
-- instant and let go of it as "submitted".
local function submitBox(box: TextBox)
	pcall(function()
		box.TextEditable = true
		box:CaptureFocus()
		box:ReleaseFocus(true)
		box.TextEditable = false
	end)
end

local function sendChat(text: string)
	if string.match(text, "%S") == nil then
		return
	end
	task.spawn(function()
		pcall(function()
			local channels = TextChatService:FindFirstChild("TextChannels")
			local general = channels and channels:FindFirstChild("RBXGeneral")
			if general ~= nil and general:IsA("TextChannel") then
				general:SendAsync(text)
			end
		end)
	end)
end

local rebuild: (Open) -> ()

local function press(o: Open, key: VRKeyboardLayout.Key)
	plopp()
	local shift, symbols = o.state.shift, o.state.symbols
	local result = VRKeyboardLayout.press(o.state, key, currentText(o))
	local box = o.target.box
	if box ~= nil then
		box.Text = result.text
	else
		o.target.chat = string.sub(result.text, 1, CHAT_MAX)
	end
	if result.enter then
		if box ~= nil then
			submitBox(box)
		else
			sendChat(o.target.chat)
		end
	end
	if result.close then
		VRKeyboard.close()
	elseif o.state.shift ~= shift or o.state.symbols ~= symbols then
		rebuild(o)
	end
end

rebuild = function(o: Open)
	o.keys:ClearAllChildren()
	for _, key in VRKeyboardLayout.keys(o.state) do
		local base = if key.action == "char" then CHAR else SPECIAL
		if key.action == "shift" and o.state.shift > 0 then
			base = ACTIVE
		end
		local button = Instance.new("TextButton")
		button.Name = "Key_" .. key.label
		button.Position = UDim2.fromOffset(key.x, key.y)
		button.Size = UDim2.fromOffset(key.w, key.h)
		button.BackgroundColor3 = base
		button.BorderSizePixel = 0
		button.AutoButtonColor = false
		button.Font = Enum.Font.GothamBold
		button.TextSize = if #key.label > 1 then 40 else 56
		button.TextColor3 = Color3.new(1, 1, 1)
		button.Text = key.label
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(0, 12)
		corner.Parent = button
		local stroke = Instance.new("UIStroke")
		stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
		stroke.Color = OUTLINE
		stroke.Thickness = 3
		stroke.Enabled = false
		stroke.Parent = button
		button.MouseEnter:Connect(function()
			stroke.Enabled = true
			button.BackgroundColor3 = HOVER
		end)
		button.MouseLeave:Connect(function()
			stroke.Enabled = false
			button.BackgroundColor3 = base
		end)
		button.Activated:Connect(function()
			button.BackgroundColor3 = PRESSED
			task.delay(0.12, function()
				if button.Parent ~= nil then
					button.BackgroundColor3 = base
				end
			end)
			press(o, key)
		end)
		button.Parent = o.keys
	end
end

local function show(target: Target)
	VRKeyboard.close()
	local player = Players.LocalPlayer
	local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return
	end
	local part = VRParts.new(Workspace, "OpenKartVrKeyboard")
	part.Transparency = 1
	part.CFrame = CFrame.new(0, -1000, 0)
	local gui = Instance.new("SurfaceGui")
	gui.Name = "OpenKartVrKeyboard"
	gui.Adornee = part
	gui.Face = Enum.NormalId.Front
	gui.LightInfluence = 0
	gui.AlwaysOnTop = true
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = Vector2.new(VRKeyboardLayout.WIDTH, VRKeyboardLayout.HEIGHT)
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.ResetOnSpawn = false

	local background = Instance.new("Frame")
	background.Size = UDim2.fromScale(1, 1)
	background.BackgroundColor3 = BACKGROUND
	background.BorderSizePixel = 0
	background.Parent = gui
	local preview = Instance.new("TextLabel")
	preview.Position = UDim2.fromOffset(VRKeyboardLayout.GAP, VRKeyboardLayout.GAP)
	preview.Size = UDim2.fromOffset(
		VRKeyboardLayout.WIDTH - 2 * VRKeyboardLayout.GAP,
		VRKeyboardLayout.PREVIEW_HEIGHT - VRKeyboardLayout.GAP
	)
	preview.BackgroundColor3 = rgb(0.90, 0.92, 0.95)
	preview.BorderSizePixel = 0
	preview.Font = Enum.Font.Gotham
	preview.TextSize = 54
	preview.TextColor3 = Color3.fromRGB(20, 24, 32)
	preview.TextXAlignment = Enum.TextXAlignment.Left
	preview.TextTruncate = Enum.TextTruncate.AtEnd
	preview.Parent = background
	local padding = Instance.new("UIPadding")
	padding.PaddingLeft = UDim.new(0, 20)
	padding.Parent = preview
	local keys = Instance.new("Frame")
	keys.Size = UDim2.fromScale(1, 1)
	keys.BackgroundTransparency = 1
	keys.Parent = background
	gui.Parent = playerGui

	local o: Open = {
		part = part,
		gui = gui,
		preview = preview,
		keys = keys,
		state = VRKeyboardLayout.newState(),
		target = target,
	}
	open = o
	rebuild(o)
end

function VRKeyboard.openFor(box: TextBox)
	show({ box = box, chat = "" })
end

function VRKeyboard.openChat()
	show({ box = nil, chat = "" })
end

local function isTargetVisible(box: TextBox): boolean
	local cur: Instance? = box
	while cur ~= nil do
		if cur:IsA("GuiObject") and not cur.Visible then
			return false
		elseif cur:IsA("LayerCollector") and not cur.Enabled then
			return false
		end
		cur = cur.Parent
	end
	return true
end

-- Place the keyboard (world) and blink its cursor. Called once per render frame while open.
function VRKeyboard.step(cf: CFrame, width: number, height: number)
	local o = open
	if o == nil then
		return
	end
	local box = o.target.box
	if box ~= nil and (box.Parent == nil or attached[box] == nil or not isTargetVisible(box)) then
		VRKeyboard.close()
		return
	end
	o.part.Size = Vector3.new(width, height, 0.02)
	o.part.CFrame = cf
	o.preview.Text = currentText(o) .. (if os.clock() % 1 < 0.6 then "|" else "")
end

-- Make a text field open this keyboard instead of the engine's while it lives on a VR panel.
function VRKeyboard.attach(box: TextBox)
	if attached[box] ~= nil then
		return
	end
	local button = Instance.new("TextButton")
	button.Name = "VrKeyboardOpener"
	button.Size = UDim2.fromScale(1, 1)
	button.BackgroundTransparency = 1
	button.Text = ""
	button.ZIndex = box.ZIndex + 1
	button.Parent = box
	attached[box] = { button = button, editable = box.TextEditable, clear = box.ClearTextOnFocus }
	box.TextEditable = false
	box.ClearTextOnFocus = false
	button.Activated:Connect(function()
		plopp()
		VRKeyboard.openFor(box)
	end)
	box.Destroying:Connect(function()
		attached[box] = nil
	end)
end

function VRKeyboard.detach(box: TextBox)
	local entry = attached[box]
	if entry ~= nil then
		attached[box] = nil
		box.TextEditable = entry.editable
		box.ClearTextOnFocus = entry.clear
		entry.button:Destroy()
	end
end

return VRKeyboard
