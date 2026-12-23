--!strict
-- src/client/menu/online/OnlineTracksScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/tracks.stkgui:L11-L47 and src/states_screens/online/tracks_screen.cpp:
-- L548-L561, L716-L760, L800-L952 (STK 1.5): track ribbon grid, laps spinner (1-20), "Drive in reverse"
-- checkbox, live vote list at the right and the "Remaining time" bar. Picking a track casts the vote
-- (voteForPlayer); changing laps or direction afterwards re-sends it.
-- OpenKart addition: the status banner explains the unanimous 5 s fast-start (docs/divergences.md).

local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local AddonClient = require("../../AddonClient")
local ClassicSkin = require("../ClassicSkin")
local OnlineGamepad = require("./OnlineGamepad")
local OnlineNet = require("./OnlineNet")
local OnlineWidgets = require("./OnlineWidgets")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CatalogData = require(Shared.menu.CatalogData)
local LobbyState = require(Shared.net.LobbyState)
local MenuFlow = require(Shared.menu.MenuFlow)
local MenuIcons = require(Shared.menu.MenuIcons)
local OnlineTrackCells = require(Shared.menu.OnlineTrackCells)
local OnlineLayoutMath = require(Shared.ui.OnlineLayoutMath)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local VoteResolver = require(Shared.net.VoteResolver)

local OnlineTracksScreen = {}

export type Handle = {
	show: () -> (),
	hide: () -> (),
	onSnapshot: (LobbyState.PublicLobbySnapshot) -> (),
	tick: () -> (),
}

local VOTE_ROW_HEIGHT = 44
local IDLE_BANNER = "If all players vote the same track, laps, and direction, the race starts in 5 seconds!"

local function trackCells(candidates: { string }): { OnlineTrackCells.Cell }
	return OnlineTrackCells.build(
		candidates,
		CatalogData.tracks,
		AddonClient.get().catalog,
		MenuFlow.RANDOM_TRACK_ID,
		MenuIcons.RandomKart
	)
end

