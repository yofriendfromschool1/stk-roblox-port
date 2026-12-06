--!strict
-- tests/CreditsData.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local fs = require("@lune/fs")
local CreditsData = require("../src/shared/about/CreditsData")
local CreditsLedger = require("../tools/credits_ledger")
local MusicCatalog = require("../src/shared/audio/MusicCatalog")

local REGENERATE = " (run: lune run tools/gen_credits_data.luau)"

local function assertEqual(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)))
	end
end

local function findMusic(id: string): CreditsData.MusicCredit?
	for _, credit in CreditsData.MUSIC do
		if credit.id == id then
			return credit
		end
	end
	return nil
end

local tests = {}

table.insert(tests, {
	name = "every imported music track is credited with title, composer, file and license",
	fn = function()
		local count = 0
		for id, entry in MusicCatalog.ENTRIES do
			count += 1
			local credit = assert(findMusic(id), "no credit for " .. id .. REGENERATE)
			assertEqual(credit.title, entry.title, id .. " title")
			assertEqual(credit.composer, entry.composer, id .. " composer")
			local validLic = string.find(credit.license, "CC-BY-SA", 1, true) ~= nil
				or string.find(credit.license, "CC-BY", 1, true) ~= nil
				or string.find(credit.license, "CC-SA", 1, true) ~= nil
				or string.find(credit.license, "GPL", 1, true) ~= nil
				or string.find(credit.license, "CC0", 1, true) ~= nil
			assertEqual(validLic, true, id .. " license")
			local validFile = string.match(credit.file, "^music/.+%.ogg$") ~= nil
				or string.match(credit.file, "^tracks/[%w_]+/.+%.ogg$") ~= nil
			assertEqual(validFile, true, id .. " file")
			assertEqual(string.find(credit.attribution, entry.composer, 1, true) ~= nil, true, id .. " author")
		end
		assertEqual(#CreditsData.MUSIC, count, "no stale music credits")
		assertEqual(CreditsData.MUSIC[1].id, MusicCatalog.TITLE_ID, "title theme first")
	end,
})

table.insert(tests, {
	name = "the in-game ledger matches assets/CREDITS.md row for row",
	fn = function()
		local rows = CreditsLedger.parse(fs.readFile("assets/CREDITS.md"))
		assertEqual(#CreditsData.LEDGER, #rows, "row count" .. REGENERATE)
		for index, row in rows do
			local credit = CreditsData.LEDGER[index]
			for _, key in { "asset", "author", "license", "scope" } do
				assertEqual((credit :: any)[key], (row :: any)[key], "row " .. index .. " " .. key .. REGENERATE)
				assertEqual((row :: any)[key] ~= "", true, "row " .. index .. " " .. key .. " is blank")
			end
		end
	end,
})

table.insert(tests, {
	name = "ledger text is plain: no Markdown, contact addresses or licence line citations",
	fn = function()
		assertEqual(
			CreditsLedger.clean("`A` (**B** <a@b.c>, `x/licenses.txt:L1-L2`) *(note, `y/licenses.txt:L3`)*"),
			"A (B) (note)",
			"cleaning"
		)
		assertEqual(CreditsLedger.clean("`*.png` kept `Files: *`"), "*.png kept Files: *", "wildcards survive")
		for index, row in CreditsData.LEDGER do
			for _, text in { row.asset, row.author, row.license, row.scope } do
				local label = "row " .. index .. ": " .. text
				assertEqual(string.find(text, "`", 1, true), nil, label)
				assertEqual(string.find(text, "**", 1, true), nil, label)
				assertEqual(string.find(text, "@", 1, true), nil, label)
				assertEqual(string.find(text, "licenses%.txt:L"), nil, label)
			end
		end
	end,
})

table.insert(tests, {
	name = "core attribution names the port's licence and SuperTuxKart",
	fn = function()
		local text = ""
		for _, section in CreditsData.CORE do
			text ..= section.heading .. "\n" .. section.body .. "\n"
		end
		for _, needle in
			{
				"Unofficial Roblox port",
				"GPLv3-or-later",
				"SuperTuxKart team",
				"CC-BY-SA 3.0",
				"CC-BY-SA 4.0",
				"CC0 1.0",
			}
		do
			assertEqual(string.find(text, needle, 1, true) ~= nil, true, needle)
		end
	end,
})

table.insert(tests, {
	name = "in-game credits contain no off-site URLs, domains, or donation prompts (Roblox ToS)",
	fn = function()
		assertEqual(
			CreditsLedger.clean(
				'Alina Oleynik ("racing flag", The Noun Project #1298802, https://thenounproject.com/icon/racing-flag-1298802/)'
			),
			'Alina Oleynik ("racing flag", The Noun Project #1298802)',
			"URL stripped from parentheses"
		)
		assertEqual(CreditsLedger.clean("onyum.com and Burningwell.org"), "onyum and Burningwell", "domain stripped")

		local function assertToSClean(text: string, label: string)
			local lower = string.lower(text)
			for _, pat in
				{
					"https?://",
					"www%.",
					"%.com%f[%W]",
					"%.net%f[%W]",
					"%.org%f[%W]",
					"%.io%f[%W]",
					"%.gg%f[%W]",
					"%.tv%f[%W]",
					"github",
					"donate",
					"discord",
					"patreon",
					"paypal",
					"ko%-fi",
					"@",
				}
			do
				if string.find(lower, pat) ~= nil then
					error(string.format("ToS-forbidden pattern '%s' found in %s: %s", pat, label, text))
				end
			end
		end

		for index, section in CreditsData.CORE do
			assertToSClean(section.heading .. " " .. section.body, "CORE[" .. index .. "]")
		end
		for index, music in CreditsData.MUSIC do
			for _, field in { music.id, music.title, music.composer, music.file, music.attribution, music.license } do
				assertToSClean(field, "MUSIC[" .. index .. "]")
			end
		end
		for index, row in CreditsData.LEDGER do
			for _, field in { row.asset, row.author, row.license, row.scope } do
				assertToSClean(field, "LEDGER[" .. index .. "]")
			end
		end
	end,
})

return tests
