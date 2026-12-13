--!strict
-- src/shared/items/PickupHologramMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/item.cpp:L542-L557 (STK 1.5 rev 18627): a collected item shows its icon (a ring around the
-- item's emblem, textures/icon-*.png, item_manager.cpp:L121) until it returns, tinted with the glow colour of
-- data/items.xml:L3-L6 (yellow for a banana peel).
-- OpenKart stands it upright on the road and turns it about the road normal towards the camera (STK's billboard also
-- tips with the camera), pulses it, and pops a burst of white dots when the item is back (docs/divergences.md
-- "Pickup respawn marker"). Pure Luau so Lune can test the lifecycle.

local PickupHologramMath = {}

export type Kind = "item" | "banana" | "big-nitro" | "small-nitro"

export type Pose = {
	diameterM: number,
	transparency: number,
}

export type Burst = {
	radiusM: number, -- distance of each dot from the item's centre
	dotDiameterM: number,
	transparency: number,
}

-- icon-bonus-box / icon-banana / icon-nitro-big / icon-nitro-small.png (CC0), assets/items/roblox_assets.json
-- pickupMarkers
PickupHologramMath.IMAGES = table.freeze({
	["item"] = "rbxassetid://98952078401616",
	["banana"] = "rbxassetid://76831309926561",
	["big-nitro"] = "rbxassetid://80355886312816",
	["small-nitro"] = "rbxassetid://97531235847642",
})

-- Presentation-only values (not in STK).
PickupHologramMath.DIAMETER_M = 1.4 -- full size, reached as the item returns
PickupHologramMath.START_SCALE = 0.55
PickupHologramMath.PULSE_SCALE = 0.07
PickupHologramMath.PULSE_HZ = 1.6
PickupHologramMath.MIN_TRANSPARENCY = 0.1
PickupHologramMath.PULSE_TRANSPARENCY = 0.25
-- Respawn burst
PickupHologramMath.BURST_SEC = 0.4
PickupHologramMath.BURST_DOTS = 12
PickupHologramMath.BURST_START_RADIUS_M = 0.2
PickupHologramMath.BURST_END_RADIUS_M = 1.3
PickupHologramMath.BURST_DOT_M = 0.2
-- A timer that was at most this close to done ran out; a bigger jump to "available" is a rollback or a new race.
PickupHologramMath.BURST_MAX_JUMP_TICKS = 120

-- The marker kind of an item type, nil for items that leave no marker (bubblegum is dropped, never respawns).
function PickupHologramMath.kindFor(itemType: string): Kind?
	if itemType == "item" or itemType == "banana" or itemType == "big-nitro" or itemType == "small-nitro" then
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
		transparency = PickupHologramMath.MIN_TRANSPARENCY + PickupHologramMath.PULSE_TRANSPARENCY * 0.5 * (1 - wave),
	}
end

-- Unit direction an upright marker looks along: towards the camera, flattened onto the plane of the road normal `up`
-- (unit). Straight above the marker there is no such direction, so any one in the plane does.
function PickupHologramMath.facing(
	camX: number,
	camY: number,
	camZ: number,
	posX: number,
	posY: number,
	posZ: number,
	upX: number,
	upY: number,
	upZ: number
): (number, number, number)
	local dx, dy, dz = camX - posX, camY - posY, camZ - posZ
	local along = dx * upX + dy * upY + dz * upZ
	dx, dy, dz = dx - along * upX, dy - along * upY, dz - along * upZ
	local len = math.sqrt(dx * dx + dy * dy + dz * dz)
	if len < 1e-6 then
		-- world +Z, flattened (world +X if the normal is Z)
		local ax, az = 0, 1
		if math.abs(upZ) > 0.99 then
			ax, az = 1, 0
		end
		local a = ax * upX + az * upZ
		dx, dy, dz = ax - a * upX, -a * upY, az - a * upZ
		len = math.sqrt(dx * dx + dy * dy + dz * dz)
	end
	return dx / len, dy / len, dz / len
end

-- True on the frame an item's respawn timer runs out.
function PickupHologramMath.finishedRespawn(previousTicks: number, ticksTillReturn: number): boolean
	return ticksTillReturn <= 0 and previousTicks > 0 and previousTicks <= PickupHologramMath.BURST_MAX_JUMP_TICKS
end

-- Unit directions of the burst's dots: an even ring, alternately nearly level and tipped upwards.
function PickupHologramMath.burstDirections(): { { number } }
	local out: { { number } } = {}
	for i = 1, PickupHologramMath.BURST_DOTS do
		local yaw = (i - 1) / PickupHologramMath.BURST_DOTS * 2 * math.pi
		local pitch = math.rad(if i % 2 == 0 then 45 else 8)
		table.insert(out, { math.cos(pitch) * math.sin(yaw), math.sin(pitch), math.cos(pitch) * math.cos(yaw) })
	end
	return out
end

-- The burst `ageSec` after the item returned: fast outwards, shrinking and fading; nil once over.
function PickupHologramMath.burst(ageSec: number): Burst?
	if ageSec < 0 or ageSec >= PickupHologramMath.BURST_SEC then
		return nil
	end
	local t = ageSec / PickupHologramMath.BURST_SEC
	local out = 1 - (1 - t) ^ 2
	local start, stop = PickupHologramMath.BURST_START_RADIUS_M, PickupHologramMath.BURST_END_RADIUS_M
	return {
		radiusM = start + (stop - start) * out,
		dotDiameterM = PickupHologramMath.BURST_DOT_M * (1 - t),
		transparency = t * t,
	}
end

return table.freeze(PickupHologramMath)
