--!strict
-- tests/CameraGuard.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The camera ownership watchdog rules (src/shared/camera/CameraGuard.lua): a live race must always end the render
-- step with OpenKart's camera written, whatever order the kart replicates or the spectator/intro phases hand over.

local CameraGuard = require("../src/shared/camera/CameraGuard")

local function frame(phase: string, spectator: boolean, vr: boolean, written: boolean): CameraGuard.FrameInfo
	return { phase = phase, spectator = spectator, vrActive = vr, writtenThisFrame = written }
end

local function assertNear(actual: number, expected: number, label: string)
	if math.abs(actual - expected) > 1e-9 then
		error(string.format("%s: expected %f, got %f", label, expected, actual), 2)
	end
end

local tests = {
	{
		name = "a live race with no camera write this frame is re-bound (late replicating kart, intro hand-over)",
		fn = function()
			assert(
				CameraGuard.needsRebind(frame("RACING", false, false, false)),
				"CameraGuard.needsRebind(frame('RACING', false, false, false)"
			)
		end,
	},
	{
		name = "a frame that wrote the camera is left alone",
		fn = function()
			assert(
				not CameraGuard.needsRebind(frame("RACING", false, false, true)),
				"not CameraGuard.needsRebind(frame('RACING', false, false, tr"
			)
		end,
	},
	{
		name = "leaving spectating into a live race re-binds on the first frame nothing wrote the camera",
		fn = function()
			assert(CameraGuard.needsRebind(frame("RACING", true, false, false)), "spectator, target missing")
			assert(CameraGuard.needsRebind(frame("RACING", false, false, false)), "just became a driver")
			assert(not CameraGuard.needsRebind(frame("RACING", false, false, true)), "driver frame wrote it")
		end,
	},
	{
		name = "menus, lobbies and results keep Roblox's camera; VR keeps its own head-locked camera",
		fn = function()
			for _, phase in { "MENU", "LOBBY", "RESULTS", "LOADING" } do
				assert(not CameraGuard.ownsCamera(frame(phase, false, false, false)), "menu phase " .. phase)
				assert(not CameraGuard.needsRebind(frame(phase, false, false, false)), "menu phase " .. phase)
			end
			assert(not CameraGuard.needsRebind(frame("RACING", false, true, false)), "VR")
		end,
	},
	{
		name = "only a Scriptable camera counts as ours",
		fn = function()
			assert(CameraGuard.needsScriptableType("Custom"), "CameraGuard.needsScriptableType('Custom')")
			assert(CameraGuard.needsScriptableType("Fixed"), "CameraGuard.needsScriptableType('Fixed')")
			assert(CameraGuard.needsScriptableType("Follow"), "CameraGuard.needsScriptableType('Follow')")
			assert(
				not CameraGuard.needsScriptableType("Scriptable"),
				"not CameraGuard.needsScriptableType('Scriptable')"
			)
		end,
	},
	{
		name = "debug preview hotkeys are Studio-only, never in a published server (even for the creator)",
		fn = function()
			assert(CameraGuard.previewHotkeyAllowed(true), "CameraGuard.previewHotkeyAllowed(true)")
			assert(not CameraGuard.previewHotkeyAllowed(false), "not CameraGuard.previewHotkeyAllowed(false)")
		end,
	},
	{
		name = "the fallback is a chase view behind the local kart, level with its flat heading",
		fn = function()
			local pose = CameraGuard.fallbackPose(
				{ pos = { x = 10, y = 20, z = 30 }, look = { x = 0, y = 0.4, z = -1 } },
				{ x = 0, y = 0, z = 0 }
			) :: CameraGuard.Pose
			assertNear(pose.position.x, 10, "x")
			assertNear(pose.position.y, 20 + CameraGuard.CHASE_UP, "y")
			assertNear(pose.position.z, 30 + CameraGuard.CHASE_BACK, "z (behind a kart facing -Z)")
			assertNear(pose.target.y, 21, "target y")
		end,
	},
	{
		name = "without a kart the fallback is an overview of the start line; with nothing it holds the last pose",
		fn = function()
			local pose = CameraGuard.fallbackPose(nil, { x = 5, y = 100, z = -20 }) :: CameraGuard.Pose
			assertNear(pose.position.y, 100 + CameraGuard.OVERVIEW_UP, "overview y")
			assertNear(pose.target.x, 5, "overview target")
			assert(CameraGuard.fallbackPose(nil, nil) == nil, "CameraGuard.fallbackPose(nil, nil) == nil")
		end,
	},
	{
		name = "a vertical look vector still yields a finite chase pose",
		fn = function()
			local pose = CameraGuard.fallbackPose(
				{ pos = { x = 0, y = 0, z = 0 }, look = { x = 0, y = 1, z = 0 } },
				nil
			) :: CameraGuard.Pose
			assert(
				pose.position.x == pose.position.x and pose.position.z == pose.position.z,
				"pose.position.x == pose.position.x and pose.position.z == po"
			)
		end,
	},
}

return tests
