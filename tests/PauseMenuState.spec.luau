--!strict
-- tests/PauseMenuState.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local PauseMenuState = require("../src/shared/menu/PauseMenuState")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

local tests: { { name: string, fn: () -> () } } = {}

table.insert(tests, {
	name = "starts closed with input unsuppressed",
	fn = function()
		local st = PauseMenuState.create(false)
		assertEqual(st.view, "CLOSED", "initial view")
		assertTrue(not PauseMenuState.isOpen(st), "not open initially")
		assertTrue(not PauseMenuState.isInputSuppressed(st), "input not suppressed initially")
		assertEqual(st.focusedId, "backbtn", "default focus")
	end,
})

table.insert(tests, {
	name = "solo vs lobby button layouts match STK 1.5 without chat or emoji",
	fn = function()
		local solo = PauseMenuState.getButtons(false)
		assertEqual(#solo, 6, "solo button count (1 top + 5 bottom)")
		assertEqual(solo[1].id, "backbtn", "solo top")
		assertEqual(solo[1].row, "TOP", "solo top row")
		assertEqual(solo[1].label, "Back to Race", "solo top label")
		assertEqual(solo[2].id, "exit", "solo 1")
		assertEqual(solo[3].id, "newrace", "solo 2")
		assertEqual(solo[3].label, "Setup New Race", "solo newrace label")
		assertEqual(solo[4].id, "restart", "solo 3")
		assertEqual(solo[4].label, "Restart Race", "solo restart label")
		assertEqual(solo[5].id, "options", "solo 4")
		assertEqual(solo[6].id, "help", "solo 5")

		local lobby = PauseMenuState.getButtons(true)
		assertEqual(#lobby, 5, "lobby button count (1 top + 4 bottom)")
		assertEqual(lobby[1].id, "backbtn", "lobby top")
		assertEqual(lobby[2].id, "exit", "lobby 1")
		assertEqual(lobby[3].id, "newrace", "lobby 2")
		assertEqual(lobby[3].label, "Back to lobby", "lobby newrace label")
		assertEqual(lobby[4].id, "options", "lobby 3")
		assertEqual(lobby[5].id, "help", "lobby 4")
	end,
})

table.insert(tests, {
	name = "Closed <-> PauseDialog <-> Options / Help transitions and toggle behavior",
	fn = function()
		local st = PauseMenuState.create(false)
		assertEqual(PauseMenuState.toggle(st, false), "NONE", "toggle from closed opens")
		assertEqual(st.view, "PAUSE", "view is PAUSE")
		assertTrue(PauseMenuState.isOpen(st), "isOpen true")
		assertTrue(PauseMenuState.isInputSuppressed(st), "input suppressed while paused")

		assertEqual(PauseMenuState.activate(st, "options"), "OPEN_OPTIONS", "open options")
		assertEqual(st.view, "OPTIONS", "view is OPTIONS")
		assertTrue(PauseMenuState.isInputSuppressed(st), "input still suppressed in options")
		assertEqual(PauseMenuState.back(st), "RETURN_TO_PAUSE", "back from options returns to pause")
		assertEqual(st.view, "PAUSE", "back to PAUSE")

		assertEqual(PauseMenuState.activate(st, "help"), "OPEN_HELP", "open help")
		assertEqual(st.view, "HELP", "view is HELP")
		assertEqual(PauseMenuState.toggle(st, false), "RETURN_TO_PAUSE", "toggle from help returns to pause")
		assertEqual(st.view, "PAUSE", "back to PAUSE")

		assertEqual(PauseMenuState.toggle(st, false), "RESUME", "toggle from pause resumes")
		assertEqual(st.view, "CLOSED", "view is CLOSED")
		assertTrue(not PauseMenuState.isInputSuppressed(st), "input unsuppressed after resume")
	end,
})

table.insert(tests, {
	name = "action effects for solo vs lobby",
	fn = function()
		local solo = PauseMenuState.create(false)
		PauseMenuState.open(solo, false)
		assertEqual(PauseMenuState.activate(solo, "backbtn"), "RESUME", "backbtn resumes")
		assertEqual(solo.view, "CLOSED", "closed after backbtn")

		PauseMenuState.open(solo, false)
		assertEqual(PauseMenuState.activate(solo, "restart"), "RESTART_RACE", "solo restart")
		assertEqual(solo.view, "CLOSED", "closed after restart")

		PauseMenuState.open(solo, false)
		assertEqual(PauseMenuState.activate(solo, "newrace"), "SETUP_NEW_RACE", "solo newrace")
		assertEqual(solo.view, "CLOSED", "closed after newrace")

		PauseMenuState.open(solo, false)
		assertEqual(PauseMenuState.activate(solo, "exit"), "EXIT_TO_MENU", "solo exit")
		assertEqual(solo.view, "CLOSED", "closed after exit")

		local lobby = PauseMenuState.create(true)
		PauseMenuState.open(lobby, true)
		assertEqual(PauseMenuState.activate(lobby, "restart"), "NONE", "lobby has no restart")
		assertEqual(lobby.view, "PAUSE", "still paused")
		assertEqual(PauseMenuState.activate(lobby, "newrace"), "BACK_TO_LOBBY", "lobby back to lobby")
		assertEqual(lobby.view, "CLOSED", "closed after back to lobby")
	end,
})

table.insert(tests, {
	name = "keyboard/gamepad focus navigation wraps bottom row and preserves last bottom focus",
	fn = function()
		local st = PauseMenuState.create(true)
		PauseMenuState.open(st, true)
		assertEqual(st.focusedId, "backbtn", "starts on backbtn")
		assertEqual(PauseMenuState.moveFocus(st, "DOWN"), "exit", "DOWN moves to first bottom")
		assertEqual(PauseMenuState.moveFocus(st, "LEFT"), "help", "LEFT wraps to last bottom")
		assertEqual(PauseMenuState.moveFocus(st, "RIGHT"), "exit", "RIGHT wraps to first bottom")
		assertEqual(PauseMenuState.moveFocus(st, "RIGHT"), "newrace", "RIGHT advances")
		assertEqual(PauseMenuState.moveFocus(st, "UP"), "backbtn", "UP returns to backbtn")
		assertEqual(PauseMenuState.moveFocus(st, "DOWN"), "newrace", "DOWN restores lastBottomFocusedId")
	end,
})

table.insert(tests, {
	name = "onLifecycleReset clears pause, options, and help cleanly",
	fn = function()
		local st = PauseMenuState.create(false)
		PauseMenuState.open(st, false)
		PauseMenuState.activate(st, "options")
		assertEqual(st.view, "OPTIONS", "in options")
		PauseMenuState.onLifecycleReset(st)
		assertEqual(st.view, "CLOSED", "reset closes view")
		assertTrue(not PauseMenuState.isOpen(st), "not open after reset")
		assertTrue(not PauseMenuState.isInputSuppressed(st), "input unsuppressed after reset")
	end,
})

return tests
