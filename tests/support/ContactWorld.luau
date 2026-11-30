--!strict
-- tests/support/ContactWorld.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Flat ground and kart builders shared by the kart-kart contact tests.

local KartSolver = require("../../src/shared/sim/KartSolver")
local KartTuning = require("../../src/shared/KartTuning")
local Math3D = require("../../src/shared/sim/Math3D")

local ContactWorld = {}

local query: KartSolver.WorldQuery = {
	raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, maxDist: number): any
		if dir.y < -0.5 and origin.y >= 0.0 and origin.y + dir.y * maxDist <= 0.0 then
			local t = -origin.y / dir.y
			return {
				point = { x = origin.x + dir.x * t, y = 0.0, z = origin.z + dir.z * t },
				normal = { x = 0, y = 1, z = 0 },
				distance = t,
				materialName = "road.jpg",
			}
		end
		return nil
	end,
}
ContactWorld.query = query

function ContactWorld.input(accel: number, brake: boolean, nitro: boolean): KartSolver.KartInput
	return {
		accel = accel,
		brake = brake,
		steer = 0.0,
		drift = false,
		nitro = nitro,
		fire = false,
		lookBack = false,
	}
end

function ContactWorld.makeKart(x: number, z: number, yaw: number, speed: number): KartSolver.KartState
	local prof = KartTuning.buildProfileForKart("tux", "best")
	local k = KartSolver.createState(prof, { x = x, y = 0.30, z = z }, yaw)
	k.linVel = { x = math.sin(yaw) * speed, y = 0.0, z = math.cos(yaw) * speed }
	k.speed = speed
	return k
end

return table.freeze(ContactWorld)
