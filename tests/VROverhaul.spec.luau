--!strict
-- tests/VROverhaul.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- VR port of stk-vr-1.5 (docs/divergences.md "VR support"): the cockpit geometry (dashboard, mirrors, gloves), the
-- in-world keyboard, panel placement, the drift buffer and the VR boot preload cap, plus source guards for the Roblox
-- glue a headset-less runner cannot execute.

local LoadingModel = require("../src/shared/menu/LoadingModel")
local VRCockpitLayout = require("../src/shared/vr/VRCockpitLayout")
local VRDrift = require("../src/shared/vr/VRDrift")
local VRKeyboardLayout = require("../src/shared/vr/VRKeyboardLayout")
local VRPanelMath = require("../src/shared/vr/VRPanelMath")
local VRTuning = require("../src/shared/vr/VRTuning")
local fs = require("@lune/fs")

local function near(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local function contains(source: string, needle: string): boolean
	return string.find(source, needle, 1, true) ~= nil
end

local EYE = vector.create(0, 0.8, 0.1)

local function dash(overrides: { [string]: any }?): VRCockpitLayout.Dash
	local o: any = {
		eye = EYE,
		k = 1,
		scale = 1,
		height = 0,
		distance = 0,
		wheelCenter = nil,
		fitDistance = 1,
		fitRaise = 0,
	}
	for key, value in overrides or {} do
		o[key] = value
	end
	return VRCockpitLayout.dash(o)
end

return {
	{
		name = "VR dashboard: the reference's place, sizes and facing; never inside the wheel",
		fn = function()
			local d = dash()
			near(d.cluster.center.y, EYE.y - 0.195, 1e-5, "below the eye")
			near(d.cluster.center.z, EYE.z - 0.52, 1e-5, "ahead of it")
			near(d.cluster.width, 0.26, 1e-6, "cluster width")
			near(d.cluster.height, 0.13, 1e-6, "cluster height")
			near(d.item.width, 0.102, 1e-6, "item screen")
			assert(d.item.center.x > d.cluster.center.x + 0.13, "console right of the cluster")
			assert(d.map.center.x > d.item.center.x, "map right of the item")
			for _, screen in { d.cluster, d.item, d.map } do
				near(vector.magnitude(screen.normal), 1, 1e-5, "unit normal")
				assert(vector.dot(screen.normal, EYE - screen.center) > 0, "faces the driver")
				assert(screen.right.x > 0.9 and screen.up.y > 0.5, "upright")
			end
			assert(#d.boxes >= 48, "hooded binnacle, bezels and beam: " .. #d.boxes)
			local wheel = vector.create(0, 0.5, -0.6)
			near(dash({ wheelCenter = wheel }).cluster.center.z, -0.70, 1e-5, "behind the column")
			near(dash({ scale = 2 }).cluster.width, 0.52, 1e-6, "HUD scale")
			near(dash({ height = 0.1, distance = 0.2 }).cluster.center.y, EYE.y - 0.095, 1e-5, "HUD height")
			near(dash({ fitDistance = 0.5 }).cluster.width, 0.13, 1e-6, "a fitted kart pulls it in")
		end,
	},
	{
		name = "VR mirrors: centre above the road, wings at the sides, cameras looking back and flared out",
		fn = function()
			local o = { eye = EYE, k = 1, height = 0, tilt = 0, kartWidth = 0.9, kartLength = 1.4 }
			local centre = VRCockpitLayout.mirror(VRCockpitLayout.CENTRE, o)
			near(centre.glass.center.y, EYE.y + 0.215, 1e-5, "height")
			near(centre.glass.center.z, EYE.z - 0.55, 1e-5, "distance")
			near(centre.glass.width, 0.30, 1e-6, "width")
			near(centre.glass.height, 0.15, 1e-6, "height of the glass")
			near(centre.cameraPos.z, 0.75, 1e-5, "behind the kart")
			assert(centre.cameraDir.z > 0.99 and centre.cameraDir.y < 0, "back and a little down")
			near(centre.fovDeg, math.deg(2 * math.atan(math.tan(math.rad(37.5)) / 2)), 1e-4, "75 degrees across")
			local left = VRCockpitLayout.mirror(VRCockpitLayout.LEFT, o)
			local right = VRCockpitLayout.mirror(VRCockpitLayout.RIGHT, o)
			near(left.glass.center.x, -0.49, 1e-5, "just outside the kart")
			near(right.glass.center.x, 0.49, 1e-5, "mirrored")
			near(left.glass.width, 0.17, 1e-6, "wing glass")
			assert(left.cameraDir.x < -0.2 and right.cameraDir.x > 0.2, "flared 18 degrees")
			assert(#centre.housing >= 7 and #left.housing >= 7, "shell, lip and stalk")
			local tilted = VRCockpitLayout.mirror(
				VRCockpitLayout.CENTRE,
				{ eye = EYE, k = 1, height = 0, tilt = 20, kartWidth = 0.9, kartLength = 1.4 }
			)
			assert(tilted.glass.normal.y > centre.glass.normal.y + 0.2, "Mirror tilt turns the centre glass")
		end,
	},
	{
		name = "VR gloves, drawn wheel and horizon marks",
		fn = function()
			local hand = {
				pos = vector.create(-0.2, 0.5, -0.3),
				right = vector.create(1, 0, 0),
				up = vector.create(0, 1, 0),
				fwd = vector.create(0, 0, -1),
				curl = { 0, 0, 0, 0, 0 },
			}
			local open = VRCockpitLayout.glove(-1, hand, EYE, 1)
			hand.curl = { 1, 1, 1, 1, 1 }
			local fist = VRCockpitLayout.glove(-1, hand, EYE, 1)
			assert(#open == #fist and #open >= 16, "a fixed pool: " .. #open)
			local moved = 0
			for i, segment in open do
				moved = math.max(moved, vector.magnitude(segment.b - fist[i].b))
			end
			assert(moved > 0.03, "fingers curl")
			local wheel =
				VRCockpitLayout.wheel(vector.zero, vector.create(1, 0, 0), vector.create(0, 1, 0), 0.15, 90, 1)
			assert(#wheel == 31, "rim and three spokes")
			local marks = VRCockpitLayout.referenceMarks(EYE, vector.create(0, 0.3, -1), 1)
			assert(#marks == 3, "two level ticks and a nose mark")
			near(marks[1].center.y, EYE.y, 1e-5, "level whatever the kart's pitch")
			assert(marks[1].center.x < 0 and marks[2].center.x > 0 and marks[3].center.y < EYE.y, "placed")
		end,
	},
	{
		name = "VR keyboard: the reference's rows; shift, symbols, delete, enter and close",
		fn = function()
			local state = VRKeyboardLayout.newState()
			local function find(label: string): VRKeyboardLayout.Key
				for _, key in VRKeyboardLayout.keys(state) do
					if key.label == label then
						return key
					end
				end
				error("no key " .. label)
			end
			local keys = VRKeyboardLayout.keys(state)
			assert(#keys == 11 + 10 + 10 + 10 + 6, "key count: " .. #keys)
			for _, key in keys do
				assert(key.x >= 0 and key.x + key.w <= VRKeyboardLayout.WIDTH, "inside: " .. key.label)
				assert(key.y >= VRKeyboardLayout.PREVIEW_HEIGHT and key.y + key.h <= VRKeyboardLayout.HEIGHT, key.label)
			end
			local text = VRKeyboardLayout.press(state, find("a"), "").text
			VRKeyboardLayout.press(state, find("Shift"), text)
			text = VRKeyboardLayout.press(state, find("B"), text).text
			text = VRKeyboardLayout.press(state, find("c"), text).text
			assert(text == "aBc", "shift covers one letter: " .. text)
			VRKeyboardLayout.press(state, find("123/Sym"), text)
			text = VRKeyboardLayout.press(state, find("!"), text).text
			text = VRKeyboardLayout.press(state, find("Back"), text).text
			assert(text == "aBc", "symbols and delete")
			assert(VRKeyboardLayout.press(state, find("Clear"), text).text == "", "clear")
			local enter = VRKeyboardLayout.press(state, find("Enter"), "x")
			assert(enter.enter and enter.close and enter.text == "x", "enter submits")
			local close = VRKeyboardLayout.press(state, find("Close"), "x")
			assert(close.close and not close.enter, "close does not")
			local place = VRKeyboardLayout.place(2.2, -0.675, 1)
			assert(place.distance < 2.2 and place.centerY < -0.675, "below the menu and nearer")
		end,
	},
	{
		name = "VR panels: menus float 2.4 wide or dock at 0.80; the HUD is head-up; nothing outside VR",
		fn = function()
			assert(VRPanelMath.kindFor("OpenKartMenuGui", true) == "menu", "menu")
			assert(VRPanelMath.kindFor("OpenKartGameHud", true) == "hud", "hud")
			assert(VRPanelMath.kindFor("OpenKartGameHud", false) == nil, "flat screens untouched")
			assert(VRPanelMath.kindFor("SomethingElse", true) == nil, "other guis untouched")
			local floating = VRPanelMath.floatingMenu(1)
			near(floating.width, 2.4, 1e-6, "width")
			near(floating.distance, 2.2, 1e-6, "distance")
			local docked = VRPanelMath.dock("menu", EYE, 1)
			near(docked.width, 0.80, 1e-6, "docked width")
			near(docked.center.z, EYE.z - 0.80, 1e-5, "in the cockpit")
			local up = VRPanelMath.headUp(EYE, 1, 1, 0, 0)
			near(up.width, 0.66, 1e-6, "head-up width")
			near(up.width / up.height, 2, 1e-5, "2:1")
			local locked = VRPanelMath.headLocked(1, 1, 0, 0)
			near(locked.width, 1.5, 1e-6, "floating HUD width")
			near(locked.offset.z, -1.4, 1e-6, "floating HUD distance")
			local c = VRPanelMath.menuCenter(vector.zero, vector.create(1, 0.5, 0), 2)
			near(c.x, 2, 1e-5, "ahead of the gaze, level")
			near(c.y, 0, 1e-5, "eye height")
			local responsive = fs.readFile("src/client/ui/ResponsiveUI.lua")
			assert(
				contains(responsive, "VRPanels.mount(gui, true)") and contains(responsive, "VRService.VREnabled"),
				"mounted only in VR"
			)
		end,
	},
	{
		name = "VR drift: a press just before steering is buffered 0.25 s and engages at steering >= 0.18",
		fn = function()
			near(VRTuning.DRIFT_STEER_THRESHOLD, 0.18, 1e-9, "threshold")
			near(VRTuning.DRIFT_BUFFER_SECONDS, 0.25, 1e-9, "buffer")
			local state = VRDrift.new()
			assert(not VRDrift.step(state, true, 0, 10.0), "no steering, no drift")
			assert(not VRDrift.step(state, true, 0.1, 10.1), "below the threshold")
			local engaged, edge = VRDrift.step(state, true, 0.18, 10.2)
			assert(engaged and edge, "engages once")
			assert(VRDrift.step(state, true, 0.0, 10.3), "stays while held")
			assert(not VRDrift.step(state, false, 0.5, 10.4), "release ends it")
			VRDrift.step(state, true, 0, 20.0)
			assert(not VRDrift.step(state, true, 0.9, 20.3), "too late: the press expired")
			VRDrift.step(state, false, 0, 20.5)
			assert(VRDrift.step(state, true, 0.9, 20.6), "a fresh press drifts at once")
		end,
	},
	{
		name = "VR session: inert outside VR, preview never takes over the keyboard, cockpit torn down on leaving",
		fn = function()
			local session = fs.readFile("src/client/vr/VRSession.lua")
			assert(contains(session, "return state.forced or VRService.VREnabled"), "gated on the headset")
			assert(contains(session, "return VRSession.isActive() and not state.preview"), "preview keeps the keyboard")
			assert(
				contains(session, "CameraGuard.previewHotkeyAllowed(RunService:IsStudio())"),
				"preview hotkeys are Studio-only (CameraGuard)"
			)
			assert(
				not contains(session, "game.CreatorId == player.UserId"),
				"the creator gets no preview in live servers"
			)
			assert(contains(session, "destroyCockpit()"), "cockpit torn down")
			assert(contains(session, "VRDrift.step(state.drift, out.driftHeld, out.steer, now)"), "drift buffer")
			local client = fs.readFile("src/client/GreyboxKartClient.client.lua")
			assert(contains(client, "isActive = VRSession.isInputActive"), "mapper hook")
			local rig = fs.readFile("src/client/vr/VRRigApply.lua")
			assert(contains(rig, "LocalTransparencyModifier"), "the head is hidden from this client only")
			local bridge = fs.readFile("src/client/vr/VRHudBridge.lua")
			assert(contains(bridge, "map.Parent = minimapHost or state.minimapHome"), "the map comes back at once")
		end,
	},
	{
		name = "VR boot: core UI textures only under a hard 2 s cap; the add-on catalog never blocks",
		fn = function()
			local flat = LoadingModel.bootPlan(false)
			assert(flat.timeoutSec == 20 and flat.preloadKartIcons and flat.waitForCatalog, "flat screens unchanged")
			local vr = LoadingModel.bootPlan(true)
			near(vr.timeoutSec, 2.0, 1e-9, "hard 2 s timeout")
			assert(not vr.preloadKartIcons and not vr.waitForCatalog, "no kart / add-on icons, no catalog wait")
			local grid: { LoadingModel.Portrait } = {}
			for i = 1, 71 do
				table.insert(grid, { id = "addon_" .. i, name = "k" .. i, icon = "rbxassetid://" .. i, isAddon = true })
			end
			table.insert(grid, { id = "tux", name = "Tux", icon = "rbxassetid://9001", isAddon = false })
			table.insert(grid, { id = "powerup_1", name = "powerup", icon = "rbxassetid://5001", isAddon = false })
			table.insert(grid, { id = "powerup_2", name = "powerup", icon = "rbxassetid://5001", isAddon = false })
			table.insert(
				grid,
				{ id = "attachment_1", name = "attachment", icon = "rbxassetid://5002", isAddon = false }
			)
			local vrList = LoadingModel.bootPreloadList(grid, vr)
			assert(#vrList == 2, "only the two distinct item icons: " .. #vrList)
			assert(vrList[1] == "rbxassetid://5001" and vrList[2] == "rbxassetid://5002", "item icons")
			local flatList = LoadingModel.bootPreloadList(grid, flat)
			assert(#flatList == 71 + 1 + 2, "every distinct icon on a flat screen: " .. #flatList)
			local boot = fs.readFile("src/client/BootLoading.client.lua")
			assert(contains(boot, "LoadingModel.bootPlan(VRService.VREnabled)"), "plan chosen by the headset")
			assert(contains(boot, "if plan.waitForCatalog then"), "catalog wait is conditional")
			assert(contains(boot, "local TIMEOUT_SEC = plan.timeoutSec"), "timeout from the plan")
		end,
	},
}
