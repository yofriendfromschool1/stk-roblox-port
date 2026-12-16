--!strict
-- src/shared/kart/RearViewMirrorMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "Rear-view mirror"). Pure helpers behind the live mirror feed: the rear camera
-- basis, which karts / projectiles are worth drawing, the update throttle and a create/destroy registry that keeps the
-- ViewportFrame proxies from leaking. src/client/kart/RearViewMirror.lua owns the Roblox instances.

local RearViewMirrorMath = {}

export type Vec3 = { x: number, y: number, z: number }

-- Mirror feed tuning (OpenKart choices).
RearViewMirrorMath.CAMERA_FOV_DEG = 70 -- 65..75
RearViewMirrorMath.PROXY_RANGE = 140 -- studs behind the player (Quest 2 budget)
RearViewMirrorMath.PROXY_RANGE_HYSTERESIS = 20 -- a proxy is dropped this far beyond the range it was added at
RearViewMirrorMath.SIDE_SLACK = 6 -- studs ahead of the mirror plane that still count (side-by-side karts)
RearViewMirrorMath.UPDATE_HZ = 18 -- proxy refresh rate (15..20)
RearViewMirrorMath.MAX_TRACK_PARTS = 2200 -- the largest (core road / driveline) parts only
RearViewMirrorMath.MIN_TRACK_PART_SIZE = 3 -- studs: smaller parts are dropped from the track proxy
RearViewMirrorMath.BUILD_PARTS_PER_SLICE = 90 -- track parts cloned per frame while the proxy loads
RearViewMirrorMath.SCAN_PARTS_PER_SLICE = 1500 -- track instances examined per frame while choosing parts
RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH = 2 -- kart / projectile proxies cloned per refresh (join hitch guard)

local function dot(a: Vec3, b: Vec3): number
	return a.x * b.x + a.y * b.y + a.z * b.z
end

local function cross(a: Vec3, b: Vec3): Vec3
	return {
		x = a.y * b.z - a.z * b.y,
		y = a.z * b.x - a.x * b.z,
		z = a.x * b.y - a.y * b.x,
	}
end

local function neg(a: Vec3): Vec3
	return { x = -a.x, y = -a.y, z = -a.z }
end

export type CameraBasis = {
	look: Vec3, -- camera looks along this (straight back along the chassis)
	up: Vec3, -- chassis up: an upside-down road section turns the view upside-down with the kart
	right: Vec3, -- look x up: a proper right-handed camera (determinant +1)
	back: Vec3, -- -look, the CFrame.fromMatrix Z axis
}

-- Rear camera orientation from the chassis axes. `chassisLook` is the kart's forward (-Z of the chassis CFrame) and
-- `chassisUp` its up. The returned basis is right-handed; the left-right mirror flip is applied to the picture, not
-- the camera (a reflected camera matrix flips triangle winding and Roblox may orthonormalise it away).
function RearViewMirrorMath.rearCameraBasis(chassisLook: Vec3, chassisUp: Vec3): CameraBasis
	local look = neg(chassisLook)
	local right = cross(look, chassisUp)
	return { look = look, up = chassisUp, right = right, back = chassisLook }
end

-- Signed handedness of right/up/back: +1 for a normal camera, -1 for a reflected one.
function RearViewMirrorMath.handedness(basis: CameraBasis): number
	local d = dot(basis.right, cross(basis.up, basis.back))
	return if d >= 0 then 1 else -1
end

-- A viewer looking into the mirror sees the scene behind them with the kart's left on the left. A plain rear camera
-- shows the kart's left on the right, so the picture must be flipped horizontally. True when the direction drawn on
-- the right side of the glass (after the optional flip) is the chassis right vector.
function RearViewMirrorMath.imageIsMirrored(
	basis: CameraBasis,
	chassisRight: Vec3,
	flippedHorizontally: boolean
): boolean
	local imageRight = if flippedHorizontally then neg(basis.right) else basis.right
	return dot(imageRight, chassisRight) > 0
end

