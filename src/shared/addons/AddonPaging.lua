--!strict
-- src/shared/addons/AddonPaging.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Page math for the Add-Ons browser, so it only builds cards for one page. OpenKart UI: nothing ported from STK.

local AddonPaging = {}

AddonPaging.PAGE_SIZE = 12

-- The entries of `page` (1-based, clamped to what exists), that page number and the page count (at least 1).
function AddonPaging.slice<T>(entries: { T }, page: number, pageSize: number?): ({ T }, number, number)
	local size = pageSize or AddonPaging.PAGE_SIZE
	local pageCount = math.max(1, math.ceil(#entries / size))
	local current = math.clamp(math.floor(page), 1, pageCount)
	local first = (current - 1) * size
	local items: { T } = {}
	for i = first + 1, math.min(first + size, #entries) do
		table.insert(items, entries[i])
	end
	return items, current, pageCount
end

return AddonPaging
