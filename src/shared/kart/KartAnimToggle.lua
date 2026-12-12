--!strict
-- src/shared/kart/KartAnimToggle.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (no STK counterpart; docs/divergences.md "Kart animations option"): the pure parts of the
-- Options > Graphics > Kart animations switch and of mode-only kart props, kept free of Roblox services so Lune can test them.

local KartAnimToggle = {}

local MODE_NAMES: { [string]: boolean } = { drive = true, jump = true, win = true, lose = true }

-- "win,lose" -> { win = true, lose = true }. Tokens that are not animation modes are ignored.
function KartAnimToggle.parseModes(raw: any): { [string]: boolean }
	local modes: { [string]: boolean } = {}
	if type(raw) ~= "string" then
		return modes
	end
	for token in string.gmatch(raw, "[^,%s]+") do
		if MODE_NAMES[token] then
			modes[token] = true
		end
	end
	return modes
end

-- A mode-only prop (attribute ShowInModes) is drawn only while the kart is in one of its modes.
function KartAnimToggle.visibleIn(modes: { [string]: boolean }, mode: string): boolean
	return modes[mode] == true
end

export type BoneLike = { Transform: any }

-- Writes `identity` (CFrame.identity at runtime) to every bone's Transform: the rest pose. Returns how many bones
-- were written, so a disabled animator can prove it left nothing posed.
function KartAnimToggle.resetBones(bones: { BoneLike }, identity: any): number
	local written = 0
	for _, bone in bones do
		bone.Transform = identity
		written += 1
	end
	return written
end

return table.freeze(KartAnimToggle)
