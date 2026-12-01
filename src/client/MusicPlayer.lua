--!strict
-- src/client/MusicPlayer.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/audio/music_manager.cpp:L165-L279 and src/audio/music_ogg.cpp:L243-L283 (STK 1.5).
-- Sole owner of music Sound instances. Applies MusicDirector decisions to two reused Sounds
-- (two only so the fast-music crossfade can overlap). Presentation only: no netcode or replay state.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MusicCatalog = require(Shared.audio.MusicCatalog)
local MusicDirector = require(Shared.audio.MusicDirector)
local SfxCatalog = require(Shared.audio.SfxCatalog)
local SfxPlayer = require("./SfxPlayer")

type Slot = {
	sound: Sound,
	musicId: string?,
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
		if current then
			current.sound.Volume = volume
			if current.sound.IsLoaded and not current.sound.IsPlaying then
				current.sound:Play()
			end
		elseif free then
			free.musicId = musicId
			free.sound.SoundId = entry.assetId
			free.sound.TimePosition = 0
			free.sound.Volume = volume
			free.sound:Play()
		end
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
		fanfarePlaying = isSfxPlaying(fanfareSound),
		finishSfxPlaying = isSfxPlaying(finishSound),
		dt = dt,
	})
	lastOutput = out
	applyOutput(out)
	if out.playSfx and sfxPlayer then
		local sound = SfxPlayer.playOneShot(sfxPlayer, out.playSfx, nil, 1.0)
		if out.playSfx == "last_lap_fanfare" then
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
		table.insert(slots, { sound = sound, musicId = nil })
	end
	local staleFolder = SoundService:FindFirstChild("OpenKart_AudioCache")
	if staleFolder then
		staleFolder:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "OpenKart_AudioCache"
	folder.Parent = SoundService
	warmFolder = folder
	keepLoaded({ MusicCatalog.TITLE_ID }, { "pre_start_race", "start_race" })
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
