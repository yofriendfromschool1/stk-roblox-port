--!strict
-- src/shared/audio/SfxEvents.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/kart.cpp:L174, L1645-L1661, L2268-L2302, L2500-L2539, L2637-L2647, L2682-L2725,
-- src/items/powerup.cpp:L167-L193, L379-L383, L482-L487, src/items/attachment.cpp:L554-L555, L679-L683,
-- src/items/swatter.cpp:L190-L192, src/items/plunger.cpp:L210,
-- src/modes/world_status.cpp:L277-L354 (countdown), src/karts/controller/player_controller.cpp:L331-L345,
-- and src/karts/controller/local_player_controller.cpp:L88-L93 (STK 1.5).
-- Final-lap and finish sounds belong to MusicDirector, which sequences them against the music.
-- Pure Luau presentation-layer SFX transition detector and pitch curve (zero Roblox API).

local ItemEffectState = require("../sim/ItemEffectState")
local ItemTuning = require("../ItemTuning")
local RaceState = require("../sim/RaceState")

export type KartAudioSnapshot = {
	speedMps: number,
	maxSpeedMps: number,
	isOnGround: boolean,
	skidState: string,
	-- Skidding::isJumping (skidding.hpp:L150): the short hop at the start of a drift, during which STK holds the
	-- skid sound back. Nothing else (not airtime) silences it. nil = false.
	skidJumping: boolean?,
	nitroActive: boolean,
	nitroEnergy: number,
	nitroMax: number,
	heldPowerup: number,
	heldPowerupCount: number,
	attachmentType: number,
	itemEffectType: number,
	-- Swatter swing phase (ItemTuning.SWATTER_PHASE_*), whether it is removing a bomb, and the kart's
	-- identifier (Nolok swings a hammer, swatter.cpp:L187-L192).
	swatterPhase: number?,
	swatterBombMode: boolean?,
	kartIdent: string?,
	plungerFaceTicks: number,
	bounceBackTicks: number,
	racePhase: string?,
	startupBoostFired: boolean?,
	startupBoostMps: number?,
	startupPenaltyTicks: number?,
	-- True on the frame a new zipper boost starts (pad or item); see KartEffects.localInput.
	zipperTriggered: boolean?,
	-- Per-kart loops (KartAudioProfile): nil keeps the old behaviour, engine_large and the shared skid.
	engineEnabled: boolean?,
	engineSfxId: string?,
	skidSfxId: string?,
}

export type OneShotEvent = {
	id: string,
	positional: boolean,
	volumeScale: number?,
}

export type LoopTransition = {
	id: string,
	action: "start" | "stop",
	positional: boolean,
}

export type AudioTracker = {
	initialized: boolean,
	lastFactorEngineSound: number,
	prev: KartAudioSnapshot,
	engineLoopActive: boolean,
	skidLoopActive: boolean,
	nitroLoopActive: boolean,
	bombLoopActive: boolean,
	crashCycle: number,
	-- Race-start sounds are latched until resetTracker: a prediction replay or rescue that rewinds
	-- the phase or the start flags must not play them again.
	countdownLatch: number, -- highest RaceState.PHASE_TO_ID seen
	startBoostPlayed: boolean,
	startPenaltyPlayed: boolean,
	-- Accumulated step time, and when the last zipper "wee" ends: STK's LocalPlayerController::handleZipper
	-- does not restart a sound that is still playing (local_player_controller.cpp:L380-L395).
	clockSec: number,
	weeEndsAtSec: number,
}

export type StepOutput = {
	enginePlaybackSpeed: number,
	engineActive: boolean,
	engineSfxId: string,
	skidSfxId: string,
	skidActive: boolean,
	nitroActive: boolean,
	bombActive: boolean,
	oneShots: { OneShotEvent },
	loopTransitions: { LoopTransition },
}

export type HornInput = {
	fireDown: boolean,
	-- Press edge of the dedicated Horn action (key, pad button, touch button, VR wheel hub): honks whatever is held.
	honkPressed: boolean?,
	heldPowerup: number?,
	heldPowerupCount: number?,
	racePhase: string?,
	inputSuppressed: boolean?,
	raceFinished: boolean?,
	isPlaying: boolean?,
}

export type HornTracker = {
	prevFireDown: boolean,
	clockSec: number,
	cooldownUntilSec: number,
}

local SfxEvents = {}

