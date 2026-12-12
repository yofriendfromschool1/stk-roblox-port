--!strict
-- src/client/kart/KartAnimator.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart_model.cpp:L1081-L1210, L1380-L1405 and src/karts/kart.cpp:L1060-L1090, L1765-L1793
-- (STK 1.5 rev 18627). Roblox side of the driver / steering animation: resolves which kart MeshParts are animated,
-- feeds KartAnimMath, and exposes a kart-local CFrame offset per part. Meshes stay static (no Roblox bones);
-- see docs/divergences.md "Kart driver animation".

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local KartAnimData = require(Shared.kart.KartAnimData)
local KartAnimMath = require(Shared.kart.KartAnimMath)
local KartTuning = require(Shared.KartTuning)

local KartAnimator = {}

-- Far karts step their state machine less often; the cached offsets are still applied every frame.
KartAnimator.NEAR_STUDS = 90
KartAnimator.FAR_STUDS = 180

export type Input = {
	finished: boolean,
	rank: number, -- 1-based position, used once to decide win / lose at the finish
	numKarts: number,
	lookBack: boolean,
	hit: boolean,
}

export type Animator = {
	anim: KartAnimMath.KartAnim,
	state: KartAnimMath.State,
	partGroup: { [BasePart]: string },
	offsets: { [BasePart]: CFrame },
	lastY: number?,
	vyMps: number,
	onGround: boolean,
	frameCounter: number,
	pendingDt: number,
	steps: number, -- state-machine steps run (diagnostics / perf tests)
}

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

-- Built-in karts come from KartAnimData by the template's `SourceKart`; add-on karts carry their table on a part.
function KartAnimator.create(model: Model, kartId: string): Animator?
	local anim: KartAnimMath.KartAnim? = nil
	local partGroup: { [BasePart]: string } = {}

	local sourceKart = model:GetAttribute("SourceKart")
	local key = if type(sourceKart) == "string" then sourceKart else kartId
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
	for gname, group in anim.groups do
		if used[gname] then
			groups[gname] = group
		end
	end
	local trimmed: KartAnimMath.KartAnim = { fps = anim.fps, frames = anim.frames, groups = groups }
	local offsets: { [BasePart]: CFrame } = {}
	for part in partGroup do
		offsets[part] = CFrame.identity
	end
	return {
		anim = trimmed,
		state = KartAnimMath.newState(trimmed),
		partGroup = partGroup,
		offsets = offsets,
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
		lookBack = input ~= nil and input.lookBack,
		hit = input ~= nil and input.hit,
	}, stepDt)
	an.steps += 1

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

function KartAnimator.reset(an: Animator?)
	if an == nil then
		return
	end
	an.state = KartAnimMath.newState(an.anim)
	an.lastY = nil
	an.vyMps = 0
	an.onGround = true
	an.pendingDt = 0
	for part in an.offsets do
		an.offsets[part] = CFrame.identity
	end
end

return KartAnimator
