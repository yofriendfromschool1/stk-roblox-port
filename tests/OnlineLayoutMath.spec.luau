--!strict
-- tests/OnlineLayoutMath.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local OnlineLayoutMath = require("../src/shared/ui/OnlineLayoutMath")

return {
	{
		name = "voteGrid is 5x3 on desktop, 4x2 on tablets and 3x2 on phones",
		fn = function()
			local d = OnlineLayoutMath.voteGrid("desktop")
			assert(d.columns == 5 and d.rows == 3 and d.perPage == 15, "desktop grid")
			local t = OnlineLayoutMath.voteGrid("tablet")
			assert(t.columns == 4 and t.rows == 2 and t.perPage == 8, "tablet grid")
			local p = OnlineLayoutMath.voteGrid("phone")
			assert(p.columns == 3 and p.rows == 2 and p.perPage == 6, "phone grid")
		end,
	},
	{
		name = "paginate clamps the page and reports the inclusive window",
		fn = function()
			local first, last, pages, page = OnlineLayoutMath.paginate(34, 15, 1)
			assert(first == 1 and last == 15 and pages == 3 and page == 1, "page 1")
			first, last, pages, page = OnlineLayoutMath.paginate(34, 15, 3)
			assert(first == 31 and last == 34 and pages == 3 and page == 3, "last partial page")
			first, last, pages, page = OnlineLayoutMath.paginate(34, 15, 9)
			assert(page == 3, "page clamps to the last page")
			first, last, pages, page = OnlineLayoutMath.paginate(0, 15, 1)
			assert(pages == 1 and page == 1 and last == 0 and first == 1, "empty list has one empty page")
		end,
	},
	{
		name = "stepPage wraps like STK's ribbon arrows",
		fn = function()
			assert(OnlineLayoutMath.stepPage(1, -1, 3) == 3, "left from page 1 wraps to the last")
			assert(OnlineLayoutMath.stepPage(3, 1, 3) == 1, "right from the last wraps to 1")
			assert(OnlineLayoutMath.stepPage(2, 1, 3) == 3, "plain step")
			assert(OnlineLayoutMath.stepPage(1, 1, 1) == 1, "single page stays")
		end,
	},
	{
		name = "server columns keep STK weights plus Ranked column on desktop and phone and sum to the width",
		fn = function()
			local cols = OnlineLayoutMath.serverColumns("desktop")
			local ids = {}
			for _, col in cols do
				table.insert(ids, col.id)
			end
			assert(table.concat(ids, ",") == "name,mode,players,difficulty,owner,ranked", "desktop columns")
			assert(cols[1].weight == 6 and cols[2].weight == 3 and cols[3].weight == 2, "desktop weights")
			assert(cols[1].label == "Name" and cols[2].label == "Game mode" and cols[5].label == "Owner", "labels")
			assert(OnlineLayoutMath.matchesSearch("Friday Race", "Bob", " race "), "search by name")
			assert(OnlineLayoutMath.matchesSearch("Friday Race", "Bob", "BOB"), "search by owner")
			assert(not OnlineLayoutMath.matchesSearch("Friday Race", "Bob", "tux"), "no match")
			local widths = OnlineLayoutMath.columnWidths(cols, 1500)
			local sum = 0
			for _, w in widths do
				sum += w
			end
			assert(math.abs(sum - 1500) < 1e-6, "widths sum to the total")
			local phone = OnlineLayoutMath.serverColumns("phone")
			assert(
				#phone == 5 and phone[5].id == "ranked" and phone[1].weight > phone[2].weight,
				"phone keeps all but the owner, name widest"
			)
		end,
	},
	{
		name = "max players range follows the Roblox server size and AI range follows max players",
		fn = function()
			local lo, hi = OnlineLayoutMath.maxPlayersRange(12)
			assert(lo == 2 and hi == 12, "capped to the Roblox server size")
			local _, hiBig = OnlineLayoutMath.maxPlayersRange(100)
			assert(hiBig == 20, "capped to the lobby hard cap")
			local _, hiTiny = OnlineLayoutMath.maxPlayersRange(1)
			assert(hiTiny == 2, "never below the minimum")
			assert(OnlineLayoutMath.defaultMaxPlayers(12) == 8, "default is 8")
			assert(OnlineLayoutMath.defaultMaxPlayers(4) == 4, "default clamps to a small server")
			assert(OnlineLayoutMath.clampMaxPlayers(0, 12) == 2, "below min")
			assert(OnlineLayoutMath.clampMaxPlayers(30, 12) == 12, "above max")
			local aiLo, aiHi = OnlineLayoutMath.aiRange(8)
			assert(aiLo == 0 and aiHi == 6, "AI range is 0..maxPlayers-2")
			local _, aiHi2 = OnlineLayoutMath.aiRange(20)
			assert(aiHi2 == 11, "AI cap")
			local _, aiHi3 = OnlineLayoutMath.aiRange(2)
			assert(aiHi3 == 0, "two players leave no AI slots")
		end,
	},
	{
		name = "server name and password validation follow create_server_screen.cpp",
		fn = function()
			assert(OnlineLayoutMath.defaultServerName("Alice") == "Alice's Server", "default name")
			assert(#OnlineLayoutMath.defaultServerName(string.rep("x", 40)) == 30, "default name clipped")
			assert(OnlineLayoutMath.validateServerName("Abc") == false, "3 characters rejected")
			assert(OnlineLayoutMath.validateServerName("Abcd") == true, "4 characters accepted")
			assert(OnlineLayoutMath.validateServerName(string.rep("a", 31)) == false, "31 characters rejected")
			assert(OnlineLayoutMath.validateServerName("   ab   ") == false, "padding is trimmed before counting")
			assert(OnlineLayoutMath.validatePassword("") == true, "empty password is a public server")
			assert(OnlineLayoutMath.validatePassword("abc_123") == true, "alphanumeric and underscore")
			assert(OnlineLayoutMath.validatePassword("bad pass") == false, "spaces rejected")
			assert(OnlineLayoutMath.validatePassword("bad-pass") == false, "dash rejected")
			assert(OnlineLayoutMath.validatePassword(string.rep("a", 256)) == false, "over 255 rejected")
		end,
	},
	{
		name = "the private-server checkbox is an exclusive filter",
		fn = function()
			local servers = {
				{ name = "A", locked = false },
				{ name = "B", locked = true },
				{ name = "C", locked = false },
			}
			local function isPrivate(s: { name: string, locked: boolean }): boolean
				return s.locked
			end
			local publicOnly = OnlineLayoutMath.filterServers(servers, false, isPrivate)
			assert(#publicOnly == 2 and publicOnly[1].name == "A" and publicOnly[2].name == "C", "public only")
			local privateOnly = OnlineLayoutMath.filterServers(servers, true, isPrivate)
			assert(#privateOnly == 1 and privateOnly[1].name == "B", "private only")
		end,
	},
	{
		name = "the Battle button lights for every battle variant and the spinner wraps through them",
		fn = function()
			assert(OnlineLayoutMath.modeRibbonId("NORMAL_RACE") == "NORMAL_RACE", "race keeps its button")
			assert(OnlineLayoutMath.modeRibbonId("SOCCER") == "SOCCER", "soccer has its own button")
			for _, mode in OnlineLayoutMath.BATTLE_MODES do
				assert(OnlineLayoutMath.isBattleType(mode.id), mode.id .. " is a battle variant")
				assert(OnlineLayoutMath.modeRibbonId(mode.id) == "BATTLE", mode.id .. " lights Battle")
			end
			assert(
				not OnlineLayoutMath.isBattleType("SOCCER") and not OnlineLayoutMath.isBattleType("TIME_TRIAL"),
				"non-battle"
			)
			-- create_server_screen.cpp:L234-L245: Free-For-All then Capture The Flag (3 Strikes follows)
			assert(OnlineLayoutMath.BATTLE_MODES[1].id == "FREE_FOR_ALL", "first variant")
			assert(OnlineLayoutMath.BATTLE_MODES[2].id == "CAPTURE_THE_FLAG", "second variant")
			assert(OnlineLayoutMath.battleIndex("CAPTURE_THE_FLAG") == 2, "index of CTF")
			assert(OnlineLayoutMath.battleIndex("NORMAL_RACE") == 1, "non-battle defaults to the first")
			assert(OnlineLayoutMath.stepBattleIndex(1, -1) == #OnlineLayoutMath.BATTLE_MODES, "wraps backwards")
			assert(OnlineLayoutMath.stepBattleIndex(#OnlineLayoutMath.BATTLE_MODES, 1) == 1, "wraps forwards")
		end,
	},
}