SfxEvents.HORN_COOLDOWN_SEC = 0.50
-- The server's limit is a little shorter than the client's cooldown so network jitter does not drop honest honks.
SfxEvents.HORN_SERVER_MIN_INTERVAL_SEC = SfxEvents.HORN_COOLDOWN_SEC * 0.85

function SfxEvents.serverAllowsHorn(lastHornSec: number, nowSec: number): boolean
	return nowSec - lastHornSec >= SfxEvents.HORN_SERVER_MIN_INTERVAL_SEC
end

local function cloneSnapshot(s: KartAudioSnapshot): KartAudioSnapshot
	return {
		speedMps = s.speedMps,
		maxSpeedMps = s.maxSpeedMps,
		isOnGround = s.isOnGround,
		skidState = s.skidState,
		skidJumping = s.skidJumping,
		nitroActive = s.nitroActive,
		nitroEnergy = s.nitroEnergy,
		nitroMax = s.nitroMax,
		heldPowerup = s.heldPowerup,
		heldPowerupCount = s.heldPowerupCount,
		attachmentType = s.attachmentType,
		itemEffectType = s.itemEffectType,
		swatterPhase = s.swatterPhase,
		swatterBombMode = s.swatterBombMode,
		kartIdent = s.kartIdent,
		plungerFaceTicks = s.plungerFaceTicks,
		bounceBackTicks = s.bounceBackTicks,
		racePhase = s.racePhase,
		startupBoostFired = s.startupBoostFired,
		startupBoostMps = s.startupBoostMps,
		startupPenaltyTicks = s.startupPenaltyTicks,
		zipperTriggered = s.zipperTriggered,
		engineEnabled = s.engineEnabled,
		engineSfxId = s.engineSfxId,
		skidSfxId = s.skidSfxId,
	}
end

-- Length of wee.ogg (Ogg Vorbis, 4785 samples at 11000 Hz) from the installed STK 1.5 data/sfx/wee.ogg.
local WEE_DURATION_SEC = 0.435

function SfxEvents.createTracker(): AudioTracker
	return {
		initialized = false,
		lastFactorEngineSound = 0.0,
		prev = {
			speedMps = 0.0,
			maxSpeedMps = 23.0,
			isOnGround = true,
			skidState = "SKID_NONE",
			nitroActive = false,
			nitroEnergy = 0.0,
			nitroMax = 20.0,
			heldPowerup = 0,
			heldPowerupCount = 0,
			attachmentType = 0,
			itemEffectType = ItemEffectState.EFFECT_NONE,
			plungerFaceTicks = 0,
			bounceBackTicks = 0,
		},
		engineLoopActive = false,
		skidLoopActive = false,
		nitroLoopActive = false,
		bombLoopActive = false,
		crashCycle = 0,
		countdownLatch = 0,
		startBoostPlayed = false,
		startPenaltyPlayed = false,
		clockSec = 0.0,
		weeEndsAtSec = 0.0,
	}
end

function SfxEvents.resetTracker(tracker: AudioTracker)
	tracker.clockSec = 0.0
	tracker.weeEndsAtSec = 0.0
	tracker.initialized = false
	tracker.lastFactorEngineSound = 0.0
	tracker.engineLoopActive = false
	tracker.skidLoopActive = false
	tracker.nitroLoopActive = false
	tracker.bombLoopActive = false
	tracker.crashCycle = 0
	tracker.countdownLatch = 0
	tracker.startBoostPlayed = false
	tracker.startPenaltyPlayed = false
	tracker.prev = {
		speedMps = 0.0,
		maxSpeedMps = 23.0,
		isOnGround = true,
		skidState = "SKID_NONE",
		nitroActive = false,
		nitroEnergy = 0.0,
		nitroMax = 20.0,
		heldPowerup = 0,
		heldPowerupCount = 0,
		attachmentType = 0,
		itemEffectType = ItemEffectState.EFFECT_NONE,
		plungerFaceTicks = 0,
		bounceBackTicks = 0,
	}
end

-- Ported from src/karts/kart.cpp:L2697-L2724 (STK 1.5)
function SfxEvents.computeEnginePlaybackSpeed(
	tracker: AudioTracker,
	speedMps: number,
	maxSpeedMps: number,
	isOnGround: boolean,
	dt: number
): number
	if isOnGround then
		local f = if maxSpeedMps > 0.0 then math.abs(speedMps) / maxSpeedMps else 1.0
		if f > 1.0 then
			f = 1.0 + (1.0 - 1.0 / f)
		end
		local fc = math.min(f, 1.0)
		local gears = 3.0 * (fc % 0.333334)
		tracker.lastFactorEngineSound = (0.9 * f + gears) * 0.35
	else
		tracker.lastFactorEngineSound = tracker.lastFactorEngineSound * math.max(0.0, 1.0 - 0.1 * dt)
		if math.abs(speedMps) < 0.1 then
			tracker.lastFactorEngineSound = 0.0
		end
	end
	return 0.6 + tracker.lastFactorEngineSound
