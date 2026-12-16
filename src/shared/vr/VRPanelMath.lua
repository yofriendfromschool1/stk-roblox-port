--!strict
-- src/shared/vr/VRPanelMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "VR support"). Where OpenKart's 2D UI goes while a VR headset is in use: menus
-- (main menu, add-ons, options, pause, post-race) on a large world-space SurfaceGui panel floating in front of the
-- player, and the in-race HUD (position, lap, timer, speed / nitro, item, minimap) on a compact cockpit dash below the
-- steering wheel so the windshield stays clear. Pure maths and rules (plain {x, y, z} tables) so Lune can test them;
-- src/client/vr/VRPanels.lua owns the instances.
--
-- Distances and sizes are studs at Camera.HeadScale 0.3 (1 stud ~ 1 m) and scale with the real HeadScale.

local VRPanelMath = {}

export type Vec3 = { x: number, y: number, z: number }

export type Kind = "menu" | "dash"

export type Spec = {
	kind: Kind,
	width: number, -- studs
	height: number,
	canvasWidth: number, -- SurfaceGui pixels
	canvasHeight: number,
	distance: number, -- menu: studs in front of the head
}

VRPanelMath.REFERENCE_HEAD_SCALE = 0.30

-- Which ScreenGui (by name) goes where. Anything else (toasts, banners, boot / loading backdrops) keeps the engine's
-- own VR screen layer.
local kindByGui: { [string]: Kind } = {
	OpenKartMenuGui = "menu",
	OpenKartPauseGui = "menu",
	OpenKartTutorialGui = "menu",
	OpenKartGameHud = "dash",
	ArenaHud = "dash",
	OpenKartSpectatorHud = "dash",
	OpenKartFpsGui = "dash",
}
VRPanelMath.KIND_BY_GUI = table.freeze(kindByGui)

-- The panel kind of a ScreenGui, or nil when it should stay a plain ScreenGui (also nil outside VR).
function VRPanelMath.kindFor(guiName: string, vrEnabled: boolean): Kind?
	if not vrEnabled then
		return nil
	end
	return kindByGui[guiName]
end

local MENU = { width = 1.6, height = 0.9, canvasWidth = 1280, canvasHeight = 720, distance = 1.1 }
local DASH = { width = 0.9, height = 0.315, canvasWidth = 1600, canvasHeight = 560, distance = 0 }

function VRPanelMath.spec(kind: Kind, headScale: number): Spec
	local s = math.max(headScale, 0.05) / VRPanelMath.REFERENCE_HEAD_SCALE
	local base = if kind == "menu" then MENU else DASH
	return {
		kind = kind,
		width = base.width * s,
		height = base.height * s,
		canvasWidth = base.canvasWidth,
		canvasHeight = base.canvasHeight,
		distance = base.distance * s,
	}
end

-- Horizontal unit vector of a gaze; a gaze within ~11 degrees of straight up / down has no heading (nil).
function VRPanelMath.flatForward(look: Vec3): Vec3?
	local len = math.sqrt(look.x * look.x + look.z * look.z)
	if len < 0.2 then
		return nil
	end
	return { x = look.x / len, y = 0, z = look.z / len }
end

-- Menu centre: `distance` ahead of the head along its horizontal heading, at eye height. `fallback` is used when the
-- gaze has no heading (head tilted straight up or down).
function VRPanelMath.menuCenter(head: Vec3, look: Vec3, distance: number, fallback: Vec3): Vec3
	local fwd = VRPanelMath.flatForward(look) or VRPanelMath.flatForward(fallback) or { x = 0, y = 0, z = -1 }
	return { x = head.x + fwd.x * distance, y = head.y, z = head.z + fwd.z * distance }
end

-- Dash centre in the kart frame (-Z forward, +Y up): below the steering wheel, a little ahead of it, so it sits in the
-- lower peripheral view and never in the windshield. The panel faces the driver's eye.
function VRPanelMath.dashCenter(wheel: Vec3, headScale: number): Vec3
	local s = math.max(headScale, 0.05) / VRPanelMath.REFERENCE_HEAD_SCALE
	return { x = wheel.x, y = wheel.y - 0.3 * s, z = wheel.z - 0.1 * s }
end

-- Angle (degrees) below the level gaze at which the dash centre sits, seen from the seat.
function VRPanelMath.dashDepressionDeg(seat: Vec3, wheel: Vec3, headScale: number): number
	local c = VRPanelMath.dashCenter(wheel, headScale)
	return math.deg(math.atan2(seat.y - c.y, seat.z - c.z))
end

-- Top edge of the dash panel as an angle below the level gaze: the panel must stay entirely in the lower view.
function VRPanelMath.dashTopDepressionDeg(seat: Vec3, wheel: Vec3, headScale: number): number
	local c = VRPanelMath.dashCenter(wheel, headScale)
	local spec = VRPanelMath.spec("dash", headScale)
	-- The panel is tilted to face the eye, so its half height spans a half-angle of about half / distance.
	local dist = math.sqrt((seat.y - c.y) ^ 2 + (seat.z - c.z) ^ 2)
	local halfAngle = math.deg(math.atan2(spec.height * 0.5, math.max(dist, 1e-3)))
	return VRPanelMath.dashDepressionDeg(seat, wheel, headScale) - halfAngle
end

return table.freeze(VRPanelMath)
