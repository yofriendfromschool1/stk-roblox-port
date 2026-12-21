--!strict
-- tests/SfxEvents.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local CatalogData = require("../src/shared/menu/CatalogData")
local InputMapper = require("../src/client/InputMapper")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local ItemTuning = require("../src/shared/ItemTuning")
local KartAudioProfile = require("../src/shared/audio/KartAudioProfile")
local MusicCatalog = require("../src/shared/audio/MusicCatalog")
local MusicDirector = require("../src/shared/audio/MusicDirector")
local RaceState = require("../src/shared/sim/RaceState")
local SfxCatalog = require("../src/shared/audio/SfxCatalog")
local SfxEvents = require("../src/shared/audio/SfxEvents")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

local function assertEqual(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)))
	end
end

local function assertNear(actual: number, expected: number, eps: number, label: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.4f +/- %.4f, got %.4f", label, expected, eps, actual))
	end
end

local function makeSnap(overrides: { [string]: any }?): SfxEvents.KartAudioSnapshot
	local s: any = {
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
	if overrides then
		for k, v in overrides do
			s[k] = v
		end
	end
	return s
end

local tests = {}

table.insert(tests, {
	name = "skid and nitro loops start/stop on transitions; nitro stops in the air, the skid keeps playing (kart.cpp:L2636-L2646)",
	fn = function()
		local tr = SfxEvents.createTracker()
		local r0 = SfxEvents.step(tr, makeSnap({}), 1 / 60, true)
		assertEqual(r0.engineActive, true, "engine starts")
		assertEqual(r0.skidActive, false, "skid initially off")
		assertEqual(r0.nitroActive, false, "nitro initially off")

		local r1 =
			SfxEvents.step(tr, makeSnap({ skidState = "SKID_ACCUMULATE_LEFT", nitroActive = true }), 1 / 60, true)
		assertEqual(r1.skidActive, true, "skid active")
		assertEqual(r1.nitroActive, true, "nitro active")
		assertEqual(#r1.loopTransitions, 2, "two loop starts")

		-- Steady state: no duplicate loop transitions
		local r2 =
			SfxEvents.step(tr, makeSnap({ skidState = "SKID_ACCUMULATE_LEFT", nitroActive = true }), 1 / 60, true)
		assertEqual(#r2.loopTransitions, 0, "no duplicate transitions while held")

		-- Grounded -> airborne: both keep playing (STK stops nitro off the ground, kart.cpp:L2268; OpenKart boosts in the air)
		local r3 = SfxEvents.step(
			tr,
			makeSnap({ isOnGround = false, skidState = "SKID_ACCUMULATE_LEFT", nitroActive = true }),
			1 / 60,
			true
		)
		assertEqual(r3.skidActive, true, "skid keeps playing in the air")
		assertEqual(r3.nitroActive, true, "nitro keeps playing in air")
		assertEqual(#r3.loopTransitions, 0, "no loop transition on leaving the ground")
	end,
})

table.insert(tests, {
	name = "one-shot events fire exactly once per transition (pickup, use, collision, effect)",
	fn = function()
		local tr = SfxEvents.createTracker()
		SfxEvents.step(tr, makeSnap({}), 1 / 60, true)

		-- Item pickup
		local rPick = SfxEvents.step(
			tr,
			makeSnap({ heldPowerup = ItemTuning.POWERUP_BUBBLEGUM, heldPowerupCount = 1 }),
			1 / 60,
			true
		)
		assertEqual(#rPick.oneShots, 1, "pickup fires once")
		assertEqual(rPick.oneShots[1].id, "grab_collectable", "pickup sfx")

		-- Same held item next frame: no duplicate
		local rHold = SfxEvents.step(
			tr,
			makeSnap({ heldPowerup = ItemTuning.POWERUP_BUBBLEGUM, heldPowerupCount = 1 }),
			1 / 60,
			true
		)
		assertEqual(#rHold.oneShots, 0, "no duplicate pickup")

		-- Item use -> bubblegum shield inflate
		local rUse = SfxEvents.step(
			tr,
			makeSnap({
				heldPowerup = 0,
				heldPowerupCount = 0,
				attachmentType = ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD,
			}),
			1 / 60,
			true
		)
		assertEqual(#rUse.oneShots, 1, "use fires once")
		assertEqual(rUse.oneShots[1].id, "inflate", "bubblegum shield inflate")

		-- Collision while shielded -> boing
		local rBoing = SfxEvents.step(
			tr,
			makeSnap({
				attachmentType = ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD,
				bounceBackTicks = 10,
			}),
			1 / 60,
			true
		)
		assertEqual(#rBoing.oneShots, 1, "boing fires once")
		assertEqual(rBoing.oneShots[1].id, "boing", "shield collision boing")

		-- Explosion effect
		local rExp = SfxEvents.step(
			tr,
			makeSnap({
				itemEffectType = ItemEffectState.EFFECT_EXPLOSION,
				bounceBackTicks = 0,
			}),
			1 / 60,
			true
		)
		assertEqual(#rExp.oneShots, 1, "explosion fires once")
		assertEqual(rExp.oneShots[1].id, "explosion", "explosion sfx")
	end,
})

table.insert(tests, {
	name = "swatter: silent to arm and to squash, sounds once when the swing starts (hammer for Nolok), silent for bomb removal",
	fn = function()
		local function swing(kartIdent: string)
			local tr = SfxEvents.createTracker()
			SfxEvents.step(
				tr,
				makeSnap({ heldPowerup = ItemTuning.POWERUP_SWATTER, heldPowerupCount = 1, kartIdent = kartIdent }),
				1 / 60,
				true
			)
			-- Arming the swatter: no sound (powerup.cpp:L160-L162).
			local armed = SfxEvents.step(
				tr,
				makeSnap({
					attachmentType = ItemTuning.ATTACHMENT_SWATTER,
					swatterPhase = ItemTuning.SWATTER_PHASE_AIMING,
					kartIdent = kartIdent,
				}),
				1 / 60,
				true
			)
			assertEqual(#armed.oneShots, 0, kartIdent .. ": arming is silent")
			local started = SfxEvents.step(
				tr,
				makeSnap({
					attachmentType = ItemTuning.ATTACHMENT_SWATTER,
					swatterPhase = ItemTuning.SWATTER_PHASE_TO_TARGET,
					kartIdent = kartIdent,
				}),
				1 / 60,
				true
			)
			local again = SfxEvents.step(
				tr,
				makeSnap({
					attachmentType = ItemTuning.ATTACHMENT_SWATTER,
					swatterPhase = ItemTuning.SWATTER_PHASE_TO_TARGET,
					kartIdent = kartIdent,
				}),
				1 / 60,
				true
			)
			assertEqual(#again.oneShots, 0, kartIdent .. ": plays once per swing")
			return started
		end
		local tux = swing("tux")
		assertEqual(#tux.oneShots, 1, "swing start fires once")
		assertEqual(tux.oneShots[1].id, "swatter", "swatter sound")
		assertEqual(tux.oneShots[1].positional, true, "positional at the swatter")
		assertEqual(swing("nolok").oneShots[1].id, "hammer", "Nolok swings a hammer")

		-- The victim's squash has no sound of its own (kart.cpp:L1862-L1882).
		local tr = SfxEvents.createTracker()
		SfxEvents.step(tr, makeSnap({}), 1 / 60, false)
		local squashed = SfxEvents.step(tr, makeSnap({ itemEffectType = ItemEffectState.EFFECT_SQUASH }), 1 / 60, false)
		assertEqual(#squashed.oneShots, 0, "squash is silent")

		-- Bomb removal never plays the swing sound.
		local trBomb = SfxEvents.createTracker()
		SfxEvents.step(trBomb, makeSnap({ attachmentType = ItemTuning.ATTACHMENT_BOMB }), 1 / 60, true)
		local removal = SfxEvents.step(
			trBomb,
			makeSnap({
				attachmentType = ItemTuning.ATTACHMENT_SWATTER,
				swatterBombMode = true,
				swatterPhase = ItemTuning.SWATTER_PHASE_TO_TARGET,
			}),
			1 / 60,
			true
		)
		for _, ev in removal.oneShots do
			assert(ev.id ~= "swatter" and ev.id ~= "hammer", "bomb removal is silent, got " .. ev.id)
		end
	end,
})

table.insert(tests, {
	name = "engine pitch curve increases with speed and decays when airborne",
	fn = function()
		local tr = SfxEvents.createTracker()
		local pIdle = SfxEvents.computeEnginePlaybackSpeed(tr, 0.0, 23.0, true, 1 / 60)
		assertNear(pIdle, 0.6, 1e-4, "idle pitch = 0.6")

		local pHalf = SfxEvents.computeEnginePlaybackSpeed(tr, 11.5, 23.0, true, 1 / 60)
		assertEqual(pHalf > pIdle, true, "half speed pitch > idle")

		local pAir = SfxEvents.computeEnginePlaybackSpeed(tr, 11.5, 23.0, false, 0.5)
		assertEqual(pAir < pHalf, true, "airborne pitch decays")
	end,
})

local DT = 1 / 60

local function oneShotIds(out: SfxEvents.StepOutput): string
	local ids = {}
	for _, ev in out.oneShots do
		table.insert(ids, ev.id)
	end
	return table.concat(ids, ",")
end

local function stepPhase(tr: SfxEvents.AudioTracker, phase: string, extra: { [string]: any }?): string
	local overrides: { [string]: any } = { racePhase = phase }
	if extra then
		for k, v in extra do
			overrides[k] = v
		end
	end
	return oneShotIds(SfxEvents.step(tr, makeSnap(overrides), DT, true))
end

table.insert(tests, {
	name = "countdown sounds fire once on entering Ready, Set and Go",
	fn = function()
		local tr = SfxEvents.createTracker()
		assertEqual(stepPhase(tr, "READY_PHASE"), "pre_start_race", "ready")
		assertEqual(stepPhase(tr, "READY_PHASE"), "", "ready held")
		assertEqual(stepPhase(tr, "SET_PHASE"), "pre_start_race", "set")
		assertEqual(stepPhase(tr, "SET_PHASE"), "", "set held")
		assertEqual(stepPhase(tr, "GO_PHASE"), "start_race", "go")
		assertEqual(stepPhase(tr, "GO_PHASE"), "", "go held")
		assertEqual(stepPhase(tr, "MUSIC_PHASE"), "", "music phase silent")
		assertEqual(stepPhase(tr, "RACE_PHASE"), "", "race phase silent")

		SfxEvents.resetTracker(tr)
		assertEqual(stepPhase(tr, "READY_PHASE"), "pre_start_race", "rematch re-arms countdown")
	end,
})

table.insert(tests, {
	name = "the countdown is silent through the track intro and still beeps on Ready",
	fn = function()
		local tr = SfxEvents.createTracker()
		assertEqual(stepPhase(tr, "TRACK_INTRO_PHASE"), "", "intro first snapshot")
		assertEqual(stepPhase(tr, "TRACK_INTRO_PHASE"), "", "intro held")
		assertEqual(stepPhase(tr, "READY_PHASE"), "pre_start_race", "ready")
		assertEqual(stepPhase(tr, "TRACK_INTRO_PHASE"), "", "intro replayed")
		assertEqual(stepPhase(tr, "READY_PHASE"), "", "ready replayed")
		assertEqual(stepPhase(tr, "SET_PHASE"), "pre_start_race", "set")
	end,
})

table.insert(tests, {
	name = "reconciliation rewinds and rescue never replay countdown sounds",
	fn = function()
		local tr = SfxEvents.createTracker()
		stepPhase(tr, "READY_PHASE")
		stepPhase(tr, "SET_PHASE")
		stepPhase(tr, "GO_PHASE")
		for _, phase in { "SET_PHASE", "GO_PHASE", "READY_PHASE", "SET_PHASE", "GO_PHASE" } do
			assertEqual(stepPhase(tr, phase), "", "replayed " .. phase)
		end
		-- Rescue: the kart stops and leaves the ground while the replay rewinds the phase
		assertEqual(stepPhase(tr, "RACE_PHASE", { speedMps = 0.0, isOnGround = false }), "", "rescue start")
		assertEqual(stepPhase(tr, "GO_PHASE", { speedMps = 0.0 }), "", "rescue replay")
	end,
})

table.insert(tests, {
	name = "late first snapshot fires only the current countdown sound and skipped phases stay silent",
	fn = function()
		local inSet = SfxEvents.createTracker()
		assertEqual(stepPhase(inSet, "SET_PHASE"), "pre_start_race", "first snapshot in set")
		assertEqual(stepPhase(inSet, "READY_PHASE"), "", "no earlier ready afterwards")

		local skipped = SfxEvents.createTracker()
		stepPhase(skipped, "READY_PHASE")
		assertEqual(stepPhase(skipped, "GO_PHASE"), "start_race", "hitch over set")

		local late = SfxEvents.createTracker()
		assertEqual(stepPhase(late, "RACE_PHASE"), "", "late join mid-race")
		assertEqual(stepPhase(late, "GO_PHASE"), "", "no go after late join")

		local remote = SfxEvents.createTracker()
		local out = SfxEvents.step(remote, makeSnap({ racePhase = "GO_PHASE" }), DT, false)
		assertEqual(oneShotIds(out), "", "remote karts never play the countdown")
	end,
})

table.insert(tests, {
	name = "start boost and start penalty sounds play once per race despite replays",
	fn = function()
		local boost = { startupBoostFired = true, startupBoostMps = 6.4 }
		local tr = SfxEvents.createTracker()
		stepPhase(tr, "SET_PHASE")
		assertEqual(stepPhase(tr, "GO_PHASE", boost), "start_race,wee", "go with start boost")
		assertEqual(stepPhase(tr, "GO_PHASE", { startupBoostFired = false }), "", "rewound before boost")
		assertEqual(stepPhase(tr, "GO_PHASE", boost), "", "boost replayed")

		local penalty = SfxEvents.createTracker()
		stepPhase(penalty, "READY_PHASE")
		assertEqual(stepPhase(penalty, "READY_PHASE", { startupPenaltyTicks = 120 }), "bzzt", "penalty")
		stepPhase(penalty, "READY_PHASE", { startupPenaltyTicks = 0 })
		assertEqual(stepPhase(penalty, "READY_PHASE", { startupPenaltyTicks = 120 }), "", "penalty replayed")
	end,
})

table.insert(tests, {
	name = "zipper: local kart plays 2D wee once per boost, deduplicated while it is still playing",
	fn = function()
		local tr = SfxEvents.createTracker()
		local function stepZip(triggered: boolean, isLocal: boolean?, tracker: SfxEvents.AudioTracker?): string
			local out = SfxEvents.step(tracker or tr, makeSnap({ zipperTriggered = triggered }), DT, isLocal ~= false)
			local ids = {}
			for _, e in out.oneShots do
				assertEqual(e.positional, false, "wee is 2D")
				table.insert(ids, e.id)
			end
			return table.concat(ids, ",")
		end
		assertEqual(stepZip(false), "", "no trigger, no sound")
		assertEqual(stepZip(true), "wee", "pad hit plays wee")
		-- Adjacent zipper triangles re-trigger within the sound's 0.435 s length: no machine-gun.
		for _ = 1, 10 do
			assertEqual(stepZip(true), "", "adjacent pad inside the wee window")
		end
		for _ = 1, 30 do
			stepZip(false)
		end
		assertEqual(stepZip(true), "wee", "a later pad plays again once wee has finished")
		assertEqual(stepZip(true), "", "and is deduplicated again")

		local remote = SfxEvents.createTracker()
		assertEqual(stepZip(true, false, remote), "", "remote karts never play the zipper sound")

		SfxEvents.resetTracker(tr)
		stepZip(false) -- the first step after a reset only seeds the previous-state snapshot
		assertEqual(stepZip(true), "wee", "reset (restart) clears the cooldown")
	end,
})

-- Music director ----------------------------------------------------------------------------

type Rig = {
	director: MusicDirector.Director,
	input: MusicDirector.Input,
}

local function makeRig(lookup: ((id: string?) -> MusicCatalog.MusicEntry?)?): Rig
	return {
		director = MusicDirector.create(lookup),
		input = {
			sessionPhase = "MENU",
			raceSessionId = 0,
			trackMusicId = "egypt",
			race = nil,
			sfxEnabled = true,
			musicEnabled = true,
			fanfarePlaying = false,
			finishSfxPlaying = false,
			dt = DT,
		},
	}
end

local function run(rig: Rig): MusicDirector.Output
	local out = MusicDirector.step(rig.director, rig.input)
	-- At most one music track, except while crossfading to the fast stream
	if out.normalId ~= nil and out.fastId ~= nil then
		assertEqual(out.state, "RACE", "two streams only in a race crossfade")
	end
	return out
end

local function startRace(rig: Rig, totalLaps: number?)
	rig.input.sessionPhase = "RACING"
	rig.input.raceSessionId += 1
	rig.input.race = {
		racePhase = "READY_PHASE",
		leaderLap = -1,
		totalLaps = totalLaps or 3,
		localRanks = { 1 },
		numKarts = 8,
	}
end

local function atPhase(rig: Rig, phase: string, leaderLap: number?): MusicDirector.Output
	local race = rig.input.race :: MusicDirector.RaceInput
	race.racePhase = phase
	if leaderLap then
		race.leaderLap = leaderLap
	end
	return run(rig)
end

table.insert(tests, {
	name = "music: menu theme, silence through the countdown, track music one second after Go",
	fn = function()
		local rig = makeRig()
		local menu = run(rig)
		assertEqual(menu.normalId, "menutheme", "menu music")
		assertEqual(menu.normalVolume, 1.0, "menu gain")
		rig.input.sessionPhase = "LOBBY"
		assertEqual(run(rig).normalId, "menutheme", "lobby keeps menu music")

		-- Hydrating: racing, but no race state yet
		rig.input.sessionPhase = "RACING"
		rig.input.raceSessionId = 1
		local loading = run(rig)
		assertEqual(loading.state, "RACE_WAIT", "loading state")
		assertEqual(loading.normalId, nil, "menu music stops on entering the race")

		startRace(rig)
		for _, phase in { "READY_PHASE", "SET_PHASE", "GO_PHASE" } do
			assertEqual(atPhase(rig, phase).normalId, nil, "silent in " .. phase)
		end
		assertEqual(RaceState.MUSIC_START_TICK - RaceState.GO_TICK, 120, "music starts 1.0 s after Go")
		assertEqual(RaceState.phaseAtTick(RaceState.MUSIC_START_TICK - 1), "GO_PHASE", "still Go")
		assertEqual(RaceState.phaseAtTick(RaceState.MUSIC_START_TICK), "MUSIC_PHASE", "music phase")
		local music = atPhase(rig, "MUSIC_PHASE")
		assertEqual(music.state, "RACE", "race state")
		assertEqual(music.normalId, "egypt", "track music")
		assertEqual(music.normalVolume, 1.0, "track gain")
		assertEqual(atPhase(rig, "GO_PHASE").normalId, "egypt", "a phase rewind keeps the music")
		assertEqual(atPhase(rig, "RACE_PHASE").normalId, "egypt", "race phase")
	end,
})

table.insert(tests, {
	name = "music: tracks declare their music and the arena is silent",
	fn = function()
		assertEqual(TrackRegistry.get("sandtrack").musicId, "egypt", "sandtrack music")
		assertEqual(TrackRegistry.getOriented("sandtrack", true).musicId, "egypt", "reverse keeps music")
		for _, id in { "sandtrack", "openkart_arena" } do
			local musicId = TrackRegistry.get(id).musicId
			if musicId then
				assertEqual(MusicCatalog.get(musicId) ~= nil, true, id .. " music exists in the catalog")
			end
		end
		for id, entry in MusicCatalog.ENTRIES do
			assertEqual(entry.id, id, "catalog key")
			assertEqual(string.match(entry.assetId, "^rbxassetid://%d+$") ~= nil, true, id .. " asset id")
		end
		for _, id in { "pre_start_race", "start_race", "last_lap_fanfare", "race_finish", "race_finish_victory" } do
			assertEqual(SfxCatalog.get(id) ~= nil, true, id .. " in sfx catalog")
		end

		local rig = makeRig()
		rig.input.trackMusicId = TrackRegistry.get("openkart_arena").musicId
		run(rig)
		startRace(rig)
		assertEqual(atPhase(rig, "RACE_PHASE").normalId, nil, "arena silent")
	end,
})

table.insert(tests, {
	name = "music: final lap fanfare once per race ducks the music until it ends",
	fn = function()
		local rig = makeRig()
		run(rig)
		startRace(rig, 3)
		atPhase(rig, "RACE_PHASE", 1)
		assertEqual(rig.director.finalLapSeen, false, "not the final lap yet")

		local first = atPhase(rig, "RACE_PHASE", 2)
		assertEqual(first.playSfx, "last_lap_fanfare", "fanfare on the leader's final lap")
		assertEqual(first.normalVolume, 0.5, "ducked")
		rig.input.fanfarePlaying = true
		for _ = 1, 30 do
			local out = atPhase(rig, "RACE_PHASE", 2)
			assertEqual(out.playSfx, nil, "fanfare not repeated")
			assertEqual(out.normalVolume, 0.5, "ducked while the fanfare plays")
		end
		rig.input.fanfarePlaying = false
		local restored = atPhase(rig, "RACE_PHASE", 2)
		assertEqual(restored.normalVolume, 1.0, "volume restored")
		-- egypt.music has no fast track: no switch and no speed-up
		assertEqual(restored.normalId, "egypt", "same stream")
		assertEqual(restored.fastId, nil, "no fast stream")
		-- A rewind, a second kart and the finish line fire nothing
		assertEqual(atPhase(rig, "RACE_PHASE", 1).playSfx, nil, "rewind")
		assertEqual(atPhase(rig, "RACE_PHASE", 2).playSfx, nil, "second kart")
		assertEqual(atPhase(rig, "RACE_PHASE", 3).playSfx, nil, "leader finishes")

		-- One-lap races have no fanfare
		local single = makeRig()
		run(single)
		startRace(single, 1)
		atPhase(single, "MUSIC_PHASE")
		local lap = atPhase(single, "RACE_PHASE", 0)
		assertEqual(lap.playSfx, nil, "single lap: no fanfare")
		assertEqual(lap.normalVolume, 1.0, "single lap: no duck")
	end,
})

table.insert(tests, {
	name = "music: sound effects off means no fanfare or duck, and a stuck fanfare cannot hold the duck",
	fn = function()
		local rig = makeRig()
		run(rig)
		startRace(rig, 2)
		atPhase(rig, "RACE_PHASE")
		rig.input.sfxEnabled = false
		local out = atPhase(rig, "RACE_PHASE", 1)
		assertEqual(out.playSfx, nil, "no fanfare")
		assertEqual(out.normalVolume, 1.0, "no duck")
		rig.input.sfxEnabled = true
		assertEqual(atPhase(rig, "RACE_PHASE", 1).playSfx, nil, "not replayed once sfx return")

		local stuck = makeRig()
		run(stuck)
		startRace(stuck, 2)
		atPhase(stuck, "RACE_PHASE")
		atPhase(stuck, "RACE_PHASE", 1)
		stuck.input.fanfarePlaying = true
		stuck.input.dt = MusicDirector.SFX_WAIT_CAP_SEC
		assertEqual(atPhase(stuck, "RACE_PHASE").normalVolume, 1.0, "duck released at the cap")
	end,
})

table.insert(tests, {
	name = "music: a track with fast music crossfades over 1.5 s after the fanfare starts",
	fn = function()
		local function synthetic(id: string, fastId: string?): MusicCatalog.MusicEntry
			return {
				id = id,
				assetId = "rbxassetid://1",
				title = id,
				composer = "test",
				gain = 0.8,
				enableFast = fastId ~= nil,
				fastId = fastId,
				loopStart = if fastId then 4.0 else 0.0,
				loopEnd = -1.0,
				fastLoopStart = if fastId then 5.0 else 0.0,
				fastLoopEnd = if fastId then 30.0 else -1.0,
			}
		end
		local entries: { [string]: MusicCatalog.MusicEntry } = {
			menutheme = synthetic("menutheme"),
			slow = synthetic("slow", "slow_fast"),
			slow_fast = synthetic("slow_fast"),
		}
		local rig = makeRig(function(id: string?): MusicCatalog.MusicEntry?
			return if id then entries[id] else nil
		end)
		rig.input.trackMusicId = "slow"
		run(rig)
		startRace(rig, 2)
		atPhase(rig, "RACE_PHASE")
		rig.input.fanfarePlaying = true
		local start = atPhase(rig, "RACE_PHASE", 1)
		assertEqual(start.normalLoopStart, 4.0, "loop-start of the playing track")
		assertEqual(start.fastLoopStart, 5.0, "fast-loop-start for the fast stream")
		assertEqual(start.fastLoopEnd, 30.0, "fast-loop-end for the fast stream")
		assertNear(start.normalVolume, 0.4, 1e-6, "ducked gain at fade start")
		assertEqual(start.fastId, "slow_fast", "fast stream starts")
		assertNear(start.fastVolume, 0.0, 1e-6, "fast starts silent")

		rig.input.dt = 0.75
		local mid = atPhase(rig, "RACE_PHASE")
		assertNear(mid.normalVolume, 0.2, 1e-6, "halfway normal")
		assertNear(mid.fastVolume, 0.2, 1e-6, "halfway fast")
		local done = atPhase(rig, "RACE_PHASE")
		assertEqual(done.normalId, nil, "normal stream stopped")
		assertNear(done.fastVolume, 0.4, 1e-6, "fast at ducked gain")
		rig.input.fanfarePlaying = false
		assertNear(atPhase(rig, "RACE_PHASE").fastVolume, 0.8, 1e-6, "fast at full gain")
	end,
})

local function beginAtIntro(rig: Rig)
	startRace(rig);
	(rig.input.race :: MusicDirector.RaceInput).racePhase = "TRACK_INTRO_PHASE"
end

table.insert(tests, {
	name = "track intro: plays once on entering the intro, never on repeats or rewinds",
	fn = function()
		assertEqual(SfxCatalog.get(MusicDirector.TRACK_INTRO_SFX_ID) ~= nil, true, "intro in sfx catalog")
		local rig = makeRig()
		assertEqual(run(rig).playSfx, nil, "menu is silent")
		beginAtIntro(rig)
		local first = run(rig)
		assertEqual(first.playSfx, "track_intro", "intro sound")
		assertEqual(first.normalId, nil, "no music in the intro")
		for _ = 1, 5 do
			assertEqual(atPhase(rig, "TRACK_INTRO_PHASE").playSfx, nil, "once")
		end
		assertEqual(atPhase(rig, "READY_PHASE").playSfx, nil, "ready")
		assertEqual(atPhase(rig, "TRACK_INTRO_PHASE").playSfx, nil, "prediction rewind")
		assertEqual(atPhase(rig, "GO_PHASE").playSfx, nil, "go")
		assertEqual(atPhase(rig, "RACE_PHASE").playSfx, nil, "race")
		assertEqual(atPhase(rig, "TRACK_INTRO_PHASE").playSfx, nil, "late rewind")
	end,
})

table.insert(tests, {
	name = "track intro: silent with music off and for a player joining after it",
	fn = function()
		local off = makeRig()
		off.input.musicEnabled = false
		run(off)
		beginAtIntro(off)
		assertEqual(run(off).playSfx, nil, "music off")
		off.input.musicEnabled = true
		assertEqual(atPhase(off, "TRACK_INTRO_PHASE").playSfx, nil, "turning music on mid-intro does not replay")

		local late = makeRig()
		run(late)
		startRace(late) -- first seen at Ready
		assertEqual(run(late).playSfx, nil, "late join")
		assertEqual(atPhase(late, "TRACK_INTRO_PHASE").playSfx, nil, "late join rewind")

		local hydrating = makeRig()
		hydrating.input.sessionPhase = "RACING"
		hydrating.input.raceSessionId = 1
		assertEqual(run(hydrating).playSfx, nil, "no race state yet")
		hydrating.input.race = {
			racePhase = "TRACK_INTRO_PHASE",
			leaderLap = -1,
			totalLaps = 3,
			localRanks = { 1 },
			numKarts = 8,
		}
		assertEqual(run(hydrating).playSfx, "track_intro", "plays when the race state arrives")
	end,
})

table.insert(tests, {
	name = "track intro: rematch and menu return cut it off and re-arm it",
	fn = function()
		local rig = makeRig()
		assertEqual(run(rig).stopSfx, nil, "idle menu stops nothing")
		beginAtIntro(rig)
		assertEqual(run(rig).playSfx, "track_intro", "first race")
		assertEqual(run(rig).stopSfx, nil, "intro keeps playing")

		-- Rematch during the intro
		beginAtIntro(rig)
		local rematch = run(rig)
		assertEqual(rematch.stopSfx, "track_intro", "old intro stopped")
		assertEqual(rematch.playSfx, "track_intro", "new intro")

		-- Back to the menu during the intro
		rig.input.sessionPhase = "MENU"
		rig.input.race = nil
		local menu = run(rig)
		assertEqual(menu.stopSfx, "track_intro", "menu stops the intro")
		assertEqual(menu.playSfx, nil, "menu plays nothing")
		assertEqual(run(rig).stopSfx, nil, "stop is edge triggered")

		beginAtIntro(rig)
		assertEqual(run(rig).playSfx, "track_intro", "third race")
		rig.input.sessionPhase = "LOBBY"
		rig.input.race = nil
		assertEqual(run(rig).stopSfx, "track_intro", "lobby stops the intro")
	end,
})

table.insert(tests, {
	name = "music: results stop the track, play the finish sound, then the matching theme",
	fn = function()
		local cases = {
			{ ranks = { 1 }, sfx = "race_finish_victory", music = "race_win_theme" },
			{ ranks = { 3 }, sfx = "race_finish_victory", music = "race_summary" },
			{ ranks = { 4 }, sfx = "race_finish_victory", music = "race_summary" },
			{ ranks = { 5 }, sfx = "race_finish", music = "lose_theme" },
			{ ranks = { 1, 8 }, sfx = "race_finish", music = "lose_theme" },
			{ ranks = { 2, 1 }, sfx = "race_finish_victory", music = "race_win_theme" },
		}
		for _, case in cases do
			local rig = makeRig()
			run(rig)
			startRace(rig)
			local race = rig.input.race :: MusicDirector.RaceInput
			race.localRanks = case.ranks
			atPhase(rig, "RACE_PHASE")
			assertEqual(atPhase(rig, "DELAY_FINISH_PHASE").normalId, "egypt", "track plays through delay finish")
			local results = atPhase(rig, "RESULT_DISPLAY_PHASE")
			assertEqual(results.normalId, nil, "track stops")
			assertEqual(results.playSfx, case.sfx, "finish sound")
			rig.input.finishSfxPlaying = true
			local waiting = atPhase(rig, "RESULT_DISPLAY_PHASE")
			assertEqual(waiting.normalId, nil, "silent under the finish sound")
			assertEqual(waiting.playSfx, nil, "finish sound once")
			rig.input.finishSfxPlaying = false
			assertEqual(atPhase(rig, "RESULT_DISPLAY_PHASE").normalId, case.music, "results theme")
			assertEqual(atPhase(rig, "RACE_PHASE").normalId, case.music, "results latched")
			assertEqual(atPhase(rig, "RESULT_DISPLAY_PHASE").playSfx, nil, "no replay")
		end

		local quiet = makeRig()
		run(quiet)
		startRace(quiet)
		quiet.input.sfxEnabled = false
		atPhase(quiet, "RACE_PHASE")
		local out = atPhase(quiet, "RESULT_DISPLAY_PHASE")
		assertEqual(out.playSfx, nil, "no finish sound with sfx off")
		assertEqual(out.normalId, "race_win_theme", "theme starts at once")
	end,
})

table.insert(tests, {
	name = "music: return to menu and rematch reset every race latch",
	fn = function()
		local rig = makeRig()
		run(rig)
		for round = 1, 2 do
			startRace(rig, 2)
			assertEqual(atPhase(rig, "READY_PHASE").normalId, nil, "countdown silent " .. round)
			assertEqual(atPhase(rig, "RACE_PHASE").normalId, "egypt", "track " .. round)
			assertEqual(atPhase(rig, "RACE_PHASE", 1).playSfx, "last_lap_fanfare", "fanfare " .. round)
			assertEqual(atPhase(rig, "RESULT_DISPLAY_PHASE").playSfx, "race_finish_victory", "finish " .. round)
			atPhase(rig, "RESULT_DISPLAY_PHASE")
			rig.input.sessionPhase = "MENU"
			rig.input.race = nil
			assertEqual(run(rig).normalId, "menutheme", "back to menu " .. round)
		end

		-- Rematch from the results screen without visiting the menu
		startRace(rig, 2)
		atPhase(rig, "RACE_PHASE")
		atPhase(rig, "RESULT_DISPLAY_PHASE")
		atPhase(rig, "RESULT_DISPLAY_PHASE")
		startRace(rig, 2)
		local rematch = atPhase(rig, "READY_PHASE")
		assertEqual(rematch.state, "RACE_WAIT", "rematch waits")
		assertEqual(rematch.normalId, nil, "results theme stops")
		assertEqual(atPhase(rig, "RACE_PHASE").normalId, "egypt", "rematch track")
	end,
})

table.insert(tests, {
	name = "music: volume follows the music slider and mute, clamped to 0..1",
	fn = function()
		assertEqual(MusicDirector.groupVolume(false, 0.85), 0.85, "slider")
		assertEqual(MusicDirector.groupVolume(true, 0.85), 0.0, "muted")
		assertEqual(MusicDirector.groupVolume(false, 4.0), 1.0, "clamp high")
		assertEqual(MusicDirector.groupVolume(false, -1.0), 0.0, "clamp low")
		assertEqual(MusicDirector.isSfxEnabled(false, 0.85, 0.85), true, "sfx on")
		assertEqual(MusicDirector.isSfxEnabled(true, 0.85, 0.85), false, "muted")
		assertEqual(MusicDirector.isSfxEnabled(false, 0.0, 0.85), false, "sfx slider zero")
		assertEqual(MusicDirector.isSfxEnabled(false, 0.85, 0.0), false, "ui slider zero")
	end,
})

table.insert(tests, {
	name = "horn: empty-item Fire triggers horn on PC, Gamepad, and Mobile Touch with non-overlap cooldown",
	fn = function()
		local hornEntry = SfxCatalog.get("horn")
		assertEqual(hornEntry ~= nil, true, "horn catalog entry exists")
		assertEqual((hornEntry :: any).assetId, "rbxassetid://89955934166508", "horn assetId")
		assertEqual((hornEntry :: any).positional, true, "horn positional")
		assertEqual((hornEntry :: any).volume >= 0.9, true, "horn volume audible")

		local pcDefault = InputMapper.fromKeyboard({ Space = true }, false, false)
		local pcCustom = InputMapper.fromKeyboard({ F = true }, false, false, {
			accelerate = "W",
			brake = "S",
			steerLeft = "A",
			steerRight = "D",
			drift = "Space",
			fire = "F",
			nitro = "LeftShift",
			lookBack = "B",
			rescue = "R",
		})
		local gpDefault = InputMapper.fromGamepad(
			{ thumbstick1X = 0, triggerR2 = 0, triggerL2 = 0 },
			{ ButtonB = true },
			false
		)
		local gpCustom = InputMapper.fromGamepad(
			{ thumbstick1X = 0, triggerR2 = 0, triggerL2 = 0 },
			{ ButtonA = true },
			false,
			{
				accelerate = "ButtonR2",
				brake = "ButtonL2",
				drift = "ButtonR1",
				fire = "ButtonA",
				nitro = "ButtonB",
				lookBack = "ButtonX",
				rescue = "ButtonY",
			}
		)
		local mobileTouch = InputMapper.fromTouch({
			wheelAxisX = 0,
			wheelAxisY = 0,
			wheelActive = false,
			accel = false,
			brake = false,
			drift = false,
			nitro = false,
			fire = true,
			lookBack = false,
		}, false)

		local inputs = {
			{ name = "pcDefault", mapped = pcDefault },
			{ name = "pcCustom", mapped = pcCustom },
			{ name = "gpDefault", mapped = gpDefault },
			{ name = "gpCustom", mapped = gpCustom },
			{ name = "mobileTouch", mapped = mobileTouch },
		}
		for _, case in inputs do
			local tr = SfxEvents.createHornTracker()
			assertEqual(case.mapped.kartInput.fire, true, case.name .. " fire=true")
			local fired = SfxEvents.stepHorn(tr, {
				fireDown = case.mapped.kartInput.fire == true,
				heldPowerup = 0,
				heldPowerupCount = 0,
				racePhase = "RACE_PHASE",
			}, 1 / 60)
			assertEqual(fired, true, case.name .. " triggers horn when item==nil")

			-- Holding Fire does not re-trigger
			local held = SfxEvents.stepHorn(tr, {
				fireDown = true,
				heldPowerup = 0,
				heldPowerupCount = 0,
				racePhase = "RACE_PHASE",
			}, 1 / 60)
			assertEqual(held, false, case.name .. " held does not re-trigger")
		end

		-- Non-overlap cooldown & isPlaying guard
		local tr = SfxEvents.createHornTracker()
		assertEqual(SfxEvents.stepHorn(tr, { fireDown = true, racePhase = "RACE_PHASE" }, 1 / 60), true, "first honk")
		SfxEvents.stepHorn(tr, { fireDown = false, racePhase = "RACE_PHASE" }, 1 / 60)
		assertEqual(
			SfxEvents.stepHorn(tr, { fireDown = true, racePhase = "RACE_PHASE" }, 0.10),
			false,
			"blocked during cooldown"
		)
		SfxEvents.stepHorn(tr, { fireDown = false, racePhase = "RACE_PHASE" }, 0.60)
		assertEqual(
			SfxEvents.stepHorn(tr, { fireDown = true, racePhase = "RACE_PHASE", isPlaying = true }, 1 / 60),
			false,
			"blocked while sound isPlaying"
		)
		SfxEvents.stepHorn(tr, { fireDown = false, racePhase = "RACE_PHASE" }, 1 / 60)
		assertEqual(
			SfxEvents.stepHorn(tr, { fireDown = true, racePhase = "RACE_PHASE", isPlaying = false }, 1 / 60),
			true,
			"fires again after cooldown and playback finish"
		)

		-- Held item during RACE_PHASE fires item instead of honking; start phase still honks
		SfxEvents.resetHornTracker(tr)
		assertEqual(
			SfxEvents.stepHorn(tr, {
				fireDown = true,
				heldPowerup = ItemTuning.POWERUP_CAKE,
				heldPowerupCount = 1,
				racePhase = "RACE_PHASE",
			}, 1 / 60),
			false,
			"held item in race does not honk"
		)
		SfxEvents.resetHornTracker(tr)
		assertEqual(
			SfxEvents.stepHorn(tr, {
				fireDown = true,
				heldPowerup = ItemTuning.POWERUP_CAKE,
				heldPowerupCount = 1,
				racePhase = "READY_PHASE",
			}, 1 / 60),
			true,
			"start phase honks even if holding item"
		)

		-- Suppressed / finished race never honks
		SfxEvents.resetHornTracker(tr)
		assertEqual(
			SfxEvents.stepHorn(tr, { fireDown = true, racePhase = "RACE_PHASE", inputSuppressed = true }, 1 / 60),
			false,
			"suppressed does not honk"
		)
		SfxEvents.resetHornTracker(tr)
		assertEqual(
			SfxEvents.stepHorn(tr, { fireDown = true, racePhase = "RACE_PHASE", raceFinished = true }, 1 / 60),
			false,
			"finished race does not honk"
		)
	end,
})

table.insert(tests, {
	name = "a kart with no engine loop emits no engine transition or sound but keeps its skid sound",
	fn = function()
		local tr = SfxEvents.createTracker()
		local snap = makeSnap({ engineEnabled = false, engineSfxId = "engine_large" })
		local r0 = SfxEvents.step(tr, snap, 1 / 60, true)
		assertEqual(r0.engineActive, false, "no engine loop")
		for _, tr0 in r0.loopTransitions do
			assert(string.sub(tr0.id, 1, 6) ~= "engine", "no engine transition: " .. tr0.id)
		end
		local r1 = SfxEvents.step(
			tr,
			makeSnap({ engineEnabled = false, speedMps = 20.0, skidState = "SKID_ACCUMULATE_LEFT" }),
			1 / 60,
			true
		)
		assertEqual(r1.engineActive, false, "still no engine at speed")
		assertEqual(r1.skidActive, true, "skid loop still plays")
		assertEqual(r1.skidSfxId, "skid", "shared skid sound")
		assertEqual(#r1.loopTransitions, 1, "only the skid loop starts")
		assertEqual(r1.loopTransitions[1].id, "skid", "skid transition id")
		-- a normal car kart (the old callers pass nothing) still starts engine_large
		local car = SfxEvents.step(SfxEvents.createTracker(), makeSnap({}), 1 / 60, true)
		assertEqual(car.engineActive, true, "car kart engine on")
		assertEqual(car.engineSfxId, "engine_large", "car kart default engine sound")
		local small =
			SfxEvents.step(SfxEvents.createTracker(), makeSnap({ engineSfxId = "engine_small" }), 1 / 60, true)
		assertEqual(small.engineSfxId, "engine_small", "small engine id passes through")
		assertEqual(small.loopTransitions[1].id, "engine_small", "engine_small loop transition")
	end,
})

table.insert(tests, {
	name = "kart audio profiles follow each official kart.xml (Pepper small engine and own skid, none = silent)",
	fn = function()
		local expectSmall =
			{ adiumy = true, gavroche = true, hexley = true, kiki = true, sara_the_racer = true, wilber = true }
		for _, kart in CatalogData.karts do
			local profile = KartAudioProfile.forKart(kart.id)
			assertEqual(profile.engineEnabled, true, kart.id .. " has an engine")
			local want = if expectSmall[kart.id] then "engine_small" else "engine_large"
			assertEqual(profile.engineSfxId, want, kart.id .. " engine sound")
			assertEqual(
				kart.engineSound,
				if expectSmall[kart.id] then "small" else "large",
				kart.id .. " catalog engineSound"
			)
		end
		-- Pepper (sara_the_racer): kart.xml <skid name="skid.ogg"/> resolves to her own uploaded loop, never the shared one.
		local pepper = KartAudioProfile.forKart("sara_the_racer")
		local pepperEntry: any = nil
		for _, kart in CatalogData.karts do
			if kart.id == "sara_the_racer" then
				pepperEntry = kart
			end
		end
		assertEqual(pepperEntry.skidSound, "skid.ogg", "Pepper keeps its own skid file name")
		assertEqual(pepper.skidSfxId, "skid_sara_the_racer", "Pepper plays her own skid loop")
		local own = SfxCatalog.get("skid_sara_the_racer")
		local shared = SfxCatalog.get("skid")
		assertEqual(own ~= nil and own.assetId ~= "", true, "Pepper's skid asset id is set")
		assertEqual(own ~= nil and shared ~= nil and own.assetId ~= shared.assetId, true, "not the shared tire screech")
		-- Any kart with a custom <skid> and a registered asset resolves the same way; "default" and "" stay shared.
		assertEqual(
			KartAudioProfile.resolve("sara_the_racer", "small", "skid.ogg").skidSfxId,
			"skid_sara_the_racer",
			"custom"
		)
		assertEqual(KartAudioProfile.resolve("tux", "large", "").skidSfxId, "skid", "no skid node")
		assertEqual(KartAudioProfile.resolve("nokartentry", "large", "x.ogg").skidSfxId, "skid", "unregistered custom")
		-- unknown (add-on) karts and explicit none
		assertEqual(KartAudioProfile.forKart("addon_something").engineSfxId, "engine_large", "add-on default")
		assertEqual(KartAudioProfile.forKart(nil).engineEnabled, true, "nil kart")
		local silent = KartAudioProfile.resolve("glider", "none", "")
		assertEqual(silent.engineEnabled, false, "none disables the engine")
		assertEqual(silent.skidSfxId, "skid", "silent kart still skids")
		assertEqual(KartAudioProfile.resolve("x", "small", "default").skidSfxId, "skid", "default skid")
	end,
})

return tests
