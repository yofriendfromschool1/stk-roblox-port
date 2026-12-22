--!strict
-- src/shared/addons/AddonPreload.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Background preload planning for add-ons a player has INSTALLED. Pure Luau (no Roblox services) so Lune can test it:
--   * Queue: which installed add-ons the server may load ahead of time. Only ids that appear in a player's installed
--     list (and exist, un-retracted, in the server catalog) can ever be queued - the 201-entry catalog is never
--     preloaded wholesale. Ids are deduplicated across players and against loads already running, bounded by a
--     concurrency limit and per-lane memory budgets (preload never evicts a template a race may need), and paused
--     while a foreground request (a player picking an add-on, a race loading) is running.
--   * runBounded: run a function over a list with at most N workers in flight (concurrent LoadAssetAsync).
--   * clientIconUrls: the thumbnails the client may warm; installed add-ons only.

local AddonCatalog = require("./AddonCatalog")
local SingleFlight = require("./SingleFlight")

export type Lane = "kart" | "track"

export type Options = {
	maxConcurrent: number?,
	trackBudget: number?,
	kartBudget: number?,
	maxAttempts: number?,
}

export type Queue = {
	maxConcurrent: number,
	trackBudget: number,
	kartBudget: number,
	maxAttempts: number,
	order: { string }, -- waiting ids, oldest first
	owners: { [string]: { [any]: boolean } }, -- id -> owners (players) that have it installed
	laneOf: { [string]: Lane },
	queued: { [string]: boolean },
	active: { [string]: boolean },
	done: { [string]: boolean },
	attempts: { [string]: number },
}

export type Context = {
	counts: { kart: number, track: number }, -- templates already loaded in each cache
	paused: boolean, -- true while a foreground load / a running race should have the server to itself
}

local AddonPreload = {}

AddonPreload.DEFAULT_MAX_CONCURRENT = 2
AddonPreload.DEFAULT_TRACK_BUDGET = 3 -- of AddonLoader's 6 track slots
AddonPreload.DEFAULT_KART_BUDGET = 8 -- of AddonLoader's 16 kart slots
AddonPreload.DEFAULT_MAX_ATTEMPTS = 2

function AddonPreload.new(options: Options?): Queue
	local o: Options = options or {}
	return {
		maxConcurrent = math.max(1, o.maxConcurrent or AddonPreload.DEFAULT_MAX_CONCURRENT),
		trackBudget = math.max(0, o.trackBudget or AddonPreload.DEFAULT_TRACK_BUDGET),
		kartBudget = math.max(0, o.kartBudget or AddonPreload.DEFAULT_KART_BUDGET),
		maxAttempts = math.max(1, o.maxAttempts or AddonPreload.DEFAULT_MAX_ATTEMPTS),
		order = {},
		owners = {},
		laneOf = {},
		queued = {},
		active = {},
		done = {},
		attempts = {},
	}
end

-- Karts and tracks/arenas/soccer fields live in different AddonLoader LRUs.
function AddonPreload.laneOf(entry: AddonCatalog.AddonEntry): Lane
	return if entry.type == "kart" then "kart" else "track"
end

-- Queues the installed ids of one owner, newest install first. Returns the ids that were newly queued. Anything
-- not in `installed`, not in the catalog, retracted, without a Model, or already queued / loading / loaded is skipped.
function AddonPreload.enqueueInstalled(
	queue: Queue,
	owner: any,
	catalog: AddonCatalog.Catalog,
	installed: { string }
): { string }
	local added: { string } = {}
	for i = #installed, 1, -1 do
		local id = installed[i]
		local entry = if AddonCatalog.isValidId(id) then AddonCatalog.find(catalog, id) else nil
		if entry ~= nil and not entry.removed and entry.modelAssetId ~= "" then
			local owners = queue.owners[id]
			if owners == nil then
				owners = {}
				queue.owners[id] = owners
			end
			owners[owner] = true
			queue.laneOf[id] = AddonPreload.laneOf(entry)
			if not queue.queued[id] and not queue.active[id] and not queue.done[id] then
				queue.queued[id] = true
				table.insert(queue.order, id)
				table.insert(added, id)
			end
		end
	end
	return added
end

