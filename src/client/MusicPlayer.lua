--!strict
-- src/client/MusicPlayer.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/audio/music_manager.cpp:L165-L279, src/audio/music_ogg.cpp:L243-L283 and
-- src/modes/world_status.cpp:L105-L106, L219-L226 (STK 1.5).
-- Sole owner of music Sound instances. Applies MusicDirector decisions to two reused Sounds
-- (two only so the fast-music crossfade can overlap). Presentation only: no netcode or replay state.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MusicCatalog = require(Shared.audio.MusicCatalog)
local MusicDirector = require(Shared.audio.MusicDirector)
local MusicInformation = require(Shared.audio.MusicInformation)
local SfxCatalog = require(Shared.audio.SfxCatalog)
local SfxPlayer = require("./SfxPlayer")

type Slot = {
	sound: Sound,
	musicId: string?,
	loopStart: number, -- requested .music loop points, seconds
	loopEnd: number,
	appliedRegion: string, -- loop points the Sound's regions currently reflect
}

type AudioSettings = {
	masterMuted: boolean,
	musicVolume: number,
	sfxVolume: number,
	uiVolume: number,
}

local MusicPlayer = {}

local director = MusicDirector.create()
local group: SoundGroup? = nil
local slots: { Slot } = {}
local sfxPlayer: SfxPlayer.Player? = nil

local sessionPhase = "MENU"
local raceSessionId = 0
local raceInput: MusicDirector.RaceInput? = nil
local trackMusicId: string? = nil
local musicVolume = 0.0
local sfxEnabled = false
local fanfareSound: Sound? = nil
local finishSound: Sound? = nil
local introSound: Sound? = nil
local lastOutput: MusicDirector.Output? = nil
local warmFolder: Folder? = nil

-- A parented, never-played Sound keeps its asset loaded. Without one, the first play after a match
-- teardown (which destroys the one-shot pools) started about 0.4 s late.
local function keepLoaded(musicIds: { string? }, sfxIds: { string })
	local folder = warmFolder
	if not folder then
		return
	end
	local function hold(assetId: string)
		if folder:FindFirstChild(assetId) then
			return
		end
		local sound = Instance.new("Sound")
		sound.Name = assetId
		sound.SoundId = assetId
		sound.Parent = folder
	end
	for _, id in musicIds do
		local entry = MusicCatalog.get(id)
		if entry then
			hold(entry.assetId)
		end
	end
	for _, id in sfxIds do
		local entry = SfxCatalog.get(id)
		if entry then
			hold(entry.assetId)
		end
	end
end

local function isSfxPlaying(sound: Sound?): boolean
	-- A sound still loading counts as playing; MusicDirector caps how long it will wait.
	return sound ~= nil and sound.Parent ~= nil and (sound.IsPlaying or not sound.IsLoaded)
end

-- Studio playtest hook: no imported track declares loop points, so LocalPlayer attribute
-- OpenKartDebugMusicLoop = "start,end" gives the race track some.
local function debugLoopPoints(musicId: string): (number?, number?)
	if musicId ~= trackMusicId or not RunService:IsStudio() then
		return nil, nil
	end
	local forced = Players.LocalPlayer:GetAttribute("OpenKartDebugMusicLoop")
	if type(forced) ~= "string" then
		return nil, nil
	end
	local first, second = string.match(forced, "^%s*([%d%.]+)%s*,%s*(%-?[%d%.]+)%s*$")
	return tonumber(first), tonumber(second)
end

-- PlaybackRegion covers the whole file so the intro plays once from 0, and LoopRegion is where
-- STK seeks back to loop-start (music_ogg.cpp:L276-L280). Both need TimeLength, so a slot stays
-- plain-looped until its asset has loaded.
local function applyLoopRegion(slot: Slot)
	local sound = slot.sound
	if slot.musicId == nil or not sound.IsLoaded or sound.TimeLength <= 0 then
		return
	end
	-- TimeLength is part of the key: a reused slot can still report the previous asset's length
	local key = string.format("%f,%f,%f", slot.loopStart, slot.loopEnd, sound.TimeLength)
	if slot.appliedRegion == key then
		return
	end
	slot.appliedRegion = key
	local region = MusicInformation.resolveLoopRegion(slot.loopStart, slot.loopEnd, sound.TimeLength)
	if region.enabled then
		sound.PlaybackRegionsEnabled = true
		sound.PlaybackRegion = NumberRange.new(0, sound.TimeLength)
		sound.LoopRegion = NumberRange.new(region.loopStart, region.loopEnd)
	else
		sound.PlaybackRegionsEnabled = false
	end
