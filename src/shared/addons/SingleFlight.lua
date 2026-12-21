--!strict
-- src/shared/addons/SingleFlight.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Per-key single flight for yielding work (LoadAssetAsync, mesh builds): the first caller runs `fn`, every caller
-- that arrives while it is still running parks and receives the same result instead of starting a second load or
-- failing with "already loading". Roblox-free: parked threads are resumed with task.spawn (SingleFlight.spawn).

export type Flight = { running: { [string]: { thread } } }

local SingleFlight = {}

-- task.spawn in Roblox; a plain coroutine resume where there is no task library (the Lune test runner).
function SingleFlight.spawn(target: thread | (...any) -> (), ...: any)
	local scheduler: any = task
	if scheduler ~= nil then
		scheduler.spawn(target, ...)
	elseif type(target) == "thread" then
		coroutine.resume(target, ...)
	else
		coroutine.resume(coroutine.create(target), ...)
	end
end

function SingleFlight.new(): Flight
	return { running = {} }
end

function SingleFlight.isRunning(flight: Flight, key: string): boolean
	return flight.running[key] ~= nil
end

function SingleFlight.waiting(flight: Flight, key: string): number
	local waiters = flight.running[key]
	return if waiters ~= nil then #waiters else 0
end

-- Yields while `fn` (or the flight already running for `key`) yields. A thrown error reaches every caller.
function SingleFlight.run(flight: Flight, key: string, fn: () -> (any, any)): (any, any)
	local existing = flight.running[key]
	if existing ~= nil then
		table.insert(existing, coroutine.running())
		local packed = coroutine.yield() :: any
		if not packed.ok then
			error(packed.a, 0)
		end
		return packed.a, packed.b
	end
	local waiters: { thread } = {}
	flight.running[key] = waiters
	local ok, a, b = pcall(fn)
	flight.running[key] = nil
	local packed = { ok = ok, a = a, b = b }
	for _, waiter in waiters do
		SingleFlight.spawn(waiter, packed)
	end
	if not ok then
		error(a, 0)
	end
	return a, b
end

return SingleFlight
