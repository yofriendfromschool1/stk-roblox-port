--!strict
-- src/shared/kart/RearViewMirrorRules.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "Rear-view mirror"). STK 1.5 has no rear-view mirror (only the look-back camera),
-- so nothing here is ported. Decides which karts get a physical mirror and where it sits in the cockpit. Pure (plain
-- {x, y, z} tables) so Lune can test it; src/client/kart/RearViewMirror.lua turns the result into parts.

local KartBoundsData = require("./KartBoundsData")

local RearViewMirrorRules = {}

export type Vec3 = { x: number, y: number, z: number }

export type KartFacts = {
	wheelPartCount: number?, -- wheel meshes in the loaded model (nil = not known yet)
	hasBody: boolean?, -- the model has at least one visible non-wheel part
}

export type Mode = "on" | "vr_only" | "off"

-- Tuning (kart-local studs, +Y up, -Z forward). OpenKart ergonomics choices, not upstream values.
RearViewMirrorRules.MIN_WHEEL_PARTS = 2
-- The glass sits this far ahead of the steering wheel centre (wheel radius 0.26 + margin) so it never clips the wheel
-- or the driver's hands, and at least this far ahead of the eye.
RearViewMirrorRules.WHEEL_CLEARANCE = 0.42
RearViewMirrorRules.MIN_FORWARD_OF_EYE = 0.7
RearViewMirrorRules.RISE_ABOVE_EYE = 0.2 -- ~11 degrees above the level gaze: in the upper-centre sightline, off the road
RearViewMirrorRules.FRONT_MARGIN = 0.12 -- never past the kart's nose
-- A roof this far above the eye marks an enclosed cabin: the mirror hangs from the windshield frame.
RearViewMirrorRules.ENCLOSED_ROOF_GAP = 0.06
RearViewMirrorRules.ROOF_INSET = 0.03
RearViewMirrorRules.GLASS_WIDTH = 0.36
RearViewMirrorRules.GLASS_HEIGHT = 0.12
RearViewMirrorRules.HOUSING_PAD = 0.03 -- housing is this much larger than the glass on every side
RearViewMirrorRules.HOUSING_DEPTH = 0.06
RearViewMirrorRules.GLASS_DEPTH = 0.008
RearViewMirrorRules.STALK_THICKNESS = 0.035
RearViewMirrorRules.MIN_STALK_LENGTH = 0.05

-- Karts that are not vehicles (no chassis to hang a mirror on). Keys are normalised ids (see normalizeId); a prefix
-- entry covers variants such as the-black-hole--big-.
RearViewMirrorRules.EXCLUDED = table.freeze({
	["the-black-hole"] = true,
	["astro-earth"] = true,
	["rollingbasketball"] = true,
	["default-cube"] = true,
	["default-cube-v2"] = true,
	["silly-glorbo"] = true,
}) :: { [string]: boolean }

-- Edge cases that beat both the exclusion list and the model facts: true forces a mirror, false removes it.
RearViewMirrorRules.OVERRIDES = table.freeze({}) :: { [string]: boolean }

-- Roofed cabins whose roof the bounds heuristic cannot see (the mirror hangs from the windshield frame).
RearViewMirrorRules.ENCLOSED = table.freeze({
	["old-car"] = true,
}) :: { [string]: boolean }

-- "addon_old_car" -> "old-car"; "Old Car" -> "old-car". Built-in ids keep their own spelling inside KartBoundsData.
function RearViewMirrorRules.normalizeId(kartId: string): string
	local id = string.lower(kartId)
	if string.sub(id, 1, 6) == "addon_" then
		id = string.sub(id, 7)
	end
	id = string.gsub(id, "[_%s]+", "-")
	return id
end

