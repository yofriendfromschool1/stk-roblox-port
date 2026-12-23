--!strict
-- tests/AddonEggHunt.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Easter Egg Hunt on add-on tracks: offered only where the author placed eggs (track.cpp:L634-L650) and only on racing
-- tracks (easter_egg_screen.cpp:L232-L236), known from the catalog before the Model loads, and playable to the end on
-- the positions the Model carries.

local AddonCatalog = require("../src/shared/addons/AddonCatalog")
local AddonCatalogFallback = require("../src/shared/addons/AddonCatalogFallback")
local AddonMetadata = require("../src/shared/addons/AddonMetadata")
local AddonRegistry = require("../src/shared/addons/AddonRegistry")
local EasterEggData = require("../src/shared/track/EasterEggData")
local EasterEggHunt = require("../src/shared/race/modes/EasterEggHunt")
local EasterEggSets = require("../src/shared/track/EasterEggSets")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local ModeDirector = require("../src/shared/race/modes/ModeDirector")
local Units = require("../src/shared/Units")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local EGG_TRACKS = {
	"addon_calm_luminous_lagoon",
	"addon_four_paths",
	"addon_hawkgale_motorway",
	"addon_icy_downhill",
	"addon_litspore_moor",
	"addon_marine_remains",
	"addon_mesa_canyon",
	"addon_on_the_beach_x",
	"addon_spell_lab",
	"addon_stormy_pier",
	"addon_supertux_raceway",
	"addon_tall_8",
	"addon_velstoo",
}
-- An easter_eggs.xml without a single egg, none at all, and a soccer field that has eggs STK never offers.
local NO_EGG_HUNT =
	{ "addon_the_island", "addon_classic_volcano", "addon_valley", "addon_another_soccer_field", "addon_mall" }

-- velstoo's easy set as its Model carries it.
local VELSTOO = {
	easy = { { 94.57, 26.35, -70.58 }, { -12.5, 3, 40 }, { 60, 8.25, -11 }, { 7, 0.5, 9 } },
	medium = {},
}

local bundled = AddonCatalog.merge(AddonCatalog.normalize(AddonCatalogFallback), nil)

local function entryOf(id: string): AddonCatalog.AddonEntry
	local entry = AddonCatalog.find(bundled, id)
	check(entry ~= nil, id .. " is in the bundled catalog")
	return entry :: AddonCatalog.AddonEntry
end

-- Registers from the catalog alone, as AddonClient does for an installed add-on whose Model has not loaded.
local function withInstalled(addons: { string }, body: () -> ())
	for _, id in addons do
		AddonRegistry.registerTrack(entryOf(id), 3)
	end
	local ok, err = pcall(body)
	for _, id in addons do
		AddonRegistry.unregister(id)
		EasterEggSets.unregisterDynamic(id)
	end
	if not ok then
		error(err, 0)
	end
end

-- What the TRACK screen shows in Egg Hunt (MenuGui refreshTrackGrid).
local function offered(): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, entry in MenuFlow.tracksFor("EASTER_EGG_HUNT") do
		if MenuFlow.trackHasEasterEggs(entry.id) then
			out[entry.id] = true
		end
	end
	return out
end

local function config(trackId: string): MenuFlow.SessionConfig
	return MenuFlow.sanitizeSessionConfig({ raceType = "EASTER_EGG_HUNT", trackId = trackId, aiCount = 5 })
end

