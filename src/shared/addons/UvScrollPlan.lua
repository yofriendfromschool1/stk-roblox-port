--!strict
-- src/shared/addons/UvScrollPlan.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/graphics/material.cpp (animated texture offset, scene.xml <animated-texture dx dy>; STK 1.5)
-- A MeshPart's UVs cannot be moved at runtime, so a flat scrolling quad (START banner) is shown through a pair of
-- tiled, scrolling SurfaceGui images on its two broad faces instead. This pure module decides whether a part qualifies
-- and how fast / how many times the image repeats; AddonVisualEffects builds the Instances. No Instances here (Lune).

export type Plan = {
	faces: { string }, -- the two NormalId names of the broad faces
	tilesLong: number, -- image repeats along the part's longer in-plane dimension (the UV span on that axis)
	tilesShort: number,
	speedLong: number, -- UV units per second along the long axis (positive = toward +gui X/Y of the face)
	speedShort: number,
}

local UvScrollPlan = {}

-- Thin axis must be at most this fraction of the middle dimension for the part to count as a flat quad.
UvScrollPlan.FLAT_RATIO = 0.15
UvScrollPlan.MAX_TILES = 64

local FACES = {
	x = { "Right", "Left" },
	y = { "Top", "Bottom" },
	z = { "Front", "Back" },
}

function UvScrollPlan.build(
	size: { x: number, y: number, z: number },
	spanU: number,
	spanV: number,
	du: number,
	dv: number
): Plan?
	if du == 0 and dv == 0 then
		return nil
	end
	local dims = {
		{ axis = "x", len = size.x },
		{ axis = "y", len = size.y },
		{ axis = "z", len = size.z },
	}
	table.sort(dims, function(a, b)
		return a.len < b.len
	end)
	local thin, mid = dims[1], dims[2]
	if mid.len <= 0 or thin.len > mid.len * UvScrollPlan.FLAT_RATIO then
		return nil -- a real 3D object (falling cube): its texture scroll cannot be reproduced through a flat gui
	end
	-- The texture's U axis is its longer span when the banner repeats the image along its length.
	local uLong = spanU >= spanV
	local tilesLong = math.clamp(math.max(spanU, spanV), 1, UvScrollPlan.MAX_TILES)
	local tilesShort = math.clamp(math.min(spanU, spanV), 1, UvScrollPlan.MAX_TILES)
	return {
		faces = FACES[thin.axis],
		tilesLong = tilesLong,
		tilesShort = tilesShort,
		speedLong = if uLong then du else dv,
		speedShort = if uLong then dv else du,
	}
end

-- Position of the oversized tiled label inside its frame (frame-fraction units) after `timeSec`.
-- One tile is 1 / tiles of the frame; the label sits one frame to the left/top so the shift never exposes an edge.
function UvScrollPlan.labelOffset(speed: number, tiles: number, timeSec: number): number
	local tile = 1 / tiles
	local shift = (speed * timeSec * tile) % tile
	return -1 + shift
end

-- World-aligned stud offset for a native Roblox Texture scrolling across a Block proxy Part.
-- Wraps cleanly within [0, tileStuds) for both positive and negative speeds/offsets.
function UvScrollPlan.textureOffset(baseOffset: number, speed: number, tileStuds: number, timeSec: number): number
	if tileStuds <= 0 then
		return 0
	end
	return (baseOffset + speed * timeSec * tileStuds) % tileStuds
end

return table.freeze(UvScrollPlan)
