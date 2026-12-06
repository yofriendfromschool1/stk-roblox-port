--!strict
-- src/shared/sim/SoccerBall.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/physics/physical_object.cpp:L72-L130, L300-L362, L575-L612, L668-L718 (soccer ball body: shape,
-- mass, friction, restitution, damping, linear/angular factor), src/physics/physics.cpp:L290-L294 (kart contact
-- records the hitter; no impulse boost), src/physics/triangle_mesh.cpp:L199 (track restitution 0.8) and Bullet's
-- contact rules (restitution and friction are the product of both bodies; sphere inertia 0.4 m r^2)
-- (STK 1.5 rev 18627). Bullet's raycast vehicle / discrete solver cannot be ported (AGENTS.md accepted
-- divergence); this is a fixed-step rigid body that reproduces the same combine rules.
--
-- Two shapes exist upstream: a rolling `sphere` (soccer_field, oasis, xr_soccer, lasdunassoccer) and the
-- `cylinderY` hockey puck (icy_soccer_field, hole_drop) whose angular-factor "0 1 0" lets it spin about Y only,
-- so it slides instead of rolling. Frame: STK metres, +Y up (like KartSolver). Deterministic: no randomness,
-- no wall-clock input.

local ItemTuning = require("../ItemTuning")
local KartSolver = require("./KartSolver")
local Math3D = require("./Math3D")
local Tuning = require("../race/modes/ArenaModeTuning")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

export type Spec = {
	id: string,
	shape: string, -- "sphere" | "cylinderY"
	mass: number,
	friction: number,
	restitution: number,
	linearDamping: number,
	angularDamping: number,
	linearFactor: Vec3,
	angularFactor: Vec3,
	pos: Vec3,
	halfExtents: Vec3,
}

export type Ball = {
	spec: Spec,
	isSphere: boolean,
	radius: number, -- sphere radius, or the cylinder's horizontal radius
	halfHeight: number, -- sphere radius, or half the cylinder height
	invMass: number,
	invInertia: number, -- sphere only (0 for the puck: its only free rotation is a yaw spin)
	invYawInertia: number, -- puck only: 1 / (m r^2 / 2), btCylinderShape inertia about its axis (0 for a sphere)
	pos: Vec3,
	prevPos: Vec3, -- position at the start of the last step (goal-line crossing test)
	rot: Quat,
	linVel: Vec3,
	angVel: Vec3,
	enabled: boolean,
	hitter: number?, -- world id of the last kart that touched the ball (physics.cpp:L290-L294)
	onGround: boolean,
	lastKartContactTick: number,
	tick: number,
}

type Ray = { origin: Vec3, dir: Vec3, length: number }

local SoccerBall = {}

local function v3(x: number, y: number, z: number): Vec3
	return { x = x, y = y, z = z }
end

function SoccerBall.create(spec: Spec): Ball
	local isSphere = spec.shape == "sphere"
	assert(isSphere or spec.shape == "cylinderY", "unsupported ball shape " .. spec.shape)
	assert(spec.mass > 0, "a soccer ball must be dynamic (mass > 0)")
	local radius = spec.halfExtents.x
	local halfHeight = if isSphere then radius else spec.halfExtents.y
	local invMass = 1.0 / spec.mass
	local inertia = Tuning.SPHERE_INERTIA_FACTOR * spec.mass * radius * radius
	return {
		spec = spec,
		isSphere = isSphere,
		radius = radius,
		halfHeight = halfHeight,
		invMass = invMass,
		invInertia = if isSphere then 1.0 / inertia else 0.0,
		invYawInertia = if isSphere
			then 0.0
			else 1.0 / (Tuning.CYLINDER_AXIS_INERTIA_FACTOR * spec.mass * radius * radius),
		pos = v3(spec.pos.x, spec.pos.y, spec.pos.z),
		prevPos = v3(spec.pos.x, spec.pos.y, spec.pos.z),
		rot = Math3D.quatIdentity(),
		linVel = v3(0, 0, 0),
		angVel = v3(0, 0, 0),
		enabled = false, -- soccer_world.cpp:L388-L393: the ball is enabled in onGo
		hitter = nil,
		onGround = false,
		lastKartContactTick = -1,
		tick = 0,
	}
end

