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
local UP = v3(0, 1, 0)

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
	-- a ball climbing a curved wall can reach a ceiling it is not heading straight at
	if ball.linVel.y > 0 then
		table.insert(
			rays,
			{ origin = p, dir = UP, length = (if ball.isSphere then ball.radius else ball.halfHeight) + margin }
		)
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
	local pushes = friction < 0
		and tlen > Tuning.NEGATIVE_FRICTION_MIN_SPEED
		and SoccerBall.speed(ball) < Tuning.NEGATIVE_FRICTION_MAX_SPEED
	if tlen > 1e-9 and (friction > 0 or pushes) then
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
		-- negative: the impulse points along the motion (see ArenaModeTuning.NEGATIVE_FRICTION_MIN_SPEED)
		local jt = if pushes then friction * jn else math.min(tlen / effInv, friction * jn)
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

-- Direct projectile hit (bowling ball, cake, basketball) on the soccer ball / puck:
-- launches along the forward impact vector (combining the front-face hit normal `ball.pos - centre` with
-- `impactVel`, strictly enforcing `impulse:Dot(impactVel) > 0` so a forward shot never knocks the puck backwards).
-- Indirect explosions push away from the blast centre scaled by 1 / |diff|^2 (`physical_object.cpp:L721-L748`).
function SoccerBall.handleExplosion(ball: Ball, centre: Vec3, directHit: boolean, impactVel: Vec3?)
	if not ball.enabled then
		return
	end
	local ix, iy, iz = 0.0, 0.0, ItemTuning.EXPLOSION_IMPULSE_OBJECTS
	if directHit then
		local nx = ball.pos.x - centre.x
		local ny = if ball.isSphere and (impactVel == nil or math.abs(impactVel.y) >= 1.0)
			then math.max(0.0, ball.pos.y - centre.y)
			else 0.0
		local nz = ball.pos.z - centre.z
		local nLen = math.sqrt(nx * nx + ny * ny + nz * nz)
		local hasNormal = nLen > 1e-6
		if hasNormal then
			nx, ny, nz = nx / nLen, ny / nLen, nz / nLen
		end

		local vx, vy, vz = 0.0, 0.0, 0.0
		local hasVel = false
		if impactVel ~= nil then
			local vLenXZ = math.sqrt(impactVel.x * impactVel.x + impactVel.z * impactVel.z)
			if vLenXZ > 1e-4 then
				vx, vy, vz = impactVel.x / vLenXZ, 0.0, impactVel.z / vLenXZ
				hasVel = true
			else
				local vLen3 =
					math.sqrt(impactVel.x * impactVel.x + impactVel.y * impactVel.y + impactVel.z * impactVel.z)
				if vLen3 > 1e-4 then
					vx, vy, vz = impactVel.x / vLen3, impactVel.y / vLen3, impactVel.z / vLen3
					hasVel = true
				end
			end
		end

		local dx, dy, dz = 0.0, 0.0, 1.0
		if hasVel and hasNormal then
			local dotNV = nx * vx + ny * vy + nz * vz
			if dotNV < 0.0 then
				-- Clamp any backward normal component (e.g. edge/deep contact) so it never reverses the shot.
				nx -= vx * dotNV
				ny -= vy * dotNV
				nz -= vz * dotNV
				local cLen = math.sqrt(nx * nx + ny * ny + nz * nz)
				if cLen > 1e-6 then
					nx, ny, nz = nx / cLen, ny / cLen, nz / cLen
				else
					nx, ny, nz = vx, vy, vz
				end
			end
			local bx = 0.45 * nx + 0.55 * vx
			local by = 0.45 * ny + 0.55 * vy
			local bz = 0.45 * nz + 0.55 * vz
			local bLen = math.sqrt(bx * bx + by * by + bz * bz)
			if bLen > 1e-6 then
				dx, dy, dz = bx / bLen, by / bLen, bz / bLen
			else
				dx, dy, dz = vx, vy, vz
			end
			if dx * vx + dy * vy + dz * vz <= 0.1 then
				dx, dy, dz = vx, vy, vz
			end
		elseif hasVel then
			dx, dy, dz = vx, vy, vz
		elseif hasNormal then
			dx, dy, dz = nx, ny, nz
		end
		ix = dx * ItemTuning.EXPLOSION_IMPULSE_OBJECTS
		iy = dy * ItemTuning.EXPLOSION_IMPULSE_OBJECTS
		iz = dz * ItemTuning.EXPLOSION_IMPULSE_OBJECTS
	else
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
	if query.updraft ~= nil then
		query.updraft(ball.pos, ball.linVel, dt)
	end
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

