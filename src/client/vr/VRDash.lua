--!strict
-- src/client/vr/VRDash.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from stk-vr-1.5 (v1.5-vr.1) src/vr/vr_dash.cpp:L130-L330 (instrument drawing) and L560-L845 (cluster, item
-- and map screens, cockpit meshes). The 3D dashboard built into the cockpit: a hooded binnacle with STK's
-- speedometer dial, place, lap and nitro, and a console with the held item and the track map. No numeric speed.
-- Instruments are SurfaceGuis in PlayerGui; the canvases have the reference textures' pixel sizes.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local RaceHudMath = require(Shared.hud.RaceHudMath)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local RadialGauge = require("../ui/RadialGauge")
local VRCockpitLayout = require(Shared.vr.VRCockpitLayout)
local VRHudBridge = require("./VRHudBridge")
local VRParts = require("./VRParts")

local VRDash = {}

local SPEED_BACK_ASSET = "rbxassetid://118820075105703" -- speedback.png (assets/CREDITS.md)
local SPEED_FORE_ASSET = "rbxassetid://76789188667868" -- speedfore.png
local FONT = Font.new("rbxasset://fonts/families/RobotoMono.json", Enum.FontWeight.Bold)
local CLUSTER_SIZE = Vector2.new(1024, 512)
local SCREEN_SIZE = Vector2.new(384, 448)
local GAUGE_MAX_MPS = 40 -- the reference's dial: speed / 40 (vr_dash.cpp:L570)
local NITRO_SEGMENTS = 16

local function rgb(r: number, g: number, b: number): Color3
	return Color3.new(r, g, b)
end

local BACKGROUND = rgb(0.022, 0.028, 0.042)
local PANEL = rgb(0.035, 0.045, 0.068)
local CARD = rgb(0.045, 0.060, 0.095)
local HEADING = rgb(0.55, 0.65, 0.82)
local NITRO_LIT = rgb(0.20, 0.85, 1.0)
local NITRO_UNLIT = rgb(0.075, 0.115, 0.155)

type Screen = { part: Part, gui: SurfaceGui, root: Frame }

export type Dash = {
	folder: Folder,
	boxes: { Part },
	cluster: Screen,
	item: Screen,
	map: Screen,
	mapHost: Frame,
	layout: VRCockpitLayout.Dash?,
	key: string,
	speed: { RadialGauge.RadialSlice },
	speedRatio: number,
	needle: Frame,
	placeCard: Frame,
	placeNumber: TextLabel,
	placeSuffix: TextLabel,
	lapHeading: TextLabel,
	lapValue: TextLabel,
	nitro: { Frame },
	itemIcon: ImageLabel,
	itemEmpty: Frame,
	itemCount: TextLabel,
	clock: TextLabel,
	lastTimeSec: number,
	unsubReadout: (() -> ())?,
}

local function frame(
	parent: Instance,
	x: number,
	y: number,
	w: number,
	h: number,
	color: Color3,
	radius: number?
): Frame
	local f = Instance.new("Frame")
	f.Position = UDim2.fromOffset(x, y)
	f.Size = UDim2.fromOffset(w, h)
	f.BackgroundColor3 = color
	f.BorderSizePixel = 0
	if radius ~= nil then
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(0, radius)
		corner.Parent = f
	end
	f.Parent = parent
	return f
end

local function disc(parent: Instance, cx: number, cy: number, r: number, color: Color3, zIndex: number?): Frame
	local f = frame(parent, cx - r, cy - r, 2 * r, 2 * r, color, r)
	f.ZIndex = zIndex or 1
	return f
end

local function text(
	parent: Instance,
	x: number,
	y: number,
	w: number,
	h: number,
	color: Color3,
	align: Enum.TextXAlignment
): TextLabel
	local label = Instance.new("TextLabel")
	label.Position = UDim2.fromOffset(x, y)
	label.Size = UDim2.fromOffset(w, h)
	label.BackgroundTransparency = 1
	label.FontFace = FONT
	label.TextColor3 = color
	label.TextXAlignment = align
	label.TextScaled = true
	label.Text = ""
	label.ZIndex = 3
	label.Parent = parent
	return label
end

