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
local TrackObjectRestPose = require(Shared.track.TrackObjectRestPose)
local TrackObjectWorld = require(Shared.sim.TrackObjectWorld)
local TrackRegistry = require(Shared.track.TrackRegistry)

-- Survives `reset` for as long as the same track model is shown; a freshly cloned one captures fresh rest poses.
local restModel: Instance? = nil
local restPoses = TrackObjectRestPose.create()

type PartEntry = {
	part: BasePart,
	relative: CFrame,
	baseSize: Vector3,
	baseScale: Math3D.Vec3,
	shown: boolean,
}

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
	if restModel ~= model then
		restModel = model
		restPoses = TrackObjectRestPose.create()
	end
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
				-- Rest data is captured once per part instance: after a same-track restart the model is reused and
				-- its parts still sit at their last animated pose, which must not be baked in again.
				local rest = TrackObjectRestPose.remember(restPoses, d, function()
					return { relative = base:Inverse() * d.CFrame, baseSize = d.Size }
				end)
				local baseScale = if d:GetAttribute("BaseScaleUnit") == true
					then { x = 1, y = 1, z = 1 }
					else body.baseScale
				d.Size = rest.baseSize
				d.LocalTransparencyModifier = 0
				table.insert(list, {
					part = d,
					relative = rest.relative,
					baseSize = rest.baseSize,
					baseScale = baseScale,
					shown = true,
				})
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
	-- Movers animate from GO (World::getTicksSinceStart) unless the world asked to run them from load.
	local startTick = if world.runBeforeGo then 0 else RaceState.GO_TICK
	local timeSec = math.max(0, tickFloat - startTick) / ThreeDAnimation.PHYSICS_HZ
	for id, entries in state.parts do
		local body = world.byId[id]
		if body == nil then
			continue
		end
		local cf: CFrame? = nil
		local animScale: Math3D.Vec3? = nil
		if body.enabled then
			if body.anim ~= nil then
				local pos, rot, scale = TrackObjectWorld.getMoverNodePoseAtTime(body, timeSec)
				if pos ~= nil and rot ~= nil then
					cf = nodeCFrame(pos, rot)
					animScale = scale
				end
			elseif body.invMass > 0 then
				local pos, rot = TrackObjectWorld.getNodePose(body)
				cf = nodeCFrame(pos, rot)
			end
		end
		local hiddenByScale = animScale ~= nil
			and math.min(math.abs(animScale.x), math.abs(animScale.y), math.abs(animScale.z)) <= 1e-3
		for _, entry in entries do
			local beamReplaced = entry.part:GetAttribute("OpenKartBeamReplaced") == true
			local show = body.enabled and not hiddenByScale and not beamReplaced
			if show ~= entry.shown then
				-- Objects disabled by `if=`, zero-scale IPO keyframes, or the movable cap are hidden
				-- (track_object_manager.cpp:L78-L90).
				entry.part.LocalTransparencyModifier = if show then 0 else 1
				entry.shown = show
			end
			if (show or beamReplaced) and cf ~= nil then
				if animScale ~= nil then
					local rx = if math.abs(entry.baseScale.x) > 1e-6 then animScale.x / entry.baseScale.x else 1
					local ry = if math.abs(entry.baseScale.y) > 1e-6 then animScale.y / entry.baseScale.y else 1
					local rz = if math.abs(entry.baseScale.z) > 1e-6 then animScale.z / entry.baseScale.z else 1
					if math.abs(rx - 1) > 1e-4 or math.abs(ry - 1) > 1e-4 or math.abs(rz - 1) > 1e-4 then
						entry.part.Size = Vector3.new(
							math.max(0.05, entry.baseSize.X * math.abs(rx)),
							math.max(0.05, entry.baseSize.Y * math.abs(ry)),
							math.max(0.05, entry.baseSize.Z * math.abs(rz))
						)
						local relPos = entry.relative.Position
						local scaledRel = CFrame.new(relPos.X * rx, relPos.Y * ry, relPos.Z * rz)
							* entry.relative.Rotation
						entry.part.CFrame = cf * scaledRel
					else
						if entry.part.Size ~= entry.baseSize then
							entry.part.Size = entry.baseSize
						end
						entry.part.CFrame = cf * entry.relative
					end
				else
					entry.part.CFrame = cf * entry.relative
				end
			end
		end
	end
end

return TrackObjectPresenter
