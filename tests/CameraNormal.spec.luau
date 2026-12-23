--!strict
-- tests/CameraNormal.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- STK 1.5 CameraNormal formulas (src/graphics/camera/camera_normal.cpp). Expected numbers are
-- worked out from the upstream expressions, not read back from the module.

local CameraNormal = require("../src/shared/camera/CameraNormal")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")

type Vec3 = Math3D.Vec3
type Quat = Math3D.Quat

local cfg = KartTuning.camera
local standard = KartTuning.camera.presets.Standard
local drone = KartTuning.camera.presets.Drone
local MAX_SPEED = 25.0
local UP: Vec3 = { x = 0, y = 1, z = 0 }

local function assertNear(actual: number, expected: number, tol: number, label: string)
	if math.abs(actual - expected) > tol then
		error(string.format("%s: expected %.6f, got %.6f (tol %g)", label, expected, actual, tol), 2)
	end
end

local function assertVec(actual: Vec3, x: number, y: number, z: number, tol: number, label: string)
	assertNear(actual.x, x, tol, label .. ".x")
	assertNear(actual.y, y, tol, label .. ".y")
	assertNear(actual.z, z, tol, label .. ".z")
end

local function yaw(angle: number): Quat
	return Math3D.quatFromAxisAngle(UP, angle)
end

local function input(speedRatio: number): CameraNormal.Input
	return {
		kartPos = { x = 0, y = 0, z = 0 },
		kartRot = Math3D.quatIdentity(),
		speedMps = speedRatio * MAX_SPEED,
		engineMaxSpeed = MAX_SPEED,
		visualSkidRotation = 0,
		lookBack = false,
		exploding = false,
		raycast = nil,
	}
end

local function settle(state: CameraNormal.State, frame: CameraNormal.Input, preset: CameraNormal.Preset)
	local out = CameraNormal.step(state, frame, 1 / 60, cfg, preset)
	for _ = 1, 600 do
		out = CameraNormal.step(state, frame, 1 / 60, cfg, preset)
	end
	return out
end