local function screen(folder: Folder, playerGui: Instance, name: string, canvas: Vector2): Screen
	local part = VRParts.new(folder, name)
	part.Transparency = 1
	local gui = Instance.new("SurfaceGui")
	gui.Name = "OpenKartVrDash" .. name
	gui.Adornee = part
	gui.Face = Enum.NormalId.Front
	gui.LightInfluence = 0
	gui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	gui.CanvasSize = canvas
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.ResetOnSpawn = false
	gui.Parent = playerGui
	local root = frame(gui, 0, 0, canvas.X, canvas.Y, BACKGROUND)
	return { part = part, gui = gui, root = root }
end

function VRDash.create(): Dash?
	local player = Players.LocalPlayer
	local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
	if playerGui == nil then
		return nil
	end
	local folder = Instance.new("Folder")
	folder.Name = "OpenKartVrDash"
	folder.Parent = Workspace

	local cluster = screen(folder, playerGui, "Cluster", CLUSTER_SIZE)
	local item = screen(folder, playerGui, "Item", SCREEN_SIZE)
	local map = screen(folder, playerGui, "Map", SCREEN_SIZE)

	-- cluster: dial on the left
	frame(cluster.root, 10, 10, 1004, 492, PANEL, 60)
	disc(cluster.root, 262, 258, 232, rgb(0.012, 0.016, 0.026))
	local dial = frame(cluster.root, 44, 34, 440, 440, PANEL)
	dial.BackgroundTransparency = 1
	local back = Instance.new("ImageLabel")
	back.Size = UDim2.fromScale(1, 1)
	back.BackgroundTransparency = 1
	back.Image = SPEED_BACK_ASSET
	back.ImageColor3 = rgb(0.45, 0.49, 0.60)
	back.Parent = dial
	local speed = {
		RadialGauge.slice(dial, "Half1", SPEED_FORE_ASSET, RaceHudMath.SPEED_CENTER_X, RaceHudMath.SPEED_CENTER_Y, 2),
		RadialGauge.slice(dial, "Half2", SPEED_FORE_ASSET, RaceHudMath.SPEED_CENTER_X, RaceHudMath.SPEED_CENTER_Y, 2),
	}
	local px, py = 440 * RaceHudMath.SPEED_CENTER_X, 440 * RaceHudMath.SPEED_CENTER_Y
	local needle = frame(dial, 0, 0, 200, 14, rgb(0.95, 0.97, 1.0), 7)
	needle.AnchorPoint = Vector2.new(0.5, 0.5)
	needle.ZIndex = 4
	disc(dial, px, py, 440 * 0.062, rgb(0.55, 0.57, 0.62), 5)
	disc(dial, px, py, 440 * 0.040, rgb(0.07, 0.08, 0.10), 6)

	local placeCard = frame(cluster.root, 520, 36, 392, 266, rgb(0.085, 0.105, 0.155), 36)
	local placeNumber = text(cluster.root, 560, 74, 210, 190, Color3.new(1, 1, 1), Enum.TextXAlignment.Right)
	local placeSuffix = text(cluster.root, 790, 80, 110, 82, Color3.new(1, 1, 1), Enum.TextXAlignment.Left)
	local lapHeading = text(cluster.root, 524, 384, 110, 48, HEADING, Enum.TextXAlignment.Left)
	local lapValue = text(cluster.root, 640, 362, 268, 92, Color3.new(1, 1, 1), Enum.TextXAlignment.Right)
	local nitro = {}
	for i = 0, NITRO_SEGMENTS - 1 do
		table.insert(nitro, frame(cluster.root, 940, 420 - i * 24, 52, 18, NITRO_UNLIT, 5))
	end
	local n = text(cluster.root, 940, 452, 52, 34, NITRO_LIT, Enum.TextXAlignment.Center)
	n.Text = "N"

	-- console: held item and track map
	frame(item.root, 8, 8, 368, 432, CARD, 34)
	local heading = text(item.root, 42, 30, 300, 44, HEADING, Enum.TextXAlignment.Center)
	heading.Text = "ITEM"
	local itemEmpty = frame(item.root, 0, 0, 384, 448, CARD)
	itemEmpty.BackgroundTransparency = 1
	disc(itemEmpty, 192, 242, 96, rgb(0.075, 0.095, 0.140))
	disc(itemEmpty, 192, 242, 82, CARD, 2)
	local itemIcon = Instance.new("ImageLabel")
	itemIcon.Position = UDim2.fromOffset(42, 92)
	itemIcon.Size = UDim2.fromOffset(300, 300)
	itemIcon.BackgroundTransparency = 1
	itemIcon.ZIndex = 2
	itemIcon.Parent = item.root
	local itemCount = text(item.root, 200, 340, 160, 92, rgb(1.0, 0.85, 0.25), Enum.TextXAlignment.Right)
	itemCount.BackgroundColor3 = Color3.new(0, 0, 0)

	frame(map.root, 8, 8, 368, 432, CARD, 34)
	local clock = text(map.root, 42, 30, 300, 44, Color3.new(1, 1, 1), Enum.TextXAlignment.Center)
	local mapHost = frame(map.root, 20, 84, 344, 344, CARD)
	mapHost.BackgroundTransparency = 1
	mapHost.Name = "MiniMapHost"

	local dash: Dash = {
		folder = folder,
		boxes = {},
		cluster = cluster,
		item = item,
		map = map,
		mapHost = mapHost,
		layout = nil,
		key = "",
		speed = speed,
		speedRatio = -1,
		needle = needle,
		placeCard = placeCard,
		placeNumber = placeNumber,
		placeSuffix = placeSuffix,
		lapHeading = lapHeading,
		lapValue = lapValue,
		nitro = nitro,
		itemIcon = itemIcon,
		itemEmpty = itemEmpty,
		itemCount = itemCount,
		clock = clock,
		lastTimeSec = 0,
		unsubReadout = nil,
	}
	return dash
