--!strict
-- src/client/menu/online/NetworkLobbyScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/networking_lobby.stkgui:L13-L43 (STK 1.5): player list with a host
-- crown, Configuration (wrench) and Start race (green check) buttons. STK's free-text chat box is NOT
-- ported: player chat stays in Roblox's TextChatService so every message is filtered by the platform
-- (docs/divergences.md "No in-lobby chat"). The left panel shows the server settings and an activity log.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClientRankingState = require("../../ClientRankingState")
local OnlineGamepad = require("./OnlineGamepad")
local OnlineNet = require("./OnlineNet")
local OnlineWidgets = require("./OnlineWidgets")
local ServerConfigDialog = require("./ServerConfigDialog")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaModeTuning = require(Shared.race.modes.ArenaModeTuning)
local LiveJoinPolicy = require(Shared.net.LiveJoinPolicy)
local LobbyState = require(Shared.net.LobbyState)
local MenuIcons = require(Shared.menu.MenuIcons)
local RankingEngine = require(Shared.ranking.RankingEngine)

local NetworkLobbyScreen = {}

export type Handle = {
	show: () -> (),
	hide: () -> (),
	onSnapshot: (LobbyState.PublicLobbySnapshot) -> (),
	onMessage: (any) -> (),
}

local DIFFICULTY_LABELS: { [string]: string } = {
	novice = "Novice",
	intermediate = "Intermediate",
	expert = "Expert",
	best = "SuperTux",
}

local MODE_LABELS: { [string]: string } = {
	NORMAL_RACE = "Normal Race",
	TIME_TRIAL = "Time Trial",
	FOLLOW_THE_LEADER = "Follow the Leader",
	SOCCER = "Soccer",
	THREE_STRIKES = "3 Strikes Battle",
	FREE_FOR_ALL = "Free For All",
	CAPTURE_THE_FLAG = "Capture The Flag",
}

local ROW_HEIGHT = 38

