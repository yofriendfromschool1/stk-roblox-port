--!strict
-- tests/MultiTrack.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Multi-track plumbing: registry, catalog, per-track materials, environment mapping, Random Track.

local CatalogData = require("../src/shared/menu/CatalogData")
local ItemWorld = require("../src/shared/items/ItemWorld")
local LobbyState = require("../src/shared/net/LobbyState")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local SandtrackData = require("../src/shared/track/SandtrackData")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")
local TrackCollisionRegistry = require("../src/server/trackdata/TrackCollisionRegistry")
local TrackEnvironmentMath = require("../src/shared/track/TrackEnvironmentMath")
local TrackIndex = require("../src/shared/track/TrackIndex")
local TrackRegistry = require("../src/shared/track/TrackRegistry")
local ZengardenData = require("../src/shared/track/ZengardenData")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

return {
	{
		name = "TrackIndex, catalog and collision registry list the same tracks in the same order",
		fn = function()
			assertEqual(#CatalogData.tracks, #TrackIndex.order, "catalog vs index count")
			for i, id in TrackIndex.order do
				assertEqual(CatalogData.tracks[i].id, id, "catalog order " .. i)
				assertTrue(TrackCollisionRegistry.has(id), "collision data registered for " .. id)
				assertTrue(TrackRegistry.has(id), "registry has " .. id)
			end
			local hiddenCount = 0
			for _ in TrackIndex.hidden do
				hiddenCount += 1
			end
			assertEqual(#TrackCollisionRegistry.trackIds(), #TrackIndex.order + hiddenCount, "collision registry size")
		end,
	},
	{
		name = "registry entries carry each track's own start grid, laps, music and environment",
		fn = function()
			local sand = TrackRegistry.get("sandtrack")
			local zen = TrackRegistry.get("zengarden")
			assertEqual(sand.musicId, "egypt", "sandtrack music")
			assertEqual(zen.musicId, "garden", "zengarden music")
			assertEqual(zen.defaultLaps, 4, "zengarden laps")
			assertTrue(zen.environment ~= nil and zen.environment.skyBox ~= nil, "zengarden sky box")
			assertTrue(zen.environment ~= nil and zen.environment.isDuringDay == false, "zengarden is a night track")
			assertTrue(sand.environment == nil, "sandtrack keeps the place baseline")
			assertEqual(#zen.drivelineQuadCenters, #ZengardenData.drivelineQuadCenters, "driveline passthrough")
			assertEqual(#sand.drivelineQuadCenters, #SandtrackData.drivelineQuadCenters, "sandtrack driveline")
			assertTrue(
				zen.startPos.x ~= sand.startPos.x or zen.startPos.z ~= sand.startPos.z,
				"start positions differ between tracks"
			)

			local expectedMeta: { [string]: { laps: number, musicId: string, day: boolean } } = {
				abyss = { laps = 3, musicId = "subsea", day = false },
				lighthouse = { laps = 4, musicId = "klabauter_dance", day = false },
				snowmountain = { laps = 3, musicId = "Snowy", day = false },
				xr591 = { laps = 3, musicId = "SkyVibe-HighFrequency", day = true },
			}
			for id, meta in expectedMeta do
				local cfg = TrackRegistry.get(id)
				assertEqual(cfg.defaultLaps, meta.laps, id .. " laps")
				assertEqual(cfg.musicId, meta.musicId, id .. " musicId")
				assertTrue(cfg.environment ~= nil and cfg.environment.skyBox ~= nil, id .. " skyBox")
				assertEqual((cfg.environment :: any).isDuringDay, meta.day, id .. " isDuringDay")
				assertTrue(#cfg.drivelineQuadCenters > 10, id .. " driveline")
				assertTrue(#cfg.checkpoints >= 2, id .. " checkpoints")
				assertTrue(cfg.minimapBounds.range > 0, id .. " minimapBounds")
			end
		end,
	},
	{
		name = "SurfaceMaterials switches per-track tables and falls back to the default material",
		fn = function()
			SurfaceMaterials.setActive("zengarden")
			assertEqual(SurfaceMaterials.get("pix.png").reset, true, "zengarden pix.png resets")
			assertEqual(SurfaceMaterials.get("not-a-texture.png"), SurfaceMaterials.DEFAULT, "unknown -> default")
			SurfaceMaterials.setActive("xr591")
			assertEqual(SurfaceMaterials.get("arc1.png").collisionReaction, "push", "xr591 arc1.png pushes")
			assertEqual(SurfaceMaterials.get("transparence.png").reset, true, "xr591 transparence.png resets")
			SurfaceMaterials.setActive("sandtrack")
			assertEqual(SurfaceMaterials.get("pix.png"), SurfaceMaterials.DEFAULT, "sandtrack has no pix.png entry")
			assertEqual(SurfaceMaterials.get("oasis-water.png").ignore, true, "sandtrack water ignored")
			assertEqual(SurfaceMaterials.getActiveTrackId(), "sandtrack", "active id")
		end,
	},
	{
		name = "STK fog and sun values map to Roblox lighting",
		fn = function()
			assertEqual(TrackEnvironmentMath.fogEndStuds(10, 110, 1), 110, "full fog keeps the end distance")
			assertEqual(TrackEnvironmentMath.fogEndStuds(10, 110, 0.5), 210, "half max fog doubles the ramp")
			local x, y, z = TrackEnvironmentMath.sunDirection({ 0, 30, 40 })
			assertTrue(math.abs(x) < 1e-9 and math.abs(y - 0.6) < 1e-9 and math.abs(z - 0.8) < 1e-9, "unit direction")
			assertEqual(TrackEnvironmentMath.brightnessFromDiffuse({ 255, 0, 0 }), 3, "full diffuse is full brightness")
			local tint = TrackEnvironmentMath.normalisedTint({ 100, 50, 25 })
			assertTrue(tint[1] == 255 and tint[2] == 127.5, "tint normalised to the brightest channel")
			local soft = TrackEnvironmentMath.normalisedTint({ 255, 205, 50 }, 0.35)
			assertTrue(math.abs(soft[2] - (255 - 0.35 * 255 * (1 - 205 / 255))) < 1e-9, "tint blends toward white")
			assertTrue(TrackEnvironmentMath.normalisedTint({ 255, 205, 50 }, 0)[3] == 255, "strength 0 is white")
		end,
	},
	{
		name = "Random Track stays random in the menu and is resolved when a race is built",
		fn = function()
			local st = MenuFlow.create()
			assertTrue(MenuFlow.selectTrack(st, MenuFlow.RANDOM_TRACK_ID), "random selectable")
			assertEqual(st.config.trackId, MenuFlow.RANDOM_TRACK_ID, "menu keeps random")
			MenuFlow.setConfig(st, { laps = 3 })
			assertEqual(st.config.trackId, MenuFlow.RANDOM_TRACK_ID, "setConfig keeps random")
			local last = MenuFlow.sanitizeSessionConfig(st.config :: any, false, function(n)
				return n
			end)
			-- arena tracks (icy_soccer_field is last in the index) are never part of the racing random pick
			assertEqual(last.trackId, "cocoa_temple", "pick(n) selects the last playable racing track")
			local first = MenuFlow.sanitizeSessionConfig(st.config :: any, false, function(_)
				return 1
			end)
			assertEqual(first.trackId, TrackIndex.order[1], "pick(1) selects the first playable id")
			assertEqual(MenuFlow.sanitizeSessionConfig({ trackId = "nope" }).trackId, "sandtrack", "unknown -> default")
		end,
	},
	{
		name = "selecting a track loads its default lap count",
		fn = function()
			local st = MenuFlow.create()
			MenuFlow.selectTrack(st, "zengarden")
			assertEqual(st.config.laps, 4, "zengarden default laps")
			MenuFlow.selectTrack(st, "sandtrack")
			assertEqual(st.config.laps, 5, "sandtrack default laps")
		end,
	},
	{
		name = "lobby voting offers every track plus Random, and a Random win resolves to a real track",
		fn = function()
			local lobby = LobbyState.create()
			local joined = LobbyState.addPlayer(lobby, 1, "host")
			assertTrue(joined, "host joins")
			assertTrue(LobbyState.setPlayerReady(lobby, 1, true), "host ready")
			local began = LobbyState.beginVoting(lobby, 1, 0, 25)
			assertTrue(began, "voting starts")
			-- racing tracks only (arenas are never part of racing lobby voting) + Random
			assertEqual(#lobby.voting.candidates, 22, "21 racing tracks + random")
			assertEqual(
				lobby.voting.candidates[#lobby.voting.candidates],
				MenuFlow.RANDOM_TRACK_ID,
				"random is the last candidate"
			)
			LobbyState.submitVote(lobby, 1, { trackId = MenuFlow.RANDOM_TRACK_ID, laps = 2, reverse = false })
			-- rng(n) is zero-based; 1 -> second playable track
			local pickSecond = function(_: number): number
				return 1
			end
			assertTrue(LobbyState.evaluateVoting(lobby, 0, pickSecond) == nil, "solo vote waits the 5 s fast-start")
			local cfg = LobbyState.evaluateVoting(lobby, 5, pickSecond)
			assertTrue(cfg ~= nil, "random vote resolves after the fast-start")
			assertEqual((cfg :: any).trackId, "zengarden", "random resolved by the injected rng")
			assertEqual(lobby.settings.trackId, "zengarden", "lobby settings hold the real track")
		end,
	},
	{
		name = "every registered track has a valid distinct thumbnail Asset ID",
		fn = function()
			local seen: { [string]: string } = {}
			local zenId: string? = nil
			for _, entry in CatalogData.tracks do
				assertTrue(type(entry.screenshotId) == "string", entry.id .. " screenshotId is string")
				if entry.arena ~= nil and entry.screenshotId == "" then
					continue -- meshes-only arena: no menu card yet (docs/divergences.md)
				end
				assertTrue(
					string.match(entry.screenshotId, "^rbxassetid://%d+$") ~= nil,
					entry.id .. " screenshotId format: " .. tostring(entry.screenshotId)
				)
				-- arena_candela_city and candela_city ship identical upstream screenshot.jpg bytes (deduplicated in ledger).
				if not (entry.id == "arena_candela_city" and seen[entry.screenshotId] == "candela_city") then
					assertTrue(
						seen[entry.screenshotId] == nil,
						entry.id .. " shares screenshotId with " .. tostring(seen[entry.screenshotId])
					)
				end
				seen[entry.screenshotId] = entry.id
				if entry.id == "zengarden" then
					zenId = entry.screenshotId
				end
			end
			assertEqual(zenId, "rbxassetid://109667483620273", "zengarden screenshotId")
			assertTrue(zenId ~= "rbxassetid://73761720415471", "zengarden must not use blank gradient")
		end,
	},
	{
		name = "scotland, ravenbridge_mansion, and snowtuxpeak register with zipper and hasGravity materials",
		fn = function()
			assertEqual(#TrackIndex.order, 36, "36 tracks registered (21 racing + 15 arenas/fields)")
			assertTrue(TrackIndex.data.scotland.materials["zipper_collect.png"].isZipper == true, "scotland zipper")
			assertTrue(
				TrackIndex.data.ravenbridge_mansion.materials["zipper_mansion.png"].isZipper == true,
				"ravenbridge zipper"
			)
			assertTrue(
				TrackIndex.data.ravenbridge_mansion.materials["stktex_generic_cobblestonea.png"].hasGravity == true,
				"ravenbridge hasGravity"
			)
			assertTrue(
				TrackIndex.data.snowtuxpeak.materials["snowroad.jpg"].hasGravity == true,
				"snowtuxpeak hasGravity"
			)
		end,
	},
	{
		name = "olivermath carries its cannon and mines its movers and crates through TrackRegistry (forward and reversed)",
		fn = function()
			local oliver = TrackRegistry.get("olivermath")
			assertTrue(oliver.cannons ~= nil and #oliver.cannons == 1, "olivermath has one cannon")
			local reversed = TrackRegistry.getOriented("olivermath", true)
			assertTrue(reversed.reversed and #reversed.cannons == 1, "reversed cannons are built")
			local mines = TrackRegistry.get("mines")
			local movables, movers, visuals, explode = 0, 0, 0, 0
			for _, o in mines.trackObjects or {} do
				if o.kind == "movable" then
					movables += 1
				elseif o.kind == "mover" then
					movers += 1
				elseif o.kind == "visual" then
					visuals += 1
				end
				if o.explode == true then
					explode += 1
				end
			end
			assertEqual(movables, 15, "mines movable crates (network cap)")
			assertEqual(movers, 3, "mines movers (cart + two wheels)")
			assertEqual(visuals, 11, "mines visual IPO objects (signal lights, warning signs, carts/gears)")
			assertEqual(explode, 1, "mines explode objects (the cart)")
			local oc = TrackCollisionRegistry.load("olivermath")
			local mc = TrackCollisionRegistry.load("mines")
			assertTrue(oc ~= nil and #oc > 1000, "olivermath collision chunks load")
			assertTrue(mc ~= nil and #mc > 1000, "mines collision chunks load")

			local iw = ItemWorld.fromArenaSpec(oliver :: any, "NORMAL_RACE")
			assertEqual(#iw.items, 33, "olivermath normal-race item count")
			local counts: { [string]: number } = {}
			local bananaPos: { number }? = nil
			for _, it in oliver.items do
				counts[it.itemType] = (counts[it.itemType] or 0) + 1
				if it.itemType == "banana" then
					bananaPos = it.pos
				end
			end
			assertEqual(counts["banana"], 1, "olivermath banana count")
			assertEqual(counts["item"], 11, "olivermath bonus box count")
			assertEqual(counts["small-nitro"], 17, "olivermath small-nitro count")
			assertEqual(counts["big-nitro"], 4, "olivermath big-nitro count")
			assertTrue(
				bananaPos ~= nil and math.abs(bananaPos[1] - 12.63) < 0.01 and math.abs(bananaPos[3] - -59.79) < 0.01,
				"olivermath single banana at STK (12.63, -59.79)"
			)
		end,
	},
}
