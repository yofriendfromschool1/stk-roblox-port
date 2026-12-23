--!strict
-- tests/RubberBall.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The basketball follows rubber_ball.cpp: along the driveline, then straight at the leader, and it gives up once the
-- leader has slipped behind it. It must never circle its target, jump in height, or let an item pass underneath.

local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local GreyboxProtocol = require("../src/shared/net/GreyboxProtocol")
local ItemTuning = require("../src/shared/ItemTuning")
local Math3D = require("../src/shared/sim/Math3D")
local RubberBallPath = require("../src/shared/sim/RubberBallPath")
local TrackRegistry = require("../src/shared/track/TrackRegistry")

export type TestCase = { name: string, fn: () -> () }
type Vec3 = Math3D.Vec3

local DT = FixedStep.FIXED_DT
local TARGET, OWNER = 1, 2

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local function plane(wallAtX: number?): any
	return {
		raycast = function(o: Vec3, d: Vec3, length: number): any
			if wallAtX ~= nil and math.abs(d.x) > 1e-6 then
				local t = (wallAtX - o.x) / d.x
				if t >= 0 and t <= length then
					return {
						distance = t,
						point = { x = wallAtX, y = o.y + d.y * t, z = o.z + d.z * t },
						normal = { x = -math.sign(d.x), y = 0, z = 0 },
						materialName = "wall.jpg",
					}
				end
			end
			if d.y >= -1e-6 then
				return nil
			end
			local t = -o.y / d.y
			if t < 0 or t > length then
				return nil
			end
			return {
				distance = t,
				point = { x = o.x + d.x * t, y = 0, z = o.z + d.z * t },
				normal = { x = 0, y = 1, z = 0 },
				materialName = "road.jpg",
			}
		end,
	}
end

-- Stadium loop: two 200 m straights 40 m apart.
local LOOP: { { x: number, y: number, z: number } } = {}
for i = 0, 19 do
	table.insert(LOOP, { x = 0, y = 0, z = i * 10 })
end
for a = 0, 8 do
	local t = a / 8 * math.pi
	table.insert(LOOP, { x = 20 - 20 * math.cos(t), y = 0, z = 200 + 20 * math.sin(t) })
end
for i = 19, 0, -1 do
	table.insert(LOOP, { x = 40, y = 0, z = i * 10 })
end
for a = 0, 8 do
	local t = a / 8 * math.pi
	table.insert(LOOP, { x = 20 + 20 * math.cos(t), y = 0, z = -10 - 20 * math.sin(t) })
end

type Kart = { proxy: Flyable.KartProxy, hits: number }

local function kart(id: number, rank: number, x: number, y: number, z: number): Kart
	local self = { hits = 0 } :: any
	self.proxy = {
		id = id,
		rank = rank,
		pos = { x = x, y = y, z = z },
		rot = Math3D.quatIdentity(),
		linVel = { x = 0, y = 0, z = 0 },
		speed = 0,
		length = 2,
		width = 0.9,
		height = 0.75,
		baseMaxSpeed = 24,
		isInvulnerable = false,
		isInAnimation = false,
		isShielded = false,
		hasBomb = false,
		onExplode = function()
			self.hits += 1
		end,
		onShieldHit = function() end,
		onSquash = function() end,
		onPlungerFace = function() end,
		onRubberBandPull = function() end,
	}
	return self
end

-- One ball after `target`; `drive` moves the target each tick. Returns what the ball did.
local function chase(drive: (sec: number, ball: Flyable.FlyableEntry, target: Kart) -> (), seconds: number, query: any)
	local w = Flyable.createWorld()
	local target, owner = kart(TARGET, 1, 0, 0.3, 60), kart(OWNER, 2, 0, 0.3, 0)
	local proxies = { target.proxy, owner.proxy }
	local ball = Flyable.spawnRubberBall(w, owner.proxy, proxies, LOOP)
	local out = { hits = 0, goneAt = nil :: number?, turnedDeg = 0.0, maxRise = 0.0, maxStep = 0.0, endPos = ball.pos }
	local lastYaw: number? = nil
	for tick = 1, seconds * 120 do
		local sec = tick * DT
		drive(sec, ball, target)
		target.proxy.prevPos = target.proxy.pos
		local before = { x = ball.pos.x, y = ball.pos.y, z = ball.pos.z }
		Flyable.step(w, proxies, query, DT, LOOP, tick)
		if #w.entries == 0 then
			out.goneAt = sec
			break
		end
		local yaw = math.atan2(ball.vel.x, ball.vel.z)
		if lastYaw ~= nil then
			out.turnedDeg += math.abs(math.deg((yaw - lastYaw + math.pi) % (2 * math.pi) - math.pi))
		end
		lastYaw = yaw
		if tick > 1 then
			out.maxRise = math.max(out.maxRise, math.abs(ball.pos.y - before.y))
		end
		local dx, dz = ball.pos.x - before.x, ball.pos.z - before.z
		out.maxStep = math.max(out.maxStep, math.sqrt(dx * dx + dz * dz))
		out.endPos = { x = ball.pos.x, y = ball.pos.y, z = ball.pos.z }
	end
	out.hits = target.hits
	return out
