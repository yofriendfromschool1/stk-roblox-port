-- tools/vr/rig_skips.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Writes, per built-in kart, the joints VRRig calls head or arm (they may stand in front of an instrument), for
-- tools/stk2rbx/vr_cockpit_emit.py. Run from the repo root: lune run tools/vr/rig_skips
local fs = require("@lune/fs")
local serde = require("@lune/serde")
local VRRules = require("../../src/shared/vr/VRRules")

local out: { [string]: { string } } = {}
for _, file in fs.readDir("src/shared/kart/skeleton") do
	local id = string.match(file, "^(.+)%.lua$")
	if id == nil then
		continue
	end
	local data = require("../../src/shared/kart/skeleton/" .. id) :: any
	local rig = VRRules.analyze(data.joints)
	local skip: { string } = {}
	local function add(list: { number })
		for _, joint in list do
			table.insert(skip, tostring(data.joints[joint][1]))
		end
	end
	add(rig.headParts)
	for side = 1, 2 do
		local arm = rig.arms[side]
		if arm ~= nil then
			add(arm.upper)
			add(arm.lower)
			add(arm.hand)
		end
	end
	out[id] = skip
	local function names(list: { number }): string
		local t = {}
		for _, j in list do
			table.insert(t, tostring(data.joints[j][1]))
		end
		return table.concat(t, ",")
	end
	local text = id .. ": head=" .. (if rig.head ~= nil then tostring(data.joints[rig.head][1]) else "-")
	for side = 1, 2 do
		local arm = rig.arms[side]
		text ..= if arm == nil
			then " | -"
			else " | U[" .. names(arm.upper) .. "] L[" .. names(arm.lower) .. "] H[" .. names(arm.hand) .. "]"
	end
	print(text)
end
fs.writeFile("tools/vr/rig_skips.json", serde.encode("json", out, true))
