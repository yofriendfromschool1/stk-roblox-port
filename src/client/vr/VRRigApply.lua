--!strict
-- src/client/vr/VRRigApply.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_avatar.cpp:L244-L300 (scan), L580-L688 (targets, straight frame, eye
-- anchor) and L712-L738 (onPose). Applies VRArmSolve to a kart visual's Bones, after KartAnimator has written the STK
-- animation, so the driver's own mesh and textures follow the headset and controllers.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local KartAnimator = require("../kart/KartAnimator")
local KartSkeletonMath = require(Shared.kart.KartSkeletonMath)
local VRArmSolve = require(Shared.vr.VRArmSolve)
local VRKartCockpit = require(Shared.vr.VRKartCockpit)
local VRPose = require(Shared.vr.VRPose)
local VRRig = require(Shared.vr.VRRig)
local VRRules = require(Shared.vr.VRRules)
local VRTuning = require(Shared.vr.VRTuning)

local VRRigApply = {}

export type Wheel = { joint: number?, hub: Vector3, axis: Vector3, radius: number } -- skeleton space

export type Rig = {
	class: VRRules.RigClass,
	animator: KartAnimator.Animator?,
	result: VRRig.Result?,
	skeleton: VRArmSolve.Skeleton?,
	offset: Vector3, -- skeleton space -> kart-local
	fitResidual: number, -- how badly the bones disagree with that offset (diagnostics)
	straight: { number }?, -- animation deltas of the straight-ahead frame
	seatLocal: Vector3, -- kart-local eye anchor, before the Seat height setting
	wheelMesh: Wheel?, -- the model's own wheel (turned with the hands)
	driverPart: BasePart?,
	headOnlyParts: { BasePart }, -- hidden from the local driver only
	driverParts: { BasePart },
	hatParts: { BasePart }, -- seasonal holiday hats (hidden alongside local VR head)
	kartWidth: number,
	kartHeight: number,
	kartLength: number,
	dashFit: { distance: number, raise: number },
	arms: { { shoulder: Vector3, reach: number, side: number } }, -- kart-local, for placing a drawn wheel
	applied: boolean,
	hidden: boolean,
}

local function toVector(v: Vector3): vector
	return v :: any
end

local function restChain(bone: Bone, cache: { [Bone]: CFrame }): CFrame
	local cached: CFrame? = cache[bone]
	if cached ~= nil then
		return cached
	end
	local parent = bone.Parent
	local result = if parent ~= nil and parent:IsA("Bone") then restChain(parent, cache) * bone.CFrame else bone.CFrame
	cache[bone] = result
	return result
end

local function straightDeltas(data: KartSkeletonMath.Data): { number }?
	local frame = data.frames["straight"]
	if frame == nil then
		return nil
	end
	local out: { number } = {}
	for joint = 1, #data.joints do
		local o = (joint - 1) * 7
		out[o + 1], out[o + 2], out[o + 3], out[o + 4] = 0, 0, 0, 1
		out[o + 5], out[o + 6], out[o + 7] = 0, 0, 0
		local track = data.tracks[joint]
		if track ~= nil then
			KartSkeletonMath.sampleTrack(track, frame, out, o)
		end
	end
	return out
end

-- The kart's size in its own frame, from the body and wheel parts it is made of. (The model's bounding box would
-- also take in hidden effect parts parked far from the kart.)
local function extents(visual: any): Vector3
	local low, high = Vector3.zero, Vector3.zero
	local any = false
	local function add(cf: CFrame, size: Vector3)
		local r, u, l = cf.RightVector * size.X, cf.UpVector * size.Y, cf.LookVector * size.Z
		local half = Vector3.new(
			math.abs(r.X) + math.abs(u.X) + math.abs(l.X),
			math.abs(r.Y) + math.abs(u.Y) + math.abs(l.Y),
			math.abs(r.Z) + math.abs(u.Z) + math.abs(l.Z)
		) * 0.5
		low = if any then low:Min(cf.Position - half) else cf.Position - half
		high = if any then high:Max(cf.Position + half) else cf.Position + half
		any = true
	end
	for _, sp in visual.staticParts do
		if sp.part.Transparency < 0.99 then
			add(sp.localCf, sp.baseSize)
		end
	end
	for _, w in visual.wheels do
		if w.part.Transparency < 0.99 then
			add(CFrame.new(w.localPos), w.part.Size)
		end
	end
	return high - low