-- A player left (or uninstalled everything): ids nobody else has installed are dropped from the waiting list.
function AddonPreload.release(queue: Queue, owner: any)
	for id, owners in queue.owners do
		owners[owner] = nil
		if next(owners) == nil then
			queue.owners[id] = nil
		end
	end
end

-- One owner uninstalled one add-on.
function AddonPreload.releaseId(queue: Queue, owner: any, id: string)
	local owners = queue.owners[id]
	if owners ~= nil then
		owners[owner] = nil
		if next(owners) == nil then
			queue.owners[id] = nil
		end
	end
end

local function activeCount(queue: Queue): number
	local n = 0
	for _ in queue.active do
		n += 1
	end
	return n
end

local function activeInLane(queue: Queue, lane: Lane): number
	local n = 0
	for id in queue.active do
		if queue.laneOf[id] == lane then
			n += 1
		end
	end
	return n
end

function AddonPreload.pendingCount(queue: Queue): number
	return #queue.order
end

function AddonPreload.activeCount(queue: Queue): number
	return activeCount(queue)
end

-- The next id to load now, or nil. Marks it active; the caller must call finish(). Drops waiting ids that lost every
-- owner, skips lanes whose budget is used up (those ids stay waiting and are tried again after finish()).
function AddonPreload.nextJob(queue: Queue, ctx: Context): string?
	if ctx.paused or activeCount(queue) >= queue.maxConcurrent then
		return nil
	end
	local i = 1
	while i <= #queue.order do
		local id = queue.order[i]
		if queue.owners[id] == nil then
			table.remove(queue.order, i)
			queue.queued[id] = nil
		else
			local lane: Lane = if queue.laneOf[id] == "kart" then "kart" else "track"
			local budget = if lane == "kart" then queue.kartBudget else queue.trackBudget
			local loaded = if lane == "kart" then ctx.counts.kart else ctx.counts.track
			local used = loaded + activeInLane(queue, lane)
			if used < budget then
				table.remove(queue.order, i)
				queue.queued[id] = nil
				queue.active[id] = true
				return id
			end
			i += 1
		end
	end
	return nil
end

-- Reports a finished job. A failed id is retried once more (maxAttempts) at the back of the queue, then given up on.
function AddonPreload.finish(queue: Queue, id: string, ok: boolean)
	queue.active[id] = nil
	if ok then
		queue.done[id] = true
		return
	end
	local attempts = (queue.attempts[id] or 0) + 1
	queue.attempts[id] = attempts
	if attempts >= queue.maxAttempts or queue.owners[id] == nil then
		queue.done[id] = true
		return
	end
	queue.queued[id] = true
	table.insert(queue.order, id)
end

-- Runs fn(item) for every item with at most `limit` workers in flight and returns when all are done. fn may yield.
-- Needs a yieldable calling thread only when some worker is still running after the first pass.
function AddonPreload.runBounded<T>(items: { T }, limit: number, fn: (T) -> ())
	local total = #items
	if total == 0 then
		return
	end
	local nextIndex = 1
	local remaining = total
	local caller: thread? = nil
	local finished = false
	local function worker()
		while true do
			local index = nextIndex
			if index > total then
				return
			end
			nextIndex += 1
			pcall(fn, items[index])
			remaining -= 1
			if remaining == 0 then
				finished = true
				if caller ~= nil then
					SingleFlight.spawn(caller)
				end
				return
			end
		end
	end
	for _ = 1, math.min(math.max(1, limit), total) do
		SingleFlight.spawn(worker)
	end
	if not finished then
		caller = coroutine.running()
		coroutine.yield()
	end
end

-- rbxassetid:// thumbnails the client may warm: installed add-ons only, each once, never the rest of the catalog.
function AddonPreload.clientIconUrls(
	catalog: AddonCatalog.Catalog,
	installed: { [string]: boolean },
	alreadyWarmed: { [string]: boolean }?
): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = alreadyWarmed or {}
	for _, entry in ipairs(catalog.addons) do
		if installed[entry.id] == true and not entry.removed and string.match(entry.iconAssetId, "^%d+$") ~= nil then
			local url = "rbxassetid://" .. entry.iconAssetId
			if not seen[url] then
				seen[url] = true
				table.insert(out, url)
			end
		end
	end
	return out
end

return AddonPreload
