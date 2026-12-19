--!strict
-- tests/SpellLabRamp.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- spell-lab's climb to the top loop: a solid-slab road whose every segment joint leaves a prism for the slab's end cap.
-- The converter used to give that prism the default 0.12 depth, a box with a flat top that stands up to 0.15 above a
-- steep surface falling away behind it, with a vertical face a wheel ray meets head on (telemetry on the published
-- add-on: 136 wheel-normal jumps over 4 degrees and 123 outliers up to 82 degrees in a 9 s climb). The converter now gives
-- it ADDON_PRISM_ROAD_UPRIGHT_DEPTH (tools/stk2rbx/addon_sync.py). This builds the same ramp with each depth and drives it.

local ContactNormalFilter = require("../src/shared/sim/ContactNormalFilter")
local FixedStep = require("../src/shared/sim/FixedStep")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local Math3D = require("../src/shared/sim/Math3D")
local SurfaceMaterials = require("../src/shared/track/SurfaceMaterials")

type Vec3 = Math3D.Vec3

local SLOPE_DEG = 35.0
local SEAM_SPACING = 1.5 -- one slab end cap about every metre and a half of ramp (324 over spell-lab's 280 m)
local CAP_HEIGHT = 0.5 -- slab thickness
local HALF_WIDTH = 6.0
local SPELL_LAB_DEPTH = 0.02
local SPELL_LAB_SINK = 0.035 -- UPRIGHT_SINK_PER_DEPTH (1.75) times the depth
local CONVERTER_DEFAULT_DEPTH = 0.12

local function assertTrue(cond: boolean, label: string)
	if not cond then
		error(label, 2)
	end
end

-- Flat ground for z < 0, then a ramp rising along +z, with a cap box behind each seam: the box top is the surface at
-- the seam, so it stands above the ramp by depth * tan(slope) at its far end.
local function rampWorld(capDepth: number?, capSink: number?): KartSolver.WorldQuery
	local tan = math.tan(math.rad(SLOPE_DEG))
	local rad = math.rad(SLOPE_DEG)
	local slopeNormal = Math3D.normalize({ x = 0, y = math.cos(rad), z = -math.sin(rad) }, { x = 0, y = 1, z = 0 })
	local function surface(z: number): number
		return if z < 0 then 0 else z * tan
	end
	-- The seam whose box covers `z` (a box occupies [seam - depth, seam] under the surface at the seam), if any.
	local function boxAt(p: Vec3): number?
		if capDepth == nil or p.z < SEAM_SPACING or math.abs(p.x) > HALF_WIDTH then
			return nil
		end
		local seam = math.ceil(p.z / SEAM_SPACING) * SEAM_SPACING
		local top = surface(seam) - (capSink or 0)
		if p.z >= seam - capDepth and p.z <= seam and p.y <= top and p.y >= top - CAP_HEIGHT then
			return seam
		end
		return nil
	end
	return {
		raycast = function(origin: Vec3, dir: Vec3, length: number): KartSolver.RayHit?
			local steps = math.max(64, math.ceil(length / 0.005))
			local prev = origin
			for i = 0, steps do
				local t = length * i / steps
				local p = Math3D.add(origin, Math3D.scale(dir, t))
				local seam = boxAt(p)
				if seam ~= nil then
					local normal: Vec3 = if prev.z > seam then { x = 0, y = 0, z = 1 } else { x = 0, y = 1, z = 0 }
					return { distance = t, point = p, normal = normal, materialName = "slab.png" }
				end
				if p.y <= surface(p.z) then
					local normal: Vec3 = if p.z < 0 then { x = 0, y = 1, z = 0 } else slopeNormal
					return { distance = t, point = p, normal = normal, materialName = "slab.png" }
				end
				prev = p
			end
			return nil
		end,
	}
end

export type Run = { maxUpJump: number, maxSpeedStep: number, endZ: number, endSpeed: number, outliers: number }

-- Drives up the ramp at full throttle from 24 m/s and reports the largest per-tick chassis-up and speed changes while
-- the kart is on the ramp.
local function climb(world: KartSolver.WorldQuery): Run
	SurfaceMaterials.register("spell_lab_ramp_spec", {
		["slab.png"] = { hasGravity = true, highTireAdhesion = true, slopeGripMinDot = 0.4 },
	})
	SurfaceMaterials.setActive("spell_lab_ramp_spec")
	local kart = KartSolver.createState(KartTuning.buildProfile("medium", "best"), { x = 0, y = 0.4, z = -25 }, 0)
	kart.linVel = { x = 0, y = 0, z = 24 }
	local input: KartSolver.KartInput = { accel = 1, brake = false, steer = 0, drift = false }
	local maxUp, maxDv = 0.0, 0.0
	local outliers = 0
	local rad = math.rad(SLOPE_DEG)
	local expected: Vec3 = { x = 0, y = math.cos(rad), z = -math.sin(rad) }
	local _, prevUp = Math3D.quatBasis(kart.rot)
	local prevSpeed = kart.speed
	for _ = 1, 600 do
		KartSolver.step(kart, input, world, FixedStep.FIXED_DT)
		local _, up = Math3D.quatBasis(kart.rot)
		if kart.pos.z > 4 then
			for _, wheel in kart.wheels do
				if wheel.isInContact and wheel.contactPointWS.z > 3 then
					local dot = math.clamp(Math3D.dot(wheel.contactNormalWS, expected), -1, 1)
					if math.deg(math.acos(dot)) > 8 then
						outliers += 1
					end
				end
			end
			local dot = math.clamp(Math3D.dot(prevUp, up), -1, 1)
			maxUp = math.max(maxUp, math.deg(math.acos(dot)))
			maxDv = math.max(maxDv, math.abs(kart.speed - prevSpeed))
		end
		prevUp, prevSpeed = up, kart.speed
		if kart.pos.z > 24 then
			break
		end
	end
	SurfaceMaterials.setActive("sandtrack")
	return { maxUpJump = maxUp, maxSpeedStep = maxDv, endZ = kart.pos.z, endSpeed = kart.speed, outliers = outliers }
end

local tests = {
	{
		name = "the ramp is climbed through every seam with each cap depth",
		fn = function()
			for _, depth in { SPELL_LAB_DEPTH, CONVERTER_DEFAULT_DEPTH } do
				local run = climb(rampWorld(depth, if depth == SPELL_LAB_DEPTH then SPELL_LAB_SINK else nil))
				assertTrue(run.endZ > 20, string.format("depth %.2f reaches the top: z=%.1f", depth, run.endZ))
			end
		end,
	},
	{
		name = "thin cap prisms keep the chassis and speed as smooth as a seamless ramp",
		fn = function()
			local seamless = climb(rampWorld(nil))
			local thin = climb(rampWorld(SPELL_LAB_DEPTH, SPELL_LAB_SINK))
			assertTrue(
				thin.maxUpJump <= seamless.maxUpJump + 0.35,
				string.format("up jump %.2f vs seamless %.2f", thin.maxUpJump, seamless.maxUpJump)
			)
			assertTrue(
				thin.maxSpeedStep <= seamless.maxSpeedStep + 0.15,
				string.format("speed step %.2f vs seamless %.2f", thin.maxSpeedStep, seamless.maxSpeedStep)
			)
		end,
	},
	{
		name = "thin sunk cap prisms give no stray wheel normal where the 0.12 ones give dozens (debounce off)",
		fn = function()
			local savedHold = ContactNormalFilter.HOLD_TICKS
			ContactNormalFilter.HOLD_TICKS = 0 -- raw ray normals, as the converter fix is judged on
			local ok, err = pcall(function()
				local seamless = climb(rampWorld(nil))
				local thin = climb(rampWorld(SPELL_LAB_DEPTH, SPELL_LAB_SINK))
				local thick = climb(rampWorld(CONVERTER_DEFAULT_DEPTH))
				assertTrue(seamless.outliers == 0, "control: a seamless ramp never gives a stray normal")
				assertTrue(thick.outliers >= 30, string.format("0.12 deep caps give stray normals: %d", thick.outliers))
				assertTrue(
					thin.outliers == 0,
					string.format("thin sunk caps give stray wheel normals: %d", thin.outliers)
				)
			end)
			ContactNormalFilter.HOLD_TICKS = savedHold
			if not ok then
				error(err, 0)
			end
		end,
	},
	{
		name = "the contact normal debounce hides the stray normals the 0.12 caps would give",
		fn = function()
			local thick = climb(rampWorld(CONVERTER_DEFAULT_DEPTH))
			assertTrue(thick.outliers <= 2, string.format("stray wheel normals with the debounce: %d", thick.outliers))
		end,
	},
}

return tests
