--!strict
-- src/client/SfxPlayer.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client-side Roblox Sound presentation layer: lazy-created pooled Sound instances,
-- SoundGroup separation (engine / sfx / ui), positional parenting to kart BaseParts,
-- and 2D parenting to SoundService. Never touches netcode or replay state.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local SfxCatalog = require(Shared.audio.SfxCatalog)
local SfxEvents = require(Shared.audio.SfxEvents)

local SfxPlayer = {}

export type KartLoops = {
	[string]: Sound,
}

export type Player = {
	groups: { [string]: SoundGroup },
	loopsByKart: { [string]: KartLoops },
	hornsByKart: { [string]: Sound },
	oneShotPools: { [string]: { Sound } },
	playCounts: { [string]: number }, -- one-shots played since creation, for Studio playtest probes
	destroyed: boolean,
}

local MAX_POOL_PER_SFX = 4

local function getOrCreateSoundGroup(name: string): SoundGroup
	local existing = SoundService:FindFirstChild(name)
	if existing and existing:IsA("SoundGroup") then
		return existing
	end
	local sg = Instance.new("SoundGroup")
	sg.Name = name
	sg.Volume = 1.0
	sg.Parent = SoundService
	return sg
end

function SfxPlayer.create(): Player
	return {
		groups = {
			engine = getOrCreateSoundGroup("OpenKart_Engine"),
			sfx = getOrCreateSoundGroup("OpenKart_Sfx"),
			ui = getOrCreateSoundGroup("OpenKart_UI"),
		},
		loopsByKart = {},
		hornsByKart = {},
		oneShotPools = {},
		playCounts = {},
		destroyed = false,
	}
end

local function configureSound(sound: Sound, entry: SfxCatalog.SfxEntry, group: SoundGroup, parent: Instance)
	sound.SoundId = entry.assetId
	sound.Volume = entry.volume
	sound.SoundGroup = group
	if entry.positional then
		local rolloff = math.max(0.05, entry.rolloff)
		sound.RollOffMinDistance = 4.0
		sound.RollOffMaxDistance = math.clamp(40.0 / rolloff, 30.0, 250.0)
	end
	sound.Parent = parent
end

local function acquireOneShotSound(player: Player, entry: SfxCatalog.SfxEntry, parent: Instance): Sound?
	local pool = player.oneShotPools[entry.id]
	if not pool then
		pool = {}
		player.oneShotPools[entry.id] = pool
	end

	for i = #pool, 1, -1 do
		local snd = pool[i]
		if snd.Parent == nil then
			table.remove(pool, i)
		elseif not snd.IsPlaying then
			return snd
		end
	end

	if #pool >= MAX_POOL_PER_SFX then
		-- Reuse oldest live instance if pool is saturated
		return pool[1]
	end

	local snd = Instance.new("Sound")
	snd.Name = "OneShot_" .. entry.id
	snd.Looped = false
	local group = player.groups[entry.group] or player.groups.sfx
	configureSound(snd, entry, group, parent)
	table.insert(pool, snd)
	return snd
end

local function getOrCreateLoopSound(
	player: Player,
	kartKey: string,
	entry: SfxCatalog.SfxEntry,
	kartPart: BasePart
): Sound
	local kartLoops = player.loopsByKart[kartKey]
	if not kartLoops then
		kartLoops = {}
		player.loopsByKart[kartKey] = kartLoops
	end
	local existing = kartLoops[entry.id]
	if existing then
		if existing.Parent == nil then
			kartLoops[entry.id] = nil
		else
			local group = player.groups[entry.group] or player.groups.sfx
			local ok = pcall(function()
				existing.Volume = entry.volume
				existing.SoundGroup = group
				if existing.Parent ~= kartPart then
					existing.Parent = kartPart
				end
			end)
			if ok then
				return existing
			end
			kartLoops[entry.id] = nil
		end
	end

	local snd = Instance.new("Sound")
	snd.Name = "Loop_" .. entry.id
	snd.Looped = true
	local group = player.groups[entry.group] or player.groups.sfx
	configureSound(snd, entry, group, kartPart)
	kartLoops[entry.id] = snd
	return snd
