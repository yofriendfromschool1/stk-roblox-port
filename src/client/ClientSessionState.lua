--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Shared client state bridging MenuGui, GreyboxKartClient, and GameHud.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MenuFlow = require(Shared.menu.MenuFlow)

export type SessionPhase = "MENU" | "LOBBY" | "LOADING" | "RACING"

export type ReplicatedSessionState = {
	phase: SessionPhase,
	config: MenuFlow.SessionConfig,
	localP2Active: boolean,
	inLobbySession: boolean,
	-- Current lobby host userId (synced from SessionState and LobbyState snapshots).
	hostUserId: number?,
	-- True when connected to a reserved/hosted multiplayer server.
	isReservedServer: boolean?,
	-- Watching a running match without a kart (docs/decisions.md section 35); the HUD is the spectator bar.
	spectator: boolean?,
	-- The race tick the live-join hover ends on (kart.cpp:L1427-L1440); nil when this player is not hovering.
	liveJoinUntilTick: number?,
}

local ClientSessionState = {}

local current: ReplicatedSessionState = {
	phase = "MENU",
	config = MenuFlow.sanitizeSessionConfig(nil),
	localP2Active = false,
	inLobbySession = false,
}

local pendingMenuScreen: MenuFlow.Screen? = nil
local listeners: { (state: ReplicatedSessionState) -> () } = {}

function ClientSessionState.setPendingMenuScreen(screen: MenuFlow.Screen?)
	pendingMenuScreen = screen
end

function ClientSessionState.consumePendingMenuScreen(): MenuFlow.Screen?
	local s: MenuFlow.Screen? = pendingMenuScreen
	pendingMenuScreen = nil
	return s :: any
end

function ClientSessionState.get(): ReplicatedSessionState
	return current
end

function ClientSessionState.localLobbyUserId(): number
	local lp = Players.LocalPlayer
	local id = if lp ~= nil then lp.UserId else 0
	return if id ~= 0 then id else 1
end

function ClientSessionState.isLocalHost(): boolean
	return current.hostUserId ~= nil and current.hostUserId == ClientSessionState.localLobbyUserId()
end

function ClientSessionState.setHostUserId(hostUserId: number?): ()
	if current.hostUserId == hostUserId then
		return
	end
	local copy = table.clone(current)
	copy.hostUserId = hostUserId
	current = copy
	for _, cb in ipairs(listeners) do
		cb(current)
	end
end

function ClientSessionState.set(nextState: ReplicatedSessionState): ()
	current = nextState
	for _, cb in ipairs(listeners) do
		cb(current)
	end
end

function ClientSessionState.subscribe(cb: (state: ReplicatedSessionState) -> ()): () -> ()
	table.insert(listeners, cb)
	cb(current)
	return function()
		local idx = table.find(listeners, cb)
		if idx then
			table.remove(listeners, idx)
		end
	end
end

return ClientSessionState
