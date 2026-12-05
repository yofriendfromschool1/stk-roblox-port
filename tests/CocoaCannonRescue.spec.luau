--!strict
-- tests/CocoaCannonRescue.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- cocoa_temple's end-of-map gap (scene.xml <cannon>, STK 1.5): a cannon flight over the reset plane below never
-- rescues (kart.cpp:L1696-L1708 has no rule for a reset surface under an airborne kart), and a kart that clears the
-- gap ballistically off the booster pad is not edge-rescued either while it stays in the driveline corridor.

local CheckCannon = require("../src/shared/race/CheckCannon")
local EdgeRescue = require("../src/shared/sim/EdgeRescue")
local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local CocoaTempleData = require("../src/shared/track/CocoaTempleData")

local DT = FixedStep.FIXED_DT

-- Only the reset plane (physics-only reset_plane.spm, y = -13.6) lies below the gap; there is no drivable ground.
local RESET_BELOW: any = {
	raycast = function(origin: Math3D.Vec3, _dir: Math3D.Vec3, length: number)
		local depth = origin.y - -13.6
		if depth >= 0 and depth <= length then
			return {
				distance = depth,
				point = { x = origin.x, y = -13.6, z = origin.z },
				normal = { x = 0, y = 1, z = 0 },
				materialName = "seabed.jpg",
			}
		end
		return nil
	end,
}

local VOID: KartSolver.WorldQuery = {
	raycast = function(): KartSolver.RayHit?
		return nil
	end,
}

local function input(): KartSolver.KartInput
	return { accel = 1.0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
end

local function edge(pos: Math3D.Vec3, vy: number, ticks: number, isRescuing: boolean): boolean
	local hit = EdgeRescue.evaluate({
		numWheelsGrounded = 0,
		pos = pos,
		linVelY = vy,
		airborneDescentTicks = ticks,
		racePhase = "RACE_PHASE",
		isRescuing = isRescuing,
		hasItemAnimation = false,
		worldQuery = RESET_BELOW,
		drivelineQuadCenters = CocoaTempleData.drivelineQuadCenters :: any,
		drivelineBranches = CocoaTempleData.drivelineBranches :: any,
		activeBranchIdx = nil,
		hintQuadIdx = nil,
	})
	return hit
end

return {
	{
		name = "cocoa_temple cannon flight over the reset plane never rescues and lands on the target line",
		fn = function()
			local cannon = CheckCannon.build(CocoaTempleData.cannons[1] :: any, false) :: CheckCannon.Cannon
			local profile = KartTuning.buildProfileForKart("tux", "best")
			local kart = KartSolver.createState(profile, { x = -54.0, y = 11.3, z = -55.4 }, 0)
			kart.linVel = { x = 0, y = 0, z = 25 }
			kart.speed = 25
			assert(KartSolver.triggerCannon(kart, cannon), "flight starts")
			local rescuedTicks, ticks = 0, 0
			local descent = 0
			while KartSolver.isRescuing(kart) do
				KartSolver.step(kart, input(), VOID, DT)
				ticks += 1
				descent += 1
				-- The server/client rescue gate: every trigger is ANDed with `not isRescuing`.
				local edgeHit = edge(
					kart.pos,
					-8.0,
					math.max(descent, EdgeRescue.AIRBORNE_GRACE_TICKS),
					KartSolver.isRescuing(kart)
				)
				local voidReset = kart.pos.y < CocoaTempleData.voidResetYMeters
				if (voidReset or kart.resetTriggered or edgeHit) and not KartSolver.isRescuing(kart) then
					rescuedTicks += 1
				end
				assert(ticks < 1000, "flight terminates")
			end
			assert(ticks >= 200 and ticks <= 215, "flight lasts the curve duration (1.73 s): " .. ticks)
			assert(rescuedTicks == 0, "no rescue fires during flight")
			local target = CocoaTempleData.cannons[1].target1
			assert(math.abs(kart.pos.z - target[3]) < 2.0, "lands on the target line z: " .. kart.pos.z)
			assert(math.abs(kart.pos.y - target[2]) < 2.0, "lands on the target line y: " .. kart.pos.y)
			assert(not kart.resetTriggered, "no reset contact")
		end,
	},
	{
		name = "cocoa_temple: a ballistic jump off the booster pad is not edge-rescued above a reset plane inside the corridor",
		fn = function()
			-- Observed AI launch off the pad lip: ~33 m/s along +z, 5.7 m/s up, kart gravity ~10.8 m/s^2.
			local x, y, z, vy, g = -55.0, 6.9, -54.7, 5.7, 10.8
			local descent = 0
			local rescued = false
			local t = 0.0
			while y > -0.9 and t < 3.0 do
				t += DT
				vy -= g * DT
				y += vy * DT
				z += 33.3 * DT
				if vy < EdgeRescue.MIN_FALL_VEL_MPS then
					descent += 1
				end
				if edge({ x = x, y = y, z = z }, vy, descent, false) then
					rescued = true
				end
			end
			assert(not rescued, "no edge rescue during the gap jump")
			assert(z > -13.8, "the jump clears the gap onto the far road: z=" .. z)
		end,
	},
	{
		name = "edge rescue still fires for a kart falling away from the corridor over the reset plane",
		fn = function()
			assert(
				edge({ x = -110, y = 2.0, z = -30 }, -9.0, EdgeRescue.AIRBORNE_GRACE_TICKS, false),
				"off-corridor fall"
			)
			assert(
				edge({ x = -55, y = -6.0, z = -30 }, -9.0, EdgeRescue.AIRBORNE_GRACE_TICKS, false),
				"below the track height inside the corridor"
			)
			assert(
				not edge({ x = -55, y = 2.0, z = -30 }, -9.0, EdgeRescue.AIRBORNE_GRACE_TICKS, true),
				"never while rescuing"
			)
		end,
	},
}
