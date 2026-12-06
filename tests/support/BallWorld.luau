--!strict
-- tests/support/BallWorld.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- An analytic rectangular pitch for the ball specs: a floor at y = 0 and four vertical walls. Implements the
-- KartSolver.WorldQuery raycast contract (plane hits only; `distance`, `point`, `normal`).

local KartSolver = require("../../src/shared/sim/KartSolver")
local Math3D = require("../../src/shared/sim/Math3D")

local BallWorld = {}

type Plane = { nx: number, ny: number, nz: number, d: number } -- n . p = d

function BallWorld.pitch(halfX: number, halfZ: number, wallHeight: number): KartSolver.WorldQuery
	local planes: { Plane } = {
		{ nx = 0, ny = 1, nz = 0, d = 0 },
		{ nx = -1, ny = 0, nz = 0, d = -halfX }, -- wall at +x faces -x
		{ nx = 1, ny = 0, nz = 0, d = -halfX }, -- wall at -x faces +x
		{ nx = 0, ny = 0, nz = -1, d = -halfZ },
		{ nx = 0, ny = 0, nz = 1, d = -halfZ },
	}
	local query: KartSolver.WorldQuery = {
		raycast = function(origin: Math3D.Vec3, dir: Math3D.Vec3, length: number): any
			local best: any = nil
			local bestT = math.huge
			for _, p in planes do
				local denom = p.nx * dir.x + p.ny * dir.y + p.nz * dir.z
				if denom < -1e-9 then
					local t = (p.d - (p.nx * origin.x + p.ny * origin.y + p.nz * origin.z)) / denom
					if t >= 0 and t <= length and t < bestT then
						local hx, hy, hz = origin.x + dir.x * t, origin.y + dir.y * t, origin.z + dir.z * t
						local inside = math.abs(hx) <= halfX + 1e-6
							and math.abs(hz) <= halfZ + 1e-6
							and hy <= wallHeight
						if inside then
							bestT = t
							best = {
								distance = t,
								point = { x = hx, y = hy, z = hz },
								normal = { x = p.nx, y = p.ny, z = p.nz },
								materialName = "road.jpg",
							}
						end
					end
				end
			end
			return best
		end,
	}
	return query
end

return table.freeze(BallWorld)