end

local function powerupUseSfxId(powerupType: number, newAttachmentType: number): string?
	if powerupType == ItemTuning.POWERUP_BOWLING then
		-- bowling_shoot.ogg has unverified provenance in licenses.txt; falls back to shoot.ogg
		return "shoot"
	elseif powerupType == ItemTuning.POWERUP_ANVIL then
		return "anvil"
	elseif powerupType == ItemTuning.POWERUP_PARACHUTE then
		return "parachute"
	elseif powerupType == ItemTuning.POWERUP_BUBBLEGUM then
		if newAttachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD then
			return "inflate"
		end
		return "goo"
	elseif powerupType == ItemTuning.POWERUP_SWITCH then
		return "swap"
	-- No sound when arming the swatter (powerup.cpp:L160-L162); it sounds when the swing starts.
	elseif powerupType == ItemTuning.POWERUP_CAKE or powerupType == ItemTuning.POWERUP_PLUNGER then
		return "shoot"
	end
	return nil
end

local CRASH_IDS = { "crash", "crash2", "crash3" }

local PHASE: { [string]: number } = RaceState.PHASE_TO_ID :: any
local GO_ORDINAL = PHASE.GO_PHASE
local INTRO_ORDINAL = PHASE.TRACK_INTRO_PHASE

-- pre_start_race on entering READY and SET, start_race on entering GO (world_status.cpp:L277-L279,
-- L324-L329, L350-L354). Only a phase later than any already seen can play; a skipped phase stays silent.
-- The track intro sound is MusicDirector's: it follows the music setting.
local function countdownSfxId(tracker: AudioTracker, phase: string?): string?
	local ordinal: number? = if phase then PHASE[phase] else nil
	if ordinal == nil or ordinal <= tracker.countdownLatch then
		return nil
	end
	tracker.countdownLatch = ordinal
	if ordinal == INTRO_ORDINAL then
		return nil
	elseif ordinal < GO_ORDINAL then
		return "pre_start_race"
	elseif ordinal == GO_ORDINAL then
		return "start_race"
	end
	return nil
end

