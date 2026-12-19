--!strict
-- tests/AddonVisualGaps.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Add-on visual / gameplay gaps: pre-serialized alpha SurfaceAppearance, UV-scroll plan, add-on zippers and movers,
-- shadow-friendly ambient.

local serde = require("@lune/serde")

local AddonAppearance = require("../src/shared/addons/AddonAppearance")
local AddonImage = require("../src/shared/addons/AddonImage")
local AddonVisualPlan = require("../src/shared/addons/AddonVisualPlan")
local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")
local TrackEnvironmentMath = require("../src/shared/track/TrackEnvironmentMath")
local TrackRegistry = require("../src/shared/track/TrackRegistry")
local UvScrollPlan = require("../src/shared/addons/UvScrollPlan")

local resolver = {
	load = function()
		return nil
	end,
} :: any

local FORBIDDEN = { ColorMap = true, NormalMap = true, MetalnessMap = true, RoughnessMap = true, AlphaMode = true }

-- A mesh stand-in that records every property write, so a Plugin-only SurfaceAppearance write is caught.
local function recordingMesh(): (any, { string })
	local writes: { string } = {}
	local store: { [string]: any } = {}
	local mesh = setmetatable({}, {
		__index = function(_, key)
			return store[key]
		end,
		__newindex = function(_, key, value)
			table.insert(writes, tostring(key))
			store[key] = value
		end,
	})
	return mesh, writes
end

local function flatWorld(materialName: string): KartSolver.WorldQuery
	return {
		raycast = function(origin, dir, length)
			if math.abs(dir.y) < 1e-9 then
				return nil
			end
			local t = (0 - origin.y) / dir.y
			if t >= 0 and t <= length then
				return {
					distance = t,
					point = { x = origin.x + dir.x * t, y = 0, z = origin.z + dir.z * t },
					normal = { x = 0, y = 1, z = 0 },
					materialName = materialName,
				}
			end
			return nil
		end,
		sweepChassis = nil,
		checkChassisOverlap = nil,
	}
end

