--!strict
-- src/shared/items/PickupHologramMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/item.cpp:L542-L557 (STK 1.5 rev 18627): a collected item shows its icon (a ring around the
-- item's emblem, data/textures icon-*.png) until it returns, tinted with the glow colour of data/items.xml:L3-L6.
-- OpenKart lays it flat on the ground and spins and pulses it instead of STK's camera-facing billboard
-- (docs/divergences.md "Pickup respawn marker"). Pure Luau so Lune can test the lifecycle.

local PickupHologramMath = {}

export type Kind = "item" | "big-nitro" | "small-nitro"

export type Pose = {
	diameterM: number,
	spinRad: number,
	transparency: number,
}

-- icon-bonus-box / icon-nitro-big / icon-nitro-small.png (CC0), assets/items/roblox_assets.json pickupMarkers
PickupHologramMath.IMAGES = table.freeze({
	["item"] = "rbxassetid://98952078401616",
	["big-nitro"] = "rbxassetid://80355886312816",
	["small-nitro"] = "rbxassetid://97531235847642",
})

-- Presentation-only values (not in STK).
PickupHologramMath.DIAMETER_M = 1.4 -- full size, reached as the item returns
PickupHologramMath.START_SCALE = 0.55
PickupHologramMath.PULSE_SCALE = 0.07
PickupHologramMath.PULSE_HZ = 1.6
PickupHologramMath.SPIN_RAD_PER_SEC = 1.8
PickupHologramMath.MIN_TRANSPARENCY = 0.1
PickupHologramMath.PULSE_TRANSPARENCY = 0.25

-- The marker kind of an item type, nil for items that leave no marker (banana, bubblegum).
function PickupHologramMath.kindFor(itemType: string): Kind?
	if itemType == "item" or itemType == "big-nitro" or itemType == "small-nitro" then
		return itemType :: any
	end
	return nil
end

-- The marker while an item is away: nil once it is back (ticksTillReturn <= 0). It grows towards full size as the
-- timer runs out and pulses and turns on the way.
function PickupHologramMath.pose(ticksTillReturn: number, totalTicks: number, nowSec: number): Pose?
	if ticksTillReturn <= 0 then
		return nil
	end
	local progress = 1 - math.clamp(ticksTillReturn / math.max(totalTicks, 1), 0, 1)
	local wave = math.sin(nowSec * 2 * math.pi * PickupHologramMath.PULSE_HZ)
	local scale = PickupHologramMath.START_SCALE
		+ (1 - PickupHologramMath.START_SCALE) * progress
		+ PickupHologramMath.PULSE_SCALE * wave
	return {
		diameterM = PickupHologramMath.DIAMETER_M * scale,
		spinRad = (nowSec * PickupHologramMath.SPIN_RAD_PER_SEC) % (2 * math.pi),
		transparency = PickupHologramMath.MIN_TRANSPARENCY + PickupHologramMath.PULSE_TRANSPARENCY * 0.5 * (1 - wave),
	}
end

return table.freeze(PickupHologramMath)
