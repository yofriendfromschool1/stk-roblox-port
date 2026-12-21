--!strict
-- tests/AddonPreload.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Installed-only background preload: queue planning, single-flight loads, bounded concurrency, client icon warm list.

local serde = require("@lune/serde")

local AddonCatalog = require("../src/shared/addons/AddonCatalog")
local AddonImage = require("../src/shared/addons/AddonImage")
local AddonLoader = require("../src/shared/addons/AddonLoader")
local AddonPreload = require("../src/shared/addons/AddonPreload")
local SingleFlight = require("../src/shared/addons/SingleFlight")

local function assertTrue(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function assertEqual(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function entry(id: string, kind: string, assetId: string, icon: string?, removed: boolean?): { [string]: any }
	return {
		id = id,
		type = kind,
		name = id,
		designer = "Tester",
		license = "CC-BY-SA 4.0",
		revision = 1,
		modelAssetId = assetId,
		iconAssetId = icon or "",
		description = "",
		removed = removed == true,
	}
end

local function catalogOf(...: { [string]: any }): any
	return AddonCatalog.normalize({ version = 1, updatedAt = "t", addons = { ... } })
end

-- A catalog like the real one: far more add-ons than any player has installed.
local function bigCatalog(): any
	local list: { { [string]: any } } = {}
	for i = 1, 40 do
		table.insert(list, entry(string.format("addon_t%02d", i), "track", tostring(1000 + i), tostring(5000 + i)))
	end
	for i = 1, 40 do
		table.insert(list, entry(string.format("addon_k%02d", i), "kart", tostring(2000 + i), tostring(6000 + i)))
	end
	return catalogOf(table.unpack(list))
end

local function drain(queue: AddonPreload.Queue, counts: { kart: number, track: number }): { string }
	local out: { string } = {}
	while true do
		local id = AddonPreload.nextJob(queue, { counts = counts, paused = false })
		if id == nil then
			break
		end
		table.insert(out, id)
		AddonPreload.finish(queue, id, true)
	end
	return out
end

-- ---- fake Instances for the loader --------------------------------------------------------------------------------

type Fake = any

local function node(className: string, name: string, children: { Fake }?, value: string?): Fake
	local n: Fake = { ClassName = className, Name = name, Value = value, kids = children or {}, destroyed = false }
	function n.GetChildren(self: Fake)
		return self.kids
	end
	function n.FindFirstChild(self: Fake, childName: string)
		for _, k in self.kids do
			if k.Name == childName then
				return k
			end
		end
		return nil
	end
	function n.GetDescendants(self: Fake)
		local out = {}
		local function walk(x: Fake)
			for _, k in x.kids do
				table.insert(out, k)
				walk(k)
			end
		end
		walk(self)
		return out
	end
	function n.Destroy(self: Fake)
		self.destroyed = true
	end
	return n
end

local function trackModel(trackId: string): Fake
	local meta = { schema = 1, kind = "track", trackData = { trackId = trackId, name = "Fake", defaultLaps = 2 } }
	local col =
		serde.encode("json", { { material = "m", materialStem = "m", center = { 0, 0, 0 }, verts = {}, tris = {} } })
	return node("Model", trackId, {
		node("Folder", "Metadata", { node("StringValue", "Part_0001", nil, serde.encode("json", meta)) }),
		node("Folder", "Collision", { node("StringValue", "Chunk_0001", nil, col) }),
	})
end

return {
	{
		name = "queue only ever hands out installed, catalogued add-ons",
		fn = function()
			local catalog = bigCatalog()
			local queue = AddonPreload.new({ trackBudget = 99, kartBudget = 99, maxConcurrent = 99 })
			local added = AddonPreload.enqueueInstalled(
				queue,
				"alice",
				catalog,
				{ "addon_t03", "addon_k07", "addon_ghost", "not_an_addon", "addon_t03" }
			)
			assertEqual(#added, 2, "two installed catalog ids queued (unknown ids and duplicates skipped)")
			local jobs = drain(queue, { kart = 0, track = 0 })
			assertEqual(#jobs, 2, "only the installed add-ons are ever loaded")
			local set: { [string]: boolean } = {}
			for _, id in jobs do
				set[id] = true
			end
			assertTrue(set.addon_t03 and set.addon_k07, "the installed ids")
			assertTrue(not set.addon_t01 and not set.addon_k01, "the other 78 catalog add-ons are never preloaded")
		end,
	},
	{
		name = "retracted add-ons and entries without a Model are not queued",
		fn = function()
			local catalog = AddonCatalog.normalize({
				version = 1,
				updatedAt = "t",
				addons = { entry("addon_gone", "track", "11", "", true), entry("addon_ok", "track", "12") },
			})
			local queue = AddonPreload.new()
			local added = AddonPreload.enqueueInstalled(queue, "p", catalog :: any, { "addon_gone", "addon_ok" })
			assertEqual(#added, 1, "only the live add-on")
			assertEqual(added[1], "addon_ok", "the live add-on")
		end,
	},
	{
		name = "queue deduplicates across players and against loads in flight",
		fn = function()
			local catalog = bigCatalog()
			local queue = AddonPreload.new({ maxConcurrent = 5, trackBudget = 99, kartBudget = 99 })
			local a = AddonPreload.enqueueInstalled(queue, "alice", catalog, { "addon_t01", "addon_t02" })
			local b = AddonPreload.enqueueInstalled(queue, "bob", catalog, { "addon_t02", "addon_t03" })
			assertEqual(#a, 2, "alice queues two")
			assertEqual(#b, 1, "bob only adds the one alice did not have")
			local first = AddonPreload.nextJob(queue, { counts = { kart = 0, track = 0 }, paused = false })
			assertTrue(first ~= nil, "a job")
			-- The same id shows up again while its load is running: it must not be queued a second time.
			local again = AddonPreload.enqueueInstalled(queue, "carol", catalog, { first :: string })
			assertEqual(#again, 0, "an in-flight id is not queued again")
			AddonPreload.finish(queue, first :: string, true)
			local afterDone = AddonPreload.enqueueInstalled(queue, "dave", catalog, { first :: string })
			assertEqual(#afterDone, 0, "a finished id is not queued again")
			local rest = drain(queue, { kart = 0, track = 0 })
			assertEqual(#rest, 2, "the other two ids load once each")
		end,
	},
	{
		name = "queue is bounded: concurrency, lane budgets and the foreground pause",
		fn = function()
			local catalog = bigCatalog()
			local ids: { string } = {}
			for i = 1, 12 do
				table.insert(ids, string.format("addon_k%02d", i))
			end
			for i = 1, 6 do
				table.insert(ids, string.format("addon_t%02d", i))
			end
			local queue = AddonPreload.new({ maxConcurrent = 2, trackBudget = 3, kartBudget = 4 })
			AddonPreload.enqueueInstalled(queue, "p", catalog, ids)
			local counts = { kart = 0, track = 0 }
			assertTrue(
				AddonPreload.nextJob(queue, { counts = counts, paused = true }) == nil,
				"nothing starts while a foreground request or race is running"
			)
			local j1 = AddonPreload.nextJob(queue, { counts = counts, paused = false })
			local j2 = AddonPreload.nextJob(queue, { counts = counts, paused = false })
			assertTrue(j1 ~= nil and j2 ~= nil, "two jobs run")
			assertTrue(
				AddonPreload.nextJob(queue, { counts = counts, paused = false }) == nil,
				"never more than maxConcurrent loads at once"
			)
			AddonPreload.finish(queue, j1 :: string, true)
			AddonPreload.finish(queue, j2 :: string, true)
			local kartsLoaded, tracksLoaded = 0, 0
			local function tally(id: string)
				if string.sub(id, 1, 7) == "addon_k" then
					kartsLoaded += 1
				else
					tracksLoaded += 1
				end
			end
			tally(j1 :: string)
			tally(j2 :: string)
			counts.kart, counts.track = kartsLoaded, tracksLoaded
			while true do
				local id = AddonPreload.nextJob(queue, { counts = counts, paused = false })
				if id == nil then
					break
				end
				tally(id)
				if string.sub(id, 1, 7) == "addon_k" then
					counts.kart += 1
				else
					counts.track += 1
				end
				AddonPreload.finish(queue, id, true)
			end
			assertEqual(counts.kart, 4, "kart lane stops at its budget (the rest wait, never evict)")
			assertEqual(counts.track, 3, "track lane stops at its budget")
			assertEqual(AddonPreload.pendingCount(queue), 11, "over-budget ids stay queued")
		end,
	},
	{
		name = "a player who leaves takes their unclaimed ids out of the queue",
		fn = function()
			local catalog = bigCatalog()
			local queue = AddonPreload.new({ trackBudget = 99, kartBudget = 99, maxConcurrent = 99 })
			AddonPreload.enqueueInstalled(queue, "alice", catalog, { "addon_t01", "addon_t02" })
			AddonPreload.enqueueInstalled(queue, "bob", catalog, { "addon_t02" })
			AddonPreload.release(queue, "alice")
			local jobs = drain(queue, { kart = 0, track = 0 })
			assertEqual(#jobs, 1, "only the id someone still has installed")
			assertEqual(jobs[1], "addon_t02", "bob's add-on")
			AddonPreload.enqueueInstalled(queue, "carol", catalog, { "addon_t05" })
			AddonPreload.releaseId(queue, "carol", "addon_t05")
			assertEqual(#drain(queue, { kart = 0, track = 0 }), 0, "an uninstalled id is not loaded")
		end,
	},
	{
		name = "a failed preload is retried once, then given up on",
		fn = function()
			local catalog = bigCatalog()
			local queue = AddonPreload.new({ maxAttempts = 2 })
			AddonPreload.enqueueInstalled(queue, "p", catalog, { "addon_t01" })
			local counts = { kart = 0, track = 0 }
			local id = AddonPreload.nextJob(queue, { counts = counts, paused = false })
			assertEqual(id, "addon_t01", "first attempt")
			AddonPreload.finish(queue, id :: string, false)
			id = AddonPreload.nextJob(queue, { counts = counts, paused = false })
			assertEqual(id, "addon_t01", "second attempt")
			AddonPreload.finish(queue, id :: string, false)
			assertTrue(AddonPreload.nextJob(queue, { counts = counts, paused = false }) == nil, "no endless retry loop")
		end,
	},
	{
		name = "single flight runs once for concurrent callers and shares the result",
		fn = function()
			local flight = SingleFlight.new()
			local runs = 0
			local gate: thread? = nil
			local results: { string } = {}
			local function call(label: string)
				local co = coroutine.create(function()
					local value = SingleFlight.run(flight, "k", function()
						runs += 1
						gate = coroutine.running()
						coroutine.yield() -- the asset download
						return "model"
					end)
					table.insert(results, label .. ":" .. tostring(value))
				end)
				coroutine.resume(co)
			end
			call("a")
			call("b")
			call("c")
			assertEqual(runs, 1, "one load for three callers")
			assertEqual(SingleFlight.waiting(flight, "k"), 2, "two callers parked")
			assertEqual(#results, 0, "nobody is done before the download is")
			coroutine.resume(gate :: thread)
			assertEqual(#results, 3, "every caller completes")
			assertTrue(table.find(results, "b:model") ~= nil and table.find(results, "c:model") ~= nil, "same result")
			assertTrue(not SingleFlight.isRunning(flight, "k"), "flight cleared")
		end,
	},
	{
		name = "loader: a second request for an add-on that is loading waits instead of failing or reloading",
		fn = function()
			local catalog = catalogOf(entry("addon_t", "track", "100"))
			local loadCalls = 0
			local gate: thread? = nil
			local loader = AddonLoader.new({
				getCatalog = function()
					return catalog
				end,
				loadAsset = function(_id: number): any
					loadCalls += 1
					gate = coroutine.running()
					coroutine.yield()
					return trackModel("addon_t")
				end,
				jsonDecode = function(s: string): any
					return serde.decode("json", s)
				end,
				isScript = function(): boolean
					return false
				end,
			})
			local outcomes: { string } = {}
			local function ask(label: string)
				coroutine.resume(coroutine.create(function()
					local loaded, err = AddonLoader.request(loader, "addon_t", nil)
					table.insert(outcomes, label .. ":" .. (if loaded ~= nil then "ok" else tostring(err)))
				end))
			end
			ask("preload")
			ask("pick")
			assertTrue(AddonLoader.isLoading(loader, "addon_t"), "loading")
			assertEqual(loadCalls, 1, "one LoadAsset for both")
			coroutine.resume(gate :: thread)
			assertEqual(#outcomes, 2, "both finished")
			assertTrue(table.find(outcomes, "pick:ok") ~= nil, "the pick got the model, not 'already loading'")
			ask("later")
			assertEqual(loadCalls, 1, "a later request is a cache hit")
			assertTrue(table.find(outcomes, "later:ok") ~= nil, "cache hit")
		end,
	},
	{
		name = "runBounded never has more than `limit` workers in flight and finishes every item",
		fn = function()
			local items: { number } = {}
			for i = 1, 11 do
				table.insert(items, i)
			end
			local parked: { thread } = {}
			local inFlight, peak, done = 0, 0, 0
			local finishedAll = false
			coroutine.resume(coroutine.create(function()
				AddonPreload.runBounded(items, 4, function(_n: number)
					inFlight += 1
					peak = math.max(peak, inFlight)
					table.insert(parked, coroutine.running())
					coroutine.yield() -- a LoadAssetAsync
					inFlight -= 1
					done += 1
				end)
				finishedAll = true
			end))
			assertEqual(inFlight, 4, "limit reached immediately")
			while #parked > 0 do
				local th = table.remove(parked, 1) :: thread
				coroutine.resume(th)
			end
			assertEqual(done, 11, "every item processed")
			assertEqual(peak, 4, "concurrency bounded")
			assertTrue(finishedAll, "caller resumed once the last item finished")
		end,
	},
	{
		name = "runBounded returns without yielding when the work does not yield",
		fn = function()
			local n = 0
			AddonPreload.runBounded({ 1, 2, 3 }, 2, function(_x: number)
				n += 1
			end)
			assertEqual(n, 3, "ran synchronously")
		end,
	},
	{
		name = "client icon warm list covers installed add-ons only, once each",
		fn = function()
			local catalog = bigCatalog()
			local installed: { [string]: boolean } = { addon_t02 = true, addon_k05 = true }
			local warmed: { [string]: boolean } = {}
			local urls = AddonPreload.clientIconUrls(catalog, installed, warmed)
			assertEqual(#urls, 2, "two installed icons of 80 catalog entries")
			assertTrue(table.find(urls, "rbxassetid://5002") ~= nil, "track icon")
			assertTrue(table.find(urls, "rbxassetid://6005") ~= nil, "kart icon")
			assertEqual(#AddonPreload.clientIconUrls(catalog, installed, warmed), 0, "already warmed ones are skipped")
			installed.addon_t09 = true
			local more = AddonPreload.clientIconUrls(catalog, installed, warmed)
			assertEqual(#more, 1, "a new install adds only its own icon")
		end,
	},
	{
		name = "icon resolver peek never loads",
		fn = function()
			local loads = 0
			local resolver = AddonImage.new(function(_id: number): any
				loads += 1
				return {}
			end, function(): string?
				return "rbxassetid://777"
			end, function() end)
			assertTrue(AddonImage.peek(resolver, "123") == nil, "unresolved id is nil")
			assertEqual(loads, 0, "peek did not load")
			assertEqual(AddonImage.resolve(resolver, "123"), "rbxassetid://777", "resolve loads")
			assertEqual(AddonImage.peek(resolver, "123"), "rbxassetid://777", "peek hits afterwards")
			assertEqual(loads, 1, "one load")
		end,
	},
}
