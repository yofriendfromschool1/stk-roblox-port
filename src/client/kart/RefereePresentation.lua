--!strict
-- src/client/kart/RefereePresentation.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/referee.cpp:L55-L324, data/models/referee.xml:L10-L18,
-- src/karts/rescue_animation.cpp:L162-L195, and src/states_screens/race_gui_base.cpp:L172-L186, L478-L518, L565-L575 (STK 1.5)
-- Skinned Thunderbird: the Ready/Set/Go start referee and the rescue bird. The wing animation is the real
-- `thunderbird.spm` skeleton (RefereeVisualMath drives the Roblox Bones), the traffic light a rigid part.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local FixedStep = require(Shared.sim.FixedStep)
local ItemEffectState = require(Shared.sim.ItemEffectState)
local ItemVisuals = require("../items/ItemVisuals")
local RaceState = require(Shared.sim.RaceState)
local RefereeAnimData = require(Shared.items.RefereeAnimData)
local RefereeVisualMath = require(Shared.race.RefereeVisualMath)
local StartRefereePose = require(Shared.race.StartRefereePose)
local Units = require(Shared.Units)

local RefereePresentation = {}

-- Verified CC-BY-SA 4.0 traffic_light.png UV-rolled variants (models/licenses.txt:L197-L200)
RefereePresentation.TRAFFIC_LIGHT_TEXTURES = table.freeze({
	[0] = "rbxassetid://116341572804380", -- READY (red)
	[1] = "rbxassetid://121128868153438", -- SET (amber)
	[2] = "rbxassetid://78001462400352", -- GO (green)
})

-- referee.cpp:L277-L289
RefereePresentation.LIGHT_COLORS = table.freeze({
	[0] = Color3.new(0.6, 0.0, 0.0),
	[1] = Color3.new(0.7, 0.23, 0.0),
	[2] = Color3.new(0.0, 0.6, 0.0),
})

RefereePresentation.LIGHT_RADIUS_M = 2.0 -- referee.cpp:L177 radius
RefereePresentation.LIGHT_ENERGY = 0.7 -- referee.cpp:L177 energy

RefereePresentation.RESCUE_HEIGHT_ABOVE_KART_M = 0.4 -- referee.cpp:L206

export type RescueBirdHandle = {
	bodyPart: MeshPart,
	localPos: Vector3,
	baseRot: CFrame,
	bones: { Bone },
}

export type StartRefereeHandle = {
	model: Model,
	subparts: { ItemVisuals.VisualSubpart },
	bodyPart: MeshPart?,
	trafficPart: MeshPart?,
	trafficSub: ItemVisuals.VisualSubpart?,
	pointLight: PointLight?,
	bones: { Bone },
	lastRsg: number,
}

-- The start referee lives for the whole client session: the model is created lazily (the item template may not
-- be hydrated yet), parented while the countdown runs and unparented afterwards.
export type StartReferee = {
	handle: StartRefereeHandle?,
	anchorCf: CFrame?, -- kart pose when the referee appeared (race_gui_base.cpp:L172-L186 reset())
	animStartSec: number?, -- render time the referee node was attached; drives the 25 fps loop
}

local function componentsToCFrame(c: { number }): CFrame
	return CFrame.new(c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8], c[9], c[10], c[11], c[12])
end

-- Roblox's importer made one Bone per skin joint; the rest frames it chose are the committed `boneRest` data.
-- The hydrated Body (KartAssetHydrator loads its Model asset, `KartSkinned`) already carries those Bones: the clone
-- keeps them and they are the ones that deform the mesh, so they are reused by name. A part that fell back to
-- CreateMeshPartAsync has none, and Bones created at runtime on it deform nothing (verified in Studio), so the
-- fallback below only keeps the pose maths from erroring.
local function buildBones(body: MeshPart): { Bone }
	local existing: { [string]: Bone } = {}
	for _, d in body:GetDescendants() do
		if d:IsA("Bone") then
			existing[d.Name] = d
		end
	end
	local rigNames = RefereeVisualMath.newRig().boneNames
	local complete = #rigNames > 0
	for _, name in rigNames do
		if not existing[name] then
			complete = false
			break
		end
	end
	if complete then
		local ordered: { Bone } = {}
		for j, name in rigNames do
			ordered[j] = existing[name]
		end
		return ordered
	end
	for _, d in body:GetChildren() do
		if d:IsA("Bone") then
			d:Destroy()
		end
	end
	local byName: { [string]: Bone } = {}
	for _, b in RefereeAnimData.boneRest.bones do
		local bone = Instance.new("Bone")
		bone.Name = b.name
		bone.CFrame = componentsToCFrame(b.cf)
		byName[b.name] = bone
	end
	for _, b in RefereeAnimData.boneRest.bones do
		local bone = byName[b.name]
		bone.Parent = if b.parent == "" then body else byName[b.parent]
	end
	local ordered: { Bone } = {}
	for j, name in RefereeVisualMath.newRig().boneNames do
		ordered[j] = byName[name]
	end
	return ordered
