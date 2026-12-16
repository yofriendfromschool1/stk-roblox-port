--!strict
-- src/client/kart/KartAnimator.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_model.cpp:L1081-L1210, L1380-L1405 and src/karts/kart.cpp:L1060-L1090, L1765-L1793
-- (STK 1.5 rev 18627). Roblox side of the driver / steering animation.
--
-- Two paths share one state machine (KartAnimMath):
--   * skeleton: parts exported with real Roblox `Bone`s (tools/stk2rbx/kart_skin.py) are posed by
--     `KartSkeletonMath` every frame (`Bone.Transform`), so head, arms, steering wheel and tail follow STK's own
--     skinned animation. The hit / boost / landing overlays move the driver parts as one rigid group.
--   * rigid fit (fallback): kart parts without bones (a hydration failure, a stale add-on) are moved as one rigid piece
--     per sampled frame (KartAnimData), as before.
-- docs/decisions.md "Kart skeleton animation" and docs/divergences.md "Kart driver / steering animation".

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local KartAnimData = require(Shared.kart.KartAnimData)
local KartAnimMath = require(Shared.kart.KartAnimMath)
local KartAnimToggle = require(Shared.kart.KartAnimToggle)
local KartSkeletonMath = require(Shared.kart.KartSkeletonMath)
local KartTuning = require(Shared.KartTuning)

local KartAnimator = {}

-- Far karts step their state machine less often; the cached offsets are still applied every frame.
KartAnimator.NEAR_STUDS = 90
KartAnimator.FAR_STUDS = 180

export type Input = {
	finished: boolean,
	rank: number, -- 1-based position, used once to decide win / lose at the finish
	numKarts: number,
	hit: boolean,
}

export type BoneBinding = {
	bone: Bone,
	joint: number, -- 1-based index into the kart's skeleton data
	qx: number, -- fixed importer re-orientation Q of this bone
	qy: number,
	qz: number,
	qw: number,
}

export type Skeleton = {
	data: KartSkeletonMath.Data,
	pose: KartSkeletonMath.Pose,
	bindings: { BoneBinding },
	boneCount: number,
}

