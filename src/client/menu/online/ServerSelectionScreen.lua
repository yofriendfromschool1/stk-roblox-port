--!strict
-- src/client/menu/online/ServerSelectionScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/server_selection.stkgui:L3-L26 and
-- src/states_screens/online/server_selection.cpp:L132-L142, L524-L528 (STK 1.5):
-- table Name | Game mode | Players | Difficulty, reload button, "Show private server(s)" checkbox.
-- Joining a passworded server asks for the password first (server_selection.cpp: password dialog).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("../ClassicSkin")
local OnlineGamepad = require("./OnlineGamepad")
local OnlineNet = require("./OnlineNet")
local OnlineWidgets = require("./OnlineWidgets")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MenuIcons = require(Shared.menu.MenuIcons)
local OnlineLayoutMath = require(Shared.ui.OnlineLayoutMath)

local ServerSelectionScreen = {}

type ServerEntry = {
	lobbyId: string,
	serverName: string,
	trackId: string,
	difficulty: string,
	raceType: string,
	maxPlayers: number,
	aiCount: number,
	hasPassword: boolean,
	ranked: boolean?,
	isRanked: boolean?,
	matchStatus: string?, -- "LOBBY" | "IN_RACE" | "IN_MATCH"
	hostName: string,
	playerCount: number,
}

