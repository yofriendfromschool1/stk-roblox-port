--!strict
-- tests/NametagAndCartoonSkin.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local fs = require("@lune/fs")
local serde = require("@lune/serde")

local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local SkinIconResolver = require("../src/shared/menu/SkinIconResolver")
local SkinVariantPalette = require("../src/shared/settings/SkinVariantPalette")

local tests: { { name: string, fn: () -> () } } = {}

table.insert(tests, {
	name = "SkinVariantPalette round-trips all 6 variants and provides distinct single-source RGB colors",
	fn = function()
		local seenRgb: { [string]: boolean } = {}
		for idx, name in ipairs(SkinVariantPalette.VARIANT_ORDER) do
			assert(SkinVariantPalette.nameToIndex(name) == idx, "nameToIndex mismatch for " .. name)
			assert(SkinVariantPalette.indexToName(idx) == name, "indexToName mismatch for " .. tostring(idx))
			local byName = SkinVariantPalette.getVariantRgb(name)
			local byIdx = SkinVariantPalette.getVariantRgb(idx)
			assert(
				byName.r == byIdx.r and byName.g == byIdx.g and byName.b == byIdx.b,
				"RGB mismatch between name and idx for " .. name
			)
			local key = string.format("%d,%d,%d", byName.r, byName.g, byName.b)
			assert(not seenRgb[key], "Duplicate variantColor RGB: " .. key)
			seenRgb[key] = true
		end
	end,
})

