--!strict
-- tests/support/CtfSim.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Headless Capture the Flag match with AI karts only: the server's arena loop (AI input, items, projectiles, kart
-- contacts, rescues, hits and flag rules) on a NavWorld. Deterministic.

local ArenaData = require("../../src/shared/track/ArenaData")
local ArenaSession = require("../../src/shared/race/modes/ArenaSession")
local ChunkWorld = require("./ChunkWorld")
local Flyable = require("../../src/shared/sim/Flyable")
local ItemEffectState = require("../../src/shared/sim/ItemEffectState")
local ItemTuning = require("../../src/shared/ItemTuning")
local ItemWorld = require("../../src/shared/items/ItemWorld")
local KartSolver = require("../../src/shared/sim/KartSolver")
local KartTuning = require("../../src/shared/KartTuning")
local NavWorld = require("./NavWorld")
local PowerupManager = require("../../src/shared/items/PowerupManager")
local RaceState = require("../../src/shared/sim/RaceState")
local SurfaceMaterials = require("../../src/shared/track/SurfaceMaterials")
local TeamAssign = require("../../src/shared/race/modes/TeamAssign")
local TrackCollisionRegistry = require("../../src/server/trackdata/TrackCollisionRegistry")
local Units = require("../../src/shared/Units")

local DT = 1 / 120

export type Metrics = {
	seconds: number,
	captures: number,
	pickups: number,
	returns: number,
	drops: number,
	timeouts: number,
	rescues: number, -- the AI gave up: off the navmesh or no progress
	unstucks: number, -- checkIfStuck braking / reversing episodes
	stillSeconds: number, -- kart-seconds under 1 m/s with nothing holding it
	wallSeconds: number, -- kart-seconds touching a wall
	meanSpeed: number,
	firstPickup: number?,
	firstCapture: number?,
	hits: number, -- kart hits scored by items
}

export type Api = {
	sess: ArenaSession.Session,
	states: { [string]: KartSolver.KartState },
	teams: { [string]: number },
	ids: { string },
	world: KartSolver.WorldQuery,
}

export type Options = {
	chunks: { any }?, -- collision for an add-on arena (by default its navmesh stands in as floor and walls)
	setup: ((api: Api) -> ())?, -- once, on the first tick of the race
	observe: ((api: Api, seconds: number, events: { ArenaSession.Event }) -> boolean)?, -- true ends the run
	perTeam: number?,
	captureLimit: number?,
	seed: number?,
	raceType: string?, -- default CAPTURE_THE_FLAG; FREE_FOR_ALL runs the Battle AI alone
}

local CtfSim = {}

