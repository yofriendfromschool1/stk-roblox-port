--!strict
-- src/client/track/TrackObjectPresenter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/animations/three_d_animation.cpp:L86-L135, src/physics/physical_object.cpp:L219-L233 (STK 1.5)
-- Poses the visuals of IPO movers and movable objects. The converter tags every mesh part of such an object with
-- a `TrackObjectId` attribute; the part keeps its placed offset from the object's node origin, so each frame
-- part.CFrame = nodeCFrame(now) * relativeOffset. Parts never replicate back (client-local changes only).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Math3D = require(Shared.sim.Math3D)
local RaceState = require(Shared.sim.RaceState)
local RobloxWorldQuery = require(Shared.sim.RobloxWorldQuery)
local ThreeDAnimation = require(Shared.track.ThreeDAnimation)
local TrackObjectWorld = require(Shared.sim.TrackObjectWorld)
local TrackRegistry = require(Shared.track.TrackRegistry)

type PartEntry = { part: BasePart, relative: CFrame, shown: boolean }

export type State = {
	model: Instance?,
	parts: { [string]: { PartEntry } },
}

local TrackObjectPresenter = {}

function TrackObjectPresenter.create(): State
	return { model = nil, parts = {} }
end

function TrackObjectPresenter.reset(state: State)
	state.model = nil
	table.clear(state.parts)
end

local function nodeCFrame(pos: Math3D.Vec3, rot: Math3D.Quat): CFrame
	return RobloxWorldQuery.stkPoseToRobloxCFrame(pos, rot, 0, 0)
end

local function collect(state: State, world: TrackObjectWorld.World, model: Instance)
	table.clear(state.parts)
	state.model = model
	for _, d in model:GetDescendants() do
		if d:IsA("BasePart") then
			local id = d:GetAttribute("TrackObjectId")
			local body = if type(id) == "string" then world.byId[id] else nil
			if body ~= nil then
				-- The part was placed relative to the object's origin pose from the scene file.
				local base = nodeCFrame(body.basePos, body.baseRot)
				local list = state.parts[body.id]
				if list == nil then
					list = {}
					state.parts[body.id] = list
				end
				table.insert(list, { part = d, relative = base:Inverse() * d.CFrame, shown = true })
			end
		end
	end
end

--- Call every frame. `tickFloat` is the race tick plus the render interpolation alpha.
function TrackObjectPresenter.update(state: State, world: TrackObjectWorld.World, tickFloat: number)
	if #world.bodies == 0 then
		return
	end
	local model = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	if model == nil then
		return
	end
	if state.model ~= model then
		collect(state, world, model)
	end
	local timeSec = math.max(0, tickFloat - RaceState.GO_TICK) / ThreeDAnimation.PHYSICS_HZ
	for id, entries in state.parts do
		local body = world.byId[id]
		if body == nil then
			continue
		end
		local cf: CFrame? = nil
		if body.enabled then
			if body.anim ~= nil then
				local pos, rot = TrackObjectWorld.getMoverNodePoseAtTime(body, timeSec)
				if pos ~= nil and rot ~= nil then
					cf = nodeCFrame(pos, rot)
				end
			elseif body.invMass > 0 then
				local pos, rot = TrackObjectWorld.getNodePose(body)
				cf = nodeCFrame(pos, rot)
			end
		end
		for _, entry in entries do
			local show = body.enabled
			if show ~= entry.shown then
				-- Objects disabled by `if=` or the movable cap are hidden (track_object_manager.cpp:L78-L90).
				entry.part.LocalTransparencyModifier = if show then 0 else 1
				entry.shown = show
			end
			if cf ~= nil then
				entry.part.CFrame = cf * entry.relative
			end
		end
	end
end

return TrackObjectPresenter
