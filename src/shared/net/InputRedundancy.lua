--!strict
-- src/shared/net/InputRedundancy.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Picks which past input ticks each unreliable input packet repeats: everything the server has not
-- acknowledged, never less than MIN_FRAMES, so one lost packet costs no input.
-- OpenKart netcode (no upstream counterpart). Pure Luau (zero Roblox API).

local NetCodec = require("./NetCodec")

local InputRedundancy = {}

-- 12 ticks = at least the last four 60 Hz packets (six at two ticks per packet).
InputRedundancy.MIN_FRAMES = 12
InputRedundancy.MAX_FRAMES = 32

-- history is oldest first. Returns the contiguous tail to send.
function InputRedundancy.select(history: { NetCodec.Frame }, ackSeq: number): { NetCodec.Frame }
	local n = #history
	if n == 0 then
		return {}
	end
	local newest = history[n].seq
	local from = math.min(ackSeq + 1, newest - InputRedundancy.MIN_FRAMES + 1)
	from = math.max(from, newest - InputRedundancy.MAX_FRAMES + 1)
	local start = n
	while start > 1 and history[start - 1].seq >= from and history[start - 1].seq == history[start].seq - 1 do
		start -= 1
	end
	local out: { NetCodec.Frame } = table.create(n - start + 1)
	for i = start, n do
		table.insert(out, history[i])
	end
	return out
end

return table.freeze(InputRedundancy)