end

local function applyOutput(out: MusicDirector.Output)
	local wanted: { [string]: number } = {}
	if out.normalId then
		wanted[out.normalId] = out.normalVolume
	end
	if out.fastId then
		wanted[out.fastId] = out.fastVolume
	end

	-- Stop everything no longer wanted before anything new starts, so tracks never overlap.
	for _, slot in slots do
		if slot.musicId ~= nil and wanted[slot.musicId] == nil then
			slot.sound:Stop()
			slot.musicId = nil
		end
	end

	for musicId, volume in wanted do
		local entry = MusicCatalog.get(musicId)
		if not entry then
			continue
		end
		local current: Slot? = nil
		local free: Slot? = nil
		for _, slot in slots do
			if slot.musicId == musicId then
				current = slot
			elseif slot.musicId == nil then
				free = slot
			end
		end
		local isFast = musicId == out.fastId
		local forcedStart, forcedEnd = debugLoopPoints(musicId)
		local loopStart = forcedStart or (if isFast then out.fastLoopStart else out.normalLoopStart)
		local loopEnd = forcedEnd or (if isFast then out.fastLoopEnd else out.normalLoopEnd)
		if current then
			current.loopStart = loopStart
			current.loopEnd = loopEnd
			current.sound.Volume = volume
			applyLoopRegion(current)
			if current.sound.IsLoaded and not current.sound.IsPlaying then
				current.sound:Play()
			end
		elseif free then
			free.musicId = musicId
			free.loopStart = loopStart
			free.loopEnd = loopEnd
			free.appliedRegion = ""
			free.sound.PlaybackRegionsEnabled = false
			free.sound.SoundId = entry.assetId
			free.sound.TimePosition = 0
			free.sound.Volume = volume
			free.sound:Play() -- loop regions follow on the next step, once the new asset reports itself
		end
	end
end

local function stopIntro()
	if introSound then
		introSound:Stop()
		introSound = nil
	end
end

local function step(dt: number)
	local race = raceInput
	if race and RunService:IsStudio() then
		-- Studio playtest hook: force the final lap without driving a full lap.
		local forced = Players.LocalPlayer:GetAttribute("OpenKartDebugLeaderLap")
		if type(forced) == "number" and forced > race.leaderLap then
			race = table.clone(race)
			race.leaderLap = forced
		end
	end
	local out = MusicDirector.step(director, {
		sessionPhase = sessionPhase,
		raceSessionId = raceSessionId,
		trackMusicId = trackMusicId,
		race = race,
		sfxEnabled = sfxEnabled,
		musicEnabled = musicVolume > 0.0,
		fanfarePlaying = isSfxPlaying(fanfareSound),
		finishSfxPlaying = isSfxPlaying(finishSound),
		dt = dt,
	})
	lastOutput = out
	applyOutput(out)
	if out.stopSfx == MusicDirector.TRACK_INTRO_SFX_ID then
		stopIntro()
	end
	if out.playSfx and sfxPlayer then
		local sound = SfxPlayer.playOneShot(sfxPlayer, out.playSfx, nil, 1.0)
		if out.playSfx == MusicDirector.TRACK_INTRO_SFX_ID then
			introSound = sound
		elseif out.playSfx == "last_lap_fanfare" then
			fanfareSound = sound
		else
			finishSound = sound
		end
	end
end

