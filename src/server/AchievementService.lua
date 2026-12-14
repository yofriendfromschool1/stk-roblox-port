--!strict
-- src/server/AchievementService.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from src/achievements/achievements_manager.cpp:L38-L111 (per-player status load/save) and
-- src/achievements/achievements_status.cpp (STK 1.5 rev 18627); Roblox DataStore + BadgeService adapter
-- (docs/divergences.md). The server is the only writer: gameplay hooks call the on* functions below, clients can only
-- read their snapshot. Falls back to an in-session profile when DataStore API access is off (Studio).

local BadgeService = game:GetService("BadgeService")
local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local AchievementDefs = require(Shared.achievements.AchievementDefs)
local AchievementTracker = require(Shared.achievements.AchievementTracker)
local BadgeBridge = require(Shared.achievements.BadgeBridge)
local BadgeConfig = require(Shared.achievements.BadgeConfig)
local GrandPrixData = require(Shared.race.modes.GrandPrixData)
local TimeTrialSanity = require(Shared.achievements.TimeTrialSanity)

local STORE_NAME = "Achievements"
local AUTOSAVE_SEC = 60
local LOAD_RETRIES = 3

type Slot = {
	tracker: AchievementTracker.Tracker,
	storageMode: string, -- "datastore" | "session"
	loaded: boolean,
	lastSave: number,
	player: Player?,
	ghostRace: GhostRace?, -- the running time trial's ghosts, as this server's store holds them
}

-- What a client may choose about a ghost: which stored record to race. Its time is never taken from the client.
export type GhostSlotRef = { kind: "pb" | "global", userId: number }

export type GhostLookup = {
	configKey: string,
	slots: { GhostSlotRef },
	-- GhostStore.fetchBlob. May yield.
	fetch: (configKey: string, kind: "pb" | "global", userId: number) -> any,
}

type GhostRace = {
	count: number, -- ghosts raced
	opponents: number, -- distinct drivers among them, the racer's own records counting as one
	timesMs: { [number]: number }, -- slot index -> stored time; absent = no such record (yet)
}

local AchievementService = {}

local slots: { [number]: Slot } = {}
local store: DataStore? = nil
local unlockedRemote: RemoteEvent? = nil
local bridge = BadgeBridge.new({
	service = BadgeService :: any,
	getBadgeId = BadgeConfig.get,
	wait = task.wait,
	warn = warn,
})

local function keyFor(userId: number): string
	return "Achievements_" .. tostring(userId)
end

local function getStore(): DataStore?
	if store ~= nil then
		return store
	end
	local ok, ds = pcall(function()
		return DataStoreService:GetDataStore(STORE_NAME)
	end)
	if ok then
		store = ds
	end
	return store
end

local function normalizeUserId(player: Player): number
	return if player.UserId ~= 0 then player.UserId else 1
end

local function toastPayload(id: string): { [string]: any }?
	local def = AchievementDefs.byId[id]
	if def == nil then
		return nil
	end
	return {
		id = def.id,
		name = def.name,
		description = def.description,
		tier = def.tier,
		category = def.category,
		badge = BadgeConfig.hasBadge(def.id),
	}
end

local function onUnlocked(userId: number, id: string)
	local slot = slots[userId]
	local player = if slot ~= nil then slot.player else nil
	local payload = toastPayload(id)
	if payload ~= nil and player ~= nil and player.Parent ~= nil and unlockedRemote ~= nil then
		unlockedRemote:FireClient(player, payload)
	end
	if BadgeConfig.hasBadge(id) and userId > 1 then
		task.spawn(function()
			bridge:award(userId, id)
		end)
	end
	if slot ~= nil then
		slot.tracker.dirty = true
	end
end

local function newSlot(userId: number, player: Player?, profile: AchievementTracker.Profile, mode: string): Slot
	local officialTracks = AchievementDefs.OFFICIAL_RACE_TRACKS
	local slot: Slot = {
		tracker = AchievementTracker.new(profile, {
			officialTracks = officialTracks,
			cupCount = #GrandPrixData,
			now = os.time,
			onUnlock = function(id: string)
				onUnlocked(userId, id)
			end,
		}),
		storageMode = mode,
		loaded = true,
		lastSave = os.clock(),
		player = player,
	}
	slots[userId] = slot
	return slot
end

-- Merge rule for a concurrent server: achievements and cup tiers only ever go up; counters come from this session.
local function mergeInto(stored: any, mine: AchievementTracker.Profile): AchievementTracker.Profile
	local base = AchievementTracker.sanitizeProfile(stored)
	for id, at in base.unlocked do
		if mine.unlocked[id] == nil then
			mine.unlocked[id] = at
		end
	end
	for cup, tier in base.gp do
		local have = mine.gp[cup]
		if have == nil or (AchievementDefs.TIER_RANK[tier] or 0) > (AchievementDefs.TIER_RANK[have] or 0) then
			mine.gp[cup] = tier
		end
	end
	return mine
end