end

-- Lays the cockpit meshes out again when anything it depends on changes.
local function relayout(dash: Dash, o: VRCockpitLayout.DashOptions)
	local wheelZ = if o.wheelCenter ~= nil then o.wheelCenter.z else 0
	local key = string.format(
		"%.3f,%.3f,%.3f|%.3f|%.2f|%.2f|%.2f|%.3f|%.2f|%.3f",
		o.eye.x,
		o.eye.y,
		o.eye.z,
		o.k,
		o.scale,
		o.height,
		o.distance,
		wheelZ,
		o.fitDistance,
		o.fitRaise
	)
	if key == dash.key then
		return
	end
	dash.key = key
	local layout = VRCockpitLayout.dash(o)
	dash.layout = layout
	for i, b in layout.boxes do
		local existing: Part? = dash.boxes[i]
		local part: Part = existing or VRParts.new(dash.folder, "Mesh" .. i, b.color)
		dash.boxes[i] = part
		part.Size = VRParts.vec(b.size)
	end
	for plane, target in { [layout.cluster] = dash.cluster, [layout.item] = dash.item, [layout.map] = dash.map } do
		target.part.Size = Vector3.new(plane.width, plane.height, 0.002)
	end
end

local function ordinal(n: number): string
	local t = n % 100
	if t >= 11 and t <= 13 then
		return "TH"
	end
	return ({ "ST", "ND", "RD" })[n % 10] or "TH"
end

local function setSpeed(dash: Dash, speedMps: number)
	local ratio =
		RaceHudMath.snapSpeedRatio(math.clamp(speedMps / GAUGE_MAX_MPS, 0, 1) * RaceHudMath.MAX_DISPLAY_SPEED_MPS)
	if math.abs(ratio - dash.speedRatio) < 1e-3 then
		return
	end
	dash.speedRatio = ratio
	local half1, half2 = dash.speed[1], dash.speed[2]
	half1.container.Visible = ratio > 0
	half2.container.Visible = ratio > 0.5
	if ratio > 0 then
		half1.gradStart.Rotation = RaceHudMath.SPEED_START_DEG - 90
		half1.gradEnd.Rotation = RaceHudMath.computeSpeedSweepAngleDeg(math.min(ratio, 0.5)) + 90
	end
	if ratio > 0.5 then
		half2.gradStart.Rotation = RaceHudMath.SPEED_MID_DEG - 90
		half2.gradEnd.Rotation = RaceHudMath.computeSpeedSweepAngleDeg(ratio) + 90
	end
	-- the needle sweeps with the fill
	local angle = math.rad(RaceHudMath.computeSpeedSweepAngleDeg(ratio))
	local px, py = 440 * RaceHudMath.SPEED_CENTER_X, 440 * RaceHudMath.SPEED_CENTER_Y
	local length = 440 * 0.46
	dash.needle.Size = UDim2.fromOffset(length, 14)
	dash.needle.Position = UDim2.fromOffset(px + math.cos(angle) * length * 0.5, py + math.sin(angle) * length * 0.5)
	dash.needle.Rotation = math.deg(angle)