local function installStudioProbe()
	local probe = Instance.new("BindableFunction")
	probe.Name = "StudioMusicProbe"
	probe.OnInvoke = function()
		local sounds = {}
		for _, child in SoundService:GetChildren() do
			if child:IsA("Sound") and (string.sub(child.Name, 1, 6) == "Music_" or child.IsPlaying) then
				table.insert(sounds, {
					name = child.Name,
					soundId = child.SoundId,
					isLoaded = child.IsLoaded,
					isPlaying = child.IsPlaying,
					volume = child.Volume,
					playbackSpeed = child.PlaybackSpeed,
					timePosition = child.TimePosition,
					timeLength = child.TimeLength,
					looped = child.Looped,
					regionsEnabled = child.PlaybackRegionsEnabled,
					loopMin = child.LoopRegion.Min,
					loopMax = child.LoopRegion.Max,
					groupVolume = if child.SoundGroup then child.SoundGroup.Volume else 1,
				})
			end
		end
		local musicSounds = 0
		local oneShotSounds = 0
		for _, child in game:GetDescendants() do
			if child:IsA("Sound") then
				if string.sub(child.Name, 1, 6) == "Music_" then
					musicSounds += 1
				elseif string.sub(child.Name, 1, 8) == "OneShot_" then
					oneShotSounds += 1
				end
			end
		end
		return {
			state = director.state,
			sessionPhase = sessionPhase,
			raceSessionId = raceSessionId,
			racePhase = if raceInput then raceInput.racePhase else "",
			leaderLap = if raceInput then raceInput.leaderLap else -99,
			trackMusicId = trackMusicId or "",
			normalId = if lastOutput then lastOutput.normalId or "" else "",
			fastId = if lastOutput then lastOutput.fastId or "" else "",
			ducked = director.ducked,
			introPlayed = director.introPlayed,
			introPlaying = introSound ~= nil and introSound.Parent ~= nil and introSound.IsPlaying,
			musicSoundCount = musicSounds,
			oneShotSoundCount = oneShotSounds,
			playCounts = if sfxPlayer then table.clone(sfxPlayer.playCounts) else {},
			sounds = sounds,
		}
	end
	probe.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")
end

function MusicPlayer.applyAudioSettings(audio: AudioSettings)
	musicVolume = MusicDirector.groupVolume(audio.masterMuted, audio.musicVolume)
	sfxEnabled = MusicDirector.isSfxEnabled(audio.masterMuted, audio.sfxVolume, audio.uiVolume)
	if group then
		group.Volume = musicVolume
	end
end

function MusicPlayer.start(player: SfxPlayer.Player)
	if group then
		return
	end
	sfxPlayer = player
	local existing = SoundService:FindFirstChild("OpenKart_Music")
	local musicGroup: SoundGroup
	if existing and existing:IsA("SoundGroup") then
		musicGroup = existing
	else
		musicGroup = Instance.new("SoundGroup")
		musicGroup.Name = "OpenKart_Music"
		musicGroup.Parent = SoundService
	end
	musicGroup.Volume = musicVolume
	group = musicGroup
	for _, name in { "Music_A", "Music_B" } do
		local stale = SoundService:FindFirstChild(name)
		if stale then
			stale:Destroy()
		end
		local sound = Instance.new("Sound")
		sound.Name = name
		sound.Looped = true
		sound.SoundGroup = musicGroup
		sound.Parent = SoundService
		table.insert(slots, { sound = sound, musicId = nil, loopStart = 0.0, loopEnd = -1.0, appliedRegion = "" })
	end
	local staleFolder = SoundService:FindFirstChild("OpenKart_AudioCache")
	if staleFolder then
		staleFolder:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "OpenKart_AudioCache"
	folder.Parent = SoundService
	warmFolder = folder
	keepLoaded({ MusicCatalog.TITLE_ID }, { MusicDirector.TRACK_INTRO_SFX_ID, "pre_start_race", "start_race" })
	RunService.Heartbeat:Connect(step)
	if RunService:IsStudio() then
		task.spawn(installStudioProbe)
	end
end

-- "MENU", "LOBBY", "LOADING" or "RACING". Each RACING call is a new race (first start or rematch):
-- the menu music stops at once and nothing else plays until setRaceInput reports the race phase.
function MusicPlayer.setSession(phase: string)
	sessionPhase = phase
	raceInput = nil
	fanfareSound = nil
	finishSound = nil
	stopIntro()
	if phase == "RACING" then
		raceSessionId += 1
	end
end

function MusicPlayer.setRaceInput(musicId: string?, race: MusicDirector.RaceInput)
	if musicId ~= trackMusicId or raceInput == nil then
		trackMusicId = musicId
		local fast = MusicCatalog.get(musicId)
		keepLoaded({
			musicId,
			if fast then fast.fastId else nil,
			MusicCatalog.RACE_WIN_ID,
			MusicCatalog.RACE_NEUTRAL_ID,
			MusicCatalog.RACE_LOSE_ID,
		}, { "last_lap_fanfare", "race_finish", "race_finish_victory" })
	end
	raceInput = race
end

return MusicPlayer
