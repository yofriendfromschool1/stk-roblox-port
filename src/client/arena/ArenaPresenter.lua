--!strict
-- src/client/arena/ArenaPresenter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/modes/soccer_world.cpp (ball), src/modes/ctf_flag.cpp:L29 (carried flag offset 0,0.2,-0.5),
-- src/modes/world.cpp:L313-L343 (team arrow above the kart) (STK 1.5 rev 18627)
-- Draws what the server simulates in the battle / soccer modes: the soccer ball or hockey puck (interpolated from the
-- ArenaBall remote), the CTF flags, 3-Strikes spare tires and red / blue team arrows. Presentation only: the server
-- is authoritative. The sphere soccer ball uses the hydrated STK 1.5 MeshPart (ReplicatedStorage.Assets.Items.soccer_ball);
-- the hockey puck, CTF flags, 3-Strikes spare tires and team arrows remain neutral primitives (docs/divergences.md).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArenaData = require(Shared.track.ArenaData)
local ArenaModeTuning = require(Shared.race.modes.ArenaModeTuning)

local ClientArenaBall = require("../ClientArenaBall")
local ClientModeState = require("../ClientModeState")
local ClientSessionState = require("../ClientSessionState")

export type FlagVisual = {
	pole: Part,
	cloth: Part,
	baseDisc: Part,
	baseIndicator: BillboardGui,
	baseLabel: TextLabel,
}

export type Controller = {
	folder: Folder,
	ballPart: BasePart?,
	ballKey: string,
	flags: { [string]: FlagVisual },
	tires: { Part },
	tireTargets: { Vector3 },
	arrowClock: number,
	connected: boolean,
}

local ArenaPresenter = {}

-- ctf_flag.cpp:L29 (STK frame, kart-local): the carried flag sits behind the kart. Roblox kart models face -Z.
local CARRY_OFFSET = Vector3.new(0, 0.2, 0.5)
local POLE_HEIGHT = 3.2
local TEAM_COLORS = {
	[ArenaModeTuning.TEAM_RED] = Color3.fromRGB(226, 42, 38),
	[ArenaModeTuning.TEAM_BLUE] = Color3.fromRGB(38, 102, 236),
}

local function simToWorld(x: number, y: number, z: number): Vector3
	return Vector3.new(x, y, -z)
end

function ArenaPresenter.create(): Controller
	local existing = Workspace:FindFirstChild("LocalArena")
	if existing then
		existing:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "LocalArena"
	folder.Parent = Workspace
	return {
		folder = folder,
		ballPart = nil,
		ballKey = "",
		flags = {},
		tires = {},
		tireTargets = {},
		arrowClock = 0,
		connected = false,
	}
end

function ArenaPresenter.connect(ctrl: Controller)
	if ctrl.connected then
		return
	end
	ctrl.connected = true
	ClientModeState.init()
end

local function clearBall(ctrl: Controller)
	if ctrl.ballPart ~= nil then
		ctrl.ballPart:Destroy()
		ctrl.ballPart = nil
	end
	ctrl.ballKey = ""
end

-- The glowing balls (xr_soccer scene.xml glow="18 255 0") light the field around them in their own colour.
local function applyBallGlow(part: MeshPart, glow: { number })
	local colour = Color3.fromRGB(glow[1], glow[2], glow[3])
	-- Neon draws the texture at full brightness: the black faces stay dark and the green lines glow.
	part.Material = Enum.Material.Neon
	local light = Instance.new("PointLight")
	light.Name = "BallGlow"
	light.Color = colour
	light.Brightness = 1.5
	light.Range = 14
	light.Shadows = false
	light.Parent = part
end

local function createSoccerBallMesh(trackId: string, spec: ArenaData.SimBall): MeshPart?
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	local items = if assets then assets:FindFirstChild("Items") else nil
	local template = if items
		then items:FindFirstChild(if spec.visual ~= nil then "soccer_ball_" .. trackId else "soccer_ball")
		else nil
	if not (template and template:IsA("Model")) then
		return nil
	end
	if template:GetAttribute("MeshesHydrated") ~= true then
		return nil
	end
	local main = template:FindFirstChild("Main")
	if not (main and main:IsA("MeshPart")) then
		return nil
	end
	if main.MeshId == "" or main.TextureID == "" or main.MeshSize.Magnitude <= 1e-4 then
		return nil
	end
	local part = main:Clone()
	part.Name = "SoccerBall"
	part.Anchored = true
	part.CanCollide = false
	part.CanTouch = false
	part.CanQuery = false
	part.Massless = true
	part.CastShadow = true
	part.Material = Enum.Material.SmoothPlastic
	part.Color = Color3.fromRGB(255, 255, 255)
	part.Reflectance = 0
	if spec.glow ~= nil then
		applyBallGlow(part, spec.glow)
	end
	local d = spec.halfExtents.x * 2
	local ms = part.MeshSize
	local maxAxis = math.max(ms.X, ms.Y, ms.Z)
	if maxAxis > 1e-4 then
		part.Size = ms * (d / maxAxis)
	else
		part.Size = Vector3.new(d, d, d)
	end
	return part
