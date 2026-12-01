--!strict
-- src/shared/sim/Flyable.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/flyable.cpp:L65-L615, bowling.cpp:L36-L239, cake.cpp:L34-L168,
-- plunger.cpp:L42-L255, rubber_band.cpp:L56-L388, rubber_ball.cpp:L186-L884, and the flyable-vs-flyable
-- dispatch in physics.cpp:L405-L411, L702-L716 (STK 1.5)
-- Pure-math Luau projectile & rubber-band physics simulation with deterministic snapshots.

local FixedStep = require("./FixedStep")
local ItemTuning = require("../ItemTuning")
local Math3D = require("./Math3D")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

local Flyable = {}

export type FlyableKind = "bowling" | "cake" | "plunger" | "rubber_ball"

export type DrivelinePoint = {
	x: number,
	y: number?,
	z: number,
}

export type KartProxy = {
	id: number,
	pos: Vec3,
	prevPos: Vec3?,
	rot: Quat,
	alignedRot: Quat?,
	linVel: Vec3,
	speed: number,
	width: number?,
	height: number?,
	length: number,
	rank: number,
	baseMaxSpeed: number,
	isInvulnerable: boolean,
	isInAnimation: boolean,
	isShielded: boolean,
	hasBomb: boolean,
	explosionRadius: number?, -- kart_characteristics.xml:L301, L374-L399
	onExplode: (directHit: boolean, worldTicks: number) -> (),
	onShieldHit: () -> (),
	onSquash: (durationSec: number, slowdown: number, worldTicks: number) -> (),
	onPlungerFace: () -> (),
	onRubberBandPull: (forceVec: Vec3, grantBoost: boolean) -> (),
}

export type FlyableEntry = {
	id: number,
	kind: FlyableKind,
	ownerId: number,
	pos: Vec3,
	vel: Vec3,
	rot: Quat,
	radius: number,
	gravity: number,
	restitution: number,
	speedScalar: number,
	ticksSinceThrown: number,
	maxLifespanTicks: number,
	reverseMode: boolean,
	isBattle: boolean,
	hasHitSomething: boolean,
	movedToInfinity: boolean,
	keepAliveTicks: number,
	targetKartId: number,
	deleteTicks: number,
	drivelineIdx: number,
	bouncePhaseSec: number,
	-- RubberBand fields (plunger forward mode: 0=none, 1=to_plunger, 2=to_kart, 3=to_track)
	bandState: number,
	bandTargetKartId: number,
	bandAnchorPos: Vec3,
}

-- Destruction effect (Flyable::getHitEffect, flyable.cpp:L631-L637; bowling.cpp:L188-L198).
-- Transient presentation events: never part of net state.
export type CancelEffect = {
	id: number,
	kind: FlyableKind,
	pos: Vec3,
	sfxId: string?,
}

export type FlyableWorldState = {
	nextId: number,
	entries: { FlyableEntry },
	cancelEffects: { CancelEffect }?,
}

export type NetFlyableEntry = {
	id: number,
	kind: FlyableKind,
	ownerId: number,
	pos: { number },
	vel: { number },
	rot: { number },
	radius: number,
	gravity: number,
	restitution: number,
	speedScalar: number,
	ticksSinceThrown: number,
	maxLifespanTicks: number,
	reverseMode: boolean,
	isBattle: boolean,
	hasHitSomething: boolean,
	movedToInfinity: boolean,
	keepAliveTicks: number,
	targetKartId: number,
	deleteTicks: number,
	drivelineIdx: number,
	bouncePhaseSec: number,
	bandState: number,
	bandTargetKartId: number,
	bandAnchorPos: { number },
}

export type FlyableSnapshot = {
	nextId: number,
	entries: { NetFlyableEntry },
}

local function cloneVec3(v: Vec3): Vec3
	return { x = v.x, y = v.y, z = v.z }
end

local function cloneQuat(q: Quat): Quat
	return { w = q.w, x = q.x, y = q.y, z = q.z }
end

function Flyable.createWorld(): FlyableWorldState
	return {
		nextId = 1,
		entries = {},
	}
end

local function findKartById(karts: { KartProxy }, id: number): KartProxy?
	for _, k in karts do
		if k.id == id then
			return k
		end
	end
	return nil
end

local function isOwnerImmune(entry: FlyableEntry, kartId: number): boolean
	return kartId == entry.ownerId
		and entry.ticksSinceThrown < FixedStep.timeToTicks(ItemTuning.flyable.OWNER_IMMUNITY_SEC)
end

-- Ported from Flyable::getClosestKart (src/items/flyable.cpp:L251-L316).
function Flyable.getClosestKart(
	originPos: Vec3,
	originFwd: Vec3?,
	ownerId: number,
	karts: { KartProxy },
	filterInCone: boolean,
	backwards: boolean,
	coneMaxDist: number?
): (KartProxy?, number)
	local minDistSq = 999999.9
	local best: KartProxy? = nil
	local maxCone = coneMaxDist or ItemTuning.cake.CONE_MAX_DIST

	for _, kart in karts do
		if kart.id == ownerId or kart.isInvulnerable or kart.isInAnimation then
			continue
		end
		local dx = kart.pos.x - originPos.x
		local dy = kart.pos.y - originPos.y
		local dz = kart.pos.z - originPos.z
		local dist2 = dx * dx + dy * dy + dz * dz + math.abs(dy) * 2.0

		if filterInCone and originFwd ~= nil then
			local len = math.sqrt(dx * dx + dy * dy + dz * dz)
			if len > maxCone or len < 1e-5 then
				continue
			end
			local fwd = if backwards then Math3D.scale(originFwd, -1.0) else originFwd
			local cosAngle = (dx * fwd.x + dy * fwd.y + dz * fwd.z) / (len * Math3D.len(fwd))
			if cosAngle < ItemTuning.cake.CONE_COS_MIN then
				continue
			end
		end

		if dist2 < minDistSq then
			minDistSq = dist2
			best = kart
		end
	end

	return best, minDistSq
end