end

local function setReadout(dash: Dash, readout: VRHudBridge.Readout, timeSec: number)
	setSpeed(dash, math.abs(readout.speedMps))
	local rank = readout.rank
	dash.placeCard.Visible = rank ~= nil
	dash.placeNumber.Text = if rank ~= nil then tostring(rank) else ""
	dash.placeSuffix.Text = if rank ~= nil then ordinal(rank) else ""

	local lap = readout.lapText
	dash.lapHeading.Text = if readout.finished or lap ~= nil
		then (if lap ~= nil and string.find(lap, "Egg", 1, true) ~= nil then "EGG" else "LAP")
		else ""
	dash.lapValue.Text = if readout.finished
		then "FIN"
		elseif lap ~= nil then (string.gsub(string.match(lap, "%d.*$") or "", "%s", ""))
		else ""

	local lit = math.ceil(math.clamp(readout.nitro, 0, 1) * NITRO_SEGMENTS - 0.001)
	for i, segment in dash.nitro do
		segment.BackgroundColor3 = if i <= lit then NITRO_LIT else NITRO_UNLIT
	end

	local holding = readout.item ~= 0 and readout.itemCount > 0 and not readout.finished
	dash.itemIcon.Visible = holding
	dash.itemEmpty.Visible = not holding
	dash.itemCount.Visible = holding and readout.itemCount > 1
	if holding then
		dash.itemIcon.Image = SkinIconResolver.getPowerupIcon(readout.item, readout.skin)
		dash.itemCount.Text = "X" .. tostring(readout.itemCount)
		dash.itemCount.BackgroundTransparency = 0.25
	end

	if readout.timeText ~= nil and readout.timeText ~= "" then
		dash.clock.Text = readout.timeText
	elseif readout.timeText ~= nil then
		local seconds = math.max(0, math.floor(timeSec))
		dash.clock.Text = string.format("%d:%02d", seconds // 60, seconds % 60)
	else
		dash.clock.Text = ""
	end
end

-- Once per render frame: places the dashboard in the kart's frame and refreshes the instruments.
function VRDash.update(dash: Dash, origin: CFrame, options: VRCockpitLayout.DashOptions, timeSec: number)
	dash.lastTimeSec = timeSec
	if dash.unsubReadout == nil then
		dash.unsubReadout = VRHudBridge.onReadout(function(readout: VRHudBridge.Readout)
			setReadout(dash, readout, dash.lastTimeSec)
		end)
	end
	relayout(dash, options)
	local layout = dash.layout :: VRCockpitLayout.Dash
	local parts: { BasePart } = {}
	local cframes: { CFrame } = {}
	for i, b in layout.boxes do
		table.insert(parts, dash.boxes[i])
		table.insert(cframes, origin * VRParts.boxCFrame(b))
	end
	for plane, target in { [layout.cluster] = dash.cluster, [layout.item] = dash.item, [layout.map] = dash.map } do
		table.insert(parts, target.part)
		table.insert(cframes, origin * VRParts.planeCFrame(plane))
	end
	Workspace:BulkMoveTo(parts, cframes, Enum.BulkMoveMode.FireCFrameChanged)
	local readout = VRHudBridge.readout()
	if readout ~= nil then
		setReadout(dash, readout, timeSec)
	end
end

function VRDash.destroy(dash: Dash)
	if dash.unsubReadout ~= nil then
		dash.unsubReadout()
		dash.unsubReadout = nil
	end
	dash.cluster.gui:Destroy()
	dash.item.gui:Destroy()
	dash.map.gui:Destroy()
	dash.folder:Destroy()
end

return VRDash
