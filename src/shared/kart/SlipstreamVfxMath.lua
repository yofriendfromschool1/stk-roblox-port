--!strict
-- src/shared/kart/SlipstreamVfxMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/slip_stream.cpp:L53-L56, L84-L138, L283-L415, L486-L503,
-- L560-L658, L714-L833, L855-L1133, src/graphics/moving_texture.cpp:L148-L161 (STK 1.5)
-- Pure-Luau slipstream funnel state, UV scroll and strip geometry (zero Roblox API).
--
--   collecting, 0 < t < minCollectTime -> CHARGING  slipstream.png      (follower to target)
--   collecting, t >= minCollectTime    -> READY     slipstream2.png
--   bonusTime > 0 and speed > 2        -> bonus     slipstream_bonus.png (around the kart)
-- The funnel and the bonus cone are independent, as upstream.

local KartTuning = require("../KartTuning")
local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3

export type SlipstreamStage = "NONE" | "CHARGING" | "READY" | "BONUS"

export type SlipstreamVfxInput = {
	inZone: boolean,
	slipstreamTime: number,
	bonusTime: number,
	speed: number,
	minCollectTime: number,
	maxCollectTime: number,
	targetPosition: Vec3?, -- ground-level origin of the kart being drafted
}

export type SlipstreamLayer = {
	visible: boolean,
	texture: string, -- key in VfxAssets.textures
	alpha: number,
	uvSpeed: number, -- texture lengths per second, towards the wide end
}

export type SlipstreamVfxParams = {
	stage: SlipstreamStage,
	stream: SlipstreamLayer,
	bonus: SlipstreamLayer,
}

-- One Beam: `p0` on the first ring, `p1` on the last; widths span the chord of one segment.
export type FunnelStrip = {
	p0: Vec3,
	p1: Vec3,
	tangent: Vec3,
	width0: number,
	width1: number,
}

export type RemoteKart = {
	id: number,
	position: Vec3,
	speed: number,
}

local SlipstreamVfxMath = {}

-- createMesh: radius {1.5, 1.0, 0.5} at {2, 6, 10}, ring alpha {0, 1, 0}, m_length 8
SlipstreamVfxMath.FUNNEL = table.freeze({ distance0 = 2, distance1 = 10, radius0 = 1.5, radius1 = 0.5, length = 8 })
-- Bonus mesh: radius {0.9, 0.6, 0.3} at {0.4, 0.8, 1.2}, not scaled
SlipstreamVfxMath.BONUS_FUNNEL =
	table.freeze({ distance0 = 0.4, distance1 = 1.2, radius0 = 0.9, radius1 = 0.3, length = 1 })

-- 15 vertices per ring, 24 degrees apart; the 15th segment is never indexed (gap at the bottom).
SlipstreamVfxMath.RING_VERTICES = 15
SlipstreamVfxMath.STRIPS = 14
SlipstreamVfxMath.HEIGHT_ABOVE_GROUND = 0.2
SlipstreamVfxMath.BONUS_MIN_SPEED = 2

local TEXTURE_CHARGING = "slipstream_rot.png"
local TEXTURE_READY = "slipstream2_rot.png"
local TEXTURE_BONUS = "slipstream_bonus_rot.png"

local function hidden(texture: string): SlipstreamLayer
	return { visible = false, texture = texture, alpha = 0, uvSpeed = 0 }
end

function SlipstreamVfxMath.evaluate(input: SlipstreamVfxInput?): SlipstreamVfxParams
	local stream = hidden(TEXTURE_CHARGING)
	local bonus = hidden(TEXTURE_BONUS)
	local stage: SlipstreamStage = "NONE"
	if input then
		local t = input.slipstreamTime
		if input.inZone and t > 0 and input.targetPosition ~= nil then
			local ready = t >= input.minCollectTime
			stage = if ready then "READY" else "CHARGING"
			stream = {
				visible = true,
				texture = if ready then TEXTURE_READY else TEXTURE_CHARGING,
				alpha = math.min(t, 1),
				uvSpeed = math.min(t, input.maxCollectTime) / 2,
			}
		end
		if input.bonusTime > 0 and input.speed > SlipstreamVfxMath.BONUS_MIN_SPEED then
			stage = "BONUS"
			bonus = {
				visible = true,
				texture = TEXTURE_BONUS,
				alpha = math.min(input.bonusTime, 1),
				uvSpeed = 1 + math.max(input.bonusTime / 1.5, 0),
			}
		end
	end
	return { stage = stage, stream = stream, bonus = bonus }
end

-- MovingTexture::update: integrate the offset so speed changes never jump the texture.
function SlipstreamVfxMath.advanceScroll(offset: number, uvSpeed: number, dt: number): number
	return (offset + uvSpeed * dt) % 1
end