export type Handle = {
	show: () -> (),
	hide: () -> (),
	onMessage: (any) -> (),
	refreshLayout: () -> (),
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

function ServerSelectionScreen.build(frame: Frame, ctx: OnlineWidgets.Ctx, onBack: () -> ()): Handle
	ctx.makeBack(frame, onBack)
	local header = ctx.makeHeader(frame, "Server Selection")
	-- leave the strip right of the title to the reload button (top-right, like server_selection.stkgui)
	header.Size = UDim2.fromScale(0.58, 0.08)

	local servers: { ServerEntry } = {}
	local showPrivate = false
	local pending: ServerEntry? = nil

	local statusLbl = OnlineWidgets.label(
		frame,
		"StatusLabel",
		"",
		UDim2.new(0.30, 0, 1, -54),
		UDim2.new(0.46, 0, 0, 46),
		{ align = Enum.TextXAlignment.Center, color = OnlineWidgets.DIM, wrap = true, maxSize = 16 }
	)

	-- A failed join keeps its message through the automatic list refresh that follows it.
	local stickyError: string? = nil

	local function setStatus(text: string, isError: boolean?)
		statusLbl.Text = text
		statusLbl.TextColor3 = if isError == true then OnlineWidgets.ERROR else OnlineWidgets.DIM
	end

	local joinBtn: TextButton
	local joinEnabled = false
	local selectedEntry: ServerEntry? = nil

	local function setJoinEnabled(enabled: boolean)
		joinEnabled = enabled
		joinBtn.Active = enabled
		joinBtn.Selectable = enabled
		joinBtn.BackgroundTransparency = if enabled then 0.1 else 0.55
		joinBtn.TextTransparency = if enabled then 0 else 0.5
	end

	local serverTable = OnlineWidgets.table(
		frame,
		"ServerTable",
		UDim2.fromScale(0.02, OnlineWidgets.TOP),
		OnlineWidgets.bodySize(0.96),
		ctx,
		MenuIcons.Lock,
		function(id: string)
			selectedEntry = nil
			for _, entry in ipairs(servers) do
				if entry.lobbyId == id then
					selectedEntry = entry
				end
			end
			setJoinEnabled(selectedEntry ~= nil)
			ClassicSkin.setButtonText(joinBtn, "Join")
		end
	)

	local function rebuildRows()
		serverTable.setColumns(OnlineLayoutMath.serverColumns(ctx.deviceClass()))
		local visible = OnlineLayoutMath.filterServers(servers, showPrivate, function(entry: ServerEntry): boolean
			return entry.hasPassword
		end)
		local rows: { OnlineWidgets.Row } = {}
		for _, entry in ipairs(visible) do
			local isRanked = (entry.isRanked == true or entry.ranked == true)
				and not entry.hasPassword
				and (entry.raceType == "NORMAL_RACE" or entry.raceType == "TIME_TRIAL")
			-- A running match can be watched (and, on unranked arena servers, joined) from the list.
			local statusLabel = if entry.matchStatus == "IN_RACE"
				then "In Race"
				elseif entry.matchStatus == "IN_MATCH" then "In Match"
				else nil
			local cellColors: { [number]: Color3 } = {
				[3] = if isRanked then Color3.fromRGB(255, 215, 90) else OnlineWidgets.DIM,
			}
			if statusLabel ~= nil then
				cellColors[4] = Color3.fromRGB(255, 170, 70)
			end
			table.insert(rows, {
				id = entry.lobbyId,
				cells = {
					if statusLabel ~= nil then statusLabel .. " - " .. entry.serverName else entry.serverName,
					MODE_LABELS[entry.raceType] or entry.raceType,
					if isRanked then "Ranked" else "Unranked",
					string.format("%d/%d", entry.playerCount, entry.maxPlayers),
					DIFFICULTY_LABELS[entry.difficulty] or entry.difficulty,
				},
				locked = entry.hasPassword,
				dim = entry.playerCount >= entry.maxPlayers,
				cellColors = cellColors,
				cellBold = {
					[3] = isRanked,
				},
			})
		end
		serverTable.setRows(rows)
		serverTable.setEmptyText(
			if showPrivate then "No private servers found." else "No servers found. Press refresh or create your own!"
		)
		local selId = serverTable.getSelected()
		selectedEntry = nil
		for _, entry in ipairs(visible) do
			if entry.lobbyId == selId then
				selectedEntry = entry
			end
		end
		setJoinEnabled(selectedEntry ~= nil)
	end

	local function requestList()
		stickyError = nil
		setStatus("Refreshing...")
		OnlineNet.fire("LIST_RESERVED_SERVERS")
	end

	-- reload button (server_selection.stkgui:L7, restart.png) in the top-right corner of the header row
	local refresh = OnlineWidgets.circleButton(
		frame,
		"RefreshButton",
		MenuIcons.Restart,
		"",
		UDim2.new(0.76, 0, 0, 4),
		0,
		ctx,
		requestList
	)
	refresh.caption.Visible = false
	refresh.root.Size = UDim2.fromOffset(OnlineWidgets.CIRCLE_PX, OnlineWidgets.CIRCLE_PX)

	-- bottom-left "Show private server(s)" checkbox (server_selection.stkgui:L19-L22)
	local privateCheck: SkinWidgets.Checkbox
	privateCheck = SkinWidgets.makeCheckbox(
		frame,
		"PrivateCheckbox",
		UDim2.new(0.02, 0, 1, -50),
		34,
		ctx.trackConn,
		function()
			showPrivate = not showPrivate
			privateCheck.setChecked(showPrivate)
			rebuildRows()
		end
	)
	ctx.enforceMinTarget(privateCheck.button)
	OnlineWidgets.label(
		frame,
		"PrivateLabel",
		"Show private server(s)",
		UDim2.new(0.02, 42, 1, -54),
		UDim2.new(0.24, 0, 0, 46),
		{ maxSize = 17 }
	)

	joinBtn = ClassicSkin.makeGlassButton(
		frame,
		"JoinButton",
		"Join",
		UDim2.new(0.78, 0, 1, -54),
		UDim2.new(0.20, 0, 0, 46),
		ctx.trackConn
	)
	ctx.enforceMinTarget(joinBtn)
	setJoinEnabled(false)

	-- password prompt (shown when joining a private server)
	local modal = OnlineWidgets.modal(frame, "PasswordModal", UDim2.fromScale(0.62, 0.62))
	OnlineWidgets.label(
		modal.card,
		"Title",
		"This server is private",
		UDim2.fromScale(0.05, 0.06),
		UDim2.fromScale(0.9, 0.16),
		{ align = Enum.TextXAlignment.Center, title = true, maxSize = 24 }
	)
	local pwBox = OnlineWidgets.textBox(
		modal.card,
		"PasswordBox",
		"Password",
		UDim2.fromScale(0.08, 0.30),
		UDim2.new(0.84, 0, 0, 42)
	)
	local pwError = OnlineWidgets.label(
		modal.card,
		"PasswordError",
		"",
		UDim2.fromScale(0.08, 0.50),
		UDim2.fromScale(0.84, 0.14),
		{ align = Enum.TextXAlignment.Center, color = OnlineWidgets.ERROR, maxSize = 16 }
	)
	local function submitPassword()
		local entry = pending
		if entry == nil then
			modal.hide()
			return
		end
		if OnlineLayoutMath.validatePassword(pwBox.Text) == false then
			pwError.Text = "Use only letters, digits and underscores."
			return
		end
		stickyError = nil
		OnlineNet.fire("JOIN_RESERVED_SERVER", { lobbyId = entry.lobbyId, password = pwBox.Text })
		setStatus("Joining...")
		modal.hide()
	end
	local _cancelPw = OnlineWidgets.circleButton(
		modal.card,
		"PasswordCancel",
		MenuIcons.RedX,
		"Cancel",
		UDim2.new(0.06, 0, 1, -66),
		70,
		ctx,
		function()
			modal.hide()
		end
	)
	local _okPw = OnlineWidgets.circleButton(
		modal.card,
		"PasswordOk",
		MenuIcons.GreenCheck,
		"Join",
		UDim2.new(0.54, 0, 1, -66),
		70,
		ctx,
		submitPassword
	)
	ctx.trackConn(pwBox.FocusLost:Connect(function(enterPressed: boolean)
		if enterPressed then
			submitPassword()
		end
	end))

	ctx.trackConn(joinBtn.Activated:Connect(function()
		if not joinEnabled then
			return
		end
		local entry = selectedEntry
		if entry == nil then
			return
		end
		if entry.playerCount >= entry.maxPlayers then
			setStatus("This server is full.", true)
			return
		end
		if entry.hasPassword then
			pending = entry
			pwBox.Text = ""
			pwError.Text = ""
			modal.show(pwBox)
		else
			stickyError = nil
			OnlineNet.fire("JOIN_RESERVED_SERVER", { lobbyId = entry.lobbyId })
			setStatus("Joining...")
		end
	end))

	local unbindBack: (() -> ())? = nil
	return {
		show = function()
			if unbindBack == nil then
				unbindBack = OnlineGamepad.bindBack("OpenKartServerListBack", function()
					if modal.isOpen() then
						modal.hide()
					else
						onBack()
					end
				end)
			end
			modal.hide()
			rebuildRows()
			requestList()
			OnlineGamepad.focus(refresh.button)
		end,
		hide = function()
			if unbindBack ~= nil then
				unbindBack()
				unbindBack = nil
			end
			modal.hide()
		end,
		refreshLayout = rebuildRows,
		onMessage = function(msg: any)
			if msg.type == "RESERVED_LIST" then
				if msg.ok == false then
					servers = {}
					setStatus(OnlineNet.reasonText(msg.reason), true)
				else
					servers = (if type(msg.entries) == "table" then msg.entries else {}) :: { ServerEntry }
					local sticky = stickyError
					if sticky ~= nil then
						setStatus(sticky, true)
					else
						setStatus(string.format("%d server(s) found.", #servers))
					end
				end
				rebuildRows()
			elseif msg.type == "RESERVED_JOIN_RESULT" then
				if msg.ok == true then
					setStatus(if msg.mode == "TELEPORT" then "Teleporting to the server..." else "Joined!")
				else
					local failure = OnlineNet.reasonText(msg.reason)
					stickyError = failure
					setStatus(failure, true)
					OnlineNet.fire("LIST_RESERVED_SERVERS")
				end
			elseif msg.type == "TELEPORT_ERROR" then
				setStatus(tostring(msg.message or "Teleport failed."), true)
			end
		end,
	}
end

return ServerSelectionScreen
