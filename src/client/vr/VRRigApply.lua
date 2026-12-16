--!strict
-- src/client/vr/VRRigApply.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Poses a kart's driver from a VR pose: torso lean / twist, head
-- orientation, two-bone arm IK to the controllers and finger curl, by writing `Bone.Transform` after KartAnimator has
-- written the STK animation. Only upper-body joints are ever written (VRRules.isLockedJoint): the pelvis and legs stay
-- exactly where the kart animation puts them, so the driver never leaves the seat.
--
-- Kart skeletons are mostly flat (every Bone a direct child of the mesh), so nothing here relies on the Bone hierarchy.
-- Each driven bone gets an absolute world CFrame computed from its REST world CFrame (`part.CFrame * rest-in-part`) and
-- a rigid delta of its group (torso, head, hand); `Bone.Transform` is then the CFrame from where its parent actually is
-- to that target, which is exact for flat and hierarchical rigs alike.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local KartAnimator = require("../kart/KartAnimator")
local VRIK = require(Shared.vr.VRIK)
local VRPose = require(Shared.vr.VRPose)
local VRRules = require(Shared.vr.VRRules)
local VRTuning = require(Shared.vr.VRTuning)

local VRRigApply = {}

export type FingerBone = {
	bone: Bone,
	axis: Vector3, -- curl axis in the bone's own rest frame
	maxRad: number,
}

export type ArmRig = {
	isLeft: boolean,
	restX: number, -- kart-local X of the hand at rest (decides left / right)
	upper: Bone,
	lower: Bone,
	hand: Bone,
	upperLen: number,
	lowerLen: number,
	thumb: { FingerBone },
	index: { FingerBone },
	grip: { FingerBone },
}

export type Rig = {
	class: VRRules.RigClass,
	animator: KartAnimator.Animator?,
	head: Bone?,
	torso: Bone?,
	arms: { ArmRig },
	torsoFollowers: { Bone }, -- shoulders and the like
	headFollowers: { Bone }, -- eyes, jaw, mouth ...
	owner: { [Bone]: BasePart? },
	restInPart: { [Bone]: CFrame? },
	seatLocal: Vector3, -- kart-local eye anchor
	wheelLocal: Vector3, -- kart-local steering wheel centre
	hasOwnWheel: boolean,
	touchedJoints: { number },
	jointOfBone: { [Bone]: number },
	driverParts: { BasePart },
	applied: boolean,
	driverHidden: boolean,
}

local CURL_MAX_RAD = {
	thumb = { math.rad(25), math.rad(55), math.rad(50) },
	index = { math.rad(70), math.rad(85), math.rad(60) },
	grip = { math.rad(75), math.rad(90), math.rad(60) },
}

-- Rotation taking unit vector a onto unit vector b.
local function rotationBetween(a: Vector3, b: Vector3): CFrame
	local dot = math.clamp(a:Dot(b), -1, 1)
	if dot > 0.999999 then
		return CFrame.identity
	end
	local axis = a:Cross(b)
	if axis.Magnitude < 1e-6 then
		-- Opposite: any perpendicular axis.
		local perp = if math.abs(a.X) < 0.9 then Vector3.xAxis else Vector3.yAxis
		axis = a:Cross(perp)
	end
	return CFrame.fromAxisAngle(axis.Unit, math.acos(dot))
end

local function restChain(bone: Bone, cache: { [Bone]: CFrame? }): CFrame
	local cached = cache[bone]
	if cached ~= nil then
		return cached
	end
	local parent = bone.Parent
	local result = if parent ~= nil and parent:IsA("Bone") then restChain(parent, cache) * bone.CFrame else bone.CFrame
	cache[bone] = result
	return result
end

local function toVec(v: Vector3): VRIK.Vec3
	return { x = v.X, y = v.Y, z = v.Z }
end

local function fromVec(v: VRIK.Vec3): Vector3
	return Vector3.new(v.x, v.y, v.z)
end

