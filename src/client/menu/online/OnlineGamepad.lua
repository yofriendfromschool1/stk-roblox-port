--!strict
-- src/client/menu/online/OnlineGamepad.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original: gamepad focus and "B = back" for the online screens. STK menus are fully
-- gamepad-navigable (guiengine/screen.cpp); Roblox's GuiService selection does the d-pad movement,
-- this module only gives each screen a sensible default focus and binds the back button.

local ContextActionService = game:GetService("ContextActionService")
local GuiService = game:GetService("GuiService")
local UserInputService = game:GetService("UserInputService")

local OnlineGamepad = {}

local function isGamepadInput(inputType: Enum.UserInputType): boolean
	return inputType == Enum.UserInputType.Gamepad1
		or inputType == Enum.UserInputType.Gamepad2
		or inputType == Enum.UserInputType.Gamepad3
		or inputType == Enum.UserInputType.Gamepad4
end

function OnlineGamepad.isGamepadActive(): boolean
	return isGamepadInput(UserInputService:GetLastInputType())
end

-- Gives `target` gamepad focus when the player is using a pad (keyboard and touch never get a focus box).
function OnlineGamepad.focus(target: GuiObject?)
	if target ~= nil and OnlineGamepad.isGamepadActive() and target:IsDescendantOf(game) then
		GuiService.SelectedObject = target
	end
end

function OnlineGamepad.clear()
	GuiService.SelectedObject = nil
end

-- Binds the pad's B button to `onBack` until the returned function is called.
function OnlineGamepad.bindBack(actionName: string, onBack: () -> ()): () -> ()
	ContextActionService:BindAction(actionName, function(_name: string, state: Enum.UserInputState, _input: InputObject)
		if state == Enum.UserInputState.Begin then
			onBack()
			return Enum.ContextActionResult.Sink
		end
		return Enum.ContextActionResult.Pass
	end, false, Enum.KeyCode.ButtonB)
	return function()
		ContextActionService:UnbindAction(actionName)
	end
end

return OnlineGamepad