local function save(userId: number): boolean
	local slot = slots[userId]
	if slot == nil or slot.storageMode ~= "datastore" or not slot.tracker.dirty then
		return false
	end
	local ds = getStore()
	if ds == nil then
		return false
	end
	local profile = slot.tracker.profile
	local ok, err = pcall(function()
		ds:UpdateAsync(keyFor(userId), function(old: any)
			return mergeInto(old, profile)
		end)
	end)
	if ok then
		slot.tracker.dirty = false
		slot.lastSave = os.clock()
	else
		warn("[Achievements] save failed for", userId, err)
	end
	return ok
end

local function loadProfile(userId: number): (AchievementTracker.Profile, string)
	local ds = getStore()
	if ds ~= nil then
		for attempt = 1, LOAD_RETRIES do
			local ok, data = pcall(function()
				return ds:GetAsync(keyFor(userId))
			end)
			if ok then
				return AchievementTracker.sanitizeProfile(data), "datastore"
			end
			if attempt < LOAD_RETRIES then
				task.wait(attempt)
			end
		end
	end
	return AchievementTracker.newProfile(), "session"
end

-- Everything the client needs to draw the Achievements screen and cup cards (definitions ship in Shared).
function AchievementService.snapshot(userId: number): { [string]: any }
	local slot = slots[userId]
	if slot == nil then
		return { ready = false }
	end
	local tr = slot.tracker
	local progress: { [string]: { number } } = {}
	local unlocked: { [string]: number } = {}
	for _, def in AchievementDefs.list do
		local cur, target = tr:progress(def)
		progress[def.id] = { cur, target }
		if tr.profile.unlocked[def.id] ~= nil then
			unlocked[def.id] = tr.profile.unlocked[def.id]
		end
	end
	local badges: { [string]: boolean } = {}
	for _, id in BadgeConfig.BADGEABLE do
		if BadgeConfig.hasBadge(id) then
			badges[id] = true
		end
	end
	local count, total = tr:unlockedCount()
	return {
		ready = true,
		storageMode = slot.storageMode,
		unlocked = unlocked,
		progress = progress,
		cups = table.clone(tr.profile.gp),
		tierCounts = tr:tierCounts(),
		count = count,
		total = total,
		badges = badges,
	}
end

function AchievementService.getTracker(userId: number): AchievementTracker.Tracker?
	local slot = slots[userId]
	return if slot ~= nil then slot.tracker else nil
end

-- Test / Studio audit helper: attach an in-memory tracker without a Player.
function AchievementService.attachForAudit(
	userId: number,
	profile: AchievementTracker.Profile?
): AchievementTracker.Tracker
	local slot = newSlot(userId, nil, profile or AchievementTracker.newProfile(), "session")
	return slot.tracker
end

local function loadPlayer(player: Player)
	local userId = normalizeUserId(player)
	if slots[userId] ~= nil then
		slots[userId].player = player
		return
	end
	local profile, mode = loadProfile(userId)
	if player.Parent == nil then
		return
	end
	local slot = newSlot(userId, player, profile, mode)
	-- Retroactive sync: award Roblox Badges that were configured after the player earned the achievement.
	if userId > 1 then
		local ids: { string } = {}
		for id in profile.unlocked do
			table.insert(ids, id)
		end
		if #ids > 0 then
			task.spawn(function()
				bridge:syncPlayer(userId, ids)
			end)
		end
	end
	slot.loaded = true
end

local function releasePlayer(player: Player)
	local userId = normalizeUserId(player)
	save(userId)
	slots[userId] = nil
end

-- ---------------------------------------------------------------- gameplay hooks (server-authoritative)

local function tracker(userId: number): AchievementTracker.Tracker?
	local slot = slots[userId]
	return if slot ~= nil then slot.tracker else nil
end