function SfxEvents.step(tracker: AudioTracker, curr: KartAudioSnapshot, dt: number, isLocalPlayer: boolean): StepOutput
	local enginePitch =
		SfxEvents.computeEnginePlaybackSpeed(tracker, curr.speedMps, curr.maxSpeedMps, curr.isOnGround, dt)
	-- A kart without an engine loop (engineEnabled = false) emits no engine transition or sound at all; its skid
	-- and nitro loops are unaffected.
	local engineActive = curr.engineEnabled ~= false
	local engineSfxId = curr.engineSfxId or "engine_large"
	local skidSfxId = curr.skidSfxId or "skid"
	-- kart.cpp:L2636-L2646: the skid sound plays in SKID_ACCUMULATE_* unless the start-of-drift hop is running and
	-- stops when the drift ends. It does not look at the wheels, so a drift keeps its sound through airtime.
	local skidActive = (curr.skidState == "SKID_ACCUMULATE_LEFT" or curr.skidState == "SKID_ACCUMULATE_RIGHT")
		and curr.skidJumping ~= true
	-- kart.cpp:L2268 stops the nitro sound off the ground; OpenKart boosts in the air too, so it keeps playing.
	local nitroActive = curr.nitroActive
	local bombActive = curr.attachmentType == ItemTuning.ATTACHMENT_BOMB

	tracker.clockSec += dt
	local oneShots: { OneShotEvent } = {}
	local loopTransitions: { LoopTransition } = {}

	local function checkLoop(id: string, prevVal: boolean, nextVal: boolean, positional: boolean): boolean
		if nextVal ~= prevVal then
			table.insert(loopTransitions, {
				id = id,
				action = if nextVal then "start" else "stop",
				positional = positional,
			})
		end
		return nextVal
	end

	tracker.engineLoopActive = checkLoop(engineSfxId, tracker.engineLoopActive, engineActive, true)
	tracker.skidLoopActive = checkLoop(skidSfxId, tracker.skidLoopActive, skidActive, true)
	tracker.nitroLoopActive = checkLoop("nitro", tracker.nitroLoopActive, nitroActive, true)
	tracker.bombLoopActive = checkLoop("clock", tracker.bombLoopActive, bombActive, true)

	if not tracker.initialized then
		tracker.initialized = true
		local startId = if isLocalPlayer then countdownSfxId(tracker, curr.racePhase) else nil
		if startId then
			table.insert(oneShots, { id = startId, positional = false, volumeScale = 1.0 })
		end
		tracker.prev = cloneSnapshot(curr)
		return {
			enginePlaybackSpeed = enginePitch,
			engineActive = engineActive,
			engineSfxId = engineSfxId,
			skidSfxId = skidSfxId,
			skidActive = skidActive,
			nitroActive = nitroActive,
			bombActive = bombActive,
			oneShots = oneShots,
			loopTransitions = loopTransitions,
		}
	end

	local prev = tracker.prev

	-- Collision / shield bounce (kart.cpp:L2500-L2525)
	if curr.bounceBackTicks > 0 and prev.bounceBackTicks == 0 then
		if
			curr.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
			or prev.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
		then
			table.insert(oneShots, { id = "boing", positional = true, volumeScale = 1.0 })
		else
			tracker.crashCycle = (tracker.crashCycle % 3) + 1
			local speedDelta = math.abs(prev.speedMps - curr.speedMps)
			local vol = math.clamp(math.sqrt(math.max(0.2, speedDelta) / 20.0), 0.2, 1.0)
			table.insert(oneShots, { id = CRASH_IDS[tracker.crashCycle], positional = true, volumeScale = vol })
		end
	end

	-- Item pickup / nitro pickup (local_player_controller.cpp:L91-L93)
	local pickedUpPowerup = (curr.heldPowerup ~= 0 and prev.heldPowerup == 0)
		or (curr.heldPowerup == prev.heldPowerup and curr.heldPowerupCount > prev.heldPowerupCount)
	local pickedUpNitro = curr.nitroEnergy > prev.nitroEnergy + 0.01

	if isLocalPlayer and (pickedUpPowerup or pickedUpNitro) then
		table.insert(oneShots, { id = "grab_collectable", positional = false, volumeScale = 1.0 })
	end

	if isLocalPlayer and curr.nitroMax > 0 then
		if curr.nitroEnergy >= curr.nitroMax and prev.nitroEnergy < curr.nitroMax then
			table.insert(oneShots, { id = "energy_bar_full", positional = false, volumeScale = 1.0 })
		elseif
			curr.nitroEnergy < prev.nitroMax * 0.25
			and prev.nitroEnergy >= curr.nitroMax * 0.25
			and not curr.nitroActive
		then
			table.insert(oneShots, { id = "energy_bar_unfull", positional = false, volumeScale = 1.0 })
		end
	end

	-- Item use (powerup.cpp:L167-L193, L379)
	local usedPowerup = prev.heldPowerup ~= 0
		and (curr.heldPowerup == 0 or curr.heldPowerupCount < prev.heldPowerupCount)
	if usedPowerup then
		local sfxId = powerupUseSfxId(prev.heldPowerup, curr.attachmentType)
		if sfxId then
			table.insert(oneShots, { id = sfxId, positional = sfxId ~= "swap", volumeScale = 1.0 })
		end
	end

	-- Hit / effect transitions (attachment.cpp:L311,L554; swatter.cpp:L190; kart.cpp:L1176; plunger.cpp:L210)
	if curr.itemEffectType ~= prev.itemEffectType then
		if curr.itemEffectType == ItemEffectState.EFFECT_EXPLOSION then
			table.insert(oneShots, { id = "explosion", positional = true, volumeScale = 1.0 })
		elseif curr.itemEffectType == ItemEffectState.EFFECT_BUBBLEGUM_SLOW then
			table.insert(oneShots, { id = "goo", positional = true, volumeScale = 1.0 })
		end
	end

	-- Swatter swing start (swatter.cpp:L204-L216): the sound is created once per swatter and played as the
	-- animation restarts. Squashing the victim and removing a bomb are silent.
	if
		curr.attachmentType == ItemTuning.ATTACHMENT_SWATTER
		and curr.swatterBombMode ~= true
		and curr.swatterPhase == ItemTuning.SWATTER_PHASE_TO_TARGET
		and (
			prev.attachmentType ~= ItemTuning.ATTACHMENT_SWATTER
			or prev.swatterPhase ~= ItemTuning.SWATTER_PHASE_TO_TARGET
		)
	then
		table.insert(oneShots, {
			id = if curr.kartIdent == "nolok" then "hammer" else "swatter",
			positional = true,
			volumeScale = 1.0,
		})
	end

	if isLocalPlayer and curr.plungerFaceTicks > 0 and prev.plungerFaceTicks == 0 then
		table.insert(oneShots, { id = "plunger", positional = false, volumeScale = 1.0 })
	end

	if
		prev.attachmentType == ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
		and curr.attachmentType ~= ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
		and curr.itemEffectType ~= ItemEffectState.EFFECT_EXPLOSION
	then
		table.insert(oneShots, { id = "bubblegum_explode", positional = true, volumeScale = 1.0 })
	end

	if isLocalPlayer then
		local startId = countdownSfxId(tracker, curr.racePhase)
		if startId then
			table.insert(oneShots, { id = startId, positional = false, volumeScale = 1.0 })
		end
		if
			not tracker.startBoostPlayed
			and curr.startupBoostFired == true
			and prev.startupBoostFired ~= true
			and (curr.startupBoostMps or 0) > 0
		then
			tracker.startBoostPlayed = true
			table.insert(oneShots, { id = "wee", positional = false, volumeScale = 1.0 })
		end
		if
			not tracker.startPenaltyPlayed
			and (curr.startupPenaltyTicks or 0) > 0
			and (prev.startupPenaltyTicks or 0) == 0
		then
			tracker.startPenaltyPlayed = true
			table.insert(oneShots, { id = "bzzt", positional = false, volumeScale = 1.0 })
		end
		-- Zipper pad / item: only the local player hears "wee" (2D), and not while it is still playing
		-- (kart.cpp:L2230-L2236, local_player_controller.cpp:L380-L395, powerup.cpp:L285-L286).
		if curr.zipperTriggered == true and tracker.clockSec >= tracker.weeEndsAtSec then
			tracker.weeEndsAtSec = tracker.clockSec + WEE_DURATION_SEC
			table.insert(oneShots, { id = "wee", positional = false, volumeScale = 1.0 })
		end
	end

	tracker.prev = cloneSnapshot(curr)

	return {
		enginePlaybackSpeed = enginePitch,
		engineActive = engineActive,
		engineSfxId = engineSfxId,
		skidSfxId = skidSfxId,
		skidActive = skidActive,
		nitroActive = nitroActive,
		bombActive = bombActive,
		oneShots = oneShots,
		loopTransitions = loopTransitions,
	}
