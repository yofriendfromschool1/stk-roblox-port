--!strict
-- tests/MultiModeArenas.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Add-on maps that host several arena modes (bizarre-darkness: arena, soccer and ctf in track.xml), and add-on
-- arenas in the Capture the Flag list before their Model is loaded. Eligibility follows server_lobby.cpp:L314-L358.

local AddonCatalog = require("../src/shared/addons/AddonCatalog")
local AddonCatalogFallback = require("../src/shared/addons/AddonCatalogFallback")
local AddonRegistry = require("../src/shared/addons/AddonRegistry")
local ArenaData = require("../src/shared/track/ArenaData")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local ContactWorld = require("./support/ContactWorld")
local Fixtures = require("./support/AddonArenaFixtures")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local MenuFlow = require("../src/shared/menu/MenuFlow")
local TeamAssign = require("../src/shared/race/modes/TeamAssign")
local Units = require("../src/shared/Units")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local bundled = AddonCatalog.merge(AddonCatalog.normalize(AddonCatalogFallback), nil)

local function bundledEntry(id: string): AddonCatalog.AddonEntry
	local entry = AddonCatalog.find(bundled, id)
	check(entry ~= nil, id .. " is in the bundled catalog")
	return entry :: AddonCatalog.AddonEntry
end

local function ids(list: { any }): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, item in list do
		out[item.id] = true
	end
	return out
end

local function tabIds(tab: AddonCatalog.Tab): { [string]: boolean }
	return ids(AddonCatalog.filter(bundled, tab, "", {}))
end

local function trackIds(raceType: string): { [string]: boolean }
	return ids(MenuFlow.tracksFor(raceType))
end

-- Installs (registers from the catalog alone, as AddonClient does), runs, and always uninstalls.
local function withInstalled(addons: { string }, body: () -> ())
	for _, id in addons do
		AddonRegistry.registerTrack(bundledEntry(id), 1)
	end
	local ok, err = pcall(body)
	for _, id in addons do
		AddonRegistry.unregister(id)
	end
	if not ok then
		error(err, 0)
	end
end

local function rawEntry(id: string, kind: string, modes: any): { [string]: any }
	return { id = id, type = kind, name = id, modelAssetId = "1", revision = 1, modes = modes }
end

