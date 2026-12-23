--!strict
-- src/shared/sim/EdgeRescue.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Instant off-track / edge rescue detector.
-- Upstream STK 1.5 (src/karts/kart.cpp:L1696-L1708) rescues when !material and
-- (min->getY() - y > 17 || dist_to_sector > 25); this module triggers when
-- airborne + descending past grace ticks with no drivable surface within
-- RESCUE_PROBE_DEPTH_M below and outside/below the driveline corridor
-- (divergence logged in docs/divergences.md).

local SurfaceMaterials = require("../track/SurfaceMaterials")

export type EdgeRescueInput = {
	numWheelsGrounded: number,
	pos: { x: number, y: number, z: number },
	linVelY: number,
	airborneDescentTicks: number,
	racePhase: string,
	isRescuing: boolean,
	hasItemAnimation: boolean,
	worldQuery: any?,
	drivelineQuadCenters: { { x: number, y: number?, z: number } }?,
	drivelineBranches: { any }?,
	activeBranchIdx: number?,
	hintQuadIdx: number?,
	-- Never rescue in mid-air over a reset surface; the kart must touch it first (kart.cpp:L1711,
	-- `isDriveReset() && isOnGround()`). Set per track (`edgeRescueDefersToReset`).
	deferToResetContact: boolean?,
}

local EdgeRescue = {}

EdgeRescue.RESCUE_PROBE_DEPTH_M = 30.0
EdgeRescue.AIRBORNE_GRACE_TICKS = 30 -- 0.25 s at 120 Hz
EdgeRescue.MIN_FALL_VEL_MPS = -3.0
EdgeRescue.CORRIDOR_MAX_DIST_M = 15.0
EdgeRescue.CORRIDOR_BELOW_TOLERANCE_M = 2.0

local DOWN_DIR = { x = 0, y = -1, z = 0 }

-- Does the game put this kart back by itself this tick? (A rescue the player asks for is not decided here.)
-- Easter Egg Hunt: eggs lie off the road, in pits and on reset floors, so nothing pulls a kart back there; only the
-- void plane far below the map does, or it would fall forever (docs/divergences.md).
function EdgeRescue.wantsAutoRescue(t: {
	eggHunt: boolean,
	posY: number,
	voidY: number,
	resetTriggered: boolean,
	offTrack: boolean,
	stuck: boolean?,
}): boolean
	if t.posY < t.voidY then
		return true
	end
	return not t.eggHunt and (t.resetTriggered or t.offTrack or t.stuck == true)
end

function EdgeRescue.evaluate(params: EdgeRescueInput): (boolean, number)
	if
		params.numWheelsGrounded > 0
		or params.isRescuing
		or params.hasItemAnimation
		or not (params.racePhase == "RACE_PHASE" or params.racePhase == "GO_PHASE" or params.racePhase == "DELAY_FINISH_PHASE")
		or params.linVelY >= EdgeRescue.MIN_FALL_VEL_MPS
	then
		return false, 0
	end

	local nextTicks = params.airborneDescentTicks + 1
	if nextTicks < EdgeRescue.AIRBORNE_GRACE_TICKS then
		return false, nextTicks
	end

	if params.worldQuery ~= nil then
		local hit = params.worldQuery.raycast(params.pos, DOWN_DIR, EdgeRescue.RESCUE_PROBE_DEPTH_M)
		if hit ~= nil then
			local mat = SurfaceMaterials.get(hit.materialName)
			if not mat.reset and mat.collisionReaction ~= "reset" then
				return false, nextTicks
			end
			if params.deferToResetContact == true then
				return false, nextTicks
			end
			-- A reset surface below does not rescue by itself: a kart jumping a gap along the driveline (cocoa_temple's
			-- end-of-map jump over a reset plane) is still inside the corridor tests below, and touching the reset
			-- surface rescues on contact (SurfaceMaterials reset / collisionReaction).
		end
	end

	-- Inside the driveline corridor and not below the road: a jump along the track, not a fall off it. The 3-D nearest
	-- quad is the wrong yardstick mid-jump (a kart high above the far road is "nearer" to the take-off quad), so every
	-- driveline point is tested horizontally; this only runs while airborne and descending.
	if params.drivelineQuadCenters ~= nil and #params.drivelineQuadCenters > 0 then
		local maxDistSq = EdgeRescue.CORRIDOR_MAX_DIST_M * EdgeRescue.CORRIDOR_MAX_DIST_M
		local function inCorridor(points: { { x: number, y: number?, z: number } }): boolean
			for _, q in points do
				local dx = params.pos.x - q.x
				local dz = params.pos.z - q.z
				if
					dx * dx + dz * dz <= maxDistSq
					and params.pos.y >= (q.y or params.pos.y) - EdgeRescue.CORRIDOR_BELOW_TOLERANCE_M
				then
					return true
				end
			end
			return false
		end
		if inCorridor(params.drivelineQuadCenters) then
			return false, nextTicks
		end
		local branches: { any } = params.drivelineBranches or {}
		for _, branch in branches do
			if branch.points ~= nil and inCorridor(branch.points) then
				return false, nextTicks
			end
		end
	end

	return true, nextTicks
end

return EdgeRescue