-- Build the rig description of a local or remote kart visual. `visual` needs `.model`, `.staticParts`, `.animator`,
-- `.kartHeightM` (KartPresentation.VisualKart). Cheap enough to call once per kart; cache the result.
function VRRigApply.create(visual: any): Rig
	local animator = visual.animator
	local skeleton = if animator ~= nil then animator.skeleton else nil
	local localCfOfPart: { [BasePart]: CFrame? } = {}
	for _, sp in visual.staticParts do
		localCfOfPart[sp.part] = sp.localCf
	end

	local rig: Rig = {
		class = "characterless",
		animator = animator,
		head = nil,
		torso = nil,
		arms = {},
		torsoFollowers = {},
		headFollowers = {},
		owner = {},
		restInPart = {},
		seatLocal = Vector3.zero,
		wheelLocal = Vector3.zero,
		hasOwnWheel = false,
		touchedJoints = {},
		jointOfBone = {},
		driverParts = {},
		applied = false,
		driverHidden = false,
	}

	local hasDriverGroup = false
	if animator ~= nil then
		for part, group in animator.partGroup do
			if group == "driver" then
				hasDriverGroup = true
				table.insert(rig.driverParts, part)
			end
		end
	end

	-- Characterless default seat from the model's own size (kart-local, -Z forward).
	local heightStuds = math.max(visual.kartHeightM or 1.0, 0.6)
	local _, extents = visual.model:GetBoundingBox()
	local lengthStuds = math.max(extents.Z, 1.0)
	local defaultSeat =
		Vector3.new(0, heightStuds * VRTuning.SEAT_HEIGHT_FRACTION, lengthStuds * VRTuning.SEAT_REAR_FRACTION)
	rig.seatLocal = defaultSeat
	rig.wheelLocal = defaultSeat
		+ Vector3.new(0, -VRTuning.CHARACTERLESS_WHEEL_DOWN, -VRTuning.CHARACTERLESS_WHEEL_FORWARD)

	if skeleton == nil then
		rig.class = VRRules.classifyWithoutSkeleton(hasDriverGroup)
		return rig
	end

	local rows = skeleton.data.joints
	local analysis = VRRules.analyze(rows, hasDriverGroup)
	rig.class = analysis.class
	local boneOfJoint: { [number]: Bone? } = {}
	for _, binding in skeleton.bindings do
		boneOfJoint[binding.joint] = binding.bone
		rig.jointOfBone[binding.bone] = binding.joint
		local part = binding.bone:FindFirstAncestorWhichIsA("BasePart")
		if part ~= nil then
			rig.owner[binding.bone] = part
		end
	end

	local function restKart(bone: Bone): CFrame?
		local part = rig.owner[bone]
		local partCf = if part ~= nil then localCfOfPart[part] else nil
		if partCf == nil then
			return nil
		end
		return partCf * restChain(bone, rig.restInPart)
	end

	local function touch(joint: number)
		if table.find(rig.touchedJoints, joint) == nil then
			table.insert(rig.touchedJoints, joint)
		end
	end

	local headBone: Bone? = if analysis.head ~= nil then boneOfJoint[analysis.head] else nil
	if analysis.head ~= nil and headBone ~= nil then
		local headRest = restKart(headBone)
		if headRest ~= nil then
			rig.head = headBone
			rig.seatLocal = headRest.Position + Vector3.new(0, VRTuning.EYE_UP, -VRTuning.EYE_FORWARD)
			touch(analysis.head)
		end
	end
	if rig.head == nil and rig.class ~= "characterless" then
		rig.class = if hasDriverGroup then "rigidDriver" else "characterless"
	end
	if analysis.torso ~= nil and boneOfJoint[analysis.torso] ~= nil then
		rig.torso = boneOfJoint[analysis.torso]
		touch(analysis.torso)
	end
	for _, joint in analysis.shoulders do
		local bone = boneOfJoint[joint]
		if bone ~= nil then
			table.insert(rig.torsoFollowers, bone)
			touch(joint)
		end
	end
	for _, joint in analysis.headFollowers do
		local bone = boneOfJoint[joint]
		if bone ~= nil and bone ~= rig.head then
			table.insert(rig.headFollowers, bone)
			touch(joint)
		end
	end

	local steerJoint = VRRules.findSteeringJoint(rows)
	local steerBone: Bone? = if steerJoint ~= nil then boneOfJoint[steerJoint] else nil
	if steerBone ~= nil then
		local steerRest = restKart(steerBone)
		if steerRest ~= nil then
			rig.wheelLocal = steerRest.Position
			rig.hasOwnWheel = true
		end
	end

	if rig.class == "ik" then
		local built: { ArmRig } = {}
		for _, chain in analysis.chains do
			local upper, lower, hand = boneOfJoint[chain.upper], boneOfJoint[chain.lower], boneOfJoint[chain.hand]
			if upper ~= nil and lower ~= nil and hand ~= nil then
				local upperRest, lowerRest, handRest = restKart(upper), restKart(lower), restKart(hand)
				if upperRest ~= nil and lowerRest ~= nil and handRest ~= nil then
					local upperLen = (lowerRest.Position - upperRest.Position).Magnitude
					local lowerLen = (handRest.Position - lowerRest.Position).Magnitude
					if upperLen > 1e-3 and lowerLen > 1e-3 then
						table.insert(built, {
							isLeft = false,
							restX = handRest.Position.X,
							upper = upper,
							lower = lower,
							hand = hand,
							upperLen = upperLen,
							lowerLen = lowerLen,
							thumb = {},
							index = {},
							grip = {},
						})
					end
				end
			end
		end
		if #built >= 2 then
			table.sort(built, function(a: ArmRig, b: ArmRig): boolean
				return a.restX < b.restX
			end)
			-- The two arms nearest the sides: the first is the left, the last the right.
			local leftArm, rightArm = built[1], built[#built]
			leftArm.isLeft = true
			rightArm.isLeft = false
			built = { leftArm, rightArm }
			for _, arm in built do
				local handJoint = rig.jointOfBone[arm.hand] :: number
				local groups = analysis.fingers[handJoint]
				if groups ~= nil then
					arm.thumb, arm.index, arm.grip = VRRigApply.buildFingers(rig, groups, boneOfJoint, arm)
				end
				touch(rig.jointOfBone[arm.upper] :: number)
				touch(rig.jointOfBone[arm.lower] :: number)
				touch(handJoint)
				for _, group in { arm.thumb, arm.index, arm.grip } do
					for _, f in group do
						touch(rig.jointOfBone[f.bone] :: number)
					end
				end
			end
			rig.arms = built
		else
			rig.class = "headOnly"
		end
	end
	return rig
end

-- Curl axes of one hand's fingers. The palm normal is perpendicular to the finger direction and to the thumb side,
-- signed by handedness (left: f x t, right: -(f x t)); every segment curls toward it about (segment direction x normal).
function VRRigApply.buildFingers(
	rig: Rig,
	groups: VRRules.Fingers,
	boneOfJoint: { [number]: Bone? },
	arm: ArmRig
): ({ FingerBone }, { FingerBone }, { FingerBone })
	local function restPos(bone: Bone): Vector3
		return restChain(bone, rig.restInPart).Position
	end
	local handPos = restPos(arm.hand)
	local palm = Vector3.new(0, -1, 0)
	local fingerBone = boneOfJoint[groups.index[1] or groups.grip[1] or 0]
	local thumbBone = boneOfJoint[groups.thumb[1] or 0]
	if fingerBone ~= nil and thumbBone ~= nil then
		local f = restPos(fingerBone) - handPos
		local t = restPos(thumbBone) - restPos(fingerBone)
		local n = f:Cross(t)
		if n.Magnitude > 1e-7 then
			palm = if arm.isLeft then n.Unit else -n.Unit
		end
	end
	local forearmDir = handPos - restPos(arm.lower)

	local function build(joints: { number }, maxes: { number }): { FingerBone }
		local out: { FingerBone } = {}
		-- A finger modelled with a bend keeps curling the way it already bends: the hinge axis is the rest bend's own
		-- (hand -> knuckle) x (knuckle -> next joint). Straight fingers fall back to the palm-normal heuristic.
		local bendAxis: Vector3? = nil
		local first, second = boneOfJoint[joints[1] or 0], boneOfJoint[joints[2] or 0]
		if first ~= nil and second ~= nil then
			local incoming = restPos(first) - handPos
			local outgoing = restPos(second) - restPos(first)
			local cross = incoming:Cross(outgoing)
			if incoming.Magnitude > 1e-6 and outgoing.Magnitude > 1e-6 then
				if cross.Magnitude / (incoming.Magnitude * outgoing.Magnitude) > 0.12 then
					bendAxis = cross.Unit
				end
			end
		end
		for order, joint in joints do
			local bone = boneOfJoint[joint]
			if bone ~= nil then
				local rest = restChain(bone, rig.restInPart)
				local nextBone = boneOfJoint[joints[order + 1] or 0]
				local previousBone = boneOfJoint[joints[order - 1] or 0]
				local aim: Vector3
				if nextBone ~= nil then
					aim = restPos(nextBone) - rest.Position
				elseif previousBone ~= nil then
					aim = rest.Position - restPos(previousBone)
				else
					aim = rest.Position - handPos
				end
				if aim.Magnitude < 1e-6 then
					aim = forearmDir
				end
				local axisWorld = bendAxis or aim.Unit:Cross(palm)
				if axisWorld.Magnitude > 1e-5 then
					table.insert(out, {
						bone = bone,
						axis = rest.Rotation:VectorToObjectSpace(axisWorld.Unit),
						maxRad = maxes[math.min(order, #maxes)],
					})
				end
			end
		end
		return out
	end
	return build(groups.thumb, CURL_MAX_RAD.thumb),
		build(groups.index, CURL_MAX_RAD.index),
		build(groups.grip, CURL_MAX_RAD.grip)
end

-- Writing ---------------------------------------------------------------------------------------------------------------

-- Where a bone's parent actually is this frame: driven bones at their target, everything else from its own Transform.
local function ownerCf(rig: Rig, bone: Bone): CFrame
	local part = rig.owner[bone]
	return if part ~= nil then part.CFrame else CFrame.identity
end

local function actualWorld(rig: Rig, bone: Bone, worldOf: { [Bone]: CFrame? }): CFrame
	local known = worldOf[bone]
	if known ~= nil then
		return known
	end
	local parent = bone.Parent
	local base = if parent ~= nil and parent:IsA("Bone")
		then actualWorld(rig, parent, worldOf) * bone.CFrame
		else ownerCf(rig, bone) * bone.CFrame
	local result = base * bone.Transform
	worldOf[bone] = result
	return result
end

-- Make `bone` sit at the absolute world CFrame `target`.
local function place(rig: Rig, bone: Bone, target: CFrame, worldOf: { [Bone]: CFrame? })
	local parent = bone.Parent
	local parentWorld = if parent ~= nil and parent:IsA("Bone")
		then actualWorld(rig, parent, worldOf)
		else ownerCf(rig, bone)
	local base = parentWorld * bone.CFrame
	bone.Transform = base:ToObjectSpace(target)
	worldOf[bone] = target
end

local function restWorld(rig: Rig, bone: Bone): CFrame
	return ownerCf(rig, bone) * restChain(bone, rig.restInPart)
end

local function eulerCf(rot: { number }): CFrame
	return CFrame.fromEulerAnglesYXZ(math.rad(rot[2]), math.rad(rot[1]), math.rad(rot[3]))
end

-- The kart-local rotation of the pose (YXZ: yaw, pitch, roll degrees).
VRRigApply.eulerToRotation = eulerCf

-- Pose the driver. `originCf` is the kart visual's origin; `pose` is already sanitised. `hideHead` sinks the head
-- (local VR player only, so the camera never sits inside it).
function VRRigApply.apply(rig: Rig, pose: VRPose.Pose, originCf: CFrame, hideHead: boolean)
	if rig.class ~= "ik" and rig.class ~= "headOnly" then
		return
	end
	local worldOf: { [Bone]: CFrame? } = {}
	local rotation = originCf.Rotation

	-- Torso: a rotation about the torso joint carried by everything that rides on it (shoulders, arm bases, head).
	local torsoDelta = CFrame.identity
	local torso = rig.torso
	if torso ~= nil then
		local t = VRPose.torsoFor(pose)
		local kartDelta = CFrame.fromEulerAnglesYXZ(math.rad(t.leanDeg), math.rad(t.twistDeg), math.rad(t.sideDeg))
		local rest = restWorld(rig, torso)
		local about = CFrame.new(rest.Position)
		torsoDelta = about * (rotation * kartDelta * rotation:Inverse()) * about:Inverse()
		place(rig, torso, torsoDelta * rest, worldOf)
	end
	for _, bone in rig.torsoFollowers do
		place(rig, bone, torsoDelta * restWorld(rig, bone), worldOf)
	end

	local head = rig.head
	if head ~= nil then
		local rest = torsoDelta * restWorld(rig, head)
		local desired = rest
		if pose.headTracked then
			local kartRestRot = rotation:Inverse() * rest.Rotation
			desired = CFrame.new(rest.Position) * (rotation * eulerCf(pose.head) * kartRestRot)
		end
		if hideHead then
			desired = desired + (-originCf.UpVector * VRTuning.LOCAL_HEAD_SINK)
		end
		place(rig, head, desired, worldOf)
		local delta = desired * restWorld(rig, head):Inverse()
		for _, bone in rig.headFollowers do
			place(rig, bone, delta * restWorld(rig, bone), worldOf)
		end
	end

	for _, arm in rig.arms do
		local hand = if arm.isLeft then pose.left else pose.right
		if not hand.tracked then
			continue
		end
		local upperRest = torsoDelta * restWorld(rig, arm.upper)
		local lowerRest = torsoDelta * restWorld(rig, arm.lower)
		local handRest = torsoDelta * restWorld(rig, arm.hand)
		local shoulder = upperRest.Position
		local target = originCf:PointToWorldSpace(rig.seatLocal + Vector3.new(hand.pos[1], hand.pos[2], hand.pos[3]))
		local side = if arm.isLeft then -1 else 1
		local pole = originCf:VectorToWorldSpace(Vector3.new(side * 0.45, -1, 0.35))
		local sol = VRIK.solveTwoBone(toVec(shoulder), toVec(target), arm.upperLen, arm.lowerLen, toVec(pole))
		local elbow, wrist = fromVec(sol.elbow), fromVec(sol.hand)

		local swingUpper = rotationBetween((lowerRest.Position - shoulder).Unit, (elbow - shoulder).Unit)
		place(rig, arm.upper, CFrame.new(shoulder) * swingUpper * upperRest.Rotation, worldOf)
		local forearmRest = swingUpper * (handRest.Position - lowerRest.Position)
		local swingLower = rotationBetween(forearmRest.Unit, (wrist - elbow).Unit)
		local lowerRot = swingLower * swingUpper
		place(rig, arm.lower, CFrame.new(elbow) * lowerRot * lowerRest.Rotation, worldOf)
		local handDesired = CFrame.new(wrist) * lowerRot * handRest.Rotation
		place(rig, arm.hand, handDesired, worldOf)

		-- Fingers ride on the hand and curl toward the palm; segments compound from the hand outward.
		local handDelta = handDesired * restWorld(rig, arm.hand):Inverse()
		local curls = hand.curl
		for index, group in { arm.thumb, arm.index, arm.grip } do
			local amount = curls[index]
			local previousRest: CFrame? = nil
			local previousTarget: CFrame? = nil
			for _, finger in group do
				local rest = restWorld(rig, finger.bone)
				local base = if previousRest ~= nil and previousTarget ~= nil
					then previousTarget * previousRest:Inverse() * rest
					else handDelta * rest
				local fingerTarget = base * CFrame.fromAxisAngle(finger.axis, finger.maxRad * amount)
				place(rig, finger.bone, fingerTarget, worldOf)
				previousRest, previousTarget = rest, fingerTarget
			end
		end
	end
	rig.applied = true
end

-- Hide / show a rigid (bone-less) driver for the local VR player: the whole driver group is made invisible to this
-- client only (LocalTransparencyModifier never replicates).
function VRRigApply.setRigidDriverHidden(rig: Rig, hidden: boolean)
	if rig.driverHidden == hidden then
		return
	end
	rig.driverHidden = hidden
	for _, part in rig.driverParts do
		part.LocalTransparencyModifier = if hidden then 1 else 0
	end
end

-- Give every joint the VR pose touched back to the kart animation.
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
	for _, joint in rig.touchedJoints do
		skeleton.pose.changed[joint] = true
	end
	KartAnimator.flushBones(animator)
end

return VRRigApply
