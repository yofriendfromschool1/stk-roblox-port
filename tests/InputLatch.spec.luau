--!strict
-- tests/InputLatch.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Fire taps, rescue and nitro-grant requests reach a fixed tick even when the frame that saw them runs none
-- (a 240 fps display runs zero 120 Hz ticks on every other frame).

local FixedStep = require("../src/shared/sim/FixedStep")
local InputLatch = require("../src/shared/input/InputLatch")

type TestCase = { name: string, fn: () -> () }

local function expect(value: any, message: string?): any
	if not value then
		error(message or "expectation failed", 2)
	end
	return value
end

local IDLE: InputLatch.KartInput =
	{ accel = 1, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }

local function held(fire: boolean?, steer: number?): InputLatch.KartInput
	return {
		accel = 1,
		brake = false,
		steer = steer or 0,
		drift = false,
		nitro = false,
		fire = fire == true,
		lookBack = false,
	}
end

type Run = {
	edges: number, -- rising edges of the fire value sent to the solver (KartSolver.stepWithItems fireWasDown)
	oldPathEdges: number, -- what the per-frame merge delivered
	zeroTickFrames: number,
	frames: number,
	maxLatencyMs: number,
	ticks: number,
}

-- taps: times (s) at which the player presses fire. frameDt(i): length of frame i.
local function simulate(taps: { number }, seconds: number, frameDt: (number) -> number): Run
	local latch = InputLatch.new()
	local stepper = FixedStep.new()
	local now = 0.0
	local nextTap = 1
	local fireWasDown = false
	local oldWasDown = false
	local run: Run = { edges = 0, oldPathEdges = 0, zeroTickFrames = 0, frames = 0, maxLatencyMs = 0, ticks = 0 }
	local frame = 0
	while now < seconds do
		frame += 1
		local dt = frameDt(frame)
		now += dt
		run.frames += 1
		local presses = 0
		local edgeAt: number? = nil
		while nextTap <= #taps and taps[nextTap] <= now do
			presses += 1
			edgeAt = taps[nextTap]
			nextTap += 1
		end
		InputLatch.noteFrame(latch, IDLE, presses, false, false, now, edgeAt)
		local steps = stepper:advance(dt, function()
			run.ticks += 1
			local input, _, _, latencyMs = InputLatch.consumeTick(latch, now)
			local down = input.fire == true
			if down and not fireWasDown then
				run.edges += 1
			end
			fireWasDown = down
			if latencyMs ~= nil then
				run.maxLatencyMs = math.max(run.maxLatencyMs, latencyMs)
			end
		end)
		-- the old path: the pulse is merged into the frame's input and used by that frame's ticks
		local oldFire = presses > 0
		if steps == 0 then
			run.zeroTickFrames += 1
		end
		for _ = 1, steps do
			if oldFire and not oldWasDown then
				run.oldPathEdges += 1
			end
			oldWasDown = oldFire
			oldFire = false -- later ticks of the frame see the same input; only the first has the pulse
		end
	end
	return run
end

local function evenlySpacedTaps(count: number, firstAt: number, spacing: number): { number }
	local out = {}
	for i = 1, count do
		table.insert(out, firstAt + (i - 1) * spacing)
	end
	return out
end

