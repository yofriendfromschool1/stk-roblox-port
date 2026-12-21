--!strict
-- src/shared/net/SnapshotThrottle.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Picks which remote karts go into one receiver's snapshot, and whether each needs its full record.
-- OpenKart netcode, no upstream counterpart (docs/decisions.md §33). Pure Luau.
--
-- Only OTHER karts are thinned out here. The receiver's own state, the ball and one-shot events never pass
-- through this module.

local GreyboxProtocol = require("./GreyboxProtocol")

local SnapshotThrottle = {}

-- Inside this range a kart is in every snapshot, so replayed contact uses same-tick states. Remotes this
-- close are drawn fully at predicted time (RemoteKartPrediction.RENDER_NEAR_METERS).
SnapshotThrottle.CONTACT_METERS = 6.0
SnapshotThrottle.CLOSE_METERS = 150.0
SnapshotThrottle.MID_METERS = 350.0
-- Periodic snapshots per update. At 30 Hz periodic: 30 / 15 / 7.5 Hz.
SnapshotThrottle.CLOSE_DIVISOR = 1
SnapshotThrottle.MID_DIVISOR = 2
SnapshotThrottle.FAR_DIVISOR = 4
-- A kart that just did something discontinuous is sent at full rate for this long.
SnapshotThrottle.BURST_SEC = 0.5
-- Unchanged status is repeated this often, which also bounds recovery after packet loss.
SnapshotThrottle.REFRESH_SEC = 0.2
-- A status change is sent this many times in a row so one lost packet does not hide it.
local CHANGE_REPEATS = 2
-- Farther than this beyond what its velocity explains is a teleport.
local TELEPORT_SLACK_METERS = 4.0
-- A speed step this large between two calls is a zipper, crash or hit.
local SPEED_STEP_MPS = 4.0
-- The bump shove timer only matters while the receiver physics-predicts the kart
-- (RemoteKartPrediction.RENDER_FAR_METERS).
local PREDICTED_METERS = 16.0

type Kart = GreyboxProtocol.RemoteKartState

export type Point = { x: number, y: number, z: number }

type Track = {
	since: number,
	divisor: number,
	status: number,
	repeats: number,
	fullAt: number,
	burstUntil: number,
	x: number,
	y: number,
	z: number,
	speed: number,
	seenAt: number,
	nitro: boolean,
}

export type State = {
	tracks: { [string]: Track },
	resetKey: number,
}

function SnapshotThrottle.new(): State
	return { tracks = {}, resetKey = 0 }
end

function SnapshotThrottle.divisorFor(distance: number): number
	if distance < SnapshotThrottle.CLOSE_METERS then
		return SnapshotThrottle.CLOSE_DIVISOR
	elseif distance <= SnapshotThrottle.MID_METERS then
		return SnapshotThrottle.MID_DIVISOR
	end
	return SnapshotThrottle.FAR_DIVISOR
end

local function mix(h: number, v: number): number
	return (h * 131 + v) % 2147483647
end

local function bit(v: boolean?): number
	return if v then 1 else 0
end

-- Events and race status, which only a full record carries; a change is sent at once at any distance.
-- Countdowns count only as on/off. Rank and drift state ride in every record and wait for the kart's slot,
-- or a jostling group far away would be sent at close to full rate.
local function statusSignature(rk: Kart): number
	local h = mix(rk.lap or -1, rk.nextCheckpoint or 0)
	h = mix(h, rk.finishTick or -1)
	h = mix(h, rk.bestLapTicks or -1)
	h = mix(h, (rk.heldPowerup or 0) * 256 + (rk.heldPowerupCount or 0))
	h = mix(h, rk.attachmentType * 8 + (rk.swatterPhase or 0))
	h = mix(h, rk.skinVariantIdx or 1)
	return mix(
		h,
		bit(rk.isExploding)
			+ 2 * bit(rk.isCannon)
			+ 4 * bit(rk.bubblegumStuck)
			+ 8 * bit(rk.bubblegumNolok)
			+ 16 * bit(rk.swatterHasTarget)
			+ 32 * bit(rk.swatterBombMode)
			+ 64 * bit((rk.rescueTicks or 0) > 0)
			+ 128 * bit(rk.plungerFaceTicks > 0)
			+ 256 * bit((rk.invulnerableTicks or 0) > 0)
	)