end

local function ensureBall(ctrl: Controller, trackId: string)
	if ctrl.ballKey == trackId and ctrl.ballPart ~= nil then
		return
	end
	clearBall(ctrl)
	local data = ArenaData.get(trackId)
	if data == nil or data.ball == nil then
		return
	end
	local spec = data.ball
	local part: BasePart
	if spec.shape == "cylinderY" then
		-- hockey puck: a flat disc, axis along Y (a Cylinder part's axis is its X)
		local puck = Instance.new("Part")
		puck.Name = "SoccerBall"
		puck.Anchored = true
		puck.CanCollide = false
		puck.CanTouch = false
		puck.CanQuery = false
		puck.CastShadow = true
		puck.Material = Enum.Material.SmoothPlastic
		puck.Shape = Enum.PartType.Cylinder
		puck.Size = Vector3.new(spec.halfExtents.y * 2, spec.halfExtents.x * 2, spec.halfExtents.z * 2)
		puck.Color = Color3.fromRGB(36, 40, 48)
		part = puck
	else
		local meshPart = createSoccerBallMesh(trackId, spec)
		if meshPart == nil then
			-- Wait for server boot hydration to replicate before creating the soccer ball visual.
			return
		end
		part = meshPart
	end
	part:SetAttribute("Shape", spec.shape)
	part.CFrame = CFrame.new(simToWorld(spec.pos.x, spec.pos.y, spec.pos.z))
	part.Parent = ctrl.folder
	ctrl.ballPart = part
	ctrl.ballKey = trackId
end

-- The ball rides the kart snapshots and is predicted at the local kart's tick (ClientArenaBall).
local function stepBall(ctrl: Controller)
	local part = ctrl.ballPart
	if part == nil then
		return
	end
	local pos, r = ClientArenaBall.getRenderPose()
	if pos == nil or r == nil then
		return
	end
	local cf = CFrame.new(pos.x, pos.y, pos.z, r.x, r.y, r.z, r.w)
	if part:GetAttribute("Shape") == "cylinderY" then
		-- the puck only spins about the vertical: keep the disc flat, apply just its yaw
		local _, yaw, _ = cf:ToEulerAnglesYXZ()
		cf = CFrame.new(pos.x, pos.y, pos.z) * CFrame.Angles(0, yaw, 0) * CFrame.Angles(0, 0, math.pi / 2)
	end
	part.CFrame = cf
end

local function makeFlag(ctrl: Controller, color: string): FlagVisual
	local team = if color == "red" then ArenaModeTuning.TEAM_RED else ArenaModeTuning.TEAM_BLUE
	local teamColor = TEAM_COLORS[team]

	local pole = Instance.new("Part")
	pole.Name = "FlagPole_" .. color
	pole.Shape = Enum.PartType.Cylinder
	pole.Anchored = true
	pole.CanCollide = false
	pole.CanTouch = false
	pole.CanQuery = false
	pole.Size = Vector3.new(POLE_HEIGHT, 0.14, 0.14)
	pole.Color = Color3.fromRGB(220, 222, 228)
	pole.Material = Enum.Material.Metal
	pole.Parent = ctrl.folder

	local cloth = Instance.new("Part")
	cloth.Name = "FlagCloth_" .. color
	cloth.Anchored = true
	cloth.CanCollide = false
	cloth.CanTouch = false
	cloth.CanQuery = false
	cloth.Size = Vector3.new(0.08, 0.95, 1.55)
	cloth.Color = teamColor
	cloth.Material = Enum.Material.SmoothPlastic
	cloth.Parent = ctrl.folder

	local baseDisc = Instance.new("Part")
	baseDisc.Name = "FlagBaseDisc_" .. color
	baseDisc.Shape = Enum.PartType.Cylinder
	baseDisc.Anchored = true
	baseDisc.CanCollide = false
	baseDisc.CanTouch = false
	baseDisc.CanQuery = false
	baseDisc.CastShadow = false
	baseDisc.Size = Vector3.new(0.08, 1.8, 1.8)
	baseDisc.Color = teamColor
	baseDisc.Material = Enum.Material.Neon
	baseDisc.Transparency = 0.25
	baseDisc.Parent = ctrl.folder

	local baseIndicator = Instance.new("BillboardGui")
	baseIndicator.Name = "FlagBaseIndicator_" .. color
	baseIndicator.Adornee = baseDisc
	baseIndicator.Size = UDim2.fromScale(1.8, 1.8)
	baseIndicator.StudsOffsetWorldSpace = Vector3.new(0, 2.5, 0)
	baseIndicator.AlwaysOnTop = false
	baseIndicator.MaxDistance = 400
	baseIndicator.Enabled = false
	baseIndicator.Parent = baseDisc

	local baseLabel = Instance.new("TextLabel")
	baseLabel.Name = "Arrow"
	baseLabel.BackgroundTransparency = 1
	baseLabel.Size = UDim2.fromScale(1, 1)
	baseLabel.Font = Enum.Font.GothamBlack
	baseLabel.TextScaled = true
	baseLabel.Text = "v"
	baseLabel.TextColor3 = teamColor
	baseLabel.TextStrokeTransparency = 0.2
	baseLabel.Parent = baseIndicator

	return {
		pole = pole,
		cloth = cloth,
		baseDisc = baseDisc,
		baseIndicator = baseIndicator,
		baseLabel = baseLabel,
	}
end

-- Kart models live in Workspace (the local kart) and Workspace.LocalGreyboxKarts (everyone else).
local function kartModels(): { Model }
	local out: { Model } = {}
	local function scan(parent: Instance?)
		if parent == nil then
			return
		end
		for _, child in parent:GetChildren() do
			if child:IsA("Model") and string.sub(child.Name, 1, 5) == "Kart_" then
				table.insert(out, child)
			end
		end
	end
	scan(Workspace)
	scan(Workspace:FindFirstChild("LocalGreyboxKarts"))
	return out
end

local function findKartModel(key: string): Model?
	for _, m in kartModels() do
		if m.Name == "Kart_" .. key then
			return m
		end
	end
	return nil
end

local function kartGroundOriginCf(model: Model): CFrame
	local root = model.PrimaryPart
	if root ~= nil then
		local ly = root:GetAttribute("LocalPosY")
		local offY = if type(ly) == "number" then ly else 0
		return root.CFrame * CFrame.new(0, -offY, 0)
	end
	return model:GetPivot()
end

local function stepFlags(ctrl: Controller, a: { [string]: any }, localSid: string)
	local now = os.clock()
	for _, color in { "red", "blue" } do
		local f = a[color]
		if type(f) ~= "table" then
			continue
		end
		local vis = ctrl.flags[color]
		if vis == nil then
			vis = makeFlag(ctrl, color)
			ctrl.flags[color] = vis
		end
		local basePosTbl = if type(f.base) == "table" then f.base else f.pos
		if type(basePosTbl) == "table" then
			local homePos = simToWorld(basePosTbl[1], basePosTbl[2], basePosTbl[3])
			vis.baseDisc.CFrame = CFrame.new(homePos + Vector3.new(0, 0.04, 0)) * CFrame.Angles(0, 0, math.pi / 2)
			vis.baseIndicator.Enabled = (f.status ~= "base")
		end

		local base: CFrame
		local holder = f.holder
		local model = if type(holder) == "string"
			then (findKartModel(holder) or (if holder == localSid then findKartModel("local") else nil))
			else nil
		if model ~= nil then
			base = kartGroundOriginCf(model) * CFrame.new(CARRY_OFFSET)
		else
			local p = f.pos
			base = CFrame.new(simToWorld(p[1], p[2], p[3]))
		end
		local dim = if f.deactivated then 0.5 else 0
		local waveYaw = math.sin(now * (if model ~= nil then 7.0 else 3.0)) * 0.14
		vis.pole.Transparency = dim
		vis.cloth.Transparency = dim
		vis.pole.CFrame = base * CFrame.new(0, POLE_HEIGHT * 0.5, 0) * CFrame.Angles(0, 0, math.pi / 2)
		vis.pole:SetAttribute("PoleBottomY", base.Position.Y)
		vis.cloth.CFrame = base * CFrame.new(0, POLE_HEIGHT - 0.52, 0.80) * CFrame.Angles(0, waveYaw, 0)
	end
end

local function clearFlags(ctrl: Controller)
	for _, v in ctrl.flags do
		v.pole:Destroy()
		v.cloth:Destroy()
		v.baseDisc:Destroy()
	end
	table.clear(ctrl.flags)
end

local function stepTires(ctrl: Controller, a: { [string]: any }, dt: number)
	local list = a.tires
	if type(list) ~= "table" then
		list = {}
	end
	-- the server refreshes tire positions ~10 Hz while any tire is out; ease toward the last sample
	for i, t in list do
		local target = simToWorld(t[1], t[2] + 0.45, t[3])
		local existing: Part? = ctrl.tires[i]
		if existing == nil then
			local tire = Instance.new("Part")
			tire.Name = "SpareTire"
			tire.Shape = Enum.PartType.Cylinder
			tire.Size = Vector3.new(0.5, 1.4, 1.4)
			tire.Anchored = true
			tire.CanCollide = false
			tire.CanTouch = false
			tire.CanQuery = false
			tire.Color = Color3.fromRGB(34, 34, 38)
			tire.Material = Enum.Material.Rubber
			tire.CFrame = CFrame.new(target) * CFrame.Angles(0, 0, math.pi / 2)
			tire.Parent = ctrl.folder
			ctrl.tires[i] = tire
		else
			local alpha = 1 - math.exp(-14 * dt)
			local pos = existing.Position:Lerp(target, alpha)
			existing.CFrame = CFrame.new(pos) * CFrame.Angles(0, os.clock() * 2, math.pi / 2)
		end
	end
	for i = #ctrl.tires, #list + 1, -1 do
		ctrl.tires[i]:Destroy()
		ctrl.tires[i] = nil :: any
	end
end

-- Red / blue arrow over each kart of a team mode (world.cpp:L313-L343), refreshed a few times a second.
local function stepArrows(a: { [string]: any }, localSid: string)
	local teams = a.teams
	if type(teams) ~= "table" then
		return
	end
	for _, child in kartModels() do
		local key = string.sub(child.Name, 6)
		local sid = if key == "local" then localSid else key
		local team = teams[sid]
		local root = child.PrimaryPart
		if team == nil or root == nil then
			continue
		end
		local gui = root:FindFirstChild("TeamArrow")
		if gui == nil then
			local bb = Instance.new("BillboardGui")
			bb.Name = "TeamArrow"
			bb.Adornee = root
			bb.Size = UDim2.fromScale(2, 2)
			bb.StudsOffsetWorldSpace = Vector3.new(0, 3.4, 0)
			bb.AlwaysOnTop = false
			bb.MaxDistance = 400
			local lbl = Instance.new("TextLabel")
			lbl.Name = "Arrow"
			lbl.BackgroundTransparency = 1
			lbl.Size = UDim2.fromScale(1, 1)
			lbl.Font = Enum.Font.GothamBlack
			lbl.TextScaled = true
			lbl.Text = "v"
			lbl.TextStrokeTransparency = 0.2
			lbl.Parent = bb
			bb.Parent = root
			gui = bb
		end
		local lbl = (gui :: BillboardGui):FindFirstChild("Arrow") :: TextLabel?
		if lbl ~= nil then
			lbl.TextColor3 = TEAM_COLORS[team] or Color3.new(1, 1, 1)
		end
	end
end

local function clearArrows()
	for _, child in kartModels() do
		if child.PrimaryPart ~= nil then
			local gui = child.PrimaryPart:FindFirstChild("TeamArrow")
			if gui ~= nil then
				gui:Destroy()
			end
		end
	end
end

function ArenaPresenter.step(ctrl: Controller, dt: number)
	local phase = ClientSessionState.get().phase
	local snap = ClientModeState.get()
	local a = if snap ~= nil then snap.arena else nil
	if phase ~= "RACING" or a == nil then
		if ctrl.ballPart ~= nil or next(ctrl.flags) ~= nil or #ctrl.tires > 0 then
			clearBall(ctrl)
			clearFlags(ctrl)
			stepTires(ctrl, { tires = {} }, dt)
			clearArrows()
		end
		return
	end
	local localSid = tostring(Players.LocalPlayer.UserId)
	if a.kind == "SOCCER" and type(a.trackId) == "string" then
		ensureBall(ctrl, a.trackId)
		stepBall(ctrl)
	end
	if a.kind == "CAPTURE_THE_FLAG" then
		stepFlags(ctrl, a, localSid)
	end
	if a.kind == "THREE_STRIKES" then
		stepTires(ctrl, a, dt)
	end
	ctrl.arrowClock += dt
	if ctrl.arrowClock >= 0.25 and (a.kind == "SOCCER" or a.kind == "CAPTURE_THE_FLAG") then
		ctrl.arrowClock = 0
		stepArrows(a, localSid)
	end
end

return ArenaPresenter