end

local function getOrCreateHornSound(player: Player, kartKey: string, kartPart: BasePart?, isLocal: boolean): Sound?
	local entry = SfxCatalog.get("horn")
	if not entry or entry.assetId == "" then
		return nil
	end
	local targetParent: Instance = if kartPart ~= nil then kartPart else SoundService
	local group = player.groups[entry.group] or player.groups.sfx
	local volume = if isLocal then 1.0 else entry.volume
	local rolloffMin = if isLocal then 20.0 else 12.0
	local rolloffMax = 200.0

	local existing = player.hornsByKart[kartKey]
	if existing then
		if existing.Parent == nil then
			player.hornsByKart[kartKey] = nil
		else
			local ok = pcall(function()
				existing.Volume = volume
				existing.SoundGroup = group
				existing.RollOffMinDistance = rolloffMin
				existing.RollOffMaxDistance = rolloffMax
				if existing.Parent ~= targetParent then
					existing.Parent = targetParent
				end
			end)
			if ok then
				return existing
			end
			player.hornsByKart[kartKey] = nil
		end
	end

	local snd = Instance.new("Sound")
	snd.Name = "KartHorn"
	snd.Looped = false
	snd.SoundId = entry.assetId
	snd.Volume = volume
	snd.SoundGroup = group
	snd.RollOffMinDistance = rolloffMin
	snd.RollOffMaxDistance = rolloffMax
	snd.Parent = targetParent
	player.hornsByKart[kartKey] = snd
	return snd
end

function SfxPlayer.prepareKartHorn(player: Player, kartKey: string, kartPart: BasePart?, isLocal: boolean): Sound?
	if player.destroyed then
		return nil
	end
	return getOrCreateHornSound(player, kartKey, kartPart, isLocal)
end

function SfxPlayer.isHornPlaying(player: Player, kartKey: string): boolean
	local snd: Sound? = player.hornsByKart[kartKey]
	if snd == nil then
		return false
	end
	return snd.Parent ~= nil and snd.IsPlaying
end

function SfxPlayer.playHorn(player: Player, kartKey: string, kartPart: BasePart?, isLocal: boolean): Sound?
	if player.destroyed then
		return nil
	end
	local snd = getOrCreateHornSound(player, kartKey, kartPart, isLocal)
	if not snd or snd.IsPlaying then
		return nil
	end
	snd.TimePosition = 0
	snd.PlaybackSpeed = 1.0
	snd:Play()
	player.playCounts["horn"] = (player.playCounts["horn"] or 0) + 1
	return snd
end

function SfxPlayer.playOneShot(player: Player, sfxId: string, kartPart: BasePart?, volumeScale: number?): Sound?
	if player.destroyed then
		return nil
	end
	local entry = SfxCatalog.get(sfxId)
	if not entry or entry.assetId == "" then
		return nil
	end
	local parent: Instance = if entry.positional and kartPart then kartPart else SoundService
	local snd = acquireOneShotSound(player, entry, parent)
	if not snd then
		return nil
	end
	local group = player.groups[entry.group] or player.groups.sfx
	configureSound(snd, entry, group, parent)
	snd.Volume = entry.volume * (volumeScale or 1.0)
	snd.PlaybackSpeed = 1.0
	snd:Play()
	player.playCounts[sfxId] = (player.playCounts[sfxId] or 0) + 1
	return snd
end