local function kartXZBasis(state: KartSolver.KartState): (number, number, number, number)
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
	return rx, rz, fx, fz
end

-- Returns (depth, outNx, outNz) where (outNx, outNz) points from the kart bumper outward toward the ball/puck.
local function sweptRectCircleContact(
	state: KartSolver.KartState,
	ballPrevX: number,
	ballPrevZ: number,
	ballCurX: number,
	ballCurZ: number,
	radius: number
): (number?, number?, number?)
	local rx, rz, fx, fz = kartXZBasis(state)
	local hw, hl = 0.5 * state.profile.width, 0.5 * state.profile.length
	local dx, dz = ballCurX - state.pos.x, ballCurZ - state.pos.z
	local u = dx * rx + dz * rz
	local w = dx * fx + dz * fz
	local qu, qw = math.clamp(u, -hw, hw), math.clamp(w, -hl, hl)
	local ex, ez = u - qu, w - qw
	local dist = math.sqrt(ex * ex + ez * ez)
	local SKIN = 0.002

	if dist <= radius then
		if dist > 1e-6 then
			local lnx, lnz = ex / dist, ez / dist
			return (radius - dist) + SKIN, lnx * rx + lnz * fx, lnx * rz + lnz * fz
		end
		local pu, pw = hw - math.abs(u), hl - math.abs(w)
		if pu < pw then
			local s = if u >= 0 then 1.0 else -1.0
			return radius + pu + SKIN, s * rx, s * rz
		end
		local s = if w >= 0 then 1.0 else -1.0
		return radius + pw + SKIN, s * fx, s * fz
	end

	-- Swept check in kart local XZ so high-speed relative motion cannot tunnel past the bumper.
	local kPrev = state.prevPos or state.pos
	local pdx, pdz = ballPrevX - kPrev.x, ballPrevZ - kPrev.z
	local u0 = pdx * rx + pdz * rz
	local w0 = pdx * fx + pdz * fz
	local du, dw = u - u0, w - w0
	local segLenSq = du * du + dw * dw
	if segLenSq < 1e-10 then
		return nil
	end

	-- Sample closest approach along the relative segment [0, 1] using 4 subdivisions + analytic OBB distance.
	local bestT = 1.0
	local bestDist = dist
	for k = 0, 8 do
		local t = k / 8
		local ut = u0 + du * t
		local wt = w0 + dw * t
		local qut, qwt = math.clamp(ut, -hw, hw), math.clamp(wt, -hl, hl)
		local dtSq = (ut - qut) * (ut - qut) + (wt - qwt) * (wt - qwt)
		if dtSq <= radius * radius then
			local d = math.sqrt(dtSq)
			if d < bestDist or bestDist > radius then
				bestDist = d
				bestT = t
			end
			break
		end
	end

	if bestDist > radius then
		return nil
	end

	local uh = u0 + du * bestT
	local wh = w0 + dw * bestT
	local qhu, qhw = math.clamp(uh, -hw, hw), math.clamp(wh, -hl, hl)
	local ehx, ehz = uh - qhu, wh - qhw
	local ehl = math.sqrt(ehx * ehx + ehz * ehz)
	local lnx: number, lnz: number
	if ehl > 1e-6 then
		lnx, lnz = ehx / ehl, ehz / ehl
	else
		local pu, pw = hw - math.abs(uh), hl - math.abs(wh)
		if pu < pw then
			lnx, lnz = if uh >= 0 then 1.0 else -1.0, 0.0
		else
			lnx, lnz = 0.0, if wh >= 0 then 1.0 else -1.0
		end
	end
	local depth = (hw * math.abs(lnx) + hl * math.abs(lnz) + radius - (u * lnx + w * lnz)) + SKIN
	if depth <= 0 then
		return nil
	end
	return depth, lnx * rx + lnz * fx, lnx * rz + lnz * fz
end