-- Reads each raced ghost's time from the store when the race starts, so this run's own new personal best (saved at
-- the finish) cannot become the time it is compared with.
local function loadGhostRace(userId: number, ghosts: GhostLookup): GhostRace
	local race: GhostRace = { count = #ghosts.slots, opponents = 0, timesMs = {} }
	local owners: { [number]: boolean } = {}
	for index, ghost in ghosts.slots do
		-- A personal best is always the racer's own, whatever user id the client named. The racer's global entry is
		-- the same driver, so picking both is still one opponent.
		local owner = if ghost.kind == "pb" then userId else ghost.userId
		if not owners[owner] then
			owners[owner] = true
			race.opponents += 1
		end
		task.spawn(function()
			local ok, record = pcall(ghosts.fetch, ghosts.configKey, ghost.kind, owner)
			local meta = if ok and type(record) == "table" then record.meta else nil
			if type(meta) == "table" and type(meta.totalTimeMs) == "number" and meta.totalTimeMs > 0 then
				race.timesMs[index] = meta.totalTimeMs
			end
		end)
	end
	return race
end

function AchievementService.onRaceStart(userId: number, ctx: AchievementTracker.RaceContext, ghosts: GhostLookup?)
	local slot = slots[userId]
	if slot ~= nil then
		slot.ghostRace = if ctx.ghost == true and ghosts ~= nil then loadGhostRace(userId, ghosts) else nil
		slot.tracker:raceStart(ctx)
	end
end

-- A time trial's ghost outcome, from the stored times and the server's own finish time. A ghost with no stored time
-- counts as not beaten. `position` is 1 + the ghosts not beaten; `numAIs` is the number of distinct drivers raced.
local function judgeTimeTrial(race: GhostRace?, e: AchievementTracker.RaceEnd): AchievementTracker.RaceEnd
	local out = table.clone(e)
	local count = if race ~= nil then race.count else 0
	local notBeaten = 0
	if race ~= nil then
		local finishMs = if e.timeSec ~= nil then math.round(e.timeSec * 1000) else nil
		for index = 1, race.count do
			local ghostMs = race.timesMs[index]
			if ghostMs == nil or finishMs == nil or finishMs >= ghostMs then
				notBeaten += 1
			end
		end
	end
	out.beatGhost = count > 0 and notBeaten == 0
	out.numAIs = if race ~= nil then race.opponents else 0
	if count > 0 then
		out.position = 1 + notBeaten
	end
	return out
end

function AchievementService.onRaceEnd(userId: number, e: AchievementTracker.RaceEnd)
	local tr = tracker(userId)
	if tr ~= nil and tr:raceActive() then
		local timeTrial = tr:raceType() == "TIME_TRIAL"
		if timeTrial and e.finished then
			e = judgeTimeTrial(slots[userId].ghostRace, e)
		end
		if timeTrial and not TimeTrialSanity.isPlausible(e.timeSec, e.lapLengthM, e.laps) then
			warn(
				string.format(
					"[Achievements] time trial of %d too fast for a ghost win: %s s, floor %.1f s",
					userId,
					tostring(e.timeSec),
					TimeTrialSanity.minRaceTimeSec(e.lapLengthM, e.laps)
				)
			)
			e = table.clone(e)
			e.beatGhost = false
			e.implausibleTime = true
		end
		tr:raceEnd(e)
		task.spawn(save, userId) -- the hooks run inside the simulation step, which must not wait on a DataStore
	end
end

-- A match that ends with a finishing order instead of lap crossings (arena modes, follow the leader, egg hunt):
-- `order` holds racer ids, winner first; AI ids are not numbers and are skipped.
function AchievementService.onModeFinished(order: { string })
	for position, sid in order do
		local userId = tonumber(sid)
		if userId ~= nil and userId > 0 then
			AchievementService.onRaceEnd(userId, { finished = true, position = position, won = position == 1 })
		end
	end
end

function AchievementService.onLapEnd(userId: number)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:lapEnd()
	end
end

function AchievementService.onPowerupUsed(userId: number)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:powerupUsed()
	end
end

function AchievementService.onSkid(userId: number)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:skid()
	end
end

function AchievementService.onBananaHit(userId: number)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:bananaHit()
	end
end

function AchievementService.onKartHit(userId: number, kind: string, victimId: string?)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:hit(kind, victimId)
	end
end

function AchievementService.onSoccerGoal(userId: number)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:soccerGoal()
	end
end

function AchievementService.onCtfCapture(userId: number)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:ctfCapture()
	end
end

function AchievementService.onRankedFinished(userId: number)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:rankedFinished()
		task.spawn(save, userId)
	end
end

function AchievementService.onGpFinished(userId: number, cupId: string, difficulty: string)
	local tr = tracker(userId)
	if tr ~= nil then
		tr:gpFinished(cupId, difficulty)
		task.spawn(save, userId)
	end
end

-- ---------------------------------------------------------------- remotes & lifecycle

function AchievementService.bindRemotes(remotesFolder: Folder)
	local ev = Instance.new("RemoteEvent")
	ev.Name = "AchievementUnlocked"
	ev.Parent = remotesFolder
	unlockedRemote = ev

	local rf = Instance.new("RemoteFunction")
	rf.Name = "AchievementSync"
	rf.OnServerInvoke = function(player: Player)
		return AchievementService.snapshot(normalizeUserId(player))
	end
	rf.Parent = remotesFolder
end

function AchievementService.start(remotesFolder: Folder)
	AchievementService.bindRemotes(remotesFolder)
	Players.PlayerAdded:Connect(function(player)
		task.spawn(loadPlayer, player)
	end)
	for _, player in Players:GetPlayers() do
		task.spawn(loadPlayer, player)
	end
	Players.PlayerRemoving:Connect(releasePlayer)
	game:BindToClose(function()
		if RunService:IsStudio() then
			return
		end
		for userId in slots do
			save(userId)
		end
	end)
	task.spawn(function()
		while true do
			task.wait(AUTOSAVE_SEC)
			for userId, slot in slots do
				if slot.tracker.dirty and os.clock() - slot.lastSave >= AUTOSAVE_SEC then
					save(userId)
				end
			end
		end
	end)
end

return AchievementService