-- Ported from Flyable::getLinearKartItemIntersection (src/items/flyable.cpp:L330-L390).
function Flyable.computeLeadIntercept(
	ownerPos: Vec3,
	ownerRot: Quat,
	targetPos: Vec3,
	targetRot: Quat,
	targetSpeed: number,
	projSpeedXZ: number,
	gravity: number,
	forwardOffset: number
): (number, number)
	local invRot = Math3D.quatConjugate(ownerRot)
	local relTarget = Math3D.quatRotateVec(invRot, Math3D.sub(targetPos, ownerPos))
	local _, _, targetFwdWS = Math3D.quatBasis(targetRot)
	local targetDirLocal = Math3D.quatRotateVec(invRot, targetFwdWS)

	local tx = targetDirLocal.x * targetSpeed
	local ty = targetDirLocal.y * targetSpeed
	local tz = targetDirLocal.z * targetSpeed

	local a = (tx * tx + tz * tz) - (projSpeedXZ * projSpeedXZ)
	local b = 2.0 * (tx * relTarget.x + tz * relTarget.z)
	local c = relTarget.x * relTarget.x + relTarget.z * relTarget.z

	local t: number
	if math.abs(a) < 1e-6 then
		t = if math.abs(b) > 1e-6 then -c / b else math.sqrt(math.max(0.0, c)) / math.max(1.0, projSpeedXZ)
	else
		local disc = math.max(0.0, b * b - 4.0 * a * c)
		local sq = math.sqrt(disc)
		local t1 = (-b + sq) / (2.0 * a)
		local t2 = (-b - sq) / (2.0 * a)
		if t1 >= 0.0 and (t1 < t2 or t2 < 0.0) then
			t = t1
		elseif t2 >= 0.0 then
			t = t2
		else
			t = math.sqrt(math.max(0.0, c)) / math.max(1.0, projSpeedXZ)
		end
	end

	t = math.max(0.05, t - forwardOffset / math.max(1.0, projSpeedXZ))
	local aimX = t * tx + relTarget.x
	local aimZ = t * tz + relTarget.z
	local fireAngle = math.atan2(aimX, aimZ)
	local upVel = (0.5 * t * gravity) + (relTarget.y / t) + ty
	return fireAngle, upVel
end

local function spawnProjectileBase(
	world: FlyableWorldState,
	kind: FlyableKind,
	ownerId: number,
	pos: Vec3,
	vel: Vec3,
	rot: Quat,
	radius: number,
	gravity: number,
	restitution: number,
	speedScalar: number,
	maxLifespanTicks: number,
	reverseMode: boolean,
	isBattle: boolean
): FlyableEntry
	local id = world.nextId
	world.nextId += 1
	local entry: FlyableEntry = {
		id = id,
		kind = kind,
		ownerId = ownerId,
		pos = pos,
		vel = vel,
		rot = rot,
		radius = radius,
		gravity = gravity,
		restitution = restitution,
		speedScalar = speedScalar,
		ticksSinceThrown = 0,
		maxLifespanTicks = maxLifespanTicks,
		reverseMode = reverseMode,
		isBattle = isBattle,
		hasHitSomething = false,
		movedToInfinity = false,
		keepAliveTicks = -1,
		targetKartId = 0,
		deleteTicks = -1,
		drivelineIdx = 1,
		bouncePhaseSec = 0.0,
		bandState = 0,
		bandTargetKartId = 0,
		bandAnchorPos = { x = 0, y = 0, z = 0 },
	}
	table.insert(world.entries, entry)
	return entry
end

local function getAlignedRot(owner: KartProxy): Quat
	return owner.alignedRot or owner.rot
end

-- Ported from Bowling::onFireFlyable (src/items/bowling.cpp:L201-L239).
function Flyable.spawnBowling(world: FlyableWorldState, owner: KartProxy, lookBack: boolean): FlyableEntry
	local cfg = ItemTuning.bowling
	local forwardOffset = 0.5 * owner.length + cfg.RADIUS
	local alignedRot = getAlignedRot(owner)
	local _, up, fwd = Math3D.quatBasis(alignedRot)
	local speed = cfg.SPEED
	local launchDir: Vec3
	if lookBack then
		forwardOffset = -forwardOffset
		speed = cfg.SPEED * 2.0 * 2.0
		launchDir = Math3D.scale(fwd, -1.0)
	else
		local base = math.max(owner.speed + cfg.SPEED, cfg.SPEED * cfg.MIN_SPEED_MULT)
		speed = base * 2.0
		launchDir = fwd
	end
	local spawnPos = Math3D.add(owner.pos, Math3D.add(Math3D.scale(fwd, forwardOffset), Math3D.scale(up, cfg.RADIUS)))
	local launchVel = Math3D.scale(launchDir, speed)
	return spawnProjectileBase(
		world,
		"bowling",
		owner.id,
		spawnPos,
		launchVel,
		cloneQuat(alignedRot),
		cfg.RADIUS,
		cfg.GRAVITY,
		cfg.RESTITUTION,
		speed,
		FixedStep.timeToTicks(cfg.LIFESPAN_SEC),
		lookBack,
		false
	)
end

-- Ported from Cake::onFireFlyable (src/items/cake.cpp:L79-L168).
function Flyable.spawnCake(
	world: FlyableWorldState,
	owner: KartProxy,
	karts: { KartProxy },
	lookBack: boolean
): FlyableEntry
	local cfg = ItemTuning.cake
	local forwardOffset = 0.5 * owner.length + cfg.RADIUS
	local speed = cfg.SPEED * (owner.speed / cfg.OWNER_SPEED_REF)
	if owner.speed < 0.0 then
		speed /= cfg.REVERSE_SPEED_DIV
	end
	speed = math.max(1.0, speed + cfg.BASE_SPEED_ADD)
	local upVel = speed / cfg.UP_VEL_DIV

	local _, up, fwd = Math3D.quatBasis(owner.rot)
	local closest, distSq = Flyable.getClosestKart(owner.pos, fwd, owner.id, karts, true, lookBack, cfg.CONE_MAX_DIST)
	local rot = cloneQuat(owner.rot)
	local targetId = 0

	if closest ~= nil and distSq < (cfg.MAX_DISTANCE * cfg.MAX_DISTANCE) and speed > closest.speed then
		targetId = closest.id
		local fireAngle, leadUpVel = Flyable.computeLeadIntercept(
			owner.pos,
			owner.rot,
			closest.pos,
			closest.rot,
			closest.speed,
			speed,
			cfg.GRAVITY,
			forwardOffset
		)
		rot = Math3D.quatNormalize(
			Math3D.quatMul(owner.rot, Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, fireAngle))
		)
		upVel = leadUpVel
	else
		local alignedRot = getAlignedRot(owner)
		rot = if lookBack
			then Math3D.quatNormalize(
				Math3D.quatMul(alignedRot, Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, math.pi))
			)
			else cloneQuat(alignedRot)
	end

	local _, _, aimFwd = Math3D.quatBasis(rot)
	local spawnPos = Math3D.add(owner.pos, Math3D.add(Math3D.scale(aimFwd, forwardOffset), Math3D.scale(up, 0.6)))
	local launchVel = Math3D.add(Math3D.scale(aimFwd, speed), Math3D.scale(up, upVel))

	local entry = spawnProjectileBase(
		world,
		"cake",
		owner.id,
		spawnPos,
		launchVel,
		rot,
		cfg.RADIUS,
		cfg.GRAVITY,
		cfg.RESTITUTION,
		speed,
		-1,
		lookBack,
		false
	)
	entry.targetKartId = targetId
	return entry