function CtfSim.run(trackId: string, difficulty: string, seconds: number, opts: Options?): Metrics
	local options: Options = opts or {}
	local arena = ArenaData.get(trackId) :: ArenaData.SimArena
	assert(arena ~= nil, "no arena " .. trackId)
	local mesh = (arena.aiNavmesh or arena.navmesh) :: ArenaData.SimNavmesh
	-- a built-in arena has its real collision in the repo; an add-on's lives in its published model, so its navmesh stands in
	local chunks: { any }? = options.chunks or TrackCollisionRegistry.load(trackId)
	local raceType = options.raceType or "CAPTURE_THE_FLAG"
	local materialsBefore = SurfaceMaterials.getActiveTrackId()
	SurfaceMaterials.setActive(trackId) -- per-track materials (boosters, resets), as the server does per match
	local world: KartSolver.WorldQuery = if chunks ~= nil then ChunkWorld.new(chunks, raceType) else NavWorld.new(mesh)
	local perTeam = options.perTeam or 3
	local ids: { string } = {}
	for i = 1, perTeam * 2 do
		ids[i] = "ai_" .. i
	end
	local teams: { [string]: number }, slots: { [string]: number } = {}, {}
	for _, e in TeamAssign.build(ids, perTeam, {}) do
		teams[e.id] = e.team
		slots[e.id] = e.slot
	end
	local sess = ArenaSession.new({
		arena = arena,
		raceType = raceType,
		difficulty = difficulty,
		ids = ids,
		humans = {},
		teams = if raceType == "CAPTURE_THE_FLAG" then teams else {},
		slots = if raceType == "CAPTURE_THE_FLAG" then slots else {},
		config = { captureLimit = options.captureLimit or 99 },
		seed = 12345 + (options.seed or 0),
		worldQuery = world,
	})
	local rawItems: { any } = {}
	local s = Units.STUDS_PER_METER
	for _, it in arena.items do
		if not it.ctfOnly then
			-- dropped onto this world's floor, as the real items are onto the real one: some upstream navmeshes run
			-- well under the drivable surface
			local hit = world.raycast({ x = it.pos.x, y = it.pos.y + 0.5, z = it.pos.z }, { x = 0, y = -1, z = 0 }, 4)
			local y = if hit ~= nil then hit.point.y + 0.25 else it.pos.y
			table.insert(rawItems, {
				itemType = it.itemType,
				pos = { it.pos.x * s, y * s, -it.pos.z * s },
			})
		end
	end
	local itemWorld = ItemWorld.forMatch({ trackId = trackId, items = rawItems }, raceType, world)
	for _, it in itemWorld.items do
		local hit = world.raycast({ x = it.pos.x, y = it.pos.y + 0.5, z = it.pos.z }, { x = 0, y = -1, z = 0 }, 4)
		if hit ~= nil then
			it.pos = { x = it.pos.x, y = hit.point.y + 0.25, z = it.pos.z }
		end
	end
	local flyableWorld = Flyable.createWorld()
	local powerupMgr = PowerupManager.new(raceType, #ids, ItemTuning.IMPLEMENTED_POWERUPS, difficulty)
	local states: { [string]: KartSolver.KartState } = {}
	local kartIds: { [string]: number } = {}
	local sidOfKart: { [number]: string } = {}
	for i, sid in ids do
		local pos, yaw = ArenaSession.startPose(sess, sid)
		local prof = KartTuning.buildProfileForKart("tux", difficulty)
		local st = KartSolver.createState(prof, pos, yaw, 10007 + i * 7919 + (options.seed or 0) * 131)
		ArenaSession.placeKart(st, pos, yaw, world)
		st.team = if raceType == "CAPTURE_THE_FLAG" then teams[sid] else nil
		states[sid] = st
		kartIds[sid] = -100 - i
		sidOfKart[-100 - i] = sid
		ArenaSession.addAi(sess, sid)
	end

	local clock = RaceState.create(0)
	local ctx: ArenaSession.Context = {
		getState = function(sid: string): KartSolver.KartState?
			return states[sid]
		end,
		query = world,
		dt = DT,
		active = false,
		itemWorld = itemWorld,
		trackObjectWorld = nil,
	}
	local m: Metrics = {
		seconds = 0,
		captures = 0,
		pickups = 0,
		returns = 0,
		drops = 0,
		timeouts = 0,
		rescues = 0,
		unstucks = 0,
		stillSeconds = 0,
		wallSeconds = 0,
		meanSpeed = 0,
		firstPickup = nil,
		firstCapture = nil,
		hits = 0,
	}
	local ticks = 0
	local speedSum, speedSamples = 0.0, 0
	local stillTicks, wallTicks = 0, 0
	local prevEffect: { [string]: number } = {}
	local hitter: { [string]: string } = {}
	local wasStuck: { [string]: boolean } = {}
	local rollCounter = 0

	local api: Api = { sess = sess, states = states, teams = teams, ids = ids, world = world }
	local seen: { ArenaSession.Event } = {}
	local setUp = false
	local function note(events: { ArenaSession.Event })
		for _, e in events do
			table.insert(seen, e)
			if e.kind == "capture" then
				m.captures += 1
				m.firstCapture = m.firstCapture or ticks * DT
			elseif e.kind == "flag" then
				if e.action == "pickup" then
					m.pickups += 1
					m.firstPickup = m.firstPickup or ticks * DT
				elseif e.action == "return" then
					m.returns += 1
				elseif e.action == "drop" then
					m.drops += 1
				elseif e.action == "timeout" then
					m.timeouts += 1
				end
			end
		end
	end

	while ticks < seconds / DT and not sess.over do
		local phase = RaceState.step(clock)
		local raceTick = clock.raceTick
		ctx.active = RaceState.isActiveRacePhase(phase)
		ItemWorld.tick(itemWorld)
		if ctx.active and not setUp then
			setUp = true
			if options.setup ~= nil then
				options.setup(api)
			end
		end
		local proxies: { Flyable.KartProxy } = {}
		for _, sid in ids do
			local proxy = KartSolver.makeFlyableProxy(kartIds[sid], states[sid], 1, difficulty)
			local explode, squash = proxy.onExplode, proxy.onSquash
			proxy.onExplode = function(directHit: boolean, worldTicks: number, hitterId: number?)
				explode(directHit, worldTicks, hitterId)
				if hitterId ~= nil and sidOfKart[hitterId] ~= nil then
					hitter[sid] = sidOfKart[hitterId]
				end
			end
			proxy.onSquash = function(duration: number, slowdown: number, worldTicks: number, hitterId: number?)
				squash(duration, slowdown, worldTicks, hitterId)
				if hitterId ~= nil and sidOfKart[hitterId] ~= nil then
					hitter[sid] = sidOfKart[hitterId]
				end
			end
			table.insert(proxies, proxy)
		end

		for _, sid in ids do
			local st = states[sid]
			local input: KartSolver.KartInput =
				{ accel = 0, brake = false, steer = 0, drift = false, nitro = false, fire = false, lookBack = false }
			local wantsRescue = false
			if ctx.active then
				input, wantsRescue = ArenaSession.aiInput(sess, sid, st, ctx)
			end
			if
				(st.pos.y < mesh.heightMin - 200 or st.resetTriggered or wantsRescue) and not KartSolver.isRescuing(st)
			then
				local others = {}
				for osid, o in states do
					if osid ~= sid then
						table.insert(others, o.pos)
					end
				end
				local pos, yaw = ArenaSession.rescuePose(sess, sid, others, world, st.profile.collisionHeight)
				if KartSolver.triggerRescue(st, pos, yaw, { x = 0, y = 1, z = 0 }) then
					m.rescues += 1
					note(ArenaSession.kartHit(sess, sid, nil, ctx))
				end
			end
			local filtered = KartSolver.stepRaceInput(st, input, raceTick, phase)
			KartSolver.stepWithItems(st, filtered, world, DT, itemWorld, {
				isServer = true,
				advanceItemWorld = false,
				kartId = kartIds[sid],
				flyableWorld = flyableWorld,
				allKartProxies = proxies,
				drivelineCenters = {},
				rank = 1,
				difficulty = difficulty,
				rollPowerup = function(_s, ev)
					rollCounter += 1
					local seed = (options.seed or 0) * 977
						+ rollCounter * 7919
						+ ev.id * 101
						+ itemWorld.elapsedTicks * 31
					return powerupMgr:getRandomPowerup(1, seed, itemWorld.elapsedTicks * DT)
				end,
			})
		end

		local participants: { KartSolver.CollisionParticipant } = {}
		for _, sid in ids do
			table.insert(participants, { id = kartIds[sid], state = states[sid] })
		end
		KartSolver.resolveKartKartCollisions(participants, { numKarts = #participants, applyAttachments = true })
		Flyable.step(flyableWorld, proxies, world, DT, {}, itemWorld.elapsedTicks)

		for _, sid in ids do
			local eff = states[sid].itemEffect.effectType
			local prev = prevEffect[sid] or 0
			if eff ~= prev and (eff == ItemEffectState.EFFECT_EXPLOSION or eff == ItemEffectState.EFFECT_SQUASH) then
				if hitter[sid] ~= nil then
					m.hits += 1
				end
				note(ArenaSession.kartHit(sess, sid, hitter[sid], ctx))
			end
			if eff == ItemEffectState.EFFECT_NONE or eff ~= prev then
				hitter[sid] = nil :: any
			end
			prevEffect[sid] = eff
		end
		note(ArenaSession.step(sess, ctx))
		if ctx.active and options.observe ~= nil and options.observe(api, (ticks + 1) * DT, seen) then
			break
		end
		table.clear(seen)

		if ctx.active then
			ticks += 1
			for _, sid in ids do
				local st = states[sid]
				local driver = sess.ais[sid] -- a test may park a kart by removing its driver
				if driver ~= nil then
					if driver.ai.isStuck and not wasStuck[sid] then
						m.unstucks += 1
					end
					wasStuck[sid] = driver.ai.isStuck
				end
				speedSum += math.abs(st.speed)
				speedSamples += 1
				if
					ticks > 240
					and math.abs(st.speed) < 1
					and not KartSolver.isRescuing(st)
					and not ItemEffectState.isDriverInputSuppressed(st.itemEffect)
				then
					stillTicks += 1
				end
				if st.wallCrashed then
					wallTicks += 1
				end
			end
		end
	end
	m.seconds = ticks * DT
	m.meanSpeed = speedSum / math.max(1, speedSamples)
	m.stillSeconds = stillTicks * DT
	m.wallSeconds = wallTicks * DT
	SurfaceMaterials.setActive(materialsBefore) -- later tests expect the materials they had
	return m
end

function CtfSim.describe(m: Metrics): string
	return string.format(
		"hits %d t=%.0f captures %d pickups %d returns %d drops %d timeouts %d | rescues %d unstucks %d still %.0fs wall %.0fs "
			.. "speed %.1f | first pickup %s capture %s",
		m.hits,
		m.seconds,
		m.captures,
		m.pickups,
		m.returns,
		m.drops,
		m.timeouts,
		m.rescues,
		m.unstucks,
		m.stillSeconds,
		m.wallSeconds,
		m.meanSpeed,
		if m.firstPickup then string.format("%.0f", m.firstPickup) else "-",
		if m.firstCapture then string.format("%.0f", m.firstCapture) else "-"
	)
end

return table.freeze(CtfSim)
