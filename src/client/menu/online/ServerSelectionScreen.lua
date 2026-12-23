--!strict
-- src/client/menu/online/ServerSelectionScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/server_selection.stkgui:L3-L26 and
-- src/states_screens/online/server_selection.cpp:L132-L142, L524-L528 (STK 1.5):
-- table Name | Game mode | Players | Difficulty | Owner | Ranked with a green check per row, the search field under it, the
-- reload arrow and the "Show private server(s)" checkbox. Clicking a server opens its details with Join and Cancel, and
-- the password field of a private one (dialogs/server_info_dialog.cpp).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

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
	ctx.makeHeader(frame, "Server Selection")

	local servers: { ServerEntry } = {}
	local showPrivate = false
	local searchText = ""
	local chosen: ServerEntry? = nil
	-- A failed join keeps its message through the automatic list refresh that follows it.
	local stickyError: string? = nil

	local statusLbl = OnlineWidgets.label(
		frame,
		"StatusLabel",
		"",
		UDim2.new(0.42, 0, 1, -48),
		UDim2.new(0.56, 0, 0, 40),
		{ align = Enum.TextXAlignment.Right, wrap = true, maxSize = 18 }
	)
	OnlineWidgets.onBackground(statusLbl)
	local function setStatus(text: string, isError: boolean?)
		statusLbl.Text = text
		statusLbl.TextColor3 = if isError == true
			then OnlineWidgets.ON_BACKGROUND.error
			else OnlineWidgets.ON_BACKGROUND.plain
	end

	local showServer: (ServerEntry) -> () = function() end
	local serverTable = OnlineWidgets.table(
		frame,
		"ServerTable",
		UDim2.fromScale(0.01, OnlineWidgets.TOP),
		UDim2.new(0.98, 0, 1 - OnlineWidgets.TOP, -52),
		ctx,
		MenuIcons.Lock,
		function(id: string)
			for _, entry in servers do
				if entry.lobbyId == id then
					showServer(entry)
				end
			end
		end,
		40,
		MenuIcons.GreenCheck
	)
	-- server_selection.stkgui:L14: the search field is the last line of the box
	local search = OnlineWidgets.textBox(
		serverTable.root,
		"ServerSearchBox",
		"Search by server or owner",
		UDim2.new(0.01, 0, 1, -42),
		UDim2.new(0.98, 0, 0, 34)
	)

	local function isRanked(entry: ServerEntry): boolean
		return (entry.isRanked == true or entry.ranked == true)
			and not entry.hasPassword
			and (entry.raceType == "NORMAL_RACE" or entry.raceType == "TIME_TRIAL")
	end

	local function rebuildRows()
		local columns = OnlineLayoutMath.serverColumns(ctx.deviceClass())
		serverTable.setColumns(columns)
		local visible = OnlineLayoutMath.filterServers(servers, showPrivate, function(entry: ServerEntry): boolean
			return entry.hasPassword
		end)
		local rows: { OnlineWidgets.Row } = {}
		for _, entry in visible do
			if not OnlineLayoutMath.matchesSearch(entry.serverName, entry.hostName or "", searchText) then
				continue
			end
			-- A running match can be watched (and, on unranked arena servers, joined) from the list.
			local running = if entry.matchStatus == "IN_RACE"
				then "In race: "
				elseif entry.matchStatus == "IN_MATCH" then "In match: "
				else ""
			local ranked = isRanked(entry)
			local values: { [string]: string } = {
				name = running .. entry.serverName,
				mode = MODE_LABELS[entry.raceType] or entry.raceType,
				players = string.format("%d/%d", entry.playerCount, entry.maxPlayers),
				difficulty = DIFFICULTY_LABELS[entry.difficulty] or entry.difficulty,
				owner = entry.hostName or "",
				ranked = if ranked then "Yes" else "No",
			}
			local cells: { string } = {}
			local bold: { [number]: boolean } = {}
			for i, column in columns do
				cells[i] = values[column.id] or ""
				bold[i] = column.id == "ranked" and ranked
			end
			table.insert(rows, {
				id = entry.lobbyId,
				cells = cells,
				locked = entry.hasPassword,
				dim = entry.playerCount >= entry.maxPlayers,
				cellBold = bold,
			})
		end
		serverTable.setRows(rows)
		serverTable.setEmptyText(
			if searchText ~= "" and #visible > 0
				then "No server matches your search."
				elseif showPrivate then "No private servers found."
				else "No servers found. Press the refresh arrow, or create your own!"
		)
	end
	ctx.trackConn(search:GetPropertyChangedSignal("Text"):Connect(function()
		searchText = search.Text
		rebuildRows()
	end))

	local function requestList()
		stickyError = nil
		setStatus("Refreshing...")
		OnlineNet.fire("LIST_RESERVED_SERVERS")
	end

	-- reload button (server_selection.stkgui:L7, restart.png) in the top-right corner
	local refresh = SkinWidgets.makeIconCell(frame, "RefreshButton", "Restart", "", 0)
	refresh.button.AnchorPoint = Vector2.new(1, 0)
	refresh.button.Position = UDim2.fromScale(0.985, 0.012)
	refresh.button.Size = UDim2.fromScale(0.085, 0.085)
	refresh.button.SizeConstraint = Enum.SizeConstraint.RelativeYY
	ctx.enforceMinTarget(refresh.button)
	ctx.trackConn(refresh.button.Activated:Connect(requestList))

	-- bottom-left "Show private server(s)" checkbox (server_selection.stkgui:L19-L22)
	local privateCheck: SkinWidgets.Checkbox
	privateCheck = SkinWidgets.makeCheckbox(
		frame,
		"PrivateCheckbox",
		UDim2.new(0.012, 0, 1, -48),
		40,
		ctx.trackConn,
		function()
			showPrivate = not showPrivate
			privateCheck.setChecked(showPrivate)
			rebuildRows()
		end
	)
	ctx.enforceMinTarget(privateCheck.button)
	local privateLabel = OnlineWidgets.label(
		frame,
		"PrivateLabel",
		"Show private server(s)",
		UDim2.new(0.012, 56, 1, -48),
		UDim2.new(0.4, -60, 0, 40),
		{ maxSize = 20 }
	)

	OnlineWidgets.onBackground(privateLabel)

	-- dialogs/server_info_dialog.cpp: what the server plays, the password if it needs one, Join and Cancel
	local modal = OnlineWidgets.modal(frame, "ServerInfo", UDim2.new(0.5, 40, 0.42, 130))
	local title = OnlineWidgets.label(
		modal.card,
		"Title",
		"",
		UDim2.fromScale(0.05, 0.04),
		UDim2.fromScale(0.9, 0.12),
		{ align = Enum.TextXAlignment.Center, title = true, maxSize = 26 }
	)
	local details = OnlineWidgets.label(
		modal.card,
		"Details",
		"",
		UDim2.fromScale(0.08, 0.17),
		UDim2.fromScale(0.84, 0.33),
		{ align = Enum.TextXAlignment.Center, maxSize = 20, wrap = true }
	)
	local pwBox = OnlineWidgets.textBox(
		modal.card,
		"PasswordBox",
		"Password",
		UDim2.fromScale(0.15, 0.52),
		UDim2.new(0.7, 0, 0, 38)
	)
	local dialogError = OnlineWidgets.label(
		modal.card,
		"PasswordError",
		"",
		UDim2.new(0.06, 0, 0.52, 40),
		UDim2.fromScale(0.88, 0.08),
		{ align = Enum.TextXAlignment.Center, color = OnlineWidgets.ERROR, maxSize = 17 }
	)

	local function join()
		local entry = chosen
		if entry == nil then
			modal.hide()
			return
		end
		if entry.playerCount >= entry.maxPlayers then
			dialogError.Text = "This server is full."
			return
		end
		if entry.hasPassword and OnlineLayoutMath.validatePassword(pwBox.Text) == false then
			dialogError.Text = "Use only letters, digits and underscores."
			return
		end
		stickyError = nil
		OnlineNet.fire(
			"JOIN_RESERVED_SERVER",
			{ lobbyId = entry.lobbyId, password = if entry.hasPassword then pwBox.Text else nil }
		)
		setStatus("Joining...")
		modal.hide()
	end
	local cancelCell = SkinWidgets.makeIconCell(modal.card, "JoinCancel", "RedX", "Cancel", 0.28, 18)
	cancelCell.button.Position = UDim2.new(0.3, -50, 1, -94)
	cancelCell.button.Size = UDim2.fromOffset(100, 84)
	ctx.trackConn(cancelCell.button.Activated:Connect(modal.hide))
	local joinCell = SkinWidgets.makeIconCell(modal.card, "JoinOk", "GreenCheck", "Join", 0.28, 18)
	joinCell.button.Position = UDim2.new(0.7, -50, 1, -94)
	joinCell.button.Size = UDim2.fromOffset(100, 84)
	ctx.trackConn(joinCell.button.Activated:Connect(join))
	ctx.trackConn(pwBox.FocusLost:Connect(function(enterPressed: boolean)
		if enterPressed then
			join()
		end
	end))

	showServer = function(entry: ServerEntry)
		chosen = entry
		title.Text = entry.serverName
		local lines = {
			string.format("Owner: %s", entry.hostName or "?"),
			string.format(
				"%s, %s",
				MODE_LABELS[entry.raceType] or entry.raceType,
				DIFFICULTY_LABELS[entry.difficulty] or entry.difficulty
			),
			string.format(
				"Players: %d of %d     AI karts: %d",
				entry.playerCount,
				entry.maxPlayers,
				entry.aiCount or 0
			),
			if isRanked(entry) then "Ranked: this race counts for your rating" else "Not ranked",
		}
		if entry.matchStatus == "IN_RACE" or entry.matchStatus == "IN_MATCH" then
			table.insert(lines, "A match is running. You can watch until it ends.")
		end
		details.Text = table.concat(lines, "\n")
		pwBox.Visible = entry.hasPassword
		pwBox.Text = ""
		dialogError.Text = ""
		modal.show(if entry.hasPassword then pwBox else joinCell.button)
	end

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