end

-- Ported from Plunger::onFireFlyable (src/items/plunger.cpp:L59-L133).
function Flyable.spawnPlunger(
	world: FlyableWorldState,
	owner: KartProxy,
	karts: { KartProxy },
	lookBack: boolean,
	isBattle: boolean?
): FlyableEntry
	local cfg = ItemTuning.plunger
	local forwardOffset = 0.5 * owner.length + cfg.RADIUS
	local plungerSpeed = cfg.SPEED * cfg.SPEED_MULT
	local _, up, fwd = Math3D.quatBasis(owner.rot)
	local closest, distSq =
		Flyable.getClosestKart(owner.pos, fwd, owner.id, karts, true, lookBack, cfg.AIM_MAX_DISTANCE)

	local rot = cloneQuat(owner.rot)
	local upVel = 0.0
	local targetId = 0
	if closest ~= nil and distSq < (cfg.AIM_MAX_DISTANCE * cfg.AIM_MAX_DISTANCE) then
		targetId = closest.id
		local fireAngle, leadUp = Flyable.computeLeadIntercept(
			owner.pos,
			owner.rot,
			closest.pos,
			closest.rot,
			closest.speed,
			plungerSpeed,
			0.0,
			forwardOffset
		)
		rot = Math3D.quatNormalize(
			Math3D.quatMul(owner.rot, Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, fireAngle))
		)
		upVel = leadUp
	else
		local alignedRot = getAlignedRot(owner)
		rot = if lookBack
			then Math3D.quatNormalize(
				Math3D.quatMul(alignedRot, Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, math.pi))
			)
			else cloneQuat(alignedRot)
	end

	local _, _, aimFwd = Math3D.quatBasis(rot)
	local spawnPos = Math3D.add(owner.pos, Math3D.add(Math3D.scale(aimFwd, forwardOffset), Math3D.scale(up, 0.5)))
	local launchVel = Math3D.add(Math3D.scale(aimFwd, plungerSpeed), Math3D.scale(up, upVel))

	local battleMode = isBattle == true
	local entry = spawnProjectileBase(
		world,
		"plunger",
		owner.id,
		spawnPos,
		launchVel,
		rot,
		cfg.RADIUS,
		0.0,
		0.5,
		plungerSpeed,
		-1,
		lookBack,
		battleMode
	)
	entry.targetKartId = targetId
	if not (lookBack or battleMode) then
		entry.bandState = 1 -- RB_TO_PLUNGER
	end
	return entry
end

local function selectRubberBallTarget(ownerId: number, karts: { KartProxy }): (KartProxy?, number)
	local rank1: KartProxy? = nil
	local bestRank = math.huge
	for _, k in karts do
		if k.rank < bestRank then
			bestRank = k.rank
			rank1 = k
		end
	end
	if rank1 == nil or rank1.id == ownerId then
		return rank1, FixedStep.timeToTicks(ItemTuning.rubberBall.DELETE_TIME_SEC)
	end
	return rank1, -1
end

local function findNearestDrivelineIdx(pos: Vec3, centers: { DrivelinePoint }?): number
	if centers == nil or #centers == 0 then
		return 1
	end
	local n = #centers
	local bestIdx = 1
	local bestDistSq = math.huge
	for i, c in centers do
		local dx = c.x - pos.x
		local dz = c.z - pos.z
		local d2 = dx * dx + dz * dz
		if d2 < bestDistSq then
			bestDistSq = d2
			bestIdx = i
		end
	end
	-- Advance to the next waypoint along the closed loop when right beside a center
	return (bestIdx % n) + 1
end

-- Ported from RubberBall::RubberBall & computeTarget (src/items/rubber_ball.cpp:L96-L226).
function Flyable.spawnRubberBall(
	world: FlyableWorldState,
	owner: KartProxy,
	karts: { KartProxy },
	drivelineCenters: { DrivelinePoint }?
): FlyableEntry
	local cfg = ItemTuning.rubberBall
	local target, delTicks = selectRubberBallTarget(owner.id, karts)
	local forwardOffset = 0.5 * owner.length + cfg.RADIUS
	local alignedRot = getAlignedRot(owner)
	local _, up, fwd = Math3D.quatBasis(alignedRot)
	local spawnPos = Math3D.add(owner.pos, Math3D.add(Math3D.scale(fwd, forwardOffset), Math3D.scale(up, 0.8)))
	local initSpeed = math.max(cfg.SPEED, owner.baseMaxSpeed + cfg.MIN_SPEED_OFFSET)
	local launchVel = Math3D.scale(fwd, initSpeed)

	local entry = spawnProjectileBase(
		world,
		"rubber_ball",
		owner.id,
		spawnPos,
		launchVel,
		cloneQuat(alignedRot),
		cfg.RADIUS,
		0.0,
		0.0,
		initSpeed,
		-1,
		false,
		false
	)
	entry.targetKartId = if target ~= nil then target.id else 0
	entry.deleteTicks = delTicks
	entry.drivelineIdx = findNearestDrivelineIdx(spawnPos, drivelineCenters)
	return entry
end

local function triggerExplosionHit(
	entry: FlyableEntry,
	directKart: KartProxy?,
	karts: { KartProxy },
	secondaryHits: boolean,
	worldTicks: number
)
	for _, k in karts do
		if not secondaryHits and k ~= directKart then
			continue
		end
		local isDirect = (k == directKart)
		if not isDirect and k.id == entry.ownerId then
			continue
		end
		-- ExplosionAnimation::create (explosion_animation.cpp:L50-L61): invulnerability, then the
		-- victim's own explosion radius, then the shield.
		local radius = k.explosionRadius or ItemTuning.bomb.RADIUS
		if isDirect or Math3D.lenSq(Math3D.sub(k.pos, entry.pos)) <= radius * radius then
			if k.isShielded and not k.isInvulnerable and not k.isInAnimation then
				-- Kart::isShielded is type-based upstream, so a second blast in the same step is
				-- absorbed by the same shield (kart.cpp:L1275-L1313).
				k.onShieldHit()
			else
				k.onExplode(isDirect, worldTicks)
			end
		end
	end
end