-- PhysicalObject::reset (physical_object.cpp:L708-L718): back to the initial pose, at rest.
function SoccerBall.reset(ball: Ball)
	ball.pos = v3(ball.spec.pos.x, ball.spec.pos.y, ball.spec.pos.z)
	ball.prevPos = v3(ball.pos.x, ball.pos.y, ball.pos.z)
	ball.rot = Math3D.quatIdentity()
	ball.linVel = v3(0, 0, 0)
	ball.angVel = v3(0, 0, 0)
	ball.onGround = false
	ball.hitter = nil
end

function SoccerBall.setEnabled(ball: Ball, enabled: boolean)
	ball.enabled = enabled
end

function SoccerBall.speed(ball: Ball): number
	return math.sqrt(ball.linVel.x * ball.linVel.x + ball.linVel.y * ball.linVel.y + ball.linVel.z * ball.linVel.z)
end

-- Extent of the shape along -n for a contact plane with outward normal n.
local function support(ball: Ball, ny: number): number
	if ball.isSphere then
		return ball.radius
	end
	local a = math.abs(ny)
	return ball.halfHeight * a + ball.radius * math.sqrt(math.max(0.0, 1.0 - a * a))
end

-- Rays cast from the body to find the surfaces it touches. A fan around the shape stands in for Bullet's
-- discrete contact manifold; a ray along the velocity catches a fast approach before it tunnels.
local HORIZONTAL_DIRS: { Vec3 } = {}
local DIAGONAL_DOWN_DIRS: { Vec3 } = {}
do
	local c45 = math.sqrt(0.5)
	for k = 0, 7 do
		local a = k * math.pi / 4
		table.insert(HORIZONTAL_DIRS, v3(math.cos(a), 0, math.sin(a)))
	end
	for k = 0, 3 do
		local a = k * math.pi / 2
		table.insert(DIAGONAL_DOWN_DIRS, v3(math.cos(a) * c45, -c45, math.sin(a) * c45))
	end
end
local DOWN = v3(0, -1, 0)

local function buildRays(ball: Ball, dt: number): { Ray }
	local margin = Tuning.BALL_RAY_MARGIN_M
	local p = ball.pos
	local rays: { Ray } = {}
	local reach = ball.radius + margin
	for _, d in HORIZONTAL_DIRS do
		table.insert(rays, { origin = p, dir = d, length = reach })
	end
	if ball.isSphere then
		table.insert(rays, { origin = p, dir = DOWN, length = reach })
		for _, d in DIAGONAL_DOWN_DIRS do
			table.insert(rays, { origin = p, dir = d, length = reach })
		end
	else
		local down = ball.halfHeight + margin
		table.insert(rays, { origin = p, dir = DOWN, length = down })
		local rim = ball.radius * 0.9
		for _, d in { v3(1, 0, 0), v3(-1, 0, 0), v3(0, 0, 1), v3(0, 0, -1) } do
			table.insert(rays, {
				origin = v3(p.x + d.x * rim, p.y, p.z + d.z * rim),
				dir = DOWN,
				length = down,
			})
		end
	end
	local speed = SoccerBall.speed(ball)
	if speed > 1e-3 then
		local inv = 1.0 / speed
		table.insert(rays, {
			origin = p,
			dir = v3(ball.linVel.x * inv, ball.linVel.y * inv, ball.linVel.z * inv),
			length = reach + speed * dt,
		})
	end
	return rays
end

type Plane = { px: number, py: number, pz: number, nx: number, ny: number, nz: number }

local COS_COPLANAR = math.cos(math.rad(Tuning.COPLANAR_MAX_ANGLE_DEG))

-- The fan of rays often hits one triangle several times (centre, rim and diagonal rays all land on the floor): keep a
-- single contact per surface, like Bullet's one manifold point, so a flat floor is never solved five times.
local function addPlane(planes: { Plane }, pl: Plane)
	for _, e in planes do
		if e.nx * pl.nx + e.ny * pl.ny + e.nz * pl.nz >= COS_COPLANAR then
			local offset = (pl.px - e.px) * e.nx + (pl.py - e.py) * e.ny + (pl.pz - e.pz) * e.nz
			if math.abs(offset) <= Tuning.COPLANAR_MAX_OFFSET_M then
				return
			end
		end
	end
	table.insert(planes, pl)
end

