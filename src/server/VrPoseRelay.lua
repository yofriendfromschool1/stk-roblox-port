--!strict
-- src/server/VrPoseRelay.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Relays a VR driver's seated upper-body pose (head, hands;
-- src/shared/vr/VRPose.lua; no finger data) to every other player. The server decodes and re-encodes each packet, so what goes out
-- is always a clamped, correctly sized pose, and it drops packets that arrive faster than a headset can produce them.
-- It never trusts a client for anything gameplay-related: the pose is cosmetic and carries no kart state.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local VRPose = require(Shared.vr.VRPose)

local VrPoseRelay = {}

local lastPacketAt: { [Player]: number } = setmetatable({}, { __mode = "k" }) :: any

function VrPoseRelay.start(remotesFolder: Folder)
	local remote = Instance.new("UnreliableRemoteEvent")
	remote.Name = GreyboxProtocol.VR_POSE_REMOTE
	remote.Parent = remotesFolder

	remote.OnServerEvent:Connect(function(sender: Player, packet: any)
		local now = os.clock()
		if not VRPose.acceptsPacket(lastPacketAt[sender], now) then
			return
		end
		lastPacketAt[sender] = now
		local pose = VRPose.decode(packet) -- nil unless an exact-length buffer
		if pose == nil then
			return
		end
		local clean = VRPose.encode(pose)
		local key = tostring(sender.UserId)
		for _, other in Players:GetPlayers() do
			if other ~= sender then
				remote:FireClient(other, key, clean)
			end
		end
	end)

	Players.PlayerRemoving:Connect(function(player: Player)
		lastPacketAt[player] = nil
	end)
end

return VrPoseRelay