end

-- Countdowns and animations the receiver draws from the exact value need the full record every time.
local function isAnimating(rk: Kart): boolean
	return (rk.rescueTicks or 0) > 0
		or (rk.explosionTicks or 0) > 0
		or (rk.invulnerableTicks or 0) > 0
		or rk.plungerFaceTicks ~= 0
		or (rk.attachmentTicksLeft or 0) ~= 0
		or (rk.swatterAnimTicks or 0) ~= 0
end

local function nearest(eyes: { Point }, x: number, y: number, z: number): number
	local best = math.huge
	for _, eye in eyes do
		local dx, dy, dz = x - eye.x, y - eye.y, z - eye.z
		best = math.min(best, dx * dx + dy * dy + dz * dz)
	end
	return math.sqrt(best)
end

--[[
	Returns the karts to put in this snapshot. `eyes` are the receiver's viewpoints (its kart, plus a
	split-screen partner). `periodic` is true on the fixed-rate snapshot and false on an extra one forced by an
	event. `resetKey` changes when the receiver drops its copies (race reset), so everything is sent in full.
]]
function SnapshotThrottle.select(
	state: State,
	karts: { Kart },
	eyes: { Point },
	periodic: boolean,
	now: number,
	resetKey: number
): { Kart }
	if resetKey ~= state.resetKey then
		state.resetKey = resetKey
		table.clear(state.tracks)
	end
	local out: { Kart } = {}
	for _, rk in karts do
		local x, y, z = rk.pos[1], rk.pos[2], rk.pos[3]
		local distance = nearest(eyes, x, y, z)
		local divisor = SnapshotThrottle.divisorFor(distance)
		local status = statusSignature(rk)
		local animating = isAnimating(rk) or (distance < PREDICTED_METERS and (rk.timedImpulseTicks or 0) ~= 0)
		local nitro = rk.nitroActive == true

		local track = state.tracks[rk.id]
		local first = track == nil
		if track == nil then
			track = {
				since = 0,
				divisor = divisor,
				status = status,
				repeats = 0,
				fullAt = now,
				burstUntil = 0,
				x = x,
				y = y,
				z = z,
				speed = rk.speed,
				seenAt = now,
				nitro = nitro,
			}
			state.tracks[rk.id] = track
		end
		local t = track :: Track

		local jumped = false
		if not first then
			local dx, dy, dz = x - t.x, y - t.y, z - t.z
			local reach = TELEPORT_SLACK_METERS + 1.5 * math.abs(t.speed) * math.max(0, now - t.seenAt)
			jumped = dx * dx + dy * dy + dz * dz > reach * reach
		end
		local discontinuity = jumped
			or (rk.rescueTicks or 0) > 0
			or rk.isExploding == true
			or rk.isCannon == true
			or (nitro and not t.nitro)
			or math.abs(rk.speed - t.speed) > SPEED_STEP_MPS
		local started = discontinuity and now >= t.burstUntil
		if discontinuity then
			t.burstUntil = now + SnapshotThrottle.BURST_SEC
		end

		local changed = status ~= t.status
		if changed then
			t.status = status
			t.repeats = CHANGE_REPEATS
		end
		if periodic then
			t.since += 1
		end
		local promoted = divisor < t.divisor
		t.divisor = divisor
		local effective = if now < t.burstUntil then 1 else divisor

		local send = first
			or distance < SnapshotThrottle.CONTACT_METERS
			or changed
			or started
			or jumped
			or promoted
			or (periodic and (t.since >= effective or t.repeats > 0))

		t.x, t.y, t.z = x, y, z
		t.speed = rk.speed
		t.seenAt = now
		t.nitro = nitro

		if send then
			local full = first
				or t.repeats > 0
				or animating
				or started
				or jumped
				or now - t.fullAt >= SnapshotThrottle.REFRESH_SEC
			t.since = 0
			if full then
				t.fullAt = now
				t.repeats = math.max(0, t.repeats - 1)
				table.insert(out, rk)
			else
				-- Cloned: the same record table may be handed to several receivers.
				local lean = table.clone(rk)
				lean.lean = true
				table.insert(out, lean)
			end
		end
	end
	return out
end

return SnapshotThrottle