-- A part that is drawn only in some animation modes (attribute `ShowInModes`, e.g. Kiki's pen tablet: "win,lose").
export type ModeProp = {
	part: BasePart,
	modes: { [string]: boolean },
	shown: boolean,
}

export type Animator = {
	enabled: boolean, -- Options > Graphics > Kart animations; false = bones at rest, no per-frame work
	modeProps: { ModeProp },
	anim: KartAnimMath.KartAnim,
	state: KartAnimMath.State,
	partGroup: { [BasePart]: string },
	offsets: { [BasePart]: CFrame },
	skeleton: Skeleton?,
	lastY: number?,
	vyMps: number,
	onGround: boolean,
	frameCounter: number,
	pendingDt: number,
	steps: number, -- state-machine steps run (diagnostics / perf tests)
}

-- Rigid-fit fallback data ---------------------------------------------------------------------------------------

local function decodeAddonAnim(model: Model): (KartAnimMath.KartAnim?, { [BasePart]: string })
	local partGroup: { [BasePart]: string } = {}
	local json: string? = nil
	for _, child in model:GetChildren() do
		if child:IsA("BasePart") then
			local group = child:GetAttribute("KartAnimGroup")
			if type(group) == "string" then
				partGroup[child] = group
				local text = child:GetAttribute("KartAnimJson")
				if type(text) == "string" and text ~= "" then
					json = text
				end
			end
		end
	end
	if json == nil then
		return nil, partGroup
	end
	local ok, decoded = pcall(HttpService.JSONDecode, HttpService, json)
	if not ok or type(decoded) ~= "table" then
		return nil, partGroup
	end
	local groups: { [string]: KartAnimMath.Group } = {}
	local rawGroups = (decoded :: any).groups
	if type(rawGroups) ~= "table" then
		return nil, partGroup
	end
	for name, g in rawGroups do
		if type(g) == "table" and type(g.samples) == "table" and type(g.pivot) == "table" then
			groups[name] = { parts = {}, ok = g.ok or {}, pivot = g.pivot, samples = g.samples }
		end
	end
	local anim: KartAnimMath.KartAnim = {
		fps = (decoded :: any).fps or 25,
		frames = (decoded :: any).frames or {},
		groups = groups,
	}
	return anim, partGroup
end

-- Skeleton data ---------------------------------------------------------------------------------------------------

-- Add-on karts carry their table as chunked JSON string attributes on one skinned part (tools/stk2rbx/addon_sync.py);
-- AddonService copies them onto the template mesh with the rest of the placeholder attributes.
local function decodeAddonSkeleton(model: Model): KartSkeletonMath.Data?
	for _, holder in model:GetChildren() do
		local chunks = if holder:IsA("BasePart") then holder:GetAttribute("KartSkeletonChunks") else nil
		if type(chunks) == "number" and chunks >= 1 then
			local pieces: { string } = {}
			for i = 1, chunks do
				local piece = holder:GetAttribute("KartSkeletonJson" .. i)
				if type(piece) ~= "string" then
					return nil
				end
				pieces[i] = piece
			end
			local ok, decoded = pcall(HttpService.JSONDecode, HttpService, table.concat(pieces))
			if not ok then
				return nil
			end
			return KartSkeletonMath.fromDecoded(decoded)
		end
	end
	return nil
end

local builtinSkeletons: { [string]: KartSkeletonMath.Data? } = {}
local builtinRestQuats: { [any]: { KartSkeletonMath.Quat } } = {}

local function builtinSkeleton(key: string): KartSkeletonMath.Data?
	if builtinSkeletons[key] ~= nil then
		return builtinSkeletons[key]
	end
	local folder = Shared.kart:FindFirstChild("skeleton")
	local module = if folder ~= nil then folder:FindFirstChild(key) else nil
	if module == nil or not module:IsA("ModuleScript") then
		return nil
	end
	local ok, data = pcall(require, module)
	if not ok then
		warn("[OpenKart] kart skeleton " .. key .. " failed to load: " .. tostring(data))
		return nil
	end
	builtinSkeletons[key] = data :: any
	return data :: any
end

local function restQuatsOf(data: KartSkeletonMath.Data): { KartSkeletonMath.Quat }
	local cached = builtinRestQuats[data]
	if cached == nil then
		cached = KartSkeletonMath.restWorldQuats(data.joints)
		builtinRestQuats[data] = cached
	end
	return cached
end

-- Bone rotation relative to the MeshPart, accumulated up the Bone chain.
local function boneWorldCFrame(bone: Bone, cache: { [Bone]: CFrame }): CFrame
	local cached: CFrame? = cache[bone]
	if cached ~= nil then
		return cached
	end
	local parent = bone.Parent
	local result = if parent ~= nil and parent:IsA("Bone")
		then boneWorldCFrame(parent, cache) * bone.CFrame
		else bone.CFrame
	cache[bone] = result
	return result
end

local function bindPart(part: MeshPart, jointIndices: { number }, data: KartSkeletonMath.Data): { BoneBinding }
	local jointByName: { [string]: number } = {}
	for _, j in jointIndices do
		jointByName[data.joints[j][1] :: string] = j
	end
	local rest = restQuatsOf(data)
	local flip = if part:GetAttribute("ImportFlipY180") == false then { 0, 0, 0, 1 } else KartSkeletonMath.FLIP_Y180
	local cache: { [Bone]: CFrame } = {}
	local bindings: { BoneBinding } = {}
	for _, d in part:GetDescendants() do
		if d:IsA("Bone") then
			local j = jointByName[d.Name]
			if j ~= nil then
				local _, _, _, r00, r01, r02, r10, r11, r12, r20, r21, r22 = boneWorldCFrame(d, cache):GetComponents()
				local boneWorld = KartSkeletonMath.quatFromMatrix(r00, r01, r02, r10, r11, r12, r20, r21, r22)
				local q = KartSkeletonMath.correction(rest[j], boneWorld, flip)
				table.insert(bindings, { bone = d, joint = j, qx = q[1], qy = q[2], qz = q[3], qw = q[4] })
			end
		end
	end
	return bindings
end

-- Resolve the skeleton of `model`: data plus a binding for every imported `Bone` that matches a joint. nil when the
-- kart has no skeleton data or none of its parts kept their Bones (a failed hydration falls back to the rigid fit).
local function createSkeleton(model: Model, key: string): (Skeleton?, { [BasePart]: string }, KartAnimMath.KartAnim?)
	local data = decodeAddonSkeleton(model) or builtinSkeleton(key)
	if data == nil then
		return nil, {}, nil
	end
	local bindings: { BoneBinding } = {}
	for partName, jointIndices in data.parts do
		local part = model:FindFirstChild(partName)
		if part ~= nil and part:IsA("MeshPart") then
			for _, b in bindPart(part, jointIndices, data) do
				table.insert(bindings, b)
			end
		end
	end
	if #bindings == 0 then
		return nil, {}, nil
	end

	-- The overlays (lean, boost, hit, landing) move the driver parts as one rigid group about its pivot.
	local partGroup: { [BasePart]: string } = {}
	local groups: { [string]: KartAnimMath.Group } = {}
	local driver = data.driver
	if driver ~= nil then
		local members: { string } = {}
		for _, partName in driver.parts do
			local part = model:FindFirstChild(partName)
			if part ~= nil and part:IsA("BasePart") then
				partGroup[part] = "driver"
				table.insert(members, partName)
			end
		end
		if #members > 0 then
			local frames = data.frames
			groups.driver = {
				parts = members,
				ok = {
					steer = true,
					win = KartSkeletonMath.hasClip(frames, "win"),
					lose = KartSkeletonMath.hasClip(frames, "lose"),
					jump = true,
				},
				pivot = driver.pivot,
				samples = {},
			}
		end
	end
	local anim: KartAnimMath.KartAnim = { fps = data.fps, frames = data.frames, groups = groups }
	return {
		data = data,
		pose = KartSkeletonMath.newPose(data),
		bindings = bindings,
		boneCount = #bindings,
	},
		partGroup,
		anim
end

-- Mode-only props ------------------------------------------------------------------------------------------------

function KartAnimator.parseModes(raw: any): { [string]: boolean }
	return KartAnimToggle.parseModes(raw)
end

local function collectModeProps(model: Model): { ModeProp }
	local props: { ModeProp } = {}
	for _, d in model:GetDescendants() do
		if d:IsA("BasePart") then
			local raw = d:GetAttribute("ShowInModes")
			if raw ~= nil then
				table.insert(props, { part = d, modes = KartAnimator.parseModes(raw), shown = false })
				d.Transparency = 1
			end
		end
	end
	return props
end

local function updateModeProps(props: { ModeProp }, mode: string)
	for _, prop in props do
		local show = KartAnimToggle.visibleIn(prop.modes, mode)
		if show ~= prop.shown then
			prop.shown = show
			prop.part.Transparency = if show then 0 else 1
		end
	end
end

local function hideModeProps(props: { ModeProp })
	for _, prop in props do
		prop.shown = false
		prop.part.Transparency = 1
	end
end

-- Public API --------------------------------------------------------------------------------------------------------

-- Built-in karts come from the generated skeleton / KartAnimData modules by the template's `SourceKart`; add-on karts
-- carry their tables on the model.
function KartAnimator.create(model: Model, kartId: string): Animator?
	local sourceKart = model:GetAttribute("SourceKart")
	local key = if type(sourceKart) == "string" then sourceKart else kartId

	local skeleton, partGroup, anim = createSkeleton(model, key)
	if skeleton == nil then
		partGroup = {}
		anim = nil
		local builtin = KartAnimData.karts[key]
		if builtin ~= nil then
			anim = builtin :: any
			for gname, group in builtin.groups do
				for _, partName in group.parts do
					local part = model:FindFirstChild(partName)
					if part ~= nil and part:IsA("BasePart") then
						partGroup[part] = gname
					end
				end
			end
		else
			anim, partGroup = decodeAddonAnim(model)
		end
		if anim == nil or next(partGroup) == nil then
			return nil
		end
		-- Drop groups that ended up with no resolved part so the state machine does no wasted work.
		local used: { [string]: boolean } = {}
		for _, gname in partGroup do
			used[gname] = true
		end
		local groups: { [string]: KartAnimMath.Group } = {}
		for gname, group in (anim :: KartAnimMath.KartAnim).groups do
			if used[gname] then
				groups[gname] = group
			end
		end
		anim = {
			fps = (anim :: KartAnimMath.KartAnim).fps,
			frames = (anim :: KartAnimMath.KartAnim).frames,
			groups = groups,
		}
	end

	local resolved = anim :: KartAnimMath.KartAnim
	local offsets: { [BasePart]: CFrame } = {}
	for part in partGroup do
		offsets[part] = CFrame.identity
	end
	return {
		enabled = true,
		modeProps = collectModeProps(model),
		anim = resolved,
		state = KartAnimMath.newState(resolved),
		partGroup = partGroup,
		offsets = offsets,
		skeleton = skeleton,
		lastY = nil,
		vyMps = 0,
		onGround = true,
		frameCounter = 0,
		pendingDt = 0,
		steps = 0,
	}
end

local function rigidToCFrame(r: KartAnimMath.Rigid): CFrame
	return CFrame.new(r[5], r[6], r[7], r[1], r[2], r[3], r[4])
end

local function applyBones(skeleton: Skeleton)
	local pose = skeleton.pose
	local out, changed = pose.out, pose.changed
	for _, b in skeleton.bindings do
		if changed[b.joint] then
			local o = (b.joint - 1) * 7
			local qx, qy, qz, qw, tx, ty, tz = KartSkeletonMath.boneTransform(
				b.qx,
				b.qy,
				b.qz,
				b.qw,
				out[o + 1],
				out[o + 2],
				out[o + 3],
				out[o + 4],
				out[o + 5],
				out[o + 6],
				out[o + 7]
			)
			b.bone.Transform = CFrame.new(tx, ty, tz, qx, qy, qz, qw)
		end
	end
end

-- Advance the animation for this render frame. `distStuds` is the camera distance used for throttling.
function KartAnimator.update(
	an: Animator,
	bodyY: number,
	dt: number,
	steer: number,
	speedMps: number,
	skidTier: number,
	nitro: boolean,
	onGround: boolean,
	input: Input?,
	distStuds: number
)
	if not an.enabled then
		return -- "Kart animations" is off: bones stay at rest and no per-frame work is done
	end
	-- Vertical speed from the frame-to-frame body height; only the take-off / landing frames use it.
	local takeoffVy: number? = nil
	local landingVy: number? = nil
	local lastY = an.lastY
	if lastY ~= nil and dt > 1e-3 then
		local vy = (bodyY - lastY) / dt
		if an.onGround and not onGround then
			takeoffVy = vy
		elseif not an.onGround and onGround then
			landingVy = -an.vyMps
		end
		an.vyMps = vy
	end
	an.lastY = bodyY
	an.onGround = onGround

	an.frameCounter += 1
	an.pendingDt += dt
	local period = KartAnimMath.updatePeriod(distStuds, KartAnimator.NEAR_STUDS, KartAnimator.FAR_STUDS)
	-- Take-off / landing edges must not be skipped, or the jump trigger and bounce would be lost.
	local edge = takeoffVy ~= nil or landingVy ~= nil
	if not edge and an.frameCounter % period ~= 0 then
		return
	end
	local stepDt = an.pendingDt
	an.pendingDt = 0

	local finished = input ~= nil and input.finished
	local rank = if input ~= nil then input.rank else 1
	local numKarts = if input ~= nil then input.numKarts else 1
	KartAnimMath.step(an.state, an.anim, {
		steer = steer,
		speedMps = speedMps,
		skidTier = skidTier,
		onGround = onGround,
		takeoffVyMps = takeoffVy,
		landingVyMps = landingVy,
		gravity = KartTuning.physics.DEFAULT_GRAVITY,
		finished = finished == true,
		finishedAsWinner = KartAnimMath.finishWins(rank, numKarts),
		nitro = nitro,
		hit = input ~= nil and input.hit,
	}, stepDt)
	an.steps += 1

	local skeleton = an.skeleton
	if skeleton ~= nil then
		KartSkeletonMath.update(skeleton.pose, skeleton.data, an.state, speedMps < 0)
		applyBones(skeleton)
	end
	updateModeProps(an.modeProps, an.state.mode)

	for part, gname in an.partGroup do
		local pose = an.state.poses[gname]
		if pose ~= nil then
			an.offsets[part] = rigidToCFrame(pose)
		end
	end
end

-- Kart-local offset to compose as `originCf * offset * part.localCf`; nil for parts that are not animated.
function KartAnimator.offsetFor(an: Animator?, part: BasePart): CFrame?
	if an == nil then
		return nil
	end
	return an.offsets[part]
end

-- Write the bones the animation state holds for every joint flagged `changed` (VR gives joints back to the animation
-- with this: it flags the joints it moved, then flushes).
function KartAnimator.flushBones(an: Animator)
	local skeleton = an.skeleton
	if skeleton == nil then
		return
	end
	applyBones(skeleton)
	for joint in skeleton.pose.changed do
		skeleton.pose.changed[joint] = false
	end
end

-- Test hook: pose every skeleton joint at an STK frame (drive-mode sampling, no state machine) and write the bones.
-- Returns the number of bones written.
function KartAnimator.poseAtFrame(an: Animator, frame: number): number
	local skeleton = an.skeleton
	if skeleton == nil then
		return 0
	end
	local pose = skeleton.pose
	for _, j in pose.animated do
		KartSkeletonMath.sampleTrack(skeleton.data.tracks[j], frame, pose.out, (j - 1) * 7)
		pose.changed[j] = true
	end
	applyBones(skeleton)
	return #skeleton.bindings
end

-- True when this kart is animated through real Bones (diagnostics and tests).
function KartAnimator.isSkeletal(an: Animator?): boolean
	return an ~= nil and an.skeleton ~= nil
end

-- Rest pose: every active bone back to CFrame.identity, rigid-fit offsets cleared, mode-only props hidden.
local function restPose(an: Animator)
	for part in an.offsets do
		an.offsets[part] = CFrame.identity
	end
	local skeleton = an.skeleton
	if skeleton ~= nil then
		skeleton.pose = KartSkeletonMath.newPose(skeleton.data)
		local bones: { KartAnimToggle.BoneLike } = {}
		for _, b in skeleton.bindings do
			table.insert(bones, b.bone :: any)
		end
		KartAnimToggle.resetBones(bones, CFrame.identity)
	end
	hideModeProps(an.modeProps)
end

-- Options > Graphics > Kart animations. Turning it off resets the bones cleanly; turning it on restarts the state
-- machine so the first frame does not blend from a stale pose.
function KartAnimator.setEnabled(an: Animator?, enabled: boolean)
	if an == nil or an.enabled == enabled then
		return
	end
	an.enabled = enabled
	an.state = KartAnimMath.newState(an.anim)
	an.lastY = nil
	an.vyMps = 0
	an.onGround = true
	an.pendingDt = 0
	restPose(an)
end

function KartAnimator.reset(an: Animator?)
	if an == nil then
		return
	end
	an.state = KartAnimMath.newState(an.anim)
	an.lastY = nil
	an.vyMps = 0
	an.onGround = true
	an.pendingDt = 0
	restPose(an)
end

return KartAnimator