local tests: { TestCase } = {
	{
		name = "exactly the thirteen published tracks with author-placed eggs carry the Egg Hunt mode",
		fn = function()
			local found: { string } = {}
			for _, entry in bundled.addons do
				if table.find(AddonCatalog.modesOf(entry), "egghunt") ~= nil then
					check(entry.type == "track", entry.id .. " is a racing track")
					table.insert(found, entry.id)
				end
			end
			table.sort(found)
			check(table.concat(found, ",") == table.concat(EGG_TRACKS, ","), table.concat(found, ","))
		end,
	},
	{
		name = "Egg Hunt offers an installed add-on with eggs before its Model loads, and no other add-on",
		fn = function()
			local before = offered()
			for _, id in EGG_TRACKS do
				check(not before[id], id .. " is not offered while it is not installed")
			end
			local all = table.clone(EGG_TRACKS)
			table.move(NO_EGG_HUNT, 1, #NO_EGG_HUNT, #all + 1, all)
			withInstalled(all, function()
				local now = offered()
				for _, id in EGG_TRACKS do
					check(now[id], id .. " is offered")
					local cfg = config(id)
					check(cfg.trackId == id and cfg.raceType == "EASTER_EGG_HUNT" and cfg.aiCount == 0, id .. " starts")
				end
				for _, id in NO_EGG_HUNT do
					check(not now[id], id .. " is not offered")
					local cfg = config(id)
					check(cfg.trackId ~= id and MenuFlow.trackHasEasterEggs(cfg.trackId), id .. " falls back")
				end
				for id in before do
					check(now[id], "built-in " .. id .. " stays")
				end
			end)
		end,
	},
	{
		name = "Egg Hunt tracks still race and never show up under an arena mode",
		fn = function()
			withInstalled(EGG_TRACKS, function()
				local racing: { [string]: boolean } = {}
				for _, entry in MenuFlow.tracksFor("NORMAL_RACE") do
					racing[entry.id] = true
				end
				for _, id in EGG_TRACKS do
					check(racing[id], id .. " races")
				end
				for _, raceType in { "SOCCER", "FREE_FOR_ALL", "THREE_STRIKES", "CAPTURE_THE_FLAG" } do
					for _, entry in MenuFlow.tracksFor(raceType) do
						check(table.find(EGG_TRACKS, entry.id) == nil, entry.id .. " in " .. raceType)
					end
				end
			end)
		end,
	},
	{
		name = "only racing tracks can carry the mode, and an older live catalog keeps the bundled one",
		fn = function()
			local function raw(kind: string, modes: any): any
				return { id = "addon_x", type = kind, name = "x", modelAssetId = "1", revision = 1, modes = modes }
			end
			local function modes(kind: string, list: any): string
				local entry = AddonCatalog.normalizeEntry(raw(kind, list)) :: AddonCatalog.AddonEntry
				return table.concat(AddonCatalog.modesOf(entry), ",")
			end
			check(modes("track", { "egghunt", "battle" }) == "egghunt", "track")
			check(modes("soccer", { "soccer", "egghunt" }) == "soccer", "soccer field")
			check(modes("arena", { "egghunt" }) == "battle", "arena")
			check(modes("kart", { "egghunt" }) == "", "kart")
			local live = AddonCatalog.normalize({ addons = { raw("track", nil) } })
			local merged =
				AddonCatalog.merge(AddonCatalog.normalize({ addons = { raw("track", { "egghunt" }) } }), live)
			check(table.concat(AddonCatalog.modesOf(merged.addons[1]), ",") == "egghunt", "bundled mode kept")
		end,
	},
	{
		name = "a Model's eggs are registered whole or not at all, and never replace a built-in track's",
		fn = function()
			local id = "addon_egg_spec"
			check(EasterEggSets.registerDynamic(id, VELSTOO), "good sets")
			check(EasterEggSets.has(id), "has eggs")
			local sets = EasterEggSets.get(id) :: any
			check(#sets.easy == 4 and #sets.medium == 0 and sets.hard == nil, "an empty set stays defined")
			for label, bad in
				{
					["no egg"] = { easy = {}, hard = {} },
					["short position"] = { easy = { { 1, 2 } } },
					["text"] = { easy = { { "a", 1, 2 } } },
					["infinite"] = { easy = { { math.huge, 1, 2 } } },
					["not a table"] = "eggs",
				} :: { [string]: any }
			do
				check(not EasterEggSets.registerDynamic(id, bad), label)
				check(not EasterEggSets.has(id), label .. ": the old sets are gone")
			end
			EasterEggSets.unregisterDynamic(id)
			local builtIn = next(EasterEggData :: any) :: string
			check(not EasterEggSets.registerDynamic(builtIn, VELSTOO), "built-in id")
			check(EasterEggSets.get(builtIn) == (EasterEggData :: any)[builtIn], "built-in sets untouched")
		end,
	},
	{
		name = "a hunt on a loaded add-on uses its own eggs and ends when the last one is found",
		fn = function()
			local document = { schema = 1, kind = "track", trackData = { trackId = "addon_velstoo" }, eggs = VELSTOO }
			local part = { Name = "Part_0001", ClassName = "StringValue", Value = "json" }
			local folder: any = { Name = "Metadata", ClassName = "Folder" }
			function folder.GetChildren()
				return { part }
			end
			local model: any = { Name = "Model", ClassName = "Model" }
			function model.FindFirstChild(_: any, name: string)
				return if name == "Metadata" then folder else nil
			end
			local hydrated = AddonMetadata.hydrate(model, function()
				return document
			end)
			assert(hydrated ~= nil and hydrated.eggs ~= nil, "the Model's eggs survive hydration")

			withInstalled({ "addon_velstoo" }, function()
				check(EasterEggSets.registerDynamic("addon_velstoo", hydrated.eggs), "registered")
				local chosen, name = EasterEggHunt.selectSet(EasterEggSets.get("addon_velstoo") :: any, "novice")
				assert(chosen ~= nil and name == "easy", "easy set")
				local positions: { { number } } = {}
				for _, p in chosen do
					local m = Units.STUDS_PER_METER
					table.insert(positions, { p[1] / m, p[2] / m, -p[3] / m })
				end
				local d = ModeDirector.new()
				ModeDirector.begin(
					d,
					{
						raceType = "EASTER_EGG_HUNT",
						racers = { "1" },
						humans = { "1" },
						names = { ["1"] = "Hunter" },
						kartIds = {},
						eggPositions = positions,
						eggSet = name,
					} :: any
				)
				local collected, finished = 0, false
				for i, p in positions do
					check(not finished, "not over with eggs left")
					for _, ev in ModeDirector.step(d, 1 / 120, true, { "1" }, { ["1"] = p }) do
						if ev.kind == "egg" then
							collected += 1
						elseif ev.kind == "finishAll" then
							finished = true
						end
					end
					check(collected == i, string.format("egg %d of %d", i, #positions))
				end
				check(finished, "the hunt ends with the last egg")
			end)
		end,
	},
	{
		name = "best-time keys of every Egg Hunt add-on fit a DataStore key and keep the built-in format",
		fn = function()
			for _, id in EGG_TRACKS do
				local key = EasterEggHunt.recordKey(9999999999, id, "intermediate")
				check(#key <= 50, string.format("%s: %d characters", key, #key))
			end
			check(
				EasterEggHunt.recordKey(7, "zengarden", "expert") == "u7_zengarden_expert",
				"existing records keep their key"
			)
			check(EasterEggHunt.recordKey(7, "addon_velstoo", "expert") == "u7_+velstoo_expert")
		end,
	},
}

return tests
