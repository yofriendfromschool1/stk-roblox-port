--!strict
-- tests/MenuOverhaul.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- News posts, the race setup screen's five best times, and the Ruby skin art.

local FriendsModel = require("../src/shared/menu/FriendsModel")
local HighscoreModel = require("../src/shared/records/HighscoreModel")
local KartPreviewClip = require("../src/shared/kart/KartPreviewClip")
local KartSelectMath = require("../src/shared/menu/KartSelectMath")
local LobbyPing = require("../src/shared/net/LobbyPing")
local MenuIcons = require("../src/shared/menu/MenuIcons")
local NewsData = require("../src/shared/menu/NewsData")
local SkinIconResolver = require("../src/shared/menu/SkinIconResolver")

export type TestCase = { name: string, fn: () -> () }

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local SETTINGS = { mode = "NORMAL_RACE", track = "abyss", difficulty = "expert", karts = 4, laps = 3, reverse = false }

local function run(time: number, kart: string?, patch: { [string]: any }?): HighscoreModel.Record
	local r: { [string]: any } = table.clone(SETTINGS) :: any
	r.time = time
	r.kart = kart or "tux"
	for k, v in patch or {} do
		r[k] = v
	end
	return r :: any
end

local SKELETONS: { [string]: any } = {
	adiumy = require("../src/shared/kart/skeleton/adiumy"),
	amanda = require("../src/shared/kart/skeleton/amanda"),
	beastie = require("../src/shared/kart/skeleton/beastie"),
	emule = require("../src/shared/kart/skeleton/emule"),
	gavroche = require("../src/shared/kart/skeleton/gavroche"),
	gnu = require("../src/shared/kart/skeleton/gnu"),
	hexley = require("../src/shared/kart/skeleton/hexley"),
	kiki = require("../src/shared/kart/skeleton/kiki"),
	konqi = require("../src/shared/kart/skeleton/konqi"),
	nolok = require("../src/shared/kart/skeleton/nolok"),
	pidgin = require("../src/shared/kart/skeleton/pidgin"),
	puffy = require("../src/shared/kart/skeleton/puffy"),
	sara_the_racer = require("../src/shared/kart/skeleton/sara_the_racer"),
	sara_the_wizard = require("../src/shared/kart/skeleton/sara_the_wizard"),
	suzanne = require("../src/shared/kart/skeleton/suzanne"),
	tux = require("../src/shared/kart/skeleton/tux"),
	wilber = require("../src/shared/kart/skeleton/wilber"),
	xue = require("../src/shared/kart/skeleton/xue"),
}

local BANNED = { "http", "www.", ".com", ".net", ".org", "discord", "youtube", "twitter", "donate", "patreon", "@" }
local JARGON = { "raycast", "refactor", "commit", "navmesh", "hitbox", "api", "luau", "converter" }
local RUBY_OWN = {
	"button",
	"buttonFocus",
	"tab",
	"tabDown",
	"tabFocus",
	"checkbox",
	"checkboxChecked",
	"gaugeFill",
	"progressFill",
	"spinnerFocus",
	"selectionHalo",
	"focusHalo",
	"squareFocus",
	"listSelect",
}

