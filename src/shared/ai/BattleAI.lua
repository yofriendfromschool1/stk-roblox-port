--!strict
-- src/shared/ai/BattleAI.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/battle_ai.cpp:L70-L181 (findClosestKart, findTarget) (STK 1.5 rev 18627)
-- Battle role: collect items while the kart has no powerup, otherwise hunt the closest kart; chase a spawned
-- spare tire when low on lives.

local ArenaAI = require("./ArenaAI")
local ArenaGraph = require("../track/ArenaGraph")
local ItemTuning = require("../ItemTuning")
local KartSolver = require("../sim/KartSolver")
local Math3D = require("../sim/Math3D")

type Vec3 = Math3D.Vec3

export type Other = {
	id: string,
	pos: Vec3,
	node: number?,
	isHuman: boolean,
	eliminated: boolean,
	isSpareTire: boolean?,
}

local BattleAI = {}

-- battle_ai.cpp:L102-L117: easy skips human players unless only they are left; best only chases humans.
local function consider(difficulty: string, other: Other, aliveAi: number): boolean
	if difficulty == "easy" then
		return not (other.isHuman and aliveAi > 1)
	elseif difficulty == "best" then
		return other.isHuman
	end
	return true
end

-- battle_ai.cpp:L139-L181 findTarget + findClosestKart. `lives` is this kart's lives (nil outside 3-Strikes),
-- `spareTiresActive` whether any spare tire is on the field, `tires` the active tires as Other entries.
function BattleAI.findTarget(
	ai: ArenaAI.State,
	selfId: string,
	_selfPos: Vec3,
	others: { Other },
	ctx: ArenaAI.Context,
	opts: { lives: number?, tires: { Other }? },
	kart: KartSolver.KartState
): (ArenaAI.Target?, ArenaAI.ClosestKart?)
	local difficulty = ai.difficulty
	local findSta = false
	local tires = opts.tires or {}
	if #tires > 0 and opts.lives ~= nil then
		if difficulty == "easy" or difficulty == "medium" then
			findSta = opts.lives == 1
		else
			findSta = opts.lives ~= 3
		end
	end
	local aliveAi = 0
	for _, o in others do
		if not o.isHuman and not o.eliminated and o.id ~= selfId then
			aliveAi += 1
		end
	end
	local pool: { Other } = if findSta then tires else others
	local best: Other? = nil
	local bestDist = 99999.0
	for _, o in pool do
		if o.id == selfId or (o.eliminated and not findSta) then
			continue
		end
		if not findSta and not consider(difficulty, o, aliveAi) then
			continue
		end
		local d = ArenaGraph.distance(ai.graph, ai.currentNode, o.node)
		if d <= bestDist then
			best, bestDist = o, d
		end
	end
	local closest: ArenaAI.ClosestKart? = ctx.closest
	local targetPoint: Vec3? = if best ~= nil then best.pos else nil
	local targetNode: number? = if best ~= nil then best.node else nil
	if best ~= nil and closest ~= nil then
		closest = {
			pos = best.pos,
			node = best.node,
			invulnerable = closest.invulnerable,
			hasSwatter = closest.hasSwatter,
			squashed = closest.squashed,
			speed = closest.speed,
			distance = bestDist,
		}
	end
	-- no powerup and no swatter: go for an item (tryCollectItem), unless chasing a spare tire
	local wantsItem = kart.heldPowerup == ItemTuning.POWERUP_NONE
		and kart.attachmentType ~= ItemTuning.ATTACHMENT_SWATTER
		and not findSta
	if wantsItem then
		local p, n = ArenaAI.tryCollectItem(ai, kart, ctx, ai.targetNode)
		if p ~= nil then
			return { point = p, node = n }, closest
		end
	end
	if targetPoint == nil then
		return nil, closest
	end
	return { point = targetPoint, node = targetNode }, closest
end

return BattleAI