table.insert(tests, {
	name = "GreyboxProtocol round-trips skinVariantIdx (1..6) on RemoteKartState",
	fn = function()
		local prof = KartTuning.buildProfileForKart("tux", "best")
		local st = KartSolver.createState(prof, { x = 0, y = 1, z = 0 }, 0)
		local ns = KartSolver.captureNetState(st)
		local remotes: { GreyboxProtocol.RemoteKartState } = {}
		for idx = 1, 6 do
			table.insert(remotes, {
				id = "bot_" .. tostring(idx),
				kartId = "tux",
				pos = { idx * 2, 1, 0 },
				rot = { 1, 0, 0, 0 },
				linVel = { 0, 0, 0 },
				speed = 10,
				steer = 0,
				attachmentType = 0,
				plungerFaceTicks = 0,
				isSquashed = false,
				rank = idx,
				skinVariantIdx = idx,
			})
		end
		local buf, notice = GreyboxProtocol.packSnapshot(100, 10, 0, ns, "", remotes, 123.45)
		local unpacked = GreyboxProtocol.unpackSnapshot(buf, notice)
		assert(unpacked ~= nil, "unpackSnapshot returned nil")
		assert(unpacked.remoteKarts ~= nil and #unpacked.remoteKarts == 6, "expected 6 remote karts")
		for idx = 1, 6 do
			assert(
				unpacked.remoteKarts[idx].skinVariantIdx == idx,
				string.format(
					"expected skinVariantIdx=%d, got %s",
					idx,
					tostring(unpacked.remoteKarts[idx].skinVariantIdx)
				)
			)
		end
	end,
})

table.insert(tests, {
	name = "SkinIconResolver returns distinct Classic vs Cartoon assets for all 10 powerups, 25 menu icons, and HUD highlight",
	fn = function()
		local powerups = {
			ItemTuning.POWERUP_BUBBLEGUM,
			ItemTuning.POWERUP_CAKE,
			ItemTuning.POWERUP_BOWLING,
			ItemTuning.POWERUP_ZIPPER,
			ItemTuning.POWERUP_PLUNGER,
			ItemTuning.POWERUP_SWITCH,
			ItemTuning.POWERUP_SWATTER,
			ItemTuning.POWERUP_RUBBERBALL,
			ItemTuning.POWERUP_PARACHUTE,
			ItemTuning.POWERUP_ANVIL,
		}
		for _, pId in ipairs(powerups) do
			local cAsset = SkinIconResolver.getPowerupIcon(pId, "Classic")
			local kAsset = SkinIconResolver.getPowerupIcon(pId, "Cartoon")
			assert(string.sub(cAsset, 1, 13) == "rbxassetid://", "Missing Classic powerup icon for " .. tostring(pId))
			assert(string.sub(kAsset, 1, 13) == "rbxassetid://", "Missing Cartoon powerup icon for " .. tostring(pId))
			assert(cAsset ~= kAsset, "Classic and Cartoon powerup icon must differ for " .. tostring(pId))
		end

		local menuKeys = {
			"MenuRace",
			"MenuRaceFocus",
			"MenuMulti",
			"MenuMultiFocus",
			"MenuOnline",
			"MenuOnlineFocus",
			"MainOptions",
			"MainAbout",
			"MainQuit",
			"MainRace",
			"MainHelp",
			"Restart",
			"OptionsVideo",
			"OptionsAudio",
			"OptionsUi",
			"OptionsInput",
			"Back",
			"DifficultyEasy",
			"DifficultyMedium",
			"DifficultyHard",
			"DifficultyBest",
			"ModeNormal",
			"ModeTimeTrial",
			"GreenCheck",
			"StatMass",
			"StatSpeed",
			"StatAccel",
			"StatNitro",
			"RandomKart",
		}
		for _, key in ipairs(menuKeys) do
			local cAsset = SkinIconResolver.getMenuIcon(key, "Classic")
			local kAsset = SkinIconResolver.getMenuIcon(key, "Cartoon")
			assert(string.sub(cAsset, 1, 13) == "rbxassetid://", "Missing Classic menu icon for " .. key)
			assert(string.sub(kAsset, 1, 13) == "rbxassetid://", "Missing Cartoon menu icon for " .. key)
			assert(cAsset ~= kAsset, "Classic and Cartoon menu icon must differ for " .. key)
		end

		local hlClassic = SkinIconResolver.getHudHighlightAsset("Classic")
		local hlCartoon = SkinIconResolver.getHudHighlightAsset("Cartoon")
		assert(hlClassic ~= hlCartoon, "HUD highlight asset must differ between Classic and Cartoon")

		local missing = SkinIconResolver.getMissingCartoonReport()
		assert(#missing.kartPortraits == 18, "Expected 18 documented missing cartoon kart portraits")
		assert(#missing.hudGauges == 5, "Expected 5 documented missing cartoon HUD gauge sprites")
	end,
})

table.insert(tests, {
	name = "SkinIconResolver chrome covers every element of both skins with in-bounds 9-slices",
	fn = function()
		assert(#SkinIconResolver.CHROME_KEYS == 13, "13 chrome keys")
		for _, skin in { "Classic" :: any, "Cartoon" :: any } do
			for _, key in SkinIconResolver.CHROME_KEYS do
				local art = SkinIconResolver.getChrome(skin, key)
				assert(art ~= nil, skin .. " missing " .. key)
				assert(string.match(art.image, "^rbxassetid://%d+$") ~= nil, skin .. " bad id for " .. key)
				assert(art.size[1] > 0 and art.size[2] > 0, skin .. " size " .. key)
				local slice = art.slice
				if slice then
					assert(
						slice[1] >= 0 and slice[2] >= 0 and slice[1] < slice[3] and slice[2] < slice[4],
						skin .. " empty slice centre " .. key
					)
					assert(slice[3] <= art.size[1] and slice[4] <= art.size[2], skin .. " slice outside image " .. key)
				end
			end
		end
		for _, key in SkinIconResolver.CHROME_KEYS do
			local classic = SkinIconResolver.getChrome("Classic", key).image
			local cartoon = SkinIconResolver.getChrome("Cartoon", key).image
			assert(classic ~= cartoon, "skins must not share art for " .. key)
		end
	end,
})

table.insert(tests, {
	name = "Cartoon chrome ids match the uploaded asset manifest",
	fn = function()
		local manifest = serde.decode("json", fs.readFile("assets/gui/cartoon/roblox_assets.json"))
		local files: { [string]: string } = {
			button = "button.png",
			buttonFocus = "button_focused.png",
			section = "section.png",
			roundedSection = "rsection.png",
			spinner = "spinner.png",
			spinnerFocus = "spinner_focus.png",
			gaugeFill = "spinner_fill.png",
			progressFill = "gauge_fill.png",
			tabVert = "tab_vert.png",
			tabVertFocus = "tab_vert_focus.png",
			checkbox = "checkbox.png",
			checkboxChecked = "checkbox_checked.png",
			background = "background.jpg",
		}
		for _, key in SkinIconResolver.CHROME_KEYS do
			local file = files[key]
			assert(file ~= nil and fs.isFile("assets/gui/cartoon/skin/" .. file), "source art for " .. key)
			assert(manifest.skin[file] == SkinIconResolver.getChrome("Cartoon", key).image, "manifest drift " .. key)
		end
	end,
})

table.insert(tests, {
	name = "SkinIconResolver attachment badges follow attachment_manager.cpp in both skins",
	fn = function()
		local manifest = serde.decode("json", fs.readFile("assets/gui/cartoon/roblox_assets.json"))
		-- src/items/attachment_manager.cpp:L56-L63
		local files: { [number]: string } = {
			[ItemTuning.ATTACHMENT_PARACHUTE] = "parachute-attach-icon.png",
			[ItemTuning.ATTACHMENT_ANVIL] = "anchor-attach-icon.png",
			[ItemTuning.ATTACHMENT_BOMB] = "bomb-attach-icon.png",
			[ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD] = "shield-icon.png",
			[ItemTuning.ATTACHMENT_SWATTER] = "swatter-icon.png",
		}
		local seen: { [string]: boolean } = {}
		for attachmentType, file in files do
			assert(fs.isFile("assets/gui/cartoon/" .. file), "cartoon source art " .. file)
			assert(fs.isFile("assets/gui/icons/" .. file), "classic source art " .. file)
			local classic = SkinIconResolver.getAttachmentIcon(attachmentType, "Classic")
			local cartoon = SkinIconResolver.getAttachmentIcon(attachmentType, "Cartoon")
			assert(string.match(classic, "^rbxassetid://%d+$") ~= nil, "classic id for " .. file)
			assert(cartoon == manifest.assets[file], "cartoon manifest drift " .. file)
			assert(classic ~= cartoon, "skins must differ for " .. file)
			assert(not seen[classic] and not seen[cartoon], "attachments must not share art: " .. file)
			seen[classic], seen[cartoon] = true, true
		end
		for _, skin in { "Classic" :: any, "Cartoon" :: any } do
			assert(SkinIconResolver.getAttachmentIcon(ItemTuning.ATTACHMENT_NONE, skin) == "", "NONE has no icon")
			assert(SkinIconResolver.getAttachmentIcon(99, skin) == "", "unknown type has no icon")
			assert(string.match(SkinIconResolver.getLapFlagIcon(skin), "^rbxassetid://%d+$") ~= nil, "lap flag")
		end
	end,
})

return tests
