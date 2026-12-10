--!strict
-- src/shared/input/InputLatch.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Carries one-shot input events (fire presses, rescue, Studio nitro grant) from render frames to fixed ticks.
-- A press that lands on a frame running zero fixed ticks used to be discarded when the next frame re-sampled;
-- here each press waits until a tick consumes it. Also timestamps the first changed input so the F3 overlay can show
-- Input->Sim latency.
-- OpenKart netcode (no upstream counterpart). STK reads the held fire state once per update
-- (src/karts/kart.cpp:L1643-L1661), so a tap shorter than one tick is lost there; this port keeps it
-- (docs/divergences.md). Pure Luau (zero Roblox API).

export type KartInput = {
	accel: number,
	brake: boolean,
	steer: number,
	drift: boolean,
	nitro: boolean?,
	fire: boolean?,
	lookBack: boolean?,
	skidControl: ("LEFT" | "NONE" | "NO_DIRECTION" | "RIGHT")?,
	instantSteer: boolean?,
}

export type Latch = {
	presses: number, -- fire presses not yet sent
	pressAt: { number }, -- InputBegan time of each pending press (parallel to `presses`)
	reset: boolean,
	resetAt: number?,
	grant: boolean,
	held: KartInput?, -- the newest frame's held state
	lastHeld: KartInput?, -- previous frame's, to detect a change
	changeAt: number?, -- when the first not yet consumed change was seen
	lastSentFire: boolean,
	dropped: number, -- presses discarded (suppression, queue overflow)
}

local InputLatch = {}

-- Four taps inside the 2 s of history is already more than a hand can do on one button.
InputLatch.MAX_QUEUED_PRESSES = 4

function InputLatch.new(): Latch
	return {
		presses = 0,
		pressAt = {},
		reset = false,
		resetAt = nil,
		grant = false,
		held = nil,
		lastHeld = nil,
		changeAt = nil,
		lastSentFire = false,
		dropped = 0,
	}
end

local function heldChanged(a: KartInput, b: KartInput): boolean
	return a.accel ~= b.accel
		or a.brake ~= b.brake
		or a.steer ~= b.steer
		or a.drift ~= b.drift
		or (a.nitro == true) ~= (b.nitro == true)
		or (a.fire == true) ~= (b.fire == true)
		or (a.lookBack == true) ~= (b.lookBack == true)
end

--- Call once per render frame. `presses` is the number of fire presses since the last frame, `edgeAt` the time of
--- the newest bound InputBegan (so the latency includes the wait for the frame), `now` the frame time.
function InputLatch.noteFrame(
	l: Latch,
	held: KartInput,
	presses: number,
	reset: boolean,
	grant: boolean,
	now: number,
	edgeAt: number?
)
	local stamp = if edgeAt ~= nil and edgeAt <= now then edgeAt else now
	for _ = 1, presses do
		if l.presses >= InputLatch.MAX_QUEUED_PRESSES then
			l.dropped += 1
		else
			l.presses += 1
			table.insert(l.pressAt, stamp)
		end
	end
	if reset then
		l.reset = true
		if l.resetAt == nil then
			l.resetAt = stamp
		end
	end
	if grant then
		l.grant = true
	end
	local previous = l.lastHeld
	if previous ~= nil and l.changeAt == nil and heldChanged(previous, held) then
		l.changeAt = stamp
	end
	l.lastHeld = held
	l.held = held
end

--- Call once per fixed tick, before the input is pushed and stepped. Returns the input for this tick, whether to
--- send the rescue and grant flags with it, and the Input->Sim latency in ms of the oldest event it carries.
--- N queued presses become N fire edges: after a tick that sent fire, the next sends a release first, because the
--- solver only acts on a rising edge (KartSolver.stepWithItems `fireWasDown`).
function InputLatch.consumeTick(l: Latch, now: number): (KartInput, boolean, boolean, number?)
	local held = l.held
	local out: KartInput = if held ~= nil
		then table.clone(held)
		else { accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
	local latency: number? = nil
	local function note(at: number?)
		if at ~= nil then
			local ms = math.max(0, (now - at) * 1000)
			if latency == nil or ms > latency then
				latency = ms
			end
		end
	end

	local fire = out.fire == true
	if l.presses > 0 then
		if l.lastSentFire then
			fire = false -- release gap so the next tick is a rising edge
		else
			fire = true
			l.presses -= 1
			note(table.remove(l.pressAt, 1))
		end
	end
	out.fire = fire
	l.lastSentFire = fire

	local reset = l.reset
	if reset then
		note(l.resetAt)
		l.reset = false
		l.resetAt = nil
	end
	local grant = l.grant
	l.grant = false

	if l.changeAt ~= nil then
		note(l.changeAt)
		l.changeAt = nil
	end
	return out, reset, grant, latency
end

--- Discards every pending event (input suppressed: menu, pause, eliminated). Returns how many presses were lost.
function InputLatch.drop(l: Latch): number
	local lost = l.presses
	l.dropped += lost
	l.presses = 0
	table.clear(l.pressAt)
	l.reset = false
	l.resetAt = nil
	l.grant = false
	l.changeAt = nil
	l.lastSentFire = false
	return lost
end

return InputLatch
