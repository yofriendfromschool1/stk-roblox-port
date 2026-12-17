--!strict
-- src/client/vr/VRWind.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_audio.cpp: wind in the driver's ears, growing with speed, with the
-- "Wind sound" setting; a bubblegum shield muffles the kart's sounds. The reference synthesises its noise; OpenKart
-- loops an engine-shipped wind sample.

local SoundService = game:GetService("SoundService")

local VRWind = {}

local SOUND_ID = "rbxasset://sounds/action_falling.mp3"
local MAX_GAIN = 0.16
local SFX_GROUP = "OpenKart_Sfx"

local sound: Sound? = nil
local muffle: EqualizerSoundEffect? = nil
local level = 0

local function setMuffled(on: boolean)
	if on == (muffle ~= nil) then
		return
	end
	if not on then
		(muffle :: EqualizerSoundEffect):Destroy()
		muffle = nil
		return
	end
	local group = SoundService:FindFirstChild(SFX_GROUP)
	if group ~= nil then
		-- the reference's low pass: overall 0.85, high frequencies 0.25
		local eq = Instance.new("EqualizerSoundEffect")
		eq.Name = "OpenKartVrShieldMuffle"
		eq.HighGain = -12
		eq.MidGain = -4
		eq.LowGain = -1.4
		eq.Parent = group
		muffle = eq
	end
end

-- `volume` = the Wind sound setting times the game's SFX volume.
function VRWind.update(dt: number, speedFraction: number, volume: number, shielded: boolean)
	local target = math.clamp(speedFraction, 0, 1) ^ 1.6
	level += (target - level) * math.min(1, dt * 3)
	setMuffled(shielded)
	local s = sound
	if volume <= 0 then
		if s ~= nil then
			s.Volume = 0
		end
		return
	end
	local wind: Sound = s or Instance.new("Sound")
	if s == nil then
		wind.Name = "OpenKartVrWind"
		wind.SoundId = SOUND_ID
		wind.Looped = true
		wind.Volume = 0
		wind.Parent = SoundService
		wind:Play()
		sound = wind
	end
	wind.Volume = MAX_GAIN * level * math.clamp(volume, 0, 1)
	wind.PlaybackSpeed = 0.85 + 0.3 * level
end

function VRWind.stop()
	level = 0
	setMuffled(false)
	if sound ~= nil then
		sound:Destroy()
		sound = nil
	end
end

return VRWind
