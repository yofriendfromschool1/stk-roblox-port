--!strict
-- tests/MusicInformation.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local MusicCatalog = require("../src/shared/audio/MusicCatalog")
local MusicInformation = require("../src/shared/audio/MusicInformation")

local function assertEqual(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)))
	end
end

-- The .music files of the imported tracks, verbatim (STK 1.5 data/music, stk-assets rev 18627)
local IMPORTED: { [string]: string } = {
	menutheme = [[<?xml version="1.0"?>
<music title    = "SuperTuxKart Theme"
       composer = "Claude Werner"
       file     = "menutheme.ogg"/>]],
	egypt = [[<?xml version="1.0"?>
<music title    = "Egypt"
       composer = "0zone0ne"
       file     = "egypt.ogg" />]],
	garden = [[<?xml version="1.0"?>
<music title    = "Secret Garden"
       composer = "DJ Helium"
       file     = "garden.ogg" />]],
	subsea = [[<?xml version="1.0"?>
<music title    = "Subsea" 
       composer = "Claude Werner" 
       file     = "subsea.ogg"
       gain     = "0.75"/>]],
	klabauter_dance = [[<?xml version="1.0"?>
<music title    = "Klabauter Dance"
       composer = "Krobonil"
       gain     = "1.0"
       file     = "klabauter_dance.ogg"/>]],
	Snowy = [[<?xml version="1.0"?>
<music title    = "Snowy"
       composer = "Chris Leutwyler"
       file     = "Snowy.ogg" />]],
	["SkyVibe-HighFrequency"] = [[<?xml version="1.0"?>
<music title    = "Sky Vibe - High Frequency"
       composer = "Speedsound"
       gain     = "0.5"
       file     = "SkyVibe-HighFrequency.ogg" />]],
	valley = [[<?xml version="1.0"?>
<music title    = "Valley"
       composer = "DJ Helium"
       file     = "valley.ogg" />]],
	farm = [[<?xml version="1.0"?>
<music title    = "Golden Fields"
       composer = "Krobonil &amp; OzoneOne"
       file	= "farm.ogg"
       fast	= "true"
       fast-filename = "farm_f.ogg"
       gain	= "1"/>]],
	landing_in_gran_paradiso = [[<?xml version="1.0"?>
<music title    = "Landing in gran paradiso"
       composer = "Ozoneone &amp; Krobonil"
       file     = "landing_in_gran_paradiso.ogg"
       fast     = "true"
       fast-filename = "landing_in_gran_paradiso_fast.ogg"
       gain     = "0.7"/>]],
	hacienda = [[<?xml version="1.0"?>
<music title    = "Hacienda"
       composer = "Claude Werner"
       gain     = "0.9"
       file     = "hacienda.ogg"/>]],
	race_win_theme = [[<?xml version="1.0"?>
<music title    = "Race Win Theme"
       composer = "Weirwood"
       file     = "race_win_theme.ogg" />]],
	race_summary = [[<?xml version="1.0"?>
<music title    = "Race Summary"
       composer = "Dundersylt"
       file     = "race_summary.ogg"/>]],
	lose_theme = [[<?xml version="1.0"?>
<music title    = "Lose Theme"
       composer = "Weirwood"
       file     = "lose_theme.ogg" />]],
	Boom_boom_boom = [[<?xml version="1.0"?>
<music title    = "Boom boom boom"
       composer = "Keith Baylis aka Vim"
       file     = "Boom_boom_boom.ogg"/>]],
	West = [[<?xml version="1.0"?>
<music title    = "West"
       composer = "Chris Leutwyler (Krobonil)"
       gain     = "1.5"
       file     = "West.ogg"                  />]],
	celtic = [[<?xml version="1.0"?>
<music title    = "Scottish bagpipes"
       composer = "Ozoneone and Krobonil"
       file     = "celtic.ogg"
       fast     = "true"
       fast-filename = "celtic_fast.ogg"
       gain     = "0.95"/>]],
	ravenbridge_mansion = [[<?xml version="1.0"?>
<music title    = "Ravenbridge Mansion"
       composer = "Krobonil &amp; OzoneOne"
       file = "ravenbridge_mansion.ogg"
       fast = "true"
       fast-filename = "ravenbridge_mansion_fast.ogg"
       gain = "1"
       loop-start = "3.429"
       fast-loop-start = "3.200"
/>]],
	snowmountain = [[<?xml version="1.0"?>
<music title    = "Snow"
       composer = "0zone0ne"
       file     = "snowmountain.ogg" />]],
	alien_signal = [[<?xml version="1.0"?>
<music title = "Alien Signal"
        composer = "Heuchi1 (contains material from NASA)"
        gain = "1.2"
        file = "alien_signal.ogg"
        loop-start = "10.212766"
        fast = "false"/>]],
	-- Upstream composer attribute also has a SoundCloud URL, stripped from MusicCatalog per Roblox ToS.
	BattleTheme1 = [[<?xml version="1.0"?>
<music title    = "Battle Theme 1"
       composer = "Alexandr Zhelanov"
       file     = "Battle_Theme_1.ogg"/>]],
	["gran_paradiso_-_tk5a_remix"] = [[<?xml version="1.0"?>
<music title    = "Gran Paradiso - TuxKart 5a Remix"
       composer = "0zone0ne"
       file     = "Gran_Paradiso_Unused_-_TuxKart_5a_Gowns_Bow_Remix.ogg"
       fast     = "true"/>]],
	las_dunas = [[<?xml version="1.0"?>
<music title    = "Las Dunas Champions"
       composer = "ALBatross"
       file     = "las_dunas.ogg"/>]],
	beneath_the_rabbit_hole = [[<?xml version="1.0"?>
<music title    = "Beneath the Rabbit Hole"
       composer = "Jason Lavall&#233;e"
       file     = "beneath_the_rabbit_hole.ogg"
       fast     = "true"/>]],
	demonhill = [[<?xml version="1.0"?>
<music title    = "Demon Hill"
       composer = "0zone0ne"
       gain     = "0.75"
       file     = "demonhill.ogg"/>]],
	Penguin_Party = [[<?xml version="1.0"?>
<music title    = "Penguin Party"
       composer = "Magne Djupvik"
       file     = "Penguin_Party.ogg"/>]],
	factory = [[<?xml version="1.0"?>
<music title    = "Factory"
       composer = "Dernis (aka NobWow) &amp; CrystalDaEevee"
       gain     = "1.2"
       file     = "factory.ogg" />]],
	simple_desert = [[<?xml version="1.0"?>
<music title    = "Simple Desert"
       composer = "Spring"
       file     = "simple_desert.ogg"
       fast     = "true"/>]],
}

