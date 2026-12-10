--!strict
-- src/shared/achievements/AchievementViewModel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure presentation model for the Achievements screen and unlock toast: turns a server snapshot
-- (AchievementService.snapshot) into filtered, ordered cards. No Roblox instances.

local AchievementDefs = require("./AchievementDefs")

export type Snapshot = {
	ready: boolean?,
	unlocked: { [string]: number }?,
	progress: { [string]: { number } }?,
	cups: { [string]: string }?,
	tierCounts: { [string]: number }?,
	badges: { [string]: boolean }?,
	count: number?,
	total: number?,
}

export type Card = {
	id: string,
	name: string,
	description: string,
	tier: AchievementDefs.Tier,
	category: AchievementDefs.Category,
	unlocked: boolean,
	cur: number,
	target: number,
	fraction: number,
	unit: string?,
	hasBadge: boolean,
	secret: boolean,
}

local AchievementViewModel = {}

-- Tier tint shared by toast and cards (RGB triples; the client builds Color3 from them).
AchievementViewModel.TIER_RGB = table.freeze({
	bronze = { 205, 127, 50 },
	silver = { 192, 200, 212 },
	gold = { 255, 203, 64 },
	platinum = { 120, 226, 212 },
})

AchievementViewModel.TIER_ICON_KEY = table.freeze({
	bronze = "CupBronze",
	silver = "CupSilver",
	gold = "CupGold",
	platinum = "CupPlatinum",
})

local UNITS = {
	["race-finished-all"] = "tracks",
}

-- Cards for one category tab ("all" shows everything). Definition order is kept so the list is stable; locked secret achievements hide their text (STK shows secret achievements as "???").
function AchievementViewModel.cards(snapshot: Snapshot, category: string): { Card }
	local out: { Card } = {}
	local unlocked = snapshot.unlocked or {}
	local progress = snapshot.progress or {}
	local badges = snapshot.badges or {}
	for _, def in AchievementDefs.list do
		if category == "all" or def.category == category then
			local p = progress[def.id] or { 0, 1 }
			local cur, target = p[1] or 0, math.max(1, p[2] or 1)
			local isUnlocked = unlocked[def.id] ~= nil
			local hidden = def.secret and not isUnlocked
			local unit: string? = nil
			if def.goal ~= nil and def.goal.type == "race-finished-all" then
				unit = UNITS["race-finished-all"]
			elseif def.goal ~= nil and string.match(def.goal.type, "^gp%-cups%-") ~= nil then
				unit = "cups"
			end
			table.insert(out, {
				id = def.id,
				name = if hidden then "???" else def.name,
				description = if hidden then "Really ... a secret." else def.description,
				tier = def.tier,
				category = def.category,
				unlocked = isUnlocked,
				cur = if isUnlocked then target else math.min(cur, target),
				target = target,
				fraction = if isUnlocked then 1 else math.clamp(cur / target, 0, 1),
				unit = unit,
				hasBadge = badges[def.id] == true,
				secret = def.secret,
			})
		end
	end
	return out
end

function AchievementViewModel.progressText(card: Card): string
	if card.unlocked then
		return "Unlocked"
	end
	if card.unit ~= nil then
		return string.format("%d / %d %s", card.cur, card.target, card.unit)
	end
	return string.format("%d / %d", card.cur, card.target)
end

function AchievementViewModel.summary(
	snapshot: Snapshot
): { count: number, total: number, fraction: number, tiers: { [string]: number } }
	local count = snapshot.count or 0
	local total = math.max(1, snapshot.total or #AchievementDefs.list)
	local tiers: { [string]: number } = snapshot.tierCounts or {}
	return {
		count = count,
		total = total,
		fraction = math.clamp(count / total, 0, 1),
		tiers = {
			bronze = tiers.bronze or 0,
			silver = tiers.silver or 0,
			gold = tiers.gold or 0,
			platinum = tiers.platinum or 0,
		},
	}
end

return AchievementViewModel
