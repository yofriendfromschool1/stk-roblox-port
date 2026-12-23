--!strict
-- src/shared/track/EasterEggSets.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track.cpp:L634-L650 (Track::hasEasterEggs, STK 1.5 rev 18627)
-- The egg positions of a track: the generated EasterEggData for built-in tracks, or the sets an add-on track's Model
-- carries (its author's easter_eggs.xml), registered once that Model is loaded. Positions are {x, y, z} Roblox studs.

local EasterEggData = require("./EasterEggData")
local EasterEggHunt = require("../race/modes/EasterEggHunt")
local RaceModeTuning = require("../race/modes/RaceModeTuning")

local EasterEggSets = {}

-- The most eggs one set of a published add-on holds is 28 (tall-8); this only bounds a malformed Model.
local MAX_EGGS_PER_SET = 256

local dynamic: { [string]: EasterEggHunt.EggSets } = {}

function EasterEggSets.get(trackId: string): EasterEggHunt.EggSets?
	return (EasterEggData :: any)[trackId] or dynamic[trackId]
end

function EasterEggSets.has(trackId: string): boolean
	return EasterEggHunt.hasEggs(EasterEggSets.get(trackId))
end

local function cleanPosition(raw: any): { number }?
	if type(raw) ~= "table" then
		return nil
	end
	local out: { number } = {}
	for i = 1, 3 do
		local v = raw[i]
		if type(v) ~= "number" or v ~= v or math.abs(v) == math.huge then
			return nil
		end
		out[i] = v
	end
	return out
end

-- Takes an add-on Model's `eggs` table. A set that exists but is empty stays, as readData treats it as defined
-- (easter_egg_hunt.cpp:L91-L109). Returns false, registering nothing, when it is malformed or holds no egg.
function EasterEggSets.registerDynamic(trackId: string, raw: any): boolean
	dynamic[trackId] = nil
	if (EasterEggData :: any)[trackId] ~= nil or type(raw) ~= "table" then
		return false
	end
	local sets: { [string]: { { number } } } = {}
	for _, name in RaceModeTuning.DIFFICULTY_ORDER do
		local list = raw[name]
		if list ~= nil then
			if type(list) ~= "table" or #list > MAX_EGGS_PER_SET then
				return false
			end
			local out: { { number } } = {}
			for _, position in list do
				local p = cleanPosition(position)
				if p == nil then
					return false
				end
				table.insert(out, p)
			end
			sets[name] = out
		end
	end
	if not EasterEggHunt.hasEggs(sets :: any) then
		return false
	end
	dynamic[trackId] = sets :: any
	return true
end

function EasterEggSets.unregisterDynamic(trackId: string)
	dynamic[trackId] = nil
end

return table.freeze(EasterEggSets)
