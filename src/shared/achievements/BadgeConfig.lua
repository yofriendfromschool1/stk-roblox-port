--!strict
-- src/shared/achievements/BadgeConfig.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Achievement id -> Roblox Badge id. A missing entry (nil) means "no Roblox Badge yet": the achievement still unlocks
-- in game. After creating each badge on the Creator Dashboard, uncomment its line and paste the real badge id
-- (names, descriptions and icons: docs/roblox-badges-checklist.md, assets/badge_icons/). Players who already earned an
-- achievement are awarded newly configured badges the next time they join (AchievementService retro sync).
-- Achievement "10" (It's secret) has no goals upstream and never unlocks, so it has no badge.

local ids: { [string]: number } = {
	["1"] = 2511006084095748,
	["2"] = 680585323075089,
	["3"] = 3727599633764213,
	["4"] = 890004997180748,
	["5"] = 804525535640705,
	["6"] = 661148952985078,
	["7"] = 3662180133043671,
	["8"] = 1225711226437247,
	["9"] = 3527897823845152,
	["11"] = 3369942907286989,
	["12"] = 787093684797118,
	["trophy_bronze"] = 3730123195192130,
	["trophy_silver"] = 3043312252259123,
	["trophy_gold"] = 1277722491680348,
	["trophy_platinum"] = 2864922082747016,
	["first_win"] = 3963235447083441,
	["ranked_debut"] = 1663947992667868,
	["soccer_hat_trick"] = 609609040211589,
	["ctf_capture"] = 3983618557750024,
	["ghost_beater"] = 1585127231413333,
	["battle_victor"] = 3104963691603929,
	["platinum_master"] = 194062947732649,
}

local BadgeConfig = {}

-- Ids that should get a Roblox Badge, in checklist order.
BadgeConfig.BADGEABLE = table.freeze({
	"1",
	"2",
	"3",
	"4",
	"5",
	"6",
	"7",
	"8",
	"9",
	"11",
	"12",
	"trophy_bronze",
	"trophy_silver",
	"trophy_gold",
	"trophy_platinum",
	"first_win",
	"ranked_debut",
	"soccer_hat_trick",
	"ctf_capture",
	"ghost_beater",
	"battle_victor",
	"platinum_master",
})

function BadgeConfig.get(achievementId: string): number?
	local id = ids[achievementId]
	if type(id) == "number" and id > 0 then
		return id
	end
	return nil
end

function BadgeConfig.hasBadge(achievementId: string): boolean
	return BadgeConfig.get(achievementId) ~= nil
end

return BadgeConfig