end

local function shot(kind: Flyable.FlyableKind, z: number, vz: number): Flyable.FlyableEntry
	local radius = ItemTuning.flyableShapes[kind].radius
	return {
		id = 50,
		kind = kind,
		ownerId = TARGET,
		pos = { x = 0, y = math.max(radius, 0.4), z = z },
		vel = { x = 0, y = 0, z = vz },
		rot = Math3D.quatIdentity(),
		radius = radius,
		gravity = 0,
		restitution = 0,
		speedScalar = math.abs(vz),
		ticksSinceThrown = 200,
		maxLifespanTicks = -1,
		reverseMode = true,
		isBattle = false,
		hasHitSomething = false,
		movedToInfinity = false,
		keepAliveTicks = -1,
		targetKartId = 0,
		deleteTicks = -1,
		drivelineIdx = 1,
		bouncePhaseSec = 0,
		trackedGroundY = 0,
		currentMaxHeight = 4,
		bandState = 0,
		bandTargetKartId = 0,
		bandAnchorPos = { x = 0, y = 0, z = 0 },
	}
end

local tests: { TestCase } = {
	{
		name = "driving circles around the ball does not make it orbit: it flies straight in and hits",
		fn = function()
			local r = chase(function(sec, _ball, target)
				target.proxy.pos = { x = 9 * math.cos(sec * 2.5), y = 0.3, z = 60 + 9 * math.sin(sec * 2.5) }
			end, 12, plane())
			check(r.hits == 1, "the ball must hit")
			check(r.goneAt ~= nil and r.goneAt < 4, "and soon")
			check(r.turnedDeg < 180, `it turned {math.floor(r.turnedDeg)} degrees`)
		end,
	},
	{
		name = "speed and height change smoothly: no jump at any point of the chase",
		fn = function()
			for _, lead in { 12, 20, 30 } do
				local r = chase(function(sec, _ball, target)
					target.proxy.pos = { x = 5, y = 0.3, z = math.min(190, 60 + sec * lead) }
				end, 15, plane())
				check(r.hits == 1, "reaches the leader")
				check(r.maxStep < 56 * DT * 1.05, `moved {r.maxStep} m in one tick`)
				-- 40 m/s is the take-off speed of a fast bounce (4 * height / (height / 10)), a real jump is metres
				check(r.maxRise < 0.4, `height jumped {r.maxRise} m in one tick`)
			end
		end,
	},
	{
		name = "slip behind it and it flies on along the track, gone within the 5 s delete time",
		fn = function()
			local slippedAt: number? = nil
			local slippedZ = 0
			local r = chase(function(sec, ball, target)
				if slippedAt == nil and ball.pos.z > 48 then
					slippedAt, slippedZ = sec, ball.pos.z
					target.proxy.pos = { x = 0, y = 0.3, z = ball.pos.z - 6 }
				end
			end, 12, plane())
			check(slippedAt ~= nil and r.hits == 0, "never turned back for the leader")
			check(r.goneAt ~= nil and r.goneAt - (slippedAt :: number) <= 5.05, "deleted in time")
			check(r.turnedDeg < 360, "no circling")
			check(r.endPos.z > slippedZ + 20 or r.endPos.x > 10, "kept following the track")
		end,
	},
	{
		name = "a wall between ball and leader: it stays on the driveline instead of flying into the wall",
		fn = function()
			local r = chase(function(_sec, ball, target)
				target.proxy.pos = { x = 9, y = 0.3, z = 90 }
				check(ball.pos.x < 5, "went through the wall")
			end, 4, plane(5))
			check(r.maxStep < 56 * DT * 1.05, "no jump at the wall")
		end,
	},
	{
		name = "follows real drivelines for a lap without leaving them",
		fn = function()
			for _, id in { "sandtrack", "hacienda", "snowmountain", "cocoa_temple", "minigolf" } do
				local centers = TrackRegistry.get(id).drivelineQuadCenters :: any
				local start = centers[1]
				local state = RubberBallPath.create()
				local pos: Vec3 = { x = start.x, y = start.y or 0, z = start.z }
				RubberBallPath.start(state, centers, pos, pos, 1)
				local lap = RubberBallPath.lapLength(centers)
				local travelled, sector, worst = 0.0, 1, 0.0
				while travelled < lap do
					local nextPos = RubberBallPath.advance(state, centers, 0.35)
					local flat = math.sqrt((nextPos.x - pos.x) ^ 2 + (nextPos.z - pos.z) ^ 2)
					check(flat < 0.6, `{id}: {flat} m in a 0.35 m step`)
					pos = nextPos
					travelled += 0.35
					sector = RubberBallPath.sector(centers, pos, sector)
					local a, b = centers[sector], centers[sector % #centers + 1]
					local sx, sz = b.x - a.x, b.z - a.z
					local f =
						math.clamp(((pos.x - a.x) * sx + (pos.z - a.z) * sz) / math.max(sx * sx + sz * sz, 1e-6), 0, 1)
					worst = math.max(worst, math.sqrt((a.x + sx * f - pos.x) ^ 2 + (a.z + sz * f - pos.z) ^ 2))
				end
				check(worst < 4, `{id}: strayed {worst} m off the driveline`)
			end
		end,
	},
	{
		name = "bowling ball, cake and plunger destroy the ball at every point of its bounce",
		fn = function()
			for _, kind in
				{ "bowling" :: Flyable.FlyableKind, "cake" :: Flyable.FlyableKind, "plunger" :: Flyable.FlyableKind }
			do
				for _, phase in { 0.02, 0.25, 0.5, 0.75, 0.95 } do
					local w = Flyable.createWorld()
					local target, owner = kart(TARGET, 1, 0, 0.3, 400), kart(OWNER, 2, 0, 0.3, 0)
					local proxies = { target.proxy, owner.proxy }
					local ball = Flyable.spawnRubberBall(w, owner.proxy, proxies, nil)
					ball.bouncePhaseSec = phase
					table.insert(w.entries, shot(kind, ball.pos.z + 3, -40))
					for tick = 1, 20 do
						Flyable.step(w, proxies, plane(), DT, nil, tick)
					end
					for _, e in w.entries do
						check(e.kind ~= "rubber_ball", `{kind} passed under the ball at bounce phase {phase}`)
					end
				end
			end
		end,
	},
	{
		name = "a cake or bowling ball thrown back goes for the chasing ball, not for the kart behind it",
		fn = function()
			for _, case in { { "cake", 0 }, { "cake", 24 }, { "bowling", 0 }, { "bowling", 24 } } do
				local kind, driving = case[1] :: string, case[2] :: number
				for _, side in { -1.5, 0, 1.5 } do
					local w = Flyable.createWorld()
					local target, owner = kart(TARGET, 1, 0, 0.3, 120), kart(OWNER, 2, 0, 0.3, 60)
					target.proxy.speed = driving
					target.proxy.linVel = { x = 0, y = 0, z = driving }
					local proxies = { target.proxy, owner.proxy }
					local ball = Flyable.spawnRubberBall(w, owner.proxy, proxies, nil)
					ball.pos.x, ball.pos.z = side, 98
					if kind == "cake" then
						Flyable.spawnCake(w, target.proxy, proxies, true)
					else
						Flyable.spawnBowling(w, target.proxy, true)
					end
					for tick = 1, 240 do
						target.proxy.prevPos = target.proxy.pos
						target.proxy.pos = { x = 0, y = 0.3, z = target.proxy.pos.z + driving * DT }
						Flyable.step(w, proxies, plane(), DT, nil, tick)
						if target.hits > 0 then
							break
						end
					end
					check(target.hits == 0, `{kind} at {driving} m/s, ball {side} m to the side: it got through`)
					for _, e in w.entries do
						check(
							e.kind ~= "rubber_ball",
							`{kind} at {driving} m/s, ball {side} m to the side: it is still there`
						)
					end
				end
			end
		end,
	},
	{
		name = "items fired back at the chasing ball hit it anywhere on the lap, bends included, at racing speed",
		fn = function()
			local lap = RubberBallPath.lapLength(LOOP)
			local missed: { string } = {}
			local shots = 0
			for _, kind in { "cake", "plunger", "bowling" } do
				for start = 0, lap, 23 do
					-- the leader follows the loop at 20 m/s; the ball comes up behind and the item goes at 23 m, as in play
					local w = Flyable.createWorld()
					local target, owner = kart(TARGET, 1, 0, 0.3, 0), kart(OWNER, 2, 0, 0.3, 0)
					local proxies = { target.proxy, owner.proxy }
					local road = RubberBallPath.create()
					RubberBallPath.start(road, LOOP, { x = 0, y = 0, z = -1 }, { x = 0, y = 0, z = 0 }, 1)
					local function drive(distance: number)
						local before = target.proxy.pos
						local p = RubberBallPath.advance(road, LOOP, distance)
						target.proxy.prevPos = before
						target.proxy.pos = { x = p.x, y = 0.3, z = p.z }
						local yaw = math.atan2(p.x - before.x, p.z - before.z)
						target.proxy.rot = Math3D.quatFromAxisAngle({ x = 0, y = 1, z = 0 }, yaw)
						target.proxy.linVel = { x = 20 * math.sin(yaw), y = 0, z = 20 * math.cos(yaw) }
						target.proxy.speed = 20
					end
					local behind = 0.0
					while behind < start + 45 do
						drive(0.5)
						behind += 0.5
						if behind == start + 0.5 then -- the ball starts here, 45 m back
							owner.proxy.pos = target.proxy.pos
							owner.proxy.rot = target.proxy.rot
						end
					end
					local ball = Flyable.spawnRubberBall(w, owner.proxy, proxies, LOOP)
					local fired = false
					for tick = 1, 8 * 120 do
						drive(20 * DT)
						Flyable.step(w, proxies, plane(), DT, LOOP, tick)
						if w.entries[1] ~= ball then
							break
						end
						local dx, dz = ball.pos.x - target.proxy.pos.x, ball.pos.z - target.proxy.pos.z
						if not fired and dx * dx + dz * dz < 23 * 23 then
							fired = true
							shots += 1
							if kind == "cake" then
								Flyable.spawnCake(w, target.proxy, proxies, true)
							elseif kind == "plunger" then
								Flyable.spawnPlunger(w, target.proxy, proxies, true, false)
							else
								Flyable.spawnBowling(w, target.proxy, true)
							end
						end
					end
					if target.hits > 0 or table.find(w.entries, ball) ~= nil then
						table.insert(missed, `{kind} at {start} m`)
					end
				end
			end
			check(shots >= 60, `only {shots} shots were fired`)
			check(#missed == 0, `{#missed} of {shots} missed: {table.concat(missed, ", ")}`)
		end,
	},
	{
		name = "an item that passes beside the ball misses it",
		fn = function()
			local w = Flyable.createWorld()
			local target, owner = kart(TARGET, 1, 0, 0.3, 400), kart(OWNER, 2, 0, 0.3, 0)
			local proxies = { target.proxy, owner.proxy }
			local ball = Flyable.spawnRubberBall(w, owner.proxy, proxies, nil)
			local miss = shot("bowling", ball.pos.z + 3, -40)
			miss.pos.x = 2.2
			table.insert(w.entries, miss)
			for tick = 1, 20 do
				Flyable.step(w, proxies, plane(), DT, nil, tick)
			end
			check(#w.entries == 2, "2.2 m to the side is a miss")
		end,
	},
	{
		name = "the flight continues identically from a network snapshot",
		fn = function()
			local function setup(): (Flyable.FlyableWorldState, { Flyable.KartProxy })
				local target, owner = kart(TARGET, 1, 40, 0.3, 60), kart(OWNER, 2, 0, 0.3, 0)
				local proxies = { target.proxy, owner.proxy }
				local w = Flyable.createWorld()
				Flyable.spawnRubberBall(w, owner.proxy, proxies, LOOP)
				return w, proxies
			end
			local server, proxies = setup()
			for tick = 1, 200 do
				Flyable.step(server, proxies, plane(), DT, LOOP, tick)
			end
			local net = GreyboxProtocol.blankNetState(nil :: any, Flyable.captureSnapshot(server), 200, "RACE_PHASE")
			local payload, notice = GreyboxProtocol.packSnapshot(200, 200, 1, net, "", {})
			local packet = assert(GreyboxProtocol.unpackSnapshot(payload, notice), "unpacked")
			local client = Flyable.createWorld()
			Flyable.applySnapshot(client, assert(packet.netState.flyableSnapshot, "has the ball"))
			for tick = 201, 500 do
				Flyable.step(server, proxies, plane(), DT, LOOP, tick)
				Flyable.step(client, proxies, plane(), DT, LOOP, tick)
			end
			local a, b = server.entries[1], client.entries[1]
			check(a ~= nil and b ~= nil, "still flying")
			local gap = Math3D.len(Math3D.sub(a.pos, b.pos))
			check(gap < 0.02, `client and server drifted {gap} m apart`)
		end,
	},
}

return tests
