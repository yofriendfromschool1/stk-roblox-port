--!strict
-- src/shared/achievements/AchievementDefs.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/achievements.xml:L88-L176 (all 12 official achievements, STK 1.5 rev 18627), goal tree grammar from
-- src/achievements/achievement_info.cpp:L67-L137, counter names from src/achievements/achievements_status.cpp:L91-L170.
-- OpenKart additions (cup mastery trophies + milestone badges) are marked source = "openkart"; see docs/divergences.md.

export type Goal = {
	type: string, -- counter name | "AND" | "OR" | "unlocked"
	value: number?,
	id: string?, -- "unlocked" leaves: achievement id that must already be unlocked
	children: { Goal }?,
}

export type Tier = "bronze" | "silver" | "gold" | "platinum"
export type Category = "trophies" | "racing" | "items" | "battle" | "online"

export type Def = {
	id: string,
	stkId: number?, -- achievements.xml id attribute
	name: string,
	description: string,
	secret: boolean,
	category: Category,
	tier: Tier,
	goal: Goal?, -- nil: no goals (secret #10 never completes, achievement_info.cpp:L58-L62)
	source: string,
	icon: string, -- cup icon file stem used for this tier (cup_bronze, ...)
}

local AchievementDefs = {}

local TIER_LIST: { Tier } = { "bronze", "silver", "gold", "platinum" }
AchievementDefs.TIERS = table.freeze(TIER_LIST)

-- A race win counts against at least this many AI karts (world.cpp:L1753).
AchievementDefs.WIN_MIN_AIS = 3
-- OpenKart time trials have no AI karts, only ghosts, and the menu allows at most 2 (MenuFlow.sanitizeSessionConfig),
-- so a time-trial win towards Gold driver needs 2 beaten ghosts (docs/divergences.md).
AchievementDefs.TT_WIN_MIN_GHOSTS = 2

AchievementDefs.TIER_RANK = table.freeze({ bronze = 1, silver = 2, gold = 3, platinum = 4 })

-- race_manager.hpp Difficulty: easy/medium/hard/best (Novice/Intermediate/Expert/SuperTux). The menu names map to
-- the cup tier of the same rank (Bronze/Silver/Gold/Platinum).
AchievementDefs.DIFFICULTY_TIER = table.freeze({
	novice = "bronze",
	intermediate = "silver",
	expert = "gold",
	best = "platinum",
} :: { [string]: Tier })

-- Counter prefix per difficulty (world.cpp:L386-L391, L1714-L1722).
AchievementDefs.DIFFICULTY_COUNTER = table.freeze({
	novice = "easy",
	intermediate = "medium",
	expert = "hard",
	best = "best",
})

-- The 21 official racing tracks, in menu order (== TrackIndex.order[1..21]; asserted in tests/Achievements.spec.luau).
-- Add-ons are ignored for all-track goals (achievements_status.cpp:L453-L455).
AchievementDefs.OFFICIAL_RACE_TRACKS = table.freeze({
	"sandtrack",
	"zengarden",
	"abyss",
	"lighthouse",
	"snowmountain",
	"xr591",
	"scotland",
	"ravenbridge_mansion",
	"snowtuxpeak",
	"olivermath",
	"mines",
	"fortmagma",
	"minigolf",
	"stk_enterprise",
	"volcano_island",
	"black_forest",
	"hacienda",
	"cornfield_crossing",
	"gran_paradiso_island",
	"candela_city",
	"cocoa_temple",
})

-- Counters that are reset at race start / lap end (their best value survives as "<name>#max").
AchievementDefs.RACE_COUNTERS = table.freeze({
	"powerup-used-1race",
	"bowling-hit-1race",
	"swatter-hit-1race",
	"all-hits-1race",
	"banana-1race",
	"skidding-1race",
	"skidding-1lap",
	"hit-same-kart-1race",
	"soccer-goals-1race",
})

local function leaf(counter: string, value: number): Goal
	return { type = counter, value = value }
end

local function AND(children: { Goal }): Goal
	return { type = "AND", children = children }
end

local function unlocked(id: string): Goal
	return { type = "unlocked", id = id }
end

local function stk(
	stkId: number,
	name: string,
	description: string,
	category: Category,
	tier: Tier,
	goal: Goal?,
	secret: boolean?
): Def
	return {
		id = tostring(stkId),
		stkId = stkId,
		name = name,
		description = description,
		secret = secret == true,
		category = category,
		tier = tier,
		goal = goal,
		source = "stk",
		icon = "cup_" .. tier,
	}
end

local function ok(
	id: string,
	name: string,
	description: string,
	category: Category,
	tier: Tier,
	goal: Goal,
	source: string?
): Def
	return {
		id = id,
		name = name,
		description = description,
		secret = false,
		category = category,
		tier = tier,
		goal = goal,
		source = source or "openkart",
		icon = "cup_" .. tier,
	}
end

-- Order matches achievements.xml, then the mastery trophies, then OpenKart milestones. Tier on the STK entries is a
-- presentation choice (difficulty of the goal); upstream has no tiers for them.
local defs: { Def } = {
	stk(
		1,
		"Christoffel Columbus",
		"Play every official track at least once.",
		"racing",
		"gold",
		leaf("race-finished-all", 1)
	),
	stk(2, "Strike!", "Hit 10 karts with a bowling-ball.", "items", "silver", leaf("bowling-hit", 10)),
	stk(
		3,
		"Arch Enemy",
		"Hit the same kart at least 5 times in one race.",
		"items",
		"silver",
		leaf("hit-same-kart-1race", 5)
	),
	stk(
		4,
		"Marathoner",
		"Finish a race with at least twice the track's default lap number.",
		"racing",
		"silver",
		leaf("twice-laps", 1)
	),
	stk(5, "Skid-row", "Skid 5 times in a single lap.", "items", "bronze", leaf("skidding-1lap", 5)),
	stk(
		6,
		"Gold driver",
		"Win against at least 3 AIs in normal race and follow the leader, and against the ghosts of 2 different drivers in time trial.", -- adapted from data/achievements.xml: OpenKart time trials race ghosts, not AIs
		"racing",
		"gold",
		AND({ leaf("won-normal-races", 1), leaf("won-tt-races", 1), leaf("won-ftl-races", 1) })
	),
	stk(7, "Powerup Love", "Use 10 or more powerups in a race.", "items", "bronze", leaf("powerup-used-1race", 10)),
	stk(
		8,
		"Unstoppable",
		"Win 5 single races in a row against at least 3 AIs. Beware, restarting a race counts as a loss.",
		"racing",
		"silver",
		leaf("cons-won-races", 5)
	),
	stk(9, "Banana Lover", "Collect at least 5 bananas in one race.", "items", "bronze", leaf("banana-1race", 5)),
	stk(10, "It's secret", "Really ... a secret.", "racing", "bronze", nil, true),
	stk(
		11,
		"Mosquito Hunter",
		"Take your opponents for mosquitos! With the swatter, squash them at least 5 times in a race.",
		"items",
		"silver",
		leaf("swatter-hit-1race", 5)
	),
	stk(
		12,
		"Beyond Luck",
		"Win 10 single races in a row in Expert or SuperTux against at least 5 AIs. Beware, restarting a race counts as a loss.",
		"racing",
		"platinum",
		leaf("cons-won-races-hard", 10)
	),
}

-- Cup mastery trophies: every Grand Prix cup completed at a difficulty (cup icons cup_bronze..cup_platinum).
local TROPHY_TEXT: { [Tier]: { string } } = {
	bronze = { "Bronze Cup Master", "Complete every Grand Prix cup on Novice." },
	silver = { "Silver Cup Master", "Complete every Grand Prix cup on Intermediate." },
	gold = { "Gold Cup Master", "Complete every Grand Prix cup on Expert." },
	platinum = { "Platinum Cup Master", "Complete every Grand Prix cup on SuperTux." },
}
for _, tierName in TIER_LIST do
	local tier: Tier = tierName :: any
	local text = TROPHY_TEXT[tier]
	table.insert(
		defs,
		ok("trophy_" .. tier, text[1], text[2], "trophies", tier, leaf("gp-cups-" .. tier, 0), "openkart")
	)
end

-- OpenKart milestones.
table.insert(
	defs,
	ok("first_win", "First Win", "Win a race against at least 3 AIs.", "racing", "bronze", leaf("won-races", 1))
)
table.insert(
	defs,
	ok(
		"ranked_debut",
		"Online Ranked Debut",
		"Finish a ranked online race.",
		"online",
		"bronze",
		leaf("ranked-finished", 1)
	)
)
table.insert(
	defs,
	ok(
		"soccer_hat_trick",
		"Soccer Hat-Trick",
		"Score 3 goals in one soccer match.",
		"battle",
		"silver",
		leaf("soccer-goals-1race", 3)
	)
)
table.insert(
	defs,
	ok(
		"ctf_capture",
		"Flag Capture",
		"Capture the enemy flag in Capture the Flag.",
		"battle",
		"silver",
		leaf("ctf-captures", 1)
	)
)
table.insert(
	defs,
	ok(
		"ghost_beater",
		"Ghost Beater",
		"Finish a time trial ahead of a ghost.",
		"racing",
		"silver",
		leaf("ghost-beaten", 1)
	)
)
table.insert(
	defs,
	ok("battle_victor", "Battle Victor", "Win a 3 Strikes Battle.", "battle", "silver", leaf("three-strikes-won", 1))
)

do
	local core: { Goal } = {}
	for _, d in defs do
		if d.source == "stk" and not d.secret then
			table.insert(core, unlocked(d.id))
		end
	end
	table.insert(core, unlocked("trophy_platinum"))
	table.insert(
		defs,
		ok(
			"platinum_master",
			"Platinum Master",
			"Unlock every official achievement and the Platinum Cup Master trophy.",
			"trophies",
			"platinum",
			AND(core)
		)
	)
end

AchievementDefs.list = table.freeze(defs)

local byId: { [string]: Def } = {}
for _, d in defs do
	byId[d.id] = d
end
AchievementDefs.byId = table.freeze(byId)

AchievementDefs.CATEGORIES = table.freeze({
	{ id = "all", label = "All" },
	{ id = "trophies", label = "Trophies" },
	{ id = "racing", label = "Racing" },
	{ id = "items", label = "Items & Skills" },
	{ id = "battle", label = "Battle & Soccer" },
	{ id = "online", label = "Online" },
})

return AchievementDefs
