--!strict
-- src/shared/race/modes/EasterEggHunt.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/easter_egg_hunt.cpp:L32-L226, src/items/item.cpp:L138-L141, L228 (STK 1.5 rev 18627)
-- Pure egg-hunt state: egg set selection, pickup test, counter, chrono clock, completion.

local RaceModeTuning = require("./RaceModeTuning")

export type Vec3 = { number } -- {x, y, z} in Roblox space (already S = diag(1, 1, -1) transformed)

export type EggSets = {
	easy: { Vec3 }?,
	medium: { Vec3 }?,
	hard: { Vec3 }?,
	best: { Vec3 }?,
}

export type Egg = {
	pos: Vec3,
	collectedBy: string?,
}

export type State = {
	eggs: { Egg },
	found: number,
	collectedByKart: { [string]: number },
	time: number, -- CLOCK_CHRONO, counts up (easter_egg_hunt.cpp:L34, L130)
	finishTime: number,
	complete: boolean,
}

local EasterEggHunt = {}

-- EasterEggHunt::readData (easter_egg_hunt.cpp:L91-L109): walk easy..best, keep each defined set, and stop at the
-- first one whose difficulty is >= the requested one. If none is, the hardest defined set stays selected.
-- `difficulty` is the OpenKart name (novice/intermediate/expert/best).
function EasterEggHunt.selectSet(sets: EggSets, difficulty: string): ({ Vec3 }?, string?)
	local wanted = RaceModeTuning.DIFFICULTY_TO_STK[difficulty] or "easy"
	local wantedIndex = 1
	for i, name in RaceModeTuning.DIFFICULTY_ORDER do
		if name == wanted then
			wantedIndex = i
		end
	end
	local chosen: { Vec3 }? = nil
	local chosenName: string? = nil
	for i, name in RaceModeTuning.DIFFICULTY_ORDER do
		local set = (sets :: any)[name]
		if set ~= nil then
			chosen = set
			chosenName = name
			if i >= wantedIndex then
				break
			end
		end
	end
	return chosen, chosenName
end

-- Track::hasEasterEggs (track.cpp:L634-L648): at least one set must contain an egg.
function EasterEggHunt.hasEggs(sets: EggSets?): boolean
	if sets == nil then
		return false
	end
	for _, name in RaceModeTuning.DIFFICULTY_ORDER do
		local set = (sets :: any)[name]
		if set ~= nil and #set > 0 then
			return true
		end
	end
	return false
end

function EasterEggHunt.create(positions: { Vec3 }): State
	local eggs: { Egg } = {}
	for _, p in positions do
		table.insert(eggs, { pos = p, collectedBy = nil })
	end
	return {
		eggs = eggs,
		found = 0,
		collectedByKart = {},
		time = 0,
		finishTime = 0,
		complete = false,
	}
end

-- Item::hitKart (item.hpp:L404-L413): lc = kart - item; lc.y /= 2; hit when |lc|^2 < m_distance_2 (item.cpp:L228).
function EasterEggHunt.isHit(egg: Vec3, kx: number, ky: number, kz: number): boolean
	local dx = kx - egg[1]
	local dy = (ky - egg[2]) * RaceModeTuning.EGG_VERTICAL_SCALE
	local dz = kz - egg[3]
	return dx * dx + dy * dy + dz * dz < RaceModeTuning.EGG_DISTANCE_SQUARED
end

-- EasterEggHunt::collectedItem (L146-L153). Eggs never respawn (item.cpp:L138-L141). Returns the indices that
-- were collected by this call (1-based into state.eggs).
function EasterEggHunt.checkCollect(state: State, kartId: string, kx: number, ky: number, kz: number): { number }
	local hits: { number } = {}
	if state.complete then
		return hits
	end
	for i, egg in state.eggs do
		if egg.collectedBy == nil and EasterEggHunt.isHit(egg.pos, kx, ky, kz) then
			egg.collectedBy = kartId
			state.found += 1
			state.collectedByKart[kartId] = (state.collectedByKart[kartId] or 0) + 1
			table.insert(hits, i)
		end
	end
	if #state.eggs > 0 and state.found == #state.eggs then
		state.complete = true
		state.finishTime = state.time
	end
	return hits
end

-- isRaceOver (L177-L196): over once every egg is found.
function EasterEggHunt.isComplete(state: State): boolean
	return state.complete
end

function EasterEggHunt.step(state: State, dt: number)
	if not state.complete then
		state.time += dt
	end
end

-- DataStore key of a player's best time. An add-on id is written "+name": with its "addon_" prefix the longest ones pass
-- the 50 character key limit, and "+" cannot clash with a built-in track id.
function EasterEggHunt.recordKey(userId: number, trackId: string, difficulty: string): string
	local id = string.gsub(trackId, "^addon_", "+")
	return string.format("u%d_%s_%s", userId, id, difficulty)
end

-- "Eggs: %d / %d" (easter_egg_hunt.cpp:L222-L223)
function EasterEggHunt.counterText(state: State, kartId: string): string
	return string.format("Eggs: %d / %d", state.collectedByKart[kartId] or 0, #state.eggs)
end

return table.freeze(EasterEggHunt)
