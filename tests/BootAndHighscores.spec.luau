--!strict
-- tests/BootAndHighscores.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The boot loading screen's icon grid and tip, the player's local high scores, and the two separate menu screens
-- (Highscores: own best times; Rankings: online leaderboard).

local AddonCatalogFallback = require("../src/shared/addons/AddonCatalogFallback")
local CatalogData = require("../src/shared/menu/CatalogData")
local HighscoreModel = require("../src/shared/records/HighscoreModel")
local LoadingModel = require("../src/shared/menu/LoadingModel")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local SkinIconResolver = require("../src/shared/menu/SkinIconResolver")

export type TestCase = { name: string, fn: () -> () }

local function check(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function record(patch: { [string]: any }?): any
	local out: any = {
		mode = "NORMAL_RACE",
		track = "sandtrack",
		difficulty = "intermediate",
		karts = 4,
		laps = 3,
		reverse = false,
		time = 120.5,
		kart = "tux",
	}
	for k, v in patch or {} do
		out[k] = v
	end
	return out
end

local function bootInputs(): ({ LoadingModel.CatalogKart }, { LoadingModel.KartInfo }, { LoadingModel.Icon })
	local catalog: { LoadingModel.CatalogKart } = {}
	for _, kart in CatalogData.karts do
		if kart.playable then
			table.insert(catalog, { id = kart.id, name = kart.name, iconId = kart.iconId })
		end
	end
	local addons: { LoadingModel.KartInfo } = {}
	for _, entry in (AddonCatalogFallback :: any).addons do
		if entry.type == "kart" and not entry.removed then
			table.insert(addons, { id = entry.id, name = entry.name, iconAssetId = entry.iconAssetId or "" })
		end
	end
	local items: { LoadingModel.Icon } = {}
	for i = 1, 13 do
		table.insert(items, { id = "item_" .. i, name = "item", icon = "rbxassetid://" .. i })
	end
	return catalog, addons, items
end

local tests: { TestCase } = {
	{
		name = "boot loading: every built-in kart, every catalogued add-on kart, then the item icons",
		fn = function()
			local catalog, addons, items = bootInputs()
			check(#catalog >= 15 and #addons > 0, `{#catalog} karts, {#addons} add-on karts`)
			local grid = LoadingModel.buildBootGrid(catalog, addons, items)
			local seen: { [string]: number } = {}
			for _, portrait in grid do
				seen[portrait.id] = (seen[portrait.id] or 0) + 1
			end
			for _, kart in catalog do
				check(seen[kart.id] == 1, "built-in kart once: " .. kart.id)
			end
			for _, kart in addons do
				check(seen[kart.id] == 1, "add-on kart once: " .. kart.id)
			end
			check(grid[#grid].id == "item_13" and #grid >= #catalog + #items, "items close the grid")
		end,
	},
	{
		name = "boot loading: the rows fit the screen above the tip, on a desktop and on a phone",
		fn = function()
			local catalog, addons, items = bootInputs()
			local count = #LoadingModel.buildBootGrid(catalog, addons, items)
			for _, screen in { { 1920, 1080 }, { 1280, 720 }, { 750, 381 } } do
				local width, height = screen[1], screen[2]
				local layout = LoadingModel.bootLayout(count, width, height, 30)
				check(layout.size >= 12, `icons stay visible at {width}x{height}: {layout.size}`)
				for index = 1, count do
					local x, y = LoadingModel.bootPosition(layout, index)
					check(x >= 0 and x + layout.size <= width, `icon {index} inside {width}`)
					check(y >= height * 0.45 and y + layout.size <= height - 30, `icon {index} at y {y} of {height}`)
				end
				local _, first = LoadingModel.bootPosition(layout, 1)
				local _, last = LoadingModel.bootPosition(layout, count)
				check(count <= layout.columns or last < first, "rows stack upward")
			end
			check(LoadingModel.tipAt(0, 15) == "The help menu has lots of useful information.", "STK's help tip")
			check(LoadingModel.tipAt(1, 15) == LoadingModel.TIPS[1], "tips rotate")
		end,
	},
	{
		name = "high scores: one best time per mode, track, difficulty, karts, laps and direction",
		fn = function()
			local profile: HighscoreModel.Profile = {}
			check(HighscoreModel.submit(profile, record()), "first")
			check(HighscoreModel.submit(profile, record({ time = 130 })), "a slower run joins the list")
			check(profile[HighscoreModel.key(record())].time < 130, "but is not the best")
			check(HighscoreModel.submit(profile, record({ time = 110 })), "faster is")
			for _, patch in
				{
					{ reverse = true },
					{ laps = 4 },
					{ karts = 5 },
					{ difficulty = "best" },
					{ mode = "TIME_TRIAL" },
				} :: { { [string]: any } }
			do
				check(HighscoreModel.submit(profile, record(patch)), "its own row")
			end
			check(not HighscoreModel.submit(profile, record({ time = -1 })), "no negative time")
			check(not HighscoreModel.submit(profile, record({ difficulty = "easy" })), "unknown difficulty")
			check(not HighscoreModel.submit(profile, record({ mode = "SOCCER" })), "no such tab")
			check(not HighscoreModel.submit(profile, record({ track = "a|b" })), "separator refused")
			local merged = HighscoreModel.merge({ record({ time = 100 }), "junk" }, profile)
			check(merged[HighscoreModel.key(record())].time == 100, "another server's faster run wins")
		end,
	},
	{
		name = "high scores: STK's columns and tabs",
		fn = function()
			local labels = {}
			for _, tab in HighscoreModel.TABS do
				table.insert(labels, tab.label)
			end
			check(
				table.concat(labels, "|") == "Normal Race|Time Trial|Egg Hunt|Lap Trial|Grand Prix",
				table.concat(labels, "|")
			)
			check(
				table.concat(HighscoreModel.columns("NORMAL_RACE"), "|")
					== "Track|Difficulty|Number of karts|Laps|Reverse|Time",
				"race columns"
			)
			check(HighscoreModel.columns("GRAND_PRIX")[1] == "Grand Prix", "cup column")
			check(#HighscoreModel.columns("GRAND_PRIX") == 4, "a cup has no laps or direction")
			local row = HighscoreModel.row(record({ difficulty = "best", reverse = true, time = 83.456 }), "Sand")
			check(table.concat(row, "|") == "Sand|SuperTux|4|3|Yes|01:23.46", table.concat(row, "|"))
			local list = HighscoreModel.list(
				{ record({ track = "b" }), record({ track = "a" }), record({ mode = "TIME_TRIAL" }) },
				"NORMAL_RACE",
				function(id: string): string
					return id
				end
			)
			check(#list == 2 and list[1].track == "a", "one tab, by track")
			check(string.find(HighscoreModel.emptyText("LAP_TRIAL"), "not part") ~= nil, "lap trial is not ported")
		end,
	},
	{
		name = "menu: the Add-Ons tile and every highscore tab have art in both skins",
		fn = function()
			local keys = { "MenuAddons", "MenuAddonsFocus", "Crown", "ModeGP" }
			for _, tab in HighscoreModel.TABS do
				table.insert(keys, tab.icon)
			end
			for _, skin in { "Classic", "Cartoon" } do
				for _, key in keys do
					check(SkinIconResolver.getMenuIcon(key, skin :: any) ~= "", `{key} in {skin}`)
				end
			end
		end,
	},
	{
		name = "menu: Highscores and Rankings are separate screens, both back to the main menu",
		fn = function()
			local menu = MenuFlow.create()
			for screen, open in
				{ HIGHSCORES = MenuFlow.openHighscores, RANKINGS = MenuFlow.openRankings } :: { [string]: any }
			do
				open(menu)
				check(menu.screen == screen, "opens " .. screen)
				MenuFlow.back(menu)
				check(menu.screen == "MENU", screen .. " goes back")
			end
		end,
	},
}

return tests