local function gatherPlanes(ball: Ball, query: KartSolver.WorldQuery, dt: number): { Plane }
	local planes: { Plane } = {}
	for _, ray in buildRays(ball, dt) do
		local hit = query.raycast(ray.origin, ray.dir, ray.length)
		if hit ~= nil then
			local n = hit.normal
			-- A back-face hit (ray started inside the surface) still describes the plane: face it at the ray origin.
			if n.x * ray.dir.x + n.y * ray.dir.y + n.z * ray.dir.z > 0 then
				n = v3(-n.x, -n.y, -n.z)
			end
			addPlane(planes, { px = hit.point.x, py = hit.point.y, pz = hit.point.z, nx = n.x, ny = n.y, nz = n.z })
		end
	end
	return planes
end

-- One contact with a static plane: Bullet's impulse model with combined restitution and friction.
local function solvePlaneVelocity(ball: Ball, pl: Plane, restitution: number, friction: number)
	local v, w = ball.linVel, ball.angVel
	local nx, ny, nz = pl.nx, pl.ny, pl.nz
	-- Lever arm from the centre to the contact point. A sphere touches along -n; the puck touches walls with its rim
	-- (horizontal arm) and the floor with its base (no arm), and only its yaw is free, so the arm is horizontal.
	local rcx, rcy, rcz = -nx * ball.radius, -ny * (if ball.isSphere then ball.radius else 0.0), -nz * ball.radius
	-- velocity of the contact point: v + w x rc
	local cvx = v.x + (w.y * rcz - w.z * rcy)
	local cvy = v.y + (w.z * rcx - w.x * rcz)
	local cvz = v.z + (w.x * rcy - w.y * rcx)
	local vn = cvx * nx + cvy * ny + cvz * nz
	if vn >= 0 then
		return
	end
	local e = if vn < -Tuning.RESTITUTION_VELOCITY_THRESHOLD then restitution else 0.0
	-- Normal impulse (static plane: only the ball's inverse mass counts; the normal passes through the centre of
	-- a sphere so rotation does not enter).
	local jn = -(1.0 + e) * vn / ball.invMass
	v.x += nx * jn * ball.invMass
	v.y += ny * jn * ball.invMass
	v.z += nz * jn * ball.invMass
	-- Coulomb friction on the tangential contact velocity (Bullet: mu = product of both bodies).
	local tx, ty, tz = cvx - vn * nx, cvy - vn * ny, cvz - vn * nz
	local tlen = math.sqrt(tx * tx + ty * ty + tz * tz)
	if tlen > 1e-9 and friction > 0 then
		tx, ty, tz = tx / tlen, ty / tlen, tz / tlen
		-- effective inverse mass along the tangent: m^-1 + (rc x t)^2 / I for the rolling sphere, m^-1 otherwise
		local effInv = ball.invMass
		if ball.isSphere then
			local cx = rcy * tz - rcz * ty
			local cy = rcz * tx - rcx * tz
			local cz = rcx * ty - rcy * tx
			effInv += ball.invInertia * (cx * cx + cy * cy + cz * cz)
		else
			local cy = rcz * tx - rcx * tz -- only the yaw component of rc x t reaches the puck
			effInv += ball.invYawInertia * cy * cy
		end
		local jt = math.min(tlen / effInv, friction * jn)
		v.x -= tx * jt * ball.invMass
		v.y -= ty * jt * ball.invMass
		v.z -= tz * jt * ball.invMass
		-- torque = rc x (-jt * t)
		local fx, fy, fz = -tx * jt, -ty * jt, -tz * jt
		if ball.isSphere then
			w.x += (rcy * fz - rcz * fy) * ball.invInertia
			w.y += (rcz * fx - rcx * fz) * ball.invInertia
			w.z += (rcx * fy - rcy * fx) * ball.invInertia
		else
			w.y += (rcz * fx - rcx * fz) * ball.invYawInertia
		end
	end
end

local function applyFactors(ball: Ball)
	local lf, af = ball.spec.linearFactor, ball.spec.angularFactor
	ball.linVel.x *= lf.x
	ball.linVel.y *= lf.y
	ball.linVel.z *= lf.z
	ball.angVel.x *= af.x
	ball.angVel.y *= af.y
	ball.angVel.z *= af.z
end