-- A kart on a wall or ceiling: its hull (the same box as below, in the kart's own frame) against the ball as a sphere,
-- resolved along the 3-D contact normal, so a hit can lift or drive the ball. STK collides the chassis in 3-D always;
-- upright karts keep the horizontal contact below (docs/divergences.md).
local function collideTiltedKart(ball: Ball, kartId: number, state: KartSolver.KartState): boolean
	local right, up, fwd = Math3D.quatBasis(state.rot)
	local d = Math3D.sub(ball.pos, state.pos)
	local x, y, z = Math3D.dot(d, right), Math3D.dot(d, up), Math3D.dot(d, fwd)
	local hw, hl = 0.5 * state.profile.width, 0.5 * state.profile.length
	local ex = x - math.clamp(x, -hw, hw)
	local ey = y - math.clamp(y, -0.35, state.profile.collisionHeight)
	local ez = z - math.clamp(z, -hl, hl)
	local dist = math.sqrt(ex * ex + ey * ey + ez * ez)
	if dist >= ball.radius then
		return false
	end
	local n = up -- the centre is inside the hull: out through the top
	local depth = ball.radius + 0.002
	if dist > 1e-6 then
		n = Math3D.scale(
			Math3D.add(Math3D.add(Math3D.scale(right, ex), Math3D.scale(up, ey)), Math3D.scale(fwd, ez)),
			1 / dist
		)
		depth = ball.radius - dist + 0.002
	end
	ball.hitter = kartId
	ball.lastKartContactTick = ball.tick
	ball.pos = Math3D.add(ball.pos, Math3D.scale(n, depth))
	local vClose = Math3D.dot(Math3D.sub(state.linVel, ball.linVel), n)
	if vClose > 0 then
		local kartRest = Math3D.evalPiecewiseLinear(Tuning.KART_RESTITUTION_CURVE :: any, math.abs(state.speed))
		local e = if vClose > Tuning.RESTITUTION_VELOCITY_THRESHOLD then ball.spec.restitution * kartRest else 0.0
		local invKart = 1.0 / math.max(1.0, state.profile.mass)
		local impulse = (1.0 + e) * vClose / (invKart + ball.invMass)
		ball.linVel = Math3D.add(ball.linVel, Math3D.scale(n, impulse * ball.invMass))
		state.linVel = Math3D.sub(state.linVel, Math3D.scale(n, impulse * invKart))
		applyFactors(ball)
	end
	return true
end

-- Kart vs ball after the kart's own step (physics.cpp:L239-L297 contact handling, L290-L294 hitter).
-- Contact is resolved horizontally like every other movable (TrackObjectWorld.collideKart). The impulse uses the
-- combined restitution ball * kart(speed) (stk_config.xml:L480, kart.cpp:L1454), and no tangential friction
-- (kart-friction 0, kart_characteristics.xml:L133). Returns true when the kart touched the ball.
function SoccerBall.collideKart(
	ball: Ball,
	kartId: number,
	state: KartSolver.KartState,
	query: KartSolver.WorldQuery?
): boolean
	if not ball.enabled or KartSolver.isDriverInputSuppressed(state) then
		return false
	end
	local _, kartUp = Math3D.quatBasis(state.rot)
	if kartUp.y < Tuning.KART_BALL_TILTED_UP_Y then
		return collideTiltedKart(ball, kartId, state)
	end
	local ballBottom = ball.pos.y - ball.halfHeight
	local ballTop = ball.pos.y + ball.halfHeight
	local kartBottom = state.pos.y - 0.35
	local kartTop = state.pos.y + state.profile.collisionHeight
	if math.min(ballTop, kartTop) - math.max(ballBottom, kartBottom) <= 0 then
		return false
	end
	local depth, outNx, outNz =
		sweptRectCircleContact(state, ball.prevPos.x, ball.prevPos.z, ball.pos.x, ball.pos.z, ball.radius)
	if depth == nil then
		return false
	end
	local ox, oz = outNx :: number, outNz :: number
	-- KartSolver.applyObstacleContact expects the normal pointing from the ball toward the kart.
	local nxN, nzN = -ox, -oz
	ball.hitter = kartId
	ball.lastKartContactTick = ball.tick
	local kartRest = Math3D.evalPiecewiseLinear(Tuning.KART_RESTITUTION_CURVE :: any, math.abs(state.speed))
	local vClose = (state.linVel.x - ball.linVel.x) * ox + (state.linVel.z - ball.linVel.z) * oz
	local e = if vClose > Tuning.RESTITUTION_VELOCITY_THRESHOLD then ball.spec.restitution * kartRest else 0.0
	local kx, kz = state.pos.x, state.pos.z
	local impulse =
		KartSolver.applyObstacleContact(state, nxN, nzN, depth, ball.linVel.x, ball.linVel.z, ball.invMass, e)
	-- The kart was pushed out by its share of the overlap; the ball takes the rest along +outN.
	local kartMoved = (state.pos.x - kx) * nxN + (state.pos.z - kz) * nzN
	local ballMove = math.max(0.0, depth - kartMoved)
	if query ~= nil and ballMove > 1e-4 then
		local hit = query.raycast(ball.pos, v3(ox, 0, oz), ball.radius + ballMove)
		if hit ~= nil then
			local maxMove = math.max(0.0, (hit.distance or 0) - ball.radius - 0.002)
			if maxMove < ballMove then
				local blocked = ballMove - maxMove
				state.pos.x += nxN * blocked
				state.pos.z += nzN * blocked
				state.lastSafePos = { x = state.pos.x, y = state.pos.y, z = state.pos.z }
				ballMove = maxMove
			end
		end
	end
	ball.pos.x += ox * ballMove
	ball.pos.z += oz * ballMove
	if impulse > 0 then
		ball.linVel.x += ox * impulse * ball.invMass
		ball.linVel.z += oz * impulse * ball.invMass
	end
	return true
end

-- Kinematic mover vs ball (e.g. hole_drop's chute pushers sweeping the puck across the goal line).
-- Enforces minimum half-extents so thin plane meshes (pusher_blue / pusher_red) cannot be tunnelled through.
function SoccerBall.collideMover(ball: Ball, pos: Vec3, half: Vec3, linVel: Vec3): boolean
	if not ball.enabled then
		return false
	end
	local hx = math.max(half.x, 0.25)
	local hy = math.max(half.y, 0.25)
	local hz = math.max(half.z, 0.35)
	local ballBottom = ball.pos.y - ball.halfHeight
	local ballTop = ball.pos.y + ball.halfHeight
	if math.min(ballTop, pos.y + hy) - math.max(ballBottom, pos.y - hy) <= 0 then
		return false
	end
	local dx = ball.pos.x - pos.x
	local dz = ball.pos.z - pos.z
	local qx = math.clamp(dx, -hx, hx)
	local qz = math.clamp(dz, -hz, hz)
	local ex, ez = dx - qx, dz - qz
	local distSq = ex * ex + ez * ez
	if distSq > ball.radius * ball.radius then
		return false
	end
	local nx, nz, depth
	if distSq > 1e-12 then
		local dist = math.sqrt(distSq)
		nx, nz = ex / dist, ez / dist
		depth = (ball.radius - dist) + 0.002
	else
		local px, pz = hx - math.abs(dx), hz - math.abs(dz)
		if px < pz then
			nx = if dx >= 0 then 1.0 else -1.0
			nz = 0.0
			depth = ball.radius + px + 0.002
		else
			nx = 0.0
			nz = if dz >= 0 then 1.0 else -1.0
			depth = ball.radius + pz + 0.002
		end
	end
	ball.pos.x += nx * depth
	ball.pos.z += nz * depth
	-- Cyclic IPO movers (hole_drop/scene.xml:L18-L29 pusher_blue / pusher_red) wrap ±75 -> ±41.5 in 1 tick (~4020 m/s);
	-- depenetrate without imparting a wrap-tick impulse spike (real sweeps are <= ~50.25 m/s).
	local mvx, mvz = linVel.x, linVel.z
	if mvx * mvx + mvz * mvz > 200.0 * 200.0 then
		mvx, mvz = 0.0, 0.0
	end
	local vn = (ball.linVel.x - mvx) * nx + (ball.linVel.z - mvz) * nz
	if vn < 0 then
		local j = -(1.0 + ball.spec.restitution) * vn
		ball.linVel.x += nx * j
		ball.linVel.z += nz * j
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
