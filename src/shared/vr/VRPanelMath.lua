--!strict
-- src/shared/vr/VRPanelMath.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_manager.cpp:L755-L860 (where menus and the HUD go) and
-- src/vr/vr_hud.hpp:L28-L36. Which of OpenKart's ScreenGuis become world panels, and where they hang:
--   "menu"  outside a race 2.4 wide, 2.2 ahead; in a race docked into the cockpit, 0.80 wide;
--   "hud"   in a race by "Race HUD": Dash = centre messages head-up, Floating = head-locked, Off = hidden
--           (results are always docked); outside a race head-locked.
-- Studs at Camera.HeadScale 0.3 (= the reference's metres), scaled by the rig scale k. Pure, so Lune tests it.

local VRCockpitLayout = require("./VRCockpitLayout")

local VRPanelMath = {}

export type Kind = "menu" | "hud"

local kindByGui: { [string]: Kind } = {
	OpenKartMenuGui = "menu",
	OpenKartPauseGui = "menu",
	OpenKartTutorialGui = "menu",
	OpenKartGrandPrixPanel = "menu",
	OpenKartGameHud = "hud",
	ArenaHud = "hud",
	OpenKartSpectatorHud = "hud",
	OpenKartFpsGui = "hud",
	OpenKartAfkGui = "hud",
	OpenKartAchievementToast = "hud",
}
VRPanelMath.KIND_BY_GUI = table.freeze(kindByGui)

VRPanelMath.CANVAS = table.freeze({
	menu = table.freeze({ width = 1280, height = 720 }),
	hud = table.freeze({ width = 1280, height = 640 }), -- the reference's 2:1 HUD
})

-- The panel kind of a ScreenGui, or nil when it should stay a plain ScreenGui (also nil outside VR).
function VRPanelMath.kindFor(guiName: string, vrEnabled: boolean): Kind?
	if not vrEnabled then
		return nil
	end
	return kindByGui[guiName]
end

local function height(kind: Kind, width: number): number
	local canvas = VRPanelMath.CANVAS[kind]
	return width * canvas.height / canvas.width
end

export type Floating = { distance: number, width: number, height: number }

function VRPanelMath.floatingMenu(k: number): Floating
	local ui = VRCockpitLayout.FLOATING_UI
	return { distance = ui.DISTANCE * k, width = ui.WIDTH * k, height = height("menu", ui.WIDTH * k) }
end

-- Docked into the cockpit, in the kart frame.
function VRPanelMath.dock(kind: Kind, eye: vector, k: number): VRCockpitLayout.Plane
	local dock = VRCockpitLayout.DOCK
	local width = dock.WIDTH * k
	local center = eye + vector.create(0, -dock.DOWN, -dock.FWD) * k
	return VRCockpitLayout.facing(center, eye, width, height(kind, width))
end

-- Dash mode's centre messages, in the kart frame.
function VRPanelMath.headUp(eye: vector, k: number, scale: number, up: number, away: number): VRCockpitLayout.Plane
	local hud = VRCockpitLayout.HEAD_UP
	local width = hud.WIDTH * math.max(0.3, scale) * k
	local center = eye + vector.create(0, -hud.DOWN + up, -(hud.FWD + away)) * k
	return VRCockpitLayout.facing(center, eye, width, height("hud", width))
end

export type HeadLocked = { offset: vector, width: number, height: number }

-- Floating mode: a fixed place in front of the face (head space).
function VRPanelMath.headLocked(k: number, scale: number, up: number, away: number): HeadLocked
	local hud = VRCockpitLayout.HUD_FLOAT
	local width = hud.WIDTH * math.max(0.3, scale) * k
	return {
		offset = vector.create(0, -hud.DOWN + up, -(hud.DISTANCE + away)) * k,
		width = width,
		height = height("hud", width),
	}
end

-- Horizontal unit vector of a gaze; a gaze within ~11 degrees of straight up / down has no heading (nil).
function VRPanelMath.flatForward(look: vector): vector?
	local flat = vector.create(look.x, 0, look.z)
	if vector.magnitude(flat) < 0.2 then
		return nil
	end
	return vector.normalize(flat)
end

-- Menu centre: `distance` ahead of the head along its heading, at eye height.
function VRPanelMath.menuCenter(head: vector, look: vector, distance: number): vector
	local forward = VRPanelMath.flatForward(look) or vector.create(0, 0, -1)
	return head + forward * distance
end

return table.freeze(VRPanelMath)
