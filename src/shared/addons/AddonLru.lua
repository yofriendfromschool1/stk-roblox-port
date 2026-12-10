--!strict
-- src/shared/addons/AddonLru.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Least-recently-used key tracker for the add-on template cache. Pure Luau (no Roblox services) so Lune can test it.
-- The caller owns the cached values; `touch` returns the keys that fell out so the caller can destroy them.

export type Lru = {
	capacity: number,
	order: { string }, -- oldest first
	pinned: { [string]: boolean },
}

local AddonLru = {}

function AddonLru.new(capacity: number): Lru
	return { capacity = math.max(1, math.floor(capacity)), order = {}, pinned = {} }
end

local function indexOf(lru: Lru, key: string): number?
	for i, k in ipairs(lru.order) do
		if k == key then
			return i
		end
	end
	return nil
end

function AddonLru.has(lru: Lru, key: string): boolean
	return indexOf(lru, key) ~= nil
end

function AddonLru.size(lru: Lru): number
	return #lru.order
end

-- Pinned keys (the track of the running race, karts on the grid) are never evicted, even over capacity.
function AddonLru.setPinned(lru: Lru, key: string, pinned: boolean)
	if pinned then
		lru.pinned[key] = true
	else
		lru.pinned[key] = nil
	end
end

-- Marks `key` most recently used (inserting it if new) and returns the evicted keys, oldest first.
function AddonLru.touch(lru: Lru, key: string): { string }
	local idx = indexOf(lru, key)
	if idx ~= nil then
		table.remove(lru.order, idx)
	end
	table.insert(lru.order, key)
	local evicted: { string } = {}
	local i = 1
	while #lru.order > lru.capacity and i < #lru.order do
		local candidate = lru.order[i]
		if lru.pinned[candidate] then
			i += 1
		else
			table.remove(lru.order, i)
			table.insert(evicted, candidate)
		end
	end
	return evicted
end

function AddonLru.remove(lru: Lru, key: string)
	local idx = indexOf(lru, key)
	if idx ~= nil then
		table.remove(lru.order, idx)
	end
	lru.pinned[key] = nil
end

return AddonLru
