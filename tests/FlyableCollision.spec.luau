--!strict
-- tests/FlyableCollision.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later

local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local ItemEffectState = require("../src/shared/sim/ItemEffectState")
local ItemTuning = require("../src/shared/ItemTuning")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")

type Vec3 = Math3D.Vec3
type KartState = KartSolver.KartState

local DT = FixedStep.FIXED_DT
local DEFENDER_ID = 2
local THROWER_ID = 3

local function assertEqual(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label, tostring(expected), tostring(actual)))
	end
end

local flatWorld: KartSolver.WorldQuery = {
	raycast = function(origin: Vec3, dir: Vec3, length: number): KartSolver.RayHit?
		if dir.y > -1e-9 then
			return nil
		end
		local t = -origin.y / dir.y
		if t < 0 or t > length then
			return nil
		end
		return {
			distance = t,
			point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
			normal = { x = 0, y = 1, z = 0 },
			materialName = "road.jpg",
		}
	end,
}

local function makeEntry(
	id: number,
	kind: Flyable.FlyableKind,
	ownerId: number,
	pos: Vec3,
	vel: Vec3
): Flyable.FlyableEntry
	return {
		id = id,
		kind = kind,
		ownerId = ownerId,
		pos = { x = pos.x, y = pos.y, z = pos.z },
		vel = { x = vel.x, y = vel.y, z = vel.z },
		rot = { w = 1, x = 0, y = 0, z = 0 },
		radius = ItemTuning.flyableShapes[kind].radius,
		gravity = 0.0,
		restitution = 0.4,
		speedScalar = 20.0,
		ticksSinceThrown = 10,
		maxLifespanTicks = -1,
		reverseMode = false,
		isBattle = false,
		hasHitSomething = false,
		movedToInfinity = false,
		keepAliveTicks = -1,
		targetKartId = 0,
		deleteTicks = -1,
		drivelineIdx = 1,
		bouncePhaseSec = 0,
		trackedGroundY = pos.y,
		currentMaxHeight = ItemTuning.rubberBall.MAX_HEIGHT,
		bandState = 0,
		bandTargetKartId = 0,
		bandAnchorPos = { x = 0, y = 0, z = 0 },
	}
end

local function makeBall(id: number, ownerId: number, x: number, z: number, vx: number, vz: number): Flyable.FlyableEntry
	return makeEntry(id, "bowling", ownerId, { x = x, y = 0.5, z = z }, { x = vx, y = 0, z = vz })
end

local function makeKart(z: number, className: string?): KartState
	local profile = KartTuning.buildProfile(className or "medium", "best")
	return KartSolver.createState(profile, { x = 0, y = 0.291, z = z }, 0)
end

local function proxiesFor(list: { { id: number, state: KartState, rank: number } }): { Flyable.KartProxy }
	local proxies = {}
	for _, item in list do
		table.insert(proxies, KartSolver.makeFlyableProxy(item.id, item.state, item.rank, "best"))
	end
	return proxies
end

local function findEntry(w: Flyable.FlyableWorldState, id: number): Flyable.FlyableEntry?
	for _, entry in w.entries do
		if entry.id == id then
			return entry
		end
	end
	return nil
end

local function effectFor(w: Flyable.FlyableWorldState, id: number): Flyable.CancelEffect?
	local found: Flyable.CancelEffect? = nil
	for _, ce in w.cancelEffects or {} do
		if ce.id == id then
			assert(found == nil, "flyable " .. id .. " emitted two destroy effects")
			found = ce
		end
	end
	return found
end

-- A basketball launched by a kart 60 m behind that homes on the stationary defender at the origin (rank 1).
local function setupHomingBall()
	local thrower = makeKart(-60)
	local defender = makeKart(0)
	local w = Flyable.createWorld()
	local function proxies(): { Flyable.KartProxy }
		return proxiesFor({
			{ id = DEFENDER_ID, state = defender, rank = 1 },
			{ id = THROWER_ID, state = thrower, rank = 2 },
		})
	end
	local list = proxies()
	local ball = Flyable.spawnRubberBall(w, list[2], list, nil)
	assertEqual(ball.targetKartId, DEFENDER_ID, "ball homes on the rank-1 defender")
	return w, ball, defender, thrower, proxies
end

