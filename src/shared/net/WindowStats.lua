--!strict
-- src/shared/net/WindowStats.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Collects samples over a window and reports their median and maximum, for the F3 netcode counters
-- (Input->Sim and replay times). OpenKart netcode (no upstream counterpart). Pure Luau (zero Roblox API).

export type Window = {
	values: { number },
}

local WindowStats = {}

-- A frame loop pushing once per frame at 500 fps for a 1 s window stays well below this.
WindowStats.MAX_SAMPLES = 1024

function WindowStats.new(): Window
	return { values = {} }
end

function WindowStats.push(w: Window, value: number)
	if #w.values < WindowStats.MAX_SAMPLES then
		table.insert(w.values, value)
	end
end

--- Median, maximum and sample count of the window, then empties it. All zero when nothing was pushed.
function WindowStats.roll(w: Window): (number, number, number)
	local n = #w.values
	if n == 0 then
		return 0, 0, 0
	end
	local sorted = table.clone(w.values)
	table.sort(sorted)
	local median = if n % 2 == 1 then sorted[(n + 1) // 2] else (sorted[n // 2] + sorted[n // 2 + 1]) * 0.5
	table.clear(w.values)
	return median, sorted[n], n
end

return WindowStats
