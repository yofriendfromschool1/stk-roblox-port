--!strict
-- src/shared/net/SpectateTargets.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/network/protocols/client_lobby.cpp:L1596-L1619 (changeSpectateTarget: steer left / right walks the
-- karts by drawing position, skipping eliminated karts, wrapping around) and L350-L355 (first non-eliminated kart
-- is the initial target) (STK 1.5 rev 18627)
-- Pure target selection for the spectator camera.

export type Kart = { id: string, rank: number? }

local SpectateTargets = {}

-- Karts sorted by rank (drawing position), eliminated ones removed. Unranked karts go last in id order, so the
-- result is deterministic whatever order the roster arrives in.
function SpectateTargets.order(karts: { Kart }, isEliminated: ((string) -> boolean)?): { string }
	local list: { Kart } = {}
	for _, k in karts do
		if isEliminated == nil or not isEliminated(k.id) then
			table.insert(list, k)
		end
	end
	table.sort(list, function(a: Kart, b: Kart): boolean
		local ra, rb = a.rank or math.huge, b.rank or math.huge
		if ra ~= rb then
			return ra < rb
		end
		return a.id < b.id
	end)
	local out: { string } = {}
	for _, k in list do
		table.insert(out, k.id)
	end
	return out
end

local function indexOf(order: { string }, id: string?): number?
	if id == nil then
		return nil
	end
	for i, v in order do
		if v == id then
			return i
		end
	end
	return nil
end

-- Next (dir = 1) or previous (dir = -1) target, wrapping. nil when nobody can be watched. A current target that is
-- no longer in the list (it left or was eliminated) falls back to the first kart.
function SpectateTargets.cycle(order: { string }, currentId: string?, dir: number): string?
	local n = #order
	if n == 0 then
		return nil
	end
	local idx = indexOf(order, currentId)
	if idx == nil then
		return order[1]
	end
	local step = if dir < 0 then -1 else 1
	return order[((idx - 1 + step) % n) + 1]
end

-- Keeps the current target while it is watchable; otherwise the kart that took its place in the order, so a
-- spectated kart that disconnects never leaves the camera on a nil target.
function SpectateTargets.resolve(order: { string }, currentId: string?, previousOrder: { string }?): string?
	if #order == 0 then
		return nil
	end
	if indexOf(order, currentId) ~= nil then
		return currentId
	end
	-- Prefer the kart that followed the lost one in the previous order.
	if previousOrder ~= nil and currentId ~= nil then
		local prevIdx = indexOf(previousOrder, currentId)
		if prevIdx ~= nil then
			for offset = 1, #previousOrder do
				local candidate = previousOrder[((prevIdx - 1 + offset) % #previousOrder) + 1]
				if indexOf(order, candidate) ~= nil then
					return candidate
				end
			end
		end
	end
	return order[1]
end

return table.freeze(SpectateTargets)
