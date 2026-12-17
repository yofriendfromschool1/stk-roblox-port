--!strict
-- src/shared/vr/VRCockpitLayout.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1): src/vr/vr_dash.hpp:L27-L45 and vr_dash.cpp:L330-L440, L720-L840 (dashboard),
-- src/vr/vr_mirror.hpp:L32-L60 and vr_mirror.cpp:L200-L360 (mirrors and housings), src/vr/vr_avatar.cpp:L903-L1022
-- (gloves and sleeves), src/vr/vr_hud.hpp:L28-L36 (head-up and floating HUD), src/vr/vr_stereo.cpp:L104-L139
-- (reference marks), src/vr/vr_wheel.cpp:L364-L440 (the wheel drawn on karts without one).
--
-- Pure geometry in kart-local cockpit space, Roblox axes (+X right, +Y up, -Z forward), in studs at HeadScale 0.3
-- (= the reference's metres). `k` is the rig scale (1 / world scale).

local VRCockpitLayout = {}

export type Box = {
	center: vector,
	x: vector, -- unit axes
	y: vector,
	z: vector,
	size: vector,
	color: string,
}

export type Plane = {
	center: vector,
	right: vector, -- as the driver sees it
	up: vector,
	normal: vector, -- towards the driver
	width: number,
	height: number,
}

-- Colours of the reference's untextured cockpit meshes, 0..1.
VRCockpitLayout.COLORS = table.freeze({
	body = { 0.11, 0.115, 0.135 },
	bezel = { 0.36, 0.38, 0.43 },
	hood = { 0.075, 0.078, 0.092 },
	beam = { 0.14, 0.145, 0.165 },
	stripe = { 0.85, 0.16, 0.10 },
	matte = { 0.075, 0.078, 0.086 },
	metal = { 0.20, 0.21, 0.23 },
	wheel = { 0.60, 0.16, 0.14 },
	leather = { 0.34, 0.34, 0.38 },
	trim = { 0.82, 0.64, 0.12 },
	suit = { 0.62, 0.09, 0.08 },
})

VRCockpitLayout.DASH = table.freeze({
	DOWN = 0.195,
	FWD = 0.52,
	CLUSTER_HALF_W = 0.130,
	CLUSTER_HALF_H = 0.065,
	CONSOLE_RIGHT = 0.255,
	CONSOLE_DOWN = 0.010,
	SCREEN_HALF_W = 0.051,
	SCREEN_HALF_H = 0.0595,
})

-- The pause / settings screen docked into the dash, and the menu floating in front of the player outside a race.
VRCockpitLayout.DOCK = table.freeze({ DOWN = 0.09, FWD = 0.80, WIDTH = 0.80 })
VRCockpitLayout.FLOATING_UI = table.freeze({ DISTANCE = 2.2, WIDTH = 2.4 })
VRCockpitLayout.HEAD_UP = table.freeze({ DOWN = 0.01, FWD = 0.90, WIDTH = 0.66 })
VRCockpitLayout.HUD_FLOAT = table.freeze({ DOWN = 0.10, DISTANCE = 1.4, WIDTH = 1.5 })

local function normalize(v: vector): vector
	return vector.normalize(v)
end

-- A plane at `center` turned to face `eye`, never rolled.
function VRCockpitLayout.facing(center: vector, eye: vector, width: number, height: number): Plane
	local n = eye - center
	if vector.dot(n, n) < 1e-9 then
		n = vector.create(0, 0, 1)
	end
	n = normalize(n)
	local r = normalize(vector.create(1, 0, 0) - n * n.x)
	local u = normalize(vector.cross(n, r))
	if u.y < 0 then
		u = -u
	end
	return { center = center, right = r, up = u, normal = n, width = width, height = height }
end

local function box(center: vector, x: vector, y: vector, size: vector, color: string): Box
	return { center = center, x = x, y = y, z = vector.cross(x, y), size = size, color = color }
end

-- A square rod from a to b.
local function rod(a: vector, b: vector, half: number, color: string): Box?
	local d = b - a
	local length = vector.magnitude(d)
	if length < 1e-4 then
		return nil
	end
	d /= length
	local x = normalize(vector.cross(d, if math.abs(d.z) < 0.9 then vector.create(0, 0, 1) else vector.create(1, 0, 0)))
	return box((a + b) * 0.5, x, d, vector.create(half * 2, length, half * 2), color)
end

-- Dashboard -----------------------------------------------------------------------------------------------------------

export type DashOptions = {
	eye: vector,
	k: number,
	scale: number, -- HUD scale
	height: number, -- HUD height, m
	distance: number, -- HUD distance, m
	wheelCenter: vector?,
	fitDistance: number, -- from the kart's sight-line fit (1 = the preferred place)
	fitRaise: number,
}

export type Dash = {
	cluster: Plane,
	item: Plane,
	map: Plane,
	boxes: { Box },
}

function VRCockpitLayout.dash(o: DashOptions): Dash
	local D = VRCockpitLayout.DASH
	local k = o.k
	local dist = o.fitDistance
	local center = o.eye + vector.create(0, (o.fitRaise - D.DOWN) * dist + o.height, -(D.FWD * dist + o.distance)) * k
	-- behind and above the steering column, never inside the wheel
	local wheel = o.wheelCenter
	if wheel ~= nil then
		center = vector.create(center.x, center.y, math.min(center.z, wheel.z - 0.10 * k * dist))
	end
	local s = k * math.clamp(o.scale, 0.5, 2.0) * dist
	local hw, hh, sw, sh = D.CLUSTER_HALF_W, D.CLUSTER_HALF_H, D.SCREEN_HALF_W, D.SCREEN_HALF_H
	local gap = sw + 0.007
	local cluster = VRCockpitLayout.facing(center, o.eye, 2 * hw * s, 2 * hh * s)
	local side = center + vector.create(D.CONSOLE_RIGHT, -D.CONSOLE_DOWN, 0.01) * s
	local console = VRCockpitLayout.facing(side, o.eye, (2 * gap + 2 * sw) * s, 2 * sh * s)

	local boxes: { Box } = {}
	local function at(f: Plane, x: number, y: number, d: number): vector
		return f.center + (f.right * x + f.up * y + f.normal * d) * s
	end
	local function add(f: Plane, x: number, y: number, d: number, hx: number, hy: number, hz: number, color: string)
		table.insert(boxes, box(at(f, x, y, d), f.right, f.up, vector.create(hx, hy, hz) * (2 * s), color))
	end
	local function bezel(f: Plane, x: number, y: number, bw: number, bh: number, width: number)
		local w = width * 0.5
		add(f, x, y + bh + w, 0.002, bw + width, w, 0.008, "bezel")
		add(f, x, y - bh - w, 0.002, bw + width, w, 0.008, "bezel")
		add(f, x - bw - w, y, 0.002, w, bh, 0.008, "bezel")
		add(f, x + bw + w, y, 0.002, w, bh, 0.008, "bezel")
	end

	add(cluster, 0, 0, -0.022, hw + 0.016, hh + 0.014, 0.018, "body")
	add(console, 0, 0, -0.022, gap + sw + 0.012, sh + 0.012, 0.018, "body")
	bezel(cluster, 0, 0, hw, hh, 0.011)
	bezel(console, -gap, 0, sw, sh, 0.007)
	bezel(console, gap, 0, sw, sh, 0.007)

	-- the hood curving over the cluster
	local span, steps = hw + 0.028, 14
	local function hood(x: number): number
		return hh + 0.017 + 0.022 * (1 - (x / span) * (x / span))
	end
	for i = 0, steps - 1 do
		local x0, x1 = -span + 2 * span * i / steps, -span + 2 * span * (i + 1) / steps
		local along = vector.create(x1 - x0, hood(x1) - hood(x0), 0)
		local len = vector.magnitude(along)
		along /= len
		local dir = cluster.right * along.x + cluster.up * along.y
		local across = cluster.right * -along.y + cluster.up * along.x
		table.insert(
			boxes,
			box(
				at(cluster, (x0 + x1) * 0.5, (hood(x0) + hood(x1)) * 0.5, 0),
				dir,
				across,
				vector.create(len * 1.12, 0.009, 0.084) * s,
				"hood"
			)
		)
	end

	-- the dash beam under both, bending towards the driver at its ends
	local left, right, beams = -0.30, D.CONSOLE_RIGHT + 0.16, 18
	local function beam(x: number): vector
		local q = (x / 0.36) * (x / 0.36)
		return vector.create(x, -hh - 0.020 - 0.014 * q, -0.020 + 0.055 * q)
	end
	for i = 0, beams - 1 do
		local a = beam(left + (right - left) * i / beams)
		local b = beam(left + (right - left) * (i + 1) / beams)
		local mid = (a + b) * 0.5
		local along = cluster.right * (b.x - a.x) + cluster.up * (b.y - a.y) + cluster.normal * (b.z - a.z)
		local len = vector.magnitude(along)
		local dir = along / len
		local upright = normalize(cluster.up - dir * vector.dot(cluster.up, dir))
		table.insert(
			boxes,
			box(at(cluster, mid.x, mid.y, mid.z), dir, upright, vector.create(len * 1.08, 0.038 * s, 0.052 * s), "beam")
		)
		table.insert(
			boxes,
			box(
				at(cluster, mid.x, mid.y - 0.004, mid.z + 0.027),
				dir,
				upright,
				vector.create(len * 1.08, 0.0048 * s, 0.003 * s),
				"stripe"
			)
		)
	end

	local function screen(f: Plane, x: number, halfW: number, halfH: number): Plane
		return {
			center = at(f, x, 0, 0),
			right = f.right,
			up = f.up,
			normal = f.normal,
			width = 2 * halfW * s,
			height = 2 * halfH * s,
		}
	end
	return {
		cluster = screen(cluster, 0, hw, hh),
		item = screen(console, -gap, sw, sh),
		map = screen(console, gap, sw, sh),
		boxes = boxes,
	}
end

-- Mirrors ----------------------------------------------------------------------------------------------------------------

VRCockpitLayout.CENTRE, VRCockpitLayout.LEFT, VRCockpitLayout.RIGHT = 1, 2, 3

VRCockpitLayout.MIRROR = table.freeze({
	UP = 0.215,
	FWD = 0.55,
	WIDTH = 0.30,
	HEIGHT = 0.15,
	WING_DOWN = 0.07,
	WING_FWD = 0.52,
	WING_OUT_MIN = 0.38,
	WING_OUT_MAX = 0.52,
	WING_WIDTH = 0.17,
	WING_HEIGHT = 0.105,
	HFOV = 75,
	WING_HFOV = 50,
	WING_YAW = 18,
	PITCH = 4,
})

export type MirrorOptions = {
	eye: vector,
	k: number,
	height: number, -- Mirror height, m
	tilt: number, -- Mirror tilt, degrees (centre only)
	kartWidth: number,
	kartLength: number,
}

export type Mirror = {
	glass: Plane,
	cameraPos: vector,
	cameraDir: vector,
	fovDeg: number, -- vertical, for the glass' shape
	housing: { Box },
}

function VRCockpitLayout.mirror(which: number, o: MirrorOptions): Mirror
	local M = VRCockpitLayout.MIRROR
	local k, eye = o.k, o.eye
	local centre = which == VRCockpitLayout.CENTRE
	local side = if which == VRCockpitLayout.LEFT then -1 else 1
	local c: vector
	if centre then
		c = eye + vector.create(0, M.UP + o.height, -M.FWD) * k
	else
		local out = math.clamp(o.kartWidth * 0.5 + 0.04, M.WING_OUT_MIN, M.WING_OUT_MAX)
		c = vector.create(side * out * k, eye.y + (o.height - M.WING_DOWN) * k, eye.z - M.WING_FWD * k)
	end
	local width = (if centre then M.WIDTH else M.WING_WIDTH) * k
	local height = (if centre then M.HEIGHT else M.WING_HEIGHT) * k
	local glass = VRCockpitLayout.facing(c, eye, width, height)
	local tilt = if centre then math.rad(o.tilt) else 0
	if tilt ~= 0 then
		local n = normalize(glass.normal * math.cos(tilt) + glass.up * math.sin(tilt))
		glass.normal = n
		glass.up = normalize(glass.up - n * vector.dot(glass.up, n))
	end

	-- the rear camera, fixed to the chassis
	local cameraPos, yaw = vector.zero, 0
	if centre then
		cameraPos = vector.create(0, eye.y, o.kartLength * 0.5 + 0.05)
	else
		cameraPos = vector.create(side * (o.kartWidth * 0.5 + 0.08), eye.y, eye.z)
		yaw = math.rad(M.WING_YAW) * side
	end
	local pitch = math.rad(M.PITCH)
	local dir = vector.create(math.sin(yaw) * math.cos(pitch), -math.sin(pitch), math.cos(yaw) * math.cos(pitch))
	local aspect = width / height
	local halfH = math.rad(if centre then M.HFOV else M.WING_HFOV) * 0.5
	local fov = math.deg(2 * math.atan(math.tan(halfH) / aspect))

	-- matte shell behind the glass, a lip of darker metal round it, and the stalk that holds it to the kart
	local hw, hh, lip = width * 0.5, height * 0.5, 0.009 * k
	local n, r, u = glass.normal, glass.right, glass.up
	local housing: { Box } = {
		box(c - n * (0.016 * k), r, u, vector.create(2 * (hw + lip), 2 * (hh + lip), 0.026 * k), "matte"),
	}
	for _, s in { -1, 1 } do
		table.insert(
			housing,
			box(c + u * (s * (hh + lip * 0.5)), r, u, vector.create(2 * (hw + lip), lip, 0.008 * k), "metal")
		)
		table.insert(housing, box(c + r * (s * (hw + lip * 0.5)), r, u, vector.create(lip, 2 * hh, 0.008 * k), "metal"))
	end
	if centre then
		for _, s in { -1, 1 } do
			local strut = rod(
				c + r * (s * hw * 0.92) - u * hh - n * (0.02 * k),
				eye + vector.create(s * 0.245, -0.215, -0.60) * k,
				0.0045 * k,
				"matte"
			)
			if strut ~= nil then
				table.insert(housing, strut)
			end
		end
	else
		local foot = c + vector.create(-side * 0.055, -0.13, -0.01) * k
		local arm = rod(c - u * hh - n * (0.018 * k), foot, 0.009 * k, "matte")
		if arm ~= nil then
			table.insert(housing, arm)
		end
		table.insert(
			housing,
			box(foot, vector.create(1, 0, 0), vector.create(0, 1, 0), vector.create(0.044, 0.016, 0.044) * k, "metal")
		)
	end
	return { glass = glass, cameraPos = cameraPos, cameraDir = dir, fovDeg = fov, housing = housing }
end

-- Gloves and sleeves for karts without a driver rig --------------------------------------------------------------

export type Segment = {
	a: vector,
	b: vector,
	radius: number,
	color: string,
	joint: boolean?, -- round the joint at `b`
}

export type HandPose = {
	pos: vector, -- grip centre, kart-local
	right: vector,
	up: vector,
	fwd: vector,
	curl: { number }, -- thumb, index, middle, ring, little
}

-- Elbow of a two bone chain (same construction as VRArmSolve.solveElbow).
local function elbowOf(S: vector, T: vector, l1: number, l2: number, pole: vector): vector
	local d = T - S
	local dist = vector.magnitude(d)
	if dist < 1e-5 then
		return S + vector.create(0, -l1, 0)
	end
	local dir = d / dist
	dist = math.clamp(dist, math.abs(l1 - l2) + 1e-3, (l1 + l2) * 0.999)
	local a = (l1 * l1 - l2 * l2 + dist * dist) / (2 * dist)
	local h = math.sqrt(math.max(0, l1 * l1 - a * a))
	local perp = pole - dir * vector.dot(pole, dir)
	if vector.dot(perp, perp) < 1e-8 then
		perp = vector.create(1, 0, 0) - dir * dir.x
	end
	return S + dir * a + normalize(perp) * h
end

-- One hand's glove, cuff and racing-suit sleeve up to a seated shoulder. `side` = -1 left, 1 right. The segment list
-- is the same length every call, so parts can be pooled.
function VRCockpitLayout.glove(side: number, h: HandPose, eye: vector, k: number): { Segment }
	local out: { Segment } = {}
	local r, u, f = h.right, h.up, h.fwd
	local function add(a: vector, b: vector, radius: number, color: string, joint: boolean?)
		table.insert(out, { a = a, b = b, radius = radius, color = color, joint = joint })
	end
	-- palm: three rounded strips side by side
	for i = -1, 1 do
		local offset = r * (i * 0.027 * k)
		add(h.pos + offset, h.pos + offset + f * (0.090 * k), 0.019 * k, "leather", true)
	end
	for finger = 0, 3 do
		local c = math.clamp(h.curl[finger + 2] or 0, 0, 1)
		local base = h.pos + (f * 0.090 + r * (-0.027 + 0.018 * finger)) * k
		local angle = 0
		for segment, length in { 0.036, 0.030 } do
			angle += c * (if segment == 1 then 1.15 else 1.35)
			local tip = base + (f * math.cos(angle) - u * math.sin(angle)) * (length * k)
			add(base, tip, 0.0095 * k, "leather", true)
			base = tip
		end
	end
	do
		local c = math.clamp(h.curl[1] or 0, 0, 1)
		local base = h.pos + (f * 0.025 + r * (-side * 0.040) + u * 0.004) * k
		local d0 = normalize(f * 0.8 + r * (-side * 0.6) + u * 0.25)
		local angle = 0
		for _, length in { 0.034, 0.028 } do
			angle += c * 0.8
			local d = normalize(d0 * math.cos(angle) - u * math.sin(angle))
			local tip = base + d * (length * k)
			add(base, tip, 0.0105 * k, "leather", true)
			base = tip
		end
	end
	local wrist = h.pos - f * (0.01 * k)
	add(wrist + f * (0.002 * k), wrist - f * (0.030 * k), 0.028 * k, "trim")
	local shoulder = eye + vector.create(side * 0.21, -0.22, 0.02) * k
	local elbow = elbowOf(shoulder, wrist, 0.30 * k, 0.27 * k, vector.create(side * 0.6, -0.8, 0.3))
	add(wrist - f * (0.03 * k), elbow, 0.033 * k, "suit", true)
	add(elbow, shoulder, 0.042 * k, "suit", true)
	return out
end

-- The wheel drawn on karts without a visual one, turned by `angleDeg` (clockwise).
function VRCockpitLayout.wheel(
	center: vector,
	right: vector,
	up: vector,
	radius: number,
	angleDeg: number,
	k: number
): { Segment }
	local a = -math.rad(angleDeg)
	local ax = right * math.cos(a) + up * math.sin(a)
	local ay = up * math.cos(a) - right * math.sin(a)
	local out: { Segment } = {}
	local segments = 28
	for i = 0, segments - 1 do
		local a0, a1 = 2 * math.pi * i / segments, 2 * math.pi * (i + 1) / segments
		table.insert(out, {
			a = center + ax * (math.cos(a0) * radius) + ay * (math.sin(a0) * radius),
			b = center + ax * (math.cos(a1) * radius) + ay * (math.sin(a1) * radius),
			radius = 0.016 * k,
			color = "wheel",
		})
	end
	for spoke = 0, 2 do
		local angle = math.pi * (0.5 + 2 * spoke / 3)
		local dir = ax * math.cos(angle) + ay * math.sin(angle)
		table.insert(out, { a = center, b = center + dir * radius, radius = 0.008 * k, color = "wheel" })
	end
	return out
end

-- Comfort "Horizon marks": two faint level ticks out to the sides and a small mark low in the middle. `forward` is the
-- level view direction; positions are world space around the eye.
function VRCockpitLayout.referenceMarks(eye: vector, forward: vector, k: number): { Plane }
	local up = vector.create(0, 1, 0)
	local flatForward = vector.create(forward.x, 0, forward.z)
	if vector.dot(flatForward, flatForward) < 0.01 then
		return {}
	end
	flatForward = normalize(flatForward)
	local right = vector.cross(flatForward, up)
	local out: { Plane } = {}
	for _, m in { { -30, 0, 2.0, 0.075, 0.005 }, { 30, 0, 2.0, 0.075, 0.005 }, { 0, -32, 1.2, 0.008, 0.008 } } do
		local azimuth, elevation = math.rad(m[1]), math.rad(m[2])
		local flat = flatForward * math.cos(azimuth) + right * math.sin(azimuth)
		local d = flat * math.cos(elevation) + up * math.sin(elevation)
		local center = eye + d * (m[3] * k)
		table.insert(out, VRCockpitLayout.facing(center, eye, 2 * m[4] * k, 2 * m[5] * k))
	end
	return out
end

return VRCockpitLayout
