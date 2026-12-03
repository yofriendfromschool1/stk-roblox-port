--!strict
-- src/client/track/TrackSfxPresenter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track_object_presentation.cpp:L658-L799 and src/tracks/check_trigger.cpp:L28-L55 (STK 1.5).
-- Client-local positional 3D SFX emitters for tracks (sfx-emitter). Gracefully skips sounds not yet
-- present in SfxCatalog (zero console/sound load errors) and tears down cleanly on track switch.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CheckTrigger = require(Shared.race.CheckTrigger)
local SfxCatalog = require(Shared.audio.SfxCatalog)
local TrackRegistry = require(Shared.track.TrackRegistry)

export type State = {
	folder: Folder?,
	soundsById: { [string]: Sound },
	nearTriggers: CheckTrigger.World,
}

local FOLDER_NAME = "OpenKartTrackSfx"

local TrackSfxPresenter = {}

local function soundStem(filename: string): string
	local stem = string.gsub(filename, "%.[^%.]+$", "")
	return stem
end

function TrackSfxPresenter.create(): State
	return {
		folder = nil,
		soundsById = {},
		nearTriggers = CheckTrigger.create(nil),
	}
end

function TrackSfxPresenter.teardown(state: State): ()
	if state.folder ~= nil then
		state.folder:Destroy()
		state.folder = nil
	end
	table.clear(state.soundsById)
	state.nearTriggers = CheckTrigger.create(nil)
end

function TrackSfxPresenter.mount(state: State, specs: { TrackRegistry.SfxEmitterSpec }?): ()
	TrackSfxPresenter.teardown(state)
	if specs == nil or #specs == 0 then
		return
	end
	local folder = Instance.new("Folder")
	folder.Name = FOLDER_NAME
	local triggerSpecs: { CheckTrigger.TriggerSpec } = {}

	for _, spec in specs do
		local stem = soundStem(spec.sound)
		local entry = SfxCatalog.get(stem) or SfxCatalog.get(string.lower(stem))
		if entry == nil or entry.assetId == "" then
			continue
		end
		local part = Instance.new("Part")
		part.Name = "Sfx_" .. spec.id
		part.Size = Vector3.new(0.2, 0.2, 0.2)
		-- S = diag(1, 1, -1): STK (+X, +Y, +Z) -> Roblox (+X, +Y, -Z)
		part.CFrame = CFrame.new(spec.pos[1] or 0, spec.pos[2] or 0, -(spec.pos[3] or 0))
		part.Anchored = true
		part.CanCollide = false
		part.CanQuery = false
		part.CanTouch = false
		part.Transparency = 1
		part.Parent = folder

		local snd = Instance.new("Sound")
		snd.Name = stem
		snd.SoundId = entry.assetId
		snd.Volume = math.clamp(spec.volume * entry.volume, 0, 2)
		snd.RollOffMode = Enum.RollOffMode.Inverse
		snd.RollOffMinDistance = math.max(1.0, 1.0 / math.max(0.01, spec.rolloff))
		snd.RollOffMaxDistance = math.max(10.0, spec.maxDist)
		snd.Looped = not spec.playWhenNear and (spec.conditions == nil or spec.conditions == "")
		snd.Parent = part

		state.soundsById[spec.id] = snd
		if spec.playWhenNear then
			table.insert(triggerSpecs, {
				id = spec.id,
				triggerType = "point",
				pos = spec.pos,
				action = "playSfx",
				distance = spec.distance,
				reenableTimeoutSec = 0,
			})
		elseif snd.Looped then
			snd:Play()
		end
	end

	state.nearTriggers = CheckTrigger.create(triggerSpecs)
	if #folder:GetChildren() > 0 then
		folder.Parent = Workspace
		state.folder = folder
	else
		folder:Destroy()
	end
end

function TrackSfxPresenter.stepLocalKart(
	state: State,
	oldPos: { x: number, y: number, z: number },
	newPos: { x: number, y: number, z: number },
	currentTick: number
): ()
	if #state.nearTriggers.triggers == 0 then
		return
	end
	local fired = CheckTrigger.stepKart(state.nearTriggers, "local", oldPos, newPos, currentTick)
	for _, ev in fired do
		local snd: Sound? = state.soundsById[ev.triggerId]
		if snd ~= nil and not snd.IsPlaying then
			snd:Play()
		end
	end
end

return TrackSfxPresenter
