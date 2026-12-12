--!strict
-- src/shared/race/RefereeVisualMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/referee.cpp:L82-L93 (xml values, facing), L154-L185 (start loop), L315-L324 (rescue loop),
-- lib/irrlicht/source/Irrlicht/CAnimatedMeshSceneNode.cpp:L35, L95-L112 (25 fps looping) and
-- src/graphics/sp/sp_mesh.cpp:L148-L166 (skin = W_j(frame) * inverse(W_j(bind))) (STK 1.5 rev 18627)
-- Pure-Luau thunderbird referee animation: loop frames, per-bone `Bone.Transform`s of the skinned body, the rigid
-- traffic-light pose and the start placement (zero Roblox API).
--
-- Coordinate frames. STK skin matrices S_j(f) = W_j(f) * inverse(W_j(bind)) live in STK space (metres). The uploaded
-- body mesh is scaled by referee.xml's 0.2 and reflected to Roblox (x, y, -z); Roblox's importer then rotated the
-- asset 180 degrees about Y and centred it on the MeshPart, so a point of the part's local frame is
--   p_part = (-0.2 x, 0.2 y, 0.2 z) - partCenter            (verified for all 30 bones, test_stk2rbx.py)
-- and the deformation applied through the bones is D_j = G * S_j * G^-1. The Bones keep the importer's own rest
-- frames B_j (`RefereeAnimData.boneRest`), so with W_j the part-local rest world of bone j and D_p its parent's
-- deformation, `Bone.Transform_j = W_j^-1 * D_p^-1 * D_j * W_j` (Roblox: world = parent world * CFrame * Transform).

local FixedStep = require("../sim/FixedStep")
local RefereeAnimData = require("../items/RefereeAnimData")
local SpmClipMath = require("../items/SpmClipMath")

export type Affine = SpmClipMath.Affine

