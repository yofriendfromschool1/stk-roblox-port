--!strict
-- src/shared/menu/PauseMenuState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/dialogs/race_paused_dialog.cpp:L67-L442 (STK 1.5)
-- Pure Luau pause dialog state machine, button configuration (solo vs lobby), and keyboard/gamepad focus.

export type PauseView = "CLOSED" | "PAUSE" | "OPTIONS" | "HELP"
export type PauseActionId = "backbtn" | "exit" | "newrace" | "restart" | "options" | "help"
export type PauseButtonSpec = {
	id: PauseActionId,
	iconKey: string,
	label: string,
	row: "TOP" | "BOTTOM",
}
export type ActionEffect =
	"NONE"
	| "RESUME"
	| "OPEN_OPTIONS"
	| "OPEN_HELP"
	| "RETURN_TO_PAUSE"
	| "EXIT_TO_MENU"
	| "SETUP_NEW_RACE"
	| "BACK_TO_LOBBY"
	| "RESTART_RACE"

export type State = {
	view: PauseView,
	inLobbySession: boolean,
	focusedId: PauseActionId,
	lastBottomFocusedId: PauseActionId,
}

local TOP_BUTTON: PauseButtonSpec = table.freeze({
	id = "backbtn" :: PauseActionId,
	iconKey = "Back",
	label = "Back to Race",
	row = "TOP" :: "TOP",
})

