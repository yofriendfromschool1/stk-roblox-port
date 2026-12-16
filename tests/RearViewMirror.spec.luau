--!strict
-- tests/RearViewMirror.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart physical rear-view mirror (docs/divergences.md "Rear-view mirror"): which karts get one, where it sits, the
-- rear camera, the Rear-View Mirror setting and the update throttle / proxy cleanup. Pure modules only: the Roblox
-- glue (SurfaceGui / ViewportFrame) is checked in Studio.

local RearViewMirrorMath = require("../src/shared/kart/RearViewMirrorMath")
local RearViewMirrorRules = require("../src/shared/kart/RearViewMirrorRules")
local SettingsSchema = require("../src/shared/settings/SettingsSchema")

local function near(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

local FOUR_WHEELS: RearViewMirrorRules.KartFacts = { wheelPartCount = 4, hasBody = true }

-- A Tux-sized open kart: eye 0.2 behind the middle, wheel 0.5 ahead of the eye.
local function openKartInput(): RearViewMirrorRules.MountInput
	return {
		seat = { x = 0, y = 0.8, z = 0.1 },
		wheel = { x = 0, y = 0.52, z = -0.4 },
		boundsMin = { x = -0.45, y = 0, z = -0.8 },
		boundsMax = { x = 0.45, y = 0.78, z = 0.85 },
	}
end

return {
	{
		name = "physical karts get a mirror",
		fn = function()
			for _, id in { "tux", "pidgin", "old-car", "formula-car", "addon_old_car", "addon_formula_car", "nolok" } do
				assert(RearViewMirrorRules.isEligible(id, nil), id .. " has a chassis and wheels")
				assert(RearViewMirrorRules.isEligible(id, FOUR_WHEELS), id .. " with a four-wheel model")
			end
		end,
	},
	{
		name = "novelty models without a chassis never get one",
		fn = function()
			for _, id in
				{
					"the-black-hole",
					"the-black-hole--big-",
					"astro-earth",
					"rollingbasketball",
					"default-cube",
					"default-cube-v2",
					"silly-glorbo",
					"addon_the_black_hole",
					"addon_astro_earth",
					"addon_default_cube_v2",
					"addon_rollingbasketball",
					"addon_silly_glorbo",
				}
			do
				assert(not RearViewMirrorRules.isEligible(id, nil), id .. " is not a vehicle")
				assert(not RearViewMirrorRules.isEligible(id, FOUR_WHEELS), id .. " stays excluded despite wheel parts")
			end
		end,
	},
	{
		name = "a model without wheels or a body is not a physical kart",
		fn = function()
			assert(
				not RearViewMirrorRules.isEligible("addon_some_orb", { wheelPartCount = 0, hasBody = true }),
				"no wheels"
			)
			assert(
				not RearViewMirrorRules.isEligible("addon_some_orb", { wheelPartCount = 1, hasBody = true }),
				"one wheel"
			)
			assert(
				not RearViewMirrorRules.isEligible("addon_some_orb", { wheelPartCount = 4, hasBody = false }),
				"no body"
			)
			assert(
				RearViewMirrorRules.isEligible("addon_some_orb", { wheelPartCount = 4, hasBody = true }),
				"four wheels"
			)
			assert(not RearViewMirrorRules.isEligible("gnu", nil), "a built-in kart with no wheel meshes")
		end,
	},
	{
		name = "the override table beats both the exclusion list and the model facts",
		fn = function()
			local noWheels: RearViewMirrorRules.KartFacts = { wheelPartCount = 0, hasBody = true }
			local overrides = { ["the-black-hole"] = true, ["mini-tank-1"] = false }
			assert(RearViewMirrorRules.isEligible("addon_the_black_hole", noWheels, overrides), "forced on")
			assert(not RearViewMirrorRules.isEligible("addon_mini_tank_1", FOUR_WHEELS, overrides), "forced off")
			assert(RearViewMirrorRules.isEligible("tux", noWheels, { tux = true }), "beats the model facts")
			assert(not RearViewMirrorRules.isEligible("tux", FOUR_WHEELS, { tux = false }), "and a physical kart")
			assert(table.isfrozen(RearViewMirrorRules.OVERRIDES), "the shipped table is data")
			assert(RearViewMirrorRules.normalizeId("Addon_Old_Car") == "old-car", "id normalisation")
			assert(RearViewMirrorRules.normalizeId("the-black-hole--big-") == "the-black-hole--big-", "kept")
		end,
	},
	{
		name = "mirror mounts above and ahead of the wheel, centred, angled at the eye",
		fn = function()
			local input = openKartInput()
			local mount = RearViewMirrorRules.computeMount(input)
			assert(not mount.enclosed, "an open kart")
			near(mount.pos.x, input.seat.x, 1e-6, "centred on the driver")
			assert(mount.pos.y > input.seat.y, "above the eye line")
			local halfHead = RearViewMirrorRules.GLASS_HEIGHT * 0.5 + RearViewMirrorRules.HOUSING_PAD
			assert(
				mount.pos.y - halfHead > input.wheel.y + 0.26 or mount.pos.z <= input.wheel.z - 0.26 - halfHead,
				"clear of the wheel rim and the driver's hands"
			)
			assert(mount.pos.z <= input.seat.z - RearViewMirrorRules.MIN_FORWARD_OF_EYE + 1e-6, "ahead of the eye")
			assert(mount.pos.z >= input.boundsMin.z, "inside the kart's nose")
			-- Look vector runs from the eye through the glass (forward and slightly up).
			near(math.sqrt(mount.look.x ^ 2 + mount.look.y ^ 2 + mount.look.z ^ 2), 1, 1e-6, "unit look")
			assert(mount.look.z < -0.8 and mount.look.y > 0 and mount.look.y < 0.4, "forward, a little up")
			-- The stalk stands on the cowl below the head.
			assert(mount.stalkAnchorY < mount.pos.y, "stalk goes down on an open kart")
		end,
	},
	{
		name = "a mirror never pokes through the roof of a cabin and hangs from it",
		fn = function()
			local input = openKartInput()
			input.boundsMax = { x = 0.5, y = 1.1, z = 0.9 } -- a roof above the eye
			local mount = RearViewMirrorRules.computeMount(input)
			assert(mount.enclosed, "roof above the eye marks an enclosed cabin")
			local halfHead = RearViewMirrorRules.GLASS_HEIGHT * 0.5 + RearViewMirrorRules.HOUSING_PAD
			assert(mount.pos.y + halfHead <= input.boundsMax.y, "head stays inside the roof line")
			near(mount.stalkAnchorY, input.boundsMax.y, 1e-6, "stalk reaches the roof")
			local forced = RearViewMirrorRules.computeMount({
				seat = input.seat,
				wheel = input.wheel,
				boundsMin = input.boundsMin,
				boundsMax = openKartInput().boundsMax,
				enclosed = true,
			})
			assert(forced.enclosed, "an explicit enclosed flag (old-car) is honoured")
		end,
	},
	{
		name = "the mount stays inside a short kart's nose",
		fn = function()
			local input = openKartInput()
			input.boundsMin = { x = -0.3, y = 0, z = -0.35 }
			input.wheel = { x = 0, y = 0.5, z = -0.3 }
			local mount = RearViewMirrorRules.computeMount(input)
			assert(mount.pos.z >= input.boundsMin.z + RearViewMirrorRules.FRONT_MARGIN - 1e-6, "not past the nose")
			assert(mount.pos.z <= input.seat.z - 0.2 + 1e-6, "not behind the eye")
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
			assert(RearViewMirrorMath.inRange({ x = 0, y = 2, z = 179 }, back, false), "just inside 180")
			assert(not RearViewMirrorMath.inRange({ x = 0, y = 0, z = 181 }, back, false), "just outside 180")
			assert(RearViewMirrorMath.inRange({ x = 0, y = 0, z = 190 }, back, true), "hysteresis keeps a proxy")
			assert(not RearViewMirrorMath.inRange({ x = 0, y = 0, z = 205 }, back, true), "but not forever")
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
		name = "toggling the mode mid-race builds and tears down the feed without leaks",
		fn = function()
			local worldModels = 0
			local function build()
				worldModels += 1
			end
			local function teardown()
				worldModels -= 1
			end
			local active = false
			local function apply(mode: SettingsSchema.RearViewMirrorMode, vr: boolean)
				local want = RearViewMirrorRules.isLiveFeedActive(mode, vr)
				if want and not active then
					build()
					active = true
				elseif not want and active then
					teardown()
					active = false
				end
			end
			for _ = 1, 40 do
				apply("on", false)
				assert(worldModels == 1, "on = live feed")
				apply("on", false) -- a steady frame does not rebuild
				assert(worldModels == 1, "idempotent")
				apply("off", false)
				assert(worldModels == 0, "off tears it down")
				apply("vr_only", false)
				assert(worldModels == 0, "VR Only without a headset stays static")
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
