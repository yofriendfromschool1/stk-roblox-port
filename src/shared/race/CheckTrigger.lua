--!strict
-- src/shared/race/CheckTrigger.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/check_trigger.cpp:L28-L55, src/tracks/check_sphere.cpp:L33-L73,
-- src/tracks/check_cylinder.cpp:L29-L81, and src/tracks/track_object_presentation.cpp:L1103-L1227 (STK 1.5).
-- Pure-Luau deterministic 120 Hz trigger evaluator (point/sphere/cylinder) with net-state round-trip
-- (zero Roblox API, zero wall-clock timers).

local FixedStep = require("../sim/FixedStep")

export type TriggerSpec = {
	id: string,
	triggerType: string, -- "point" | "sphere" | "cylinder"
	pos: { number }, -- STK metres { x, y, z }
	action: string,
	reenableTimeoutSec: number?, -- track_object_presentation.cpp:L1126 (default 999999.9)
	distance: number?, -- check_trigger.cpp:L31 (point trigger radius)
	radius: number?, -- check_sphere.cpp:L38 / check_cylinder.cpp:L36
	height: number?, -- check_cylinder.cpp:L35
	libraryId: string?,
	libraryName: string?,
	triggeredObject: string?,
}

export type TriggerState = {
	spec: TriggerSpec,
	triggerType: string,
	cx: number,
	cy: number,
	cz: number,
	radiusSq: number,
	reenableTimeoutTicks: number,
	-- Deterministic 120 Hz tick counters (never tick()/os.clock()).
	-- Initialized to -COOLDOWN_TICKS so tick 0 can fire immediately if a kart starts inside.
	lastTriggeredTick: number,
	reenableAtTick: number,
	isInside: { [string]: boolean },
}

export type TriggerEvent = {
	triggerId: string,
	action: string,
	libraryId: string?,
	libraryName: string?,
	triggeredObject: string?,
	kartKey: string,
	tick: number,
}

export type World = {
	triggers: { TriggerState },
	byId: { [string]: TriggerState },
}

export type NetState = {
	{
		id: string,
		lastTriggeredTick: number,
		reenableAtTick: number,
		isInside: { [string]: boolean },
	}
}

local CheckTrigger = {}

local PHYSICS_HZ = math.round(1.0 / FixedStep.FIXED_DT)

-- check_trigger.cpp:L46: 2000 ms cooldown -> 240 ticks at 120 Hz.
CheckTrigger.COOLDOWN_TICKS = math.round(2.0 * PHYSICS_HZ)
-- track_object_presentation.cpp:L1126: default reenable-timeout = 999999.9 s.
CheckTrigger.DEFAULT_REENABLE_TIMEOUT_SEC = 999999.9

local function timeoutSecToTicks(sec: number?): number
	local s = if sec ~= nil then sec else CheckTrigger.DEFAULT_REENABLE_TIMEOUT_SEC
	if s <= 0 then
		return 0
	end
	return math.round(s * PHYSICS_HZ)
end

function CheckTrigger.create(specs: { TriggerSpec }?): World
	local world: World = { triggers = {}, byId = {} }
	local list: { TriggerSpec } = specs or {}
	for _, spec in list do
		local tType = string.lower(spec.triggerType or "point")
		if tType ~= "sphere" and tType ~= "cylinder" then
			tType = "point"
		end
		local r = if tType == "point" then (spec.distance or 1.0) else (spec.radius or 1.0)
		local p = spec.pos
		local state: TriggerState = {
			spec = spec,
			triggerType = tType,
			cx = p[1] or 0.0,
			cy = p[2] or 0.0,
			cz = p[3] or 0.0,
			radiusSq = r * r,
			reenableTimeoutTicks = timeoutSecToTicks(spec.reenableTimeoutSec),
			lastTriggeredTick = -CheckTrigger.COOLDOWN_TICKS,
			reenableAtTick = 0,
			isInside = {},
		}
		table.insert(world.triggers, state)
		world.byId[spec.id] = state
	end
	return world
end