return {
	{
		name = "AddonAppearance reparents the pre-serialized SurfaceAppearance as-is and writes no map properties",
		fn = function()
			local plan = AddonVisualPlan.build({ TextureImageId = "123", AlphaMode = 1, DoubleSided = true }, resolver)
			local mesh, writes = recordingMesh()
			local preBaked = { ClassName = "SurfaceAppearance", Parent = nil }
			local covered = AddonAppearance.apply(mesh, plan, preBaked)
			assert(covered, "a pre-baked appearance counts as textured")
			assert(preBaked.Parent == mesh, "the offline SurfaceAppearance is reparented onto the hydrated mesh")
			assert(mesh.TextureID == nil, "TextureID stays untouched when the SurfaceAppearance carries the ColorMap")
			assert(mesh.DoubleSided == true, "double sided applied for fences / leaves")
			for _, name in writes do
				assert(not FORBIDDEN[name], "plugin-only property written: " .. name)
			end
		end,
	},
	{
		name = "AddonAppearance keeps MeshPart.TextureID for opaque meshes",
		fn = function()
			local plan = AddonVisualPlan.build({ TextureImageId = "77" }, resolver)
			local mesh = recordingMesh()
			assert(AddonAppearance.apply(mesh, plan, nil), "opaque mesh textured")
			assert(mesh.TextureID == "rbxassetid://77", "TextureID set from the Image id")
			assert(mesh.DoubleSided == false, "opaque meshes stay single sided")
		end,
	},
	{
		name = "zipper attribute asks for a glowing material",
		fn = function()
			assert(AddonVisualPlan.build({ Zipper = true }, resolver).glow, "zipper glows")
			assert(not AddonVisualPlan.build({}, resolver).glow, "ordinary surface does not")
		end,
	},
	{
		name = "UvScrollPlan scrolls a flat banner and refuses a solid cube",
		fn = function()
			local banner = UvScrollPlan.build({ x = 60, y = 6, z = 0.2 }, 2, 0.3, -1, 0)
			assert(banner ~= nil, "flat quad qualifies")
			local plan = banner :: UvScrollPlan.Plan
			assert(plan.faces[1] == "Front" and plan.faces[2] == "Back", "broad faces of a thin-Z quad")
			assert(plan.tilesLong == 2 and plan.tilesShort == 1, "repeats follow the UV span")
			assert(plan.speedLong == -1 and plan.speedShort == 0, "dx scrolls along the long (U) axis")
			assert(UvScrollPlan.build({ x = 4, y = 4, z = 4 }, 0, 0, 0, 0.35) == nil, "a 3D cube is not a flat banner")
			assert(UvScrollPlan.build({ x = 10, y = 0.1, z = 10 }, 1, 1, 0, 0) == nil, "no scroll, no plan")
			local o1 = UvScrollPlan.labelOffset(-1, 2, 0.25)
			assert(o1 >= -1 and o1 < -0.5, "offset stays within one tile of the resting position")
			assert(
				math.abs(UvScrollPlan.labelOffset(-1, 2, 0) - UvScrollPlan.labelOffset(-1, 2, 1)) < 1e-9,
				"loops each second"
			)
		end,
	},
	{
		name = "add-on JSON materials register and a zipper pad boosts the kart like a built-in track",
		fn = function()
			local data = serde.decode(
				"json",
				[[{
				"trackId":"addon_zipdemo","name":"Zip Demo","voidResetYMeters":-50,"defaultLaps":2,
				"startTransforms":[{"slot":0,"pos":{"x":0,"y":0,"z":0},"yawRad":0},{"slot":1,"pos":{"x":1,"y":0,"z":0},"yawRad":0}],
				"minimapBounds":{"minX":0,"maxX":1,"minZ":0,"maxZ":1,"range":1},
				"drivelineQuadCenters":[{"x":0,"y":0,"z":0}],"checkpoints":[],"items":[],
				"materials":{"zipper.png":{"isZipper":true,"zipperDuration":1.2,"zipperMaxSpeedIncrease":10.0,
					"zipperFadeOutTime":0.3,"zipperSpeedGain":3.0,"zipperEngineForce":250.0,"zipperMinSpeed":-1.0}},
				"trackObjects":[{"id":"FlyingCube","kind":"mover","shape":"box","half":[1,1,1],"center":[0,0,0],
					"pos":[0,50,0],"hpr":[0,0,0],"scale":[2,2,2],"fps":25.0,"explode":true,"curves":[]}]
			}]]
			)
			assert(TrackRegistry.registerDynamic(data), "add-on track registered")
			local cfg = TrackRegistry.get("addon_zipdemo")
			assert(#cfg.trackObjects == 1 and cfg.trackObjects[1].id == "FlyingCube", "movers reach the track config")
			SurfaceMaterials.setActive("addon_zipdemo")
			local mat = SurfaceMaterials.get("zipper.png")
			assert(mat.isZipper and math.abs(mat.zipperDuration - 1.2) < 1e-6, "zipper parameters survive JSON")

			local profile = KartTuning.buildProfile("medium", "best")
			local state = KartSolver.createState(profile, { x = 0, y = 0.291, z = 0 }, 0)
			local world = flatWorld("zipper.png")
			local input: KartSolver.KartInput = { accel = 1, brake = false, steer = 0, drift = false }
			for _ = 1, 3 do
				KartSolver.step(state, input, world, FixedStep.FIXED_DT)
			end
			SurfaceMaterials.setActive("sandtrack")
			assert(
				state.maxSpeedState.currentMaxSpeed > profile.maxSpeed,
				string.format(
					"zipper raised the cap above %.2f, got %.2f",
					profile.maxSpeed,
					state.maxSpeedState.currentMaxSpeed
				)
			)
			TrackRegistry.unregisterDynamic("addon_zipdemo")
		end,
	},
	{
		name = "shadow lighting: bright STK ambient is dimmed only while shadows are on",
		fn = function()
			local bright = { 230, 220, 210 }
			assert(TrackEnvironmentMath.shadowAmbient(bright, false) == bright, "shadows off: STK ambient untouched")
			local dimmed = TrackEnvironmentMath.shadowAmbient(bright, true)
			assert(
				math.max(dimmed[1], dimmed[2], dimmed[3]) <= TrackEnvironmentMath.SHADOW_AMBIENT_PEAK + 1e-9,
				"peak capped"
			)
			assert(math.abs(dimmed[1] / dimmed[2] - bright[1] / bright[2]) < 1e-9, "hue preserved")
			local dark = { 40, 50, 60 }
			assert(TrackEnvironmentMath.shadowAmbient(dark, true) == dark, "already-dark ambient untouched")
		end,
	},
	{
		name = "AddonImage still resolves decal wrappers (unchanged path)",
		fn = function()
			assert(AddonImage.resolve(resolver, nil) == "", "nil decal -> empty url")
		end,
	},
	{
		name = "AddonAppearance.applyKart preserves textured parts and applies vertex/flat colors",
		fn = function()
			local mockColor3 = {
				new = function(r: number, g: number, b: number)
					return string.format("rgb(%.3f,%.3f,%.3f)", r, g, b)
				end,
				fromRGB = function(r: number, g: number, b: number)
					return string.format("rgb(%d,%d,%d)", r, g, b)
				end,
			}
			local smooth = "SmoothPlastic"

			local texturedPlan = AddonVisualPlan.build({ TextureImageId = "77" }, resolver)
			local texturedMesh = recordingMesh()
			local originalColor = mockColor3.fromRGB(180, 180, 180)
			texturedMesh.Color = originalColor
			assert(
				AddonAppearance.applyKart(texturedMesh, texturedPlan, mockColor3, smooth),
				"textured kart part returns true"
			)
			assert(texturedMesh.TextureID == "rbxassetid://77", "TextureID set for textured kart part")
			assert(texturedMesh.Color == originalColor, "textured kart part Color stays untouched")

			local vcolPlan =
				AddonVisualPlan.build({ VertexColors = true, FlatR = 255, FlatG = 255, FlatB = 255 }, resolver)
			local vcolMesh = recordingMesh()
			assert(
				not AddonAppearance.applyKart(vcolMesh, vcolPlan, mockColor3, smooth),
				"vertex-colored kart part returns false"
			)
			assert(vcolMesh.TextureID == "", "untextured vertex-colored kart part clears TextureID")
			assert(vcolMesh.Color == mockColor3.new(1, 1, 1), "vertex-colored kart part uses white multiplier")
			assert(vcolMesh.Material == smooth, "vertex-colored kart part uses SmoothPlastic")

			local darkPlan = AddonVisualPlan.build({ FlatR = 0, FlatG = 0, FlatB = 0 }, resolver)
			local darkMesh = recordingMesh()
			assert(
				not AddonAppearance.applyKart(darkMesh, darkPlan, mockColor3, smooth),
				"flat-colored kart part returns false"
			)
			assert(darkMesh.TextureID == "", "flat-colored kart part clears TextureID")
			assert(
				darkMesh.Color == mockColor3.fromRGB(0, 0, 0),
				"flat-colored dark kart part stays black, never white"
			)
			assert(darkMesh.Material == smooth, "flat-colored kart part uses SmoothPlastic")
		end,
	},
	{
		name = "UvScrollPlan.textureOffset wraps cleanly in place at bridge-on-the-sea wave speed",
		fn = function()
			local tileStuds = 1180 / 18.2188 -- ~64.7683 studs/tile
			local du = 0.9
			local o0 = UvScrollPlan.textureOffset(0, du, tileStuds, 0.0)
			local o1 = UvScrollPlan.textureOffset(0, du, tileStuds, 0.5)
			assert(math.abs(o0) < 1e-6, "starts at 0")
			assert(math.abs(o1 - (0.5 * du * tileStuds)) < 1e-4, "moves at ~58.29 studs/s")
			local wrap = UvScrollPlan.textureOffset(0, du, tileStuds, 1.0 / du)
			assert(wrap < 1e-4 or math.abs(wrap - tileStuds) < 1e-4, "wraps seamlessly after 1/du s")
			local neg = UvScrollPlan.textureOffset(-10.0, -du, tileStuds, 0.25)
			assert(neg >= 0 and neg < tileStuds, "negative base/speed wraps into [0, tileStuds)")
		end,
	},
}
