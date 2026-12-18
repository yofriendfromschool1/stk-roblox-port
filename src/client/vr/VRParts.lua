--!strict
-- src/client/vr/VRParts.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart glue for the VR cockpit (docs/divergences.md "VR support"): client-only anchored parts for the cockpit
-- furniture and the pure layout shapes of VRCockpitLayout. Nothing here replicates.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local VRCockpitLayout = require(Shared.vr.VRCockpitLayout)

local VRParts = {}

local MATERIALS: { [string]: Enum.Material } = {
	leather = Enum.Material.Leather,
	suit = Enum.Material.Fabric,
	trim = Enum.Material.Fabric,
	wheel = Enum.Material.Leather,
	metal = Enum.Material.Metal,
	bezel = Enum.Material.Metal,
	body = Enum.Material.Plastic,
	hood = Enum.Material.Plastic,
	beam = Enum.Material.Metal,
	matte = Enum.Material.Plastic,
	stripe = Enum.Material.Metal,
}

function VRParts.color(name: string): Color3
	local c = (VRCockpitLayout.COLORS :: any)[name]
	return if c ~= nil then Color3.new(c[1], c[2], c[3]) else Color3.new(0.1, 0.1, 0.1)
end

function VRParts.vec(v: vector): Vector3
	return v :: any
end

function VRParts.new(parent: Instance, name: string, color: string?, shape: Enum.PartType?): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Shape = shape or Enum.PartType.Block
	p.Anchored = true
	p.CanCollide = false
	p.CanTouch = false
	p.CanQuery = false
	p.CastShadow = false
	p.Massless = true
	p.Locked = true
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	if color ~= nil then
		p.Color = VRParts.color(color)
		p.Material = MATERIALS[color] or Enum.Material.Plastic
	end
	p.Parent = parent
	return p
end

-- CFrame of a layout box, kart-local.
function VRParts.boxCFrame(b: VRCockpitLayout.Box): CFrame
	return CFrame.fromMatrix(VRParts.vec(b.center), VRParts.vec(b.x), VRParts.vec(b.y), VRParts.vec(b.z))
end

-- A screen part: its Front face (where a SurfaceGui sits) looks along the plane's normal.
function VRParts.planeCFrame(plane: VRCockpitLayout.Plane): CFrame
	local right, up, normal = VRParts.vec(plane.right), VRParts.vec(plane.up), VRParts.vec(plane.normal)
	return CFrame.fromMatrix(VRParts.vec(plane.center), -right, up, -normal)
end

-- A pool of rounded segments (cylinder + ball joint), for the gloves, sleeves and drawn wheel.
export type Segments = {
	folder: Folder,
	rods: { Part },
	joints: { [number]: Part? },
	sizes: { Vector3 },
}

function VRParts.newSegments(parent: Instance, name: string): Segments
	local folder = Instance.new("Folder")
	folder.Name = name
	folder.Parent = parent
	return { folder = folder, rods = {}, joints = {}, sizes = {} }
end

-- Places the pool on `list` (kart-local), carried by `origin`. Optional `palette` overrides named colors (e.g. suit).
function VRParts.setSegments(
	pool: Segments,
	list: { VRCockpitLayout.Segment },
	origin: CFrame,
	palette: { [string]: Color3 }?
)
	for i, s in list do
		local existing: Part? = pool.rods[i]
		local part: Part = existing or VRParts.new(pool.folder, "Segment" .. i, s.color, Enum.PartType.Cylinder)
		if existing == nil then
			pool.rods[i] = part
			if s.joint then
				pool.joints[i] = VRParts.new(pool.folder, "Joint" .. i, s.color, Enum.PartType.Ball)
			end
		end
		local override = if palette ~= nil then palette[s.color] else nil
		local targetColor = override or VRParts.color(s.color)
		if part.Color ~= targetColor then
			part.Color = targetColor
		end
		local a, b = origin:PointToWorldSpace(VRParts.vec(s.a)), origin:PointToWorldSpace(VRParts.vec(s.b))
		local d = b - a
		local length = d.Magnitude
		local size = Vector3.new(math.max(length, 0.001), s.radius * 2, s.radius * 2)
		local last: Vector3? = pool.sizes[i]
		if last == nil or (last - size).Magnitude > 0.001 then
			pool.sizes[i] = size
			part.Size = size
		end
		if length > 1e-4 then
			local x = d / length
			local hint = if math.abs(x.Y) < 0.99 then Vector3.yAxis else Vector3.xAxis
			local z = x:Cross(hint).Unit
			part.CFrame = CFrame.fromMatrix((a + b) * 0.5, x, z:Cross(x))
		end
		local joint = pool.joints[i]
		if joint ~= nil then
			if joint.Color ~= targetColor then
				joint.Color = targetColor
			end
			local d2 = Vector3.one * (s.radius * 2)
			if (joint.Size - d2).Magnitude > 0.001 then
				joint.Size = d2
			end
			joint.CFrame = CFrame.new(b)
		end
	end
end

return VRParts