function CheckTrigger.reset(world: World): ()
	for _, trig in world.triggers do
		trig.lastTriggeredTick = -CheckTrigger.COOLDOWN_TICKS
		trig.reenableAtTick = 0
		table.clear(trig.isInside)
	end
end

-- Tests a single kart movement (oldPos -> newPos) at deterministic `currentTick` against all triggers.
-- Returns an array of fired TriggerEvents (empty when none fire).
function CheckTrigger.stepKart(
	world: World,
	kartKey: string,
	oldPos: { x: number, y: number, z: number },
	newPos: { x: number, y: number, z: number },
	currentTick: number
): { TriggerEvent }
	local fired: { TriggerEvent } = {}
	if #world.triggers == 0 then
		return fired
	end
	for _, trig in world.triggers do
		local triggered = false
		if trig.triggerType == "point" then
			-- check_trigger.cpp:L46-L54: 2000 ms (240 ticks) cooldown + 3D squared distance check.
			if currentTick >= trig.lastTriggeredTick + CheckTrigger.COOLDOWN_TICKS then
				local dx = newPos.x - trig.cx
				local dy = newPos.y - trig.cy
				local dz = newPos.z - trig.cz
				if dx * dx + dy * dy + dz * dz < trig.radiusSq then
					trig.lastTriggeredTick = currentTick
					triggered = true
				end
			end
		elseif trig.triggerType == "sphere" then
			-- check_sphere.cpp:L65-L72: enter or leave 3D sphere.
			local odx, ody, odz = oldPos.x - trig.cx, oldPos.y - trig.cy, oldPos.z - trig.cz
			local ndx, ndy, ndz = newPos.x - trig.cx, newPos.y - trig.cy, newPos.z - trig.cz
			local oldDist2 = odx * odx + ody * ody + odz * odz
			local newDist2 = ndx * ndx + ndy * ndy + ndz * ndz
			trig.isInside[kartKey] = newDist2 < trig.radiusSq
			triggered = (oldDist2 >= trig.radiusSq and newDist2 < trig.radiusSq)
				or (oldDist2 < trig.radiusSq and newDist2 >= trig.radiusSq)
		else
			-- check_cylinder.cpp:L65-L75: 2D XZ enter or leave cylinder.
			local odx, odz = oldPos.x - trig.cx, oldPos.z - trig.cz
			local ndx, ndz = newPos.x - trig.cx, newPos.z - trig.cz
			local oldDist2 = odx * odx + odz * odz
			local newDist2 = ndx * ndx + ndz * ndz
			trig.isInside[kartKey] = newDist2 < trig.radiusSq
			triggered = (oldDist2 >= trig.radiusSq and newDist2 < trig.radiusSq)
				or (oldDist2 < trig.radiusSq and newDist2 >= trig.radiusSq)
		end

		if triggered then
			-- track_object_presentation.cpp:L1200-L1205: reenable-timeout gate on the action itself.
			if currentTick >= trig.reenableAtTick then
				trig.reenableAtTick = currentTick + trig.reenableTimeoutTicks
				table.insert(fired, {
					triggerId = trig.spec.id,
					action = trig.spec.action,
					libraryId = trig.spec.libraryId,
					libraryName = trig.spec.libraryName,
					triggeredObject = trig.spec.triggeredObject,
					kartKey = kartKey,
					tick = currentTick,
				})
			end
		end
	end
	return fired
end

function CheckTrigger.captureNetState(world: World): NetState
	local out: NetState = {}
	for _, trig in world.triggers do
		table.insert(out, {
			id = trig.spec.id,
			lastTriggeredTick = trig.lastTriggeredTick,
			reenableAtTick = trig.reenableAtTick,
			isInside = table.clone(trig.isInside),
		})
	end
	return out
end

function CheckTrigger.applyNetState(world: World, state: NetState?): ()
	if state == nil then
		return
	end
	for _, entry in state do
		local trig = world.byId[entry.id]
		if trig ~= nil then
			trig.lastTriggeredTick = entry.lastTriggeredTick
			trig.reenableAtTick = entry.reenableAtTick
			table.clear(trig.isInside)
			for k, v in entry.isInside do
				trig.isInside[k] = v
			end
		end
	end
end

return table.freeze(CheckTrigger)