function OnlineTracksScreen.build(frame: Frame, ctx: OnlineWidgets.Ctx, onLeave: () -> ()): Handle
	ctx.makeBack(frame, onLeave)
	ctx.makeHeader(frame, "All Tracks")

	local snap: LobbyState.PublicLobbySnapshot? = nil
	local page = 1
	local myTrack: string? = nil
	local laps = 3
	local reverse = false
	local seeded = false

	local BOTTOM_OFFSET = -70
	local left = OnlineWidgets.panel(
		frame,
		"TrackPanel",
		UDim2.fromScale(0.02, OnlineWidgets.TOP),
		UDim2.new(0.60, 0, 1 - OnlineWidgets.TOP, BOTTOM_OFFSET)
	)
	local right = OnlineWidgets.panel(
		frame,
		"VotesPanel",
		UDim2.fromScale(0.64, OnlineWidgets.TOP),
		UDim2.new(0.34, 0, 1 - OnlineWidgets.TOP, BOTTOM_OFFSET)
	)

	-- track grid with page arrows
	local gridArea = Instance.new("Frame")
	gridArea.Name = "TrackGrid"
	-- pixel-wide arrow gutters (52 px design = 47 px on a 0.9 phone scale) so the arrows never reach the cells
	gridArea.Position = UDim2.new(0, 60, 0.03, 0)
	gridArea.Size = UDim2.new(1, -120, 0.62, 0)
	gridArea.BackgroundTransparency = 1
	gridArea.ZIndex = 10
	gridArea.Parent = left
	local gridLayout = Instance.new("UIGridLayout")
	gridLayout.SortOrder = Enum.SortOrder.LayoutOrder
	gridLayout.CellPadding = UDim2.fromOffset(6, 6)
	gridLayout.Parent = gridArea

	local function cast()
		local track = myTrack
		if track ~= nil then
			OnlineNet.fire("SUBMIT_VOTE", { trackId = track, laps = laps, reverse = reverse })
		end
	end

	local firstCell: GuiObject? = nil
	local renderGrid: (force: boolean?) -> ()
	-- The server re-broadcasts the vote every 0.5 s; rebuilding identical buttons would swallow taps and
	-- drop gamepad focus, so each view only rebuilds when its content key changes.
	local lastGridKey = ""
	local lastVotesKey = ""

	local prevBtn = ClassicSkin.makeGlassButton(
		left,
		"PrevPage",
		"<",
		UDim2.new(0, 4, 0.20, 0),
		UDim2.new(0, 52, 0.30, 0),
		ctx.trackConn
	)
	local nextBtn = ClassicSkin.makeGlassButton(
		left,
		"NextPage",
		">",
		UDim2.new(1, -56, 0.20, 0),
		UDim2.new(0, 52, 0.30, 0),
		ctx.trackConn
	)
	ctx.enforceMinTarget(prevBtn)
	ctx.enforceMinTarget(nextBtn)

	local nameLbl = OnlineWidgets.label(
		left,
		"SelectedTrackName",
		"Pick a track",
		UDim2.fromScale(0.09, 0.67),
		UDim2.fromScale(0.62, 0.10),
		{ title = true, maxSize = 20 }
	)
	local pageLbl = OnlineWidgets.label(
		left,
		"PageLabel",
		"",
		UDim2.fromScale(0.73, 0.67),
		UDim2.fromScale(0.18, 0.10),
		{ align = Enum.TextXAlignment.Right, color = OnlineWidgets.DIM, maxSize = 15 }
	)

	-- laps spinner (tracks.stkgui:L23-L26) and reverse checkbox (:L31-L34)
	OnlineWidgets.label(
		left,
		"LapsCaption",
		"Number of laps",
		UDim2.fromScale(0.03, 0.80),
		UDim2.new(0.21, 0, 0, 42),
		{ maxSize = 15 }
	)
	local lapsSpinner: SkinWidgets.Spinner
	lapsSpinner = SkinWidgets.makeSpinner(
		left,
		"LapsSpinner",
		UDim2.fromScale(0.25, 0.80),
		UDim2.new(0.36, 0, 0, 42),
		false,
		ctx.trackConn,
		function(step: number)
			laps = math.clamp(laps + step, OnlineLayoutMath.LAPS_MIN, OnlineLayoutMath.LAPS_MAX)
			lapsSpinner.setText(tostring(laps))
			cast()
		end
	)
	ctx.enforceMinTarget(lapsSpinner.root)
	local reverseCheck: SkinWidgets.Checkbox
	reverseCheck = SkinWidgets.makeCheckbox(
		left,
		"ReverseCheckbox",
		UDim2.fromScale(0.65, 0.81),
		34,
		ctx.trackConn,
		function()
			reverse = not reverse
			reverseCheck.setChecked(reverse)
			cast()
		end
	)
	ctx.enforceMinTarget(reverseCheck.button)
	OnlineWidgets.label(
		left,
		"ReverseCaption",
		"Drive in reverse",
		UDim2.new(0.65, 50, 0.80, 0),
		UDim2.new(0.34, -52, 0, 42),
		{ maxSize = 15 }
	)

	-- live votes (tracks.stkgui:L38-L41 vote list)
	OnlineWidgets.label(
		right,
		"VotesTitle",
		"Votes",
		UDim2.fromScale(0.05, 0.02),
		UDim2.fromScale(0.45, 0.09),
		{ title = true, maxSize = 20 }
	)
	OnlineWidgets.label(
		right,
		"VotesCopyHint",
		"Tap to copy",
		UDim2.fromScale(0.50, 0.02),
		UDim2.fromScale(0.45, 0.09),
		{ align = Enum.TextXAlignment.Right, color = OnlineWidgets.DIM, maxSize = 13 }
	)
	local voteScroll = Instance.new("ScrollingFrame")
	voteScroll.Name = "VoteList"
	voteScroll.Position = UDim2.fromScale(0.03, 0.13)
	voteScroll.Size = UDim2.fromScale(0.94, 0.85)
	voteScroll.BackgroundTransparency = 1
	voteScroll.BorderSizePixel = 0
	voteScroll.ScrollBarThickness = 5
	voteScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	voteScroll.CanvasSize = UDim2.fromScale(0, 0)
	voteScroll.ZIndex = 10
	voteScroll.Parent = right
	local voteLayout = Instance.new("UIListLayout")
	voteLayout.SortOrder = Enum.SortOrder.LayoutOrder
	voteLayout.Padding = UDim.new(0, 3)
	voteLayout.Parent = voteScroll

	-- bottom: status banner and the countdown bar
	local banner = OnlineWidgets.label(
		frame,
		"StatusBanner",
		IDLE_BANNER,
		UDim2.new(0.02, 0, 1, -66),
		UDim2.new(0.96, 0, 0, 30),
		{ align = Enum.TextXAlignment.Center, color = OnlineWidgets.accent(), maxSize = 17, wrap = true }
	)
	OnlineWidgets.onBackground(banner)
	local timer = OnlineWidgets.timerBar(frame, "TimerBar", UDim2.new(0.02, 0, 1, -32), UDim2.new(0.96, 0, 0, 26))

	local function localVoteId(): number
		return OnlineNet.localUserId()
	end

	local function tally(s: LobbyState.PublicLobbySnapshot): { [string]: number }
		local counts: { [string]: number } = {}
		for _, vote in pairs(s.voting.votes) do
			counts[vote.trackId] = (counts[vote.trackId] or 0) + 1
		end
		return counts
	end

	local function perPage(): number
		return OnlineLayoutMath.voteGrid(ctx.deviceClass()).perPage
	end

	renderGrid = function(force: boolean?)
		local s = snap
		if s == nil then
			return
		end
		local grid = OnlineLayoutMath.voteGrid(ctx.deviceClass())
		local cells = trackCells(s.voting.candidates)
		local first, last, pageCount, clamped = OnlineLayoutMath.paginate(#cells, grid.perPage, page)
		page = clamped
		local counts = tally(s)
		local keyParts = { tostring(page), tostring(grid.perPage), myTrack or "" }
		for i = first, last do
			table.insert(keyParts, cells[i].id .. "=" .. tostring(counts[cells[i].id] or 0))
		end
		local key = table.concat(keyParts, "|")
		if force ~= true and key == lastGridKey then
			return
		end
		lastGridKey = key
		for _, child in ipairs(gridArea:GetChildren()) do
			if child:IsA("GuiObject") then
				child:Destroy()
			end
		end
		firstCell = nil
		gridLayout.CellSize = UDim2.new(1 / grid.columns, -6, 1 / grid.rows, -6)
		gridLayout.FillDirectionMaxCells = grid.columns
		pageLbl.Text = string.format("%d / %d", page, pageCount)
		for i = first, last do
			local cell = cells[i]
			local button = Instance.new("ImageButton")
			button.Name = "Track_" .. cell.id
			button.LayoutOrder = i
			button.BackgroundColor3 = OnlineWidgets.PANEL
			button.BackgroundTransparency = 0.3
			button.BorderSizePixel = 0
			button.Image = cell.image
			button.ScaleType = Enum.ScaleType.Crop
			button.ZIndex = 12
			button.Parent = gridArea
			local corner = Instance.new("UICorner")
			corner.CornerRadius = UDim.new(0, 8)
			corner.Parent = button
			local mine = myTrack == cell.id
			local stroke = Instance.new("UIStroke")
			stroke.Color = if mine then OnlineWidgets.accent() else OnlineWidgets.WHITE
			stroke.Thickness = if mine then 4 else 1.5
			stroke.Transparency = if mine then 0 else 0.6
			stroke.Parent = button
			ctx.enforceMinTarget(button)
			if firstCell == nil then
				firstCell = button
			end

			local strip = Instance.new("TextLabel")
			strip.Name = "NameStrip"
			strip.Position = UDim2.fromScale(0, 0.72)
			strip.Size = UDim2.fromScale(1, 0.28)
			strip.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
			strip.BackgroundTransparency = 0.4
			strip.BorderSizePixel = 0
			strip.Font = ClassicSkin.FONT_BODY
			strip.Text = cell.name
			strip.TextColor3 = OnlineWidgets.WHITE
			strip.TextScaled = true
			strip.ZIndex = 13
			local limit = Instance.new("UITextSizeConstraint")
			limit.MaxTextSize = 14
			limit.MinTextSize = 7
			limit.Parent = strip
			local stripCorner = Instance.new("UICorner")
			stripCorner.CornerRadius = UDim.new(0, 8)
			stripCorner.Parent = strip
			strip.Parent = button

			local n = counts[cell.id] or 0
			if n > 0 then
				local badge = Instance.new("TextLabel")
				badge.Name = "VoteCount"
				badge.AnchorPoint = Vector2.new(1, 0)
				badge.Position = UDim2.new(1, -4, 0, 4)
				badge.Size = UDim2.fromOffset(24, 24)
				badge.BackgroundColor3 = OnlineWidgets.accent()
				badge.BorderSizePixel = 0
				badge.Font = ClassicSkin.FONT_TITLE
				badge.Text = tostring(n)
				badge.TextColor3 = Color3.fromRGB(30, 20, 0)
				badge.TextScaled = true
				badge.ZIndex = 14
				local badgeCorner = Instance.new("UICorner")
				badgeCorner.CornerRadius = UDim.new(1, 0)
				badgeCorner.Parent = badge
				badge.Parent = button
			end

			ctx.trackConn(button.Activated:Connect(function()
				myTrack = cell.id
				nameLbl.Text = cell.name
				cast()
				renderGrid()
			end))
		end
		if myTrack ~= nil then
			for _, cell in ipairs(cells) do
				if cell.id == myTrack then
					nameLbl.Text = cell.name
				end
			end
		else
			nameLbl.Text = "Pick a track"
		end
	end

	ctx.trackConn(prevBtn.Activated:Connect(function()
		local s = snap
		if s == nil then
			return
		end
		local _, _, pageCount = OnlineLayoutMath.paginate(#s.voting.candidates, perPage(), page)
		page = OnlineLayoutMath.stepPage(page, -1, pageCount)
		renderGrid()
	end))
	ctx.trackConn(nextBtn.Activated:Connect(function()
		local s = snap
		if s == nil then
			return
		end
		local _, _, pageCount = OnlineLayoutMath.paginate(#s.voting.candidates, perPage(), page)
		page = OnlineLayoutMath.stepPage(page, 1, pageCount)
		renderGrid()
	end))

	local function renderVotes(s: LobbyState.PublicLobbySnapshot, force: boolean?)
		local localUid = localVoteId()
		local keyParts: { string } = { tostring(localUid) }
		for _, p in ipairs(s.players) do
			local vote = s.voting.votes[p.userId]
			table.insert(
				keyParts,
				string.format(
					"%d:%s:%s:%s:%d:%s",
					p.userId,
					tostring(p.admitted),
					p.kartId,
					if vote ~= nil then vote.trackId else "-",
					if vote ~= nil then vote.laps else 0,
					if vote ~= nil then tostring(vote.reverse) else "-"
				)
			)
		end
		local votesKey = table.concat(keyParts, "|")
		if force ~= true and votesKey == lastVotesKey then
			return
		end
		lastVotesKey = votesKey
		for _, child in ipairs(voteScroll:GetChildren()) do
			if child:IsA("GuiObject") then
				child:Destroy()
			end
		end
		local order = 0
		for _, p in ipairs(s.players) do
			if p.admitted then
				order += 1
				local vote = s.voting.votes[p.userId]
				local canCopy = (vote ~= nil) and (p.userId ~= localUid)
				local baseTransp = if order % 2 == 0 then 0.9 else 0.95
				local row = Instance.new("TextButton")
				row.Name = "Vote_" .. tostring(p.userId)
				row.LayoutOrder = order
				row.Size = UDim2.new(1, -8, 0, VOTE_ROW_HEIGHT)
				row.BackgroundColor3 = OnlineWidgets.WHITE
				row.BackgroundTransparency = baseTransp
				row.BorderSizePixel = 0
				row.Text = ""
				row.AutoButtonColor = false
				row.Active = canCopy
				row.Selectable = canCopy
				row.ZIndex = 11
				row.Parent = voteScroll
				local corner = Instance.new("UICorner")
				corner.CornerRadius = UDim.new(0, 6)
				corner.Parent = row
				local stroke = Instance.new("UIStroke")
				stroke.Color = OnlineWidgets.accent()
				stroke.Thickness = 2
				stroke.Transparency = 1
				stroke.Parent = row
				if canCopy then
					ctx.enforceMinTarget(row)
					local function setHover(hovered: boolean)
						stroke.Transparency = if hovered then 0 else 1
						row.BackgroundColor3 = if hovered then OnlineWidgets.accent() else OnlineWidgets.WHITE
						row.BackgroundTransparency = if hovered then 0.78 else baseTransp
					end
					ctx.trackConn(row.MouseEnter:Connect(function()
						setHover(true)
					end))
					ctx.trackConn(row.MouseLeave:Connect(function()
						setHover(false)
					end))
					ctx.trackConn(row.SelectionGained:Connect(function()
						setHover(true)
					end))
					ctx.trackConn(row.SelectionLost:Connect(function()
						setHover(false)
					end))
					local targetUid = p.userId
					ctx.trackConn(row.Activated:Connect(function()
						local currentSnap = snap
						if currentSnap == nil then
							return
						end
						local copied = VoteResolver.copyVote(currentSnap.voting.votes, localVoteId(), targetUid)
						if copied == nil then
							return
						end
						myTrack = copied.trackId
						laps = math.clamp(copied.laps, OnlineLayoutMath.LAPS_MIN, OnlineLayoutMath.LAPS_MAX)
						reverse = copied.reverse
						lapsSpinner.setText(tostring(laps))
						reverseCheck.setChecked(reverse)
						local idx = table.find(currentSnap.voting.candidates, copied.trackId)
						if idx ~= nil then
							page = math.ceil(idx / math.max(perPage(), 1))
						end
						cast()
						renderGrid(true)
					end))
				end

				local kart = Instance.new("ImageLabel")
				kart.Name = "KartIcon"
				kart.AnchorPoint = Vector2.new(0, 0.5)
				kart.Position = UDim2.new(0, 4, 0.5, 0)
				kart.Size = UDim2.fromOffset(30, 30)
				kart.BackgroundTransparency = 1
				kart.Image = SkinIconResolver.getKartIcon(p.kartId, ClassicSkin.getSkin())
				kart.ScaleType = Enum.ScaleType.Fit
				kart.Active = false
				kart.ZIndex = 13
				kart.Parent = row

				local who = OnlineWidgets.label(
					row,
					"Name",
					p.name,
					UDim2.fromOffset(38, 0),
					UDim2.new(1, -150, 1, 0),
					{ maxSize = 15, color = if vote ~= nil then OnlineWidgets.INK else OnlineWidgets.DIM }
				)
				who.TextTruncate = Enum.TextTruncate.AtEnd
				who.Active = false

				if vote ~= nil then
					local thumb = Instance.new("ImageLabel")
					thumb.Name = "TrackThumb"
					thumb.AnchorPoint = Vector2.new(1, 0.5)
					thumb.Position = UDim2.new(1, -62, 0.5, 0)
					thumb.Size = UDim2.fromOffset(44, 30)
					thumb.BackgroundTransparency = 1
					thumb.ScaleType = Enum.ScaleType.Crop
					thumb.Active = false
					thumb.ZIndex = 13
					thumb.Image = MenuIcons.RandomKart
					for _, cell in ipairs(trackCells({ vote.trackId })) do
						thumb.Image = cell.image
					end
					local thumbCorner = Instance.new("UICorner")
					thumbCorner.CornerRadius = UDim.new(0, 4)
					thumbCorner.Parent = thumb
					thumb.Parent = row

					local lapsLbl = OnlineWidgets.label(
						row,
						"Laps",
						tostring(vote.laps),
						UDim2.new(1, -58, 0, 0),
						UDim2.fromOffset(24, VOTE_ROW_HEIGHT),
						{ align = Enum.TextXAlignment.Center, maxSize = 15, title = true }
					)
					lapsLbl.Active = false
					local dirLbl = OnlineWidgets.label(
						row,
						"Direction",
						if vote.reverse then "Rev" else "Fwd",
						UDim2.new(1, -34, 0, 0),
						UDim2.fromOffset(30, VOTE_ROW_HEIGHT),
						{
							align = Enum.TextXAlignment.Center,
							maxSize = 12,
							color = if vote.reverse then OnlineWidgets.INK else OnlineWidgets.DIM,
						}
					)
					dirLbl.Active = false
				else
					local pendingLbl = OnlineWidgets.label(
						row,
						"Pending",
						"...",
						UDim2.new(1, -62, 0, 0),
						UDim2.fromOffset(54, VOTE_ROW_HEIGHT),
						{ align = Enum.TextXAlignment.Center, maxSize = 15, color = OnlineWidgets.DIM }
					)
					pendingLbl.Active = false
				end
			end
		end
	end

	local function updateTimer()
		local s = snap
		if s == nil then
			return
		end
		local remaining = s.voting.endsAtSec - OnlineNet.serverNow()
		timer.update(remaining, s.voting.durationSec)
		if s.voting.status == "UNANIMOUS" then
			banner.Text = string.format("Unanimous vote — starting in %d...", math.max(0, math.ceil(remaining)))
			banner.TextColor3 = OnlineWidgets.ON_BACKGROUND.good
		else
			banner.Text = IDLE_BANNER
			banner.TextColor3 = OnlineWidgets.ON_BACKGROUND.plain
		end
	end

	local heartbeat: RBXScriptConnection? = nil
	local unbindAddons: (() -> ())? = nil
	local unbindBack: (() -> ())? = nil
	return {
		show = function()
			if unbindBack == nil then
				unbindBack = OnlineGamepad.bindBack("OpenKartTracksBack", onLeave)
			end
			if heartbeat == nil then
				heartbeat = RunService.Heartbeat:Connect(updateTimer)
			end
			-- Add-on names and thumbnails arrive with the server catalog; redraw when it does.
			if unbindAddons == nil then
				unbindAddons = AddonClient.onChanged(function()
					lastVotesKey = ""
					renderGrid(true)
					local current = snap
					if current ~= nil then
						renderVotes(current)
					end
				end)
				task.spawn(AddonClient.refresh, false)
			end
			renderGrid(true)
			local s = snap
			if s ~= nil then
				renderVotes(s, true)
			end
			OnlineGamepad.focus(firstCell)
		end,
		hide = function()
			if unbindBack ~= nil then
				unbindBack()
				unbindBack = nil
			end
			if heartbeat ~= nil then
				heartbeat:Disconnect()
				heartbeat = nil
			end
			if unbindAddons ~= nil then
				unbindAddons()
				unbindAddons = nil
			end
		end,
		tick = updateTimer,
		onSnapshot = function(s: LobbyState.PublicLobbySnapshot)
			snap = s
			local voting = s.phase == "VOTING" and s.voting.active
			if not voting then
				myTrack = nil
				seeded = false
			elseif not seeded then
				seeded = true
				laps = s.settings.laps
				reverse = s.settings.reverse
				myTrack = nil
			end
			local mine = s.voting.votes[localVoteId()]
			if mine ~= nil then
				myTrack = mine.trackId
				laps = mine.laps
				reverse = mine.reverse
			end
			lapsSpinner.setText(tostring(laps))
			reverseCheck.setChecked(reverse)
			renderGrid()
			renderVotes(s)
			updateTimer()
		end,
	}
end

return OnlineTracksScreen
