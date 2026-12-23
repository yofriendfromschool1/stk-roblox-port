--!strict
-- src/client/menu/online/NetworkLobbyScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/networking_lobby.stkgui and src/states_screens/online/networking_lobby.cpp
-- (STK 1.5): the server's settings and messages in the wide box, the players with their pings in the narrow one, and
-- Configuration / Start race under the players. STK's chat line is left out: players use Roblox's own chat
-- (docs/divergences.md "No in-lobby chat"), so the wide box runs down to the bottom. Its last line says what happens next.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("../ClassicSkin")
local ClientRankingState = require("../../ClientRankingState")
local ClientSettingsState = require("../../ClientSettingsState")
local OnlineGamepad = require("./OnlineGamepad")
local OnlineNet = require("./OnlineNet")
local OnlineWidgets = require("./OnlineWidgets")
local ServerConfigDialog = require("./ServerConfigDialog")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaModeTuning = require(Shared.race.modes.ArenaModeTuning)
local LiveJoinPolicy = require(Shared.net.LiveJoinPolicy)
local LobbyPing = require(Shared.net.LobbyPing)
local LobbyState = require(Shared.net.LobbyState)
local MenuIcons = require(Shared.menu.MenuIcons)
local RankingEngine = require(Shared.ranking.RankingEngine)
local SettingsSchema = require(Shared.settings.SettingsSchema)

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

local TEAM_COLORS: { [number]: Color3 } = {
	[ArenaModeTuning.TEAM_RED] = Color3.fromRGB(170, 16, 16),
	[ArenaModeTuning.TEAM_BLUE] = Color3.fromRGB(20, 60, 170),
}

-- networking_lobby.stkgui: 96 % wide, boxes 2 : 1
local LEFT_X, LEFT_W = 0.02, 0.655
local RIGHT_X, RIGHT_W = 0.695, 0.285
local GAP_PX = 8
local COMPACT_HEIGHT = 520 -- phones
local MAX_LINES = 60
local INFO_KEYS = { "Difficulty", "Max players", "Game mode", "AI karts", "Ranking" }