function NetworkLobbyScreen.build(frame: Frame, ctx: OnlineWidgets.Ctx, onLeave: () -> ()): Handle
	ctx.makeBack(frame, onLeave)
	local header = ctx.makeHeader(frame, "OpenKart Lobby")

	local snap: LobbyState.PublicLobbySnapshot? = nil
	local wasHost = false
	local hostPromotedUntilSec = 0.0

	-- left panel: settings summary + activity log
	local left = OnlineWidgets.panel(
		frame,
		"SettingsPanel",
		UDim2.fromScale(0.02, OnlineWidgets.TOP),
		OnlineWidgets.bodySize(0.46)
	)
	local summaryLabels: { [string]: TextLabel } = {}
	for i, key in ipairs({ "Difficulty", "Max players", "Game mode", "AI karts", "Ranking" }) do
		summaryLabels[key] = OnlineWidgets.label(
			left,
			"Summary_" .. key,
			key .. ":",
			UDim2.fromScale(0.04, 0.02 + (i - 1) * 0.076),
			UDim2.fromScale(0.92, 0.072),
			{ maxSize = 15 }
		)
	end
	local divider = Instance.new("Frame")
	divider.Name = "Divider"
	divider.Position = UDim2.fromScale(0.04, 0.41)
	divider.Size = UDim2.fromScale(0.92, 0)
	divider.BackgroundColor3 = OnlineWidgets.DIM
	divider.BackgroundTransparency = 0.7
	divider.BorderSizePixel = 0
	divider.ZIndex = 10
	local dividerLine = Instance.new("UIStroke")
	dividerLine.Color = OnlineWidgets.DIM
	dividerLine.Transparency = 0.7
	dividerLine.Parent = divider
	divider.Parent = left

	local logScroll = Instance.new("ScrollingFrame")
	logScroll.Name = "ActivityLog"
	logScroll.Position = UDim2.fromScale(0.03, 0.43)
	logScroll.Size = UDim2.fromScale(0.94, 0.55)
	logScroll.BackgroundTransparency = 1
	logScroll.BorderSizePixel = 0
	logScroll.ScrollBarThickness = 5
	logScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	logScroll.CanvasSize = UDim2.fromScale(0, 0)
	logScroll.ZIndex = 10
	logScroll.Parent = left
	local logLayout = Instance.new("UIListLayout")
	logLayout.SortOrder = Enum.SortOrder.LayoutOrder
	logLayout.Padding = UDim.new(0, 2)
	logLayout.Parent = logScroll
	local renderedLog = 0

	-- right panel: live player list
	local right = OnlineWidgets.panel(
		frame,
		"PlayersPanel",
		UDim2.fromScale(0.50, OnlineWidgets.TOP),
		OnlineWidgets.bodySize(0.48)
	)
	local playersTitle = OnlineWidgets.label(
		right,
		"PlayersTitle",
		"Players",
		UDim2.fromScale(0.04, 0.02),
		UDim2.fromScale(0.92, 0.09),
		{ title = true, maxSize = 20 }
	)
	local playerScroll = Instance.new("ScrollingFrame")
	playerScroll.Name = "PlayerList"
	playerScroll.Position = UDim2.fromScale(0.03, 0.13)
	playerScroll.Size = UDim2.fromScale(0.94, 0.85)
	playerScroll.BackgroundTransparency = 1
	playerScroll.BorderSizePixel = 0
	playerScroll.ScrollBarThickness = 5
	playerScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	playerScroll.CanvasSize = UDim2.fromScale(0, 0)
	playerScroll.ZIndex = 10
	playerScroll.Parent = right
	local playerLayout = Instance.new("UIListLayout")
	playerLayout.SortOrder = Enum.SortOrder.LayoutOrder
	playerLayout.Padding = UDim.new(0, 3)
	playerLayout.Parent = playerScroll

	-- bottom bar: hint on the left, Configuration + Start race (host) or Ready (guest) on the right
	local hint = OnlineWidgets.label(
		frame,
		"HintLabel",
		"",
		UDim2.new(0.02, 0, 1, -54),
		UDim2.new(0.44, 0, 0, 46),
		{ color = OnlineWidgets.DIM, wrap = true, maxSize = 16 }
	)
	local configBtn = OnlineWidgets.circleButton(
		frame,
		"ConfigButton",
		MenuIcons.MainOptions,
		"Configuration",
		UDim2.new(0.47, 0, 1, -56),
		110,
		ctx,
		function() end
	)
	local startBtn = OnlineWidgets.circleButton(
		frame,
		"StartButton",
		MenuIcons.GreenCheck,
		"Start race",
		UDim2.new(0.76, 0, 1, -56),
		112,
		ctx,
		function()
			OnlineNet.fire("START_LOBBY_RACE")
		end
	)
	local readyBtn = OnlineWidgets.circleButton(
		frame,
		"ReadyButton",
		MenuIcons.GreenCheck,
		"Ready",
		UDim2.new(0.76, 0, 1, -56),
		112,
		ctx,
		function() end
	)
	-- A match is running without this player: watch it (docs/decisions.md section 35).
	local spectateBtn = OnlineWidgets.circleButton(
		frame,
		"SpectateButton",
		MenuIcons.FindServer,
		"Spectate",
		UDim2.new(0.76, 0, 1, -56),
		112,
		ctx,
		function()
			OnlineNet.fire("SPECTATE")
		end
	)
	spectateBtn.root.Visible = false

	-- Host sitting in the lobby room while a match runs (e.g. after host migration) can end the match cleanly.
	local endMatchBtn = OnlineWidgets.circleButton(
		frame,
		"EndMatchButton",
		MenuIcons.RedX,
		"End match",
		UDim2.new(0.47, 0, 1, -56),
		110,
		ctx,
		function()
			OnlineNet.fire("RETURN_TO_LOBBY")
		end
	)
	endMatchBtn.root.Visible = false

	local teamBtn = OnlineWidgets.circleButton(
		frame,
		"TeamButton",
		MenuIcons.ModeSoccer,
		"Switch team",
		UDim2.new(0.62, 0, 1, -56),
		96,
		ctx,
		function()
			OnlineNet.fire("SET_TEAM", { team = "TOGGLE" })
		end
	)
	teamBtn.root.Visible = false

	OnlineWidgets.onBackground(hint)
	for _, button in { configBtn, startBtn, readyBtn, spectateBtn, endMatchBtn, teamBtn } do
		OnlineWidgets.onBackground(button.caption)
	end

	local dialog = ServerConfigDialog.build(frame, ctx)
	ctx.trackConn(configBtn.button.Activated:Connect(function()
		local s = snap
		if s ~= nil and s.phase == "LOBBY" and s.hostUserId == OnlineNet.localUserId() then
			dialog.open({
				difficulty = s.settings.difficulty,
				raceType = s.settings.raceType,
				aiCount = s.settings.aiCount,
				maxPlayers = s.settings.maxPlayers,
				ranked = s.settings.ranked,
				hasPassword = s.settings.hasPassword,
			})
		end
	end))

	-- password gate for players waiting to be admitted (private server)
	local gate = OnlineWidgets.modal(frame, "PasswordGate", UDim2.fromScale(0.62, 0.62))
	OnlineWidgets.label(
		gate.card,
		"Title",
		"This server is private",
		UDim2.fromScale(0.05, 0.06),
		UDim2.fromScale(0.9, 0.16),
		{ align = Enum.TextXAlignment.Center, title = true, maxSize = 24 }
	)
	local gateBox = OnlineWidgets.textBox(
		gate.card,
		"GatePasswordBox",
		"Password",
		UDim2.fromScale(0.08, 0.30),
		UDim2.new(0.84, 0, 0, 42)
	)
	local gateError = OnlineWidgets.label(
		gate.card,
		"GateError",
		"",
		UDim2.fromScale(0.08, 0.50),
		UDim2.fromScale(0.84, 0.14),
		{ align = Enum.TextXAlignment.Center, color = OnlineWidgets.ERROR, maxSize = 16 }
	)
	local function submitGate()
		OnlineNet.fire("SUBMIT_PASSWORD", { password = gateBox.Text })
	end
	OnlineWidgets.circleButton(
		gate.card,
		"GateLeave",
		MenuIcons.Back,
		"Leave",
		UDim2.new(0.06, 0, 1, -66),
		70,
		ctx,
		onLeave
	)
	OnlineWidgets.circleButton(
		gate.card,
		"GateJoin",
		MenuIcons.GreenCheck,
		"Join",
		UDim2.new(0.54, 0, 1, -66),
		70,
		ctx,
		submitGate
	)
	ctx.trackConn(gateBox.FocusLost:Connect(function(enterPressed: boolean)
		if enterPressed then
			submitGate()
		end
	end))

	local function localPlayer(s: LobbyState.PublicLobbySnapshot): LobbyState.LobbyPlayer?
		local uid = OnlineNet.localUserId()
		for _, p in ipairs(s.players) do
			if p.userId == uid then
				return p
			end
		end
		return nil
	end

	local function renderPlayers(s: LobbyState.PublicLobbySnapshot)
		for _, child in ipairs(playerScroll:GetChildren()) do
			if child:IsA("Frame") then
				child:Destroy()
			end
		end
		local admitted = 0
		local localUid = OnlineNet.localUserId()
		local localIsHost = s.hostUserId == localUid
		for i, p in ipairs(s.players) do
			if p.admitted then
				admitted += 1
			end
			local row = Instance.new("Frame")
			row.Name = "Player_" .. tostring(p.userId)
			row.LayoutOrder = i
			row.Size = UDim2.new(1, -8, 0, ROW_HEIGHT)
			row.BackgroundColor3 = OnlineWidgets.WHITE
			row.BackgroundTransparency = if i % 2 == 0 then 0.9 else 0.95
			row.BorderSizePixel = 0
			row.ZIndex = 11
			row.Parent = playerScroll
			local corner = Instance.new("UICorner")
			corner.CornerRadius = UDim.new(0, 6)
			corner.Parent = row

			if p.userId == s.hostUserId then
				local crown = Instance.new("ImageLabel")
				crown.Name = "HostCrown"
				crown.AnchorPoint = Vector2.new(0, 0.5)
				crown.Position = UDim2.new(0, 6, 0.5, 0)
				crown.Size = UDim2.fromOffset(26, 26)
				crown.BackgroundTransparency = 1
				crown.Image = MenuIcons.Crown
				crown.ScaleType = Enum.ScaleType.Fit
				crown.ZIndex = 13
				crown.Parent = row
			end
			local isTeamMode = LobbyState.isTeamRaceType(s.settings.raceType)
			local hasTeamPill = isTeamMode
				and (p.team == ArenaModeTuning.TEAM_RED or p.team == ArenaModeTuning.TEAM_BLUE)
			local canKick = localIsHost and p.userId ~= localUid
			local rightPad = (if canKick then 224 else 166) + (if hasTeamPill then 60 else 0)
			local prof = ClientRankingState.getProfile(p.userId)
			local pts = p.points or (if prof ~= nil then prof.points else nil)
			local rnk = p.rank or (if prof ~= nil then prof.rank else nil)
			local nameLbl = OnlineWidgets.label(
				row,
				"Name",
				if p.userId == localUid then p.name .. " (you)" else p.name,
				UDim2.fromOffset(38, 0),
				UDim2.new(1, -rightPad, 1, 0),
				{ maxSize = 17, color = if p.admitted then OnlineWidgets.INK else OnlineWidgets.DIM }
			)
			nameLbl.TextTruncate = Enum.TextTruncate.AtEnd

			if hasTeamPill then
				local isRed = p.team == ArenaModeTuning.TEAM_RED
				local teamX = if canKick then -96 else -40
				local canSwap = p.userId == localUid and p.admitted and s.phase == "LOBBY"
				local teamPill = Instance.new("TextButton")
				teamPill.Name = "TeamPill"
				teamPill.AnchorPoint = Vector2.new(1, 0.5)
				teamPill.Position = UDim2.new(1, teamX, 0.5, 0)
				teamPill.Size = UDim2.fromOffset(52, 24)
				teamPill.BackgroundColor3 = if isRed then Color3.fromRGB(190, 48, 48) else Color3.fromRGB(48, 108, 200)
				teamPill.BackgroundTransparency = 0.1
				teamPill.BorderSizePixel = 0
				teamPill.Font = Enum.Font.GothamBold
				teamPill.TextSize = 12
				teamPill.TextColor3 = OnlineWidgets.WHITE
				teamPill.Text = if isRed then "RED" else "BLUE"
				teamPill.AutoButtonColor = canSwap
				teamPill.Active = canSwap
				teamPill.ZIndex = 13
				teamPill.Parent = row
				local tCorner = Instance.new("UICorner")
				tCorner.CornerRadius = UDim.new(0, 6)
				tCorner.Parent = teamPill
				if canSwap then
					ctx.trackConn(teamPill.Activated:Connect(function()
						OnlineNet.fire("SET_TEAM", { team = "TOGGLE" })
					end))
				end
			end

			if pts ~= nil then
				local pill = Instance.new("Frame")
				pill.Name = "RankPill"
				pill.AnchorPoint = Vector2.new(1, 0.5)
				local rankX = (if canKick then -96 else -40) - (if hasTeamPill then 58 else 0)
				pill.Position = UDim2.new(1, rankX, 0.5, 0)
				pill.Size = UDim2.fromOffset(116, 24)
				pill.BackgroundColor3 = OnlineWidgets.WHITE
				pill.BackgroundTransparency = 0.45
				pill.BorderSizePixel = 0
				pill.ZIndex = 12
				pill.Parent = row
				local pillCorner = Instance.new("UICorner")
				pillCorner.CornerRadius = UDim.new(0, 6)
				pillCorner.Parent = pill

				local rankLbl = OnlineWidgets.label(
					pill,
					"RankBadge",
					RankingEngine.formatRankBadge(rnk, pts),
					UDim2.fromOffset(4, 0),
					UDim2.new(1, -8, 1, 0),
					{
						align = Enum.TextXAlignment.Center,
						maxSize = 13,
						color = OnlineWidgets.GOLD,
					}
				)
				rankLbl.TextTruncate = Enum.TextTruncate.AtEnd
			end

			if canKick then
				local targetUid = p.userId
				local kickBtn = Instance.new("TextButton")
				kickBtn.Name = "KickBtn"
				kickBtn.AnchorPoint = Vector2.new(1, 0.5)
				kickBtn.Position = UDim2.new(1, -38, 0.5, 0)
				kickBtn.Size = UDim2.fromOffset(52, 26)
				kickBtn.BackgroundColor3 = Color3.fromRGB(165, 48, 48)
				kickBtn.BackgroundTransparency = 0.15
				kickBtn.BorderSizePixel = 0
				kickBtn.Font = Enum.Font.GothamBold
				kickBtn.TextSize = 13
				kickBtn.TextColor3 = OnlineWidgets.WHITE
				kickBtn.Text = "Kick"
				kickBtn.ZIndex = 14
				kickBtn.Parent = row
				local kCorner = Instance.new("UICorner")
				kCorner.CornerRadius = UDim.new(0, 6)
				kCorner.Parent = kickBtn
				ctx.trackConn(kickBtn.Activated:Connect(function()
					OnlineNet.fire("KICK_PLAYER", { targetUserId = targetUid })
				end))
			end

			-- status indicator: green check = ready (the host is always ready), hourglass = waiting
			local status = Instance.new("ImageLabel")
			status.Name = "Status"
			status.AnchorPoint = Vector2.new(1, 0.5)
			status.Position = UDim2.new(1, -8, 0.5, 0)
			status.Size = UDim2.fromOffset(26, 26)
			status.BackgroundTransparency = 1
			local isReady = p.admitted and (p.ready or p.userId == s.hostUserId)
			status.Image = if isReady then MenuIcons.GreenCheck else MenuIcons.Hourglass
			status.ImageTransparency = if p.admitted then 0 else 0.5
			status.ScaleType = Enum.ScaleType.Fit
			status.ZIndex = 13
			status.Parent = row
		end
		playersTitle.Text = string.format("Players (%d/%d)", admitted, s.settings.maxPlayers)
	end

	local function renderLog(s: LobbyState.PublicLobbySnapshot)
		local newest = if #s.log > 0 then s.log[#s.log].seq else 0
		if newest < renderedLog then
			-- a different server's log: start over
			for _, child in ipairs(logScroll:GetChildren()) do
				if child:IsA("TextLabel") then
					child:Destroy()
				end
			end
			renderedLog = 0
		end
		local added = false
		for _, entry in ipairs(s.log) do
			if entry.seq > renderedLog then
				local line = OnlineWidgets.label(
					logScroll,
					"Log_" .. tostring(entry.seq),
					entry.text,
					UDim2.new(),
					UDim2.new(1, -8, 0, 22),
					{ maxSize = 14, wrap = true, color = OnlineWidgets.DIM }
				)
				line.LayoutOrder = entry.seq
				renderedLog = entry.seq
				added = true
			end
		end
		-- keep the log short like STK's chat history
		local lines = {}
		for _, child in ipairs(logScroll:GetChildren()) do
			if child:IsA("TextLabel") then
				table.insert(lines, child)
			end
		end
		table.sort(lines, function(a: TextLabel, b: TextLabel)
			return a.LayoutOrder < b.LayoutOrder
		end)
		while #lines > 40 do
			lines[1]:Destroy()
			table.remove(lines, 1)
		end
		if added then
			task.defer(function()
				logScroll.CanvasPosition =
					Vector2.new(0, math.max(0, logScroll.AbsoluteCanvasSize.Y - logScroll.AbsoluteSize.Y))
			end)
		end
	end

	local function render(s: LobbyState.PublicLobbySnapshot)
		local hadPrevSnap = snap ~= nil
		snap = s
		header.Text = s.settings.serverName
		summaryLabels["Difficulty"].Text = "Difficulty: "
			.. (DIFFICULTY_LABELS[s.settings.difficulty] or s.settings.difficulty)
		summaryLabels["Max players"].Text = "Max players: " .. tostring(s.settings.maxPlayers)
		summaryLabels["Game mode"].Text = "Game mode: " .. (MODE_LABELS[s.settings.raceType] or s.settings.raceType)
		summaryLabels["AI karts"].Text = "AI karts: "
			.. (if s.settings.raceType == "TIME_TRIAL" then "-" else tostring(s.settings.aiCount))
		summaryLabels["Ranking"].Text = if s.settings.ranked then "Ranking: Ranked" else "Ranking: Unranked"
		summaryLabels["Ranking"].TextColor3 = if s.settings.ranked then OnlineWidgets.GOLD else OnlineWidgets.DIM
		renderPlayers(s)
		renderLog(s)

		local me = localPlayer(s)
		local isHost = me ~= nil and s.hostUserId == me.userId
		local promotedToHost = hadPrevSnap and isHost and not wasHost
		wasHost = isHost
		if promotedToHost then
			hostPromotedUntilSec = os.clock() + 5.0
		end
		local waitingForPassword = me ~= nil and not me.admitted and s.settings.hasPassword and s.phase == "LOBBY"
		if waitingForPassword then
			if not gate.isOpen() then
				gateError.Text = ""
				gate.show(gateBox)
			end
		elseif gate.isOpen() then
			gate.hide()
		end

		local inLobby = s.phase == "LOBBY"
		local isTeamMode = LobbyState.isTeamRaceType(s.settings.raceType)
		configBtn.root.Visible = isHost and inLobby
		configBtn.setEnabled(isHost and inLobby)
		startBtn.root.Visible = isHost and inLobby
		readyBtn.root.Visible = (not isHost) and me ~= nil and me.admitted and inLobby
		teamBtn.root.Visible = isTeamMode and inLobby and me ~= nil and me.admitted
		teamBtn.setEnabled(isTeamMode and inLobby and me ~= nil and me.admitted)
		if isTeamMode and me ~= nil then
			teamBtn.caption.Text = if me.team == ArenaModeTuning.TEAM_RED then "Red -> Blue" else "Blue -> Red"
		end
		spectateBtn.root.Visible = s.phase == "RACING" and me ~= nil and me.admitted and me.spectating ~= true
		endMatchBtn.root.Visible = isHost and s.phase == "RACING"
		endMatchBtn.setEnabled(isHost and s.phase == "RACING")
		if me ~= nil then
			readyBtn.caption.Text = if me.ready then "Not ready" else "Ready"
		end
		if not inLobby or not isHost then
			dialog.close()
		end

		-- who is the host is shown by the crown; the hint tells everyone what happens next
		local everyoneReady = true
		for _, p in ipairs(s.players) do
			if p.admitted and not p.ready and p.userId ~= s.hostUserId then
				everyoneReady = false
			end
		end
		local liveJoinEligible = (not s.settings.ranked) and LiveJoinPolicy.supportsLiveJoining(s.settings.raceType)
		local showHostNotice = isHost and os.clock() < hostPromotedUntilSec
		hint.TextColor3 = if showHostNotice
			then OnlineWidgets.ON_BACKGROUND.notice
			else OnlineWidgets.ON_BACKGROUND.plain
		if showHostNotice then
			if inLobby then
				hint.Text = if everyoneReady
					then "You are now the host! Press Start race or Configuration."
					else "You are now the host! Waiting for players to ready up..."
			elseif s.phase == "RACING" then
				hint.Text = "You are now the host! Use End match or Spectate."
			else
				hint.Text = "You are now the host!"
			end
		elseif me ~= nil and not me.admitted then
			hint.Text = if s.phase == "LOBBY"
				then "Waiting for admission..."
				else "A race is in progress. You will join the next one."
		elseif s.phase == "RACING" then
			hint.Text = if liveJoinEligible
				then "Match in progress — press Spectate to watch or Live Join!"
				else "A match is in progress. Press Spectate to watch it, or wait for the next round."
		elseif not inLobby then
			hint.Text = if me ~= nil and me.waitingInLobby == true
				then "Voting is in progress. You will join the next race."
				else "The race is being set up..."
		elseif isHost then
			hint.Text = if everyoneReady
				then "Everyone is ready. Start the race when you like!"
				else "Waiting for the other players to get ready..."
		else
			hint.Text = if me ~= nil and me.ready
				then "Ready! Waiting for the host to start the race..."
				else "Press Ready when you are set."
		end
		startBtn.setEnabled(isHost and everyoneReady)
		if promotedToHost and frame.Visible then
			if startBtn.root.Visible and everyoneReady then
				OnlineGamepad.focus(startBtn.button)
			elseif configBtn.root.Visible then
				OnlineGamepad.focus(configBtn.button)
			elseif endMatchBtn.root.Visible then
				OnlineGamepad.focus(endMatchBtn.button)
			end
		end
	end

	ctx.trackConn(readyBtn.button.Activated:Connect(function()
		local s = snap
		if s == nil then
			return
		end
		local me = localPlayer(s)
		if me ~= nil then
			OnlineNet.fire("SET_READY", { ready = not me.ready })
		end
	end))

	local unbindBack: (() -> ())? = nil
	return {
		show = function()
			if unbindBack == nil then
				unbindBack = OnlineGamepad.bindBack("OpenKartLobbyBack", function()
					if dialog.isOpen() then
						dialog.close()
					else
						onLeave()
					end
				end)
			end
			OnlineNet.fire("REQUEST_LOBBY_STATE")
			local s = snap
			if s ~= nil then
				render(s)
			end
			local target = if startBtn.root.Visible
				then startBtn.button
				elseif readyBtn.root.Visible then readyBtn.button
				elseif spectateBtn.root.Visible then spectateBtn.button
				else nil
			OnlineGamepad.focus(target)
		end,
		hide = function()
			if unbindBack ~= nil then
				unbindBack()
				unbindBack = nil
			end
			wasHost = false
			hostPromotedUntilSec = 0.0
			dialog.close()
			gate.hide()
		end,
		onSnapshot = render,
		onMessage = function(msg: any)
			if msg.type == "PASSWORD_RESULT" then
				gateError.Text = if msg.ok == true then "" else OnlineNet.reasonText(msg.reason)
			elseif msg.type == "START_RESULT" and msg.ok == false then
				hint.Text = OnlineNet.reasonText(msg.reason)
				hint.TextColor3 = OnlineWidgets.ON_BACKGROUND.error
				task.delay(3, function()
					hint.TextColor3 = OnlineWidgets.ON_BACKGROUND.plain
				end)
			end
		end,
	}
end

return NetworkLobbyScreen