local function resolveProjectileKartHit(
	entry: FlyableEntry,
	kart: KartProxy,
	karts: { KartProxy },
	worldTicks: number
): boolean
	if entry.hasHitSomething or isOwnerImmune(entry, kart.id) then
		return false
	end

	if entry.kind == "bowling" then
		entry.hasHitSomething = true
		if kart.isShielded then
			kart.onShieldHit() -- Shield absorbs impact and drops bubblegum (bowling.cpp:L160-L163)
		else
			triggerExplosionHit(entry, kart, karts, false, worldTicks)
		end
		return true
	elseif entry.kind == "cake" then
		entry.hasHitSomething = true
		if kart.isShielded then
			kart.onShieldHit() -- cake.cpp:L67-L70
		else
			triggerExplosionHit(entry, kart, karts, true, worldTicks)
		end
		return true
	elseif entry.kind == "rubber_ball" then
		if kart.id ~= entry.targetKartId then
			-- Non-target kart en route gets squashed or detonates active bomb (rubber_ball.cpp:L861-L872)
			local cfg = ItemTuning.rubberBall
			if kart.hasBomb then
				kart.onExplode(true, worldTicks)
			else
				kart.onSquash(cfg.SQUASH_DURATION_SEC, cfg.SQUASH_SLOWDOWN, worldTicks)
			end
			return false
		end
		entry.hasHitSomething = true
		if kart.isShielded then
			-- rubber_ball.cpp:L876-L878: consume the shield, remove the ball, no explosion
			kart.onShieldHit()
		else
			triggerExplosionHit(entry, kart, karts, true, worldTicks)
		end
		return true
	elseif entry.kind == "plunger" then
		if entry.movedToInfinity then
			return false
		end
		if entry.reverseMode or entry.isBattle then
			kart.onPlungerFace()
			entry.movedToInfinity = true
			entry.hasHitSomething = true
			return true
		else
			entry.keepAliveTicks = FixedStep.timeToTicks(ItemTuning.plunger.BAND_DURATION_SEC)
			entry.movedToInfinity = true
			if kart.isShielded then
				kart.onExplode(true, worldTicks)
				entry.keepAliveTicks = 0
				entry.hasHitSomething = true
			else
				entry.bandState = 2 -- RB_TO_KART
				entry.bandTargetKartId = kart.id
			end
			return true
		end
	end
	return false
end

local function updateRubberBand(entry: FlyableEntry, karts: { KartProxy })
	if entry.bandState == 0 then
		return
	end
	local owner = findKartById(karts, entry.ownerId)
	if owner == nil then
		entry.keepAliveTicks = 0
		entry.hasHitSomething = true
		return
	end

	local endPos = entry.pos
	local hitKart: KartProxy? = nil
	if entry.bandState == 2 then
		hitKart = findKartById(karts, entry.bandTargetKartId)
		if hitKart ~= nil then
			endPos = hitKart.pos
		else
			entry.keepAliveTicks = 0
			entry.hasHitSomething = true
			return
		end
	elseif entry.bandState == 3 then
		endPos = entry.bandAnchorPos
	end

	local diff = Math3D.sub(endPos, owner.pos)
	local distSq = Math3D.lenSq(diff)
	local maxLen = ItemTuning.plunger.BAND_MAX_LENGTH
	if distSq > maxLen * maxLen then
		entry.keepAliveTicks = 0
		entry.hasHitSomething = true
		return
	end
	if entry.bandState == 3 and distSq < (ItemTuning.plunger.BAND_TRACK_SNAP_DIST ^ 2) then
		entry.keepAliveTicks = 0
		entry.hasHitSomething = true
		return
	end

	if entry.bandState == 2 or entry.bandState == 3 then
		local dir = Math3D.normalize(diff, { x = 0, y = 0, z = 1 })
		local pull = Math3D.scale(dir, ItemTuning.plunger.BAND_FORCE)
		owner.onRubberBandPull(pull, true)
		if hitKart ~= nil then
			hitKart.onRubberBandPull(Math3D.scale(pull, -1.0), false)
		end
	end
end

