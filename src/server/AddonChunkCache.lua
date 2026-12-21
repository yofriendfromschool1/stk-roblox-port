--!strict
-- src/server/AddonChunkCache.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Keeps the invisible collision-chunk MeshParts of add-on tracks built once. Building them is the heaviest step of
-- loading an add-on map (thousands of EditableMesh + CreateMeshPartAsync calls with convex decomposition), and it
-- used to run again on every round. The first build fills a pristine template Folder in ServerStorage; every round
-- after that just clones it. The cache is bounded (LRU, the running race's track is pinned) and an add-on that the
-- loader evicts is dropped here too.

local ServerStorage = game:GetService("ServerStorage")

local Shared = game:GetService("ReplicatedStorage"):WaitForChild("Shared")
local AddonLru = require(Shared.addons.AddonLru)
local SingleFlight = require(Shared.addons.SingleFlight)

local AddonChunkCache = {}

AddonChunkCache.CAPACITY = 3
local CLONE_BATCH = 400 -- parts cloned per frame

local FOLDER_NAME = "AddonChunkCache"

local lru = AddonLru.new(AddonChunkCache.CAPACITY)
local flight = SingleFlight.new()
local templates: { [string]: Folder? } = {}

local function root(): Folder
	local existing = ServerStorage:FindFirstChild(FOLDER_NAME) :: Instance?
	if existing ~= nil and existing:IsA("Folder") then
		return existing
	end
	local f = Instance.new("Folder")
	f.Name = FOLDER_NAME
	f.Parent = ServerStorage
	return f
end

local function dropEvicted(keys: { string })
	for _, key in keys do
		local tpl = templates[key]
		if tpl ~= nil then
			templates[key] = nil
			tpl:Destroy()
		end
	end
end

function AddonChunkCache.has(trackId: string): boolean
	return templates[trackId] ~= nil
end

function AddonChunkCache.size(): number
	return AddonLru.size(lru)
end

function AddonChunkCache.isFull(): boolean
	return AddonLru.size(lru) >= AddonChunkCache.CAPACITY
end

function AddonChunkCache.pin(trackId: string, pinned: boolean)
	AddonLru.setPinned(lru, trackId, pinned)
end

function AddonChunkCache.drop(trackId: string)
	AddonLru.remove(lru, trackId)
	dropEvicted({ trackId })
end

-- Yields. Builds the chunk template once (`build(folder)` fills it, throws on failure) and returns it; concurrent
-- callers share the one build. Returns nil when the build failed (nothing is cached, the caller builds directly).
function AddonChunkCache.ensure(trackId: string, build: (Folder) -> ()): Folder?
	local existing = templates[trackId]
	if existing ~= nil then
		dropEvicted(AddonLru.touch(lru, trackId))
		return existing
	end
	local ok, tpl = pcall(SingleFlight.run, flight, trackId, function()
		local again = templates[trackId]
		if again ~= nil then
			return again
		end
		local folder = Instance.new("Folder")
		folder.Name = trackId
		local built, err = (pcall :: any)(build, folder)
		if not built then
			folder:Destroy()
			error(err, 0)
		end
		folder.Parent = root()
		templates[trackId] = folder
		dropEvicted(AddonLru.touch(lru, trackId))
		return folder
	end)
	if not ok then
		warn(string.format("[OpenKart] collision chunk cache for '%s' not kept: %s", trackId, tostring(tpl)))
		return nil
	end
	return tpl :: Folder
end

-- Clones every cached chunk into `surfaces`, spread over frames so a 10k-part map does not freeze the server.
function AddonChunkCache.cloneInto(trackId: string, surfaces: Folder): boolean
	local tpl = templates[trackId]
	if tpl == nil then
		return false
	end
	dropEvicted(AddonLru.touch(lru, trackId))
	local n = 0
	for _, part in tpl:GetChildren() do
		part:Clone().Parent = surfaces
		n += 1
		if n % CLONE_BATCH == 0 then
			task.wait()
			if templates[trackId] ~= tpl then
				return false -- evicted mid-clone: let the caller fall back to a direct build
			end
		end
	end
	return true
end

return AddonChunkCache