export type Rig = {
	boneNames: { string },
	parents: { number }, -- 1-based parent joint index, 0 for the root
	restWorld: { Affine }, -- part-local rest world of every bone (the importer's Bone.CFrame chain)
	restWorldInv: { Affine },
	bindWorldInv: { Affine }, -- inverse(W_j(bind)) in STK space
	lightBindInv: Affine,
	toPart: Affine, -- G: STK space -> body MeshPart local frame
	fromPart: Affine,
	toNode: Affine, -- H: STK space -> referee node frame (Roblox axes, scaled)
	fromNode: Affine,
}

local RefereeVisualMath = {}

-- Irrlicht's default animation speed is 25 frames per second (CAnimatedMeshSceneNode.cpp:L35 0.025 per ms); the
-- referee never calls setAnimationSpeed (referee.cpp:L154-L185), and the rescue loop is scaled by 25 (L319).
RefereeVisualMath.ANIMATION_FPS = 25.0

-- Hide the rigid traffic light once its keyed scale has collapsed (the rescue loop scales it to ~0).
RefereeVisualMath.LIGHT_VISIBLE_SCALE = 0.5

local function fmod(a: number, b: number): number
	return a - b * math.floor(a / b)
end

-- Start loop frame `elapsedSec` after the referee node was attached (referee.cpp:L183 setFrameLoop(265, 290)).
function RefereeVisualMath.startFrame(elapsedSec: number): number
	local c = RefereeAnimData.config
	local first, last = c.firstStartFrame, c.lastStartFrame
	local current = first + math.max(0.0, elapsedSec) * RefereeVisualMath.ANIMATION_FPS
	if current > last then
		-- CAnimatedMeshSceneNode.cpp:L104-L105
		current = first + fmod(current - first, last - first)
	end
	return current
end

-- Rescue loop frame `elapsedSec` after the rescue started (referee.cpp:L315-L324).
function RefereeVisualMath.rescueFrame(elapsedSec: number): number
	local c = RefereeAnimData.config
	local dur = math.max(0.0, elapsedSec) * RefereeVisualMath.ANIMATION_FPS
	return fmod(dur, c.lastRescueFrame - c.firstRescueFrame) + c.firstRescueFrame
end

-- Rescue bird playback for a kart with `rescueTicks` fixed ticks left of a `totalTicks` rescue (rescue_animation.cpp:
-- the bird is attached for the whole rescue and plays its loop from the first tick). nil = no rescue running, so the
-- bird is hidden; otherwise the loop frame to pose.
function RefereeVisualMath.rescueFrameForTicks(rescueTicks: number, totalTicks: number): number?
	if rescueTicks <= 0 then
		return nil
	end
	local elapsedTicks = math.max(0, totalTicks - rescueTicks)
	return RefereeVisualMath.rescueFrame(FixedStep.ticksToTime(elapsedTicks))
end

local function fromCfArray(cf: { number }): Affine
	return { cf[4], cf[5], cf[6], cf[1], cf[7], cf[8], cf[9], cf[2], cf[10], cf[11], cf[12], cf[3] }
end

local function inv(m: Affine): Affine
	return SpmClipMath.inverse(m)
end

local cachedRig: Rig? = nil

function RefereeVisualMath.newRig(): Rig
	if cachedRig ~= nil then
		return cachedRig
	end
	local body = RefereeAnimData.body
	local light = RefereeAnimData.light
	local rest = RefereeAnimData.boneRest
	local scale = RefereeAnimData.config.scale

	local restByName: { [string]: { name: string, parent: string, cf: { number } } } = {}
	for _, b in rest.bones do
		restByName[b.name] = b
	end
	local indexByName: { [string]: number } = {}
	for j, n in body.names do
		indexByName[n] = j
	end

	-- Importer rest worlds, part-local: B_root, B_parent * B_child, ...
	local restWorld: { Affine } = {}
	local function resolveRest(j: number): Affine
		local cached = restWorld[j]
		if cached ~= nil then
			return cached
		end
		local b = restByName[body.names[j]]
		assert(b ~= nil, "boneRest is missing " .. body.names[j])
		local localMat = fromCfArray(b.cf)
		local world = if b.parent == "" then localMat else SpmClipMath.mul(resolveRest(indexByName[b.parent]), localMat)
		restWorld[j] = world
		return world
	end
	local restWorldInv: { Affine } = {}
	for j = 1, #body.names do
		restWorldInv[j] = inv(resolveRest(j))
	end

	local bindWorlds = SpmClipMath.jointWorlds(body.parents, body.bind, 0)
	local bindWorldInv: { Affine } = {}
	for j = 1, #bindWorlds do
		bindWorldInv[j] = inv(bindWorlds[j])
	end
	local lightBind = SpmClipMath.jointWorlds(light.parents, light.bind, 0)

	local c = rest.partCenter
	-- G x = (-s x, s y, s z) - partCenter; H x = (s x, s y, -s z)
	local toPart: Affine = { -scale, 0, 0, -c[1], 0, scale, 0, -c[2], 0, 0, scale, -c[3] }
	local toNode: Affine = { scale, 0, 0, 0, 0, scale, 0, 0, 0, 0, -scale, 0 }
	local rig: Rig = {
		boneNames = body.names :: { string },
		parents = body.parents :: { number },
		restWorld = restWorld,
		restWorldInv = restWorldInv,
		bindWorldInv = bindWorldInv,
		lightBindInv = inv(lightBind[1]),
		toPart = toPart,
		fromPart = inv(toPart),
		toNode = toNode,
		fromNode = inv(toNode),
	}
	cachedRig = rig
	return rig
end

export type ClipName = "bind" | "start" | "rescue"

-- `Bone.Transform` of every body bone (same order as `rig.boneNames`) at keyframe position `frame`.
function RefereeVisualMath.boneTransforms(rig: Rig, clip: ClipName, frame: number): { Affine }
	local body = RefereeAnimData.body
	local data = if clip == "bind" then body.bind elseif clip == "start" then body.start else body.rescue
	local worlds = SpmClipMath.jointWorlds(rig.parents, data, frame)
	local count = #rig.boneNames
	local deform: { Affine } = {}
	for j = 1, count do
		local skin = SpmClipMath.mul(worlds[j], rig.bindWorldInv[j])
		deform[j] = SpmClipMath.mul(rig.toPart, SpmClipMath.mul(skin, rig.fromPart))
	end
	local out: { Affine } = {}
	for j = 1, count do
		local parent = rig.parents[j]
		local parentInv = if parent == 0 then nil else inv(deform[parent])
		local inner = if parentInv == nil then deform[j] else SpmClipMath.mul(parentInv, deform[j])
		out[j] = SpmClipMath.mul(rig.restWorldInv[j], SpmClipMath.mul(inner, rig.restWorld[j]))
	end
	return out
end

-- Rigid motion of the traffic-light mesh in the referee node frame (Roblox axes): H * S_Bone(frame) * H^-1. Apply it
-- as `nodeCf * motion * partRestCf`. The keyed scale of `Bone` is also in the matrix; see `lightScale`.
function RefereeVisualMath.lightMotion(rig: Rig, clip: ClipName, frame: number): Affine
	local light = RefereeAnimData.light
	local data = if clip == "bind" then light.bind elseif clip == "start" then light.start else light.rescue
	local worlds = SpmClipMath.jointWorlds(light.parents, data, frame)
	local skin = SpmClipMath.mul(worlds[1], rig.lightBindInv)
	return SpmClipMath.mul(rig.toNode, SpmClipMath.mul(skin, rig.fromNode))
end

-- Uniform scale of an affine's linear part (1 for a pure rigid motion).
function RefereeVisualMath.lightScale(m: Affine): number
	return math.sqrt(m[1] * m[1] + m[5] * m[5] + m[9] * m[9])
end

-- Affine -> the twelve arguments of `CFrame.new(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)`.
function RefereeVisualMath.cframeComponents(m: Affine): { number }
	return { m[4], m[8], m[12], m[1], m[2], m[3], m[5], m[6], m[7], m[9], m[10], m[11] }
end

-- Rotation angle (radians) of an affine's linear part, used to read how far a bone is bent.
function RefereeVisualMath.rotationAngle(m: Affine): number
	local trace = m[1] + m[6] + m[11]
	return math.acos(math.clamp((trace - 1.0) / 2.0, -1.0, 1.0))
end

export type Placement = {
	-- Kart-local Roblox offset in metres of the referee at the start (referee.xml start-offset, z negated).
	x: number,
	y: number,
	z: number,
	-- `CFrame.Angles(0, yawRad, 0)` that points the bird's face (+Z in STK, -Z in Roblox) at the kart.
	yawRad: number,
}

-- referee.cpp:L90-L93: yaw = start-rotation.y + atan2(offset.x, offset.z); an Irrlicht Euler Y of theta is Roblox -theta.
function RefereeVisualMath.startPlacement(): Placement
	local c = RefereeAnimData.config
	local o, r = c.startOffset, c.startRotation
	local angleToKartDeg = math.deg(math.atan2(o[1], o[3]))
	return { x = o[1], y = o[2], z = -o[3], yawRad = -math.rad(r[2] + angleToKartDeg) }
end

return table.freeze(RefereeVisualMath)