-- PhysicalObject::handleExplosion (physical_object.cpp:L721-L748): a direct hit adds a central impulse of
-- (0, 0, impulse-objects) along world +Z whatever the projectile's direction; any other explosion pushes the body away
-- from its centre with impulse * diff / |diff|^2 ("somewhat larger, which is actually more fun"). stk_config.xml:L252
-- gives impulse-objects = 500. Bullet's applyCentralImpulse changes the velocity by impulse * invMass * linearFactor.
function SoccerBall.handleExplosion(ball: Ball, centre: Vec3, directHit: boolean)
	if not ball.enabled then
		return
	end
	local ix, iy, iz = 0.0, 0.0, ItemTuning.EXPLOSION_IMPULSE_OBJECTS
	if not directHit then
		local dx, dy, dz = ball.pos.x - centre.x, ball.pos.y - centre.y, ball.pos.z - centre.z
		local len2 = dx * dx + dy * dy + dz * dz
		if len2 < 1e-6 then
			return -- an explosion exactly at the body's origin has no direction
		end
		local k = ItemTuning.EXPLOSION_IMPULSE_OBJECTS / len2
		ix, iy, iz = dx * k, dy * k, dz * k
	end
	local lf = ball.spec.linearFactor
	ball.linVel.x += ix * ball.invMass * lf.x
	ball.linVel.y += iy * ball.invMass * lf.y
	ball.linVel.z += iz * ball.invMass * lf.z
end

-- One fixed step: gravity, damping, integration and contacts with the track (physical_object.cpp:L668-L673;
-- Bullet applies gravity, then damping `v *= (1 - damping)^dt`, then integrates). `gravity` defaults to the
-- track default (track.cpp:L536).
function SoccerBall.step(ball: Ball, query: KartSolver.WorldQuery, dt: number, gravity: number?)
	ball.prevPos = v3(ball.pos.x, ball.pos.y, ball.pos.z)
	ball.tick += 1
	if not ball.enabled then
		return
	end
	local spec = ball.spec
	ball.linVel.y -= (gravity or Tuning.BALL_GRAVITY) * dt
	local lin = (1.0 - spec.linearDamping) ^ dt
	local ang = (1.0 - spec.angularDamping) ^ dt
	ball.linVel.x *= lin
	ball.linVel.y *= lin
	ball.linVel.z *= lin
	ball.angVel.x *= ang
	ball.angVel.y *= ang
	ball.angVel.z *= ang
	applyFactors(ball)

	ball.pos.x += ball.linVel.x * dt
	ball.pos.y += ball.linVel.y * dt
	ball.pos.z += ball.linVel.z * dt
	if ball.isSphere then
		ball.rot = Math3D.quatIntegrateAngVel(ball.rot, ball.angVel, dt)
	else
		ball.rot = Math3D.quatIntegrateAngVel(ball.rot, v3(0, ball.angVel.y, 0), dt)
	end

	local restitution = spec.restitution * Tuning.TRACK_RESTITUTION
	local friction = spec.friction * Tuning.TRACK_FRICTION
	local planes = gatherPlanes(ball, query, dt)
	ball.onGround = false
	for _ = 1, Tuning.BALL_STEP_ITERATIONS do
		local moved = false
		for _, pl in planes do
			local dist = (ball.pos.x - pl.px) * pl.nx + (ball.pos.y - pl.py) * pl.ny + (ball.pos.z - pl.pz) * pl.nz
			local pen = support(ball, pl.ny) - dist
			if pen > 0 then
				ball.pos.x += pl.nx * pen
				ball.pos.y += pl.ny * pen
				ball.pos.z += pl.nz * pen
				moved = true
				if pl.ny > 0.5 then
					ball.onGround = true
				end
				solvePlaneVelocity(ball, pl, restitution, friction)
			end
		end
		if not moved then
			break
		end
	end
	applyFactors(ball)
end

-- ===== Kart contact =====

local function rectCircleContact(
	state: KartSolver.KartState,
	cx: number,
	cz: number,
	radius: number
): (number?, number?, number?)
	local right, _, fwd = Math3D.quatBasis(state.rot)
	local rl = math.sqrt(right.x * right.x + right.z * right.z)
	local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
	local rx, rz = 1.0, 0.0
	if rl > 1e-6 then
		rx, rz = right.x / rl, right.z / rl
	end
	local fx, fz = 0.0, 1.0
	if fl > 1e-6 then
		fx, fz = fwd.x / fl, fwd.z / fl
	end
	local hw, hl = 0.5 * state.profile.width, 0.5 * state.profile.length
	local dx, dz = cx - state.pos.x, cz - state.pos.z
	local u = dx * rx + dz * rz
	local w = dx * fx + dz * fz
	local qu, qw = math.clamp(u, -hw, hw), math.clamp(w, -hl, hl)
	local ex, ez = u - qu, w - qw
	local dist = math.sqrt(ex * ex + ez * ez)
	if dist > radius then
		return nil
	end
	if dist > 1e-6 then
		local lx, lz = -ex / dist, -ez / dist
		return radius - dist, lx * rx + lz * fx, lx * rz + lz * fz
	end
	local pu, pw = hw - math.abs(u), hl - math.abs(w)
	if pu < pw then
		local s = if u >= 0 then -1.0 else 1.0
		return radius + pu, s * rx, s * rz
	end
	local s = if w >= 0 then -1.0 else 1.0
	return radius + pw, s * fx, s * fz
