--!strict
-- tests/VROverhaul.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart VR overhaul (docs/divergences.md "VR support"): HeadScale, character arms without fingers, the dedicated drift
-- button and its buffer, world-space VR panels and the VR boot preload cap. Pure modules, plus source guards for the
-- Roblox glue a headset-less runner cannot execute.

local LoadingModel = require("../src/shared/menu/LoadingModel")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")
local VRDrift = require("../src/shared/vr/VRDrift")
local VRHaptics = require("../src/shared/vr/VRHaptics")
local VRInput = require("../src/shared/vr/VRInput")
local VRPanelMath = require("../src/shared/vr/VRPanelMath")
local VRPose = require("../src/shared/vr/VRPose")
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

return {
	-- 1. HeadScale -------------------------------------------------------------------------------------------------------
	{
		name = "VR HeadScale: 0.30 by default (1 stud ~ 1 m), tunable 0.22-0.45, AutomaticScaling forced Off",
		fn = function()
			near(VRTuning.HEAD_SCALE, 0.30, 1e-9, "tuning default")
			near(SettingsSchema.defaults().vr.headScale, 0.30, 1e-9, "settings default")
			near(SettingsSchema.VR_HEAD_SCALE_MIN, 0.22, 1e-9, "slider min")
			near(SettingsSchema.VR_HEAD_SCALE_MAX, 0.45, 1e-9, "slider max")
			near(SettingsSchema.sanitizeVrHeadScale(0.1), 0.22, 1e-9, "below the range")
			near(SettingsSchema.sanitizeVrHeadScale(2), 0.45, 1e-9, "above the range")
			near(SettingsSchema.sanitizeVrHeadScale(0.3049), 0.30, 1e-9, "snaps to 0.01")
			near(SettingsSchema.sanitizeVrHeadScale("big"), 0.30, 1e-9, "junk falls back")
			near(SettingsSchema.sanitizeVrHeadScale(0 / 0), 0.30, 1e-9, "NaN falls back")
			local saved = SettingsSchema.defaults()
			saved.vr.headScale = 0.37
			near(SettingsSchema.sanitize(saved).vr.headScale, 0.37, 1e-9, "round trip")
			near(SettingsSchema.sanitize({ vr = { haptics = true } }).vr.headScale, 0.30, 1e-9, "old saves")
			local session = fs.readFile("src/client/vr/VRSession.lua")
			assert(contains(session, "VRService.AutomaticScaling = Enum.VRScaling.Off"), "AutomaticScaling Off")
			assert(not contains(session, "Enum.VRScaling.World"), "never handed back to automatic scaling")
			assert(contains(session, "camera.HeadScale = headScale"), "the camera takes the settings HeadScale")
			assert(contains(session, "SettingsSchema.sanitizeVrHeadScale(settings().headScale)"), "from the option")
			local options = fs.readFile("src/client/menu/OptionsPanel.lua")
			assert(contains(options, "VrHeadScale") and contains(options, "VrRecenterBtn"), "slider + Recenter button")
			assert(VRTuning.EYE_FORWARD > 0 and VRTuning.EYE_UP > 0, "eye ahead of and above the head bone")
		end,
	},
	-- 2. Arms, no fingers ------------------------------------------------------------------------------------------------
	{
		name = "VR arms: a pose carries no finger data and the rig / hands never build finger bones or parts",
		fn = function()
			local pose = VRPose.new()
			assert((pose.left :: any).curl == nil and (pose.right :: any).curl == nil, "no curl field")
			assert(VRPose.BYTES == 33, "packet shrank by the six curl bytes")
			assert((VRPose.sanitize(pose).left :: any).curl == nil, "sanitize keeps none")
			local rigSource = fs.readFile("src/client/vr/VRRigApply.lua")
			assert(not contains(rigSource, "buildFingers"), "no finger rig")
			assert(not contains(rigSource, "FingerBone"), "no finger bone type")
			assert(not contains(rigSource, "curl"), "no curl animation")
			local handsSource = fs.readFile("src/client/vr/VRHands.lua")
			for _, word in { "Finger", "finger", "Forearm", "forearm", "curl" } do
				assert(not contains(handsSource, word), "mitten hands only, found " .. word)
			end
			assert(contains(handsSource, "Mitten"), "featureless mitten")
			-- The kart character's own arm bones are the IK chain (upper arm, forearm, hand) to the controller.
			assert(
				contains(rigSource, "arm.upper")
					and contains(rigSource, "arm.lower")
					and contains(rigSource, "arm.hand"),
				"arm bones"
			)
			assert(contains(rigSource, "VRIK.solveTwoBone"), "two-bone IK")
			local session = fs.readFile("src/client/vr/VRSession.lua")
			assert(contains(session, "VRRules.showLocalHands(class, true)"), "mittens only for karts without arms")
		end,
	},
	-- 3. Drift ---------------------------------------------------------------------------------------------------------------
	{
		name = "VR drift: a press just before steering is buffered 0.25 s and engages at steering >= 0.18",
		fn = function()
			near(VRTuning.DRIFT_STEER_THRESHOLD, 0.18, 1e-9, "threshold")
			near(VRTuning.DRIFT_BUFFER_SECONDS, 0.25, 1e-9, "buffer")
			local state = VRDrift.new()
			-- Pressed while straight: not a drift yet.
			local drift = VRDrift.step(state, true, 0, 10.0)
			assert(not drift, "no steering, no drift")
			drift = VRDrift.step(state, true, 0.1, 10.1)
			assert(not drift, "0.1 is below the threshold")
			local engaged, edge = VRDrift.step(state, true, 0.18, 10.2)
			assert(engaged and edge, "0.18 inside the window engages, once")
			engaged, edge = VRDrift.step(state, true, 0.0, 10.3)
			assert(engaged and not edge, "stays engaged while held, even when the steering eases off")
			engaged = VRDrift.step(state, false, 0.5, 10.4)
			assert(not engaged, "release ends it")
			-- The press expires if the steering never comes.
			VRDrift.step(state, true, 0, 20.0)
			engaged = VRDrift.step(state, true, 0.9, 20.3)
			assert(not engaged, "too late: the press expired")
			engaged = VRDrift.step(state, true, 0.9, 20.4)
			assert(not engaged, "still expired while held")
			VRDrift.step(state, false, 0, 20.5)
			engaged, edge = VRDrift.step(state, true, 0.9, 20.6)
			assert(engaged and edge, "a fresh press with steering drifts at once")
			-- Pressing while already steering hard drifts on the very first sample.
			local fresh = VRDrift.new()
			assert(VRDrift.step(fresh, true, -0.5, 1.0), "left corner")
		end,
	},
	{
		name = "VR drift: grabbing the wheel never drifts or cancels a drift; A is the only drift button",
		fn = function()
			local function ctx(overrides: { [string]: any }): VRInput.Context
				local c: any = { mode = "both", wheelSteer = 0, wheelHeld = false, headTurnedBack = false }
				for k, v in overrides do
					c[k] = v
				end
				return c
			end
			local function raw(buttons: { [string]: boolean }): VRInput.Raw
				return { stickX = 0, triggerR2 = 1, triggerL2 = 0, buttons = buttons }
			end
			local state = VRDrift.new()
			-- Hold A and grab the wheel on top of it: the drift is untouched.
			local out = VRInput.map(raw({ ButtonA = true }), ctx({}))
			assert(VRDrift.step(state, out.driftHeld, 0.5, 1.0), "A with steering drifts")
			out = VRInput.map(
				raw({ ButtonA = true, ButtonR1 = true, ButtonL1 = true }),
				ctx({ wheelHeld = true, wheelSteer = 0.6 })
			)
			assert(VRDrift.step(state, out.driftHeld, out.steer, 1.1), "grabbing the wheel mid-drift keeps it")
			out = VRInput.map(raw({ ButtonR1 = true, ButtonL1 = true }), ctx({ wheelHeld = true, wheelSteer = 0.6 }))
			assert(not VRDrift.step(VRDrift.new(), out.driftHeld, out.steer, 2.0), "a grip alone never drifts")
			-- Every other action sits on its own button.
			local layout = {
				{ "ButtonB", "nitro" },
				{ "ButtonX", "fire" },
				{ "ButtonY", "lookBackButton" },
				{ "ButtonL3", "rescue" },
			}
			for _, pair in layout do
				local o: any = VRInput.map(raw({ [pair[1]] = true }), ctx({}))
				assert(o[pair[2]] == true, pair[1] .. " -> " .. pair[2])
				assert(not o.driftHeld, pair[1] .. " does not drift")
			end
			local session = fs.readFile("src/client/vr/VRSession.lua")
			assert(
				contains(session, "VRDrift.step(state.drift, out.driftHeld, out.steer, now)"),
				"the session buffers the drift"
			)
			assert(contains(session, "ButtonR3") and contains(session, "VRSession.recenter()"), "R3 recenters")
		end,
	},
	{
		name = "VR drift: a crisp short haptic pulse on the drift hand the moment the drift locks in",
		fn = function()
			local haptics = VRHaptics.new()
			local frame = {
				skidTier = 0,
				nitroActive = false,
				zipperTriggered = false,
				itemHit = false,
				roughness = 0,
				landingSpeed = 0,
				wheelDetents = 0,
				leftOnWheel = false,
				rightOnWheel = false,
				driftEngaged = false,
			}
			local left, right = VRHaptics.step(haptics, frame, 1 / 60, true)
			assert(left == 0 and right == 0, "quiet before the drift")
			frame.driftEngaged = true
			left, right = VRHaptics.step(haptics, frame, 1 / 60, true)
			assert(right > 0.5 and left == 0, "the drift hand ticks")
			assert(VRTuning.HAPTIC_DRIFT_LOCK.duration <= 0.1, "short")
			for _ = 1, 10 do
				left, right = VRHaptics.step(haptics, frame, 1 / 60, true)
			end
			assert(left == 0 and right == 0, "one pulse, not a buzz, while the drift is held")
		end,
	},
	-- 4. World-space panels -------------------------------------------------------------------------------------------------
	{
		name = "VR panels: menus on a front panel, the HUD on a compact dash below the wheel, nothing outside VR",
		fn = function()
			for name in VRPanelMath.KIND_BY_GUI do
				assert(VRPanelMath.kindFor(name, false) == nil, name .. " stays flat without a headset")
			end
			assert(VRPanelMath.kindFor("OpenKartMenuGui", true) == "menu", "main menu / add-ons / options / post-race")
			assert(VRPanelMath.kindFor("OpenKartPauseGui", true) == "menu", "pause")
			assert(VRPanelMath.kindFor("OpenKartGameHud", true) == "dash", "race HUD")
			assert(VRPanelMath.kindFor("OpenKartBootGui", true) == nil, "boot backdrop untouched")
			local menu = VRPanelMath.spec("menu", 0.30)
			near(menu.distance, 1.1, 1e-9, "1.1 studs in front")
			assert(menu.width >= 1.2 and menu.canvasWidth / menu.canvasHeight > 1.7, "large 16:9 panel")
			local scaled = VRPanelMath.spec("menu", 0.45)
			near(scaled.distance, 1.1 * 1.5, 1e-9, "scales with HeadScale")
			local dash = VRPanelMath.spec("dash", 0.30)
			assert(dash.width <= 1.0 and dash.height <= 0.4, "compact")
			-- Menu centre: along the horizontal heading at eye height, even when the head is pitched.
			local c = VRPanelMath.menuCenter(
				{ x = 1, y = 5, z = 2 },
				{ x = 0, y = -0.6, z = -0.8 },
				1.1,
				{ x = 0, y = 0, z = -1 }
			)
			near(c.x, 1, 1e-9, "straight ahead in x")
			near(c.y, 5, 1e-9, "eye height")
			near(c.z, 2 - 1.1, 1e-9, "1.1 ahead")
			local up = VRPanelMath.menuCenter(
				{ x = 0, y = 5, z = 0 },
				{ x = 0.01, y = 1, z = 0.01 },
				1.1,
				{ x = 1, y = 0, z = 0 }
			)
			near(up.x, 1.1, 1e-9, "no heading: the fallback heading is used")
			-- The dash stays in the lower view: its top edge is well below the horizon.
			local seat = { x = 0, y = 0.8, z = 0.1 }
			local wheel = { x = 0, y = 0.52, z = -0.4 }
			local top = VRPanelMath.dashTopDepressionDeg(seat, wheel, 0.30)
			assert(top > 20, "the windshield stays clear: dash top is " .. top .. " degrees below the gaze")
			local centre = VRPanelMath.dashCenter(wheel, 0.30)
			assert(centre.y < wheel.y, "below the steering wheel")
			-- Source guards for the Roblox glue.
			local panels = fs.readFile("src/client/vr/VRPanels.lua")
			assert(
				contains(panels, "surface.Adornee = anchor") and contains(panels, "surface.Parent = playerGui"),
				"PlayerGui + Adornee"
			)
			assert(contains(panels, "Enum.SurfaceGuiSizingMode.FixedSize"), "fixed canvas")
			local responsive = fs.readFile("src/client/ui/ResponsiveUI.lua")
			assert(
				contains(responsive, "VRPanels.mount(gui, true)") and contains(responsive, "VRService.VREnabled"),
				"mounted only in VR"
			)
		end,
	},
	-- 5. Boot loading ---------------------------------------------------------------------------------------------------------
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
			-- The mirror clones in slices, never in one frame.
			local mirror = fs.readFile("src/client/kart/RearViewMirror.lua")
			assert(
				contains(mirror, "BUILD_PARTS_PER_SLICE") and contains(mirror, "SCAN_PARTS_PER_SLICE"),
				"sliced build"
			)
		end,
	},
}