function NetworkLobbyScreen.build(frame: Frame, ctx: OnlineWidgets.Ctx, onLeave: () -> ()): Handle
	ctx.makeBack(frame, onLeave)
	local header = ctx.makeHeader(frame, "OpenKart Lobby")

	local snap: LobbyState.PublicLobbySnapshot? = nil
	local wasHost = false
	local hostPromotedUntilSec = 0.0

	local left = OnlineWidgets.panel(frame, "InfoPanel", UDim2.new(), UDim2.new())
	local right = OnlineWidgets.panel(frame, "PlayersPanel", UDim2.new(), UDim2.new())
	local actions = Instance.new("Frame")
	actions.Name = "Actions"
	actions.BackgroundTransparency = 1
	actions.ZIndex = 8
	actions.Parent = frame

	local textPx = 22 -- set by relayout
	local rowPx = 60

	-- The wide box: settings packed at the top, everything that happens below them
	local infoLines: { [string]: TextLabel } = {}
	for _, key in INFO_KEYS do
		local line = OnlineWidgets.label(left, "Info_" .. key, "", UDim2.new(), UDim2.new(), { maxSize = 40 })
		infoLines[key] = line
	end
	local logScroll = Instance.new("ScrollingFrame")
	logScroll.Name = "Messages"
	logScroll.BackgroundTransparency = 1
	logScroll.BorderSizePixel = 0
	logScroll.ScrollBarThickness = 6
	logScroll.ScrollBarImageColor3 = Color3.fromRGB(90, 90, 90)
	logScroll.ScrollingDirection = Enum.ScrollingDirection.Y
	logScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	logScroll.CanvasSize = UDim2.new()
	logScroll.ZIndex = 10
	logScroll.Parent = left
	local logLayout = Instance.new("UIListLayout")
	logLayout.SortOrder = Enum.SortOrder.LayoutOrder
	logLayout.Padding = UDim.new(0, 2)
	logLayout.Parent = logScroll
	local renderedLog = 0
	local lineCount = 0
	local lines: { TextLabel } = {}

	local function clearLines()
		for _, line in lines do
			line:Destroy()
		end
		table.clear(lines)
		renderedLog = 0
	end

	local function addLine(text: string)
		lineCount += 1
		local line = Instance.new("TextLabel")
		line.Name = "Line_" .. lineCount
		line.LayoutOrder = lineCount
		line.AutomaticSize = Enum.AutomaticSize.Y
		line.Size = UDim2.new(1, -10, 0, 0)
		line.BackgroundTransparency = 1
		line.Font = ClassicSkin.FONT_BODY
		line.TextSize = textPx
		line.TextWrapped = true
		line.TextXAlignment = Enum.TextXAlignment.Left
		line.TextColor3 = OnlineWidgets.INK
		line.Text = text
		line.ZIndex = 11
		line.Parent = logScroll
		table.insert(lines, line)
		while #lines > MAX_LINES do
			local oldest = table.remove(lines, 1)
			if oldest ~= nil then
				oldest:Destroy()
			end
		end
		task.defer(function()
			logScroll.CanvasPosition =
				Vector2.new(0, math.max(0, logScroll.AbsoluteCanvasSize.Y - logScroll.AbsoluteSize.Y))
		end)
	end

	-- The narrow box: one row per player, straight from the top
	local playerScroll = SkinWidgets.makeList(right, "PlayerList", UDim2.fromOffset(9, 9), UDim2.new(1, -18, 1, -18))

	-- what happens next, at the bottom of the wide box (STK's "timeout-message")
	local hint = OnlineWidgets.label(
		left,
		"HintLabel",
		"",
		UDim2.new(),
		UDim2.new(),
		{ align = Enum.TextXAlignment.Left, maxSize = 20 }
	)
	hint.TextYAlignment = Enum.TextYAlignment.Center
	local problemUntil = 0.0

	local function showProblem(text: string)
		problemUntil = os.clock() + 4
		hint.Text = text
		hint.TextColor3 = OnlineWidgets.ERROR
	end

	-- The buttons under the players: large icons, the caption centred below
	local cells: { SkinWidgets.IconCell } = {}
	local function actionCell(name: string, iconKey: string, caption: string): SkinWidgets.IconCell
		local cell = SkinWidgets.makeIconCell(actions, name, iconKey, caption, 0.3, 20)
		cell.button.Visible = false
		OnlineWidgets.onBackground(cell.label)
		cell.label.Position = UDim2.fromScale(0.05, cell.label.Position.Y.Scale) -- neighbours must not touch
		cell.label.Size = UDim2.fromScale(0.9, cell.label.Size.Y.Scale)
		ctx.enforceMinTarget(cell.button)
		table.insert(cells, cell)
		return cell
	end
	local configBtn = actionCell("ConfigButton", "MainOptions", "Configuration")
	-- Host sitting in the lobby room while a match runs (e.g. after host migration) can end the match cleanly.
	local endMatchBtn = actionCell("EndMatchButton", "RedX", "End match")
	local teamBtn = actionCell("TeamButton", "ModeSoccer", "Switch team")
	local startBtn = actionCell("StartButton", "GreenCheck", "Start race")
	local readyBtn = actionCell("ReadyButton", "GreenCheck", "Ready")
	-- A match is running without this player: watch it (docs/decisions.md section 35).
	local spectateBtn = actionCell("SpectateButton", "FindServer", "Spectate")
	ctx.trackConn(startBtn.button.Activated:Connect(function()
		OnlineNet.fire("START_LOBBY_RACE")
	end))
	ctx.trackConn(spectateBtn.button.Activated:Connect(function()
		OnlineNet.fire("SPECTATE")
	end))
	ctx.trackConn(endMatchBtn.button.Activated:Connect(function()
		OnlineNet.fire("RETURN_TO_LOBBY")
	end))
	ctx.trackConn(teamBtn.button.Activated:Connect(function()
		OnlineNet.fire("SET_TEAM", { team = "TOGGLE" })
	end))

	local function placeActions()
		local shown = {}
		for _, cell in cells do
			if cell.button.Visible then
				table.insert(shown, cell)
			end
		end
		for i, cell in shown do
			cell.button.Position = UDim2.fromScale((i - 1) / #shown, 0)
			cell.button.Size = UDim2.fromScale(1 / #shown, 1)
		end
	end

	local function relayout()
		local height = frame.AbsoluteSize.Y / math.max(ctx.uiScale(), 0.01)
		if height <= 0 then
			return
		end
		local compact = height < COMPACT_HEIGHT
		local fontScale = SettingsSchema.getFontSizeScale(ClientSettingsState.get().ui.fontSize)
		textPx = math.floor((if compact then 15 else 22) * fontScale)
		rowPx = if compact then 46 else 60
		local bottomPx = math.clamp(height * 0.17, 92, 190)
		left.Position = UDim2.fromScale(LEFT_X, OnlineWidgets.TOP)
		left.Size = UDim2.new(LEFT_W, 0, 1 - OnlineWidgets.TOP, -6)
		right.Position = UDim2.fromScale(RIGHT_X, OnlineWidgets.TOP)
		right.Size = UDim2.new(RIGHT_W, 0, 1 - OnlineWidgets.TOP, -(bottomPx + GAP_PX + 6))
		actions.Position = UDim2.new(RIGHT_X, 0, 1, -(bottomPx + 2))
		actions.Size = UDim2.new(RIGHT_W, 0, 0, bottomPx)

		local lineHeight = math.ceil(textPx * 1.22)
		for i, key in INFO_KEYS do
			local line = infoLines[key]
			line.Position = UDim2.fromOffset(14, 10 + (i - 1) * lineHeight)
			line.Size = UDim2.new(1, -28, 0, lineHeight)
			local limit = line:FindFirstChildOfClass("UITextSizeConstraint")
			if limit ~= nil then
				limit.MaxTextSize = textPx
			end
		end
		local logTop = 10 + math.ceil(#INFO_KEYS * lineHeight + lineHeight * 0.5)
		logScroll.Position = UDim2.fromOffset(14, logTop)
		local hintPx = math.ceil(lineHeight * 1.3)
		logScroll.Size = UDim2.new(1, -22, 1, -logTop - hintPx - 16)
		hint.Position = UDim2.new(0, 14, 1, -hintPx - 10)
		hint.Size = UDim2.new(1, -28, 0, hintPx)
		for _, line in lines do
			line.TextSize = textPx
		end
	end
	ctx.trackConn(frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(relayout))
	relayout()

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

	-- name (7ms): refreshed every two seconds as in updatePlayerPings
	local nameLabels: { [number]: { label: TextLabel, name: string } } = {}
	local function refreshPings()
		for userId, entry in nameLabels do
			local player = Players:GetPlayerByUserId(userId)
			local ms = if player ~= nil then player:GetAttribute(LobbyPing.ATTRIBUTE) else nil
			entry.label.Text = LobbyPing.label(entry.name, ms)
		end
	end
	task.spawn(function()
		while true do
			task.wait(LobbyPing.INTERVAL_SEC)
			if frame.Visible then
				refreshPings()
			end
		end
	end)

	local function renderPlayers(s: LobbyState.PublicLobbySnapshot)
		SkinWidgets.clearList(playerScroll)
		table.clear(nameLabels)
		local localUid = OnlineNet.localUserId()
		local localIsHost = s.hostUserId == localUid
		local iconPx = rowPx - 12
		for i, p in ipairs(s.players) do
			local isHost = p.userId == s.hostUserId
			local canKick = localIsHost and p.userId ~= localUid
			local row = SkinWidgets.addListRow(playerScroll, i, rowPx)
			row.Name = "Player_" .. tostring(p.userId)

			-- crown = host, green check = ready, hourglass = not yet (networking_lobby.cpp:L115-L131)
			local icon = Instance.new("ImageLabel")
			icon.Name = if isHost then "HostCrown" else "Status"
			icon.AnchorPoint = Vector2.new(0, 0.5)
			icon.Position = UDim2.new(0, 5, 0.5, 0)
			icon.Size = UDim2.fromOffset(iconPx, iconPx)
			icon.BackgroundTransparency = 1
			icon.ImageTransparency = if p.admitted then 0 else 0.5
			icon.ScaleType = Enum.ScaleType.Fit
			icon.ZIndex = 13
			ClassicSkin.setMenuIcon(
				icon,
				if isHost then "Crown" elseif p.admitted and p.ready then "GreenCheck" else "Hourglass"
			)
			icon.Parent = row

			local textX = iconPx + 14
			local rightPx = if canKick then 50 else 8
			local isTeamMode = LobbyState.isTeamRaceType(s.settings.raceType)
			local teamColor = if isTeamMode and p.team ~= nil then TEAM_COLORS[p.team] else nil
			local nameLabel = OnlineWidgets.label(
				row,
				"Name",
				p.name,
				UDim2.new(0, textX, 0.06, 0),
				UDim2.new(1, -textX - rightPx, 0.5, 0),
				{ maxSize = 20, color = teamColor or OnlineWidgets.INK }
			)
			nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
			nameLabels[p.userId] = { label = nameLabel, name = p.name }

			local profile = ClientRankingState.getProfile(p.userId)
			local points = p.points or (if profile ~= nil then profile.points else nil)
			local rank = p.rank or (if profile ~= nil then profile.rank else nil)
			local details: { string } = {}
			if points ~= nil then
				table.insert(details, RankingEngine.formatRankBadge(rank, points))
			end
			if teamColor ~= nil then
				table.insert(details, if p.team == ArenaModeTuning.TEAM_RED then "Red" else "Blue")
			end
			table.insert(
				details,
				if not p.admitted
					then "Waiting to join"
					elseif p.spectating == true then "Watching"
					elseif isHost then "Host"
					elseif p.ready then "Ready"
					else "Not ready"
			)
			local detail = OnlineWidgets.label(
				row,
				"Details",
				table.concat(details, "   "),
				UDim2.new(0, textX, 0.56, 0),
				UDim2.new(1, -textX - rightPx, 0.36, 0),
				{ maxSize = 15, color = OnlineWidgets.INK }
			)
			detail.TextTruncate = Enum.TextTruncate.AtEnd

			if canKick then
				local targetUid = p.userId
				local kick = Instance.new("ImageButton")
				kick.Name = "KickBtn"
				kick.AnchorPoint = Vector2.new(1, 0.5)
				kick.Position = UDim2.new(1, -4, 0.5, 0)
				kick.Size = UDim2.fromOffset(44, 44)
				kick.BackgroundTransparency = 1
				kick.ScaleType = Enum.ScaleType.Fit
				kick.ZIndex = 14
				local cross = Instance.new("ImageLabel")
				cross.Name = "Icon"
				cross.AnchorPoint = Vector2.new(0.5, 0.5)
				cross.Position = UDim2.fromScale(0.5, 0.5)
				cross.Size = UDim2.fromOffset(28, 28)
				cross.BackgroundTransparency = 1
				cross.ScaleType = Enum.ScaleType.Fit
				cross.ZIndex = 14
				ClassicSkin.setMenuIcon(cross, "RedX")
				cross.Parent = kick
				kick.Parent = row
				ctx.trackConn(kick.Activated:Connect(function()
					OnlineNet.fire("KICK_PLAYER", { targetUserId = targetUid })
				end))
			end
		end
		refreshPings()
	end

	local function renderLog(s: LobbyState.PublicLobbySnapshot)
		local newest = if #s.log > 0 then s.log[#s.log].seq else 0
		if newest < renderedLog then
			clearLines() -- a different server's log: start over
		end
		for _, entry in ipairs(s.log) do
			if entry.seq > renderedLog then
				renderedLog = entry.seq
				addLine(entry.text)
			end
		end
	end

	local function render(s: LobbyState.PublicLobbySnapshot)
		local hadPrevSnap = snap ~= nil
		snap = s
		header.Text = s.settings.serverName
		infoLines["Difficulty"].Text = "Difficulty: "
			.. (DIFFICULTY_LABELS[s.settings.difficulty] or s.settings.difficulty)
		infoLines["Max players"].Text = "Max players: " .. tostring(s.settings.maxPlayers)
		infoLines["Game mode"].Text = "Game mode: " .. (MODE_LABELS[s.settings.raceType] or s.settings.raceType)
		infoLines["AI karts"].Text = "AI karts: "
			.. (if s.settings.raceType == "TIME_TRIAL" then "none" else tostring(s.settings.aiCount))
		infoLines["Ranking"].Text = if s.settings.ranked then "Ranking: Ranked" else "Ranking: Unranked"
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
		configBtn.button.Visible = isHost and inLobby
		configBtn.setEnabled(isHost and inLobby)
		startBtn.button.Visible = isHost and inLobby
		readyBtn.button.Visible = (not isHost) and me ~= nil and me.admitted and inLobby
		teamBtn.button.Visible = isTeamMode and inLobby and me ~= nil and me.admitted
		teamBtn.setEnabled(isTeamMode and inLobby and me ~= nil and me.admitted)
		spectateBtn.button.Visible = s.phase == "RACING" and me ~= nil and me.admitted and me.spectating ~= true
		endMatchBtn.button.Visible = isHost and s.phase == "RACING"
		endMatchBtn.setEnabled(isHost and s.phase == "RACING")
		placeActions()
		if me ~= nil then
			readyBtn.label.Text = if me.ready then "Not ready" else "Ready"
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
		local problem = if os.clock() < problemUntil then hint.Text else nil -- stays readable for a moment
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
		if problem ~= nil then
			hint.Text = problem
		end
		hint.TextColor3 = if problem ~= nil then OnlineWidgets.ERROR else OnlineWidgets.INK
		startBtn.setEnabled(isHost and everyoneReady)
		if promotedToHost and frame.Visible then
			if startBtn.button.Visible and everyoneReady then
				OnlineGamepad.focus(startBtn.button)
			elseif configBtn.button.Visible then
				OnlineGamepad.focus(configBtn.button)
			elseif endMatchBtn.button.Visible then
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
			local target = if startBtn.button.Visible
				then startBtn.button
				elseif readyBtn.button.Visible then readyBtn.button
				elseif spectateBtn.button.Visible then spectateBtn.button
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
				showProblem(OnlineNet.reasonText(msg.reason))
				task.delay(4, function()
					local s = snap
					if s ~= nil and frame.Visible then
						render(s)
					end
				end)
			end
		end,
	}
end

return NetworkLobbyScreen
