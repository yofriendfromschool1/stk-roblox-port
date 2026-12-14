--!strict
-- src/client/ui/TutorialOverlay.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The tutorial's bottom message banner: STK's static messages (scripting.as GUI::displayStaticMessage) beside the
-- instructor penguin (data/gui/icons/tutorial.png). Triggers and words live in shared/race/TutorialState.lua.
-- Nothing here is trusted by the server: the tutorial earns nothing.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("../menu/ClassicSkin")
local ClientSessionState = require("../ClientSessionState")
local ClientSettingsState = require("../ClientSettingsState")
local ResponsiveUI = require("./ResponsiveUI")
local MenuIcons = require(Shared.menu.MenuIcons)
local RaceState = require(Shared.sim.RaceState)
local TutorialState = require(Shared.race.TutorialState)

local TutorialOverlay = {}

local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui") :: PlayerGui

-- Above the menu (20) so the farewell line survives the return to it.
local gui = ResponsiveUI.createContentGui("OpenKartTutorialGui", 25)
gui.Enabled = false
gui.Parent = playerGui

local box = ClassicSkin.makeGlassBox(gui, "MessageBanner", UDim2.fromScale(0.5, 0.985), UDim2.fromScale(0.56, 0), 10)
box.AnchorPoint = Vector2.new(0.5, 1)
box.AutomaticSize = Enum.AutomaticSize.Y
local sizeLimit = Instance.new("UISizeConstraint")
sizeLimit.MinSize = Vector2.new(330, 84)
sizeLimit.MaxSize = Vector2.new(820, 220)
sizeLimit.Parent = box

local portrait = Instance.new("ImageLabel")
portrait.Name = "Instructor"
portrait.BackgroundTransparency = 1
portrait.Position = UDim2.fromOffset(8, 8)
portrait.Size = UDim2.fromOffset(68, 68)
portrait.ScaleType = Enum.ScaleType.Fit
portrait.Image = MenuIcons.Tutorial
portrait.ZIndex = 12
portrait.Parent = box

local body = Instance.new("TextLabel")
body.Name = "Body"
body.BackgroundTransparency = 1
body.Position = UDim2.fromOffset(84, 8)
body.Size = UDim2.new(1, -96, 0, 68)
body.AutomaticSize = Enum.AutomaticSize.Y
body.Font = ClassicSkin.FONT_BODY
body.TextSize = 19
body.TextWrapped = true
body.TextStrokeTransparency = 0.5
body.ZIndex = 12
body.Parent = box

local bottomPad = Instance.new("UIPadding")
bottomPad.PaddingBottom = UDim.new(0, 8)
bottomPad.Parent = box

local COLORS: { [TutorialState.MessageKind]: Color3 } = {
	info = Color3.fromRGB(255, 255, 255),
	error = Color3.fromRGB(255, 120, 100),
	done = Color3.fromRGB(255, 224, 110),
}

local state: TutorialState.State? = nil
local stateSeq: number? = nil
local lastPos: { x: number, y: number, z: number }? = nil
local farewellUntil = 0.0
local exited = false

local function controls(): TutorialState.Controls
	if UserInputService.PreferredInput ~= Enum.PreferredInput.Touch then
		return "keys"
	end
	local mode = ClientSettingsState.get().input.touch.controls
	if mode == "accelerometer" then
		return "tilt"
	elseif mode == "gyroscope" then
		return "gyro"
	end
	return "wheel"
end

local function keyNames(): { [string]: string }
	local input = ClientSettingsState.get().input
	local gamepad = UserInputService.PreferredInput == Enum.PreferredInput.Gamepad
	local bindings: any = if gamepad then input.gamepad else input.keyboard
	local out: { [string]: string } = {}
	for _, action in { "accelerate", "steerLeft", "steerRight", "drift", "fire", "nitro", "lookBack", "rescue" } do
		out[action] = tostring(bindings[action] or "")
	end
	if gamepad then
		out.steerLeft, out.steerRight = "Left Stick left", "Left Stick right"
	end
	return out
end

local shownText = ""

local function show(text: string, kind: TutorialState.MessageKind)
	gui.Enabled = text ~= ""
	if text ~= shownText then
		shownText = text
		body.Text = text
		body.TextColor3 = COLORS[kind]
	end
end

local function reset()
	state = nil
	stateSeq = nil
	lastPos = nil
	exited = false
end

ClientSessionState.subscribe(function(session)
	if session.phase == "RACING" and session.config.tutorial == true then
		return
	end
	local farewell = farewellUntil - os.clock()
	reset()
	if farewell <= 0 then
		gui.Enabled = false
	end
end)

-- Called once per rendered frame of a tutorial race. `loadSeq` changes on a restart, which starts over.
function TutorialOverlay.frame(
	pos: { x: number, y: number, z: number },
	raceTick: number,
	track: any,
	commandRemote: RemoteEvent?,
	loadSeq: number
)
	if state == nil or stateSeq ~= loadSeq then
		state = TutorialState.create(track.actionTriggers)
		stateSeq = loadSeq
		lastPos = nil
		exited = false
		farewellUntil = 0
	end
	local current = state :: TutorialState.State
	local prev = lastPos or pos
	lastPos = { x = pos.x, y = pos.y, z = pos.z }
	local result = TutorialState.observe(current, prev, pos, raceTick)

	local id = current.current
	local message = if id ~= nil then TutorialState.MESSAGES[id] else nil
	if raceTick < RaceState.GO_TICK then
		show(TutorialState.START_BOOST, "info")
	elseif id ~= nil and message ~= nil then
		show(TutorialState.text(id, controls(), keyNames()), message.kind)
	else
		show("", "info")
	end

	if result.exit and not exited then
		exited = true
		farewellUntil = os.clock() + TutorialState.FAREWELL_SEC
		show(TutorialState.text("tutorial_endmessage", controls(), keyNames()), "done")
		local seq = stateSeq
		task.delay(TutorialState.FAREWELL_SEC, function()
			-- A new tutorial started meanwhile owns the banner.
			if state == nil or stateSeq == seq then
				farewellUntil = 0
				gui.Enabled = false
			end
		end)
		if commandRemote ~= nil then
			commandRemote:FireServer("RETURN_TO_MENU")
		end
	end
end

return TutorialOverlay
