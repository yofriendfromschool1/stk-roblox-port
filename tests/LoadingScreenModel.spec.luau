--!strict
-- tests/LoadingScreenModel.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The loading screen's kart showcase list, portrait highlighting and tip rotation.

local LoadingModel = require("../src/shared/menu/LoadingModel")

export type TestCase = { name: string, fn: () -> () }

local function check(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local CATALOG: { LoadingModel.CatalogKart } = {
	{ id = "tux", name = "Tux", iconId = "rbxassetid://1" },
	{ id = "pidgin", name = "Pidgin", iconId = "rbxassetid://2" },
	{ id = "addon_installed", name = "Installed", iconId = "rbxassetid://3", addon = true },
}
local ADDONS: { LoadingModel.KartInfo } = {
	{ id = "addon_installed", name = "Installed", iconAssetId = "3" },
	{ id = "addon_other", name = "Other", iconAssetId = "44" },
	{ id = "addon_plain", name = "Plain", iconAssetId = "" },
}

local function ids(list: { LoadingModel.Portrait }): string
	local out = {}
	for _, portrait in list do
		table.insert(out, portrait.id)
	end
	return table.concat(out, ",")
end

local tests: { TestCase } = {
	{
		name = "loading: one portrait per racer, built-in and add-on karts, repeats kept",
		fn = function()
			local list = LoadingModel.buildKartList({ "pidgin", "addon_other", "tux", "tux" }, CATALOG, ADDONS)
			check(ids(list) == "pidgin,addon_other,tux,tux", ids(list))
			check(not list[1].isAddon and list[2].isAddon, "add-on flag")
			check(list[2].icon == "rbxassetid://44", "an uninstalled add-on uses its catalogue thumbnail")
			local unknown = LoadingModel.buildKartList({ "addon_gone" }, CATALOG, ADDONS)
			check(#unknown == 1 and unknown[1].icon == "", "an unlisted kart still gets a tile")
		end,
	},
	{
		name = "loading: without a match, every built-in kart then the catalogued add-ons, once each",
		fn = function()
			for _, none in { {}, false } :: { any } do
				local list = LoadingModel.buildKartList(none or nil, CATALOG, ADDONS)
				check(ids(list) == "tux,pidgin,addon_installed,addon_other,addon_plain", ids(list))
				check(list[3].isAddon and list[5].icon == "", "add-ons marked")
			end
		end,
	},
	{
		name = "loading: portraits light with progress and all only at the end",
		fn = function()
			check(LoadingModel.highlightedCount(0, 8) == 0, "none at the start")
			check(LoadingModel.highlightedCount(0.5, 8) == 4, "half")
			check(LoadingModel.highlightedCount(0.99, 8) == 7, "not the last before the end")
			check(LoadingModel.highlightedCount(1, 8) == 8, "all")
			check(LoadingModel.highlightedCount(2, 8) == 8 and LoadingModel.highlightedCount(0.5, 0) == 0, "clamped")
		end,
	},
	{
		name = "loading: tips cycle through every data/tips.xml line, none with a web address",
		fn = function()
			local n = #LoadingModel.TIPS
			local seen: { [string]: boolean } = {}
			local count = 0
			for step = 0, n - 1 do
				local tip = LoadingModel.tipAt(step, 5)
				if not seen[tip] then
					seen[tip] = true
					count += 1
				end
				check(string.find(tip, "http") == nil and string.find(tip, "%.net") == nil, "no URL: " .. tip)
			end
			check(count == n, "each tip once per cycle")
			check(LoadingModel.tipAt(n, 0) == LoadingModel.tipAt(0, 0), "wraps")
			check(LoadingModel.tipAt(0, 0) ~= LoadingModel.tipAt(1, 0), "rotates")
		end,
	},
}

return tests