local LOBBY_BUTTONS: { PauseButtonSpec } = table.freeze({
	TOP_BUTTON,
	table.freeze({
		id = "exit" :: PauseActionId,
		iconKey = "MainQuit",
		label = "Exit Race",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "newrace" :: PauseActionId,
		iconKey = "MainRace",
		label = "Back to lobby",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "options" :: PauseActionId,
		iconKey = "MainOptions",
		label = "Options",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({ id = "help" :: PauseActionId, iconKey = "MainHelp", label = "Help", row = "BOTTOM" :: "BOTTOM" }),
})

local SOLO_BUTTONS: { PauseButtonSpec } = table.freeze({
	TOP_BUTTON,
	table.freeze({
		id = "exit" :: PauseActionId,
		iconKey = "MainQuit",
		label = "Exit Race",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "newrace" :: PauseActionId,
		iconKey = "MainRace",
		label = "Setup New Race",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "restart" :: PauseActionId,
		iconKey = "Restart",
		label = "Restart Race",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "options" :: PauseActionId,
		iconKey = "MainOptions",
		label = "Options",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({ id = "help" :: PauseActionId, iconKey = "MainHelp", label = "Help", row = "BOTTOM" :: "BOTTOM" }),
})

local PauseMenuState = {}

local function getBottomIds(inLobbySession: boolean): { PauseActionId }
	if inLobbySession then
		return { "exit", "newrace", "options", "help" }
	end
	return { "exit", "newrace", "restart", "options", "help" }
end

local function isValidAction(inLobbySession: boolean, actionId: PauseActionId): boolean
	if actionId == "backbtn" then
		return true
	end
	for _, id in ipairs(getBottomIds(inLobbySession)) do
		if id == actionId then
			return true
		end
	end
	return false
end

function PauseMenuState.create(inLobbySession: boolean?): State
	return {
		view = "CLOSED",
		inLobbySession = inLobbySession == true,
		focusedId = "backbtn",
		lastBottomFocusedId = "exit",
	}
end

function PauseMenuState.isOpen(state: State): boolean
	return state.view ~= "CLOSED"
end

function PauseMenuState.isInputSuppressed(state: State): boolean
	return state.view ~= "CLOSED"
end

-- The tutorial's way out ("Skip / Exit Tutorial") replaces "Exit Race".
local TUTORIAL_BUTTONS: { PauseButtonSpec } = {}
for _, spec in SOLO_BUTTONS do
	local copy = table.clone(spec)
	if copy.id == "exit" then
		copy.label = "Skip / Exit Tutorial"
	end
	table.insert(TUTORIAL_BUTTONS, table.freeze(copy))
end
table.freeze(TUTORIAL_BUTTONS)

-- Host vs guest labels in multiplayer so guests know "Back to lobby" only returns themselves
-- and hosts know "End Match" returns everyone to the lobby room.
local LOBBY_HOST_BUTTONS: { PauseButtonSpec } = table.freeze({
	TOP_BUTTON,
	table.freeze({
		id = "exit" :: PauseActionId,
		iconKey = "MainQuit",
		label = "Leave Server",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "newrace" :: PauseActionId,
		iconKey = "MainRace",
		label = "End Match",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "options" :: PauseActionId,
		iconKey = "MainOptions",
		label = "Options",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({ id = "help" :: PauseActionId, iconKey = "MainHelp", label = "Help", row = "BOTTOM" :: "BOTTOM" }),
})

local LOBBY_GUEST_BUTTONS: { PauseButtonSpec } = table.freeze({
	TOP_BUTTON,
	table.freeze({
		id = "exit" :: PauseActionId,
		iconKey = "MainQuit",
		label = "Leave Server",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "newrace" :: PauseActionId,
		iconKey = "MainRace",
		label = "Back to lobby",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({
		id = "options" :: PauseActionId,
		iconKey = "MainOptions",
		label = "Options",
		row = "BOTTOM" :: "BOTTOM",
	}),
	table.freeze({ id = "help" :: PauseActionId, iconKey = "MainHelp", label = "Help", row = "BOTTOM" :: "BOTTOM" }),
})

function PauseMenuState.getButtons(inLobbySession: boolean, tutorial: boolean?, isHost: boolean?): { PauseButtonSpec }
	if inLobbySession then
		if isHost == true then
			return LOBBY_HOST_BUTTONS
		elseif isHost == false then
			return LOBBY_GUEST_BUTTONS
		end
		return LOBBY_BUTTONS
	end
	return if tutorial then TUTORIAL_BUTTONS else SOLO_BUTTONS
end

function PauseMenuState.open(state: State, inLobbySession: boolean): boolean
	state.inLobbySession = inLobbySession == true
	state.view = "PAUSE"
	state.focusedId = "backbtn"
	state.lastBottomFocusedId = "exit"
	return true
end

function PauseMenuState.close(state: State): boolean
	if state.view == "CLOSED" then
		return false
	end
	state.view = "CLOSED"
	state.focusedId = "backbtn"
	return true
end

function PauseMenuState.toggle(state: State, inLobbySession: boolean): ActionEffect
	if state.view == "CLOSED" then
		PauseMenuState.open(state, inLobbySession)
		return "NONE"
	elseif state.view == "PAUSE" then
		PauseMenuState.close(state)
		return "RESUME"
	else
		state.view = "PAUSE"
		return "RETURN_TO_PAUSE"
	end
end

function PauseMenuState.back(state: State): ActionEffect
	if state.view == "OPTIONS" or state.view == "HELP" then
		state.view = "PAUSE"
		return "RETURN_TO_PAUSE"
	elseif state.view == "PAUSE" then
		PauseMenuState.close(state)
		return "RESUME"
	end
	return "NONE"
end

function PauseMenuState.activate(state: State, actionId: PauseActionId): ActionEffect
	if state.view ~= "PAUSE" then
		return "NONE"
	end
	if actionId == "backbtn" then
		PauseMenuState.close(state)
		return "RESUME"
	elseif actionId == "options" then
		state.view = "OPTIONS"
		return "OPEN_OPTIONS"
	elseif actionId == "help" then
		state.view = "HELP"
		return "OPEN_HELP"
	elseif actionId == "exit" then
		PauseMenuState.close(state)
		return "EXIT_TO_MENU"
	elseif actionId == "restart" then
		if state.inLobbySession then
			return "NONE"
		end
		PauseMenuState.close(state)
		return "RESTART_RACE"
	elseif actionId == "newrace" then
		PauseMenuState.close(state)
		return if state.inLobbySession then "BACK_TO_LOBBY" else "SETUP_NEW_RACE"
	end
	return "NONE"
end

function PauseMenuState.setFocus(state: State, actionId: PauseActionId): boolean
	if not isValidAction(state.inLobbySession, actionId) then
		return false
	end
	state.focusedId = actionId
	if actionId ~= "backbtn" then
		state.lastBottomFocusedId = actionId
	end
	return true
end

function PauseMenuState.moveFocus(state: State, direction: "UP" | "DOWN" | "LEFT" | "RIGHT"): PauseActionId
	if state.view ~= "PAUSE" then
		return state.focusedId
	end
	local bottom = getBottomIds(state.inLobbySession)
	if direction == "UP" then
		state.focusedId = "backbtn"
		return state.focusedId
	elseif direction == "DOWN" then
		if state.focusedId == "backbtn" then
			local target: PauseActionId = if isValidAction(state.inLobbySession, state.lastBottomFocusedId)
					and state.lastBottomFocusedId ~= "backbtn"
				then state.lastBottomFocusedId
				else bottom[1]
			state.focusedId = target
			state.lastBottomFocusedId = target
		end
		return state.focusedId
	elseif direction == "LEFT" or direction == "RIGHT" then
		if state.focusedId == "backbtn" then
			local target: PauseActionId = if isValidAction(state.inLobbySession, state.lastBottomFocusedId)
					and state.lastBottomFocusedId ~= "backbtn"
				then state.lastBottomFocusedId
				else bottom[1]
			state.focusedId = target
			state.lastBottomFocusedId = target
			return state.focusedId
		end
		local idx = table.find(bottom, state.focusedId) or 1
		local step = if direction == "RIGHT" then 1 else -1
		local nextIdx = ((idx - 1 + step) % #bottom) + 1
		state.focusedId = bottom[nextIdx]
		state.lastBottomFocusedId = state.focusedId
		return state.focusedId
	end
	return state.focusedId
end

function PauseMenuState.onLifecycleReset(state: State): ()
	state.view = "CLOSED"
	state.focusedId = "backbtn"
	state.lastBottomFocusedId = "exit"
end

return PauseMenuState
