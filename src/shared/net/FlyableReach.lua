--!strict
-- src/shared/net/FlyableReach.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Can an in-flight projectile touch the local kart during the next stretch of time? The client rewinds and replays on
-- every snapshot while a projectile exists, because only the replay predicts a hit at the right tick. A projectile
-- that cannot reach the kart (or its splash) inside the replay window and the deferral that follows it does not
-- need that: it may wait for the next scheduled rewind (RewindGate).
-- OpenKart netcode (no upstream counterpart); constants from ItemTuning (STK data/powerup.xml, kart_characteristics.xml).
-- Pure Luau (zero Roblox API).

local ItemTuning = require("../ItemTuning")
local Flyable = require("../sim/Flyable")

local FlyableReach = {}

-- Distance at which a splash or a kart body can still reach the projectile: explosion radius
-- (data/kart_characteristics.xml:L301 radius="6"), a kart half-extent, and the largest projectile radius
-- (basketball, powerup.xml). Horizontal only: a vertical gap only makes a hit less likely.
FlyableReach.MARGIN_M = ItemTuning.bomb.RADIUS + 3.0 + ItemTuning.rubberBall.RADIUS
-- A basketball steers to its target; its speed is capped at the kart's base speed plus MAX_SPEED_OFFSET
-- (rubber_ball.cpp:L294-L364). Base speed of the fastest kart class stays under 30 m/s.
FlyableReach.BASKETBALL_MAX_SPEED = 30.0 + ItemTuning.rubberBall.MAX_SPEED_OFFSET

--- `kartPos` / `kartVel` are the local kart's net state arrays (sim frame, metres) at the acknowledged tick,
--- `horizonSec` how far ahead the answer must hold (replay window plus the rewinds that may be deferred).
--- Straight-line motion is assumed for everything but basketballs: a bounce that turns a projectile toward the kart
--- inside the horizon is not predicted here, so it costs the same as before this check (the next divergence
--- rewind), never a wrong state.
function FlyableReach.mayInteract(
	entry: Flyable.NetFlyableEntry,
	localKartId: number,
	kartPos: { number },
	kartVel: { number },
	horizonSec: number
): boolean
	if entry.ownerId == localKartId then
		return true -- predicted locally; a snapshot without it yet must not erase it
	end
	if entry.bandState > 0 and entry.bandTargetKartId == localKartId then
		return true -- plunger rubber band pulling the local kart
	end
	local px = entry.pos[1] - kartPos[1]
	local pz = entry.pos[3] - kartPos[3]
	if entry.kind == "rubber_ball" then
		local kartSpeed = math.sqrt(kartVel[1] * kartVel[1] + kartVel[3] * kartVel[3])
		local reach = (FlyableReach.BASKETBALL_MAX_SPEED + kartSpeed) * horizonSec + FlyableReach.MARGIN_M
		return px * px + pz * pz <= reach * reach
	end
	local vx = entry.vel[1] - kartVel[1]
	local vz = entry.vel[3] - kartVel[3]
	local vv = vx * vx + vz * vz
	local t = 0.0
	if vv > 1e-9 then
		t = math.clamp(-(px * vx + pz * vz) / vv, 0.0, horizonSec)
	end
	local cx = px + vx * t
	local cz = pz + vz * t
	local margin = FlyableReach.MARGIN_M
	return cx * cx + cz * cz <= margin * margin
end

return FlyableReach