-- Ported from RubberBall::updatePhysics (rubber_ball.cpp:L415-L830).
local function stepRubberBall(
	entry: FlyableEntry,
	karts: { KartProxy },
	worldQuery: any?,
	dt: number,
	drivelineCenters: { DrivelinePoint }?
)
	local cfg = ItemTuning.rubberBall
	local target = findKartById(karts, entry.targetKartId)
	local distToTarget = if target ~= nil then Math3D.len(Math3D.sub(target.pos, entry.pos)) else 0.0

	-- Dynamic catch-up speed scaling with target distance (rubber_ball.cpp:L555-L580)
	local baseMax = if target ~= nil then target.baseMaxSpeed else 25.0
	local weight = math.clamp(
		(cfg.MAX_OFFSET_DISTANCE - distToTarget) / (cfg.MAX_OFFSET_DISTANCE - cfg.MIN_OFFSET_DISTANCE),
		0.0,
		1.0
	)
	local offset = weight * cfg.MIN_SPEED_OFFSET + (1.0 - weight) * cfg.MAX_SPEED_OFFSET
	local desiredSpeed = baseMax + offset
	entry.speedScalar = desiredSpeed

	-- Determine steer aim point: direct target homing inside TARGET_DISTANCE (15m), else next driveline quad center
	local aimPoint: Vec3
	if target ~= nil and (distToTarget < cfg.TARGET_DISTANCE or drivelineCenters == nil or #drivelineCenters == 0) then
		aimPoint = target.pos
	else
		local centers = drivelineCenters :: { DrivelinePoint }
		local nCenters = #centers
		local currIdx = ((entry.drivelineIdx - 1) % nCenters) + 1
		local nextIdx = (currIdx % nCenters) + 1
		local wp = centers[currIdx]
		local wpNext = centers[nextIdx]
		local dxWp = wp.x - entry.pos.x
		local dzWp = wp.z - entry.pos.z
		local segX = wpNext.x - wp.x
		local segZ = wpNext.z - wp.z
		local passedPlane = ((entry.pos.x - wp.x) * segX + (entry.pos.z - wp.z) * segZ) > 0.0
		if (dxWp * dxWp + dzWp * dzWp) < (18.0 * 18.0) or passedPlane then
			currIdx = nextIdx
			entry.drivelineIdx = currIdx
		end
		wp = centers[currIdx]
		aimPoint = { x = wp.x, y = entry.pos.y, z = wp.z }
	end

	local flatCur = Math3D.normalize({ x = entry.vel.x, y = 0, z = entry.vel.z }, { x = 0, y = 0, z = 1 })
	local flatDes = Math3D.normalize({ x = aimPoint.x - entry.pos.x, y = 0, z = aimPoint.z - entry.pos.z }, flatCur)
	local curYaw = math.atan2(flatCur.x, flatCur.z)
	local desYaw = math.atan2(flatDes.x, flatDes.z)
	local dYaw = (desYaw - curYaw + math.pi) % (2.0 * math.pi) - math.pi
	local maxTurn = cfg.TARGET_MAX_ANGLE_RAD * dt
	local nextYaw = curYaw + math.clamp(dYaw, -maxTurn, maxTurn)

	-- Parabolic ping-pong height oscillation (rubber_ball.cpp:L710-L745)
	local fastPing = target ~= nil and distToTarget < cfg.FAST_PING_DISTANCE
	local heightCap = cfg.MAX_HEIGHT
	local period = cfg.INTERVAL_SEC
	if fastPing then
		heightCap = math.min(cfg.MAX_HEIGHT, 0.5 * math.sqrt(math.max(0.04, distToTarget)))
		period = math.max(0.1, heightCap / 10.0)
	end
	local lastFrac = (entry.bouncePhaseSec % period) / period
	local lastGroundY = entry.pos.y - entry.radius * 0.5 - heightCap * 4.0 * lastFrac * (1.0 - lastFrac)
	entry.bouncePhaseSec = (entry.bouncePhaseSec + dt) % period
	local tNorm = entry.bouncePhaseSec / period
	local bounceFrac = 4.0 * tNorm * (1.0 - tNorm)
	local groundY = 0.0
	if worldQuery ~= nil and type(worldQuery.raycast) == "function" then
		local hit = worldQuery.raycast(
			{ x = entry.pos.x, y = entry.pos.y + 4.0, z = entry.pos.z },
			{ x = 0, y = -1, z = 0 },
			cfg.GROUND_RAY_LENGTH
		)
		-- A miss keeps the last terrain hit point (terrain_info.cpp:L99-L107, triangle_mesh.cpp:L383-L407)
		groundY = if hit ~= nil then hit.point.y else lastGroundY
	end

	entry.vel = { x = math.sin(nextYaw) * desiredSpeed, y = 0.0, z = math.cos(nextYaw) * desiredSpeed }
	entry.pos.x += entry.vel.x * dt
	entry.pos.z += entry.vel.z * dt
	entry.pos.y = groundY + entry.radius * 0.5 + heightCap * bounceFrac
end

local function clipSlabAxis(
	p0: number,
	d: number,
	minB: number,
	maxB: number,
	tMin: number,
	tMax: number
): (boolean, number, number)
	if math.abs(d) < 1e-12 then
		if p0 < minB or p0 > maxB then
			return false, tMin, tMax
		end
		return true, tMin, tMax
	end
	local invD = 1.0 / d
	local t0 = (minB - p0) * invD
	local t1 = (maxB - p0) * invD
	if t0 > t1 then
		t0, t1 = t1, t0
	end
	local nMin = if t0 > tMin then t0 else tMin
	local nMax = if t1 < tMax then t1 else tMax
	return nMin <= nMax, nMin, nMax
end

-- Analytic swept segment [0, 1] vs axis-aligned box [-h, h] expanded by sphere radius (exact piecewise-quadratic distance).
function Flyable.segmentIntersectsExpandedOBB(p0: Vec3, p1: Vec3, halfExtents: Vec3, radius: number): (boolean, number)
	local dx = p1.x - p0.x
	local dy = p1.y - p0.y
	local dz = p1.z - p0.z
	local hx, hy, hz = halfExtents.x, halfExtents.y, halfExtents.z
	local r = math.max(0.0, radius)

	local ok, tMin, tMax = clipSlabAxis(p0.x, dx, -hx - r, hx + r, 0.0, 1.0)
	if not ok then
		return false, math.huge
	end
	ok, tMin, tMax = clipSlabAxis(p0.y, dy, -hy - r, hy + r, tMin, tMax)
	if not ok then
		return false, math.huge
	end
	ok, tMin, tMax = clipSlabAxis(p0.z, dz, -hz - r, hz + r, tMin, tMax)
	if not ok then
		return false, math.huge
	end

	local ts = { tMin, tMax }
	local function addBreaks(p: number, d: number, h: number)
		if math.abs(d) > 1e-12 then
			local tNeg = (-h - p) / d
			if tNeg > tMin + 1e-12 and tNeg < tMax - 1e-12 then
				table.insert(ts, tNeg)
			end
			local tPos = (h - p) / d
			if tPos > tMin + 1e-12 and tPos < tMax - 1e-12 then
				table.insert(ts, tPos)
			end
		end
	end
	addBreaks(p0.x, dx, hx)
	addBreaks(p0.y, dy, hy)
	addBreaks(p0.z, dz, hz)
	table.sort(ts)

	local rSq = r * r + 1e-9
	for idx = 1, #ts - 1 do
		local ta = ts[idx]
		local tb = ts[idx + 1]
		if tb - ta < 1e-12 then
			local px = p0.x + dx * ta
			local py = p0.y + dy * ta
			local pz = p0.z + dz * ta
			local ex = px - math.clamp(px, -hx, hx)
			local ey = py - math.clamp(py, -hy, hy)
			local ez = pz - math.clamp(pz, -hz, hz)
			if (ex * ex + ey * ey + ez * ez) <= rSq then
				return true, ta
			end
			continue
		end
		local tm = 0.5 * (ta + tb)
		local A, B, C = 0.0, 0.0, 0.0
		local function accumAxis(p: number, d: number, h: number)
			local pm = p + d * tm
			if pm < -h then
				local off = p + h
				A += d * d
				B += 2.0 * off * d
				C += off * off
			elseif pm > h then
				local off = p - h
				A += d * d
				B += 2.0 * off * d
				C += off * off
			end
		end
		accumAxis(p0.x, dx, hx)
		accumAxis(p0.y, dy, hy)
		accumAxis(p0.z, dz, hz)

		local tStar = if A > 1e-12 then math.clamp(-B / (2.0 * A), ta, tb) else ta
		local minD2 = A * tStar * tStar + B * tStar + C
		if minD2 <= rSq then
			local d2a = A * ta * ta + B * ta + C
			if d2a <= rSq then
				return true, ta
			end
			if A > 1e-12 then
				local disc = math.max(0.0, B * B - 4.0 * A * (C - rSq))
				local tEntry = math.clamp((-B - math.sqrt(disc)) / (2.0 * A), ta, tb)
				return true, tEntry
			end
			return true, tStar
		end
	end

	return false, math.huge
end

-- Earliest time of impact in [0, 1] between two flyables moving linearly over one step.
-- Swept in the relative frame so a fast plunger or bowling ball cannot tunnel through a basketball.
-- Divergence: Bullet only tests end-of-step overlap, and cylinders are approximated by their
-- circumscribing box (docs/divergences.md).
function Flyable.sweptPairContact(a: FlyableEntry, b: FlyableEntry, prevA: Vec3, prevB: Vec3): (boolean, number)
	local sa = ItemTuning.flyableShapes[a.kind]
	local sb = ItemTuning.flyableShapes[b.kind]
	local p0 = Math3D.sub(prevB, prevA)
	local p1 = Math3D.sub(b.pos, a.pos)

	if sa.shape == "sphere" and sb.shape == "sphere" then
		local radius = sa.radius + sb.radius
		local d = Math3D.sub(p1, p0)
		local qc = Math3D.lenSq(p0) - radius * radius
		if qc <= 0.0 then
			return true, 0.0
		end
		local qa = Math3D.lenSq(d)
		if qa < 1e-12 then
			return false, math.huge
		end
		local qb = 2.0 * Math3D.dot(p0, d)
		local disc = qb * qb - 4.0 * qa * qc
		if disc < 0.0 then
			return false, math.huge
		end
		local t = (-qb - math.sqrt(disc)) / (2.0 * qa)
		if t < 0.0 or t > 1.0 then
			return false, math.huge
		end
		return true, t
	end

	local box = sa
	local other = sb
	if sa.shape == "sphere" then
		box = sb
		other = sa
	end
	-- The box is symmetric about the origin, so the sign of the relative path does not matter
	local half = { x = box.radius, y = box.halfHeight, z = box.radius }
	return Flyable.segmentIntersectsExpandedOBB(p0, p1, half, other.radius)
end

local function emitDestroyEffect(world: FlyableWorldState, entry: FlyableEntry, sfxId: string?)
	if entry.kind == "plunger" then
		return -- Plunger::getHitEffect returns NULL (plunger.hpp:L68)
	end
	if world.cancelEffects == nil then
		world.cancelEffects = {}
	end
	table.insert(world.cancelEffects :: { CancelEffect }, {
		id = entry.id,
		kind = entry.kind,
		pos = cloneVec3(entry.pos),
		sfxId = sfxId,
	})
end

local function defaultHitSfx(kind: FlyableKind): string
	return if kind == "bowling" then "crash" else "explosion"
end

-- One side of a flyable-vs-flyable pair: Flyable::hit(NULL) (physics.cpp:L405-L411).
local function resolveFlyablePairSide(
	world: FlyableWorldState,
	entry: FlyableEntry,
	contactPos: Vec3,
	karts: { KartProxy },
	worldTicks: number
)
	if entry.hasHitSomething then
		return
	end
	if entry.kind == "plunger" then
		-- Plunger::hit (plunger.cpp:L194-L243)
		if entry.movedToInfinity then
			return
		end
		entry.pos = cloneVec3(contactPos)
		entry.movedToInfinity = true
		if entry.reverseMode or entry.isBattle then
			entry.keepAliveTicks = 0
		else
			entry.keepAliveTicks = FixedStep.timeToTicks(ItemTuning.plunger.BAND_DURATION_SEC)
			entry.bandState = 3 -- RB_TO_TRACK
			entry.bandAnchorPos = cloneVec3(contactPos)
		end
		return
	end

	entry.pos = cloneVec3(contactPos)
	entry.hasHitSomething = true
	if entry.kind ~= "bowling" then
		-- Cake::hit / RubberBall::hit (NULL) -> explode(NULL) with secondary hits
		-- (cake.cpp:L62-L76, rubber_ball.cpp:L873-L883). Bowling explodes with secondary_hits=false,
		-- which affects no kart (bowling.cpp:L165-L169).
		triggerExplosionHit(entry, nil, karts, true, worldTicks)
	end
	emitDestroyEffect(world, entry, defaultHitSfx(entry.kind))
end

type Contact = {
	tHit: number,
	order: number,
	eventType: number, -- 0 = kart, 1 = flyable pair
	a: FlyableEntry,
	idB: number,
	kart: KartProxy?,
	b: FlyableEntry?,
}

-- Advance all active Flyables by one 120 Hz fixed step (server & client prediction parity).
-- Order follows World::update: all projectiles move, then all collisions resolve (world.cpp:L1215-L1219).
function Flyable.step(
	world: FlyableWorldState,
	karts: { KartProxy },
	worldQuery: any?,
	dt: number,
	drivelineCenters: { DrivelinePoint }?,
	worldTicks: number?
)
	local ticksNow = worldTicks or 0
	local prevPosById: { [number]: Vec3 } = {}

	-- Phase A: lifetimes, motion and track hits
	for i = #world.entries, 1, -1 do
		local entry = world.entries[i]
		entry.ticksSinceThrown += 1

		-- 1. Plunger keep-alive rubber-band mode
		if entry.kind == "plunger" and entry.keepAliveTicks >= 0 then
			entry.keepAliveTicks -= 1
			if entry.keepAliveTicks <= 0 then
				entry.hasHitSomething = true
				table.remove(world.entries, i)
				continue
			end
			updateRubberBand(entry, karts)
			if entry.hasHitSomething then
				table.remove(world.entries, i)
			end
			continue
		end

		if entry.kind == "rubber_ball" and entry.deleteTicks > 0 then
			entry.deleteTicks -= 1
			if entry.deleteTicks <= 0 then
				entry.hasHitSomething = true
				emitDestroyEffect(world, entry, defaultHitSfx(entry.kind))
				table.remove(world.entries, i)
				continue
			end
		end

		if entry.maxLifespanTicks > -1 and entry.ticksSinceThrown > entry.maxLifespanTicks then
			entry.hasHitSomething = true
			emitDestroyEffect(world, entry, defaultHitSfx(entry.kind))
			table.remove(world.entries, i)
			continue
		end

		-- 2. Motion update
		local prevBallPos = cloneVec3(entry.pos)
		prevPosById[entry.id] = prevBallPos
		if entry.kind == "rubber_ball" then
			stepRubberBall(entry, karts, worldQuery, dt, drivelineCenters)
		else
			-- Bowling attraction to closest kart within 25m and 1.3 rad (bowling.cpp:L88-L101)
			if entry.kind == "bowling" then
				local bCfg = ItemTuning.bowling
				local fwdDir = Math3D.normalize(entry.vel, { x = 0, y = 0, z = 1 })
				local closest, distSq =
					Flyable.getClosestKart(entry.pos, fwdDir, entry.ownerId, karts, false, false, bCfg.MAX_DISTANCE)
				if closest ~= nil and distSq < (bCfg.MAX_DISTANCE * bCfg.MAX_DISTANCE) then
					local toTarget = Math3D.sub(closest.pos, entry.pos)
					local dir = Math3D.normalize(toTarget, fwdDir)
					local cosA = math.clamp(Math3D.dot(fwdDir, dir), -1.0, 1.0)
					if math.acos(cosA) < bCfg.MAX_ATTRACTION_ANGLE_RAD then
						local accel = (bCfg.FORCE_TO_TARGET / bCfg.MASS) * dt
						entry.vel = Math3D.add(entry.vel, Math3D.scale(dir, accel))
					end
				end
			end

			entry.vel.y -= entry.gravity * dt
			local hitObstacle = false
			local hitPoint: Vec3? = nil

			if entry.kind == "bowling" then
				-- Separate horizontal wall cast + downward ground snap so rolling bowling balls
				-- bounce cleanly off vertical walls and never sink through thin track meshes.
				local hDelta: Vec3 = { x = entry.vel.x * dt, y = 0.0, z = entry.vel.z * dt }
				local hDist = Math3D.len(hDelta)
				if worldQuery ~= nil and type(worldQuery.raycast) == "function" and hDist > 1e-6 then
					local hDir = Math3D.scale(hDelta, 1.0 / hDist)
					local wHit = worldQuery.raycast(entry.pos, hDir, hDist + entry.radius)
					if wHit ~= nil and wHit.materialName ~= "oasis-water.png" then
						local n = Math3D.normalize(wHit.normal, { x = 0, y = 1, z = 0 })
						if n.y < 0.5 then
							-- Wall or steep obstacle: bounce with restitution
							entry.pos = Math3D.add(wHit.point, Math3D.scale(n, entry.radius + 0.02))
							local vn = Math3D.dot(entry.vel, n)
							if vn < 0 then
								entry.vel = Math3D.sub(entry.vel, Math3D.scale(n, (1.0 + entry.restitution) * vn))
							end
						else
							-- Drivable upward slope ahead: advance smoothly over it
							entry.pos.x += hDelta.x
							entry.pos.z += hDelta.z
						end
					else
						entry.pos.x += hDelta.x
						entry.pos.z += hDelta.z
					end
				else
					entry.pos.x += hDelta.x
					entry.pos.z += hDelta.z
				end

				entry.pos.y += entry.vel.y * dt
				if worldQuery ~= nil and type(worldQuery.raycast) == "function" then
					local castTopY = math.max(prevBallPos.y, entry.pos.y) + entry.radius + 0.5
					local castLen = (castTopY - entry.pos.y) + entry.radius + 0.6
					local gHit = worldQuery.raycast(
						{ x = entry.pos.x, y = castTopY, z = entry.pos.z },
						{ x = 0, y = -1, z = 0 },
						castLen
					)
					if gHit ~= nil and gHit.materialName ~= "oasis-water.png" then
						local floorY = gHit.point.y + entry.radius
						if entry.pos.y <= floorY + 0.01 then
							local gMat = gHit.materialName
							if gMat == "seabed.jpg" or gMat == "transparence2.png" or gMat == "water_light.png" then
								entry.hasHitSomething = true
							else
								entry.pos.y = floorY
								if entry.vel.y < 0.0 then
									entry.vel.y = if math.abs(entry.vel.y) < 1.5
										then 0.0
										else -entry.vel.y * entry.restitution
								end
							end
						end
					end
				elseif entry.pos.y < entry.radius then
					entry.pos.y = entry.radius
					if entry.vel.y < 0.0 then
						entry.vel.y = if math.abs(entry.vel.y) < 1.5 then 0.0 else -entry.vel.y * entry.restitution
					end
				end
			else
				local delta = Math3D.scale(entry.vel, dt)
				local dist = Math3D.len(delta)
				if worldQuery ~= nil and type(worldQuery.raycast) == "function" and dist > 1e-6 then
					local dir = Math3D.scale(delta, 1.0 / dist)
					local hit = worldQuery.raycast(entry.pos, dir, dist + entry.radius)
					if hit ~= nil and hit.materialName ~= "oasis-water.png" then
						local n = Math3D.normalize(hit.normal, { x = 0, y = 1, z = 0 })
						entry.pos = Math3D.add(hit.point, Math3D.scale(n, entry.radius + 0.02))
						hitPoint = hit.point
						if entry.kind == "plunger" and not entry.reverseMode and not entry.isBattle then
							hitObstacle = true
						elseif entry.kind == "cake" then
							-- Cake::hitTrack() -> hit(NULL) -> explode(NULL, NULL, secondary_hits=true)
							-- (cake.hpp:L55-L60, cake.cpp:L62-L76, flyable.cpp:L571-L625)
							entry.hasHitSomething = true
							triggerExplosionHit(entry, nil, karts, true, ticksNow)
						else
							local vn = Math3D.dot(entry.vel, n)
							if vn < 0 then
								entry.vel = Math3D.sub(entry.vel, Math3D.scale(n, (1.0 + entry.restitution) * vn))
							end
						end
					else
						entry.pos = Math3D.add(entry.pos, delta)
					end
				else
					entry.pos = Math3D.add(entry.pos, delta)
					if entry.pos.y < entry.radius then
						entry.pos.y = entry.radius
						if entry.kind == "cake" then
							entry.hasHitSomething = true
							triggerExplosionHit(entry, nil, karts, true, ticksNow)
						elseif entry.vel.y < 0 then
							entry.vel.y = -entry.vel.y * entry.restitution
						end
					end
				end
			end

			if hitObstacle and entry.kind == "plunger" and hitPoint ~= nil then
				entry.keepAliveTicks = FixedStep.timeToTicks(ItemTuning.plunger.BAND_DURATION_SEC)
				entry.movedToInfinity = true
				entry.bandState = 3 -- RB_TO_TRACK
				entry.bandAnchorPos = cloneVec3(hitPoint)
			end
		end

		-- Out-of-bounds cleanup (flyable.cpp:L474-L479); spacious enough for sandtrack (y ~ -140m, +-800m XZ)
		if math.abs(entry.pos.x) > 2000.0 or math.abs(entry.pos.z) > 2000.0 or entry.pos.y < -500.0 then
			table.remove(world.entries, i)
			continue
		end

		if entry.kind == "plunger" and entry.bandState == 1 then
			updateRubberBand(entry, karts)
		end

		-- Track hits and water destroy the projectile before any collision this step
		if entry.hasHitSomething then
			emitDestroyEffect(world, entry, defaultHitSfx(entry.kind))
			table.remove(world.entries, i)
		end
	end

	-- Phase B: gather every contact of this step, iterating in stable flyable-id order
	local active: { FlyableEntry } = {}
	for _, entry in world.entries do
		if not entry.movedToInfinity then
			table.insert(active, entry)
		end
	end
	table.sort(active, function(a: FlyableEntry, b: FlyableEntry): boolean
		return a.id < b.id
	end)

	local contacts: { Contact } = {}
	for idxA, a in active do
		local prevA = prevPosById[a.id] or a.pos

		-- Analytic relative swept segment vs 3D kart chassis OBB expanded by the flyable radius
		for _, k in karts do
			if isOwnerImmune(a, k.id) then
				continue
			end
			local kHalfX = 0.5 * (k.width or 0.85)
			local kHalfY = 0.5 * (k.height or 0.75)
			local kHalfZ = 0.5 * k.length
			local _, kUp, _ = Math3D.quatBasis(k.rot)
			local upHalf = Math3D.scale(kUp, kHalfY)
			local kPrev = k.prevPos or k.pos
			local kCenterPrev = Math3D.add(kPrev, upHalf)
			local kCenterCurr = Math3D.add(k.pos, upHalf)
			local invKRot = Math3D.quatConjugate(k.rot)
			local p0 = Math3D.quatRotateVec(invKRot, Math3D.sub(prevA, kCenterPrev))
			local p1 = Math3D.quatRotateVec(invKRot, Math3D.sub(a.pos, kCenterCurr))

			local hitKart, tHit =
				Flyable.segmentIntersectsExpandedOBB(p0, p1, { x = kHalfX, y = kHalfY, z = kHalfZ }, a.radius)
			if hitKart then
				table.insert(contacts, {
					tHit = tHit,
					order = math.floor(tHit * 1e6 + 0.5),
					eventType = 0,
					a = a,
					idB = k.id,
					kart = k,
				})
			end
		end

		for idxB = idxA + 1, #active do
			local b = active[idxB]
			local hit, tHit = Flyable.sweptPairContact(a, b, prevA, prevPosById[b.id] or b.pos)
			if hit then
				table.insert(contacts, {
					tHit = tHit,
					order = math.floor(tHit * 1e6 + 0.5),
					eventType = 1,
					a = a,
					idB = b.id,
					b = b,
				})
			end
		end
	end

	-- Phase C: resolve in time order
	table.sort(contacts, function(x: Contact, y: Contact): boolean
		if x.order ~= y.order then
			return x.order < y.order
		end
		if x.eventType ~= y.eventType then
			return x.eventType < y.eventType
		end
		if x.a.id ~= y.a.id then
			return x.a.id < y.a.id
		end
		return x.idB < y.idB
	end)

	-- Contact positions come from the pre-resolution paths, which resolution overwrites
	local endPosById: { [number]: Vec3 } = {}
	for _, entry in active do
		endPosById[entry.id] = cloneVec3(entry.pos)
	end
	local function posAt(entry: FlyableEntry, t: number): Vec3
		local endPos = endPosById[entry.id]
		local prev = prevPosById[entry.id] or endPos
		return Math3D.add(prev, Math3D.scale(Math3D.sub(endPos, prev), t))
	end

	for _, contact in contacts do
		local a = contact.a
		local kart = contact.kart
		local b = contact.b
		if kart ~= nil then
			local shielded = kart.isShielded
			local directExplodes = not (shielded or kart.isInvulnerable or kart.isInAnimation)
			if resolveProjectileKartHit(a, kart, karts, ticksNow) and a.hasHitSomething then
				local sfxId: string? = defaultHitSfx(a.kind)
				if a.kind == "bowling" then
					-- bowling.cpp:L195-L197: "strike" only when a kart was actually hit
					sfxId = if shielded then "crash" else "strike"
				elseif directExplodes then
					sfxId = nil -- the kart's own explosion transition already plays "explosion"
				end
				emitDestroyEffect(world, a, sfxId)
			end
		elseif b ~= nil then
			local contactA = posAt(a, contact.tHit)
			local contactB = posAt(b, contact.tHit)
			resolveFlyablePairSide(world, a, contactA, karts, ticksNow)
			resolveFlyablePairSide(world, b, contactB, karts, ticksNow)
		end
	end

	for i = #world.entries, 1, -1 do
		if world.entries[i].hasHitSomething then
			table.remove(world.entries, i)
		end
	end
end

function Flyable.captureSnapshot(world: FlyableWorldState): FlyableSnapshot
	local list: { NetFlyableEntry } = table.create(#world.entries)
	for _, e in world.entries do
		table.insert(list, {
			id = e.id,
			kind = e.kind,
			ownerId = e.ownerId,
			pos = { e.pos.x, e.pos.y, e.pos.z },
			vel = { e.vel.x, e.vel.y, e.vel.z },
			rot = { e.rot.w, e.rot.x, e.rot.y, e.rot.z },
			radius = e.radius,
			gravity = e.gravity,
			restitution = e.restitution,
			speedScalar = e.speedScalar,
			ticksSinceThrown = e.ticksSinceThrown,
			maxLifespanTicks = e.maxLifespanTicks,
			reverseMode = e.reverseMode,
			isBattle = e.isBattle,
			hasHitSomething = e.hasHitSomething,
			movedToInfinity = e.movedToInfinity,
			keepAliveTicks = e.keepAliveTicks,
			targetKartId = e.targetKartId,
			deleteTicks = e.deleteTicks,
			drivelineIdx = e.drivelineIdx,
			bouncePhaseSec = e.bouncePhaseSec,
			bandState = e.bandState,
			bandTargetKartId = e.bandTargetKartId,
			bandAnchorPos = { e.bandAnchorPos.x, e.bandAnchorPos.y, e.bandAnchorPos.z },
		})
	end
	return {
		nextId = world.nextId,
		entries = list,
	}
end

function Flyable.applySnapshot(world: FlyableWorldState, snap: FlyableSnapshot)
	world.nextId = snap.nextId
	local restored: { FlyableEntry } = table.create(#snap.entries)
	for _, n in snap.entries do
		table.insert(restored, {
			id = n.id,
			kind = n.kind,
			ownerId = n.ownerId,
			pos = { x = n.pos[1], y = n.pos[2], z = n.pos[3] },
			vel = { x = n.vel[1], y = n.vel[2], z = n.vel[3] },
			rot = { w = n.rot[1], x = n.rot[2], y = n.rot[3], z = n.rot[4] },
			radius = n.radius,
			gravity = n.gravity,
			restitution = n.restitution,
			speedScalar = n.speedScalar,
			ticksSinceThrown = n.ticksSinceThrown,
			maxLifespanTicks = n.maxLifespanTicks,
			reverseMode = n.reverseMode,
			isBattle = n.isBattle,
			hasHitSomething = n.hasHitSomething,
			movedToInfinity = n.movedToInfinity,
			keepAliveTicks = n.keepAliveTicks,
			targetKartId = n.targetKartId,
			deleteTicks = n.deleteTicks,
			drivelineIdx = n.drivelineIdx,
			bouncePhaseSec = n.bouncePhaseSec,
			bandState = n.bandState,
			bandTargetKartId = n.bandTargetKartId,
			bandAnchorPos = { x = n.bandAnchorPos[1], y = n.bandAnchorPos[2], z = n.bandAnchorPos[3] },
		})
	end
	world.entries = restored
end

return table.freeze(Flyable)
