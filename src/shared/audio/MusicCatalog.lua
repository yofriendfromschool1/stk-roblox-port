--!strict
-- src/shared/audio/MusicCatalog.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/stk_config.xml:L168-L175, src/audio/music_information.cpp:L66-L123 and
-- stk-assets/music/*.music (STK 1.5, rev 18627).
-- One entry per upstream .music file; asset ids mirror the `music` section of
-- assets/audio/roblox_assets.json (pure Luau, no Roblox API).

export type MusicEntry = {
	id: string,
	assetId: string,
	title: string,
	composer: string,
	gain: number, -- .music `gain`, default 1.0 (music_information.cpp:L88)
	enableFast: boolean, -- .music `fast`, default false (music_information.cpp:L85)
	fastId: string?, -- catalog id of the .music `fast-filename` stream
	-- Loop points in seconds (music_information.cpp:L81-L84, L104-L107); an end <= 0 is the end of file
	loopStart: number, -- .music `loop-start`
	loopEnd: number, -- .music `loop-end`
	fastLoopStart: number, -- .music `fast-loop-start`, applies to the fast stream
	fastLoopEnd: number, -- .music `fast-loop-end`
}

-- Optional .music attributes; copy them from the track's .music file when it declares any.
export type LoopPoints = {
	loopStart: number?,
	loopEnd: number?,
	fastLoopStart: number?,
	fastLoopEnd: number?,
}

local MusicCatalog = {}

local function entry(
	id: string,
	assetId: string,
	title: string,
	composer: string,
	loops: LoopPoints?,
	gain: number?,
	enableFast: boolean?
): MusicEntry
	local points: LoopPoints = loops or {}
	return table.freeze({
		id = id,
		assetId = assetId,
		title = title,
		composer = composer,
		gain = gain or 1.0,
		enableFast = enableFast == true,
		fastId = nil,
		loopStart = points.loopStart or 0.0,
		loopEnd = points.loopEnd or -1.0,
		fastLoopStart = points.fastLoopStart or 0.0,
		fastLoopEnd = points.fastLoopEnd or -1.0,
	})
end

local ENTRIES: { [string]: MusicEntry } = table.freeze({
	menutheme = entry("menutheme", "rbxassetid://104170990391347", "SuperTuxKart Theme", "Claude Werner"),
	egypt = entry("egypt", "rbxassetid://82450950324559", "Egypt", "0zone0ne"),
	garden = entry("garden", "rbxassetid://113206492244454", "Secret Garden", "DJ Helium"),
	subsea = entry("subsea", "rbxassetid://111290919697378", "Subsea", "Claude Werner", nil, 0.75),
	klabauter_dance = entry("klabauter_dance", "rbxassetid://133932456794473", "Klabauter Dance", "Krobonil", nil, 1.0),
	Snowy = entry("Snowy", "rbxassetid://72394339600705", "Snowy", "Chris Leutwyler", nil, 1.0),
	["SkyVibe-HighFrequency"] = entry(
		"SkyVibe-HighFrequency",
		"rbxassetid://137952926154494",
		"Sky Vibe - High Frequency",
		"Speedsound",
		nil,
		0.5
	),
	Boom_boom_boom = entry(
		"Boom_boom_boom",
		"rbxassetid://76472517597128",
		"Boom boom boom",
		"Keith Baylis aka Vim",
		nil,
		1.0
	),
	valley = entry("valley", "rbxassetid://131282630493381", "Valley", "DJ Helium", nil, 1.0),
	hacienda = entry("hacienda", "rbxassetid://82009251657849", "Hacienda", "Claude Werner", nil, 0.9),
	farm = entry("farm", "rbxassetid://97655031738354", "Golden Fields", "Krobonil & OzoneOne", nil, 1.0, true),
	landing_in_gran_paradiso = entry(
		"landing_in_gran_paradiso",
		"rbxassetid://119291985493908",
		"Landing in gran paradiso",
		"Ozoneone & Krobonil",
		nil,
		0.7,
		true
	),
	West = entry("West", "rbxassetid://109121681622800", "West", "Chris Leutwyler (Krobonil)", nil, 1.5),
	celtic = entry(
		"celtic",
		"rbxassetid://103699670043107",
		"Scottish bagpipes",
		"Ozoneone and Krobonil",
		nil,
		0.95,
		true
	),
	ravenbridge_mansion = entry(
		"ravenbridge_mansion",
		"rbxassetid://101136485749432",
		"Ravenbridge Mansion",
		"Krobonil & OzoneOne",
		{ loopStart = 3.429, fastLoopStart = 3.200 },
		1.0,
		true
	),
	snowmountain = entry("snowmountain", "rbxassetid://129985558966182", "Snow", "0zone0ne", nil, 1.0),
	alien_signal = entry(
		"alien_signal",
		"rbxassetid://113861377508740",
		"Alien Signal",
		"Heuchi1 (contains material from NASA)",
		{ loopStart = 10.212766 },
		1.2
	),
	BattleTheme1 = entry(
		"BattleTheme1",
		"rbxassetid://138358853113535",
		"Battle Theme 1",
		"Alexandr Zhelanov",
		nil,
		1.0
	),
	["gran_paradiso_-_tk5a_remix"] = entry(
		"gran_paradiso_-_tk5a_remix",
		"rbxassetid://101340702827174",
		"Gran Paradiso - TuxKart 5a Remix",
		"0zone0ne",
		nil,
		1.0,
		true
	),
	las_dunas = entry("las_dunas", "rbxassetid://116271492894378", "Las Dunas Champions", "ALBatross", nil, 1.0),
	beneath_the_rabbit_hole = entry(
		"beneath_the_rabbit_hole",
		"rbxassetid://115344012958098",
		"Beneath the Rabbit Hole",
		"Jason Lavallée",
		nil,
		1.0,
		true
	),
	demonhill = entry("demonhill", "rbxassetid://86758764480747", "Demon Hill", "0zone0ne", nil, 0.75),
	Penguin_Party = entry("Penguin_Party", "rbxassetid://92729218224455", "Penguin Party", "Magne Djupvik", nil, 1.0),
	factory = entry(
		"factory",
		"rbxassetid://89284551177313",
		"Factory",
		"Dernis (aka NobWow) & CrystalDaEevee",
		nil,
		1.2
	),
	simple_desert = entry("simple_desert", "rbxassetid://93720632705068", "Simple Desert", "Spring", nil, 1.0, true),
	race_win_theme = entry("race_win_theme", "rbxassetid://112241056700187", "Race Win Theme", "Weirwood"),
	race_summary = entry("race_summary", "rbxassetid://93383565331094", "Race Summary", "Dundersylt"),
	lose_theme = entry("lose_theme", "rbxassetid://102250528363980", "Lose Theme", "Weirwood"),
})

MusicCatalog.ENTRIES = ENTRIES

-- data/stk_config.xml:L168-L174
MusicCatalog.TITLE_ID = "menutheme"
MusicCatalog.RACE_WIN_ID = "race_win_theme"
MusicCatalog.RACE_NEUTRAL_ID = "race_summary"
MusicCatalog.RACE_LOSE_ID = "lose_theme"

-- Normal-to-fast crossfade length (music_information.cpp:L87, L268-L290)
MusicCatalog.FASTER_TIME_SEC = 1.5
-- Music volume factor while the final-lap fanfare plays (linear_world.cpp:L437)
MusicCatalog.LAST_LAP_TEMP_VOLUME = 0.5

function MusicCatalog.get(id: string?): MusicEntry?
	return if id then ENTRIES[id] else nil
end

return table.freeze(MusicCatalog)
