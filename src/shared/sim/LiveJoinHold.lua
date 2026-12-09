--!strict
-- src/shared/sim/LiveJoinHold.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart.cpp:L1427-L1440 (a live-join kart is pinned 3.0 m above its starting transform with zero
-- velocity and forces while m_live_join_util > ticksSinceStart) and src/network/protocols/server_lobby.cpp:L1436-L1439
-- (the hold lasts 3 s so every peer receives the new kart first) (STK 1.5 rev 18627)
-- The server and the predicting client apply the same hold after each kart step, so a replay matches.
-- It is not an invulnerability timer: upstream has none for live joiners.

local KartSolver = require("./KartSolver")
local KartTuning = require("../KartTuning")
local Math3D = require("./Math3D")

type Vec3 = { x: number, y: number, z: number }

export type Hold = {
	pos: Vec3, -- the starting transform, metres
	rot: Math3D.Quat,
	untilTick: number, -- the kart is held while tick < untilTick
}

local LiveJoinHold = {}

function LiveJoinHold.new(startPos: Vec3, yawRad: number, untilTick: number): Hold
	return {
		pos = { x = startPos.x, y = startPos.y, z = startPos.z },
		rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yawRad),
		untilTick = untilTick,
	}
end

-- The client does not know the arena start pose; it rebuilds the hold from the first snapshot it gets while the kart
-- hovers (that state is already `hoverHeightM` above the start).
function LiveJoinHold.fromNet(netPos: { number }, netRot: { number }, untilTick: number): Hold
	return {
		pos = { x = netPos[1], y = netPos[2] - KartTuning.liveJoin.hoverHeightM, z = netPos[3] },
		rot = { w = netRot[1], x = netRot[2], y = netRot[3], z = netRot[4] },
		untilTick = untilTick,
	}
end

function LiveJoinHold.untilTickFor(currentTick: number): number
	return currentTick + KartTuning.liveJoin.holdTicks
end

function LiveJoinHold.isActive(hold: Hold?, tick: number): boolean
	return hold ~= nil and tick < hold.untilTick
end

-- Re-pins the kart. Returns true while the hold is still running (false once released, or with no hold).
function LiveJoinHold.apply(hold: Hold?, state: KartSolver.KartState, tick: number): boolean
	if hold == nil or tick >= hold.untilTick then
		return false
	end
	state.pos = { x = hold.pos.x, y = hold.pos.y + KartTuning.liveJoin.hoverHeightM, z = hold.pos.z }
	state.rot = hold.rot
	state.linVel = { x = 0, y = 0, z = 0 }
	state.angVel = { x = 0, y = 0, z = 0 }
	state.speed = 0
	return true
end

return table.freeze(LiveJoinHold)