local function newKart(pos: { x: number, y: number, z: number }, yaw: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	return KartSolver.createState(prof, { x = pos.x, y = pos.y, z = pos.z }, yaw)
end

local function contextFor(states: { [string]: KartSolver.KartState }): ArenaSession.Context
	return {
		getState = function(sid: string)
			return states[sid]
		end,
		query = ContactWorld.query,
		dt = 1 / ArenaModeTuning.TICKS_PER_SECOND,
		active = true,
		itemWorld = nil,
	}
end

local function has(events: { ArenaSession.Event }, kind: string): boolean
	for _, e in events do
		if e.kind == kind then
			return true
		end
	end
	return false
end

local function withArena(id: string, body: (ArenaData.SimArena) -> ())
	check(ArenaData.registerDynamic(id, Fixtures[id]), id .. " registers")
	local ok, err = pcall(function()
		body(ArenaData.get(id) :: ArenaData.SimArena)
	end)
	ArenaData.unregisterDynamic(id)
	if not ok then
		error(err, 0)
	end
end

-- A whole CTF match on a real add-on arena: team starts, flag bases, pick-up and a scoring capture.
local function playCtf(id: string)
	withArena(id, function(arena)
		local raw = Fixtures[id]
		check(arena.isCtf and #arena.ctfStarts == 16, id .. " has the 16 ctf-starts")
		local specs = TeamAssign.build({ "r", "b" }, 1, {})
		local teams: { [string]: number }, slots: { [string]: number } = {}, {}
		for _, e in specs do
			teams[e.id] = e.team
			slots[e.id] = e.slot
		end
		check(teams.r == RED and teams.b == BLUE)
		local sess = ArenaSession.new({
			arena = arena,
			raceType = "CAPTURE_THE_FLAG",
			difficulty = "hard",
			ids = { "r", "b" },
			humans = {},
			teams = teams,
			slots = slots,
			config = { captureLimit = 1 },
		})
		local red, blue = arena.redFlag :: ArenaData.SimPlacement, arena.blueFlag :: ArenaData.SimPlacement
		-- the bases are the scene's red-flag / blue-flag nodes (studs -> STK: z negated)
		for color, flag in { red = red, blue = blue } :: { [string]: ArenaData.SimPlacement } do
			local src = raw.flags[color].pos
			check(math.abs(flag.pos.x - src[1] / Units.STUDS_PER_METER) < 1e-4, id .. " " .. color .. " x")
			check(math.abs(flag.pos.z + src[3] / Units.STUDS_PER_METER) < 1e-4, id .. " " .. color .. " z")
		end
		local ctf = sess.ctf :: any
		check(ctf.red.base.x == red.pos.x and ctf.blue.base.z == blue.pos.z, id .. " flags sit on their bases")
		-- world.cpp:L1544-L1606: red takes ctf-start 2, blue ctf-start 1
		local redStart = ArenaSession.startPose(sess, "r")
		local blueStart = ArenaSession.startPose(sess, "b")
		check(redStart.x == arena.ctfStarts[2].pos.x and redStart.z == arena.ctfStarts[2].pos.z, id .. " red start")
		check(blueStart.x == arena.ctfStarts[1].pos.x and blueStart.z == arena.ctfStarts[1].pos.z, id .. " blue start")

		local states = { r = newKart(blue.pos, 0), b = newKart(blueStart, 0) }
		states.b.pos = { x = blue.pos.x + 40, y = blue.pos.y, z = blue.pos.z }
		local ctx = contextFor(states)
		check(has(ArenaSession.step(sess, ctx), "flag"), id .. " red takes the blue flag")
		check(ctf.blue.holder == "r")
		states.r.pos = { x = red.pos.x, y = red.pos.y, z = red.pos.z }
		local events = ArenaSession.step(sess, ctx)
		check(has(events, "capture") and has(events, "finishAll") and sess.over, id .. " capture ends the match")
		local snap = ArenaSession.snapshot(sess)
		check(snap.redScore == 1 and snap.blueScore == 0, id .. " red scored")
	end)
end

local tests: { TestCase } = {
	{
		name = "bizarre-darkness and u are listed under both Soccer and Arenas",
		fn = function()
			local arenas, soccer = tabIds("Arenas"), tabIds("Soccer")
			for _, id in { "addon_bizarre_darkness", "addon_u" } do
				check(arenas[id] and soccer[id], id .. " is under both tabs")
			end
			check(
				table.concat(AddonCatalog.modesOf(bundledEntry("addon_bizarre_darkness")), ",") == "battle,ctf,soccer"
			)
			check(table.concat(AddonCatalog.modesOf(bundledEntry("addon_u")), ",") == "battle,soccer")
			-- ctf="Y" on a soccer field: a CTF arena, so under Arenas as well, without Battle
			check(table.concat(AddonCatalog.modesOf(bundledEntry("addon_babyfball")), ",") == "ctf,soccer")
			check(arenas.addon_babyfball and soccer.addon_babyfball)
			check(arenas.addon_pipe_arena and not soccer.addon_pipe_arena)
			check(soccer.addon_tiny and not arenas.addon_tiny)
		end,
	},
	{
		name = "no add-on track or kart carries an arena mode",
		fn = function()
			local arenas, soccer = tabIds("Arenas"), tabIds("Soccer")
			for _, entry in bundled.addons do
				if entry.type == "track" or entry.type == "kart" then
					local modes = table.concat(AddonCatalog.modesOf(entry), ",")
					check(modes == "" or (modes == "egghunt" and entry.type == "track"), entry.id .. ": " .. modes)
					check(not arenas[entry.id] and not soccer[entry.id], entry.id)
				else
					check(entry.modes ~= nil and #AddonCatalog.modesOf(entry) > 0, entry.id .. " lists its modes")
				end
			end
		end,
	},
	{
		name = "catalog entries without modes keep their single mode and never gain CTF",
		fn = function()
			local arena = AddonCatalog.normalizeEntry(rawEntry("addon_a", "arena", nil)) :: AddonCatalog.AddonEntry
			local field = AddonCatalog.normalizeEntry(rawEntry("addon_s", "soccer", {})) :: AddonCatalog.AddonEntry
			check(arena.modes == nil and table.concat(AddonCatalog.modesOf(arena), ",") == "battle")
			check(field.modes == nil and table.concat(AddonCatalog.modesOf(field), ",") == "soccer")
			local track = AddonCatalog.normalizeEntry(rawEntry("addon_t", "track", { "battle", "ctf" })) :: any
			local kart = AddonCatalog.normalizeEntry(rawEntry("addon_k", "kart", { "soccer" })) :: any
			check(track.modes == nil and kart.modes == nil, "tracks and karts drop modes")
			local junk = AddonCatalog.normalizeEntry(rawEntry("addon_j", "arena", { "ctf", "egg", "battle" })) :: any
			check(table.concat(junk.modes, ",") == "battle,ctf", "known modes only, canonical order")
		end,
	},
	{
		name = "a live catalog written before modes existed keeps the bundled modes",
		fn = function()
			local bundledOne =
				AddonCatalog.normalize({ addons = { rawEntry("addon_m", "soccer", { "battle", "soccer" }) } })
			local old = AddonCatalog.normalize({ addons = { rawEntry("addon_m", "soccer", nil) } })
			local merged = AddonCatalog.merge(bundledOne, old)
			check(table.concat(AddonCatalog.modesOf(merged.addons[1]), ",") == "battle,soccer")
			local newer = AddonCatalog.normalize({ addons = { rawEntry("addon_m", "soccer", { "soccer" }) } })
			merged = AddonCatalog.merge(bundledOne, newer)
			check(table.concat(AddonCatalog.modesOf(merged.addons[1]), ",") == "soccer", "live modes win")
		end,
	},
	{
		name = "the CTF list holds the installed eligible add-on arenas before any of them is loaded",
		fn = function()
			local installed = {
				"addon_bizarre_darkness",
				"addon_pipe_arena",
				"addon_battle_at_the_tall_8",
				"addon_babyfball",
				"addon_box_of_sand",
				"addon_u",
			}
			local track: string? = nil
			for _, entry in bundled.addons do
				if entry.type == "track" then
					track = entry.id
					break
				end
			end
			check(track ~= nil)
			table.insert(installed, track :: string)
			withInstalled(installed, function()
				check(ArenaData.get("addon_pipe_arena") == nil, "not loaded: only the catalog is known")
				local ctf, ffa, soccer = trackIds("CAPTURE_THE_FLAG"), trackIds("FREE_FOR_ALL"), trackIds("SOCCER")
				for _, id in
					{ "addon_bizarre_darkness", "addon_pipe_arena", "addon_battle_at_the_tall_8", "addon_babyfball" }
				do
					check(ctf[id], id .. " hosts CTF")
				end
				check(not ctf.addon_box_of_sand and not ctf.addon_u, "no ctf flag in track.xml")
				check(not ctf.addon_metal_chaos, "eligible but not installed")
				check(not ctf[track :: string] and not ffa[track :: string] and not soccer[track :: string])
				check(ffa.addon_bizarre_darkness and ffa.addon_box_of_sand and ffa.addon_u)
				check(not ffa.addon_babyfball, "ctf without arena is not a battle arena")
				check(soccer.addon_bizarre_darkness and soccer.addon_babyfball and soccer.addon_u)
				check(not soccer.addon_pipe_arena)
				check(trackIds("THREE_STRIKES").addon_bizarre_darkness)
				local racing = trackIds("NORMAL_RACE")
				check(racing[track :: string])
				for _, id in installed do
					check(id == track or not racing[id], id .. " is not a race track")
				end
				-- built-in CTF arenas stay listed beside them
				check(ctf.temple and ctf.olivermath and not ctf.cave)
			end)
			check(not trackIds("CAPTURE_THE_FLAG").addon_pipe_arena, "uninstalled")
		end,
	},
	{
		name = "bizarre-darkness starts in Battle with spawns, items and AI, and restarts",
		fn = function()
			withInstalled({ "addon_bizarre_darkness" }, function()
				local cfg = MenuFlow.sanitizeSessionConfig({
					raceType = "FREE_FOR_ALL",
					trackId = "addon_bizarre_darkness",
					aiCount = 3,
					arena = { timeLimit = 60 },
				})
				check(cfg.trackId == "addon_bizarre_darkness" and cfg.raceType == "FREE_FOR_ALL" and cfg.aiCount == 3)
			end)
			withArena("addon_bizarre_darkness", function(arena)
				check(#arena.battleStarts == 16 and arena.navmesh ~= nil)
				for _ = 1, 2 do -- restart: a second session on the same arena behaves the same
					local sess = ArenaSession.new({
						arena = arena,
						raceType = "FREE_FOR_ALL",
						difficulty = "hard",
						ids = { "h", "ai_1", "ai_2", "ai_3" },
						humans = { "h" },
						config = { timeLimit = 1 },
						worldQuery = ContactWorld.query,
					})
					check(sess.ball == nil and sess.ffa ~= nil, "no soccer ball in Battle")
					local states: { [string]: KartSolver.KartState } = {}
					local seen: { [string]: boolean } = {}
					for _, sid in sess.ids do
						local pos, yaw = ArenaSession.startPose(sess, sid)
						local key = string.format("%.2f:%.2f", pos.x, pos.z)
						check(not seen[key], "every kart has its own start")
						seen[key] = true
						states[sid] = newKart(pos, yaw)
					end
					local ctx = contextFor(states)
					ArenaSession.addAi(sess, "ai_1")
					local drove = false
					for _ = 1, 30 do
						local input, rescue = ArenaSession.aiInput(sess, "ai_1", states.ai_1, ctx)
						check(not rescue, "the AI is on the navmesh")
						-- a target behind the start makes it open with a reversing U-turn (brake at a standstill)
						drove = drove or input.accel > 0 or input.brake
					end
					check(drove and (sess.ais.ai_1 :: any).ai.targetNode ~= nil, "the AI picks a target and drives")
					local finished = false
					for _ = 1, ArenaModeTuning.TICKS_PER_SECOND + 2 do
						if has(ArenaSession.step(sess, ctx), "finishAll") then
							finished = true
							break
						end
					end
					check(finished and sess.over, "the time limit ends the match")
				end
			end)
		end,
	},
	{
		name = "CTF places the scene's ctf items, dropped to the floor; every other mode keeps the track items",
		fn = function()
			local trackData =
				{ trackId = "addon_battle_at_the_tall_8", items = { { itemType = "item", pos = { 1, 2, 3 } } } }
			withArena("addon_battle_at_the_tall_8", function(arena)
				local expected = 0
				for _, item in arena.items do
					if item.ctfOnly then
						expected += 1
					end
				end
				check(expected == 118, "tall-8 has 118 ctf items")
				local casts = 0
				local floor = {
					raycast = function(origin: any)
						casts += 1
						return { point = { x = origin.x, y = origin.y - 0.35, z = origin.z } }
					end,
				}
				local ctf = ItemWorld.forMatch(trackData, "CAPTURE_THE_FLAG", floor)
				check(#ctf.items == expected and casts == expected, "every ctf item is placed and dropped")
				local first: ArenaData.SimItem? = nil
				for _, item in arena.items do
					if item.ctfOnly then
						first = item
						break
					end
				end
				local src = first :: ArenaData.SimItem
				check(math.abs(ctf.items[1].pos.x - src.pos.x) < 1e-4)
				check(math.abs(ctf.items[1].pos.y - (src.pos.y - 0.25)) < 1e-4, "0.1 m up, then the ray's floor")
				check(math.abs(ctf.items[1].pos.z - src.pos.z) < 1e-4)
				check(#ItemWorld.forMatch(trackData, "FREE_FOR_ALL", floor).items == 1)
				check(#ItemWorld.forMatch(trackData, "SOCCER", floor).items == 1)
			end)
			check(#ItemWorld.forMatch(trackData, "CAPTURE_THE_FLAG", nil).items == 1, "no arena data: track items")
		end,
	},
	{
		name = "CTF on pipe-arena: team starts, flag bases and a scoring capture",
		fn = function()
			playCtf("addon_pipe_arena")
		end,
	},
	{
		name = "CTF on battle-at-the-tall-8: team starts, flag bases and a scoring capture",
		fn = function()
			playCtf("addon_battle_at_the_tall_8")
		end,
	},
	{
		name = "CTF on bizarre-darkness: team starts, flag bases and a scoring capture",
		fn = function()
			playCtf("addon_bizarre_darkness")
		end,
	},
}

return tests
