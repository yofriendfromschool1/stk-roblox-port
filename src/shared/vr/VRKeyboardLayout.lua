--!strict
-- src/shared/vr/VRKeyboardLayout.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_keyboard.hpp:L37-L80, vr_keyboard.cpp:L50-L123 (keys and sizes),
-- L339-L377 (what each key does) and L146-L170 (where the panel hangs). Pure.

local VRKeyboardLayout = {}

VRKeyboardLayout.WIDTH = 1280
VRKeyboardLayout.HEIGHT = 640
VRKeyboardLayout.PREVIEW_HEIGHT = 104
VRKeyboardLayout.GAP = 8

export type Action = "char" | "shift" | "symbols" | "space" | "backspace" | "clear" | "enter" | "close"

export type Key = {
	action: Action,
	char: string?,
	label: string,
	x: number,
	y: number,
	w: number,
	h: number,
}

export type State = {
	shift: number, -- 0 off, 1 next letter, 2 lock
	symbols: boolean,
}

type Spec = { action: Action, label: string, char: string, width: number }

function VRKeyboardLayout.newState(): State
	return { shift = 0, symbols = false }
end

local function spec(action: Action, label: string, char: string, width: number): Spec
	return { action = action, label = label, char = char, width = width }
end

function VRKeyboardLayout.keys(state: State): { Key }
	local W, GAP = VRKeyboardLayout.WIDTH, VRKeyboardLayout.GAP
	local rowHeight = (VRKeyboardLayout.HEIGHT - VRKeyboardLayout.PREVIEW_HEIGHT - 6 * GAP) // 5
	local keys: { Key } = {}
	-- one row: keys with relative widths filling the line
	local function row(index: number, specs: { Spec })
		local total = 0
		for _, entry in specs do
			total += entry.width
		end
		local unit = (W - GAP * (#specs + 1)) / total
		local x = GAP
		for _, entry in specs do
			local width = entry.width
			table.insert(keys, {
				action = entry.action,
				char = if entry.char ~= "" then entry.char else nil,
				label = entry.label,
				x = math.floor(x),
				y = VRKeyboardLayout.PREVIEW_HEIGHT + GAP + index * (rowHeight + GAP),
				w = math.floor(width * unit),
				h = rowHeight,
			})
			x += width * unit + GAP
		end
	end
	local function chars(list: string): { Spec }
		local out: { Spec } = {}
		for c in string.gmatch(list, ".") do
			if state.shift > 0 and string.match(c, "%l") ~= nil then
				c = string.upper(c)
			end
			table.insert(out, spec("char", c, c, 1))
		end
		return out
	end

	local r0 = chars("1234567890")
	table.insert(r0, spec("backspace", "Back", "", 1.8))
	row(0, r0)
	row(1, chars(if state.symbols then "!@#$%^&*()" else "qwertyuiop"))
	local r2 = chars(if state.symbols then "-_=+[]{};" else "asdfghjkl")
	table.insert(r2, spec("enter", "Enter", "", 1.8))
	row(2, r2)
	local r3 = chars(if state.symbols then ":'\"<>/?\\|" else "zxcvbnm,.")
	table.insert(r3, 1, spec("shift", if state.shift == 2 then "CAPS" else "Shift", "", 1.6))
	row(3, r3)
	row(4, {
		spec("symbols", if state.symbols then "ABC" else "123/Sym", "", 1.7),
		spec("clear", "Clear", "", 1.5),
		spec("space", "Space", " ", 5.0),
		spec("char", "-", "-", 1.0),
		spec("char", "@", "@", 1.0),
		spec("close", "Close", "", 1.7),
	})
	return keys
end

export type Result = {
	text: string,
	enter: boolean,
	close: boolean,
}

-- What pressing `key` does to the field's text. Mutates the keyboard state (shift / symbols).
function VRKeyboardLayout.press(state: State, key: Key, text: string): Result
	local result: Result = { text = text, enter = false, close = false }
	local action = key.action
	if action == "char" or action == "space" then
		result.text = text .. (key.char or "")
		if state.shift == 1 then
			state.shift = 0
		end
	elseif action == "backspace" then
		local last = utf8.offset(text, -1)
		result.text = if last ~= nil then string.sub(text, 1, last - 1) else ""
	elseif action == "clear" then
		result.text = ""
	elseif action == "enter" then
		result.enter, result.close = true, true
	elseif action == "close" then
		result.close = true
	elseif action == "shift" then
		state.shift = (state.shift + 1) % 3
	elseif action == "symbols" then
		state.symbols = not state.symbols
	end
	return result
end

export type Placement = {
	distance: number, -- ahead of the eye
	centerY: number, -- relative to the eye
	width: number,
	height: number,
}

-- Hangs the keyboard just below the menu panel, closer to the user (VRKeyboard::place). `menuDistance` and
-- `menuBottom` (its lower edge relative to the eye) describe the menu panel; `k` the rig scale.
function VRKeyboardLayout.place(menuDistance: number, menuBottom: number, k: number): Placement
	local distance = math.max(0.3 * k, menuDistance)
	local own = distance * 0.68
	local width = math.max(0.56 * k, distance * 0.56)
	local height = width * VRKeyboardLayout.HEIGHT / VRKeyboardLayout.WIDTH
	local angle = math.atan2(menuBottom, distance) - math.atan2(height * 0.5, own) - 0.02
	return { distance = own, centerY = math.tan(angle) * own, width = width, height = height }
end

return VRKeyboardLayout