-- data/music/lava.music, a track upstream that declares a loop point (not imported)
local LAVA = [[<?xml version="1.0"?>
<music title      = "Lava"
       composer   = "Kalsan"
       gain       = "1.0"
       file       = "Lava.ogg"
       loop-start = "4.09" />]]

local tests = {}

table.insert(tests, {
	name = "every catalog entry matches its .music file, including loop points",
	fn = function()
		local count = 0
		for id, entry in MusicCatalog.ENTRIES do
			count += 1
			local text = assert(IMPORTED[id], "add the .music text of " .. id .. " to this test")
			local fields = assert(MusicInformation.parse(text), id)
			assertEqual(entry.title, fields.title, id .. " title")
			assertEqual(entry.composer, fields.composer, id .. " composer")
			assertEqual(entry.gain, fields.gain, id .. " gain")
			assertEqual(entry.enableFast, fields.fast, id .. " fast")
			assertEqual(entry.loopStart, fields.loopStart, id .. " loop-start")
			assertEqual(entry.loopEnd, fields.loopEnd, id .. " loop-end")
			assertEqual(entry.fastLoopStart, fields.fastLoopStart, id .. " fast-loop-start")
			assertEqual(entry.fastLoopEnd, fields.fastLoopEnd, id .. " fast-loop-end")
			local expectedFile = if id == "BattleTheme1"
				then "Battle_Theme_1.ogg"
				elseif id == "gran_paradiso_-_tk5a_remix" then "Gran_Paradiso_Unused_-_TuxKart_5a_Gowns_Bow_Remix.ogg"
				else id .. ".ogg"
			assertEqual(fields.file, expectedFile, id .. " file")
		end
		assertEqual(count, 28, "imported tracks")
	end,
})

table.insert(tests, {
	name = "parsing reads loop points and keeps upstream defaults",
	fn = function()
		local lava = assert(MusicInformation.parse(LAVA))
		assertEqual(lava.title, "Lava", "title")
		assertEqual(lava.loopStart, 4.09, "loop-start")
		assertEqual(lava.loopEnd, -1.0, "loop-end default")
		assertEqual(lava.fastLoopStart, 0.0, "fast-loop-start default")
		assertEqual(lava.fastLoopEnd, -1.0, "fast-loop-end default")
		assertEqual(lava.gain, 1.0, "gain")
		assertEqual(lava.fast, false, "fast default")
		assertEqual(lava.fastFilename, "", "fast-filename default")

		local full = assert(
			MusicInformation.parse(
				'<music title="A &amp; &#66;" composer="&quot;C&quot;" file="a.ogg" gain="0.5" fast="true" '
					.. 'fast-filename="a_fast.ogg" loop-start="1.5" loop-end="90.25" fast-loop-start="2" '
					.. 'fast-loop-end="60"/>'
			)
		)
		assertEqual(full.title, "A & B", "xml entities")
		assertEqual(full.composer, '"C"', "quoted composer")
		assertEqual(full.gain, 0.5, "gain")
		assertEqual(full.fast, true, "fast")
		assertEqual(full.fastFilename, "a_fast.ogg", "fast-filename")
		assertEqual(full.loopEnd, 90.25, "loop-end")
		assertEqual(full.fastLoopStart, 2.0, "fast-loop-start")
		assertEqual(full.fastLoopEnd, 60.0, "fast-loop-end")

		assertEqual(MusicInformation.parse("<track/>"), nil, "not a music file")
		assertEqual(MusicInformation.parse('<musical title="x"/>'), nil, "other element")
	end,
})

table.insert(tests, {
	name = "loop regions clamp to the file and stay off when the whole file loops",
	fn = function()
		local function check(start: number, finish: number, length: number, enabled: boolean, s: number, e: number)
			local label = string.format("(%g, %g, %g)", start, finish, length)
			local region = MusicInformation.resolveLoopRegion(start, finish, length)
			assertEqual(region.enabled, enabled, label .. " enabled")
			assertEqual(region.loopStart, s, label .. " start")
			assertEqual(region.loopEnd, e, label .. " end")
		end
		check(0, -1, 100, false, 0, 100) -- no loop points
		check(4.09, -1, 100, true, 4.09, 100) -- intro, then loop to the end
		check(0, 90, 100, true, 0, 90) -- loop-end only
		check(10, 90, 100, true, 10, 90)
		check(0, 100, 100, false, 0, 100) -- end at the file length
		check(10, 500, 100, true, 10, 100) -- end past the file
		check(-5, 50, 100, true, 0, 50) -- negative start
		check(120, -1, 100, false, 0, 100) -- start past the file
		check(60, 50, 100, true, 0, 50) -- start past the end
		check(4, -1, 0, false, 0, 0) -- length unknown
	end,
})

return tests