end

local function applyBoneTransforms(bones: { Bone }, transforms: { RefereeVisualMath.Affine })
	for j, bone in bones do
		bone.Transform = componentsToCFrame(RefereeVisualMath.cframeComponents(transforms[j]))
	end
end

function RefereePresentation.createRescueBird(parentModel: Model): RescueBirdHandle?
	local created = ItemVisuals.create("referee", "pickup")
	if created == nil then
		return nil
	end
	local bodySub: ItemVisuals.VisualSubpart? = nil
	for _, sub in created.subparts do
		if sub.part.Name == "Body" then
			bodySub = sub
		else
			sub.part:Destroy()
		end
	end
	if bodySub == nil then
		created.model:Destroy()
		return nil
	end
	local mp = bodySub.part
	mp.Name = "RescueBirdBody"
	mp.Transparency = 1.0
	mp.CanCollide = false
	mp.Anchored = true
	local bones = buildBones(mp)
	mp.Parent = parentModel
	created.model:Destroy()
	return {
		bodyPart = mp,
		localPos = bodySub.localPos,
		baseRot = bodySub.baseRot,
		bones = bones,
	}
end

-- referee.cpp:L192-L208 / L315-L324: a child of the kart node, `kart height + 0.4` above its origin, playing
-- frames 625-700 at 25 fps from the moment the rescue starts.
function RefereePresentation.updateRescueBird(
	bird: RescueBirdHandle?,
	kartOriginCf: CFrame,
	kartHeightM: number,
	rescueTicks: number,
	totalRescueTicks: number?
)
	if bird == nil then
		return
	end
	local totalT = totalRescueTicks or FixedStep.timeToTicks(ItemEffectState.RESCUE_DURATION_SEC)
	local frame = RefereeVisualMath.rescueFrameForTicks(rescueTicks, totalT)
	if frame == nil then
		bird.bodyPart.Transparency = 1.0
		return
	end
	applyBoneTransforms(bird.bones, RefereeVisualMath.boneTransforms(RefereeVisualMath.newRig(), "rescue", frame))
	local mountCf = kartOriginCf
		* CFrame.new(0, Units.metersToStuds(kartHeightM + RefereePresentation.RESCUE_HEIGHT_ABOVE_KART_M), 0)
	bird.bodyPart.CFrame = mountCf * CFrame.new(bird.localPos) * bird.baseRot
	bird.bodyPart.Transparency = 0.0
end

function RefereePresentation.newStartReferee(): StartReferee
	return { handle = nil, anchorCf = nil, animStartSec = nil }
end

local function createStartHandle(): StartRefereeHandle?
	local created = ItemVisuals.create("referee", "pickup")
	if created == nil then
		return nil
	end
	created.model.Name = "OpenKartStartReferee"
	created.model.Parent = nil
	local bodyPart: MeshPart? = nil
	local trafficPart: MeshPart? = nil
	local trafficSub: ItemVisuals.VisualSubpart? = nil
	local light: PointLight? = nil
	local bones: { Bone } = {}
	for _, sub in created.subparts do
		sub.part.CanCollide = false
		sub.part.Anchored = true
		if sub.part.Name == "Body" then
			bodyPart = sub.part
			bones = buildBones(sub.part)
		elseif sub.part.Name == "TrafficLight" then
			trafficPart = sub.part
			trafficSub = sub
			-- `traffic_light.png` uses STK's unlit shader (models/materials.xml) and referee.cpp:L266-L271 forces its
			-- colours to white. Neon is Roblox's closest unlit surface: the bulb texture shows at full brightness.
			sub.part.Material = Enum.Material.Neon
			local pl = Instance.new("PointLight")
			-- referee.cpp:L177: addLight(pos, energy 0.7, radius 2.0 m). The old Range 8 / Brightness 2 lit the whole
			-- road and the grid karts red during the countdown.
			pl.Range = RefereePresentation.LIGHT_RADIUS_M
			pl.Brightness = RefereePresentation.LIGHT_ENERGY
			pl.Color = RefereePresentation.LIGHT_COLORS[0]
			pl.Parent = sub.part
			light = pl
		end
	end
	return {
		model = created.model,
		subparts = created.subparts,
		bodyPart = bodyPart,
		trafficPart = trafficPart,
		trafficSub = trafficSub,
		pointLight = light,
		bones = bones,
		lastRsg = -1,
	}
