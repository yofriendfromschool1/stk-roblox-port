--!strict
-- src/client/ui/TutorialOverlay.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The tutorial's instructor box: the bespectacled penguin (data/gui/icons/tutorial.png, help1.stkgui), the open
-- objective and, at the end, the way back to the menu. Objectives live in shared/race/TutorialState.lua; this module
-- reads the local (predicted) kart each frame. Nothing here is trusted by the server.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("../menu/ClassicSkin")
local ClientSessionState = require("../ClientSessionState")
local ClientSettingsState = require("../ClientSettingsState")
local ResponsiveUI = require("./ResponsiveUI")
local ItemTuning = require(Shared.ItemTuning)
local MenuIcons = require(Shared.menu.MenuIcons)
local TimeTrialSanity = require(Shared.achievements.TimeTrialSanity)
local TutorialState = require(Shared.race.TutorialState)

local TutorialOverlay = {}

local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui") :: PlayerGui

local gui = ResponsiveUI.createContentGui("OpenKartTutorialGui", 8)
gui.Enabled = false
gui.Parent = playerGui

local box = ClassicSkin.makeGlassBox(gui, "InstructorBox", UDim2.new(0.5, 0, 0, 4), UDim2.fromScale(0.46, 0), 10)
box.AnchorPoint = Vector2.new(0.5, 0)
box.AutomaticSize = Enum.AutomaticSize.Y
local sizeLimit = Instance.new("UISizeConstraint")
sizeLimit.MinSize = Vector2.new(330, 92)
sizeLimit.MaxSize = Vector2.new(640, 220)
sizeLimit.Parent = box

local portrait = Instance.new("ImageLabel")
portrait.Name = "Instructor"
portrait.BackgroundTransparency = 1
portrait.Position = UDim2.fromOffset(8, 8)
portrait.Size = UDim2.fromOffset(72, 72)
portrait.ScaleType = Enum.ScaleType.Fit
portrait.Image = MenuIcons.Tutorial
portrait.ZIndex = 12
portrait.Parent = box

local column = Instance.new("Frame")
column.Name = "Text"
column.BackgroundTransparency = 1
column.Position = UDim2.fromOffset(88, 6)
column.Size = UDim2.new(1, -98, 0, 0)
column.AutomaticSize = Enum.AutomaticSize.Y
column.ZIndex = 11
column.Parent = box
local columnLayout = Instance.new("UIListLayout")
columnLayout.SortOrder = Enum.SortOrder.LayoutOrder
columnLayout.Padding = UDim.new(0, 3)
columnLayout.Parent = column
local columnPad = Instance.new("UIPadding")
columnPad.PaddingBottom = UDim.new(0, 8)
columnPad.Parent = column

local function makeLine(name: string, order: number, textSize: number, color: Color3): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.Name = name
	lbl.LayoutOrder = order
	lbl.Size = UDim2.fromScale(1, 0)
	lbl.AutomaticSize = Enum.AutomaticSize.Y
	lbl.BackgroundTransparency = 1
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextSize = textSize
	lbl.TextWrapped = true
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextColor3 = color
	lbl.TextStrokeTransparency = 0.5
	lbl.ZIndex = 12
	lbl.Parent = column
	return lbl
end

local titleLine = makeLine("Title", 1, 17, ClassicSkin.COLOR_TEXT_EMPHASIS)
local bodyLine = makeLine("Body", 2, 15, Color3.fromRGB(255, 255, 255))

local buttons = Instance.new("Frame")
buttons.Name = "Buttons"
buttons.LayoutOrder = 3
buttons.BackgroundTransparency = 1
buttons.Size = UDim2.new(1, 0, 0, 40)
buttons.Visible = false
buttons.ZIndex = 12
buttons.Parent = column

-- The box and its buttons live as long as the client, so their connections are never dropped.
local function trackConn(_: RBXScriptConnection) end

