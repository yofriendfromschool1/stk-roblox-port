--!strict
-- src/shared/net/RewindGate.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Decides, per server snapshot, whether the client rewinds and replays its prediction (docs/decisions.md section 36).
-- A rewind re-simulates every unacknowledged tick inside one render frame: about 1.5 ms a tick on Las Dunas, 27 ticks at
-- 150 ms RTT. Reasons fall into three classes:
--   * divergence: the prediction disagrees with the server (pose, state, a ball the local kart can touch). Always rewinds.
--   * mandatory: the prediction cannot be right without it (input mapping changed, a projectile the local kart owns or
--     can reach inside the replay window). Always rewinds.
--   * precaution: re-sync that only keeps small errors from growing (one second since the last rewind, a distant
--     projectile, a kart close by, a ball out of the local kart's reach). Rewinds at most once per `PRECAUTION_MIN_SNAPSHOTS[reason]` snapshots.
-- OpenKart netcode (no upstream counterpart). Pure Luau (zero Roblox API).

export type Facts = {
	divergence: string?, -- PredictionCheck.rewindReason
	epochChanged: boolean, -- the server remapped input ticks
	ballMismatch: boolean,
	ballNear: boolean?, -- the local kart can touch the ball inside the replay window (nil counts as near)
	flyableMandatory: boolean, -- projectile the kart owns, or one that can reach it
	flyableAny: boolean, -- any projectile in the snapshot or the local world
	kartNearby: boolean,
	secondsSinceRewind: number,
}

export type Budget = {
	snapshotsSinceRewind: number,
	deferred: number,
}

local RewindGate = {}

RewindGate.RESYNC_SEC = 1.0
-- 30 Hz snapshots. A projectile that cannot reach the kart keeps flying in the local world between re-syncs, so one
-- every 8 snapshots (3.75 a second, about 270 ms for a new remote projectile to appear) is enough; a kart within
-- 5 m is re-synced every 4 (7.5 a second, 133 ms).
RewindGate.PRECAUTION_MIN_SNAPSHOTS = table.freeze({
	resync = 1,
	["projectile far"] = 8,
	["kart nearby"] = 4,
	-- A rolling or bouncing sphere ball that other karts push is never predicted exactly. Out of the local kart's reach
	-- it cannot change the replay, so its correction waits for the budget instead of costing a full replay per snapshot.
	["ball far"] = 4,
}) :: { [string]: number }

function RewindGate.newBudget(): Budget
	return { snapshotsSinceRewind = 1000, deferred = 0 }
end

--- The strongest reason for this snapshot, or nil to keep the prediction.
function RewindGate.reason(f: Facts): string?
	if f.divergence ~= nil then
		return f.divergence
	end
	if f.epochChanged then
		return "input mapping"
	end
	if f.ballMismatch and f.ballNear ~= false then
		return "ball"
	end
	if f.flyableMandatory then
		return "projectile near"
	end
	if f.ballMismatch then
		return "ball far"
	end
	if f.flyableAny then
		return "projectile far"
	end
	if f.kartNearby then
		return "kart nearby"
	end
	if f.secondsSinceRewind >= RewindGate.RESYNC_SEC then
		return "resync"
	end
	return nil
end

-- Bumper reach plus ball radius, with margin for a kart the snapshot has not yet moved (m).
RewindGate.BALL_CONTACT_MARGIN_M = 4.0

--- Whether the local kart can touch the ball inside `horizonSec` (the replay window plus the rewinds the budget may
--- defer). Both bodies move at their snapshot speed in the worst direction; only the ground plane matters.
--- `kartPos`, `kartVel`: { x, y, z }; `ball`: SoccerBall.NetState ({ px, py, pz, vx, vy, vz, ... }) or nil.
function RewindGate.ballWithinReach(
	kartPos: { number },
	kartVel: { number },
	ball: { number }?,
	horizonSec: number
): boolean
	if ball == nil then
		return true
	end
	local dx, dz = ball[1] - kartPos[1], ball[3] - kartPos[3]
	local kv = math.sqrt(kartVel[1] * kartVel[1] + kartVel[3] * kartVel[3])
	local bv = math.sqrt(ball[4] * ball[4] + ball[6] * ball[6])
	local reach = RewindGate.BALL_CONTACT_MARGIN_M + (kv + bv) * horizonSec
	return dx * dx + dz * dz <= reach * reach
end

function RewindGate.isPrecaution(reason: string): boolean
	return RewindGate.PRECAUTION_MIN_SNAPSHOTS[reason] ~= nil
end

--- Call once per snapshot. Returns (rewind, deferred). Updates the budget.
function RewindGate.decide(reason: string?, budget: Budget): (boolean, boolean)
	budget.snapshotsSinceRewind += 1
	if reason == nil then
		return false, false
	end
	local minSnapshots = RewindGate.PRECAUTION_MIN_SNAPSHOTS[reason]
	if minSnapshots ~= nil and budget.snapshotsSinceRewind < minSnapshots then
		budget.deferred += 1
		return false, true
	end
	budget.snapshotsSinceRewind = 0
	return true, false
end

return RewindGate
