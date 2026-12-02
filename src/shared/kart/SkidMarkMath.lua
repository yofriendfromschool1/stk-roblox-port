--!strict
-- src/shared/kart/SkidMarkMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/skid_marks.cpp:L48-L57, L96-L231, L281-L290, L461-L467,
-- src/graphics/skid_marks.hpp:L131, src/karts/kart.cpp:L3371-L3386, src/physics/btKart.cpp:L366-L409,
-- data/stk_config.xml:L207 (STK 1.5)
-- Pure-Luau skid mark start/stop rules, ribbon geometry, strip budget and fade.

local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3

local SkidMarkMath = {}

SkidMarkMath.WIDTH = 0.32 -- skid_marks.hpp:L131
SkidMarkMath.SURFACE_OFFSET = 0.005 + 0.05 -- z-fighting offset plus the normal lift (L189-L193)
SkidMarkMath.START_ALPHA = 200 / 255 -- skid_marks.cpp:L49
SkidMarkMath.GREY = 32 -- skid_marks.cpp:L50
-- Marks forced on by floor bubblegum (kart.cpp:L3371-L3372). Passed as sRGB; STK linearizes them for its
-- renderer (skid_marks.cpp:L285-L290) and Roblox colours are already display-space.
SkidMarkMath.GUM_PINK = table.freeze({ r = 255, g = 133, b = 253 })
SkidMarkMath.GUM_GREEN = table.freeze({ r = 61, g = 87, b = 23 }) -- gum dropped by Nolok
SkidMarkMath.GREY_COLOR = table.freeze({ r = 32, g = 32, b = 32 })
SkidMarkMath.TEXTURE_LENGTH = 2.0 -- V = distance * 0.5 (L183-L187)
SkidMarkMath.FADE_TIME = 60 -- stk_config.xml:L207
SkidMarkMath.MAX_NUMBER = 500 -- stk_config.xml:L207
SkidMarkMath.MIN_KARTS = 5
SkidMarkMath.MAX_KARTS = 15
-- Roblox clamps Trail.Lifetime to 20 s, so the STK fade is compressed into it.
SkidMarkMath.ENGINE_LIFETIME_CAP = 20
-- Wheel contact raycast (btKart.cpp:L385-L395): rest + max travel + 0.5, from wheel z * 0.9
SkidMarkMath.RAY_WHEEL_Z_SCALE = 0.9
SkidMarkMath.RAY_EXTRA = 0.5
SkidMarkMath.MIN_WHEEL_DELTA_SQ = 0.0001

-- A strip is drawn while the wheels touch the ground and either marks are forced (stuck bubblegum) or the kart
-- is accumulating a skid past the graphical jump (skid_marks.cpp:L150-L165). Leaving the ground always ends it.
function SkidMarkMath.isSkidding(
	skidState: string,
	wheelsOnGround: boolean,
	jumping: boolean,
	forced: boolean?
): boolean
	if not wheelsOnGround then
		return false
	end
	if forced == true then
		return true
	end
	if jumping then
		return false
	end
	return skidState == "SKID_ACCUMULATE_LEFT" or skidState == "SKID_ACCUMULATE_RIGHT"
end

export type MarkColor = { r: number, g: number, b: number }

-- Colour a new strip starts with: pink (green for Nolok's gum) while gum is stuck, else the grey of a drift
-- (kart.cpp:L3379-L3386). A strip keeps its colour for its whole length (skid_marks.cpp:L281-L283).
function SkidMarkMath.markColor(gumStuck: boolean, gumFromNolok: boolean): MarkColor
	if not gumStuck then
		return SkidMarkMath.GREY_COLOR
	end
	return if gumFromNolok then SkidMarkMath.GUM_GREEN else SkidMarkMath.GUM_PINK
end

-- skid_marks.cpp:L210-L221
function SkidMarkMath.maxStripsPerWheel(numKarts: number): number
	local divisor = math.clamp(math.floor(numKarts), SkidMarkMath.MIN_KARTS, SkidMarkMath.MAX_KARTS)
	return SkidMarkMath.MAX_NUMBER // divisor
end

-- Cross-section of both ribbons from the two rear contact points. The width direction follows the
-- axle (right - left), as upstream. Returns nil when the contacts coincide.
function SkidMarkMath.ribbonEdges(
	contactLeft: Vec3,
	contactRight: Vec3,
	normal: Vec3
): { left: { Vec3 }, right: { Vec3 } }?
	local axle = Math3D.sub(contactRight, contactLeft)
	if Math3D.lenSq(axle) < SkidMarkMath.MIN_WHEEL_DELTA_SQ then
		return nil
	end
	local half = Math3D.scale(Math3D.normalize(axle), SkidMarkMath.WIDTH * 0.5)
	local lift = Math3D.scale(normal, SkidMarkMath.SURFACE_OFFSET)
	local function edges(contact: Vec3): { Vec3 }
		local raised = Math3D.add(contact, lift)
		return { Math3D.sub(raised, half), Math3D.add(raised, half) }
	end
	return { left = edges(contactLeft), right = edges(contactRight) }
end

-- { time, transparency } over the Trail lifetime. The newest edge fades in from alpha 0
-- (L321-L325), then alpha falls linearly from 200/255 to 0.
function SkidMarkMath.fadeKeypoints(): { { number } }
	local leadingEdge = 0.002
	local peak = 1 - SkidMarkMath.START_ALPHA * (1 - leadingEdge)
	return { { 0, 1 }, { leadingEdge, peak }, { 1, 1 } }
end

return table.freeze(SkidMarkMath)
