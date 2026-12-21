--!strict
-- src/shared/camera/CameraGuard.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md, "Camera ownership guard"): pure rules behind the camera watchdog in
-- GreyboxKartClient. STK has no equivalent; its camera is always attached to a kart. Here the camera can be left
-- detached (a Fixed/Custom Roblox camera at the origin, or a frozen Scriptable one) when a frame returns before
-- it writes a pose: a spectated kart that has not replicated yet, an error earlier in the frame, or a debug preview
-- hotkey left on. These helpers decide when OpenKart must take the camera back and where a safe fallback view sits.

local CameraGuard = {}

export type Vec3 = { x: number, y: number, z: number }

export type Pose = { position: Vec3, target: Vec3, up: Vec3 }

export type FrameInfo = {
	phase: string, -- ClientSessionState phase
	spectator: boolean,
	vrActive: boolean,
	-- True when the main frame (or the spectator frame / the VR session) wrote a camera pose this render step.
	writtenThisFrame: boolean,
	-- True ONLY while a solo Artist Debug free-fly / first-person camera is engaged and writing the camera itself
	-- (ArtistDebug.watchdogPaused). Never true in multiplayer; the watchdog stands down for that one case.
	artistFreeFly: boolean?,
}

-- Fallback chase offset behind and above the kart, in studs along the kart's flat heading.
CameraGuard.CHASE_BACK = 11.0
CameraGuard.CHASE_UP = 5.0
-- Fallback overview height above a start position when no kart is known yet.
CameraGuard.OVERVIEW_UP = 60.0
CameraGuard.OVERVIEW_BACK = 70.0

local UP: Vec3 = { x = 0, y = 1, z = 0 }

--- True while OpenKart owns the camera (a live race). Menus, lobbies and results use Roblox's camera.
function CameraGuard.ownsCamera(info: FrameInfo): boolean
	return info.phase == "RACING" and not info.vrActive
end

--- True when the watchdog must re-bind: OpenKart owns the camera but nothing wrote it this frame.
function CameraGuard.needsRebind(info: FrameInfo): boolean
	if info.artistFreeFly == true then
		return false
	end
	return CameraGuard.ownsCamera(info) and not info.writtenThisFrame
end

--- A camera another script switched to Custom/Fixed/Follow/etc. is no longer ours to drive.
function CameraGuard.needsScriptableType(cameraType: string): boolean
	return cameraType ~= "Scriptable"
end

--- The debug preview (F4) and its F5 grab are for Studio only. They used to also work for the place creator in a
--- published server, which parks the camera in a non-kart preview view.
function CameraGuard.previewHotkeyAllowed(isStudio: boolean): boolean
	return isStudio
end

local function flatForward(look: Vec3): Vec3
	local len = math.sqrt(look.x * look.x + look.z * look.z)
	if len < 1e-6 then
		return { x = 0, y = 0, z = -1 }
	end
	return { x = look.x / len, y = 0, z = look.z / len }
end

--- A chase view behind `kartPos` looking along `kartLook` (Roblox studs).
function CameraGuard.chasePose(kartPos: Vec3, kartLook: Vec3): Pose
	local f = flatForward(kartLook)
	return {
		position = {
			x = kartPos.x - f.x * CameraGuard.CHASE_BACK,
			y = kartPos.y + CameraGuard.CHASE_UP,
			z = kartPos.z - f.z * CameraGuard.CHASE_BACK,
		},
		target = { x = kartPos.x, y = kartPos.y + 1.0, z = kartPos.z },
		up = UP,
	}
end

--- A high overview of `anchor` (the first start slot) used before any kart pose is known.
function CameraGuard.overviewPose(anchor: Vec3): Pose
	return {
		position = {
			x = anchor.x,
			y = anchor.y + CameraGuard.OVERVIEW_UP,
			z = anchor.z + CameraGuard.OVERVIEW_BACK,
		},
		target = anchor,
		up = UP,
	}
end

--- Picks the fallback pose: the local kart if it exists, else the start-line overview, else nil (hold the last pose).
function CameraGuard.fallbackPose(kart: { pos: Vec3, look: Vec3 }?, startAnchor: Vec3?): Pose?
	if kart ~= nil then
		return CameraGuard.chasePose(kart.pos, kart.look)
	end
	if startAnchor ~= nil then
		return CameraGuard.overviewPose(startAnchor)
	end
	return nil
end

return CameraGuard
