--!strict
-- src/client/menu/online/OnlineFlow.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-original coordinator (no STK counterpart): builds the online screens, routes LobbyState
-- messages to them and moves the client through STK's online flow:
--   Hub -> (Find | Create) -> Lobby room -> timed kart select -> timed track vote -> loading -> race.
-- The server owns every transition; this module only follows the lobby snapshots.

local RunService = game:GetService("RunService")

local ClientSessionState = require("../../ClientSessionState")
local CreateServerScreen = require("./CreateServerScreen")
local NetworkLobbyScreen = require("./NetworkLobbyScreen")
local OnlineGamepad = require("./OnlineGamepad")
local OnlineHubScreen = require("./OnlineHubScreen")
local OnlineNet = require("./OnlineNet")
local OnlineTracksScreen = require("./OnlineTracksScreen")
local OnlineWidgets = require("./OnlineWidgets")
local ServerSelectionScreen = require("./ServerSelectionScreen")

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local LobbyState = require(Shared.net.LobbyState)
local MenuFlow = require(Shared.menu.MenuFlow)

local OnlineFlow = {}

export type Args = {
	menuState: MenuFlow.MenuState,
	ctx: OnlineWidgets.Ctx,
	frames: {
		hub: Frame,
		serverList: Frame,
		create: Frame,
		lobby: Frame,
		tracks: Frame,
		kart: Frame,
		kartBox: GuiObject,
	},
	render: () -> (),
	goBack: () -> (),
	-- Online kart select shrinks the kart tiles so a full row stays tappable above the timer bar.
	setKartOnlineLayout: (online: boolean) -> (),
}

export type Handle = {
	-- Online card pressed on the main menu.
	openHub: () -> (),
	-- Called by MenuGui.renderScreen after every screen change.
	onScreenChanged: (screen: string) -> (),
	-- The KART screen confirmed a kart while the lobby is in its voting window.
	confirmKart: (kartId: string) -> (),
	-- Leaves the lobby room and returns to the hub (back button / gamepad B).
	leaveLobby: () -> (),
	-- Back from Kart Select -> returns to the Lobby Room without leaving the server.
	backToLobby: () -> (),
	-- Back from Track Voting -> returns to Kart Select without leaving the server.
	backToKartSelect: () -> (),
	getSnapshot: () -> LobbyState.PublicLobbySnapshot?,
	destroy: () -> (),
}

local KART_BOX_FULL = UDim2.fromScale(0.96, 0.39)
local KART_BOX_ONLINE = UDim2.new(0.96, 0, 0.39, -34)