end

-- Build the rig description of a local or remote kart visual. `visual` needs `.model`, `.staticParts`, `.animator`,
-- `.kartHeightM`, `.kartId` (KartPresentation.VisualKart). Cache the result.
function VRRigApply.create(visual: any, kartId: string): Rig
	local animator = visual.animator
	local skeletonData = if animator ~= nil then animator.skeleton else nil
	local size = extents(visual)
	local height = math.max(visual.kartHeightM or 1.0, size.Y, 0.4)
	local length = math.max(size.Z, 0.6)
	local rig: Rig = {
		class = "characterless",
		animator = animator,
		result = nil,
		skeleton = nil,
		offset = Vector3.zero,
		fitResidual = 0,
		straight = nil,
		-- default seat from the model's own box (vr_camera.cpp:L86-L94)
		seatLocal = Vector3.new(
			0,
			math.max(VRTuning.EYE_MIN_HEIGHT, height * VRTuning.EYE_HEIGHT_FRACTION),
			length * VRTuning.EYE_REAR_FRACTION
		),
		wheelMesh = nil,
		driverPart = nil,
		headOnlyParts = {},
		driverParts = {},
		hatParts = {},
		kartWidth = math.max(size.X, 0.3),
		kartHeight = height,
		kartLength = length,
		dashFit = { distance = 1, raise = 0 },
		arms = {},
		applied = false,
		hidden = false,
	}
	local cockpit = VRKartCockpit[kartId]
	if cockpit ~= nil then
		rig.dashFit = cockpit.dash
	end

	if animator ~= nil then
		for part, group in animator.partGroup do
			if group == "driver" then
				table.insert(rig.driverParts, part)
				rig.driverPart = part
			end
		end
	end
	if skeletonData == nil or animator == nil then
		rig.class = VRRules.classify(nil, #rig.driverParts > 0)
		for _, d in visual.model:GetDescendants() do
			if d:IsA("BasePart") and d:GetAttribute("SeasonalHat") == true then
				table.insert(rig.hatParts, d)
				table.insert(rig.headOnlyParts, d)
				table.insert(rig.driverParts, d)
			end
		end
		return rig
	end

	local data = skeletonData.data
	local positions = VRRules.restPositions(data.joints)
	local result = VRRig.analyze(data.joints, positions)
	rig.result = result
	rig.class = VRRules.classify(result, #rig.driverParts > 0)
	rig.skeleton = VRArmSolve.skeleton(data.joints)
	rig.straight = straightDeltas(data)

	-- Skeleton space and the kart's frame differ by a translation: measure it from the bound bones.
	local localCfOfPart: { [BasePart]: CFrame } = {}
	for _, sp in visual.staticParts do
		localCfOfPart[sp.part] = sp.localCf
	end
	local cache: { [Bone]: CFrame } = {}
	local samples: { Vector3 } = {}
	for _, binding in skeletonData.bindings do
		local part = binding.bone:FindFirstAncestorWhichIsA("BasePart")
		local localCf = if part ~= nil then localCfOfPart[part] else nil
		if localCf ~= nil then
			local at = (localCf * restChain(binding.bone, cache)).Position
			local p = positions[binding.joint]
			table.insert(samples, at - Vector3.new(p[1], p[2], p[3]))
		end
	end
	if #samples > 0 then
		local sum = Vector3.zero
		for _, s in samples do
			sum += s
		end
		rig.offset = sum / #samples
		local worst = 0
		for _, s in samples do
			worst = math.max(worst, (s - rig.offset).Magnitude)
		end
		rig.fitResidual = worst
	end

	local worlds = VRArmSolve.worlds(rig.skeleton :: VRArmSolve.Skeleton, rig.straight)
	for side = 1, 2 do
		local arm = result.arms[side]
		if arm ~= nil and arm.elbow ~= nil and arm.wrist ~= nil then
			local S, E, H = worlds[arm.shoulder].p, worlds[arm.elbow].p, worlds[arm.wrist].p
			table.insert(rig.arms, {
				shoulder = (S :: any) + rig.offset,
				reach = vector.magnitude(E - S) + vector.magnitude(H - E),
				side = if side == 1 then -1 else 1,
			})
		end
	end

	local head = result.head
	if head ~= nil then
		local at = (worlds[head].p :: any) + rig.offset + Vector3.new(0, height * VRTuning.EYE_ABOVE_HEAD_FRACTION, 0)
		local sane = at.Y > math.max(0.3, height * 0.3)
			and at.Y < math.max(1.2, height * 1.6)
			and math.abs(at.X) < 0.5 * rig.kartWidth + 0.2
			and math.abs(at.Z) < length
		if sane then
			rig.seatLocal = at
		end
	end

	-- The visible steering wheel: measured offline for built-in karts, else the steering bone itself (add-ons).
	local measured = if cockpit ~= nil then cockpit.wheel else nil
	if measured ~= nil then
		local joint: number? = nil
		for i, row in data.joints do
			if row[1] == measured.joint then
				joint = i
			end
		end
		rig.wheelMesh = {
			joint = joint,
			hub = Vector3.new(measured.hub[1], measured.hub[2], measured.hub[3]),
			axis = Vector3.new(measured.axis[1], measured.axis[2], measured.axis[3]),
			radius = measured.radius,
		}
	elseif result.steer ~= nil then
		rig.wheelMesh = {
			joint = nil, -- its column is unknown, so it keeps turning with the animation
			hub = worlds[result.steer].p :: any,
			axis = Vector3.new(0, 0.55, 0.84),
			radius = 0.13,
		}
	end

	-- Parts skinned to nothing but the head (eyes, hair, hats) can be hidden outright for the local driver. A part
	-- also lists its joints' ancestors, for the hierarchy; those carry no weight in such a part.
	local headJoint: { [number]: boolean } = {}
	for _, j in result.headParts do
		headJoint[j] = true
	end
	local headAncestor: { [number]: boolean } = {}
	if head ~= nil then
		local p = data.joints[head][2] :: number
		while p > 0 and not headAncestor[p] do
			headAncestor[p] = true
			p = data.joints[p][2] :: number
		end
	end
	for partName, joints in data.parts do
		local part = visual.model:FindFirstChild(partName)
		if part ~= nil and part:IsA("BasePart") then
			local onlyHead, carriesHead = true, false
			for _, j in joints do
				carriesHead = carriesHead or headJoint[j] == true
				onlyHead = onlyHead and (headJoint[j] == true or headAncestor[j] == true)
			end
			if onlyHead and carriesHead then
				table.insert(rig.headOnlyParts, part)
			end
		end
	end
	for _, d in visual.model:GetDescendants() do
		if d:IsA("BasePart") and d:GetAttribute("SeasonalHat") == true then
			table.insert(rig.hatParts, d)
			table.insert(rig.headOnlyParts, d)
			table.insert(rig.driverParts, d)
		end
	end
	return rig
end

-- The eye anchor for this kart with the "Seat height" and "Seat forward" settings (metres) at rig scale `k`.
function VRRigApply.eye(rig: Rig, seatHeight: number, k: number, seatForward: number?): Vector3
	return rig.seatLocal + Vector3.new(0, seatHeight * k, -(seatForward or 0) * k)
end

-- A wheel OpenKart draws itself (the kart model has none) goes where the reference puts it, then comes towards the
-- driver until both rim sides are within the character's arm reach: several cartoon drivers have very short arms.
function VRRigApply.reachableWheel(rig: Rig, center: Vector3, radius: number): Vector3
	local arms = rig.arms
	if #arms == 0 then
		return center
	end
	local middle = Vector3.zero
	for _, arm in arms do
		middle += arm.shoulder / #arms
	end
	for _ = 1, 24 do
		local short = false
		for _, arm in arms do
			local grip = center + Vector3.new(arm.side * radius, 0, 0)
			short = short or (grip - arm.shoulder).Magnitude > arm.reach * 0.97 + VRArmSolve.WRIST_BACK
		end
		local toward = middle - center
		if not short or toward.Magnitude < radius then
			break
		end
		center += toward.Unit * 0.015
	end
	return center
end

-- The model's wheel in the kart's frame, when it is a plausible cockpit wheel for `eye` (vr_wheel.cpp:L176-L186).
function VRRigApply.kartWheel(rig: Rig, eye: Vector3, k: number): (Vector3?, number?)
	local wheel = rig.wheelMesh
	if wheel == nil then
		return nil, nil
	end
	local center = wheel.hub + rig.offset
	if center.Z < eye.Z and (center - eye).Magnitude < 0.8 * k then
		return center, math.clamp(wheel.radius, 0.09, 0.18)
	end
	return nil, nil
end

-- Writing ---------------------------------------------------------------------------------------------------------------

export type ApplyInput = {
	pose: VRPose.Pose,
	seatLocal: Vector3, -- kart-local anchor the pose's hands are relative to
	lean: Vector3?, -- kart-local shoulder shift
	hideHead: boolean, -- local driver
	turnHead: boolean, -- remote driver: the head follows the pose
	steerWheel: boolean, -- turn the model's wheel to the pose's angle
	pointing: boolean?, -- right hand is pointing at a menu / keyboard
}

-- Which animation deltas the driver is posed on top of: the straight frame while STK is only steering (its steering
-- frames would lean the driver by the physics steering, which a drift turns by itself) or when Kart animations is off,
-- else the running clip.
local function baseDeltas(rig: Rig): { number }
	local animator = rig.animator :: KartAnimator.Animator
	local skeleton = animator.skeleton :: KartAnimator.Skeleton
	local straight = rig.straight
	if not animator.enabled then
		return straight or skeleton.pose.out
	end
	local frames = skeleton.data.frames
	local frame = skeleton.pose.frame
	local left, right = frames["left"], frames["right"]
	if straight ~= nil and left ~= nil and right ~= nil then
		if frame >= math.min(left, right) - 0.01 and frame <= math.max(left, right) + 0.01 then
			return straight
		end
	end
	return skeleton.pose.out
end

local function quatOf(cf: CFrame): VRArmSolve.Quat
	local _, _, _, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf:GetComponents()
	return KartSkeletonMath.quatFromMatrix(r00, r01, r02, r10, r11, r12, r20, r21, r22)
end

function VRRigApply.apply(rig: Rig, input: ApplyInput)
	local animator = rig.animator
	local solveSkeleton = rig.skeleton
	local result = rig.result
	if animator == nil or animator.skeleton == nil or solveSkeleton == nil or result == nil then
		return
	end
	local skeleton = animator.skeleton :: KartAnimator.Skeleton
	local pose = input.pose

	-- the driver group's overlay (lean, boost, landing) moves the whole part under the targets
	local overlay = if animator.enabled and rig.driverPart ~= nil
		then KartAnimator.offsetFor(animator, rig.driverPart) or CFrame.identity
		else CFrame.identity
	local toSkeleton = overlay:Inverse()
	local function point(kartLocal: Vector3): vector
		return toVector(toSkeleton:PointToWorldSpace(kartLocal) - rig.offset)
	end
	local function direction(v: Vector3): vector
		return toVector(toSkeleton:VectorToWorldSpace(v))
	end

	local targets: { [number]: VRArmSolve.Target? } = {}
	for side, hand in { pose.left, pose.right } do
		if hand.tracked then
			local rotation =
				CFrame.fromEulerAnglesYXZ(math.rad(hand.rot[2]), math.rad(hand.rot[1]), math.rad(hand.rot[3]))
			local grip = if hand.onWheel then 1 else hand.grip
			local isPointing = input.pointing == true and side == 2 and not hand.onWheel
			local thumbCurl = if isPointing then math.max(grip * 0.55, 0.35) else grip * 0.55
			local indexCurl = if hand.onWheel
				then math.max(hand.trigger, 0.9)
				elseif isPointing then math.max(hand.trigger * 0.6, 0.05)
				else math.max(hand.trigger, if hand.trigger > 0.02 then 0.3 else 0)
			local lowerCurl = if isPointing then math.max(grip, 0.72) else grip
			local outward = if side == 1 then -1 else 1
			targets[side] = {
				pos = point(input.seatLocal + Vector3.new(hand.pos[1], hand.pos[2], hand.pos[3])),
				fwd = direction(rotation.LookVector),
				up = direction(rotation.UpVector),
				pole = direction(Vector3.new(outward * 0.7, -0.7, 0)),
				-- thumb, index, middle, ring, little (vr_input.cpp:L380-L384; Roblox has no capacitive touch)
				curl = {
					thumbCurl,
					indexCurl,
					lowerCurl,
					lowerCurl,
					lowerCurl,
				},
			}
		end
	end

	local headRotation: VRArmSolve.Quat? = nil
	if input.turnHead and pose.headTracked then
		local r = CFrame.fromEulerAnglesYXZ(math.rad(pose.head[2]), math.rad(pose.head[1]), math.rad(pose.head[3]))
		headRotation = quatOf(toSkeleton.Rotation * r * toSkeleton.Rotation:Inverse())
	end

	local wheel = rig.wheelMesh
	local solveInput: VRArmSolve.Input = {
		targets = targets,
		lean = if input.lean ~= nil then direction(input.lean) else nil,
		headRotation = headRotation,
		headSink = if input.hideHead then VRTuning.LOCAL_HEAD_SINK else nil,
		wheel = if input.steerWheel
				and wheel ~= nil
				and wheel.joint ~= nil
			then {
				joint = wheel.joint,
				hub = toVector(wheel.hub),
				axis = toVector(wheel.axis),
				angleDeg = pose.wheelDeg,
			}
			else nil,
	}
	local base = baseDeltas(rig)
	local posed = VRArmSolve.solve(solveSkeleton, result, base, solveInput)
	for _, b in skeleton.bindings do
		local d = posed[b.joint] or VRArmSolve.baseDelta(base, b.joint)
		local qx, qy, qz, qw, tx, ty, tz =
			KartSkeletonMath.boneTransform(b.qx, b.qy, b.qz, b.qw, d[1], d[2], d[3], d[4], d[5], d[6], d[7])
		b.bone.Transform = CFrame.new(tx, ty, tz, qx, qy, qz, qw)
	end
	rig.applied = true
end

-- Hide the local driver's own head (or, without bones, the whole driver) from this client only:
-- LocalTransparencyModifier never replicates, so other players and their mirrors still see it.
function VRRigApply.setLocalHidden(rig: Rig, hidden: boolean)
	if rig.hidden == hidden then
		return
	end
	rig.hidden = hidden
	local parts: { BasePart } = if rig.class == "rigidDriver"
		then rig.driverParts
		elseif #rig.headOnlyParts > 0 then rig.headOnlyParts
		else rig.hatParts
	for _, part in parts do
		part.LocalTransparencyModifier = if hidden then 1 else 0
	end
end

-- Give every joint back to the kart animation (or bind rest when Kart animations is off).
function VRRigApply.release(rig: Rig)
	if not rig.applied then
		return
	end
	rig.applied = false
	local animator = rig.animator
	if animator == nil or animator.skeleton == nil then
		return
	end
	local skeleton = animator.skeleton :: KartAnimator.Skeleton
	if not animator.enabled then
		for _, b in skeleton.bindings do
			b.bone.Transform = CFrame.identity
		end
		return
	end
	for _, b in skeleton.bindings do
		skeleton.pose.changed[b.joint] = true
	end
	KartAnimator.flushBones(animator)
end

return VRRigApply
