--!strict
-- src/shared/kart/KartPreviewClip.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/guiengine/widgets/player_kart_widget.cpp:L205-L225 (STK 1.5): which part of a kart's own animation the
-- kart selection screen loops: the selection clip, else the winning loop, else none (the kart holds its driving pose).

export type Clip = { first: number, last: number }

local KartPreviewClip = {}

local KEY_STRIDE = 8 -- { frame, qx, qy, qz, qw, tx, ty, tz } (KartSkeletonMath tracks)

-- Do the tracks hold the frames first..last? Add-on karts published before the selection clip was exported name it in
-- `frames` but have no keys for it.
function KartPreviewClip.hasKeys(tracks: { [any]: { number } }, first: number, last: number): boolean
	local atFirst, atLast, inside = false, false, false
	for _, track in tracks do
		for i = 1, #track, KEY_STRIDE do
			local frame = track[i]
			atFirst = atFirst or math.abs(frame - first) <= 1
			atLast = atLast or math.abs(frame - last) <= 1
			inside = inside or (frame > first and frame < last)
		end
		if atFirst and atLast and inside then
			return true
		end
	end
	return false
end

function KartPreviewClip.pick(frames: { [string]: number }, tracks: { [any]: { number } }): Clip?
	local function clip(first: number?, last: number?): Clip?
		if first == nil or last == nil or first < 0 or last <= first then
			return nil
		end
		return if KartPreviewClip.hasKeys(tracks, first, last) then { first = first, last = last } else nil
	end
	return clip(frames["selection-start"], frames["selection-end"])
		or clip(frames["start-winning-loop"] or frames["start-winning"], frames["end-winning"])
end

-- The frame shown `seconds` after the clip began; it starts over at the end.
function KartPreviewClip.frameAt(clip: Clip, fps: number, seconds: number): number
	return clip.first + (seconds * fps) % (clip.last - clip.first)
end

return table.freeze(KartPreviewClip)
