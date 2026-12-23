--!strict
-- src/client/menu/ProfilePanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/profile_{achievements,friends}.stkgui, online_profile_{achievements,friends}.cpp
-- and dialogs/player_rankings_dialog.cpp (STK 1.5): the player's achievements with goal and progress, their friends and the
-- player rankings. The friends are the player's Roblox friends, and the rankings are OpenKart's own.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AchievementViewModel = require(Shared.achievements.AchievementViewModel)
local ClassicSkin = require("./ClassicSkin")
local ClientAchievementState = require("../ClientAchievementState")
local ClientRankingState = require("../ClientRankingState")
local FriendsModel = require(Shared.menu.FriendsModel)
local RankingEngine = require(Shared.ranking.RankingEngine)
local ResponsiveMath = require(Shared.ui.ResponsiveMath)
local SkinWidgets = require("./SkinWidgets")

export type Args = {
	screen: Frame,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> (),
	makeHeader: (Instance, string) -> TextLabel,
	deviceClass: () -> ResponsiveMath.DeviceClass,
	onOk: () -> (),
}

export type Handle = {
	refresh: () -> (),
}

local ProfilePanel = {}

local TABS: { SkinWidgets.TabEntry } = {
	{ id = "achievements", label = "Achievements" },
	{ id = "friends", label = "Friends" },
	{ id = "rankings", label = "Player Rankings" },
}
local TOP_PLAYERS = 10
local FRIENDS_MAX_AGE_SEC = 60