end

-- Takes the referee off the scene and forgets its anchor, so the next race starts from a fresh grid position.
function RefereePresentation.hideStartReferee(ref: StartReferee)
	if ref.handle ~= nil and ref.handle.model.Parent ~= nil then
		ref.handle.model.Parent = nil
	end
	ref.anchorCf = nil
	ref.animStartSec = nil
end

function RefereePresentation.destroyStartReferee(ref: StartReferee)
	RefereePresentation.hideStartReferee(ref)
	if ref.handle ~= nil then
		ref.handle.model:Destroy()
		ref.handle = nil
	end
end

-- `kartCFrame` is the live kart pose; the referee itself hovers at the pose the kart had when it appeared (STK computes
-- `m_referee_pos` once in reset()) and only the height above it follows the kart's current up vector (L565-L575).
function RefereePresentation.updateStartReferee(
	ref: StartReferee,
	kartCFrame: CFrame,
	phase: RaceState.RacePhase,
	raceTick: number,
	dynamicLights: boolean,
	nowSec: number
)
	local pose = StartRefereePose.compute(phase, raceTick)
	if not pose.visible then
		RefereePresentation.hideStartReferee(ref)
		return
	end
	if ref.handle == nil then
		ref.handle = createStartHandle()
		if ref.handle == nil then
			return -- template not hydrated yet; try again next frame
		end
	end
	local handle = ref.handle :: StartRefereeHandle
	if handle.pointLight ~= nil then
		handle.pointLight.Enabled = dynamicLights
	end
	if handle.model.Parent ~= Workspace then
		handle.model.Parent = Workspace
	end
	if ref.anchorCf == nil then
		ref.anchorCf = kartCFrame
	end
	if ref.animStartSec == nil then
		ref.animStartSec = nowSec
	end
	local anchor = ref.anchorCf :: CFrame

	if pose.rsg ~= handle.lastRsg then
		handle.lastRsg = pose.rsg
		if handle.trafficPart ~= nil then
			handle.trafficPart.TextureID = RefereePresentation.TRAFFIC_LIGHT_TEXTURES[pose.rsg]
				or RefereePresentation.TRAFFIC_LIGHT_TEXTURES[0]
		end
		if handle.pointLight ~= nil then
			handle.pointLight.Color = RefereePresentation.LIGHT_COLORS[pose.rsg] or RefereePresentation.LIGHT_COLORS[0]
		end
	end

	-- start-offset in the anchor's frame, then up by the Ready/Set/Go height along the live kart normal.
	local place = RefereeVisualMath.startPlacement()
	local anchored = anchor
		* CFrame.new(Units.metersToStuds(place.x), Units.metersToStuds(place.y), Units.metersToStuds(place.z))
	local position = anchored.Position + kartCFrame.UpVector * Units.metersToStuds(pose.heightOffsetM)
	local refOrigin = CFrame.new(position) * anchor.Rotation * CFrame.Angles(0, place.yawRad, 0)

	-- 25 fps skeleton loop (referee.cpp:L183): the wings flap through Ready, Set, Go and the fly-away.
	local rig = RefereeVisualMath.newRig()
	local frame = RefereeVisualMath.startFrame(nowSec - (ref.animStartSec :: number))
	applyBoneTransforms(handle.bones, RefereeVisualMath.boneTransforms(rig, "start", frame))
	local motion =
		componentsToCFrame(RefereeVisualMath.cframeComponents(RefereeVisualMath.lightMotion(rig, "start", frame)))

	for _, sub in handle.subparts do
		if sub == handle.trafficSub then
			sub.part.CFrame = refOrigin * motion * CFrame.new(sub.localPos) * sub.baseRot
		else
			sub.part.CFrame = refOrigin * CFrame.new(sub.localPos) * sub.baseRot
		end
	end
end

return table.freeze(RefereePresentation)
