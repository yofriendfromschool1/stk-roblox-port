--!strict
-- tests/support/NetSim.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Seeded one-way link: fixed latency plus uniform jitter and independent loss. Jitter reorders
-- packets, as an unreliable remote may.

export type Link = {
	send: (self: Link, now: number, message: any) -> (),
	receive: (self: Link, now: number) -> { any },
	sent: number,
	dropped: number,
}

local NetSim = {}

function NetSim.rng(seed: number): () -> number
	local state = seed % 2147483647
	if state <= 0 then
		state = 1
	end
	return function(): number
		state = (state * 48271) % 2147483647
		return state / 2147483647
	end
end

function NetSim.link(oneWaySec: number, jitterSec: number, loss: number, seed: number): Link
	local random = NetSim.rng(seed)
	local queue: { { at: number, order: number, message: any } } = {}
	local order = 0
	local link: Link
	link = {
		sent = 0,
		dropped = 0,
		send = function(_self: Link, now: number, message: any)
			link.sent += 1
			if random() < loss then
				link.dropped += 1
				return
			end
			order += 1
			local delay = oneWaySec + (random() * 2 - 1) * jitterSec
			table.insert(queue, { at = now + delay, order = order, message = message })
		end,
		receive = function(_self: Link, now: number): { any }
			table.sort(queue, function(a, b)
				if a.at == b.at then
					return a.order < b.order
				end
				return a.at < b.at
			end)
			local out: { any } = {}
			while queue[1] ~= nil and queue[1].at <= now do
				table.insert(out, table.remove(queue, 1).message)
			end
			return out
		end,
	}
	return link
end

return NetSim
