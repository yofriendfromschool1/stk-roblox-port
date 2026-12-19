--!strict
-- src/shared/sim/ContactNormalFilter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Debounce for a wheel ray's surface normal (divergence logged in docs/divergences.md).
--
-- Upstream STK takes the raw hit normal of each wheel ray every tick (src/physics/btKart.cpp:L225-L359) and pushes the
-- chassis along it with the suspension force (btKart.cpp:L586-L639). On the add-on tracks' exact-face collision a ray can
-- graze a few centimetres of an end wall, a seam or a lip, and reads a normal tens of degrees off the surface for one or
-- two ticks, which is a kick the real surface never gave (spell-lab's climb, telemetry in
-- docs/divergences.md). A normal that jumps further than TOLERANCE_DEG from the one the wheel used last tick is held
-- at the old one for up to HOLD_TICKS ticks; if it is still there after that, it is a real change in the surface (a
-- kicker, a curb, a wall) and is taken, so a genuine edge is delayed by at most HOLD_TICKS / 120 s.

local Math3D = require("./Math3D")

type Vec3 = Math3D.Vec3

local ContactNormalFilter = {}

ContactNormalFilter.TOLERANCE_DEG = 10.0
ContactNormalFilter.HOLD_TICKS = 3

local COS_TOLERANCE = math.cos(math.rad(ContactNormalFilter.TOLERANCE_DEG))

-- `previous` is the normal the wheel used last tick (nil after a tick in the air), `heldTicks` how many ticks in a row
-- the raw normal has already been held back. Returns the normal to use and the new heldTicks.
function ContactNormalFilter.apply(previous: Vec3?, heldTicks: number, raw: Vec3): (Vec3, number)
	if previous == nil then
		return raw, 0
	end
	if Math3D.dot(previous, raw) >= COS_TOLERANCE then
		return raw, 0
	end
	if heldTicks >= ContactNormalFilter.HOLD_TICKS then
		return raw, 0
	end
	return previous, heldTicks + 1
end

return ContactNormalFilter
