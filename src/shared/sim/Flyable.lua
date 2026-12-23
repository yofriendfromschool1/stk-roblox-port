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
local RubberBallPath = require("./RubberBallPath")
local SurfaceMaterials = require("../track/SurfaceMaterials")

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
	team: number?,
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
	-- rubber_ball.cpp:L201 skips karts that finished the race (hasFinishedRace) when choosing a target
	finished: boolean?,
	baseMaxSpeed: number,
	isInvulnerable: boolean,
	isInAnimation: boolean,
	isShielded: boolean,
	hasBomb: boolean,
	explosionRadius: number?, -- kart_characteristics.xml:L301, L374-L399
	-- `hitterId` is the world id of the kart that owns the flyable (flyable.cpp:L603 World::kartHit(victim, owner)).
	onExplode: (directHit: boolean, worldTicks: number, hitterId: number?) -> (),
	onShieldHit: () -> (),
	onSquash: (durationSec: number, slowdown: number, worldTicks: number, hitterId: number?) -> (),
	onPlungerFace: () -> (),
	onRubberBandPull: (forceVec: Vec3, grantBoost: boolean) -> (),
}

export type FlyableEntry = {
	id: number,
	kind: FlyableKind,
	ownerId: number,
	ownerTeam: number?,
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
	trackedGroundY: number,
	currentMaxHeight: number,
	ball: RubberBallPath.State?, -- rubber balls only
	ballReachedTarget: boolean?, -- rubber balls only, this step: within a kart length of the target (never sent)
	-- RubberBand fields (plunger forward mode: 0=none, 1=to_plunger, 2=to_kart, 3=to_track)
	bandState: number,
	bandTargetKartId: number,
	bandAnchorPos: Vec3,
	-- Unit "up" of the gravity frame (gravity = -g * gravUp). nil = world +Y. Bowling (re-probed each tick) and cake (fixed at fire) and rubber ball (surface frame): set to the owner's kart
	-- normal at fire (bowling.cpp:L224-L229) and to the surface normal under the ball on has-gravity materials
	-- (flyable.cpp:L481-L503).
	gravUp: Vec3?,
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
	drivelineCenters: { DrivelinePoint }?, -- as given to the last step: where a basketball is going to be
}

