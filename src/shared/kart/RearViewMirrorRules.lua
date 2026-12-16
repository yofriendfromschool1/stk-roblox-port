--!strict
-- src/shared/kart/RearViewMirrorRules.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "Rear-view mirror"). STK 1.5 has no rear-view mirror (only the look-back camera),
-- so nothing here is ported. The mirror is a small floating glass in the VR player's own view: it exists only on the
-- local VR client (never replicated, never built for flat-screen players) and has no housing, stalk or kart part.
-- Pure (plain {x, y, z} tables) so Lune can test it; src/client/kart/RearViewMirror.lua turns it into instances.

local RearViewMirrorRules = {}

export type Vec3 = { x: number, y: number, z: number }

export type Mode = "on" | "vr_only" | "off"

-- Sizes and offsets are stated in studs at Camera.HeadScale 0.3 (1 stud ~ 1 m) and scale with the real HeadScale.
RearViewMirrorRules.REFERENCE_HEAD_SCALE = 0.30
RearViewMirrorRules.GLASS_WIDTH = 0.32
RearViewMirrorRules.GLASS_HEIGHT = 0.11
-- Ahead of the eye and well above the level gaze: top-centre of the cockpit view, out of the road's sightline.
RearViewMirrorRules.FORWARD = 0.7
RearViewMirrorRules.RISE = 0.34
-- Lightweight feed (Quest 2 standalone): a 320 x 112 canvas.
RearViewMirrorRules.CANVAS_WIDTH = 320
RearViewMirrorRules.CANVAS_HEIGHT = 112

-- The mirror exists only for a VR player; "off" removes it for them too. ("on" and "vr_only" are the same here.)
function RearViewMirrorRules.isLiveFeedActive(mode: Mode, vrActive: boolean): boolean
	return vrActive and mode ~= "off"
end

export type Placement = {
	pos: Vec3, -- glass centre, kart-local
	look: Vec3, -- unit vector from the eye through the glass (the glass front faces back along -look, at the eye)
	width: number,
	height: number,
}

local function normalize(v: Vec3): Vec3
	local len = math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
	if len < 1e-9 then
		return { x = 0, y = 0, z = -1 }
	end
	return { x = v.x / len, y = v.y / len, z = v.z / len }
end

-- `seat` is the driver's eye anchor in kart-local studs (VRRigApply seatLocal); `headScale` the Camera.HeadScale in use.
function RearViewMirrorRules.floatingPlacement(seat: Vec3, headScale: number): Placement
	local s = math.max(headScale, 0.05) / RearViewMirrorRules.REFERENCE_HEAD_SCALE
	local pos = {
		x = seat.x,
		y = seat.y + RearViewMirrorRules.RISE * s,
		z = seat.z - RearViewMirrorRules.FORWARD * s,
	}
	return {
		pos = pos,
		look = normalize({ x = pos.x - seat.x, y = pos.y - seat.y, z = pos.z - seat.z }),
		width = RearViewMirrorRules.GLASS_WIDTH * s,
		height = RearViewMirrorRules.GLASS_HEIGHT * s,
	}
end

-- Angle (degrees) the glass centre sits above the level gaze, as seen from the eye.
function RearViewMirrorRules.elevationDeg(seat: Vec3, headScale: number): number
	local p = RearViewMirrorRules.floatingPlacement(seat, headScale)
	local dy = p.pos.y - seat.y
	local dz = seat.z - p.pos.z
	return math.deg(math.atan2(dy, dz))
end

return table.freeze(RearViewMirrorRules)
