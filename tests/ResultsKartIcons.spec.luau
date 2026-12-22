--!strict
-- tests/ResultsKartIcons.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Every row of the battle, soccer and capture-the-flag results shows its own kart's icon: the local player, a remote
-- player on an add-on kart, and the AI karts. The match is built in the server's order (ModeDirector.begin knows only
-- the people; the AI ids are labelled once the arena session exists).

local AddonCatalog = require("../src/shared/addons/AddonCatalog")
local AddonRegistry = require("../src/shared/addons/AddonRegistry")
local ArenaData = require("../src/shared/track/ArenaData")
local ArenaModeTuning = require("../src/shared/race/modes/ArenaModeTuning")
local ArenaSession = require("../src/shared/race/modes/ArenaSession")
local MatchResultsModel = require("../src/shared/hud/MatchResultsModel")
local ModeDirector = require("../src/shared/race/modes/ModeDirector")
local SkinIconResolver = require("../src/shared/menu/SkinIconResolver")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local RED, BLUE = ArenaModeTuning.TEAM_RED, ArenaModeTuning.TEAM_BLUE
local LOCAL_SID, REMOTE_SID = "111", "222"
local ADDON_ID = "addon_results_kart"
local KARTS: { [string]: string } = {
	[LOCAL_SID] = "nolok",
	[REMOTE_SID] = ADDON_ID,
	ai_1 = "amanda",
	ai_2 = "adiumy",
	ai_3 = "beastie",
}

local function addonEntry(): AddonCatalog.AddonEntry
	return AddonCatalog.normalizeEntry({
		id = ADDON_ID,
		type = "kart",
		name = "Results Kart",
		designer = "spec",
		license = "CC0",
		modelAssetId = "1234",
		iconAssetId = "5678",
		revision = 1,
	}) :: AddonCatalog.AddonEntry
end

local function iconOf(sid: string): string
	return SkinIconResolver.getKartIcon(KARTS[sid], "Classic")
end

local function newMatch(raceType: string, trackId: string): (ModeDirector.Director, ArenaSession.Session)
	local ids = { "ai_1", "ai_2", "ai_3", LOCAL_SID, REMOTE_SID }
	local humans = { LOCAL_SID, REMOTE_SID }
	local teams = { ai_1 = RED, ai_2 = BLUE, ai_3 = RED, [LOCAL_SID] = BLUE, [REMOTE_SID] = RED }
	local slots = { ai_1 = 1, ai_2 = 0, ai_3 = 3, [LOCAL_SID] = 2, [REMOTE_SID] = 5 }
	local d = ModeDirector.new()
	ModeDirector.begin(
		d,
		{
			raceType = raceType,
			racers = humans,
			humans = humans,
			names = { [LOCAL_SID] = "Local", [REMOTE_SID] = "Remote" },
			kartIds = { [LOCAL_SID] = KARTS[LOCAL_SID], [REMOTE_SID] = KARTS[REMOTE_SID] },
		} :: any
	)
	local session = ArenaSession.new({
		arena = ArenaData.get(trackId) :: ArenaData.SimArena,
		raceType = raceType,
		difficulty = "hard",
		ids = ids,
		humans = humans,
		teams = teams,
		slots = slots,
		config = { captureLimit = 1, goalTarget = 3 },
	})
	ModeDirector.attachArena(d, session)
	for _, sid in { "ai_1", "ai_2", "ai_3" } do
		ModeDirector.labelRacer(d, sid, KARTS[sid] .. " (AI)", KARTS[sid])
	end
	return d, session
end

local function results(d: ModeDirector.Director): MatchResultsModel.ResultsView
	return MatchResultsModel.build({
		raceType = d.raceType,
		arenaSnap = ModeDirector.snapshot(d, 0).arena,
		localSid = LOCAL_SID,
		localDisplayName = "Local",
		localKartId = KARTS[LOCAL_SID],
		trackName = "spec",
	})
end

local function checkRows(label: string, rows: { any })
	local seen = 0
	for _, row in rows do
		seen += 1
		local got = SkinIconResolver.getKartIcon(row.kartId, "Classic")
		check(got == iconOf(row.id), string.format("%s: %s shows %s, not %s", label, row.id, row.kartId, KARTS[row.id]))
	end
	check(seen == 5, string.format("%s: %d rows", label, seen))
end

local function withAddonKart(fn: () -> ())
	AddonRegistry.registerKart(addonEntry(), "medium")
	local ok, err = pcall(function()
		local distinct: { [string]: boolean } = {}
		for sid in KARTS do
			check(not distinct[iconOf(sid)], "fixture: every kart has its own icon")
			distinct[iconOf(sid)] = true
		end
		check(iconOf(REMOTE_SID) == "rbxassetid://5678", "add-on thumbnail")
		fn()
	end)
	AddonRegistry.unregister(ADDON_ID)
	if not ok then
		error(err, 0)
	end
end

local function teamRows(view: MatchResultsModel.ResultsView): { any }
	local rows: { any } = table.clone(view.redRoster) :: any
	for _, r in view.blueRoster do
		table.insert(rows, r)
	end
	return rows
end

local tests: { TestCase } = {
	{
		name = "Battle results (3-Strikes and Free For All) show every kart's own icon",
		fn = function()
			withAddonKart(function()
				for _, raceType in { "THREE_STRIKES", "FREE_FOR_ALL" } do
					local d = newMatch(raceType, "battleisland")
					checkRows(raceType, results(d).rows)
				end
			end)
		end,
	},
	{
		name = "Soccer results show every kart's own icon in both teams and the goal scorers",
		fn = function()
			withAddonKart(function()
				local d, session = newMatch("SOCCER", "icy_soccer_field")
				local world = assert(session.soccer, "a soccer match")
				for i, sid in { "ai_1", "ai_2", "ai_3", LOCAL_SID, REMOTE_SID } do
					table.insert(world.redScorers, { id = sid, correctGoal = true, time = i * 10 })
				end
				local view = results(d)
				checkRows("teams", teamRows(view))
				checkRows("goal scorers", view.goalTimeline :: any)

				-- A scorer who has left keeps their name and kart on the goal list.
				ArenaSession.removeKart(session, REMOTE_SID)
				ModeDirector.removeRacer(d, REMOTE_SID)
				local after = results(d)
				for _, g in after.goalTimeline do
					if g.id == REMOTE_SID then
						check(
							g.name == "Remote" and g.kartId == ADDON_ID,
							"departed scorer: " .. g.name .. " " .. g.kartId
						)
					end
				end
			end)
		end,
	},
	{
		name = "Capture the Flag results show every kart's own icon",
		fn = function()
			withAddonKart(function()
				local d = newMatch("CAPTURE_THE_FLAG", "olivermath")
				checkRows("ctf", teamRows(results(d)))
			end)
		end,
	},
	{
		name = "another player's add-on kart keeps its icon from the catalog after this client drops it",
		fn = function()
			SkinIconResolver.rememberAddonKartIcons({ addonEntry() })
			check(SkinIconResolver.getKartIcon(ADDON_ID, "Classic") == "rbxassetid://5678", "catalog thumbnail")
		end,
	},
}

return tests