function OnlineFlow.create(args: Args): Handle
	local menuState = args.menuState
	local ctx = args.ctx
	local latest: LobbyState.PublicLobbySnapshot? = nil
	local activeScreen = ""
	local destroyed = false
	local backedOutToLobby = false
	local unbindKartBack: (() -> ())? = nil

	local function localPlayerSelecting(snap: LobbyState.PublicLobbySnapshot): boolean
		local uid = OnlineNet.localUserId()
		for _, p in ipairs(snap.players) do
			if p.userId == uid then
				return p.admitted and p.waitingInLobby ~= true
			end
		end
		return false
	end

	-- RemoteEvents turn non-sequential numeric keys (userId -> vote) into strings; restore the numbers so
	-- the screens can index votes by userId.
	local function normalizeSnapshot(raw: any): LobbyState.PublicLobbySnapshot
		local votes: { [number]: LobbyState.VoteChoice } = {}
		local rawVotes = raw.voting.votes
		if type(rawVotes) == "table" then
			for key, vote in pairs(rawVotes) do
				local uid = tonumber(key)
				if uid ~= nil then
					votes[uid] = vote
				end
			end
		end
		raw.voting.votes = votes
		return raw :: LobbyState.PublicLobbySnapshot
	end

	local function navigate(apply: () -> ())
		apply()
		args.render()
	end

	local function leaveLobby()
		backedOutToLobby = false
		OnlineNet.fire("LEAVE_LOBBY")
		latest = nil
		ClientSessionState.setHostUserId(nil)
		navigate(function()
			menuState.onlineSelection = false
			menuState.screen = "ONLINE_HUB"
		end)
	end

	local function backToKartSelect()
		OnlineNet.fire("RETRACT_VOTE")
		navigate(function()
			menuState.onlineSelection = true
			MenuFlow.back(menuState)
		end)
	end

	local function backToLobby()
		backedOutToLobby = true
		OnlineNet.fire("BACK_TO_LOBBY")
		navigate(function()
			MenuFlow.endOnlineSelection(menuState)
		end)
	end

	local hub = OnlineHubScreen.build(args.frames.hub, ctx, args.goBack, function()
		navigate(function()
			MenuFlow.openServerList(menuState)
		end)
	end, function()
		navigate(function()
			MenuFlow.openCreateServer(menuState)
		end)
	end)
	local serverList = ServerSelectionScreen.build(args.frames.serverList, ctx, args.goBack)
	local create = CreateServerScreen.build(args.frames.create, ctx, args.goBack)
	local lobbyScreen = NetworkLobbyScreen.build(args.frames.lobby, ctx, leaveLobby)
	local tracks = OnlineTracksScreen.build(args.frames.tracks, ctx, backToKartSelect)

	-- Online kart select (network_karts.stkgui:L70): the existing KART screen plus a "Remaining time" bar.
	local kartTimer = OnlineWidgets.timerBar(
		args.frames.kart,
		"OnlineKartTimer",
		UDim2.new(0.02, 0, 1, -32),
		UDim2.new(0.96, 0, 0, 26)
	)
	kartTimer.root.Visible = false

	local screenHandles: { [string]: { show: () -> (), hide: () -> () } } = {
		ONLINE_HUB = hub,
		SERVER_LIST = serverList,
		CREATE_SERVER = create,
		LOBBY = lobbyScreen,
		ONLINE_TRACKS = tracks,
	}

	local function applyKartMode()
		local online = menuState.onlineSelection and menuState.screen == "KART"
		kartTimer.root.Visible = online
		args.frames.kartBox.Size = if online then KART_BOX_ONLINE else KART_BOX_FULL
		args.setKartOnlineLayout(online)
	end

	local function onSnapshot(snap: LobbyState.PublicLobbySnapshot)
		latest = snap
		ClientSessionState.setHostUserId(snap.hostUserId)
		local selecting = snap.phase == "VOTING" and snap.voting.active
		if not selecting then
			backedOutToLobby = false
		end
		if selecting then
			if
				localPlayerSelecting(snap)
				and not backedOutToLobby
				and not menuState.onlineSelection
				and menuState.screen == "LOBBY"
			then
				navigate(function()
					MenuFlow.beginOnlineSelection(menuState)
				end)
			end
		elseif snap.phase == "LOBBY" then
			if menuState.onlineSelection then
				navigate(function()
					MenuFlow.endOnlineSelection(menuState)
				end)
			end
		else
			menuState.onlineSelection = false
		end
		lobbyScreen.onSnapshot(snap)
		tracks.onSnapshot(snap)
	end

	local stopListening = OnlineNet.listen(function(msg: any)
		if destroyed then
			return
		end
		if msg.type == "SNAPSHOT" and type(msg.snapshot) == "table" then
			onSnapshot(normalizeSnapshot(msg.snapshot))
			return
		end
		if msg.type == "KICKED" then
			backedOutToLobby = false
			latest = nil
			ClientSessionState.setHostUserId(nil)
			navigate(function()
				menuState.onlineSelection = false
				menuState.screen = "ONLINE_HUB"
			end)
			return
		end
		serverList.onMessage(msg)
		create.onMessage(msg)
		lobbyScreen.onMessage(msg)
		local createdHere = msg.type == "CREATE_RESULT" and msg.ok == true and msg.mode == "LOCAL"
		local joinedHere = msg.type == "RESERVED_JOIN_RESULT" and msg.ok == true and msg.mode == "LOCAL"
		if createdHere or joinedHere then
			-- the server moved this player into the (freshly created) lobby on this very server
			navigate(function()
				MenuFlow.openLobby(menuState)
			end)
		end
	end)

	-- one clock for the kart-select bar; the track screen runs its own while visible
	local heartbeat = RunService.Heartbeat:Connect(function()
		if menuState.screen == "KART" and menuState.onlineSelection then
			local snap = latest
			if snap ~= nil then
				kartTimer.update(snap.voting.endsAtSec - OnlineNet.serverNow(), snap.voting.durationSec)
			end
		end
	end)

	return {
		openHub = function()
			navigate(function()
				MenuFlow.openOnlineHub(menuState)
			end)
		end,
		onScreenChanged = function(screen: string)
			if unbindKartBack ~= nil and (screen ~= "KART" or not menuState.onlineSelection) then
				unbindKartBack()
				unbindKartBack = nil
			end
			if screen ~= activeScreen then
				local previous = screenHandles[activeScreen]
				if previous ~= nil then
					previous.hide()
				end
				activeScreen = screen
				local current = screenHandles[screen]
				if current ~= nil then
					current.show()
				elseif screen == "KART" and menuState.onlineSelection then
					OnlineGamepad.focus(nil)
				end
			end
			if screen == "KART" and menuState.onlineSelection and unbindKartBack == nil then
				unbindKartBack = OnlineGamepad.bindBack("OpenKartOnlineKartBack", backToLobby)
			end
			applyKartMode()
		end,
		confirmKart = function(kartId: string)
			OnlineNet.fire("SET_KART", { kartId = kartId })
			menuState.config.kartId = kartId
			navigate(function()
				MenuFlow.openOnlineTracks(menuState)
			end)
		end,
		leaveLobby = leaveLobby,
		backToLobby = backToLobby,
		backToKartSelect = backToKartSelect,
		getSnapshot = function()
			return latest
		end,
		destroy = function()
			destroyed = true
			if unbindKartBack ~= nil then
				unbindKartBack()
				unbindKartBack = nil
			end
			stopListening()
			heartbeat:Disconnect()
			for _, handle in pairs(screenHandles) do
				handle.hide()
			end
		end,
	}
end

return OnlineFlow
