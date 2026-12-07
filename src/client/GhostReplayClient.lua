--!strict
-- src/client/GhostReplayClient.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/ghost_kart.cpp:L38-L248, src/replay/replay_play.cpp:L335-L389 (STK 1.5)
-- Client-side ghost replay manager: fetches encoded ghosts, spawns translucent non-colliding karts,
-- interpolates at render frame rate, and publishes minimap poses + live split delta to HudState.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClientSettingsState = require("./ClientSettingsState")
local GhostCodec = require(Shared.replay.GhostCodec)
local GhostPlayback = require(Shared.replay.GhostPlayback)
local GhostStoreCore = require(Shared.replay.GhostStoreCore)
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local HudState = require("./HudState")
local KartPresentation = require("./kart/KartPresentation")
local KartTuning = require(Shared.KartTuning)
local KartVisualMath = require(Shared.kart.KartVisualMath)
local MenuFlow = require(Shared.menu.MenuFlow)
local RobloxWorldQuery = require(Shared.sim.RobloxWorldQuery)

type ActiveGhost = {
	id: string,
	slotIdx: number,
	isPb: boolean,
	label: string,
	decoded: GhostCodec.DecodedGhost,
	distances: { number },
	visual: KartPresentation.VisualKart,
	frameIdx: number,
	profile: KartTuning.KartProfile,
}

export type Handle = {
	loadForSession: (self: Handle, config: MenuFlow.SessionConfig, activeTrack: any) -> (),
	update: (self: Handle, renderElapsedSec: number, dt: number, playerOverallDist: number) -> (),
	reset: (self: Handle) -> (),
	clear: (self: Handle) -> (),
}

local DEFAULT_SUSP = {
	KartVisualMath.DEFAULT_REST_SUSPENSION_M,
	KartVisualMath.DEFAULT_REST_SUSPENSION_M,
	KartVisualMath.DEFAULT_REST_SUSPENSION_M,
	KartVisualMath.DEFAULT_REST_SUSPENSION_M,
}

local TINT_PB = Color3.fromRGB(95, 225, 255)
local TINT_GLOBAL = Color3.fromRGB(255, 200, 75)

local GhostReplayClient = {}