function ProfilePanel.create(args: Args): Handle
	local screen, trackConn = args.screen, args.trackConn
	args.makeHeader(screen, "Your Profile")
	local tab = "achievements"

	local box =
		ClassicSkin.makeGlassBox(screen, "ProfileBox", UDim2.fromScale(0.02, 0.11), UDim2.new(0.96, 0, 0.89, -54), 8)
	local pages: { [string]: Frame } = {}
	for _, entry in TABS do
		local page = Instance.new("Frame")
		page.Name = "Page_" .. entry.id
		page.Position = UDim2.fromOffset(14, 10)
		page.Size = UDim2.new(1, -28, 1, -20)
		page.BackgroundTransparency = 1
		page.ZIndex = 9
		page.Parent = box
		pages[entry.id] = page
	end

	-- Achievements: icon, name and goal, progress bar with the numbers
	local summary = SkinWidgets.label(
		pages.achievements,
		"Summary",
		"",
		UDim2.fromScale(0, 0),
		UDim2.new(1, 0, 0, 28),
		20,
		Enum.TextXAlignment.Center
	)
	local achievementList =
		SkinWidgets.makeList(pages.achievements, "AchievementList", UDim2.fromOffset(0, 32), UDim2.new(1, 0, 1, -32))

	local function drawAchievements(snapshot: AchievementViewModel.Snapshot)
		local totals = AchievementViewModel.summary(snapshot)
		summary.Text = if snapshot.ready == false
			then "Loading your achievements..."
			else string.format("%d of %d achievements unlocked", totals.count, totals.total)
		SkinWidgets.clearList(achievementList)
		for index, card in AchievementViewModel.cards(snapshot, "all") do
			local row = SkinWidgets.addListRow(achievementList, index, 54)
			local icon = Instance.new("ImageLabel")
			icon.Name = "Icon"
			icon.Position = UDim2.fromOffset(8, 7)
			icon.Size = UDim2.fromOffset(40, 40)
			icon.BackgroundTransparency = 1
			icon.ScaleType = Enum.ScaleType.Fit
			icon.ImageTransparency = if card.unlocked then 0 else 0.55
			icon.ZIndex = 11
			ClassicSkin.setMenuIcon(icon, AchievementViewModel.TIER_ICON_KEY[card.tier] or "CupBronze")
			icon.Parent = row
			SkinWidgets.label(row, "Name", card.name, UDim2.fromOffset(60, 5), UDim2.new(0.62, -64, 0, 22), 19)
			local goal = SkinWidgets.label(
				row,
				"Goal",
				card.description,
				UDim2.fromOffset(60, 28),
				UDim2.new(0.62, -64, 0, 20),
				15
			)
			goal.TextTransparency = 0.2
			local bar = Instance.new("ImageLabel")
			bar.Name = "Progress"
			bar.Position = UDim2.new(0.64, 0, 0.5, -13)
			bar.Size = UDim2.new(0.35, 0, 0, 26)
			bar.BackgroundTransparency = 1
			bar.ZIndex = 11
			ClassicSkin.applyChrome(bar, "progressBg", 26)
			bar.Parent = row
			if card.fraction > 0 then
				local fill = Instance.new("ImageLabel")
				fill.Name = "Fill"
				fill.Size = UDim2.fromScale(math.clamp(card.fraction, 0.04, 1), 1)
				fill.BackgroundTransparency = 1
				fill.ZIndex = 12
				ClassicSkin.applyChrome(fill, "progressFill", 26)
				fill.Parent = bar
			end
			local numbers = SkinWidgets.label(
				bar,
				"Numbers",
				AchievementViewModel.progressText(card),
				UDim2.fromScale(0.03, 0.1),
				UDim2.fromScale(0.94, 0.8),
				15,
				Enum.TextXAlignment.Center
			)
			numbers.ZIndex = 13
		end
	end
	ClientAchievementState.onChanged(function(snapshot)
		if tab == "achievements" and screen.Visible then
			drawAchievements(snapshot)
		end
	end)

	-- Friends: picture, name, and what they are doing
	local friendNote = SkinWidgets.label(
		pages.friends,
		"FriendNote",
		"",
		UDim2.fromScale(0, 0),
		UDim2.new(1, 0, 0, 28),
		20,
		Enum.TextXAlignment.Center
	)
	local friendList =
		SkinWidgets.makeList(pages.friends, "FriendList", UDim2.fromOffset(0, 32), UDim2.new(1, 0, 1, -32))
	local friends: { FriendsModel.Friend }? = nil
	local friendsAt = 0.0
	local loadingFriends = false

	local function drawFriends()
		local list = friends
		SkinWidgets.clearList(friendList)
		if list == nil then
			friendNote.Text = if loadingFriends
				then "Loading your Roblox friends..."
				else "Your friends could not be loaded. Try again in a moment."
			return
		end
		friendNote.Text = FriendsModel.summary(list)
		for index, friend in list do
			local row = SkinWidgets.addListRow(friendList, index, 50)
			local face = Instance.new("ImageLabel")
			face.Name = "Face"
			face.Position = UDim2.fromOffset(8, 4)
			face.Size = UDim2.fromOffset(42, 42)
			face.BackgroundTransparency = 1
			face.Image = string.format("rbxthumb://type=AvatarHeadShot&id=%d&w=48&h=48", friend.userId)
			face.ZIndex = 11
			face.Parent = row
			SkinWidgets.label(row, "Name", friend.name, UDim2.new(0, 62, 0.15, 0), UDim2.new(0.55, -62, 0.7, 0), 19)
			local status = SkinWidgets.label(
				row,
				"Status",
				FriendsModel.STATUS_TEXT[friend.status],
				UDim2.fromScale(0.58, 0.15),
				UDim2.fromScale(0.4, 0.7),
				18,
				Enum.TextXAlignment.Right
			)
			if friend.status == "offline" then
				status.TextTransparency = 0.45
			end
		end
	end

	local function loadFriends()
		if loadingFriends or (friends ~= nil and os.clock() - friendsAt < FRIENDS_MAX_AGE_SEC) then
			drawFriends()
			return
		end
		loadingFriends = true
		drawFriends()
		task.spawn(function()
			local player = Players.LocalPlayer
			local ok, result = pcall(function(): { FriendsModel.Friend }
				local all: { FriendsModel.RawFriend } = {}
				local pages_ = Players:GetFriendsAsync(math.max(player.UserId, 1))
				while true do
					for _, item in pages_:GetCurrentPage() :: { any } do
						table.insert(all, item)
					end
					if pages_.IsFinished or #all >= FriendsModel.MAX_SHOWN then
						break
					end
					pages_:AdvanceToNextPageAsync()
				end
				-- who is online is a bonus: the list works without it
				local gotOnline, online = pcall(function(): any
					return (player :: any):GetFriendsOnlineAsync(200)
				end)
				return FriendsModel.build(
					all,
					if gotOnline and type(online) == "table" then online else {},
					game.PlaceId
				)
			end)
			loadingFriends = false
			if ok then
				friends, friendsAt = result, os.clock()
			end
			if tab == "friends" then
				drawFriends()
			end
		end)
	end

	-- Player rankings: the top ten, then the player's own line (player_rankings_dialog.cpp:L95-L130)
	local rankList =
		SkinWidgets.makeList(pages.rankings, "RankingList", UDim2.fromOffset(0, 0), UDim2.new(1, 0, 1, -142))
	local rankNote = SkinWidgets.label(
		pages.rankings,
		"RankingNote",
		"",
		UDim2.fromScale(0.05, 0.25),
		UDim2.fromScale(0.9, 0.12),
		20,
		Enum.TextXAlignment.Center
	)
	local own = SkinWidgets.label(
		pages.rankings,
		"OwnRank",
		"",
		UDim2.new(0, 0, 1, -136),
		UDim2.new(1, 0, 0, 32),
		22,
		Enum.TextXAlignment.Center
	)
	local loadingRanks = false
	local fetched = false

	local function drawRanks(entries: { any }, me: any)
		SkinWidgets.clearList(rankList)
		for index = 1, math.min(#entries, TOP_PLAYERS) do
			local entry = entries[index]
			local row = SkinWidgets.addListRow(rankList, index, 34)
			SkinWidgets.label(
				row,
				"Rank",
				tostring(entry.rank),
				UDim2.fromScale(0.02, 0.1),
				UDim2.fromScale(0.1, 0.8),
				18
			)
			SkinWidgets.label(
				row,
				"Name",
				entry.displayName,
				UDim2.fromScale(0.13, 0.1),
				UDim2.fromScale(0.55, 0.8),
				18
			)
			SkinWidgets.label(
				row,
				"Points",
				string.format("%d points", RankingEngine.displayPoints(entry.points)),
				UDim2.fromScale(0.68, 0.1),
				UDim2.fromScale(0.3, 0.8),
				18,
				Enum.TextXAlignment.Right
			)
		end
		rankNote.Text = if #entries > 0
			then ""
			elseif loadingRanks then "Fetching player rankings..."
			else "Nobody has finished a ranked race yet. Create a ranked server to be the first!"
		local name = if me ~= nil and me.displayName ~= nil then me.displayName else Players.LocalPlayer.Name
		own.Text = if me == nil
			then ""
			elseif me.rank ~= nil and me.rank > 0 then string.format(
				"%s: rank %d with %d points",
				name,
				me.rank,
				RankingEngine.displayPoints(me.points)
			)
			else string.format("%s: not ranked yet (%d points)", name, RankingEngine.displayPoints(me.points))
	end

	local refreshCell: SkinWidgets.IconCell
	local function loadRanks(force: boolean)
		if loadingRanks then
			return
		end
		loadingRanks = true
		refreshCell.setEnabled(false)
		if not fetched then
			drawRanks({}, ClientRankingState.getLocalProfile())
		end
		task.spawn(function()
			local response = ClientRankingState.fetchLeaderboard(force)
			loadingRanks = false
			refreshCell.setEnabled(true)
			if response ~= nil then
				fetched = true
				drawRanks(response.entries, response.localPlayer or ClientRankingState.getLocalProfile())
			elseif not fetched then
				drawRanks({}, ClientRankingState.getLocalProfile())
				rankNote.Text = "The rankings could not be loaded. Press Refresh to try again."
			end
		end)
	end
	refreshCell = SkinWidgets.makeIconCell(pages.rankings, "RankRefresh", "Restart", "Refresh", 0.28, 18)
	refreshCell.button.Position = UDim2.new(0.5, -130, 1, -96)
	refreshCell.button.Size = UDim2.fromOffset(110, 94)
	trackConn(refreshCell.button.Activated:Connect(function()
		loadRanks(true)
	end))
	local ok = SkinWidgets.makeIconCell(pages.rankings, "RankOk", "GreenCheck", "OK", 0.28, 18)
	ok.button.Position = UDim2.new(0.5, 20, 1, -96)
	ok.button.Size = UDim2.fromOffset(110, 94)
	trackConn(ok.button.Activated:Connect(args.onOk))

	local tabs: SkinWidgets.Tabs
	local function render()
		tabs.select(tab)
		for id, page in pages do
			page.Visible = id == tab
		end
		if tab == "achievements" then
			drawAchievements(ClientAchievementState.getSnapshot())
			ClientAchievementState.refresh()
		elseif tab == "friends" then
			loadFriends()
		else
			loadRanks(false)
		end
	end
	tabs = SkinWidgets.makeTabs(
		screen,
		"ProfileTabs",
		UDim2.new(0.03, 0, 1, -54),
		UDim2.new(0.94, 0, 0, 48),
		function(id)
			tab = id
			render()
		end
	)
	tabs.setEntries(TABS)
	tabs.select(tab)

	return { refresh = render }
end

return ProfilePanel