end

-- Kart vs ball after the kart's own step (physics.cpp:L239-L297 contact handling, L290-L294 hitter).
-- Contact is resolved horizontally like every other movable (TrackObjectWorld.collideKart). The impulse uses the
-- combined restitution ball * kart(speed) (stk_config.xml:L480, kart.cpp:L1454), and no tangential friction
-- (kart-friction 0, kart_characteristics.xml:L133). Returns true when the kart touched the ball.
function SoccerBall.collideKart(ball: Ball, kartId: number, state: KartSolver.KartState): boolean
	if not ball.enabled or KartSolver.isDriverInputSuppressed(state) then
		return false
	end
	local ballBottom = ball.pos.y - ball.halfHeight
	local ballTop = ball.pos.y + ball.halfHeight
	local kartBottom = state.pos.y
	local kartTop = state.pos.y + state.profile.collisionHeight
	if math.min(ballTop, kartTop) - math.max(ballBottom, kartBottom) <= 0 then
		return false
	end
	local depth, nx, nz = rectCircleContact(state, ball.pos.x, ball.pos.z, ball.radius)
	if depth == nil then
		return false
	end
	local nxN, nzN = nx :: number, nz :: number
	-- the normal points from the ball toward the kart (see applyObstacleContact)
	ball.hitter = kartId
	ball.lastKartContactTick = ball.tick
	local kartRest = Math3D.evalPiecewiseLinear(Tuning.KART_RESTITUTION_CURVE :: any, math.abs(state.speed))
	local vRelN = (state.linVel.x - ball.linVel.x) * nxN + (state.linVel.z - ball.linVel.z) * nzN
	local e = if vRelN < -Tuning.RESTITUTION_VELOCITY_THRESHOLD then ball.spec.restitution * kartRest else 0.0
	local kx, kz = state.pos.x, state.pos.z
	local impulse =
		KartSolver.applyObstacleContact(state, nxN, nzN, depth, ball.linVel.x, ball.linVel.z, ball.invMass, e)
	-- The kart was pushed out by its share of the overlap; the ball takes the rest, along -n.
	local kartMoved = (state.pos.x - kx) * nxN + (state.pos.z - kz) * nzN
	local ballMove = math.max(0.0, depth - kartMoved)
	ball.pos.x -= nxN * ballMove
	ball.pos.z -= nzN * ballMove
	if impulse > 0 then
		ball.linVel.x -= nxN * impulse * ball.invMass
		ball.linVel.z -= nzN * impulse * ball.invMass
	end
	return true
end

-- ===== Replication =====

export type NetState = { number }

-- { px, py, pz, vx, vy, vz, qw, qx, qy, qz, wx, wy, wz, hitter or -1 }
function SoccerBall.capture(ball: Ball): NetState
	return {
		ball.pos.x,
		ball.pos.y,
		ball.pos.z,
		ball.linVel.x,
		ball.linVel.y,
		ball.linVel.z,
		ball.rot.w,
		ball.rot.x,
		ball.rot.y,
		ball.rot.z,
		ball.angVel.x,
		ball.angVel.y,
		ball.angVel.z,
		ball.hitter or -1,
	}
end

function SoccerBall.apply(ball: Ball, s: NetState)
	ball.prevPos = v3(ball.pos.x, ball.pos.y, ball.pos.z)
	ball.pos = v3(s[1], s[2], s[3])
	ball.linVel = v3(s[4], s[5], s[6])
	ball.rot = { w = s[7], x = s[8], y = s[9], z = s[10] }
	ball.angVel = v3(s[11], s[12], s[13])
	ball.hitter = if s[14] >= 0 then s[14] else nil
end

return SoccerBall