function SfxPlayer.applyStep(player: Player, kartKey: string, stepOut: SfxEvents.StepOutput, kartPart: BasePart?)
	if player.destroyed then
		return
	end

	-- Continuous looping sounds (lazy-created per active loop)
	if kartPart then
		local engineEntry = SfxCatalog.get(stepOut.engineSfxId)
		if engineEntry and engineEntry.assetId ~= "" then
			if stepOut.engineActive then
				local engSnd = getOrCreateLoopSound(player, kartKey, engineEntry, kartPart)
				engSnd.PlaybackSpeed = stepOut.enginePlaybackSpeed
				if not engSnd.IsPlaying then
					engSnd:Play()
				end
			else
				-- A kart with no engine loop never creates one; a loop left over from before is stopped.
				local kartLoops = player.loopsByKart[kartKey]
				local engSnd = if kartLoops then kartLoops[engineEntry.id] else nil
				if engSnd and engSnd.IsPlaying then
					engSnd:Stop()
				end
			end
		end

		local loopStates: { { id: string, active: boolean } } = {
			{ id = stepOut.skidSfxId, active = stepOut.skidActive },
			{ id = "nitro", active = stepOut.nitroActive },
			{ id = "clock", active = stepOut.bombActive },
		}
		for _, ls in loopStates do
			local entry = SfxCatalog.get(ls.id)
			if entry and entry.assetId ~= "" then
				if ls.active then
					local snd = getOrCreateLoopSound(player, kartKey, entry, kartPart)
					if not snd.IsPlaying then
						snd:Play()
					end
				else
					local kartLoops = player.loopsByKart[kartKey]
					local existing = if kartLoops then kartLoops[ls.id] else nil
					if existing and existing.IsPlaying then
						existing:Stop()
					end
				end
			end
		end
	end

	for _, ev in stepOut.oneShots do
		SfxPlayer.playOneShot(player, ev.id, kartPart, ev.volumeScale)
	end
end

function SfxPlayer.applyAudioSettings(
	player: Player,
	audio: {
		masterMuted: boolean,
		sfxVolume: number,
		engineVolume: number,
		uiVolume: number,
	}
)
	if player.destroyed then
		return
	end
	local muted = audio.masterMuted == true
	if player.groups.engine then
		player.groups.engine.Volume = if muted then 0 else math.clamp(audio.engineVolume, 0, 1)
	end
	if player.groups.sfx then
		player.groups.sfx.Volume = if muted then 0 else math.clamp(audio.sfxVolume, 0, 1)
	end
	if player.groups.ui then
		player.groups.ui.Volume = if muted then 0 else math.clamp(audio.uiVolume, 0, 1)
	end
end

function SfxPlayer.stopAllLoops(player: Player)
	if player.destroyed then
		return
	end
	for _, kartLoops in player.loopsByKart do
		for _, snd in kartLoops do
			if snd.IsPlaying then
				snd:Stop()
			end
		end
	end
end

function SfxPlayer.removeKartLoops(player: Player, kartKey: string)
	if player.destroyed then
		return
	end
	local kartLoops = player.loopsByKart[kartKey]
	if kartLoops then
		for _, snd in kartLoops do
			snd:Stop()
			snd:Destroy()
		end
		player.loopsByKart[kartKey] = nil
	end
	local hornSnd = player.hornsByKart[kartKey]
	if hornSnd then
		hornSnd:Stop()
		hornSnd:Destroy()
		player.hornsByKart[kartKey] = nil
	end
end

function SfxPlayer.clearMatchSounds(player: Player)
	if player.destroyed then
		return
	end
	for _, kartLoops in player.loopsByKart do
		for _, snd in kartLoops do
			snd:Stop()
			snd:Destroy()
		end
	end
	table.clear(player.loopsByKart)
	for _, hornSnd in player.hornsByKart do
		hornSnd:Stop()
		hornSnd:Destroy()
	end
	table.clear(player.hornsByKart)
	for _, pool in player.oneShotPools do
		for _, snd in pool do
			snd:Stop()
			snd:Destroy()
		end
	end
	table.clear(player.oneShotPools)
end

function SfxPlayer.destroy(player: Player)
	if player.destroyed then
		return
	end
	player.destroyed = true
	for _, kartLoops in player.loopsByKart do
		for _, snd in kartLoops do
			snd:Stop()
			snd:Destroy()
		end
	end
	table.clear(player.loopsByKart)
	for _, hornSnd in player.hornsByKart do
		hornSnd:Stop()
		hornSnd:Destroy()
	end
	table.clear(player.hornsByKart)
	for _, pool in player.oneShotPools do
		for _, snd in pool do
			snd:Stop()
			snd:Destroy()
		end
	end
	table.clear(player.oneShotPools)
end

return SfxPlayer