end

function SfxEvents.createHornTracker(): HornTracker
	return {
		prevFireDown = false,
		clockSec = 0.0,
		cooldownUntilSec = 0.0,
	}
end

function SfxEvents.resetHornTracker(tracker: HornTracker)
	tracker.prevFireDown = false
	tracker.clockSec = 0.0
	tracker.cooldownUntilSec = 0.0
end

-- Ported from src/items/powerup.cpp:L482-L487 and src/karts/kart.cpp:L1645-L1661, L2530-L2539 (STK 1.5 rev 18627).
-- Fires on rising-edge Fire when empty-handed (or during countdown start phase), with non-overlap cooldown.
-- OpenKart-only (docs/divergences.md "Kart horn button"): `honkPressed` skips the held-item and item-suppression
-- gates, which belong to Fire. It never touches the item: the Fire input stays up.
function SfxEvents.stepHorn(tracker: HornTracker, input: HornInput, dt: number): boolean
	tracker.clockSec += math.max(0.0, dt)
	local fireDown = input.fireDown == true
	local fireClicked = fireDown and not tracker.prevFireDown
	tracker.prevFireDown = fireDown

	local honk = input.honkPressed == true
	if not (fireClicked or honk) or input.raceFinished == true then
		return false
	end

	if not honk then
		local inStartPhase = input.racePhase ~= nil and RaceState.isStartPhase(input.racePhase :: any)
		local holdingItem = (input.heldPowerup or 0) > 0 and (input.heldPowerupCount or 0) > 0
		if input.inputSuppressed == true or (holdingItem and not inStartPhase) then
			return false
		end
	end

	if input.isPlaying == true or tracker.clockSec < tracker.cooldownUntilSec then
		return false
	end

	tracker.cooldownUntilSec = tracker.clockSec + SfxEvents.HORN_COOLDOWN_SEC
	return true
end

return SfxEvents
