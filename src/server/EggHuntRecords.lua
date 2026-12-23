--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Easter Egg Hunt best times. STK keeps them in the local highscore table (easter_egg_hunt.cpp:L35 m_use_highscores);
-- OpenKart stores one best time per player, track and difficulty in a DataStore with a session-only fallback
-- (docs/divergences.md). Server-side only: clients never report times.

local DataStoreService = game:GetService("DataStoreService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local EasterEggHunt = require(ReplicatedStorage.Shared.race.modes.EasterEggHunt)

local EggHuntRecords = {}

local DATASTORE_NAME = "OpenKartEggHuntBest_v1"
local store: DataStore? = nil
local sessionBest: { [string]: number } = {}

local function tryGetStore(): DataStore?
	if store ~= nil then
		return store
	end
	local ok, ds = pcall(function()
		return DataStoreService:GetDataStore(DATASTORE_NAME)
	end)
	if ok and ds ~= nil then
		store = ds
	end
	return store
end

local keyFor = EasterEggHunt.recordKey

-- Best time in seconds, or nil when the player has none for this track/difficulty.
function EggHuntRecords.getBest(userId: number, trackId: string, difficulty: string): number?
	local key = keyFor(userId, trackId, difficulty)
	local cached = sessionBest[key]
	if cached ~= nil then
		return cached
	end
	local ds = tryGetStore()
	if ds ~= nil then
		local ok, raw = pcall(function()
			return ds:GetAsync(key)
		end)
		if ok and type(raw) == "number" and raw > 0 then
			sessionBest[key] = raw
			return raw
		end
	end
	return nil
end

-- Records a finished hunt. Returns (best time after the update, true when this run is a new best).
function EggHuntRecords.submit(userId: number, trackId: string, difficulty: string, seconds: number): (number, boolean)
	local previous = EggHuntRecords.getBest(userId, trackId, difficulty)
	if previous ~= nil and previous <= seconds then
		return previous, false
	end
	local key = keyFor(userId, trackId, difficulty)
	sessionBest[key] = seconds
	local ds = tryGetStore()
	if ds ~= nil then
		pcall(function()
			ds:SetAsync(key, seconds)
		end)
	end
	return seconds, true
end

return EggHuntRecords
