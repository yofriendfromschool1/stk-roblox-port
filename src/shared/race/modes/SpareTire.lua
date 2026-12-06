--!strict
-- src/shared/race/modes/SpareTire.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/spare_tire_ai.cpp:L35-L161 (STK 1.5 rev 18627)
-- Spare tire "kart" of 3-Strikes Battle on large arenas: it drives between the four bounding-box navmesh nodes
-- for its lifespan, and a kart that crashes into it gains one life (max 3). OpenKart models it as a navmesh
-- follower, not a kart (docs/divergences.md): it follows the shortest path to its target node at a fixed
-- fraction of the AI cruise speed.

local ArenaGraph = require("../../track/ArenaGraph")
local ArenaModeTuning = require("./ArenaModeTuning")
local Math3D = require("../../sim/Math3D")

type Vec3 = Math3D.Vec3

export type Tire = {
	active: boolean,
	expiresTick: number,
	targets: { number }, -- the four bounding-box nodes (reversed for odd kart ids, spare_tire_ai.cpp:L48-L52)
	targetIdx: number, -- 1..4 (m_idx + 1)
	node: number, -- current navmesh node
	pos: Vec3,
}

local SpareTire = {}

-- spare_tire_ai.cpp:L35-L53: copy graph bounding-box nodes; odd world ids walk them in reverse.
function SpareTire.new(graph: ArenaGraph.Graph, worldKartId: number): Tire
	local targets = table.clone(graph.bbNodes)
	if worldKartId % 2 ~= 0 then
		local n = #targets
		for i = 1, n // 2 do
			targets[i], targets[n + 1 - i] = targets[n + 1 - i], targets[i]
		end
	end
	local first = graph.nodes[targets[1]]
	return {
		active = false,
		expiresTick = 0,
		targets = targets,
		targetIdx = 1,
		node = targets[1],
		pos = { x = first.center.x, y = first.center.y, z = first.center.z },
	}
end

-- spare_tire_ai.cpp:L113-L123 spawn: random starting target (findDefaultPath: random.get(4)).
-- `randomIndex` is a 1..4 draw from the server's seeded RNG.
function SpareTire.spawn(t: Tire, _graph: ArenaGraph.Graph, nowTick: number, lifespanTicks: number, randomIndex: number)
	t.active = true
	t.expiresTick = nowTick + lifespanTicks
	t.targetIdx = math.clamp(randomIndex, 1, #t.targets)
end

-- spare_tire_ai.cpp:L129-L133 unspawn
function SpareTire.unspawn(t: Tire)
	t.active = false
end

-- Move along the shortest path to the current target; advance to the next of the four nodes on arrival
-- (spare_tire_ai.cpp:L97-L106 findTarget). `speed` is metres per second.
function SpareTire.step(t: Tire, graph: ArenaGraph.Graph, nowTick: number, dt: number, speed: number)
	if not t.active then
		return
	end
	if nowTick > t.expiresTick then -- m_timer < 0 -> unspawn (:L74-L76)
		t.active = false
		return
	end
	local target = t.targets[t.targetIdx]
	if t.node == target then
		t.targetIdx = if t.targetIdx >= #t.targets then 1 else t.targetIdx + 1
		target = t.targets[t.targetIdx]
	end
	local nextNode = ArenaGraph.nextNode(graph, t.node, target)
	if nextNode == nil then
		return
	end
	local goal = graph.nodes[nextNode].center
	local dx, dz = goal.x - t.pos.x, goal.z - t.pos.z
	local dist = math.sqrt(dx * dx + dz * dz)
	local step = speed * dt
	if dist <= step then
		t.pos = { x = goal.x, y = goal.y, z = goal.z }
		t.node = nextNode
	else
		t.pos = { x = t.pos.x + dx / dist * step, y = goal.y, z = t.pos.z + dz / dist * step }
	end
end

-- spare_tire_ai.cpp:L140-L161 crashed: true when a kart at `kartPos` touches the tire.
function SpareTire.touches(t: Tire, kartPos: Vec3): boolean
	if not t.active then
		return false
	end
	local dx, dz = kartPos.x - t.pos.x, kartPos.z - t.pos.z
	local r = ArenaModeTuning.STA_CONTACT_RADIUS_M
	return dx * dx + dz * dz <= r * r and math.abs(kartPos.y - t.pos.y) < ArenaModeTuning.STA_CONTACT_HEIGHT_M
end

return table.freeze(SpareTire)