-- Is something at `rel` (world offset from the mirror) behind the kart and close enough to draw? `wasActive` adds the
-- hysteresis so a kart hovering at the range edge does not churn proxies.
function RearViewMirrorMath.inRange(rel: Vec3, back: Vec3, wasActive: boolean): boolean
	local range = RearViewMirrorMath.PROXY_RANGE
	if wasActive then
		range += RearViewMirrorMath.PROXY_RANGE_HYSTERESIS
	end
	if dot(rel, rel) > range * range then
		return false
	end
	-- `back` is the direction the mirror looks (away from the kart's nose).
	return dot(rel, back) > -RearViewMirrorMath.SIDE_SLACK
end

-- Throttle ---------------------------------------------------------------------------------------------------------

export type Throttle = { interval: number, acc: number }

function RearViewMirrorMath.newThrottle(hz: number?): Throttle
	return { interval = 1 / math.max(hz or RearViewMirrorMath.UPDATE_HZ, 1), acc = math.huge }
end

-- True when a proxy refresh is due. The first call is always due; a long hitch yields one refresh, never a burst.
function RearViewMirrorMath.advance(throttle: Throttle, dt: number): boolean
	throttle.acc += math.max(dt, 0)
	if throttle.acc < throttle.interval then
		return false
	end
	-- Carry the remainder for an even rate, but forget a whole missed frame (a hitch must not cause a burst).
	throttle.acc = if throttle.acc >= 2 * throttle.interval then 0 else throttle.acc - throttle.interval
	return true
end

function RearViewMirrorMath.resetThrottle(throttle: Throttle)
	throttle.acc = math.huge
end

-- Proxy registry ----------------------------------------------------------------------------------------------------

export type Registry<T> = {
	entries: { [string]: T },
	count: number,
}

function RearViewMirrorMath.newRegistry<T>(): Registry<T>
	return { entries = {}, count = 0 }
end

-- Brings the registry to exactly the `wanted` ids: new ids are built with `create` (nil = could not build, retried
-- next sync), stale ones go through `destroy`. Returns how many were created and destroyed.
function RearViewMirrorMath.sync<T>(
	registry: Registry<T>,
	wanted: { [string]: boolean },
	create: (string) -> T?,
	destroy: (string, T) -> (),
	maxCreate: number?
): (number, number)
	local created, destroyed = 0, 0
	for id, entry in registry.entries do
		if not wanted[id] then
			registry.entries[id] = nil
			registry.count -= 1
			destroy(id, entry)
			destroyed += 1
		end
	end
	for id in wanted do
		if registry.entries[id] == nil then
			if maxCreate ~= nil and created >= maxCreate then
				continue -- the rest are built on a later refresh
			end
			local entry = create(id)
			if entry ~= nil then
				registry.entries[id] = entry
				registry.count += 1
				created += 1
			end
		end
	end
	return created, destroyed
end

function RearViewMirrorMath.clear<T>(registry: Registry<T>, destroy: (string, T) -> ()): number
	local destroyed = 0
	for id, entry in registry.entries do
		registry.entries[id] = nil
		destroy(id, entry)
		destroyed += 1
	end
	registry.count = 0
	return destroyed
end

-- Indices of the `cap` largest sizes, biggest first (ties keep their original order): the road and driveline
-- surfaces, which are the large parts, win the cap over scenery detail.
function RearViewMirrorMath.pickLargest(sizes: { number }, cap: number): { number }
	local order: { number } = table.create(#sizes)
	for i = 1, #sizes do
		order[i] = i
	end
	table.sort(order, function(a: number, b: number): boolean
		if sizes[a] ~= sizes[b] then
			return sizes[a] > sizes[b]
		end
		return a < b
	end)
	if #order > cap then
		for i = #order, cap + 1, -1 do
			order[i] = nil
		end
	end
	return order
end

-- Track proxy filter: which track parts are worth cloning into the ViewportFrame.
function RearViewMirrorMath.keepTrackPart(
	transparency: number,
	maxDimension: number,
	inCollisionFolder: boolean
): boolean
	return not inCollisionFolder and transparency < 0.95 and maxDimension >= RearViewMirrorMath.MIN_TRACK_PART_SIZE
end

return table.freeze(RearViewMirrorMath)