local tests = {
	{
		name = "preset values match user_config.hpp standard and drone chase",
		fn = function()
			assert(standard.distance == 1.0 and standard.forwardUpAngleDeg == 0, "standard distance/angle")
			assert(standard.smoothPosition == 0.2 and standard.smoothRotation == 0.125, "standard smoothing")
			assert(standard.backwardDistance == 2.0 and standard.backwardUpAngleDeg == 5, "standard reverse")
			assert(standard.fovDeg == 80, "standard fov")
			assert(drone.distance == 2.6 and drone.forwardUpAngleDeg == 33, "drone distance/angle")
			assert(drone.smoothPosition == 0 and drone.smoothRotation == 0, "drone smoothing")
			assert(drone.backwardDistance == 2.0 and drone.backwardUpAngleDeg == 10, "drone reverse")
			assert(drone.fovDeg == 100, "drone fov")
		end,
	},
	{
		name = "wanted offset: speed pull-back, -0.12 ratio floor and minimum distance",
		fn = function()
			-- ratio, height, depth for the standard preset
			local cases = {
				{ -0.5, 0.802, -2.0 },
				{ 0.0, 0.85, -2.0 },
				{ 0.29, 0.966, -2.0 },
				{ 1.0, 1.25, -3.756594 },
				{ 1.4, 1.41, -4.758353 }, -- zipper / nitro speed above the engine maximum
			}
			for _, c in cases do
				local offset = CameraNormal.wantedOffset(c[1] * MAX_SPEED, MAX_SPEED, 0, cfg, standard)
				assertVec(offset, 0, c[2], c[3], 1e-5, "ratio " .. tostring(c[1]))
			end
		end,
	},
	{
		name = "wanted offset: half the visual skid angle swings the camera sideways",
		fn = function()
			local offset = CameraNormal.wantedOffset(MAX_SPEED, MAX_SPEED, 0.5, cfg, standard)
			assertVec(offset, -0.972281, 1.25, -3.628591, 1e-5, "skid right")
			local mirrored = CameraNormal.wantedOffset(MAX_SPEED, MAX_SPEED, -0.5, cfg, standard)
			assertNear(mirrored.x, 0.972281, 1e-5, "skid left")
		end,
	},
	{
		name = "restart places the swoop offset (0, 1, -33*sqrt(0.2))",
		fn = function()
			local state = CameraNormal.createState()
			CameraNormal.restart(state, { x = 0, y = 0, z = 0 }, Math3D.quatIdentity(), cfg, standard)
			assertVec(state.offset, 0, 1.0, -14.758048, 1e-5, "restart offset")
			assertVec(state.position, 0, 1.6, -3, 1e-9, "initial position")
			assertVec(state.target, 0, 0, 1, 1e-9, "initial target")
			CameraNormal.restart(state, { x = 0, y = 0, z = 0 }, Math3D.quatIdentity(), cfg, drone)
			assertVec(state.offset, 0, 1.0, 0, 1e-9, "drone restart offset")
		end,
	},
	{
		name = "forward camera is behind the kart in both spaces and aims 0.5 m above it",
		fn = function()
			local state = CameraNormal.createState()
			local out = settle(state, input(1.0), standard)
			-- STK +Z forward becomes Roblox -Z, so behind the kart is Roblox +Z
			assertVec(out.position, 0, 1.25, 3.756594, 1e-4, "position")
			assertVec(out.target, 0, 0.5, 0, 1e-6, "target")
			assertVec(out.up, 0, 1, 0, 1e-9, "up")

			local turned = input(1.0)
			turned.kartRot = yaw(math.pi / 2) -- STK +X, Roblox +X
			turned.kartPos = { x = 10, y = 2, z = -7 }
			local turnedOut = settle(CameraNormal.createState(), turned, standard)
			assertVec(turnedOut.position, 10 - 3.756594, 3.25, 7, 1e-4, "turned position")
			assertVec(turnedOut.target, 10, 2.5, 7, 1e-6, "turned target")
		end,
	},
	{
		name = "the camera rides in the kart frame on a slope",
		fn = function()
			local frame = input(1.0)
			local pitch = Math3D.quatFromAxisAngle({ x = 1, y = 0, z = 0 }, -0.3) -- nose up
			frame.kartRot = pitch
			local state = CameraNormal.createState()
			local out = settle(state, frame, standard)
			local expected = Math3D.quatRotateVec(pitch, { x = 0, y = 1.25, z = -3.756594 })
			assertVec(out.position, expected.x, expected.y, -expected.z, 1e-4, "slope position")
			assert(out.up.y < 0.999 and math.abs(out.up.z) > 0.2, "up follows the slope")
		end,
	},
	{
		name = "look-back sits ahead, follows the visual skid and aims 0.75 m above the kart",
		fn = function()
			local frame = input(1.0)
			frame.lookBack = true
			local out = CameraNormal.step(CameraNormal.createState(), frame, 1 / 60, cfg, standard)
			assertVec(out.position, 0, 0.924977, -2, 1e-5, "reverse position")
			assertVec(out.target, 0, 0.75, 0, 1e-9, "reverse target")
			frame.visualSkidRotation = 0.3
			local skidded = CameraNormal.step(CameraNormal.createState(), frame, 1 / 60, cfg, standard)
			assertVec(skidded.position, 0.591040, 0.924977, -1.910673, 1e-5, "reverse skid position")
			assertVec(skidded.target, 0, 0.75, 0, 1e-9, "reverse skid target")
		end,
	},
	{
		name = "releasing look-back returns to the follow state that kept advancing behind it",
		fn = function()
			local reversed = CameraNormal.createState()
			local always = CameraNormal.createState()
			local frame = input(0.0)
			settle(reversed, frame, standard)
			settle(always, frame, standard)
			local expected, actual
			for i = 1, 90 do
				local current = input(i / 90) -- accelerate while looking back
				current.kartRot = yaw(i * 0.01)
				expected = CameraNormal.step(always, current, 1 / 60, cfg, standard)
				current.lookBack = i < 90
				actual = CameraNormal.step(reversed, current, 1 / 60, cfg, standard)
			end
			local a, e = actual :: CameraNormal.Output, expected :: CameraNormal.Output
			assertVec(a.position, e.position.x, e.position.y, e.position.z, 1e-9, "position")
			assertVec(a.target, e.target.x, e.target.y, e.target.z, 1e-9, "target")
		end,
	},
	{
		name = "drone chase uses the unsmoothed positionCamera path",
		fn = function()
			local state = CameraNormal.createState()
			local out = CameraNormal.step(state, input(1.0), 1 / 60, cfg, drone)
			assertVec(out.position, 0, 2.438460, 2.6, 1e-5, "drone position")
			assertVec(out.target, 0, 0.75, 0, 1e-9, "drone target")
			local moved = input(1.0)
			moved.kartPos = { x = 0, y = 0, z = 5 }
			local after = CameraNormal.step(state, moved, 1 / 60, cfg, drone)
			assertVec(after.position, 0, 2.438460, -2.4, 1e-5, "drone follows with no lag")
		end,
	},
	{
		name = "explosion freezes the camera and follow state but keeps aiming at the kart",
		fn = function()
			local state = CameraNormal.createState()
			local before = settle(state, input(1.0), standard)
			local offsetBefore = state.offset
			local blown = input(0.0)
			blown.exploding = true
			blown.kartPos = { x = 1, y = 3, z = 2 }
			blown.kartRot = Math3D.quatFromAxisAngle({ x = 0, y = 0, z = 1 }, 2.0)
			local out = CameraNormal.step(state, blown, 1 / 60, cfg, standard)
			assertVec(out.position, before.position.x, before.position.y, before.position.z, 1e-9, "frozen")
			assertVec(out.target, 1, 3.75, -2, 1e-9, "aim is world up, not kart up")
			assert(state.offset == offsetBefore, "follow offset frozen")
		end,
	},
	{
		name = "smoothing trails a turning kart by STK's time constant at 60, 120 and 540 FPS",
		fn = function()
			local rate = 1.0 -- rad/s
			for _, fps in { 60, 120, 540 } do
				local state = CameraNormal.createState()
				local frame = input(1.0)
				local angle = 0.0
				for i = 0, fps * 2 do
					angle = rate * i / fps
					frame.kartRot = yaw(angle)
					CameraNormal.step(state, frame, if i == 0 then 0 else 1 / fps, cfg, standard)
				end
				local fwd = Math3D.quatRotateVec(state.kartRot, { x = 0, y = 0, z = 1 })
				local lag = angle - math.atan2(fwd.x, fwd.z)
				assertNear(lag, rate * standard.smoothRotation, 5e-4, string.format("lag at %d FPS", fps))
			end
		end,
	},
	{
		name = "up vector blend equals 0.04 per frame at 120 FPS and is frame-rate independent",
		fn = function()
			local tau = CameraNormal.upBlendTau(cfg)
			assertNear(tau, 0.204139, 1e-5, "up tau")
			assertNear(CameraNormal.smoothingAlpha(1 / 120, tau), 0.04, 1e-12, "120 FPS blend")
			local function upAfter(fps: number): Vec3
				local state = CameraNormal.createState()
				CameraNormal.step(state, input(0), 0, cfg, standard)
				local rolled = input(0)
				rolled.kartRot = Math3D.quatFromAxisAngle({ x = 0, y = 0, z = 1 }, 0.4)
				for _ = 1, fps do
					CameraNormal.step(state, rolled, 0.5 / fps, cfg, standard)
				end
				return state.up
			end
			local slow, fast = upAfter(60), upAfter(540)
			assertVec(slow, fast.x, fast.y, fast.z, 1e-9, "up 60 vs 540")
		end,
	},
	{
		name = "slope guard pulls in for ground, ignores walls and eases back out",
		fn = function()
			local state = CameraNormal.createState()
			local frame = input(1.0)
			local clear = settle(state, frame, standard)
			local function distance(out: CameraNormal.Output): number
				return Math3D.len(Math3D.sub(out.position, out.target))
			end
			local full = distance(clear)
			frame.raycast = function(): CameraNormal.RayHit?
				return { distance = full, normal = { x = 1, y = 0, z = 0 } }
			end
			assertNear(distance(CameraNormal.step(state, frame, 1 / 60, cfg, standard)), full, 1e-6, "wall")
			frame.raycast = function(): CameraNormal.RayHit?
				return { distance = full * 0.6, normal = UP }
			end
			local pulled = distance(CameraNormal.step(state, frame, 1 / 60, cfg, standard))
			assertNear(pulled, full * 0.6 - cfg.guardClearance, 1e-5, "ground")
			frame.raycast = function(): CameraNormal.RayHit?
				return nil
			end
			local released = distance(CameraNormal.step(state, frame, 1 / 540, cfg, standard))
			assert(released > pulled and released - pulled < 0.05, "release must be gradual")
			for _ = 1, 600 do
				clear = CameraNormal.step(state, frame, 1 / 60, cfg, standard)
			end
			assertNear(distance(clear), full, 1e-5, "released")
		end,
	},
	{
		name = "after the finish the camera sits ahead of the kart and looks back at it (CameraEnd)",
		fn = function()
			local state = CameraNormal.createState()
			local frame = input(0)
			local behind = CameraNormal.step(state, frame, 1 / 60, cfg, standard)
			frame.ended = true
			local ahead = CameraNormal.step(state, frame, 1 / 60, cfg, standard)
			local side = (behind.position.z - frame.kartPos.z) * (ahead.position.z - frame.kartPos.z)
			assert(side < 0, "the end camera must be on the other side of the kart")
			assertNear(math.abs(ahead.position.z - frame.kartPos.z), 2 * standard.distance, 1e-5, "2x distance")
		end,
	},
	{
		name = "LOCAL_2P framing centres on both karts and pulls back",
		fn = function()
			local base: CameraNormal.Output = {
				position = { x = 0, y = 2, z = 4 },
				target = { x = 0, y = 0.5, z = 0 },
				up = UP,
			}
			local framed = CameraNormal.applyPartnerFraming(base, { x = 0, y = 0, z = 0 }, { x = 8, y = 0, z = 0 })
			assertVec(framed.target, 4, 0.5, 0, 1e-9, "target")
			assertVec(framed.position, 4, 2 + 6 * 0.35, 10, 1e-9, "position")
		end,
	},
}

return tests