local function flyBallUntilWithin(
	w: Flyable.FlyableWorldState,
	ball: Flyable.FlyableEntry,
	proxies: () -> { Flyable.KartProxy },
	distance: number
)
	for tick = 1, 600 do
		if -ball.pos.z <= distance then
			ball.bouncePhaseSec = 0
			return
		end
		Flyable.step(w, proxies(), flatWorld, DT, nil, tick)
		assert(findEntry(w, ball.id) ~= nil, "ball survived the approach")
	end
	error("ball never closed on the defender")
end

local function stepUntilBallGone(
	w: Flyable.FlyableWorldState,
	ballId: number,
	proxies: () -> { Flyable.KartProxy }
): number
	for tick = 1, 600 do
		local entry = findEntry(w, ballId)
		assert(entry ~= nil, "ball present before step")
		local lastZ = entry.pos.z
		Flyable.step(w, proxies(), flatWorld, DT, nil, 1000 + tick)
		if findEntry(w, ballId) == nil then
			return lastZ
		end
	end
	error("ball was never destroyed")
end

local function assertUnharmed(state: KartState, label: string)
	assertEqual(state.itemEffect.effectType, ItemEffectState.EFFECT_NONE, label .. " has no item effect")
end

local function fireFrom(
	state: KartState,
	kartId: number,
	powerup: number,
	lookBack: boolean,
	w: Flyable.FlyableWorldState,
	itemWorld: ItemWorld.ItemWorldState,
	proxies: { Flyable.KartProxy }
): Flyable.FlyableEntry?
	local before = #w.entries
	KartSolver.setPowerup(state, powerup, 1)
	KartSolver.stepWithItems(
		state,
		{ accel = 0, brake = false, steer = 0, drift = false, fire = true, lookBack = lookBack },
		flatWorld,
		DT,
		itemWorld,
		{ isServer = true, kartId = kartId, rank = 1, flyableWorld = w, allKartProxies = proxies }
	)
	return if #w.entries > before then w.entries[#w.entries] else nil
end

local tests = {}