local tests: { TestCase } = {
	{
		name = "news posts: real dates (dd/mm/yyyy), newest first, readable, and within Roblox's rules",
		fn = function()
			check(#NewsData.POSTS >= 10, "there is news")
			local previous = math.huge
			for _, post in NewsData.POSTS do
				check(NewsData.isValidDate(post.date), post.title .. ": bad date " .. post.date)
				local key = NewsData.sortKey(post.date)
				check(key <= previous, post.title .. ": out of order")
				previous = key
				check(#post.title > 5 and #post.title <= 60, post.title .. ": title length")
				check(#post.body > 60, post.title .. ": nothing to read")
				local text = string.lower(post.title .. " " .. post.body)
				for _, banned in BANNED do
					check(string.find(text, banned, 1, true) == nil, `{post.title}: contains "{banned}"`)
				end
				for _, word in JARGON do
					check(string.find(text, "%f[%a]" .. word .. "%f[%A]") == nil, `{post.title}: "{word}" is jargon`)
				end
			end
			check(NewsData.isValidDate("30/09/2026") and NewsData.isValidDate("29/02/2028"), "valid dates")
			for _, bad in { "31/04/2026", "29/02/2026", "1/2/2026", "2026/12/22", "12/22/2026" } do
				check(not NewsData.isValidDate(bad), bad .. " is not dd/mm/yyyy")
			end
			check(string.find(NewsData.tickerText(), "^News From OK Blog") ~= nil, "ticker heading")
		end,
	},
	{
		name = "local high scores keep the five best runs per race setup",
		fn = function()
			local profile: HighscoreModel.Profile = {}
			for _, t in { 90, 80, 100, 70, 95, 85, 200 } do
				HighscoreModel.submit(profile, run(t))
			end
			local records = { profile[HighscoreModel.key(run(1))] }
			local times = {}
			for _, e in HighscoreModel.top(records, SETTINGS) do
				table.insert(times, e.time)
			end
			check(table.concat(times, ",") == "70,80,85,90,95", table.concat(times, ","))
			check(records[1].time == 70, "the record itself is the best one")
			check(not HighscoreModel.submit(profile, run(300)), "too slow for the list")
			check(not HighscoreModel.submit(profile, run(80)), "the same run twice")
			check(HighscoreModel.submit(profile, run(80, "puffy")), "same time, other kart")
			local other = table.clone(SETTINGS)
			other.laps = 5
			check(#HighscoreModel.top(records, other) == 0, "other settings, other list")
		end,
	},
	{
		name = "merging a stored table changes nothing when it is the same, and old single records still load",
		fn = function()
			local mine: HighscoreModel.Profile = {}
			for _, t in { 90, 80, 70 } do
				HighscoreModel.submit(mine, run(t))
			end
			local merged = HighscoreModel.merge(mine, mine)
			local record = merged[HighscoreModel.key(run(1))]
			check(#HighscoreModel.entries(record) == 3, "no duplicates")
			local old = HighscoreModel.merge({ run(60) }, mine)[HighscoreModel.key(run(1))]
			check(old.time == 60 and #HighscoreModel.entries(old) == 4, "a run from another server joins")
			local junk =
				HighscoreModel.sanitize(run(50, "tux", { more = { { time = 10 }, { time = "x" }, { time = 55 } } }))
			check(junk ~= nil and #HighscoreModel.entries(junk) == 2, "an extra entry faster than the best is junk")
		end,
	},
	{
		name = "Ruby has its own art for everything it recolours and shares the grey pieces",
		fn = function()
			local function image(key: any, variant: any): string
				return SkinIconResolver.getChrome("Classic", key, variant).image
			end
			for _, key in RUBY_OWN do
				check(image(key, "Ruby") ~= image(key, "Peach"), key .. " must differ")
			end
			for _, key in { "section", "background", "spinner", "listHeader", "progressBg" } do
				check(image(key, "Ruby") == image(key, "Peach"), key .. " is shared")
			end
			check(
				SkinIconResolver.getChrome("Cartoon", "tab", "Ruby").image ~= image("tab", "Ruby"),
				"Cartoon keeps its own"
			)
			for _, key in { "TrackRandom", "Player", "NewsHeadline", "OnlineProfile", "OnlineProfileFocus" } do
				check(SkinIconResolver.getMenuIcon(key, "Classic") == (MenuIcons :: any)[key], key .. " resolves")
			end
		end,
	},
	{
		name = "every official kart loops its own selection clip, or its winning loop without one",
		fn = function()
			for id, data in SKELETONS do
				local clip = KartPreviewClip.pick(data.frames, data.tracks)
				check(clip ~= nil, id .. " stands still")
				local c = clip :: KartPreviewClip.Clip
				local first = data.frames["selection-start"]
					or data.frames["start-winning-loop"]
					or data.frames["start-winning"]
				local last = data.frames["selection-end"] or data.frames["end-winning"]
				check(c.first == first and c.last == last, `{id}: plays {c.first}-{c.last}, not {first}-{last}`)
				check(KartPreviewClip.frameAt(c, data.fps, 0) == c.first, "starts at the start")
				for t = 0, 60, 0.7 do
					local frame = KartPreviewClip.frameAt(c, data.fps, t)
					check(frame >= c.first and frame < c.last, id .. ": left the clip")
				end
			end
		end,
	},
	{
		name = "a published add-on kart without selection keys plays its winning loop; one with neither holds still",
		fn = function()
			local function track(...: number): { number }
				local out = {}
				for _, frame in { ... } do
					for _, v in { frame, 0, 0, 0, 1, 0, 0, 0 } do
						table.insert(out, v)
					end
				end
				return out
			end
			local frames = { ["selection-start"] = 100, ["selection-end"] = 200, ["start-winning"] = 50 }
			frames["end-winning"] = 90
			local old = KartPreviewClip.pick(frames, { track(0, 20, 50, 70, 90) })
			check(old ~= nil and old.first == 50 and old.last == 90, "winning loop")
			local new = KartPreviewClip.pick(frames, { track(0, 50, 90), track(100, 150, 200) })
			check(new ~= nil and new.first == 100 and new.last == 200, "selection clip")
			check(KartPreviewClip.pick({ left = 0, straight = 20, right = 40 }, { track(0, 40) }) == nil, "static")
			check(KartPreviewClip.pick({}, {}) == nil, "no data")
		end,
	},
	{
		name = "kart and track tabs: All, Standard, Add-Ons, and Favorites once there is one",
		fn = function()
			local function labels(favorites: { string }): string
				local out = {}
				for _, tab in KartSelectMath.groupTabs(favorites) do
					table.insert(out, tab.label)
				end
				return table.concat(out, ",")
			end
			check(labels({}) == "All,Standard,Add-Ons", labels({}))
			check(labels({ "tux" }) == "All,Standard,Add-Ons,Favorites", labels({ "tux" }))
			local list = {
				{ id = "tux", name = "Tux", playable = true, className = "medium" },
				{ id = "addon_x", name = "Xenia", playable = true, className = "light", addon = true },
			} :: { any }
			local function ids(group: KartSelectMath.Group, query: string?): string
				local out = {}
				for _, kart in KartSelectMath.filterKarts(list, "all", query or "", group, { "tux" }) do
					table.insert(out, kart.id)
				end
				return table.concat(out, ",")
			end
			check(ids("all") == "tux,addon_x", ids("all"))
			check(ids("standard") == "tux" and ids("addons") == "addon_x" and ids("favorites") == "tux", "groups")
			check(ids("all", " xEN ") == "addon_x", "search ignores case and spaces")
			local once = KartSelectMath.toggleFavorite({}, "tux")
			check(#once == 1 and #KartSelectMath.toggleFavorite(once, "tux") == 0 and #once == 1, "toggle")
		end,
	},
	{
		name = "friends: playing here first, then online, then by name; the list survives missing presence",
		fn = function()
			local friends = {
				{ Id = 1, Username = "zed" },
				{ Id = 2, Username = "amy" },
				{ Id = 3, Username = "bob" },
				{ Id = 4, Username = "cat" },
			}
			local online = {
				{ VisitorId = 1, IsOnline = true, PlaceId = 77, GameId = "job" },
				{ VisitorId = 3, IsOnline = true, LocationType = 0 },
				{ VisitorId = 4, IsOnline = true, PlaceId = 5, GameId = "other" },
			}
			local order = {}
			for _, f in FriendsModel.build(friends, online, 77) do
				table.insert(order, f.name .. "=" .. f.status)
			end
			check(table.concat(order, ",") == "zed=here,cat=playing,bob=online,amy=offline", table.concat(order, ","))
			check(FriendsModel.summary(FriendsModel.build(friends, {}, 77)) == "4 Roblox friends, 0 online", "summary")
			check(#FriendsModel.build({}, online, 77) == 0, "no friends")
		end,
	},
	{
		name = "lobby pings read like STK's and only real changes are sent",
		fn = function()
			check(LobbyPing.toMs(0.0071) == 7 and LobbyPing.toMs(0) == 1 and LobbyPing.toMs(99) == 9999, "ms")
			check(LobbyPing.label("Ann", 7) == "Ann (7ms)" and LobbyPing.label("Ann", nil) == "Ann", "label")
			check(LobbyPing.worthSending(nil, 50) and LobbyPing.worthSending(50, 60), "news")
			check(not LobbyPing.worthSending(50, 52) and not LobbyPing.worthSending(7, 8), "jitter")
		end,
	},
}

return tests