local function isExcludedId(norm: string): boolean
	if RearViewMirrorRules.EXCLUDED[norm] then
		return true
	end
	for key in RearViewMirrorRules.EXCLUDED do
		if string.sub(norm, 1, #key + 1) == key .. "-" then
			return true
		end
	end
	return false
end

-- Does this kart get a physical mirror? `facts` comes from the loaded model; without it, built-in karts use their
-- generated data and add-ons default to eligible (the model facts decide once the model has loaded).
-- `overrides` replaces the OVERRIDES table (tests, tooling).
function RearViewMirrorRules.isEligible(kartId: string, facts: KartFacts?, overrides: { [string]: boolean }?): boolean
	local norm = RearViewMirrorRules.normalizeId(kartId)
	local override = (overrides or RearViewMirrorRules.OVERRIDES)[norm]
	if override ~= nil then
		return override
	end
	if isExcludedId(norm) then
		return false
	end
	if facts ~= nil then
		if facts.hasBody == false then
			return false
		end
		if facts.wheelPartCount ~= nil and facts.wheelPartCount < RearViewMirrorRules.MIN_WHEEL_PARTS then
			return false
		end
	end
	local anchors = KartBoundsData.gfxAnchors[string.lower(kartId)]
	if anchors ~= nil and anchors.wheelless then
		return false
	end
	return true
end

function RearViewMirrorRules.isLiveFeedActive(mode: Mode, vrEnabled: boolean): boolean
	if mode == "on" then
		return true
	end
	if mode == "vr_only" then
		return vrEnabled
	end
	return false
end

export type MountInput = {
	seat: Vec3, -- driver's eye anchor (VRRigApply seatLocal)
	wheel: Vec3, -- steering wheel centre
	boundsMin: Vec3, -- kart-local bounding box of the whole model
	boundsMax: Vec3,
	enclosed: boolean?, -- a roofed cabin (EXCLUDED/ENCLOSED lookups are the caller's job)
}

export type Mount = {
	pos: Vec3, -- glass centre, kart-local
	look: Vec3, -- unit vector from the eye through the glass (the glass faces back along -look)
	enclosed: boolean,
	stalkAnchorY: number, -- kart-local Y where the stalk meets the cowl (open karts) or the roof (enclosed)
}

local function normalize(v: Vec3): Vec3
	local len = math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
	if len < 1e-9 then
		return { x = 0, y = 0, z = -1 }
	end
	return { x = v.x / len, y = v.y / len, z = v.z / len }
end

-- Upper-centre windshield position, angled at the driver's eye.
function RearViewMirrorRules.computeMount(input: MountInput): Mount
	local seat = input.seat
	local halfH = RearViewMirrorRules.GLASS_HEIGHT * 0.5 + RearViewMirrorRules.HOUSING_PAD
	local enclosed = input.enclosed == true or (input.boundsMax.y - seat.y) >= RearViewMirrorRules.ENCLOSED_ROOF_GAP
	-- Ahead of both the wheel and the eye, but never past the nose.
	local z =
		math.min(input.wheel.z - RearViewMirrorRules.WHEEL_CLEARANCE, seat.z - RearViewMirrorRules.MIN_FORWARD_OF_EYE)
	z = math.max(z, input.boundsMin.z + RearViewMirrorRules.FRONT_MARGIN)
	z = math.min(z, seat.z - 0.2)
	local y = seat.y + RearViewMirrorRules.RISE_ABOVE_EYE
	local stalkAnchorY: number
	if enclosed then
		-- Hangs just under the roof / windshield frame, but never below the eye line.
		y = math.max(math.min(y, input.boundsMax.y - halfH - RearViewMirrorRules.ROOF_INSET), seat.y + 0.05)
		stalkAnchorY = math.max(input.boundsMax.y, y + halfH + RearViewMirrorRules.ROOF_INSET)
	else
		-- Open karts: the stalk stands on the cowl at about steering wheel height, in front of the wheel.
		stalkAnchorY = math.min(input.wheel.y, y - halfH - RearViewMirrorRules.MIN_STALK_LENGTH)
		stalkAnchorY = math.max(stalkAnchorY, input.boundsMin.y + 0.1)
	end
	local pos = { x = seat.x, y = y, z = z }
	local look = normalize({ x = pos.x - seat.x, y = pos.y - seat.y, z = pos.z - seat.z })
	return { pos = pos, look = look, enclosed = enclosed, stalkAnchorY = stalkAnchorY }
end

return table.freeze(RearViewMirrorRules)
