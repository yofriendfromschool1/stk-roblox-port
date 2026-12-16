--!strict
-- tests/RearViewMirror.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart floating VR rear-view mirror (docs/divergences.md "Rear-view mirror"): where it floats, who gets it, the
-- rear camera, the Rear-View Mirror setting and the update throttle / proxy cleanup. Pure modules only: the Roblox
-- glue (SurfaceGui / ViewportFrame) is checked in Studio.

local fs = require("@lune/fs")
local RearViewMirrorMath = require("../src/shared/kart/RearViewMirrorMath")
local RearViewMirrorRules = require("../src/shared/kart/RearViewMirrorRules")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")

local function near(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

-- Tux's cockpit: eye anchor 0.8 up, a little behind the kart's middle (kart-local, -Z forward).
local SEAT = { x = 0, y = 0.8, z = 0.1 }

return {
	{
		name = "floating mirror: compact 0.32 x 0.11 at HeadScale 0.3, in front of and above the eye, no stalk",
		fn = function()
			local p = RearViewMirrorRules.floatingPlacement(SEAT, 0.30)
			near(p.width, 0.32, 1e-9, "width")
			near(p.height, 0.11, 1e-9, "height")
			near(p.pos.x, SEAT.x, 1e-9, "centred on the driver")
			assert(p.pos.z < SEAT.z - 0.5, "well ahead of the eye")
			assert(p.pos.y > SEAT.y + 0.2, "above the level gaze")
			near(p.look.x * p.look.x + p.look.y * p.look.y + p.look.z * p.look.z, 1, 1e-9, "unit look")
			assert(p.look.y > 0 and p.look.z < 0, "the glass is up and forward of the eye")
			-- Top-centre of the view, out of the road sightline: clearly above the horizon, not at the horizon.
			local elevation = RearViewMirrorRules.elevationDeg(SEAT, 0.30)
			assert(elevation >= 15 and elevation <= 40, "above the upper horizon: " .. elevation)
			-- Nothing but the glass is described: there is no housing / stalk / anchor field at all.
			for key in p :: any do
				assert(key == "pos" or key == "look" or key == "width" or key == "height", "unexpected field " .. key)
			end
			assert((RearViewMirrorRules :: any).computeMount == nil, "the stalk mount is gone")
			assert((RearViewMirrorRules :: any).STALK_THICKNESS == nil, "no stalk constant")
			assert((RearViewMirrorRules :: any).isEligible == nil, "every VR driver gets the mirror, no kart list")
		end,
	},
	{
		name = "floating mirror scales with HeadScale so it keeps its apparent size",
		fn = function()
			local small = RearViewMirrorRules.floatingPlacement(SEAT, 0.22)
			local big = RearViewMirrorRules.floatingPlacement(SEAT, 0.45)
			near(small.width, 0.32 * 0.22 / 0.30, 1e-9, "narrow at 0.22")
			near(big.width, 0.32 * 0.45 / 0.30, 1e-9, "wide at 0.45")
			near(
				RearViewMirrorRules.elevationDeg(SEAT, 0.22),
				RearViewMirrorRules.elevationDeg(SEAT, 0.45),
				1e-6,
				"same angle in the view at any scale"
			)
			assert(RearViewMirrorRules.CANVAS_WIDTH == 320 and RearViewMirrorRules.CANVAS_HEIGHT == 112, "Quest canvas")
		end,
	},
	{
		name = "the mirror exists only for a VR player, whatever the setting says",
		fn = function()
			for _, mode in { "on", "vr_only" } do
				assert(RearViewMirrorRules.isLiveFeedActive(mode :: any, true), mode .. " + headset = live")
				assert(
					not RearViewMirrorRules.isLiveFeedActive(mode :: any, false),
					mode .. " without a headset = none"
				)
			end
			assert(not RearViewMirrorRules.isLiveFeedActive("off", true), "Off removes it in VR too")
			assert(not RearViewMirrorRules.isLiveFeedActive("off", false), "Off")
		end,
	},
	{
		name = "mirror client source: SurfaceGui in PlayerGui with an Adornee, explicit camera, no stalk, local-only",
		fn = function()
			local source = fs.readFile("src/client/kart/RearViewMirror.lua")
			assert(string.find(source, "gui.Parent = playerGui", 1, true) ~= nil, "SurfaceGui lives in PlayerGui")
			assert(string.find(source, "gui.Adornee = glass", 1, true) ~= nil, "Adornee = glass part")
			assert(string.find(source, "gui.LightInfluence = 0", 1, true) ~= nil, "LightInfluence 0")
			assert(string.find(source, "Enum.SurfaceGuiSizingMode.FixedSize", 1, true) ~= nil, "FixedSize")
			assert(string.find(source, "viewport.CurrentCamera = camera", 1, true) ~= nil, "explicit camera")
			assert(
				string.find(source, "Ambient", 1, true) ~= nil and string.find(source, "LightColor", 1, true) ~= nil,
				"lit"
			)
			assert(string.find(source, "gui.Parent = glass", 1, true) == nil, "never parented under Workspace")
			assert(
				string.find(string.lower(source), "stalk", 1, true) == nil
					or string.find(source, "no stalk", 1, true) ~= nil,
				"no stalk"
			)
			assert(string.find(source, 'Instance.new("MirrorStalk")', 1, true) == nil, "no stalk part")
			assert(string.find(source, "attachHousing", 1, true) == nil, "no kart-attached housing")
			assert(
				string.find(source, "RearViewMirrorRules.isLiveFeedActive(mode, vrActive)", 1, true) ~= nil,
				"VR gate"
			)
			local presentation = fs.readFile("src/client/kart/KartPresentation.lua")
			assert(string.find(presentation, "RearViewMirror", 1, true) == nil, "karts never carry a mirror part")
		end,
	},
	{
		name = "mirror feed budget: capped largest track parts, 140 studs, 15-20 Hz, throttled clone slices",
		fn = function()
			assert(RearViewMirrorMath.PROXY_RANGE == 140, "140 studs")
			assert(RearViewMirrorMath.UPDATE_HZ >= 15 and RearViewMirrorMath.UPDATE_HZ <= 20, "15-20 Hz")
			assert(RearViewMirrorMath.MAX_TRACK_PARTS <= 3000, "Quest-sized part cap")
			assert(RearViewMirrorMath.BUILD_PARTS_PER_SLICE <= 120, "clone slice per frame stays small")
			local sizes = { 1, 40, 5, 40, 22, 3, 90 }
			local order = RearViewMirrorMath.pickLargest(sizes, 4)
			assert(#order == 4, "capped")
			assert(order[1] == 7 and order[2] == 2 and order[3] == 4 and order[4] == 5, "largest first, ties by order")
			assert(#RearViewMirrorMath.pickLargest(sizes, 100) == #sizes, "a cap above the count keeps everything")
			-- A join with many karts in range builds only a few proxies per refresh.
			local live: { [string]: boolean } = {}
			local registry = RearViewMirrorMath.newRegistry() :: RearViewMirrorMath.Registry<boolean>
			local wanted: { [string]: boolean } = {}
			for i = 1, 10 do
				wanted["k" .. i] = true
			end
			local function create(id: string): boolean?
				live[id] = true
				return true
			end
			local function destroy(id: string, _: boolean)
				live[id] = nil
			end
			local created = RearViewMirrorMath.sync(
				registry,
				wanted,
				create,
				destroy,
				RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH
			)
			assert(created == RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH, "only a few per refresh")
			for _ = 1, 10 do
				RearViewMirrorMath.sync(
					registry,
					wanted,
					create,
					destroy,
					RearViewMirrorMath.MAX_NEW_PROXIES_PER_REFRESH
				)
			end
			assert(registry.count == 10, "all built over a few refreshes")
			RearViewMirrorMath.clear(registry, destroy)
			assert(next(live) == nil, "clean teardown")
		end,
	},
	{
		name = "rear camera looks straight back along the chassis with its up vector",
		fn = function()
			local basis = RearViewMirrorMath.rearCameraBasis({ x = 0, y = 0, z = -1 }, { x = 0, y = 1, z = 0 })
			near(basis.look.z, 1, 1e-9, "looks back (+Z when the kart faces -Z)")
			near(basis.up.y, 1, 1e-9, "road up")
			near(basis.right.x, -1, 1e-9, "a proper camera: right = look x up")
			near(basis.back.z, -1, 1e-9, "back axis is the chassis look")
			assert(RearViewMirrorMath.handedness(basis) == 1, "right-handed, safe for Camera.CFrame")
		end,
	},
	{
		name = "inverted gravity turns the mirror view upside-down with the kart",
		fn = function()
			-- Kart on a loop ceiling: facing -Z with its roof down.
			local basis = RearViewMirrorMath.rearCameraBasis({ x = 0, y = 0, z = -1 }, { x = 0, y = -1, z = 0 })
			near(basis.up.y, -1, 1e-9, "camera up follows the chassis, not world up")
			near(basis.look.z, 1, 1e-9, "still straight back")
			assert(RearViewMirrorMath.handedness(basis) == 1, "still right-handed")
			-- A banked wall ride: forward along +X, up along +Z.
			local wall = RearViewMirrorMath.rearCameraBasis({ x = 1, y = 0, z = 0 }, { x = 0, y = 0, z = 1 })
			near(wall.look.x, -1, 1e-9, "back along -X")
			near(wall.up.z, 1, 1e-9, "wall-up")
			assert(RearViewMirrorMath.handedness(wall) == 1, "right-handed on a wall")
		end,
	},
	{
		name = "the flipped picture shows the kart's right on the glass's right, on any surface",
		fn = function()
			local function chassisRight(
				look: RearViewMirrorMath.Vec3,
				up: RearViewMirrorMath.Vec3
			): RearViewMirrorMath.Vec3
				return {
					x = look.y * up.z - look.z * up.y,
					y = look.z * up.x - look.x * up.z,
					z = look.x * up.y - look.y * up.x,
				}
			end
			for _, pose in
				{
					{ look = { x = 0, y = 0, z = -1 }, up = { x = 0, y = 1, z = 0 } },
					{ look = { x = 0, y = 0, z = -1 }, up = { x = 0, y = -1, z = 0 } },
					{ look = { x = 1, y = 0, z = 0 }, up = { x = 0, y = 0, z = 1 } },
				}
			do
				local basis = RearViewMirrorMath.rearCameraBasis(pose.look, pose.up)
				local right = chassisRight(pose.look, pose.up)
				assert(RearViewMirrorMath.imageIsMirrored(basis, right, true), "flipped feed is a true mirror")
				assert(not RearViewMirrorMath.imageIsMirrored(basis, right, false), "an unflipped rear camera is not")
			end
		end,
	},
	{
		name = "only karts and projectiles behind the mirror within range are drawn",
		fn = function()
			local back = { x = 0, y = 0, z = 1 }
			assert(RearViewMirrorMath.inRange({ x = 3, y = 0, z = 40 }, back, false), "40 studs behind")
			assert(RearViewMirrorMath.inRange({ x = 0, y = 2, z = 139 }, back, false), "just inside 140")
			assert(not RearViewMirrorMath.inRange({ x = 0, y = 0, z = 141 }, back, false), "just outside 140")
			assert(RearViewMirrorMath.inRange({ x = 0, y = 0, z = 155 }, back, true), "hysteresis keeps a proxy")
			assert(not RearViewMirrorMath.inRange({ x = 0, y = 0, z = 165 }, back, true), "but not forever")
			assert(not RearViewMirrorMath.inRange({ x = 0, y = 0, z = -40 }, back, false), "ahead of the kart")
			assert(RearViewMirrorMath.inRange({ x = 2, y = 0, z = -2 }, back, false), "alongside")
		end,
	},
	{
		name = "proxy updates are throttled to the mirror rate",
		fn = function()
			local throttle = RearViewMirrorMath.newThrottle(25)
			assert(RearViewMirrorMath.advance(throttle, 1 / 60), "first frame always refreshes")
			local ticks = 0
			for _ = 1, 600 do -- 10 s at 60 fps
				if RearViewMirrorMath.advance(throttle, 1 / 60) then
					ticks += 1
				end
			end
			assert(ticks >= 245 and ticks <= 255, string.format("25 Hz over 10 s, got %d", ticks))
			-- A frame hitch gives one refresh, not a catch-up burst.
			assert(RearViewMirrorMath.advance(throttle, 2.0), "long frame refreshes once")
			assert(not RearViewMirrorMath.advance(throttle, 0.001), "and the next tiny frame does not")
			RearViewMirrorMath.resetThrottle(throttle)
			assert(RearViewMirrorMath.advance(throttle, 0.0), "a reset feed refreshes immediately")
		end,
	},
	{
		name = "proxy registry builds, retires and clears without leaking",
		fn = function()
			local live: { [string]: boolean } = {}
			local function create(id: string): boolean?
				if id == "unbuildable" then
					return nil
				end
				live[id] = true
				return true
			end
			local function destroy(id: string, _: boolean)
				assert(live[id], "destroyed twice: " .. id)
				live[id] = nil
			end
			local registry = RearViewMirrorMath.newRegistry() :: RearViewMirrorMath.Registry<boolean>
			local created, destroyed =
				RearViewMirrorMath.sync(registry, { a = true, b = true, unbuildable = true }, create, destroy)
			assert(created == 2 and destroyed == 0 and registry.count == 2, "two built, the broken one retried later")
			created, destroyed = RearViewMirrorMath.sync(registry, { b = true, c = true }, create, destroy)
			assert(created == 1 and destroyed == 1 and registry.count == 2, "a left range, c entered")
			assert(live.a == nil and live.b and live.c, "only b and c are alive")
			created, destroyed = RearViewMirrorMath.sync(registry, { b = true, c = true }, create, destroy)
			assert(created == 0 and destroyed == 0, "a steady state builds nothing")
			assert(RearViewMirrorMath.clear(registry, destroy) == 2 and registry.count == 0, "clear retires all")
			assert(next(live) == nil, "nothing left behind")
		end,
	},
	{
		name = "toggling the mode or the headset mid-race builds and tears down the feed without leaks",
		fn = function()
			local worldModels = 0
			local active = false
			local function apply(mode: SettingsSchema.RearViewMirrorMode, vr: boolean)
				local want = RearViewMirrorRules.isLiveFeedActive(mode, vr)
				if want and not active then
					worldModels += 1
					active = true
				elseif not want and active then
					worldModels -= 1
					active = false
				end
			end
			for _ = 1, 40 do
				apply("on", true)
				assert(worldModels == 1, "on + headset = live feed")
				apply("on", true) -- a steady frame does not rebuild
				assert(worldModels == 1, "idempotent")
				apply("off", true)
				assert(worldModels == 0, "off tears it down")
				apply("on", false)
				assert(worldModels == 0, "no headset: never built")
				apply("vr_only", true)
				assert(worldModels == 1, "VR Only with a headset is live")
				apply("vr_only", false)
				assert(worldModels == 0, "headset removed")
			end
			assert(worldModels == 0 and not active, "no WorldModel left after 40 toggle cycles")
		end,
	},
	{
		name = "track proxy drops collision, invisible and tiny parts",
		fn = function()
			assert(RearViewMirrorMath.keepTrackPart(0, 12, false), "a road piece")
			assert(not RearViewMirrorMath.keepTrackPart(0, 12, true), "collision folder")
			assert(not RearViewMirrorMath.keepTrackPart(1, 12, false), "invisible")
			assert(not RearViewMirrorMath.keepTrackPart(0, 0.1, false), "tiny decal-sized part")
			assert(not RearViewMirrorMath.keepTrackPart(0, 1.5, false), "small scenery detail")
		end,
	},
	{
		name = "Rear-View Mirror setting defaults to On and persists each mode",
		fn = function()
			assert(SettingsSchema.defaults().graphics.rearViewMirror == "on", "default On")
			for _, mode in SettingsSchema.REAR_VIEW_MIRROR_ORDER do
				local saved = SettingsSchema.sanitize({ graphics = { rearViewMirror = mode } })
				assert(saved.graphics.rearViewMirror == mode, "kept " .. mode)
				assert(
					SettingsSchema.sanitize(saved).graphics.rearViewMirror == mode,
					"stable on the next load: " .. mode
				)
			end
			assert(
				SettingsSchema.sanitize({ graphics = { rearViewMirror = "sideways" } }).graphics.rearViewMirror == "on",
				"junk"
			)
			assert(
				SettingsSchema.sanitize({ graphics = { rearViewMirror = 3 } }).graphics.rearViewMirror == "on",
				"wrong type"
			)
			assert(SettingsSchema.sanitize({}).graphics.rearViewMirror == "on", "missing -> default")
			assert(SettingsSchema.getRearViewMirrorLabel("on") == "On", "label")
			assert(SettingsSchema.getRearViewMirrorLabel("vr_only") == "VR Only", "label")
			assert(SettingsSchema.getRearViewMirrorLabel("off") == "Off", "label")
		end,
	},
	{
		name = "graphics presets leave the mirror choice alone",
		fn = function()
			local off = SettingsSchema.defaultGraphics()
			off.rearViewMirror = "off"
			for level = 1, SettingsSchema.GFX_LEVEL_COUNT do
				assert(SettingsSchema.applyGfxLevel(off, level).rearViewMirror == "off", "level " .. level)
			end
			local vrOnly = SettingsSchema.defaultGraphics()
			vrOnly.rearViewMirror = "vr_only"
			assert(
				SettingsSchema.matchGfxLevel(vrOnly) == SettingsSchema.matchGfxLevel(SettingsSchema.defaultGraphics()),
				"not a preset field"
			)
		end,
	},
}