local tests: { TestCase } = {
	{
		name = "240 fps: every fire tap reaches a tick exactly once, within one tick plus one frame",
		fn = function()
			local taps = evenlySpacedTaps(40, 0.2, 0.0613)
			local run = simulate(taps, 3.0, function()
				return 1 / 240
			end)
			expect(run.zeroTickFrames > run.frames * 0.4, "the display must run many zero-tick frames")
			expect(run.edges == #taps, "edges " .. run.edges .. " of " .. #taps)
			local bound = (FixedStep.FIXED_DT + 1 / 240) * 1000 + 0.5
			expect(run.maxLatencyMs <= bound, string.format("latency %.2f ms > %.2f", run.maxLatencyMs, bound))
		end,
	},
	{
		name = "control: merging the pulse into the frame's input (the old path) loses taps on zero-tick frames",
		fn = function()
			local taps = evenlySpacedTaps(40, 0.2, 0.0613)
			local run = simulate(taps, 3.0, function()
				return 1 / 240
			end)
			expect(run.oldPathEdges < #taps * 0.7, "old path delivered " .. run.oldPathEdges .. " of " .. #taps)
		end,
	},
	{
		name = "irregular frame times (144 to 500 fps with hitches): no tap is lost",
		fn = function()
			local seed = 12345
			local function rand(): number
				seed = (seed * 1103515245 + 12345) % 2147483648
				return seed / 2147483648
			end
			local taps = evenlySpacedTaps(120, 0.3, 0.0471)
			local run = simulate(taps, 7.0, function()
				local r = rand()
				if r < 0.02 then
					return 0.06 -- hitch, up to 7 ticks in one frame
				end
				return 1 / (144 + r * 356)
			end)
			expect(run.edges == #taps, "edges " .. run.edges .. " of " .. #taps)
		end,
	},
	{
		name = "two taps inside one frame become two fire edges, not one",
		fn = function()
			local run = simulate({ 0.1001, 0.1002 }, 0.5, function()
				return 1 / 60
			end)
			expect(run.edges == 2, "edges " .. run.edges)
		end,
	},
	{
		name = "a press while fire is held still gets its own edge (release gap), and holding sends fire",
		fn = function()
			local latch = InputLatch.new()
			InputLatch.noteFrame(latch, held(true), 1, false, false, 1.0, 1.0)
			local a = InputLatch.consumeTick(latch, 1.0)
			local b = InputLatch.consumeTick(latch, 1.0)
			expect(a.fire == true and b.fire == true, "held fire stays down with no press queued")
			InputLatch.noteFrame(latch, held(true), 1, false, false, 1.01, 1.01)
			local c = InputLatch.consumeTick(latch, 1.01)
			local d = InputLatch.consumeTick(latch, 1.01)
			expect(c.fire == false and d.fire == true, "release then press")
		end,
	},
	{
		name = "rescue and nitro-grant requests survive zero-tick frames and fire once",
		fn = function()
			local latch = InputLatch.new()
			InputLatch.noteFrame(latch, IDLE, 0, true, true, 1.0, 1.0)
			InputLatch.noteFrame(latch, IDLE, 0, false, false, 1.004, nil) -- next frame ran no tick
			local _, reset, grant = InputLatch.consumeTick(latch, 1.008)
			expect(reset and grant, "both delivered on the first tick")
			local _, reset2, grant2 = InputLatch.consumeTick(latch, 1.016)
			expect(not reset2 and not grant2, "and only once")
		end,
	},
	{
		name = "suppression (pause, menu, eliminated) discards pending presses and counts them",
		fn = function()
			local latch = InputLatch.new()
			InputLatch.noteFrame(latch, IDLE, 2, true, false, 1.0, 1.0)
			local lost = InputLatch.drop(latch)
			expect(lost == 2, "lost " .. lost)
			expect(latch.dropped == 2, "dropped counter " .. latch.dropped)
			local input, reset = InputLatch.consumeTick(latch, 1.01)
			expect(input.fire == false and not reset, "nothing fires after the drop")
		end,
	},
	{
		name = "the queue is bounded; overflow is counted, not delivered late",
		fn = function()
			local latch = InputLatch.new()
			InputLatch.noteFrame(latch, IDLE, 20, false, false, 1.0, 1.0)
			expect(latch.presses == InputLatch.MAX_QUEUED_PRESSES, "queued " .. latch.presses)
			expect(latch.dropped == 20 - InputLatch.MAX_QUEUED_PRESSES, "dropped " .. latch.dropped)
		end,
	},
	{
		name = "Input->Sim latency covers a changed held key, measured from the frame that saw it",
		fn = function()
			local latch = InputLatch.new()
			InputLatch.noteFrame(latch, held(false, 0), 0, false, false, 1.0, nil)
			local _, _, _, quiet = InputLatch.consumeTick(latch, 1.001)
			expect(quiet == nil, "no change, no latency sample")
			InputLatch.noteFrame(latch, held(false, 1), 0, false, false, 1.010, nil)
			local _, _, _, ms = InputLatch.consumeTick(latch, 1.014)
			expect(ms ~= nil and math.abs((ms :: number) - 4) < 1e-6, "latency " .. tostring(ms))
			local _, _, _, again = InputLatch.consumeTick(latch, 1.020)
			expect(again == nil, "reported once")
		end,
	},
}

return tests