local state: TutorialState.State? = nil
local stateSeq: number? = nil
local dismissed = false
local remote: RemoteEvent? = nil

local menuButton = ClassicSkin.makeGlassButton(
	buttons,
	"BackToMenu",
	"Back to menu",
	UDim2.fromScale(0, 0),
	UDim2.new(0.48, 0, 0, 38),
	trackConn
)
local practiceButton = ClassicSkin.makeGlassButton(
	buttons,
	"KeepPractising",
	"Keep practicing",
	UDim2.fromScale(0.52, 0),
	UDim2.new(0.48, 0, 0, 38),
	trackConn
)
trackConn(menuButton.Activated:Connect(function()
	if remote ~= nil then
		remote:FireServer("RETURN_TO_MENU")
	end
end))
trackConn(practiceButton.Activated:Connect(function()
	dismissed = true
	gui.Enabled = false
end))

local function keyNames(): { [string]: string }
	local preferred = UserInputService.PreferredInput
	if preferred == Enum.PreferredInput.Touch then
		return { accelerate = "accelerate", drift = "Drift", fire = "Fire", nitro = "Nitro" }
	end
	local input = ClientSettingsState.get().input
	local bindings: any = if preferred == Enum.PreferredInput.Gamepad then input.gamepad else input.keyboard
	return {
		accelerate = tostring(bindings.accelerate),
		drift = tostring(bindings.drift),
		fire = tostring(bindings.fire),
		nitro = tostring(bindings.nitro),
	}
end

local shownText = ""

local function render()
	local current = state
	if current == nil then
		return
	end
	local step = TutorialState.current(current)
	local title, body
	if step == nil then
		title = "Tutorial complete!"
		body = "You know how to drive, skid, use powerups and boost. Good luck on the track!"
	else
		title = `Step {current.index} of {#TutorialState.STEPS}: {step.title}`
		local names = keyNames()
		body = (string.gsub(step.text, "{(%a+)}", names))
	end
	buttons.Visible = step == nil
	if title .. body ~= shownText then
		shownText = title .. body
		titleLine.Text = title
		bodyLine.Text = body
	end
end

local function hide()
	gui.Enabled = false
	state = nil
	stateSeq = nil
end

ClientSessionState.subscribe(function(session)
	if session.phase ~= "RACING" or session.config.tutorial ~= true then
		hide()
	end
end)

-- Called once per rendered frame of a tutorial race. `loadSeq` changes on a restart, which starts the steps over.
function TutorialOverlay.frame(
	kart: any,
	lapDistanceM: number,
	track: any,
	commandRemote: RemoteEvent?,
	loadSeq: number
)
	remote = commandRemote
	if state == nil or stateSeq ~= loadSeq then
		local points = track.drivelineQuadCenters
		state = TutorialState.create(
			TimeTrialSanity.drivelineLengthM(points),
			TutorialState.firstCurveDistance(points, track.startPos)
		)
		stateSeq = loadSeq
		dismissed = false
		shownText = ""
	end
	local current = state :: TutorialState.State
	local skid = kart.skid.state :: string
	local result = TutorialState.observe(current, {
		lapDistanceM = lapDistanceM,
		skidAccumulating = string.sub(skid, 1, 15) == "SKID_ACCUMULATE",
		skidTier = kart.skid.currentTier,
		skidBoosting = string.sub(skid, 1, 13) == "SKID_SHOW_GFX",
		heldCount = kart.heldPowerupCount,
		nitroEnergy = kart.nitro.energy,
		nitroActive = kart.nitro.active,
		hasAttachment = kart.attachmentType ~= ItemTuning.ATTACHMENT_NONE
			and kart.attachmentType ~= ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD,
	})
	if result.wantsBanana and commandRemote ~= nil then
		commandRemote:FireServer("TUTORIAL_BANANA")
	end
	gui.Enabled = not dismissed
	render()
end

return TutorialOverlay