type FunnelShape = {
	distance0: number,
	distance1: number,
	radius0: number,
	radius1: number,
	length: number,
}

local function buildStrips(origin: Vec3, direction: Vec3, zScale: number, shape: FunnelShape): { FunnelStrip }
	local forward = Math3D.normalize(direction, Math3D.vec3(0, 0, -1))
	local right = Math3D.normalize(Math3D.cross(forward, Math3D.vec3(0, 1, 0)), Math3D.vec3(1, 0, 0))
	local up = Math3D.cross(right, forward)

	local step = 2 * math.pi / SlipstreamVfxMath.RING_VERTICES
	local halfStep = step * 0.5
	local chordFactor = 2 * math.sin(halfStep)

	local function point(distance: number, radius: number, theta: number): Vec3
		local radial =
			Math3D.add(Math3D.scale(right, math.sin(theta) * radius), Math3D.scale(up, -math.cos(theta) * radius))
		return Math3D.add(Math3D.add(origin, Math3D.scale(forward, distance * zScale)), radial)
	end

	local strips: { FunnelStrip } = {}
	for i = 0, SlipstreamVfxMath.STRIPS - 1 do
		local theta = i * step + halfStep
		-- Strip ends sit at the chord midpoint of one ring segment.
		local inset = math.cos(halfStep)
		table.insert(strips, {
			p0 = point(shape.distance0, shape.radius0 * inset, theta),
			p1 = point(shape.distance1, shape.radius1 * inset, theta),
			tangent = Math3D.add(Math3D.scale(right, math.cos(theta)), Math3D.scale(up, math.sin(theta))),
			width0 = shape.radius0 * chordFactor,
			width1 = shape.radius1 * chordFactor,
		})
	end
	return strips
end

-- Charging / ready funnel: from the follower towards the drafted kart, Z scaled by |diff| / 8.
function SlipstreamVfxMath.funnelStrips(followerOrigin: Vec3, targetOrigin: Vec3): { FunnelStrip }
	local lift = Math3D.vec3(0, SlipstreamVfxMath.HEIGHT_ABOVE_GROUND, 0)
	local diff = Math3D.sub(targetOrigin, followerOrigin)
	local zScale = Math3D.len(diff) / SlipstreamVfxMath.FUNNEL.length
	return buildStrips(Math3D.add(followerOrigin, lift), diff, zScale, SlipstreamVfxMath.FUNNEL)
end

-- Bonus cone around the boosting kart, aligned with its recent travel direction.
function SlipstreamVfxMath.bonusFunnelStrips(kartOrigin: Vec3, travel: Vec3): { FunnelStrip }
	local lift = Math3D.vec3(0, SlipstreamVfxMath.HEIGHT_ABOVE_GROUND, 0)
	return buildStrips(Math3D.add(kartOrigin, lift), travel, 1, SlipstreamVfxMath.BONUS_FUNNEL)
end

-- Snapshots carry slipstreamTime but not the zone flag: the time rises only inside a wake.
function SlipstreamVfxMath.inferInZone(previousTime: number, time: number, wasInZone: boolean): boolean
	if time <= 0 then
		return false
	end
	if time > previousTime then
		return true
	elseif time < previousTime then
		return false
	end
	return wasInZone
end

-- Wake length 8 * v / 20 (updateQuad, L714-L833), outer quad 1.1x, measured from the target's
-- centre, so allow for the two half kart lengths.
local WAKE_LENGTH_PER_SPEED = 8 / 20
local WAKE_OUTER_SCALE = 1.1
local WAKE_KART_MARGIN = 2
local WAKE_MIN_ALIGNMENT = 0.8

-- Visual target for karts whose real slipstream target is not replicated: the nearest kart ahead
-- whose wake reaches the follower.
function SlipstreamVfxMath.pickVisualTarget(
	position: Vec3,
	forward: Vec3,
	selfId: number,
	others: { RemoteKart }
): number?
	local heading = Math3D.normalize(forward, Math3D.vec3(0, 0, -1))
	local bestId: number? = nil
	local bestDistance = math.huge
	for _, other in others do
		if other.id ~= selfId then
			local diff = Math3D.sub(other.position, position)
			local distance = Math3D.len(diff)
			local reach = other.speed * WAKE_LENGTH_PER_SPEED * WAKE_OUTER_SCALE + WAKE_KART_MARGIN
			if
				other.speed >= KartTuning.slipstream.minSpeed -- slip_stream.cpp:L957 target min-speed gate
				and distance > 1e-3
				and distance <= reach
				and distance < bestDistance
				and Math3D.dot(diff, heading) / distance >= WAKE_MIN_ALIGNMENT
			then
				bestId = other.id
				bestDistance = distance
			end
		end
	end
	return bestId
end

return table.freeze(SlipstreamVfxMath)