table.insert(tests, {
	name = "two bowling balls cancel deterministically and fire crash cancel effects",
	fn = function()
		local w = Flyable.createWorld()
		w.nextId = 3
		table.insert(w.entries, makeBall(1, 1, 0, 0, 10, 0))
		table.insert(w.entries, makeBall(2, 2, 0.8, 0, -10, 0))

		Flyable.step(w, {}, nil, FixedStep.FIXED_DT, nil, 10)
		assertEqual(#w.entries, 0, "both bowling balls removed on head-on cancel")
		assertEqual(w.cancelEffects ~= nil and #w.cancelEffects or 0, 2, "two crash cancel effects emitted")
		if w.cancelEffects then
			assertEqual(w.cancelEffects[1].sfxId, "crash", "bowling cancel sfx is crash")
		end
	end,
})

table.insert(tests, {
	name = "three simultaneous bowling balls all destroy once each, independent of insertion order",
	fn = function()
		-- Every overlapping pair is processed (physics.cpp:L405-L411)
		for _, order in { { 1, 2, 3 }, { 3, 2, 1 } } do
			local w = Flyable.createWorld()
			w.nextId = 4
			local zs = { 0, 0.5, 0.7 }
			for _, id in order do
				table.insert(w.entries, makeBall(id, id, zs[id], 0, 0, 0))
			end
			Flyable.step(w, {}, nil, FixedStep.FIXED_DT, nil, 10)
			assertEqual(#w.entries, 0, "all three destroyed")
			assertEqual(#(w.cancelEffects or {}), 3, "one effect each")
			for id = 1, 3 do
				assert(effectFor(w, id) ~= nil, "effect for " .. id)
			end
		end
	end,
})

table.insert(tests, {
	name = "flyable cancellation survives captureSnapshot/applySnapshot/replay identically",
	fn = function()
		local w1 = Flyable.createWorld()
		w1.nextId = 3
		table.insert(w1.entries, makeBall(1, 1, 0, 0, 10, 0))
		table.insert(w1.entries, makeBall(2, 2, 1.5, 0, -10, 0))

		local snap = Flyable.captureSnapshot(w1)
		local w2 = Flyable.createWorld()
		Flyable.applySnapshot(w2, snap)

		for tick = 1, 5 do
			Flyable.step(w1, {}, nil, FixedStep.FIXED_DT, nil, tick)
			Flyable.step(w2, {}, nil, FixedStep.FIXED_DT, nil, tick)
		end

		assertEqual(#w1.entries, 0, "w1 cancelled")
		assertEqual(#w2.entries, 0, "w2 cancelled identically after restore+replay")
		for id = 1, 2 do
			assert(effectFor(w1, id) ~= nil and effectFor(w2, id) ~= nil, "same effect ids after replay")
		end
	end,
})

table.insert(tests, {
	name = "a backward-fired plunger shoots down a homing basketball and the defender is unharmed",
	fn = function()
		local w, ball, defender, _, proxies = setupHomingBall()
		flyBallUntilWithin(w, ball, proxies, 28)
		local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
		local plunger =
			fireFrom(defender, DEFENDER_ID, ItemTuning.POWERUP_PLUNGER, true, w, itemWorld, proxies()) :: Flyable.FlyableEntry
		assert(plunger ~= nil, "plunger spawned")
		assertEqual(plunger.reverseMode, true, "look-back fire is reverse mode")
		assert(plunger.vel.z < 0, "plunger flies backward")
		local ballZ = stepUntilBallGone(w, ball.id, proxies)
		assert(-ballZ > 4.8, "ball destroyed outside the defender's blast radius")
		local after = findEntry(w, plunger.id)
		assert(after == nil or after.movedToInfinity, "reverse plunger is spent")
		Flyable.step(w, proxies(), flatWorld, DT, nil, 2000)
		assertEqual(findEntry(w, plunger.id), nil, "reverse plunger removed on the next tick")
		assertEqual(effectFor(w, ball.id) ~= nil, true, "ball emits a destroy effect")
		assertEqual(effectFor(w, plunger.id), nil, "plunger has no hit effect")
		assertUnharmed(defender, "defender")
	end,
})

table.insert(tests, {
	name = "a forward plunger that hits a basketball attaches its band at the contact point",
	fn = function()
		local owner = makeKart(0)
		local w = Flyable.createWorld()
		local plunger = makeEntry(1, "plunger", 1, { x = 0, y = 0.6, z = 10 }, { x = 0, y = 0, z = 70 })
		plunger.bandState = 1
		local ball = makeEntry(2, "rubber_ball", 3, { x = 0, y = 0.6, z = 11.3 }, { x = 0, y = 0, z = -30 })
		ball.targetKartId = 1
		table.insert(w.entries, plunger)
		table.insert(w.entries, ball)
		w.nextId = 3
		local list = proxiesFor({ { id = 1, state = owner, rank = 1 } })

		Flyable.step(w, list, flatWorld, DT, nil, 1)
		assertEqual(findEntry(w, 2), nil, "ball destroyed")
		local band = findEntry(w, 1) :: Flyable.FlyableEntry
		assert(band ~= nil, "forward plunger stays alive for its band")
		assertEqual(band.bandState, 3, "band is attached to the track")
		assertEqual(band.movedToInfinity, true, "plunger body leaves the world")
		assert(band.bandAnchorPos.z > 9.5 and band.bandAnchorPos.z < 11.5, "anchor at the contact point")
		assertEqual(band.keepAliveTicks, FixedStep.timeToTicks(ItemTuning.plunger.BAND_DURATION_SEC), "band duration")
	end,
})

table.insert(tests, {
	name = "a backward-thrown cake shoots down a homing basketball and both explode",
	fn = function()
		local w, ball, defender, thrower, proxies = setupHomingBall()
		-- Past the cake's cone range so it flies straight back instead of lobbing at the thrower
		thrower.pos.z = -120
		thrower.prevPos.z = -120
		flyBallUntilWithin(w, ball, proxies, 22)
		local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
		local cake =
			fireFrom(defender, DEFENDER_ID, ItemTuning.POWERUP_CAKE, true, w, itemWorld, proxies()) :: Flyable.FlyableEntry
		assert(cake ~= nil and cake.vel.z < 0, "cake flies backward")
		local ballZ = stepUntilBallGone(w, ball.id, proxies)
		assert(-ballZ > 4.8, "ball destroyed outside the defender's blast radius")
		assertEqual(findEntry(w, cake.id), nil, "cake destroyed with the ball")
		local ballFx = effectFor(w, ball.id) :: Flyable.CancelEffect
		local cakeFx = effectFor(w, cake.id) :: Flyable.CancelEffect
		assert(ballFx ~= nil and cakeFx ~= nil, "both emit effects")
		assertEqual(ballFx.sfxId, "explosion", "ball explodes")
		assertEqual(cakeFx.sfxId, "explosion", "cake explodes")
		assertUnharmed(defender, "defender")
	end,
})

table.insert(tests, {
	name = "a backward-rolled bowling ball shoots down a homing basketball without blasting any kart",
	fn = function()
		local w, ball, defender, thrower, proxies = setupHomingBall()
		flyBallUntilWithin(w, ball, proxies, 20)
		local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
		local bowl =
			fireFrom(defender, DEFENDER_ID, ItemTuning.POWERUP_BOWLING, true, w, itemWorld, proxies()) :: Flyable.FlyableEntry
		assert(bowl ~= nil and bowl.vel.z < 0, "bowling ball rolls backward")
		stepUntilBallGone(w, ball.id, proxies)
		assertEqual(findEntry(w, bowl.id), nil, "bowling ball destroyed with the basketball")
		local fx = effectFor(w, bowl.id) :: Flyable.CancelEffect
		assertEqual(fx.sfxId, "crash", "bowling plays crash when no kart is hit")
		assertUnharmed(defender, "defender")
		assertUnharmed(thrower, "thrower")
	end,
})

table.insert(tests, {
	name = "shooting a basketball down inside a kart's blast radius blasts it, but never the ball owner",
	fn = function()
		-- medium radius 4.8 m, light 6 m (kart_characteristics.xml:L301, L374, L387)
		local near = makeKart(0, "medium")
		local lightAt55 = makeKart(8.5, "light")
		local mediumAt55 = makeKart(-2.5, "medium")
		local owner = makeKart(5, "medium")
		local w = Flyable.createWorld()
		local ball = makeEntry(1, "rubber_ball", 9, { x = 0, y = 0.8, z = 3 }, { x = 0, y = 0, z = 0 })
		ball.targetKartId = 5
		local bowl = makeEntry(2, "bowling", 8, { x = 0, y = 0.8, z = 3.5 }, { x = 0, y = 0, z = 0 })
		table.insert(w.entries, ball)
		table.insert(w.entries, bowl)
		w.nextId = 3
		-- Keep the karts outside the flyables' contact volume; only the blast can reach them
		near.pos.x = 3
		near.prevPos.x = 3
		owner.pos.x = -3
		owner.prevPos.x = -3
		local list = proxiesFor({
			{ id = 5, state = near, rank = 1 },
			{ id = 6, state = lightAt55, rank = 2 },
			{ id = 7, state = mediumAt55, rank = 3 },
			{ id = 9, state = owner, rank = 4 },
		})
		Flyable.step(w, list, flatWorld, DT, { { x = 0, z = 100 }, { x = 0, z = 200 } }, 1)
		assertEqual(#w.entries, 0, "both destroyed")
		assertEqual(near.itemEffect.effectType, ItemEffectState.EFFECT_EXPLOSION, "kart inside the radius is blasted")
		assertEqual(lightAt55.itemEffect.effectType, ItemEffectState.EFFECT_EXPLOSION, "light kart: 5.5 m < 6 m")
		assertUnharmed(mediumAt55, "medium kart at 5.5 m > 4.8 m")
		assertUnharmed(owner, "ball owner")
	end,
})

table.insert(tests, {
	name = "a bubblegum shield blocks a basketball: shield consumed, no explosion or squash, gum dropped",
	fn = function()
		for _, invulnerable in { false, true } do
			local w, ball, defender, _, proxies = setupHomingBall()
			local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
			fireFrom(defender, DEFENDER_ID, ItemTuning.POWERUP_BUBBLEGUM, false, w, itemWorld, proxies())
			assert(KartSolver.isShielded(defender), "forward-fired bubblegum is a shield")
			assertEqual(#itemWorld.items, 0, "no gum on the ground yet")
			if invulnerable then
				defender.itemEffect.invulnerableTicks = 6000
			end
			stepUntilBallGone(w, ball.id, proxies)
			assertEqual(defender.attachmentTicksLeft, 0, "shield consumed")
			assertUnharmed(defender, "shielded defender")
			assertEqual(effectFor(w, ball.id) ~= nil, true, "ball destroy effect")
			assertEqual((effectFor(w, ball.id) :: Flyable.CancelEffect).sfxId, "explosion", "ball effect sfx")
			KartSolver.stepWithItems(
				defender,
				{ accel = 0, brake = false, steer = 0, drift = false, fire = false },
				flatWorld,
				DT,
				itemWorld,
				{ isServer = true, kartId = DEFENDER_ID }
			)
			assertEqual(defender.attachmentType, ItemTuning.ATTACHMENT_NONE, "shield detached")
			assertEqual(#itemWorld.items, 1, "shield drops one bubblegum")
			assertEqual(itemWorld.items[1].itemType, "bubblegum", "dropped item is gum")
		end
	end,
})

table.insert(tests, {
	name = "cake and bowling consume a shield even while the kart is invulnerable",
	fn = function()
		for _, kind in { "cake" :: Flyable.FlyableKind, "bowling" :: Flyable.FlyableKind } do
			local defender = makeKart(0)
			defender.attachmentType = ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD
			defender.attachmentTicksLeft = 600
			defender.itemEffect.invulnerableTicks = 600
			local w = Flyable.createWorld()
			table.insert(w.entries, makeEntry(1, kind, 4, { x = 0, y = 0.6, z = 1 }, { x = 0, y = 0, z = -30 }))
			w.nextId = 2
			Flyable.step(w, proxiesFor({ { id = 1, state = defender, rank = 1 } }), flatWorld, DT, nil, 1)
			assertEqual(#w.entries, 0, kind .. " destroyed on the shield")
			assertEqual(defender.attachmentTicksLeft, 0, kind .. " consumes the shield")
			assertUnharmed(defender, kind)
		end
	end,
})

table.insert(tests, {
	name = "ground bubblegum never interacts with a basketball",
	fn = function()
		local w, ball, _, _, proxies = setupHomingBall()
		local itemWorld = ItemWorld.createEmpty("NORMAL_RACE")
		ItemWorld.dropBubblegum(itemWorld, { x = 0, y = 0.3, z = -30 }, 0, flatWorld)
		flyBallUntilWithin(w, ball, proxies, 20)
		assert(findEntry(w, ball.id) ~= nil, "ball flies over the gum")
		assertEqual(#itemWorld.items, 1, "gum untouched")
		assertEqual(w.cancelEffects, nil, "no destroy effect")
	end,
})

table.insert(tests, {
	name = "a basketball keeps its height over a missed ground ray and follows a deep drop below sea level",
	fn = function()
		-- Track at y = -140 with a hole between z = 10 and 20, then a floor 40 m lower
		local deepWorld: KartSolver.WorldQuery = {
			raycast = function(origin: Vec3, dir: Vec3, length: number): KartSolver.RayHit?
				if dir.y > -1e-9 or (origin.z > 10 and origin.z < 20) then
					return nil
				end
				local floorY = if origin.z >= 20 then -180 else -140
				local t = (floorY - origin.y) / dir.y
				if t < 0 or t > length then
					return nil
				end
				return {
					distance = t,
					point = { x = origin.x, y = floorY, z = origin.z },
					normal = { x = 0, y = 1, z = 0 },
					materialName = "road.jpg",
				}
			end,
		}
		local target = makeKart(500)
		target.pos.y = -139.7
		target.prevPos.y = -139.7
		local w = Flyable.createWorld()
		local ball = makeEntry(1, "rubber_ball", 9, { x = 0, y = -139.5, z = 0 }, { x = 0, y = 0, z = 40 })
		ball.targetKartId = 1
		table.insert(w.entries, ball)
		w.nextId = 2
		local list = proxiesFor({ { id = 1, state = target, rank = 1 } })
		local driveline = { { x = 0, z = 400 }, { x = 0, z = 800 } }
		local crossedHole = false
		for tick = 1, 240 do
			Flyable.step(w, list, deepWorld, DT, driveline, tick)
			local z = ball.pos.z
			if z < 20 then
				crossedHole = crossedHole or z > 10
				assert(
					ball.pos.y > -141 and ball.pos.y < -135,
					string.format("ball left the track at z=%.1f y=%.1f", z, ball.pos.y)
				)
			end
		end
		assert(crossedHole, "ball passed over the hole")
		assert(ball.pos.z > 25 and ball.pos.y < -175, "ball follows the lower floor, y=" .. ball.pos.y)
	end,
})

table.insert(tests, {
	name = "fast plungers and bowling balls cannot tunnel through a basketball at 120 Hz",
	fn = function()
		for _, kind in { "plunger" :: Flyable.FlyableKind, "bowling" :: Flyable.FlyableKind } do
			local far = makeKart(500)
			local w = Flyable.createWorld()
			local shot = makeEntry(1, kind, 9, { x = 0, y = 0.6, z = 0 }, { x = 0, y = 0, z = 520 })
			local ball = makeEntry(2, "rubber_ball", 8, { x = 0, y = 0.6, z = 1.85 }, { x = 0, y = 0, z = -35 })
			ball.targetKartId = 1
			ball.speedScalar = 35
			table.insert(w.entries, shot)
			table.insert(w.entries, ball)
			w.nextId = 3
			local combined = shot.radius + ball.radius
			assert(ball.pos.z - shot.pos.z > combined, "start apart")
			local driveline = { { x = 0, z = -100 }, { x = 0, z = -200 } }
			local farProxies = proxiesFor({ { id = 1, state = far, rank = 1 } })
			-- Where each flyable ends the step when flying alone
			local function endPosAlone(index: number): Vec3
				local probe = Flyable.createWorld()
				Flyable.applySnapshot(probe, Flyable.captureSnapshot(w))
				probe.entries = { probe.entries[index] }
				Flyable.step(probe, farProxies, flatWorld, DT, driveline, 1)
				return probe.entries[1].pos
			end
			local gap = Math3D.len(Math3D.sub(endPosAlone(1), endPosAlone(2)))
			assert(gap > combined, `an end-of-step point test would miss: {gap} vs {combined} ({kind})`)

			Flyable.step(w, farProxies, flatWorld, DT, driveline, 1)
			assertEqual(findEntry(w, 2), nil, kind .. " swept contact destroys the ball")
		end
	end,
})

table.insert(tests, {
	name = "flyable collisions are order independent and replay identically from a snapshot",
	fn = function()
		local function build(order: { number }): Flyable.FlyableWorldState
			local protos = {
				makeEntry(1, "rubber_ball", 9, { x = 0, y = 0.6, z = 6 }, { x = 0, y = 0, z = -35 }),
				makeEntry(2, "plunger", 9, { x = 0, y = 0.6, z = 2 }, { x = 0, y = 0, z = 70 }),
				makeEntry(3, "cake", 9, { x = 20, y = 0.6, z = 2 }, { x = 0, y = 0, z = 20 }),
				makeEntry(4, "bowling", 9, { x = 20, y = 0.6, z = 5 }, { x = 0, y = 0, z = -20 }),
			}
			protos[1].targetKartId = 1
			protos[2].bandState = 1
			local w = Flyable.createWorld()
			for _, id in order do
				table.insert(w.entries, protos[id])
			end
			w.nextId = 5
			return w
		end
		local driveline = { { x = 0, z = -100 }, { x = 0, z = -200 } }
		local function run(w: Flyable.FlyableWorldState): string
			local owner = makeKart(0)
			owner.pos.x = 40
			owner.prevPos.x = 40
			local list = proxiesFor({ { id = 9, state = owner, rank = 2 } })
			for tick = 1, 30 do
				Flyable.step(w, list, flatWorld, DT, driveline, tick)
			end
			local parts = {}
			for id = 1, 4 do
				local entry = findEntry(w, id)
				local fx = effectFor(w, id)
				table.insert(
					parts,
					string.format(
						"%d:%s:%s",
						id,
						if entry
							then string.format("%.9f,%.9f,%d", entry.pos.x, entry.pos.z, entry.bandState)
							else "gone",
						if fx then tostring(fx.sfxId) else "-"
					)
				)
			end
			return table.concat(parts, "|")
		end
		local expected = run(build({ 1, 2, 3, 4 }))
		assertEqual(run(build({ 4, 2, 3, 1 })), expected, "shuffled insertion order")
		assert(string.find(expected, "1:gone", 1, true) ~= nil, "ball was shot down: " .. expected)

		local source = build({ 1, 2, 3, 4 })
		local restored = Flyable.createWorld()
		Flyable.applySnapshot(restored, Flyable.captureSnapshot(source))
		assertEqual(run(restored), expected, "snapshot round trip replays identically")
		assertEqual(run(source), expected, "source matches")
	end,
})

return tests