function GhostReplayClient.new(): Handle
	local activeGhosts: { ActiveGhost } = {}
	local loadGen = 0
	local resultListenerBound = false

	local function bindResultListener()
		if resultListenerBound then
			return
		end
		local remotes = ReplicatedStorage:FindFirstChild(GreyboxProtocol.REMOTES_FOLDER)
		local re = if remotes then remotes:FindFirstChild("GhostRunResult") else nil
		if re and re:IsA("RemoteEvent") then
			resultListenerBound = true
			re.OnClientEvent:Connect(function(payload: any)
				if type(payload) == "table" then
					HudState.setGhostRunResult(payload)
				end
			end)
		end
	end

	local function destroyAllGhosts()
		for _, g in ipairs(activeGhosts) do
			KartPresentation.destroy(g.visual)
		end
		table.clear(activeGhosts)
		HudState.setGhosts(nil, nil, nil)
	end

	local handle: Handle = {
		clear = function(_self: Handle)
			loadGen += 1
			destroyAllGhosts()
			HudState.setGhostRunResult(nil)
		end,

		reset = function(_self: Handle)
			for _, g in ipairs(activeGhosts) do
				g.frameIdx = 1
				KartPresentation.reset(g.visual)
				KartPresentation.setVisible(g.visual, false)
			end
			HudState.setGhostRunResult(nil)
		end,

		loadForSession = function(_self: Handle, config: MenuFlow.SessionConfig, activeTrack: any)
			bindResultListener()
			loadGen += 1
			local myGen = loadGen
			destroyAllGhosts()
			HudState.setGhostRunResult(nil)

			if config.raceType ~= "TIME_TRIAL" or config.ghostSlots == nil or #config.ghostSlots == 0 then
				return
			end

			local remotes = ReplicatedStorage:FindFirstChild(GreyboxProtocol.REMOTES_FOLDER)
			local rf = if remotes then remotes:FindFirstChild("GhostSync") else nil
			if not (rf and rf:IsA("RemoteFunction")) then
				return
			end

			local configKey = GhostStoreCore.makeConfigKey(config.trackId, config.laps, config.reverse == true)
			local slots = table.clone(config.ghostSlots)

			for slotIdx, slot in ipairs(slots) do
				if slotIdx > 2 then
					break
				end
				task.spawn(function()
					local ok, rec = pcall(function()
						return (rf :: RemoteFunction):InvokeServer("FETCH_BLOB", {
							configKey = configKey,
							kind = slot.kind,
							userId = slot.userId,
						})
					end)
					if myGen ~= loadGen then
						return
					end
					if not ok or type(rec) ~= "table" or type(rec.payload) ~= "string" then
						return
					end
					local meta = GhostCodec.sanitizeMetadata(rec.meta)
					if meta == nil then
						return
					end
					local decoded = GhostCodec.decode(meta, rec.payload)
					if decoded == nil then
						return
					end
					local distances = GhostPlayback.computeTrackDistances(decoded, activeTrack.drivelineQuadCenters)
					if myGen ~= loadGen then
						return
					end

					local isPb = slot.kind == "pb"
					local prefix = if isPb then "[PB] " else "[GHOST] "
					local label = prefix .. decoded.meta.displayName
					local prof = KartTuning.buildProfileForKart(decoded.meta.kartId, "best")
					local vis = KartPresentation.create("ghost_" .. tostring(slotIdx), prof, decoded.meta.kartId, label)
					KartPresentation.applyVisualSettings(vis, ClientSettingsState.get().graphics)
					KartPresentation.applyGhostStyle(vis, if isPb then TINT_PB else TINT_GLOBAL, 0.45)
					KartPresentation.setVisible(vis, false)

					table.insert(activeGhosts, {
						id = "ghost_" .. tostring(slotIdx),
						slotIdx = slotIdx,
						isPb = isPb,
						label = label,
						decoded = decoded,
						distances = distances,
						visual = vis,
						frameIdx = 1,
						profile = prof,
					})
					table.sort(activeGhosts, function(a, b)
						return a.slotIdx < b.slotIdx
					end)
				end)
			end
		end,

		update = function(_self: Handle, renderElapsedSec: number, dt: number, playerOverallDist: number)
			bindResultListener()
			if #activeGhosts == 0 then
				return
			end

			local minimapPoses: { HudState.GhostMinimapPose } = table.create(#activeGhosts)
			local finishRows: { HudState.GhostFinishRow } = table.create(#activeGhosts)
			local primary = activeGhosts[1]
			local liveDelta: HudState.GhostLiveDelta? = nil

			for _, g in ipairs(activeGhosts) do
				local pose = GhostPlayback.sampleAt(g.decoded, renderElapsedSec, g.frameIdx)
				g.frameIdx = pose.frameIdx
				KartPresentation.setVisible(g.visual, pose.visible)
				if pose.visible then
					local cf = RobloxWorldQuery.stkPoseToRobloxCFrame(pose.pos, pose.rot, 0, 0)
					KartPresentation.update(
						g.visual,
						cf,
						pose.speedMps,
						dt,
						pose.steer,
						DEFAULT_SUSP,
						if pose.skidding then 1 else 0,
						if pose.skidding then "SKID_SHOW_GFX_LEFT" else "SKID_NONE",
						pose.nitro,
						0,
						false,
						0,
						{
							engineMaxSpeed = g.profile.maxSpeed,
							wheelsOnGround = true,
							bubblegumStuck = false,
							bubblegumNolok = false,
							numKarts = 1 + #activeGhosts,
							zipperTriggered = pose.zipper,
							slipstreamReady = false,
						}
					)
				end
				table.insert(minimapPoses, {
					id = g.id,
					kartId = g.decoded.meta.kartId,
					x = pose.pos.x,
					z = pose.pos.z,
					isPb = g.isPb,
					label = g.label,
				})
				table.insert(finishRows, {
					id = g.id,
					displayName = g.label,
					kartId = g.decoded.meta.kartId,
					totalTimeMs = g.decoded.meta.totalTimeMs,
					bestLapMs = g.decoded.meta.bestLapMs,
					isPb = g.isPb,
				})
			end

			if primary ~= nil then
				local d = GhostPlayback.computeLiveDelta(
					primary.decoded,
					primary.distances,
					playerOverallDist,
					renderElapsedSec,
					primary.frameIdx
				)
				liveDelta = {
					valid = d.valid,
					deltaSec = d.deltaSec,
					label = primary.label,
				}
			end

			HudState.setGhosts(minimapPoses, liveDelta, finishRows)
		end,
	}

	return handle
end

return GhostReplayClient