-- A physical object projectiles can hit and push: the soccer ball / hockey puck (physics.cpp:L342-L367 "Projectile hits
-- physical object", physical_object.cpp:L721-L748 handleExplosion). Sim frame (STK metres). A sphere has
-- `halfHeight == radius`; a cylinder is swept as its circumscribing box (like every other flyable cylinder here,
-- docs/divergences.md).
export type ObjectProxy = {
	pos: Vec3,
	prevPos: Vec3, -- position at the start of the tick, for the relative swept test
	radius: number, -- sphere radius, or the cylinder's horizontal radius
	halfHeight: number,
	isSphere: boolean,
	-- the projectile's owner touched the object (SoccerWorld::setBallHitter, physics.cpp:L362-L367)
	onHit: (ownerId: number) -> (),
	-- TrackObjectManager::handleExplosion -> PhysicalObject::handleExplosion(centre, directHit, impactVel)
	onExplosion: (centre: Vec3, directHit: boolean, impactVel: Vec3?) -> (),
}

export type NetFlyableEntry = {
	id: number,
	kind: FlyableKind,
	ownerId: number,
	ownerTeam: number?,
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
	trackedGroundY: number,
	currentMaxHeight: number,
	ball: RubberBallPath.State?,
	bandState: number,
	bandTargetKartId: number,
	bandAnchorPos: { number },
	gravUp: { number }?,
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

local function isSameTeam(a: number?, b: number?): boolean
	return a ~= nil and b ~= nil and a >= 0 and a == b
end

-- Teammates (never the owner themselves) are protected from friendly fire so a kart's own bowling ball
-- or cake can still hit it after the 2.0 s post-fire grace window in team modes (Soccer / CTF).
local function isTeammate(ownerId: number, ownerTeam: number?, kartId: number, kartTeam: number?): boolean
	return kartId ~= ownerId and isSameTeam(ownerTeam, kartTeam)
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
	local ownerProxy = findKartById(karts, ownerId)
	local ownerTeam = if ownerProxy ~= nil then ownerProxy.team else nil

	for _, kart in karts do
		if kart.id == ownerId or kart.isInvulnerable or kart.isInAnimation or isSameTeam(ownerTeam, kart.team) then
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

-- OpenKart: the nearest basketball that is not the shooter's own, within `maxDist` and the cone around `fwd`. Attack
-- items go for it when it is closer than any kart, so they can be used to shoot it down (docs/divergences.md).
local function nearestBasketball(
	world: FlyableWorldState,
	shooterId: number,
	shooterTeam: number?,
	pos: Vec3,
	fwd: Vec3,
	maxDist: number,
	cosMin: number
): (FlyableEntry?, number)
	local best: FlyableEntry? = nil
	local bestDist = maxDist
	for _, e in world.entries do
		if
			e.kind ~= "rubber_ball"
			or e.hasHitSomething
			or e.ownerId == shooterId
			or isSameTeam(shooterTeam, e.ownerTeam)
		then
			continue
		end
		local dx, dz = e.pos.x - pos.x, e.pos.z - pos.z
		local dist = math.sqrt(dx * dx + dz * dz)
		if dist < bestDist and dist > 1e-3 then
			local fwdLen = math.max(math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z), 1e-6)
			if (dx * fwd.x + dz * fwd.z) / (dist * fwdLen) >= cosMin then
				best, bestDist = e, dist
			end
		end
	end
	return best, bestDist
end

-- Where the road under a basketball will be in `t` seconds. Karts are led in a straight line; the ball follows the
-- driveline, so on a bend a straight lead passes it.
local function predictBasketball(world: FlyableWorldState, ball: FlyableEntry, thrower: KartProxy, t: number): Vec3
	local foot = { x = ball.pos.x, y = ball.trackedGroundY, z = ball.pos.z }
	local travelled = ball.speedScalar * t
	local path = ball.ball
	local centers = world.drivelineCenters
	if path ~= nil and path.aiming and ball.targetKartId == thrower.id then
		local goal = Math3D.sub(Math3D.add(thrower.pos, Math3D.scale(thrower.linVel, t)), foot)
		local dist = math.sqrt(goal.x * goal.x + goal.z * goal.z)
		if dist > 1e-3 then
			local k = math.min(travelled, dist) / dist
			return { x = foot.x + goal.x * k, y = foot.y + goal.y * k, z = foot.z + goal.z * k }
		end
	elseif
		path ~= nil
		and not path.aiming
		and centers ~= nil
		and centers[path.i2] ~= nil
		and centers[path.i3] ~= nil
	then
		local point = RubberBallPath.advance(RubberBallPath.clone(path), centers, travelled)
		local here = RubberBallPath.sector(centers, foot, (ball.drivelineIdx - 2) % #centers + 1)
		local ahead = { x = point.x, y = foot.y, z = point.z }
		local there = RubberBallPath.sector(centers, ahead, here)
		ahead.y = foot.y
			+ RubberBallPath.roadHeight(centers, there, ahead)
			- RubberBallPath.roadHeight(centers, here, foot)
		return ahead
	end
	return Math3D.add(foot, Math3D.scale(ball.vel, t))
end

-- Heading and upward speed that bring a throw and a basketball together at launch height above the road; nil when the ball
-- cannot be reached within BALL_AIM_MAX_SEC.
local BALL_AIM_MAX_SEC, BALL_AIM_STEP_SEC = 2.0, 0.05
local function aimAtBasketball(
	world: FlyableWorldState,
	ball: FlyableEntry,
	owner: KartProxy,
	speed: number,
	gravity: number,
	forwardOffset: number
): (Quat?, number)
	local toLocal = Math3D.quatConjugate(owner.rot)
	local function relative(t: number): (Vec3, number)
		local rel = Math3D.quatRotateVec(toLocal, Math3D.sub(predictBasketball(world, ball, owner, t), owner.pos))
		return rel, math.sqrt(rel.x * rel.x + rel.z * rel.z) - forwardOffset - speed * t
	end
	local lo, hi = 0.0, 0.0
	local rel, gap = relative(0.0)
	while gap > 0 do
		lo = hi
		hi += BALL_AIM_STEP_SEC
		if hi > BALL_AIM_MAX_SEC then
			return nil, 0.0
		end
		rel, gap = relative(hi)
	end
	for _ = 1, 6 do
		local mid = 0.5 * (lo + hi)
		local midRel, midGap = relative(mid)
		if midGap > 0 then
			lo = mid
		else
			hi, rel = mid, midRel
		end
	end
	local rot = Math3D.quatNormalize(
		Math3D.quatMul(owner.rot, Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, math.atan2(rel.x, rel.z)))
	)
	local t = math.max(hi, 0.05)
	return rot, rel.y / t + 0.5 * gravity * t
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
		trackedGroundY = pos.y,
		currentMaxHeight = ItemTuning.rubberBall.MAX_HEIGHT,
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
function Flyable.spawnBowling(
	world: FlyableWorldState,
	owner: KartProxy,
	lookBack: boolean,
	karts: { KartProxy }?
): FlyableEntry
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
	-- A basketball nearer than any kart is led, so that the attraction below only has to correct the rest.
	local _, kartDistSq =
		Flyable.getClosestKart(owner.pos, fwd, owner.id, karts or {}, true, lookBack, cfg.MAX_DISTANCE)
	local ball = nearestBasketball(
		world,
		owner.id,
		owner.team,
		owner.pos,
		launchDir,
		math.min(cfg.MAX_DISTANCE, math.sqrt(kartDistSq)),
		ItemTuning.cake.CONE_COS_MIN
	)
	if ball ~= nil then
		local rot = aimAtBasketball(world, ball, owner, speed, 0.0, math.abs(forwardOffset))
		if rot ~= nil then
			local _, _, aimFwd = Math3D.quatBasis(rot)
			launchDir = aimFwd
		end
	end
	local spawnPos = Math3D.add(owner.pos, Math3D.add(Math3D.scale(fwd, forwardOffset), Math3D.scale(up, cfg.RADIUS)))
	local launchVel = Math3D.scale(launchDir, speed)
	local entry = spawnProjectileBase(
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
	-- createPhysics(..., gravity = -70 * m_owner->getNormal(), ...) (bowling.cpp:L224-L229): the first tick's
	-- terrain probe (stepBowlingGravityFrame) then replaces it exactly as Flyable::updateAndDelete does.
	entry.gravUp = if up.y > 1.0 - 1e-6 then nil else Math3D.normalize(up, { x = 0, y = 1, z = 0 })
	entry.ownerTeam = owner.team
	return entry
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
	local shotFwd = if lookBack then Math3D.scale(fwd, -1.0) else fwd
	local ball = nearestBasketball(
		world,
		owner.id,
		owner.team,
		owner.pos,
		shotFwd,
		math.min(cfg.CONE_MAX_DIST, math.sqrt(distSq)),
		cfg.CONE_COS_MIN
	)

	local ballRot: Quat?, ballUpVel = nil, 0.0
	if ball ~= nil then
		ballRot, ballUpVel = aimAtBasketball(world, ball, owner, speed, cfg.GRAVITY, forwardOffset)
	end
	if ballRot ~= nil then
		-- a flat throw that meets the ball instead of a lob over it at the kart behind
		rot, upVel = ballRot, ballUpVel
	elseif closest ~= nil and distSq < (cfg.MAX_DISTANCE * cfg.MAX_DISTANCE) and speed > closest.speed then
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
	entry.ownerTeam = owner.team
	-- Cake::onFireFlyable (cake.cpp:L82-L87): terrain info is off and gravity is the owner's down axis rotated by
	-- its transform, fixed for the whole flight, so a cake fired on a banked wall falls back onto that wall.
	entry.gravUp = if up.y > 1.0 - 1e-6 then nil else Math3D.normalize(up, { x = 0, y = 1, z = 0 })
	entry.ownerTeam = owner.team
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
	local ball = nearestBasketball(
		world,
		owner.id,
		owner.team,
		owner.pos,
		if lookBack then Math3D.scale(fwd, -1.0) else fwd,
		math.min(cfg.AIM_MAX_DISTANCE, math.sqrt(distSq)),
		ItemTuning.cake.CONE_COS_MIN
	)
	local ballRot: Quat?, ballUpVel = nil, 0.0
	if ball ~= nil then
		ballRot, ballUpVel = aimAtBasketball(world, ball, owner, plungerSpeed, 0.0, forwardOffset)
	end
	if ballRot ~= nil then
		rot, upVel = ballRot, ballUpVel
	elseif closest ~= nil and distSq < (cfg.AIM_MAX_DISTANCE * cfg.AIM_MAX_DISTANCE) then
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
	entry.ownerTeam = owner.team
	if not (lookBack or battleMode) then
		entry.bandState = 1 -- RB_TO_PLUNGER
	end
	return entry
end

local function selectRubberBallTarget(ownerId: number, karts: { KartProxy }, ownerTeam: number?): (KartProxy?, number)
	local rank1: KartProxy? = nil
	local bestRank = math.huge
	for _, k in karts do
		if not isSameTeam(ownerTeam, k.team) and k.rank < bestRank then
			bestRank = k.rank
			rank1 = k
		end
	end
	if rank1 == nil or rank1.id == ownerId then
		return rank1, FixedStep.timeToTicks(ItemTuning.rubberBall.DELETE_TIME_SEC)
	end
	return rank1, -1
end

-- Ported from RubberBall::RubberBall & computeTarget (src/items/rubber_ball.cpp:L96-L226).
function Flyable.spawnRubberBall(
	world: FlyableWorldState,
	owner: KartProxy,
	karts: { KartProxy },
	drivelineCenters: { DrivelinePoint }?
): FlyableEntry
	local cfg = ItemTuning.rubberBall
	local target, delTicks = selectRubberBallTarget(owner.id, karts, owner.team)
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
	entry.ownerTeam = owner.team
	entry.deleteTicks = delTicks
	entry.trackedGroundY = owner.pos.y - 0.5 * (owner.height or 0.75)
	entry.currentMaxHeight = cfg.MAX_HEIGHT
	local ball = RubberBallPath.create()
	entry.ball = ball
	if drivelineCenters ~= nil and #drivelineCenters >= 2 then
		-- onFireFlyable: the curve starts at the owner and joins the driveline ahead (rubber_ball.cpp:L113-L132)
		local sector = RubberBallPath.sector(drivelineCenters, owner.pos, nil)
		entry.drivelineIdx = sector % #drivelineCenters + 1
		RubberBallPath.start(ball, drivelineCenters, owner.pos, spawnPos, sector)
	end
	return entry
end

-- Physical objects of the current Flyable.step (nil outside a step): explosions push them too.
local activeObjects: { ObjectProxy }? = nil

-- Server-only observer for achievements (achievements_status.cpp:L631 addKartHit; bowling/cake hit counters). Never
-- set on clients, so predicted copies of the sim stay side-effect free.
local hitObserver: ((ownerId: number, victimId: number, kind: string) -> ())? = nil

function Flyable.setHitObserver(fn: ((ownerId: number, victimId: number, kind: string) -> ())?)
	hitObserver = fn
end

local function triggerExplosionHit(
	entry: FlyableEntry,
	directKart: KartProxy?,
	karts: { KartProxy },
	secondaryHits: boolean,
	worldTicks: number,
	directObject: ObjectProxy?
)
	-- Flyable::explode -> TrackObjectManager::handleExplosion(pos, hit object, secondary_hits) (flyable.cpp:L571-L625,
	-- track_object_manager.cpp:L161-L170): the hit object always feels the direct impulse, the others only when the
	-- explosion has secondary hits (cake, basketball), scaled with their distance.
	if directObject ~= nil then
		directObject.onExplosion(entry.pos, true, entry.vel)
	end
	local objects = activeObjects
	if secondaryHits and objects ~= nil then
		for _, obj in objects do
			if obj ~= directObject then
				obj.onExplosion(entry.pos, false)
			end
		end
	end
	local ownerProxy = findKartById(karts, entry.ownerId)
	local ownerTeam = if entry.ownerTeam ~= nil
		then entry.ownerTeam
		elseif ownerProxy ~= nil then ownerProxy.team
		else nil
	for _, k in karts do
		if not secondaryHits and k ~= directKart then
			continue
		end
		if isTeammate(entry.ownerId, ownerTeam, k.id, k.team) then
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
				k.onExplode(isDirect, worldTicks, entry.ownerId)
				if hitObserver ~= nil and k.id ~= entry.ownerId then
					hitObserver(entry.ownerId, k.id, entry.kind)
				end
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
	if
		entry.hasHitSomething
		or isOwnerImmune(entry, kart.id)
		or isTeammate(entry.ownerId, entry.ownerTeam, kart.id, kart.team)
	then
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
				kart.onExplode(true, worldTicks, entry.ownerId)
			else
				kart.onSquash(cfg.SQUASH_DURATION_SEC, cfg.SQUASH_SLOWDOWN, worldTicks, entry.ownerId)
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
				kart.onExplode(true, worldTicks, entry.ownerId)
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

-- Raycast skipping ignore materials and surfaces whose normal.y falls outside [minNormalY, maxNormalY].
local function raycastSolid(
	worldQuery: any,
	origin: Vec3,
	dir: Vec3,
	maxLength: number,
	minNormalY: number?,
	maxNormalY: number?,
	upAxis: Vec3?
): any?
	local curOrigin = origin
	local remaining = maxLength
	for _ = 1, 4 do
		if remaining <= 1e-4 then
			return nil
		end
		local hit = worldQuery.raycast(curOrigin, dir, remaining)
		if hit == nil then
			return nil
		end
		local mat = SurfaceMaterials.get(hit.materialName)
		-- "normal.y" is measured along upAxis (the gravity frame's up) when given, else world Y
		local ny = if hit.normal == nil
			then 0.0
			elseif upAxis ~= nil then Math3D.dot(hit.normal, upAxis)
			else hit.normal.y
		local validNormal = (minNormalY == nil or ny >= minNormalY) and (maxNormalY == nil or ny <= maxNormalY)
		if not mat.ignore and validNormal then
			return hit
		end
		local dist = hit.distance or Math3D.len(Math3D.sub(hit.point, curOrigin))
		local stepDist = dist + 0.05
		curOrigin = Math3D.add(curOrigin, Math3D.scale(dir, stepDist))
		remaining -= stepDist
	end
	return nil
end

local function sampleDrivelineQuadY(centers: { DrivelinePoint }?, drivelineIdx: number, x: number, z: number): number?
	if centers == nil or #centers == 0 then
		return nil
	end
	local n = #centers
	local currIdx = ((drivelineIdx - 1) % n) + 1
	local prevIdx = ((currIdx - 2) % n) + 1
	local a = centers[prevIdx]
	local b = centers[currIdx]
	local ay = if type(a.y) == "number" then a.y :: number else nil
	local by = if type(b.y) == "number" then b.y :: number else nil
	if ay ~= nil and by ~= nil then
		local segX = b.x - a.x
		local segZ = b.z - a.z
		local lenSq = segX * segX + segZ * segZ
		if lenSq > 1e-6 then
			local tSeg = math.clamp(((x - a.x) * segX + (z - a.z) * segZ) / lenSq, 0.0, 1.0)
			return ay + (by - ay) * tSeg
		end
		return by
	end
	return by or ay
end

-- Parabolic ping-pong height oscillation + low-roof clamping (rubber_ball.cpp:L448-L472, L695-L745), expressed in
-- an arbitrary 1-D height axis: `groundY`/`ceilingY`/`curY` are measured along the frame's up (world Y on flat road,
-- the surface normal on banked road where groundY = 0). Returns the new centre height on that axis.
-- Height and length of a bounce change only when the ball touches the ground, so it never jumps in mid-air.
local function rubberBallBounceHeight(
	entry: FlyableEntry,
	ball: RubberBallPath.State,
	dt: number,
	groundY: number,
	ceilingY: number?,
	curY: number,
	distToTarget: number,
	fastPing: boolean
): number
	local cfg = ItemTuning.rubberBall
	entry.bouncePhaseSec += dt
	if entry.bouncePhaseSec > ball.interval then
		entry.bouncePhaseSec -= ball.interval
		if fastPing then
			entry.currentMaxHeight = math.min(cfg.MAX_HEIGHT, 0.5 * math.sqrt(distToTarget))
			ball.interval = entry.currentMaxHeight / 10.0
			if ball.interval < 0.01 then
				ball.interval = 0.1
			end
		else
			ball.interval = cfg.INTERVAL_SEC
			entry.currentMaxHeight = cfg.MAX_HEIGHT
		end
		entry.bouncePhaseSec %= ball.interval
	end
	local period = ball.interval

	local baseCenterY = groundY + entry.radius * 0.5
	local tNorm = math.clamp(entry.bouncePhaseSec / period, 0.0, 1.0)

	if ceilingY ~= nil then
		local maxSafeCenterY = ceilingY - entry.radius - cfg.CEILING_MARGIN
		local maxAllowedBounce = math.max(0.0, maxSafeCenterY - baseCenterY)
		if entry.currentMaxHeight > maxAllowedBounce then
			local unclampedY = baseCenterY + entry.currentMaxHeight * 4.0 * tNorm * (1.0 - tNorm)
			if tNorm < 0.5 and (curY >= maxSafeCenterY or unclampedY > maxSafeCenterY) then
				entry.bouncePhaseSec = period - entry.bouncePhaseSec
				tNorm = math.clamp(entry.bouncePhaseSec / period, 0.0, 1.0)
			end
			entry.currentMaxHeight = maxAllowedBounce
		end
	end

	local bounceFrac = 4.0 * tNorm * (1.0 - tNorm)
	local nextY = baseCenterY + entry.currentMaxHeight * bounceFrac

	if ceilingY ~= nil then
		local maxSafeCenterY = ceilingY - entry.radius - cfg.CEILING_MARGIN
		if maxSafeCenterY < groundY then
			nextY = 0.5 * (groundY + ceilingY)
		elseif nextY > maxSafeCenterY then
			nextY = maxSafeCenterY
		end
	end
	return nextY
end

local RB_WORLD_UP: Vec3 = table.freeze({ x = 0, y = 1, z = 0 }) :: any

-- Ported from RubberBall::computeTarget (rubber_ball.cpp:L186-L226): re-run every tick, the target is the best-ranked
-- kart that has not finished the race; with none left the ball aims at its owner and starts the delete timer.
local function retargetRubberBall(entry: FlyableEntry, karts: { KartProxy }): KartProxy?
	local deleteTicks = FixedStep.timeToTicks(ItemTuning.rubberBall.DELETE_TIME_SEC)
	local owner = findKartById(karts, entry.ownerId)
	local ownerTeam = if entry.ownerTeam ~= nil then entry.ownerTeam elseif owner ~= nil then owner.team else nil
	local best: KartProxy? = nil
	for _, k in karts do
		if
			k.finished ~= true
			and not isSameTeam(ownerTeam, k.team)
			and (best == nil or k.rank < (best :: KartProxy).rank)
		then
			best = k
		end
	end
	if best ~= nil then
		if best.id == entry.ownerId and entry.deleteTicks < 0 then
			entry.deleteTicks = deleteTicks
		end
		entry.targetKartId = best.id
		return best
	end
	if entry.deleteTicks < 0 then
		entry.deleteTicks = deleteTicks
	end
	if owner ~= nil then
		entry.targetKartId = owner.id
		return owner
	end
	return findKartById(karts, entry.targetKartId)
end

-- Unit tangent of `v` in the plane perpendicular to `up` (rubber_ball.cpp:L519 `diff - diff.dot(normal)*normal`).
local function tangentDir(v: Vec3, up: Vec3, fallback: Vec3?): Vec3?
	local t = Math3D.sub(v, Math3D.scale(up, Math3D.dot(v, up)))
	if Math3D.lenSq(t) < 1e-8 then
		return fallback
	end
	return Math3D.scale(t, 1.0 / Math3D.len(t))
end

-- Finds the surface under the ball and returns its normal when it is banked beyond SURFACE_TILT_MAX_COS, else nil
-- (flat road keeps the world-Y path unchanged). The first probe follows the last known frame (world -Y when none);
-- when that finds a banked face it is re-probed along -normal so the foot point is the true perpendicular one.
local function probeRubberBallSurface(entry: FlyableEntry, worldQuery: any?): (Vec3?, Vec3?)
	if worldQuery == nil or type(worldQuery.raycast) ~= "function" then
		return nil, nil
	end
	local cfg = ItemTuning.rubberBall
	local up = entry.gravUp or RB_WORLD_UP
	local function probe(frameUp: Vec3)
		return raycastSolid(
			worldQuery,
			Math3D.add(entry.pos, Math3D.scale(frameUp, cfg.SURFACE_PROBE_LIFT)),
			Math3D.scale(frameUp, -1.0),
			cfg.SURFACE_PROBE_LIFT + cfg.SURFACE_PROBE_LENGTH,
			cfg.SURFACE_MIN_NORMAL_DOT,
			nil,
			frameUp
		)
	end
	local hit = probe(up)
	if hit == nil or hit.normal == nil then
		entry.gravUp = nil
		return nil, nil
	end
	local n = Math3D.normalize(hit.normal, RB_WORLD_UP)
	if n.y > cfg.SURFACE_TILT_MAX_COS then
		entry.gravUp = nil
		return nil, nil
	end
	if Math3D.dot(n, up) < 0.9999 then
		local hit2 = probe(n)
		if hit2 ~= nil and hit2.normal ~= nil then
			hit = hit2
			n = Math3D.normalize(hit2.normal, n)
		end
	end
	entry.gravUp = n
	return n, hit.point
end

-- Banked-road rubber ball step: the same RubberBall::updateAndDelete (rubber_ball.cpp:L415-L492) with every world-Y
-- axis replaced by the surface normal `up`: `move` is projected onto the tangent plane (L519) and added to the previous
-- foot point (L522-L527), the surface is re-probed along -normal from `vertical_offset` above (L446), the tunnel
-- ceiling is probed along +normal (L761-L762), and the final position is hit point + normal * height (L489). No gravity
-- acts on the ball, so it cannot slide down-slope.
local function stepRubberBallOnSurface(
	entry: FlyableEntry,
	ball: RubberBallPath.State,
	worldQuery: any,
	up: Vec3,
	footPoint: Vec3,
	move: Vec3,
	dt: number,
	distToTarget: number,
	fastPing: boolean
)
	local cfg = ItemTuning.rubberBall
	local tangentMove = Math3D.sub(move, Math3D.scale(up, Math3D.dot(move, up)))
	local prevHeight = math.max(0.0, Math3D.dot(Math3D.sub(entry.pos, footPoint), up))
	local nextFoot = Math3D.add(footPoint, tangentMove)
	local closeToGround = 2.0 * prevHeight < entry.currentMaxHeight
	local verticalOffset = if closeToGround then 4.0 else 2.0

	local newFoot = nextFoot
	local newUp = up
	local hit = raycastSolid(
		worldQuery,
		Math3D.add(nextFoot, Math3D.scale(up, verticalOffset)),
		Math3D.scale(up, -1.0),
		verticalOffset + cfg.SURFACE_PROBE_LENGTH,
		cfg.SURFACE_MIN_NORMAL_DOT,
		nil,
		up
	)
	if hit ~= nil and hit.normal ~= nil then
		newFoot = hit.point
		newUp = Math3D.normalize(hit.normal, up)
	end

	local ceilingH: number? = nil
	local ceilHit = raycastSolid(
		worldQuery,
		Math3D.add(newFoot, Math3D.scale(newUp, cfg.CEILING_PROBE_START_OFFSET)),
		newUp,
		cfg.CEILING_RAY_LENGTH,
		nil,
		-cfg.SURFACE_MIN_NORMAL_DOT,
		newUp
	)
	if ceilHit ~= nil then
		local h = Math3D.dot(Math3D.sub(ceilHit.point, newFoot), newUp)
		if h >= cfg.CEILING_MIN_CLEARANCE then
			ceilingH = h
		end
	end

	local height = rubberBallBounceHeight(entry, ball, dt, 0.0, ceilingH, prevHeight, distToTarget, fastPing)
	entry.pos = Math3D.add(newFoot, Math3D.scale(newUp, height))
	local heading = tangentDir(tangentMove, newUp, nil)
	if heading ~= nil then
		entry.vel = Math3D.scale(heading, entry.speedScalar)
	end
	entry.gravUp = if newUp.y > cfg.SURFACE_TILT_MAX_COS then nil else newUp
	entry.trackedGroundY = newFoot.y
end

-- updateWeightedSpeed (rubber_ball.cpp:L543-L593): the target's top speed plus an offset that grows with the distance,
-- approached at no more than the full offset range per 5 s.
local function updateRubberBallSpeed(entry: FlyableEntry, target: KartProxy, distToTarget: number, dt: number)
	local cfg = ItemTuning.rubberBall
	if entry.deleteTicks >= 10 then
		return -- no target: keep the current speed
	end
	local weight = math.clamp(
		(cfg.MAX_OFFSET_DISTANCE - distToTarget) / (cfg.MAX_OFFSET_DISTANCE - cfg.MIN_OFFSET_DISTANCE),
		0.0,
		1.0
	)
	local wanted = target.baseMaxSpeed + weight * cfg.MIN_SPEED_OFFSET + (1.0 - weight) * cfg.MAX_SPEED_OFFSET
	local maxChange = (cfg.MAX_SPEED_OFFSET - cfg.MIN_SPEED_OFFSET) * dt / cfg.SPEED_CHANGE_SEC
	entry.speedScalar += math.clamp(wanted - entry.speedScalar, -maxChange, maxChange)
end

-- Can the ball fly straight at its target, or is a wall in between?
local function hasClearFlight(worldQuery: any?, from: Vec3, to: Vec3): boolean
	if worldQuery == nil or type(worldQuery.raycast) ~= "function" then
		return true
	end
	local diff = Math3D.sub(to, from)
	local dist = Math3D.len(diff)
	return dist < 1e-3 or raycastSolid(worldQuery, from, Math3D.scale(diff, 1.0 / dist), dist, nil, nil, nil) == nil
end

-- Ported from RubberBall::updateAndDelete / updateDistanceToTarget / moveTowardsTarget / updateHeight / getTunnelHeight
-- (src/items/rubber_ball.cpp:L415-L541, L695-L768, L782-L850; src/tracks/terrain_info.cpp:L99-L107).
local function stepRubberBall(
	entry: FlyableEntry,
	karts: { KartProxy },
	worldQuery: any?,
	dt: number,
	drivelineCenters: { DrivelinePoint }?
)
	local cfg = ItemTuning.rubberBall
	local ball = entry.ball or RubberBallPath.create()
	entry.ball = ball
	entry.ballReachedTarget = nil
	local target = retargetRubberBall(entry, karts)
	local up = entry.gravUp or RB_WORLD_UP
	local toTarget = if target ~= nil then Math3D.sub(target.pos, entry.pos) else { x = 0, y = 0, z = 0 }
	local heightDiff = math.abs(Math3D.dot(toTarget, up))
	local flatDiff = Math3D.sub(toTarget, Math3D.scale(up, Math3D.dot(toTarget, up)))
	local flatDist = Math3D.len(flatDiff)

	-- updateDistanceToTarget: distances are measured along the driveline, so a target just behind the ball is almost a
	-- whole lap ahead of it. Without a driveline (arenas) the ball always flies straight at its target.
	local centers = if drivelineCenters ~= nil and #drivelineCenters >= 2 then drivelineCenters else nil
	local distToTarget = flatDist
	local sector = 0
	if centers ~= nil then
		local foot = { x = entry.pos.x, y = entry.trackedGroundY, z = entry.pos.z }
		sector = RubberBallPath.sector(centers, foot, (entry.drivelineIdx - 2) % #centers + 1)
		entry.drivelineIdx = sector % #centers + 1
		if target ~= nil then
			local targetSector = RubberBallPath.sector(centers, target.pos, nil)
			distToTarget = RubberBallPath.distanceAhead(
				centers,
				RubberBallPath.distanceAlong(centers, sector, entry.pos),
				RubberBallPath.distanceAlong(centers, targetSector, target.pos)
			)
		end
	end
	local withinHeightBand = target ~= nil and heightDiff < cfg.MAX_HEIGHT_DIFFERENCE
	local fastPing = withinHeightBand and distToTarget < cfg.FAST_PING_DISTANCE
	local wasAiming = ball.aiming
	ball.aiming = target ~= nil
		and (centers == nil or (withinHeightBand and distToTarget < cfg.TARGET_DISTANCE))
		and (
			flatDist < target.length
			or hasClearFlight(
				worldQuery,
				Math3D.add(entry.pos, Math3D.scale(up, 0.5)),
				Math3D.add(target.pos, Math3D.scale(up, 0.8))
			)
		)
	if centers ~= nil and not ball.aiming then
		if wasAiming and distToTarget > cfg.LOST_TARGET_LAP_FRACTION * RubberBallPath.lapLength(centers) then
			-- The target braked or turned and let the ball pass: it flies on and is gone after DELETE_TIME_SEC.
			if entry.deleteTicks < 0 then
				entry.deleteTicks = FixedStep.timeToTicks(cfg.DELETE_TIME_SEC)
			end
		end
		if wasAiming or ball.i2 < 1 or ball.i2 > #centers or ball.i3 < 1 or ball.i3 > #centers then
			RubberBallPath.start(ball, centers, Math3D.sub(entry.pos, Math3D.scale(entry.vel, dt)), entry.pos, sector)
		end
	end

	if target ~= nil then
		updateRubberBallSpeed(entry, target, distToTarget, dt)
	end
	local stepLength = entry.speedScalar * dt

	-- moveTowardsTarget / interpolate
	local move: Vec3
	local curvePoint: Vec3? = nil
	if ball.aiming and target ~= nil then
		entry.ballReachedTarget = flatDist < target.length
		move = if flatDist > 1e-4
			then Math3D.scale(flatDiff, math.min(stepLength, flatDist) / flatDist)
			else { x = 0, y = 0, z = 0 }
	elseif centers ~= nil then
		local point = RubberBallPath.advance(ball, centers, stepLength)
		curvePoint = point
		move = Math3D.sub(point, entry.pos)
	else
		move = Math3D.scale(entry.vel, dt)
	end

	-- Banked road: switch to the surface-normal frame (rubber_ball.cpp:L413-L415, L446, L489, L519)
	local surfUp, surfFoot = probeRubberBallSurface(entry, worldQuery)
	if surfUp ~= nil and surfFoot ~= nil then
		if curvePoint ~= nil then
			move = Math3D.sub(curvePoint, surfFoot)
		end
		stepRubberBallOnSurface(entry, ball, worldQuery, surfUp, surfFoot, move, dt, distToTarget, fastPing)
		return
	end

	local nextX = entry.pos.x + move.x
	local nextZ = entry.pos.z + move.z
	local flatMove = math.sqrt(move.x * move.x + move.z * move.z)
	if flatMove > 1e-6 then
		local k = entry.speedScalar / flatMove
		entry.vel = { x = move.x * k, y = 0.0, z = move.z * k }
	end

	-- Sample destination column (nextX, nextZ) for tunnel ceiling and floor height
	local quadFloorY = sampleDrivelineQuadY(drivelineCenters, entry.drivelineIdx, nextX, nextZ)
	local refFloorY = entry.trackedGroundY
	local ceilingY: number? = nil
	local groundY = refFloorY

	if worldQuery ~= nil and type(worldQuery.raycast) == "function" then
		local ceilHit = raycastSolid(
			worldQuery,
			{ x = nextX, y = refFloorY + cfg.CEILING_PROBE_START_OFFSET, z = nextZ },
			{ x = 0, y = 1, z = 0 },
			cfg.CEILING_RAY_LENGTH,
			nil,
			-0.1
		)
		if ceilHit ~= nil and ceilHit.point.y >= refFloorY + cfg.CEILING_MIN_CLEARANCE then
			ceilingY = ceilHit.point.y
		end

		local rayStartY = refFloorY + cfg.GROUND_RAY_START_OFFSET
		if ceilingY ~= nil then
			rayStartY = math.min(rayStartY, ceilingY - 0.1)
		end

		local groundHit = raycastSolid(
			worldQuery,
			{ x = nextX, y = rayStartY, z = nextZ },
			{ x = 0, y = -1, z = 0 },
			cfg.GROUND_RAY_LENGTH,
			0.25,
			nil
		)

		local validGround = false
		if groundHit ~= nil then
			local gy = groundHit.point.y
			local stepUpOk = (gy - refFloorY) <= cfg.MAX_GROUND_STEP_UP
			local belowCeilOk = ceilingY == nil or gy < (ceilingY - 0.5)
			local quadBandOk = quadFloorY == nil
				or (gy <= quadFloorY + cfg.MAX_QUAD_ABOVE_M and gy >= quadFloorY - cfg.MAX_QUAD_BELOW_M)
			if stepUpOk and belowCeilOk and quadBandOk then
				validGround = true
				groundY = gy
			end
		end

		if not validGround then
			if quadFloorY ~= nil then
				local maxBlend = cfg.QUAD_FALLBACK_RATE_MPS * dt
				groundY = refFloorY + math.clamp(quadFloorY - refFloorY, -maxBlend, maxBlend)
			else
				groundY = refFloorY
			end
		end

		-- Downhill tunnel entry re-probe from lowered groundY
		if ceilingY == nil and groundY < refFloorY - 0.5 then
			local downCeilHit = raycastSolid(
				worldQuery,
				{ x = nextX, y = groundY + cfg.CEILING_PROBE_START_OFFSET, z = nextZ },
				{ x = 0, y = 1, z = 0 },
				cfg.CEILING_RAY_LENGTH,
				nil,
				-0.1
			)
			if downCeilHit ~= nil and downCeilHit.point.y >= groundY + cfg.CEILING_MIN_CLEARANCE then
				ceilingY = downCeilHit.point.y
			end
		end
	elseif quadFloorY ~= nil then
		groundY = quadFloorY
	end

	entry.trackedGroundY = groundY

	local nextY = rubberBallBounceHeight(entry, ball, dt, groundY, ceilingY, entry.pos.y, distToTarget, fastPing)

	entry.pos.x = nextX
	entry.pos.z = nextZ
	entry.pos.y = nextY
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

-- Analytic swept segment [0, 1] vs sphere or vertical cylinder (hockey puck) in the relative frame.
function Flyable.segmentIntersectsObject(
	prevProj: Vec3,
	currProj: Vec3,
	projRadius: number,
	obj: ObjectProxy
): (boolean, number)
	local p0 = Math3D.sub(prevProj, obj.prevPos)
	local p1 = Math3D.sub(currProj, obj.pos)
	local d = Math3D.sub(p1, p0)

	if obj.isSphere then
		local r = projRadius + obj.radius
		local qc = Math3D.lenSq(p0) - r * r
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

	-- Vertical cylinder (cylinderY): clip Y against [-(halfHeight + projRadius), +(halfHeight + projRadius)]
	-- and solve the XZ circle inequality over [tMin, tMax].
	local halfY = obj.halfHeight + projRadius
	local okY, tMin, tMax = clipSlabAxis(p0.y, d.y, -halfY, halfY, 0.0, 1.0)
	if not okY then
		return false, math.huge
	end
	local rXZ = projRadius + obj.radius
	local rSq = rXZ * rXZ
	local c0 = p0.x * p0.x + p0.z * p0.z - rSq
	local qx = p0.x + d.x * tMin
	local qz = p0.z + d.z * tMin
	if qx * qx + qz * qz <= rSq then
		return true, tMin
	end
	local aXZ = d.x * d.x + d.z * d.z
	if aXZ < 1e-12 then
		return false, math.huge
	end
	local bXZ = 2.0 * (p0.x * d.x + p0.z * d.z)
	local discXZ = bXZ * bXZ - 4.0 * aXZ * c0
	if discXZ < 0.0 then
		return false, math.huge
	end
	local tHit = (-bXZ - math.sqrt(discXZ)) / (2.0 * aXZ)
	if tHit >= tMin and tHit <= tMax then
		return true, tHit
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

	-- A basketball is hit anywhere between its top and the ground under it: it bounces up to 4 m, and an item that rolls
	-- or flies through underneath has caught it (docs/divergences.md).
	if (a.kind == "rubber_ball") ~= (b.kind == "rubber_ball") then
		local ball, itemShape, sign = a, sb, 1.0
		if b.kind == "rubber_ball" then
			ball, itemShape, sign = b, sa, -1.0
		end
		local ballUp = ball.gravUp or RB_WORLD_UP
		local halfDrop = 0.5
			* math.clamp(
				(ball.pos.y - ball.trackedGroundY) / math.max(ballUp.y, 0.2),
				0.0,
				ItemTuning.rubberBall.MAX_HEIGHT + ball.radius
			)
		local toFrame = Math3D.quatConjugate(Math3D.quatShortestArc(RB_WORLD_UP, ballUp))
		local function relative(p: Vec3): Vec3
			local q = Math3D.quatRotateVec(toFrame, Math3D.scale(p, sign))
			return { x = q.x, y = q.y + halfDrop, z = q.z }
		end
		local r = ItemTuning.flyableShapes.rubber_ball.radius
		return Flyable.segmentIntersectsExpandedOBB(
			relative(p0),
			relative(p1),
			{ x = r, y = r + halfDrop, z = r },
			math.max(itemShape.radius, itemShape.halfHeight)
		)
	end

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

-- Projectile hits a physical object (physics.cpp:L342-L367: flyable->hit(NULL, obj), then the ball hitter):
-- Bowling::hit -> explode(NULL, obj, false) (bowling.cpp:L155-L171): only the hit object is pushed; Cake / RubberBall
-- explode with secondary hits (cake.cpp:L72, rubber_ball.cpp:L881); the plunger hooks its rubber band to the object's
-- origin (plunger.cpp:L194-L243) and pushes nothing.
local function resolveProjectileObjectHit(
	world: FlyableWorldState,
	entry: FlyableEntry,
	obj: ObjectProxy,
	contactPos: Vec3,
	karts: { KartProxy },
	worldTicks: number
)
	if entry.hasHitSomething then
		return
	end
	if entry.kind == "plunger" then
		if entry.movedToInfinity then
			return
		end
		entry.pos = cloneVec3(contactPos)
		entry.movedToInfinity = true
		if entry.reverseMode or entry.isBattle then
			entry.keepAliveTicks = 0
		else
			entry.keepAliveTicks = FixedStep.timeToTicks(ItemTuning.plunger.BAND_DURATION_SEC)
			entry.bandState = 3 -- RB_TO_TRACK, anchored at the object's origin
			entry.bandAnchorPos = cloneVec3(obj.pos)
		end
		obj.onHit(entry.ownerId)
		return
	end
	entry.pos = cloneVec3(contactPos)
	entry.hasHitSomething = true
	triggerExplosionHit(entry, nil, karts, entry.kind ~= "bowling", worldTicks, obj)
	obj.onHit(entry.ownerId)
	emitDestroyEffect(world, entry, defaultHitSfx(entry.kind))
end

type Contact = {
	tHit: number,
	order: number,
	eventType: number, -- 0 = kart, 1 = flyable pair, 2 = physical object
	a: FlyableEntry,
	idB: number,
	kart: KartProxy?,
	b: FlyableEntry?,
	obj: ObjectProxy?,
}

local WORLD_UP: Vec3 = table.freeze({ x = 0, y = 1, z = 0 }) :: any

-- Per-tick gravity frame (Flyable::updateAndDelete, flyable.cpp:L481-L503): probe along the current gravity
-- direction; when the surface under the ball has the `has-gravity` material flag gravity becomes
-- -g * surface normal, otherwise world -Y. The switch is instant, as upstream.
local function stepBowlingGravityFrame(entry: FlyableEntry, worldQuery: any?)
	if worldQuery == nil or type(worldQuery.raycast) ~= "function" then
		entry.gravUp = nil
		return
	end
	local up = entry.gravUp or WORLD_UP
	local hit = raycastSolid(worldQuery, entry.pos, Math3D.scale(up, -1.0), ItemTuning.bowling.TERRAIN_RAY_LENGTH)
	if hit ~= nil and SurfaceMaterials.get(hit.materialName).hasGravity and hit.normal ~= nil then
		local n = Math3D.normalize(hit.normal, WORLD_UP)
		entry.gravUp = if n.y > 1.0 - 1e-6 then nil else n
	else
		entry.gravUp = nil
	end
end

-- Bowling translation along and across the gravity frame: `up` is the frame's up (world +Y when gravity is
-- ordinary). With up = +Y this is exactly the previous world-Y behaviour. Tangential motion casts for walls
-- (a surface is a wall when its normal is within 60 deg of the frame's horizontal), the normal axis casts for
-- ceiling and floor.
local function stepBowlingMotion(entry: FlyableEntry, prevBallPos: Vec3, worldQuery: any?, dt: number, up: Vec3)
	local vn = Math3D.dot(entry.vel, up)
	local hDelta = Math3D.scale(Math3D.sub(entry.vel, Math3D.scale(up, vn)), dt)
	local hDist = Math3D.len(hDelta)
	local hasCast = worldQuery ~= nil and type(worldQuery.raycast) == "function"
	local advanced = false
	if hasCast and hDist > 1e-6 then
		local hDir = Math3D.scale(hDelta, 1.0 / hDist)
		local wHit = (worldQuery :: any).raycast(entry.pos, hDir, hDist + entry.radius)
		if wHit ~= nil and wHit.materialName ~= "oasis-water.png" then
			local n = Math3D.normalize(wHit.normal, up)
			if Math3D.dot(n, up) < 0.5 then
				-- Wall or steep obstacle: bounce with restitution
				entry.pos = Math3D.add(wHit.point, Math3D.scale(n, entry.radius + 0.02))
				local vnWall = Math3D.dot(entry.vel, n)
				if vnWall < 0 then
					entry.vel = Math3D.sub(entry.vel, Math3D.scale(n, (1.0 + entry.restitution) * vnWall))
				end
				advanced = true
			end
		end
	end
	if not advanced then
		-- Free tangential motion, or a drivable upward slope ahead: advance smoothly over it
		entry.pos = Math3D.add(entry.pos, hDelta)
	end

	vn = Math3D.dot(entry.vel, up)
	entry.pos = Math3D.add(entry.pos, Math3D.scale(up, vn * dt))
	if not hasCast then
		-- No world: rest on the y = radius plane (world-up frames only exist with a world query)
		if entry.pos.y < entry.radius then
			entry.pos.y = entry.radius
			if entry.vel.y < 0.0 then
				entry.vel.y = if math.abs(entry.vel.y) < 1.5 then 0.0 else -entry.vel.y * entry.restitution
			end
		end
		return
	end

	local wq = worldQuery :: any
	if vn > 0.0 then
		local ceilHit = raycastSolid(wq, prevBallPos, up, vn * dt + entry.radius + 0.05, nil, -0.1, up)
		if ceilHit ~= nil then
			local over = Math3D.dot(Math3D.sub(entry.pos, ceilHit.point), up) + entry.radius + 0.02
			if over > 0.0 then
				entry.pos = Math3D.sub(entry.pos, Math3D.scale(up, over))
			end
			entry.vel = Math3D.sub(entry.vel, Math3D.scale(up, (1.0 + entry.restitution) * vn))
		end
	end

	local hPrev = Math3D.dot(prevBallPos, up)
	local hPos = Math3D.dot(entry.pos, up)
	local castTopH = math.max(hPrev, hPos) + entry.radius + 0.5
	local preCeilOrigin = Math3D.sub(entry.pos, Math3D.scale(up, hPos - hPrev))
	local preCeil = raycastSolid(wq, preCeilOrigin, up, entry.radius + 0.6, nil, -0.1, up)
	if preCeil ~= nil then
		castTopH = math.min(castTopH, Math3D.dot(preCeil.point, up) - 0.05)
	end
	local castLen = math.max(0.1, (castTopH - hPos) + entry.radius + 0.6)
	local castOrigin = Math3D.add(entry.pos, Math3D.scale(up, castTopH - hPos))
	local gHit = raycastSolid(wq, castOrigin, Math3D.scale(up, -1.0), castLen, 0.35, nil, up)
	if gHit ~= nil then
		local floorH = Math3D.dot(gHit.point, up) + entry.radius
		if hPos <= floorH + 0.01 and (floorH - hPrev) <= (entry.radius + 0.6) then
			local gMat = SurfaceMaterials.get(gHit.materialName)
			if gMat.reset or gMat.collisionReaction == "reset" then
				entry.hasHitSomething = true
			else
				entry.pos = Math3D.add(entry.pos, Math3D.scale(up, floorH - hPos))
				local vnNow = Math3D.dot(entry.vel, up)
				if vnNow < 0.0 then
					local vnOut = if math.abs(vnNow) < 1.5 then 0.0 else -vnNow * entry.restitution
					entry.vel = Math3D.add(entry.vel, Math3D.scale(up, vnOut - vnNow))
				end
			end
		end
	end
end

-- Advance all active Flyables by one 120 Hz fixed step (server & client prediction parity).
-- Order follows World::update: all projectiles move, then all collisions resolve (world.cpp:L1215-L1219).
function Flyable.step(
	world: FlyableWorldState,
	karts: { KartProxy },
	worldQuery: any?,
	dt: number,
	drivelineCenters: { DrivelinePoint }?,
	worldTicks: number?,
	objects: { ObjectProxy }?
)
	local ticksNow = worldTicks or 0
	world.drivelineCenters = drivelineCenters
	local prevPosById: { [number]: Vec3 } = {}
	activeObjects = objects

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
				triggerExplosionHit(entry, nil, karts, true, ticksNow) -- hit(NULL), rubber_ball.cpp:L375-L388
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
				local kartDist = if closest ~= nil then math.sqrt(distSq) else math.huge
				local ball = nearestBasketball(
					world,
					entry.ownerId,
					entry.ownerTeam,
					entry.pos,
					fwdDir,
					math.min(bCfg.MAX_DISTANCE, kartDist),
					math.cos(bCfg.MAX_ATTRACTION_ANGLE_RAD)
				)
				local attractor: Vec3? = nil
				if ball ~= nil then
					attractor = { x = ball.pos.x, y = entry.pos.y, z = ball.pos.z }
				elseif closest ~= nil and kartDist < bCfg.MAX_DISTANCE then
					attractor = closest.pos
				end
				if attractor ~= nil then
					local toTarget = Math3D.sub(attractor, entry.pos)
					local dir = Math3D.normalize(toTarget, fwdDir)
					local cosA = math.clamp(Math3D.dot(fwdDir, dir), -1.0, 1.0)
					if math.acos(cosA) < bCfg.MAX_ATTRACTION_ANGLE_RAD then
						local accel = (bCfg.FORCE_TO_TARGET / bCfg.MASS) * dt
						entry.vel = Math3D.add(entry.vel, Math3D.scale(dir, accel))
					end
				end
			end

			if entry.kind == "bowling" then
				stepBowlingGravityFrame(entry, worldQuery)
			end
			if entry.gravUp ~= nil then
				entry.vel = Math3D.sub(entry.vel, Math3D.scale(entry.gravUp, entry.gravity * dt))
			else
				entry.vel.y -= entry.gravity * dt
			end
			local hitObstacle = false
			local hitPoint: Vec3? = nil

			if entry.kind == "bowling" then
				stepBowlingMotion(entry, prevBallPos, worldQuery, dt, entry.gravUp or WORLD_UP)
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
			if isOwnerImmune(a, k.id) or isTeammate(a.ownerId, a.ownerTeam, k.id, k.team) then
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
			if not hitKart and a.ballReachedTarget == true and k.id == a.targetKartId then
				-- moveTowardsTarget: within a kart length of the target it explodes, whatever its height
				hitKart, tHit = true, 1.0
			end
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

		-- Physical objects (soccer ball / puck): swept segment vs sphere / vertical cylinder.
		if objects ~= nil then
			for objIdx, obj in objects do
				local hitObj, tObj = Flyable.segmentIntersectsObject(prevA, a.pos, a.radius, obj)
				if hitObj then
					table.insert(contacts, {
						tHit = tObj,
						order = math.floor(tObj * 1e6 + 0.5),
						eventType = 2,
						a = a,
						idB = objIdx,
						obj = obj,
					})
				end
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
		elseif contact.obj ~= nil then
			resolveProjectileObjectHit(world, a, contact.obj, posAt(a, contact.tHit), karts, ticksNow)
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
			ownerTeam = e.ownerTeam,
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
			trackedGroundY = e.trackedGroundY,
			currentMaxHeight = e.currentMaxHeight,
			ball = if e.ball ~= nil then RubberBallPath.clone(e.ball) else nil,
			bandState = e.bandState,
			bandTargetKartId = e.bandTargetKartId,
			bandAnchorPos = { e.bandAnchorPos.x, e.bandAnchorPos.y, e.bandAnchorPos.z },
			gravUp = if e.gravUp ~= nil then { e.gravUp.x, e.gravUp.y, e.gravUp.z } else nil,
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
			ownerTeam = n.ownerTeam,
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
			trackedGroundY = n.trackedGroundY or n.pos[2],
			currentMaxHeight = n.currentMaxHeight or ItemTuning.rubberBall.MAX_HEIGHT,
			ball = if n.ball ~= nil then RubberBallPath.clone(n.ball) else nil,
			bandState = n.bandState,
			bandTargetKartId = n.bandTargetKartId,
			bandAnchorPos = { x = n.bandAnchorPos[1], y = n.bandAnchorPos[2], z = n.bandAnchorPos[3] },
			gravUp = if n.gravUp ~= nil then { x = n.gravUp[1], y = n.gravUp[2], z = n.gravUp[3] } else nil,
		})
	end
	world.entries = restored
end

return table.freeze(Flyable)
