--!strict
-- src/shared/menu/NewsData.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- "News From OK Blog": what changed in OpenKart, written for players. Newest first.
-- ported conceptually from src/addons/news_manager.cpp (STK 1.5 downloads its news; ours ship with the game).
-- How to add a post: put it at the top, date as dd/mm/yyyy, describe what a player will notice, no developer words and
-- no links or social handles (Roblox rules). `headline` posts also run in the main menu's news ticker.

export type Post = {
	date: string, -- dd/mm/yyyy
	title: string,
	body: string, -- blank line = new paragraph, "- " = bullet
	headline: boolean?,
}

local NewsData = {}

NewsData.HEADING = "News From OK Blog"

NewsData.POSTS = {
	{
		date = "23/12/2026",
		title = "Two new add-on maps",
		body = [[
- Hillside: a narrow dirt road that winds around a mountain, lined with palm trees.
- On an Iceberg: race over ice and snow at night, under a full moon and northern lights. Look closely at the ice and you will find a mammoth.

Install them from the Add-Ons menu.]],
	},
	{
		date = "23/12/2026",
		title = "21 add-on karts show off",
		body = [[
Point at an add-on kart while choosing one and its driver now does the little show its creator made for that screen, instead of repeating the winning dance.

This works for 21 add-on karts, among them Xochita, Kate, Liz, Carrot and Mechatux.]],
	},
	{
		date = "23/12/2026",
		title = "A tidier online lobby",
		body = [[
The room where you wait for an online race has been rebuilt after SuperTuxKart's.

- The server's settings and messages have the wide box to themselves.
- Every player's connection speed stands next to their name, with their points and whether they are ready below it.
- Configuration and Start race are large buttons right under the players.
- To talk to each other, use the normal Roblox chat.]],
	},
	{
		date = "23/12/2026",
		title = "Seven add-on maps show their real colours",
		body = [[
Some add-on maps were missing colours their creators had painted. They are back:

- Old Around the Lighthouse and Stormy Pier have their red and white lighthouses again.
- Months has red and white tyre walls, and Kart Corner has goals in team colours.
- On the Beach X, Marine Remains and The Island got their sea bed, boat and palm leaves back.]],
	},
	{
		date = "22/12/2026",
		title = "A brand new look, straight from SuperTuxKart",
		headline = true,
		body = [[
The menus have been rebuilt to look and work like the real SuperTuxKart 1.5.

- Singleplayer now goes kart first, then difficulty and game mode, then the track.
- Choosing a kart: point at a character to watch its own animation in 3D and see its stats, then click to pick it.
- Choosing a track: a clean wall of pictures, a search box, your favourites, and tabs for All, Standard and Add-Ons.
- The race setup screen shows your five best times for exactly the race you are about to start.
- The results screens sit right on top of the race, with no big boxes in the way.
- The Online menu has this news page and a new Your Profile page with your achievements, friends and the player rankings.

Prefer other colours? Options, under User Interface, has several looks, from Peach to Ruby.]],
	},
	{
		date = "22/12/2026",
		title = "Egg Hunt: no more being pulled away from an egg",
		headline = true,
		body = [[
Some eggs hide off the road, down in pits or in places where you would normally be put back on the track.

In Egg Hunt the game no longer does that. Drive wherever you like and take your time. If you get stuck, the rescue button still works, and if you fall out of the map you are still brought back.]],
	},
	{
		date = "22/12/2026",
		title = "The basketball behaves itself",
		body = [[
The basketball that chases first place could get confused when you drove around it, and would circle you for ages or jump about.

- It now flies straight at first place and either hits or gives up within five seconds.
- If you slip behind it, it carries on down the road without you.
- Bowling balls, cakes and plungers now reliably knock it out, even while it is high up in a bounce.
- Throw a cake, plunger or bowling ball backwards at a basketball that is chasing you and it will aim for the ball, even on bends.]],
	},
	{
		date = "22/12/2026",
		title = "216 add-ons, and 13 new Egg Hunt maps",
		headline = true,
		body = [[
There are now 216 community karts, tracks and arenas in the Add-Ons menu. The newest fifteen arrived today.

13 of the add-on tracks can also be played in Egg Hunt, with the eggs exactly where the map's own creator hid them.

Arenas now show up under every mode they were made for, so many more of them can be used for Capture the Flag.]],
	},
	{
		date = "22/12/2026",
		title = "Smarter computer players",
		headline = true,
		body = [[
Capture the Flag: computer players now actually play for the flag. They grab it, carry it home, chase whoever stole theirs, and find their way over bridges, rails and platforms.

Follow the Leader: they stay behind the leader properly instead of stopping, reversing or racing ahead.

They also get stuck much less often on fences and ledges.]],
	},
	{
		date = "22/12/2026",
		title = "Driving on walls and pipes",
		body = [[
Tracks with walls and pipes you can drive on now hold your kart at any speed, like in SuperTuxKart, so slowing down no longer drops you.

Karts that slide off a ledge next to a wall now fall normally instead of freezing in the air.]],
	},
	{
		date = "21/12/2026",
		title = "43 more add-ons and lots of repaired maps",
		body = [[
Three new groups of community add-ons joined the game, and many older SuperTuxKart maps that we could not load before now work.

We also repaired maps you told us about: hidden bumps, invisible walls, holes in the road and rescues that put you in the wrong place. Thank you for the reports!]],
	},
	{
		date = "19/12/2026",
		title = "Boost bars and kart sounds",
		body = [[
Three small bars now show your skid boost, nitro and zipper boost, so you can see exactly how long each one lasts.

Add-on karts play their own engine and skid sounds when their creator included them.]],
	},
	{
		date = "17/12/2026",
		title = "Play in VR",
		headline = true,
		body = [[
OpenKart now has a real VR mode, based on SuperTuxKart VR.

- Sit in the driver's seat and hold the steering wheel with your own hands.
- Read your speed and position on the dashboard, and look in the mirrors to see who is behind you.
- Everything can be adjusted in the VR settings.

This update also fixed several problems with online servers, such as what happens when the host leaves.]],
	},
	{
		date = "15/12/2026",
		title = "Rear-view mirror and a better horn",
		body = [[
Turn on the rear-view mirror in Options to watch the karts behind you while you race.

You can now honk while holding an item, and choose your own horn button.]],
	},
	{
		date = "14/12/2026",
		title = "Tutorial and local high scores",
		body = [[
New to kart racing? The tutorial from SuperTuxKart teaches you to steer, skid, use items and collect nitro. Start it from the Help menu.

The new High Scores screen keeps your own best times for every track and game mode.]],
	},
	{
		date = "13/12/2026",
		title = "Snow, rain and embers",
		body = [[
Tracks with weather now show it: falling snow, rain and glowing embers.

Every achievement can now be earned, and two more were added. You can also change how wide the camera sees, and coming back after being away in an online race works properly.]],
	},
	{
		date = "11/12/2026",
		title = "Drivers that move",
		body = [[
All 18 karts are now properly animated. Drivers turn the wheel, lean into corners, look back, cheer when they win and sulk when they lose.

The first big group of community add-ons is here too. Open Add-Ons from the main menu and install the ones you like.]],
	},
	{
		date = "09/12/2026",
		title = "Watch matches and join in",
		body = [[
Joined a server while a match is running? You can now watch any driver, and in friendly arena matches you can jump straight in.

Four soccer fields were added, with a camera that can follow the ball.]],
	},
	{
		date = "07/12/2026",
		title = "Player rankings and ghosts",
		headline = true,
		body = [[
Ranked races are here. Win against other players to earn points and climb the player rankings.

In Time Trial you can race against a ghost of your own best run, or against the fastest players in the world.]],
	},
	{
		date = "05/12/2026",
		title = "New ways to play",
		body = [[
Six new modes in one day: Soccer, Capture the Flag, 3 Strikes Battle, Free For All, Follow the Leader and Easter Egg Hunt. There is also a Grand Prix with four cups.

Playing online got its own menus, where everyone votes for the next track.]],
	},
	{
		date = "03/12/2026",
		title = "Tracks, tracks, tracks",
		body = [[
Fort Magma, Minigolf, STK Enterprise, Volcan Island, Black Forest and Hacienda joined the track list this week, right after Nessie's Pond, Ravenbridge Mansion, Snow Peak, Oliver's Math Class and Old Mine.

Watch out for cannons, moving platforms and things you can knock over!]],
	},
} :: { Post }

function NewsData.isValidDate(text: string): boolean
	local d, m, y = string.match(text, "^(%d%d)/(%d%d)/(%d%d%d%d)$")
	local day, month, year = tonumber(d), tonumber(m), tonumber(y)
	if day == nil or month == nil or year == nil or month < 1 or month > 12 or day < 1 then
		return false
	end
	local leap = (year % 4 == 0 and year % 100 ~= 0) or year % 400 == 0
	local days = { 31, if leap then 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
	return day <= days[month]
end

-- yyyymmdd as a number, to compare dates
function NewsData.sortKey(date: string): number
	local d, m, y = string.match(date, "^(%d%d)/(%d%d)/(%d%d%d%d)$")
	return (tonumber(y) or 0) * 10000 + (tonumber(m) or 0) * 100 + (tonumber(d) or 0)
end

-- The line that runs along the bottom of the main menu.
function NewsData.tickerText(): string
	local parts = { NewsData.HEADING .. ":" }
	for _, post in NewsData.POSTS do
		if post.headline == true then
			table.insert(parts, post.date .. "  " .. post.title)
		end
	end
	return table.concat(parts, "     +++     ")
end

return table.freeze(NewsData)
