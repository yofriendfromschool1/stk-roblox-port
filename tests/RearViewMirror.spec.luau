--!strict
-- tests/RearViewMirror.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The VR mirrors' shared maths (rear camera, flip, range, throttle, proxy cleanup) and their client source. Their
-- placement is in VROverhaul.spec. The Roblox glue (SurfaceGui / ViewportFrame) is checked in Studio.

local fs = require("@lune/fs")
local RearViewMirrorMath = require("../src/shared/kart/RearViewMirrorMath")

local function near(actual: number, expected: number, eps: number, msg: string)
	if math.abs(actual - expected) > eps then
		error(string.format("%s: expected %.6f, got %.6f", msg, expected, actual))
	end
end

return {
	{
		name = "mirror client source: SurfaceGui in PlayerGui, explicit camera, local-only, karts carry no mirror",
		fn = function()
			local source = fs.readFile("src/client/vr/VRMirrors.lua")
			for _, needle in
				{
					"gui.Parent = playerGui",
					"gui.Adornee = part",
					"gui.LightInfluence = 0",
					"Enum.SurfaceGuiSizingMode.FixedSize",
					"viewport.CurrentCamera = camera",
					"Ambient",
					"LightColor",
					"BUILD_PARTS_PER_SLICE",
					"SCAN_PARTS_PER_SLICE",
					"pair.proxy.CFrame = pair.src.CFrame",
				}
			do
				assert(string.find(source, needle, 1, true) ~= nil, needle)
			end
			assert(string.find(source, "Motor6D", 1, true) == nil, "stand-ins are posed by CFrame, not by joints")
			local presentation = fs.readFile("src/client/kart/KartPresentation.lua")
			assert(string.find(presentation, "VRMirrors", 1, true) == nil, "karts never carry a mirror part")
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
		name = "track proxy drops collision, invisible and tiny parts",
		fn = function()
			assert(RearViewMirrorMath.keepTrackPart(0, 12, false), "a road piece")
			assert(not RearViewMirrorMath.keepTrackPart(0, 12, true), "collision folder")
			assert(not RearViewMirrorMath.keepTrackPart(1, 12, false), "invisible")
			assert(not RearViewMirrorMath.keepTrackPart(0, 0.1, false), "tiny decal-sized part")
			assert(not RearViewMirrorMath.keepTrackPart(0, 1.5, false), "small scenery detail")
		end,
	},
}
