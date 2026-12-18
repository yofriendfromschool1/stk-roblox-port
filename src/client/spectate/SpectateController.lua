--!strict
-- src/client/spectate/SpectateController.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/network/protocols/client_lobby.cpp:L1541-L1624 (changeSpectateTarget: steer left / right cycle the
-- watched kart) and L350-L355 (first non-eliminated kart is the first target) (STK 1.5 rev 18627)
-- Client state of a spectator: the watched kart, the target-cycling input (Input Action System), the spectator HUD
-- and the Join Match / Back to Lobby requests. Target selection is pure (shared/net/SpectateTargets).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local LiveJoinPolicy = require(Shared.net.LiveJoinPolicy)
local SpectateTargets = require(Shared.net.SpectateTargets)
local SpectatorHud = require("./SpectatorHud")

export type LiveJoinInfo = { allowed: boolean, reason: string?, text: string? }

local SpectateController = {}

local lobbyCommand: RemoteEvent? = nil
local hud: SpectatorHud.Hud? = nil
local inputFolder: Folder? = nil
local connections: { RBXScriptConnection } = {}
local active = false
local targetId: string? = nil
local lastOrder: { string } = {}
local liveJoin: LiveJoinInfo? = nil
local cameraResetPending = false
local lastTitle = ""
local lastStatus = "\0"
local failureText = ""

local function fire(cmd: string, payload: any?)
	if lobbyCommand ~= nil then
		lobbyCommand:FireServer(cmd, payload)
	end
end

local function setTarget(id: string?)
	if id == targetId then
		return
	end
	targetId = id
	cameraResetPending = true
	if id ~= nil then
		fire("SPECTATE_TARGET", { sid = id })
	end
end

local function cycle(dir: number)
	setTarget(SpectateTargets.cycle(lastOrder, targetId, dir))
end

-- Input Action System (docs: one action per intent, one binding per key). Left / Q / LB go back, Right / E / RB go on.
local function buildInput(): (Folder, { RBXScriptConnection })
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartSpectateInput"
	local context = Instance.new("InputContext")
	context.Name = "Spectate"
	context.Priority = 2000
	context.Sink = true
	context.Enabled = true
	context.Parent = folder
	local conns: { RBXScriptConnection } = {}
	local function makeAction(name: string, keys: { Enum.KeyCode }, handler: () -> ())
		local action = Instance.new("InputAction")
		action.Name = name
		action.Type = Enum.InputActionType.Bool
		action.Parent = context
		for _, key in keys do
			local binding = Instance.new("InputBinding")
			binding.KeyCode = key
			binding.Parent = action
		end
		table.insert(conns, action.Pressed:Connect(handler))
	end
	makeAction("SpectatePrev", { Enum.KeyCode.Left, Enum.KeyCode.Q, Enum.KeyCode.ButtonL1 }, function()
		cycle(-1)
	end)
	makeAction("SpectateNext", { Enum.KeyCode.Right, Enum.KeyCode.E, Enum.KeyCode.ButtonR1 }, function()
		cycle(1)
	end)
	folder.Parent = ReplicatedStorage
	return folder, conns
end

local function hintText(): string
	local ok, preferred = pcall(function()
		return UserInputService.PreferredInput
	end)
	if ok then
		if preferred == Enum.PreferredInput.Gamepad then
			return "LB / RB"
		elseif preferred == Enum.PreferredInput.Touch then
			return ""
		end
	end
	return "Q / E  or  Left / Right"
end

local function refreshLiveJoin()
	local h = hud
	if h == nil then
		return
	end
	local info = liveJoin
	h.setJoinVisible(info ~= nil and info.allowed)
	local text = failureText
	if text == "" and info ~= nil and not info.allowed then
		text = info.text or LiveJoinPolicy.reasonText(info.reason)
	end
	if text ~= lastStatus then
		lastStatus = text
		h.setStatus(text)
	end
end

local function teardown()
	active = false
	targetId = nil
	table.clear(lastOrder)
	cameraResetPending = false
	lastTitle = ""
	lastStatus = "\0"
	failureText = ""
	for _, c in connections do
		c:Disconnect()
	end
	table.clear(connections)
	if inputFolder ~= nil then
		inputFolder:Destroy()
		inputFolder = nil
	end
	if hud ~= nil then
		hud.destroy()
		hud = nil
	end
end

local function activate()
	if active then
		return
	end
	active = true
	local folder, conns = buildInput()
	inputFolder = folder
	connections = conns
	local created = SpectatorHud.create({
		onPrev = function()
			cycle(-1)
		end,
		onNext = function()
			cycle(1)
		end,
		onBack = function()
			fire("LEAVE_SPECTATE")
		end,
		onJoin = function()
			failureText = ""
			fire("LIVE_JOIN")
		end,
	})
	hud = created
	created.setHint(hintText())
	created.setTitle("Spectating")
	refreshLiveJoin()
end

function SpectateController.init(commandRemote: RemoteEvent?, stateRemote: RemoteEvent?)
	lobbyCommand = commandRemote
	if stateRemote ~= nil then
		stateRemote.OnClientEvent:Connect(function(payload: any)
			if type(payload) == "table" and payload.type == "LIVE_JOIN_RESULT" and payload.ok ~= true then
				failureText = if type(payload.text) == "string" and payload.text ~= ""
					then payload.text
					else "Could not join the match"
				refreshLiveJoin()
			end
		end)
	end
end

-- Called with every SessionState payload: spectating starts when the match is running for this client and
-- ends on any other phase, on a live join (spectator = false) and on return to the lobby.
function SpectateController.onSessionState(payload: any)
	local spectating = type(payload) == "table" and payload.spectator == true and payload.phase == "RACING"
	if spectating then
		local info = payload.liveJoin
		liveJoin = if type(info) == "table"
			then { allowed = info.allowed == true, reason = info.reason, text = info.text }
			else nil
		failureText = ""
		activate()
		refreshLiveJoin()
	else
		liveJoin = nil
		teardown()
	end
end

function SpectateController.isActive(): boolean
	return active
end

function SpectateController.getTargetId(): string?
	return targetId
end

-- True once after the watched kart changed, so the camera restarts on the new kart (camera.cpp:L254-L261).
function SpectateController.consumeCameraReset(): boolean
	local pending = cameraResetPending
	cameraResetPending = false
	return pending
end

-- Per frame: re-resolves the watched kart against the karts that exist now (one may have left or been
-- eliminated) and keeps the HUD text current. `describe` gives "Name (P3)" / "Name (Red)".
function SpectateController.update(
	karts: { SpectateTargets.Kart },
	isEliminated: (string) -> boolean,
	describe: (string) -> string
): string?
	if not active then
		return nil
	end
	local order = SpectateTargets.order(karts, isEliminated)
	local resolved = SpectateTargets.resolve(order, targetId, lastOrder)
	lastOrder = order
	setTarget(resolved)
	local h = hud
	if h ~= nil then
		local title = if targetId ~= nil then "Spectating: " .. describe(targetId) else "Waiting for karts..."
		if title ~= lastTitle then
			lastTitle = title
			h.setTitle(title)
		end
		h.setTargetCount(#order)
	end
	return targetId
end

function SpectateController.teardown()
	liveJoin = nil
	teardown()
end

return SpectateController
