--!strict
-- src/shared/net/AfkPolicy.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/network/protocols/server_lobby.cpp:L1504-L1560 (STK 1.5 rev 18627) kick-idle-player-seconds:
-- during a game STK disconnects a player with no network activity for 60 s (server_config.hpp:L344-L351), unless
-- they have finished. OpenKart watches driving input instead, warns at 20 s and at 30 s returns the player to the
-- lobby room without disconnecting them (docs/divergences.md "Online AFK check"). Pure Luau so Lune can test it.

local AfkPolicy = {}

AfkPolicy.WARN_SEC = 20
AfkPolicy.KICK_SEC = 30
-- A resting analogue stick or thumb must not count as driving.
AfkPolicy.STEER_DEADZONE = 0.2
AfkPolicy.ACCEL_DEADZONE = 0.05

export type Input = {
	accel: number,
	brake: boolean,
	steer: number,
	drift: boolean,
	nitro: boolean?,
	fire: boolean?,
	lookBack: boolean?,
}

export type Event = "WARN" | "CLEAR" | "KICK"

export type State = { idleSec: number, warned: boolean, kicked: boolean }

export type Tracker = {
	states: { [any]: State }, -- per racer
	benched: { [number]: boolean }, -- userIds taken out of the running match, until it ends
}

function AfkPolicy.newTracker(): Tracker
	return { states = {}, benched = {} }
end

-- A new match: everyone starts fresh and nobody is benched.
function AfkPolicy.reset(tracker: Tracker): ()
	table.clear(tracker.states)
	table.clear(tracker.benched)
end

function AfkPolicy.isActive(input: Input, rescueRequested: boolean): boolean
	return rescueRequested
		or input.brake
		or input.drift
		or input.nitro == true
		or input.fire == true
		or input.lookBack == true
		or math.abs(input.accel) > AfkPolicy.ACCEL_DEADZONE
		or math.abs(input.steer) > AfkPolicy.STEER_DEADZONE
end

-- Call once per simulation tick per human racer. `gameplay` is false while the player cannot be expected to drive
-- (loading, the 3-2-1-GO countdown, finished, eliminated): the idle clock is frozen there. KICK is returned once.
function AfkPolicy.step(tracker: Tracker, key: any, gameplay: boolean, active: boolean, dt: number): Event?
	local state = tracker.states[key]
	if state == nil then
		state = { idleSec = 0, warned = false, kicked = false }
		tracker.states[key] = state
	end
	local s = state :: State
	if s.kicked or not gameplay then
		return nil
	end
	if active then
		local wasWarned = s.warned
		s.idleSec = 0
		s.warned = false
		return if wasWarned then "CLEAR" else nil
	end
	s.idleSec += dt
	-- Summed 1/120 s steps land just short of the whole second.
	if s.idleSec >= AfkPolicy.KICK_SEC - 1e-6 then
		s.kicked = true
		return "KICK"
	end
	if not s.warned and s.idleSec >= AfkPolicy.WARN_SEC - 1e-6 then
		s.warned = true
		return "WARN"
	end
	return nil
end

function AfkPolicy.warningText(secondsLeft: number): string
	return string.format("AFK warning: returning to lobby in %ds...", math.max(0, math.ceil(secondsLeft)))
end

AfkPolicy.REMOVED_TEXT = "You were returned to the lobby for being AFK."

return table.freeze(AfkPolicy)
