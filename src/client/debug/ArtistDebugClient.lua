--!strict
-- src/client/debug/ArtistDebugClient.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/utils/debug.cpp:L1449-L1789 (artist debug keys: I / K fly, first-person camera W A S D), src/tracks/
-- check_line.cpp:L122-L140 (--check-debug quads), src/modes/world.cpp:L825-L849 (--track-debug) and src/main.cpp:
-- L580-L582, L1620-L1705 (-N / -R / -t / -k / --cutscene) (STK 1.5).
-- The client half of OpenKart's Artist Debug mode (docs/artist-debug.md): the F7 menu, the free-fly camera, the kart
-- flight request, the check-line / driveline / hidden-collision views and the quick-launch driver. Everything here is
-- gated by ArtistDebug.*; flight and the free-fly camera drop out the moment the session stops being solo.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ContextActionService = game:GetService("ContextActionService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ArtistDebug = require(Shared.debug.ArtistDebug)
local CheckDebug = require(Shared.debug.CheckDebug)
local CheckManager = require(Shared.race.CheckManager)
local DebugKeys = require(Shared.debug.DebugKeys)
local FreeFlyMath = require(Shared.debug.FreeFlyMath)
local TrackDebug = require(Shared.debug.TrackDebug)
local TrackRegistry = require(Shared.track.TrackRegistry)
local Units = require(Shared.Units)
local ClientSessionState = require("../ClientSessionState")
local ClientSettingsState = require("../ClientSettingsState")

local ArtistDebugClient = {}

export type Deps = {
	-- The local kart's lap / next-checkpoint state (CheckManager progress), or nil before a race.
	getLocalRace: () -> CheckDebug.Progress?,
	-- The track being raced (already oriented for reverse), or nil.
	getTrack: () -> TrackRegistry.TrackConfig?,
	getTotalLaps: () -> number,
}

local IS_STUDIO = RunService:IsStudio()
local FOLDER_NAME = "OpenKartArtistDebugViews"
local MENU_HOTKEY = Enum.KeyCode.F7
local MAX_TRACK_SEGMENTS = 6000
local COLLISION_PARTS_PER_FRAME = 500
local COLLISION_VIEW_TRANSPARENCY = 0.6

local deps: Deps? = nil
local initialized = false

-- Session-local menu choices (the Check / Track toggles live in the saved settings instead).
local freeFlyWanted = false
local collisionWanted = false
local menuOpen = false
local quickRaceNow = false
local quickTrackText = ""
local quickKartText = ""

-- Per-frame results other modules read.
local freeFlyEngaged = false
local flyAxis = 0

local camState: FreeFlyMath.CameraState? = nil
local keyTracker = DebugKeys.new()

-- Settings / session ------------------------------------------------------------------------------------------------

local function currentContext(): ArtistDebug.SessionContext
	local session = ClientSessionState.get()
	return {
		playMode = session.config.playMode,
		inLobbySession = session.inLobbySession,
		isReservedServer = session.isReservedServer == true,
		localP2Active = session.localP2Active,
		humanPlayerCount = #Players:GetPlayers(),
		spectator = session.spectator == true,
	}
end

local function readAttribute(name: string): any
	local full = ArtistDebug.QL_ATTRIBUTE_PREFIX .. name
	local holders: { Instance } = { Workspace, ReplicatedStorage }
	local lp = Players.LocalPlayer
	if lp ~= nil then
		table.insert(holders, lp)
	end
	for _, holder in holders do
		local v = holder:GetAttribute(full)
		if v ~= nil then
			return v
		end
	end
	return nil
end

-- Studio-only attribute overrides for the Artist flags (STK --check-debug / --track-debug equivalents).
local function settingsView(): ArtistDebug.ArtistSettingsLike
	local stored = ClientSettingsState.get().artistDebug
	local enabled = stored.enabled
	local check = stored.checkDebug
	local track = stored.trackDebug
	if IS_STUDIO then
		if readAttribute("artistDebug") == true then
			enabled = true
		end
		if readAttribute("checkDebug") == true then
			check = true
		end
		if readAttribute("trackDebug") == true then
			track = true
		end
	end
	return { artistDebug = { enabled = enabled, checkDebug = check, trackDebug = track } }
end

local function effective()
	return ArtistDebug.effective(settingsView())
end

-- Public queries ----------------------------------------------------------------------------------------------------

--- True while the solo free-fly camera is writing the camera (the kart then ignores the keyboard).
function ArtistDebugClient.isFreeFlyEngaged(): boolean
	return freeFlyEngaged
end

--- The camera watchdog's stand-down flag: engaged AND still allowed (never true in multiplayer).
function ArtistDebugClient.watchdogPaused(): boolean
	return ArtistDebug.watchdogPaused(settingsView(), currentContext(), freeFlyEngaged)
end

--- The vertical kart flight to request this tick: +1 (I), -1 (K) or 0. Always 0 outside a solo Artist Debug session.
function ArtistDebugClient.kartFlyAxis(): number
	return flyAxis
end

--- Applies the predicted kart flight for one fixed tick: the same step the server runs (FreeFlyMath.applyKartFlight),
--- so prediction and the authoritative state agree. A zero axis does nothing. Used by the live and replayed ticks.
function ArtistDebugClient.applyFlight(
	state: {
		pos: FreeFlyMath.Vec3,
		linVel: FreeFlyMath.Vec3,
		airborneDescentTicks: number,
	},
	axis: number,
	dt: number
)
	if axis == 0 then
		return
	end
	FreeFlyMath.applyKartFlight(state, axis, dt)
	state.airborneDescentTicks = 0
end

--- Prints a check-line crossing (check_structure.cpp:L122-L124) when Check Debug is on. `groupBefore` is the kart's
--- armed group before CheckManager.stepKart ran.
function ArtistDebugClient.onLocalCheckCrossing(
	groupBefore: number,
	prevPos: { x: number, y: number, z: number },
	currPos: { x: number, y: number, z: number },
	lapIncremented: boolean
)
	if not effective().checkDebug then
		return
	end
	local d = deps
	if d == nil then
		return
	end
	local track = d.getTrack()
	local race = d.getLocalRace()
	if track == nil or race == nil then
		return
	end
	local chk = CheckDebug.crossedLine(track.checkpoints, groupBefore, prevPos, currPos)
	if chk == nil then
		return
	end
	local lp = Players.LocalPlayer
	print(
		CheckDebug.formatCrossing(if lp ~= nil then lp.Name else "local", chk, race, d.getTotalLaps(), lapIncremented)
	)
end

-- Views -------------------------------------------------------------------------------------------------------------

local function viewFolder(): Folder
	local existing = Workspace:FindFirstChild(FOLDER_NAME)
	if existing ~= nil and existing:IsA("Folder") then
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = FOLDER_NAME
	folder.Parent = Workspace
	return folder
end

local function newViewPart(name: string, color: CheckDebug.Color, transparency: number): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Material = Enum.Material.Neon
	part.Color = Color3.fromRGB(color.r, color.g, color.b)
	part.Transparency = transparency
	return part
end

local function toRoblox(p: { x: number, y: number, z: number }, lift: number): Vector3
	return Vector3.new(Units.metersToStuds(p.x), Units.metersToStuds(p.y + lift), -Units.metersToStuds(p.z))
end

-- Check lines
local checkParts: { { part: Part, id: number, group: number, active: boolean, painted: boolean } } = {}
local checkBuiltFor: TrackRegistry.TrackConfig? = nil

local function clearCheckView()
	for _, entry in checkParts do
		entry.part:Destroy()
	end
	table.clear(checkParts)
	checkBuiltFor = nil
end

local function buildCheckView(track: TrackRegistry.TrackConfig)
	clearCheckView()
	checkBuiltFor = track
	local folder = viewFolder()
	for _, chk in track.checkpoints do
		local a = toRoblox(chk.p1, 0)
		local b = toRoblox(chk.p2, 0)
		local length = math.max(0.5, (b - a).Magnitude)
		-- check_line.cpp:L86-L90: the plane reaches 1 m below and 4 m above (overHeight for add-on lap lines)
		local under, over = 1.0, chk.overHeight or 4.0
		local bottom = math.min(a.Y, b.Y) - under
		local top = math.max(a.Y, b.Y) + over
		local center = Vector3.new((a.X + b.X) / 2, (top + bottom) / 2, (a.Z + b.Z) / 2)
		local part = newViewPart("CheckLine_" .. tostring(chk.id), CheckDebug.COLOR_INACTIVE, CheckDebug.TRANSPARENCY)
		part.Size = Vector3.new(length, top - bottom, 0.2)
		local flat = Vector3.new(b.X - a.X, 0, b.Z - a.Z)
		local along = if flat.Magnitude > 1e-4 then flat.Unit else Vector3.new(1, 0, 0)
		part.CFrame = CFrame.fromMatrix(center, along, Vector3.yAxis)
		part.Parent = folder
		table.insert(
			checkParts,
			{ part = part, id = chk.id, group = CheckManager.groupKey(chk), active = false, painted = false }
		)
	end
end

local function updateCheckView(track: TrackRegistry.TrackConfig, race: CheckDebug.Progress)
	if checkBuiltFor ~= track then
		buildCheckView(track)
	end
	for _, entry in checkParts do
		local active = entry.group == race.nextCheckpoint
		-- Active red, inactive white (CheckDebug.isActive is the same rule); repaint only on a change
		if active ~= entry.active or entry.painted == false then
			entry.active = active
			entry.painted = true
			local c = CheckDebug.colorFor(active)
			entry.part.Color = Color3.fromRGB(c.r, c.g, c.b)
		end
	end
end

-- Driveline
local trackParts: { Part } = {}
local trackBuiltFor: TrackRegistry.TrackConfig? = nil

local function clearTrackView()
	for _, part in trackParts do
		part:Destroy()
	end
	table.clear(trackParts)
	trackBuiltFor = nil
end

local function addSegments(folder: Folder, lines: { TrackDebug.Polyline }, color: CheckDebug.Color, stride: number)
	for _, line in lines do
		local pts = line.points
		local i = 1
		while i < #pts do
			local nextI = math.min(#pts, i + stride)
			local a = toRoblox(pts[i], TrackDebug.LIFT_M)
			local b = toRoblox(pts[nextI], TrackDebug.LIFT_M)
			local len = (b - a).Magnitude
			if len > 1e-3 then
				local part = newViewPart("Driveline", color, 0.1)
				part.Size = Vector3.new(0.5, 0.5, len)
				part.CFrame = CFrame.lookAt((a + b) / 2, b)
				part.Parent = folder
				table.insert(trackParts, part)
			end
			i = nextI
		end
	end
end

local function buildTrackView(track: TrackRegistry.TrackConfig)
	clearTrackView()
	trackBuiltFor = track
	local folder = viewFolder()
	local all = TrackDebug.polylines(track)
	local main: { TrackDebug.Polyline } = {}
	local extra: { TrackDebug.Polyline } = {}
	local segments = 0
	for _, line in all do
		segments += #line.points - 1
		table.insert(if line.kind == "main" then main else extra, line)
	end
	local stride = math.max(1, math.ceil(segments / MAX_TRACK_SEGMENTS))
	addSegments(folder, main, TrackDebug.COLOR_MAIN, stride)
	addSegments(folder, extra, TrackDebug.COLOR_ADDITIONAL, stride)
	addSegments(folder, TrackDebug.links(track), TrackDebug.COLOR_LINK, 1)
	print(string.format("[OpenKart][TrackDebug] %s: %s", track.trackId, TrackDebug.summary(track)))
end

-- Hidden collision geometry (Surfaces under the active track model), shown by writing Transparency on this client only
local collisionOriginals: { [BasePart]: number } = {}
local collisionQueue: { BasePart } = {}
local collisionModel: Instance? = nil

local function restoreCollision()
	for part, original in collisionOriginals do
		if part.Parent ~= nil then
			part.Transparency = original
		end
	end
	table.clear(collisionOriginals)
	table.clear(collisionQueue)
	collisionModel = nil
end

local function stepCollisionView()
	local model = Workspace:FindFirstChild(TrackRegistry.ACTIVE_TRACK_MODEL_NAME)
	if model == nil then
		return
	end
	if collisionModel ~= model then
		restoreCollision()
		collisionModel = model
		local surfaces = model:FindFirstChild("Surfaces")
		if surfaces ~= nil then
			for _, d in surfaces:GetDescendants() do
				if d:IsA("BasePart") then
					table.insert(collisionQueue, d)
				end
			end
		end
	end
	for _ = 1, COLLISION_PARTS_PER_FRAME do
		local part = table.remove(collisionQueue)
		if part == nil then
			break
		end
		if part.Parent ~= nil and collisionOriginals[part] == nil then
			collisionOriginals[part] = part.Transparency
			part.Transparency = math.min(part.Transparency, COLLISION_VIEW_TRANSPARENCY)
		end
	end
end

-- Menu --------------------------------------------------------------------------------------------------------------

local menuGui: ScreenGui? = nil
local menuRefresh: (() -> ())? = nil
local toggleButton: TextButton? = nil

local function sendQuickLaunch(req: ArtistDebug.QuickLaunchRequest)
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local cmd = if remotes ~= nil then remotes:FindFirstChild("SessionCommand") else nil
	if cmd ~= nil and cmd:IsA("RemoteEvent") then
		-- The same command, remote and server sanitizer as the menu's Start Race button; the server re-checks solo.
		cmd:FireServer("START_RACE", ArtistDebug.buildStartConfig(req))
	end
end

local function launchFromMenu(cutscene: boolean)
	local ctx = currentContext()
	if not ArtistDebug.quickLaunchAllowed(IS_STUDIO, settingsView(), ctx) then
		warn("[OpenKart][ArtistDebug] quick launch is solo-only and needs Studio or Artist Debug mode")
		return
	end
	local track = if #quickTrackText > 0 then quickTrackText else nil
	local count = tonumber(quickKartText)
	local req: ArtistDebug.QuickLaunchRequest = {
		noStartScreen = true,
		raceNow = quickRaceNow and not cutscene,
		trackId = track,
		kartCount = if cutscene
			then 0
			elseif count ~= nil then math.clamp(math.floor(count), 1, ArtistDebug.MAX_KARTS)
			else nil,
		cutscene = if cutscene then (track or ClientSessionState.get().config.trackId) else nil,
	}
	if cutscene and req.trackId == nil then
		req.trackId = req.cutscene
	end
	sendQuickLaunch(req)
end

local function makeButton(parent: Instance, text: string, order: number, onClick: () -> ()): TextButton
	local btn = Instance.new("TextButton")
	btn.Name = "Row" .. tostring(order)
	btn.LayoutOrder = order
	btn.Size = UDim2.new(1, 0, 0, 28)
	btn.BackgroundColor3 = Color3.fromRGB(40, 44, 58)
	btn.BorderSizePixel = 0
	btn.Font = Enum.Font.GothamMedium
	btn.TextSize = 14
	btn.TextColor3 = Color3.new(1, 1, 1)
	btn.Text = text
	btn.AutoButtonColor = true
	btn.Parent = parent
	btn.Activated:Connect(onClick)
	return btn
end

local function makeBox(parent: Instance, placeholder: string, order: number, onChange: (string) -> ()): TextBox
	local box = Instance.new("TextBox")
	box.Name = "Box" .. tostring(order)
	box.LayoutOrder = order
	box.Size = UDim2.new(1, 0, 0, 26)
	box.BackgroundColor3 = Color3.fromRGB(28, 30, 40)
	box.BorderSizePixel = 0
	box.Font = Enum.Font.Gotham
	box.TextSize = 14
	box.TextColor3 = Color3.new(1, 1, 1)
	box.PlaceholderText = placeholder
	box.PlaceholderColor3 = Color3.fromRGB(150, 150, 160)
	box.ClearTextOnFocus = false
	box.Text = ""
	box.Parent = parent
	box.FocusLost:Connect(function()
		onChange(box.Text)
	end)
	return box
end

local function setStoredFlag(field: "enabled" | "checkDebug" | "trackDebug", value: boolean)
	ClientSettingsState.update(function(draft)
		if field == "enabled" then
			draft.artistDebug.enabled = value
		elseif field == "checkDebug" then
			draft.artistDebug.checkDebug = value
		else
			draft.artistDebug.trackDebug = value
		end
	end)
end

local function buildMenu()
	local lp = Players.LocalPlayer
	if lp == nil or menuGui ~= nil then
		return
	end
	local gui = Instance.new("ScreenGui")
	gui.Name = "OpenKartArtistDebugMenu"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 200
	gui.IgnoreGuiInset = false
	gui.Enabled = false
	gui.Parent = lp:WaitForChild("PlayerGui")
	menuGui = gui

	local panel = Instance.new("Frame")
	panel.Name = "Panel"
	panel.AnchorPoint = Vector2.new(1, 0)
	panel.Position = UDim2.new(1, -10, 0, 40)
	panel.Size = UDim2.fromOffset(300, 420)
	panel.BackgroundColor3 = Color3.fromRGB(18, 20, 28)
	panel.BackgroundTransparency = 0.1
	panel.BorderSizePixel = 0
	panel.Parent = gui
	local pad = Instance.new("UIPadding")
	pad.PaddingTop = UDim.new(0, 8)
	pad.PaddingBottom = UDim.new(0, 8)
	pad.PaddingLeft = UDim.new(0, 8)
	pad.PaddingRight = UDim.new(0, 8)
	pad.Parent = panel
	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 4)
	layout.Parent = panel

	local title = Instance.new("TextLabel")
	title.LayoutOrder = 0
	title.Size = UDim2.new(1, 0, 0, 22)
	title.BackgroundTransparency = 1
	title.Font = Enum.Font.GothamBold
	title.TextSize = 16
	title.TextColor3 = Color3.fromRGB(255, 210, 90)
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.Text = "Artist Debug (F7)"
	title.Parent = panel

	local status = Instance.new("TextLabel")
	status.LayoutOrder = 99
	status.Size = UDim2.new(1, 0, 0, 64)
	status.BackgroundTransparency = 1
	status.Font = Enum.Font.Gotham
	status.TextSize = 12
	status.TextWrapped = true
	status.TextColor3 = Color3.fromRGB(190, 190, 200)
	status.TextXAlignment = Enum.TextXAlignment.Left
	status.TextYAlignment = Enum.TextYAlignment.Top
	status.Parent = panel

	local btnFly = makeButton(panel, "", 1, function()
		freeFlyWanted = not freeFlyWanted
		if menuRefresh then
			menuRefresh()
		end
	end)
	local btnCollision = makeButton(panel, "", 2, function()
		collisionWanted = not collisionWanted
		if not collisionWanted then
			restoreCollision()
		end
		if menuRefresh then
			menuRefresh()
		end
	end)
	local btnCheck = makeButton(panel, "", 3, function()
		setStoredFlag("checkDebug", not ClientSettingsState.get().artistDebug.checkDebug)
	end)
	local btnTrack = makeButton(panel, "", 4, function()
		setStoredFlag("trackDebug", not ClientSettingsState.get().artistDebug.trackDebug)
	end)
	local qlTitle = Instance.new("TextLabel")
	qlTitle.LayoutOrder = 5
	qlTitle.Size = UDim2.new(1, 0, 0, 20)
	qlTitle.BackgroundTransparency = 1
	qlTitle.Font = Enum.Font.GothamBold
	qlTitle.TextSize = 13
	qlTitle.TextColor3 = Color3.fromRGB(255, 210, 90)
	qlTitle.TextXAlignment = Enum.TextXAlignment.Left
	qlTitle.Text = "Quick launch / cutscene (solo only)"
	qlTitle.Parent = panel
	makeBox(panel, "track id (-t), blank = menu choice", 6, function(text)
		quickTrackText = (string.gsub(text, "^%s*(.-)%s*$", "%1"))
	end)
	makeBox(panel, "karts on track (-k), blank = default", 7, function(text)
		quickKartText = (string.gsub(text, "^%s*(.-)%s*$", "%1"))
	end)
	local btnRaceNow = makeButton(panel, "", 8, function()
		quickRaceNow = not quickRaceNow
		if menuRefresh then
			menuRefresh()
		end
	end)
	makeButton(panel, "Launch now (-N)", 9, function()
		launchFromMenu(false)
	end)
	makeButton(panel, "Replay track intro (--cutscene)", 10, function()
		launchFromMenu(true)
	end)

	menuRefresh = function()
		local eff = effective()
		local ctx = currentContext()
		local mayFly = ArtistDebug.clientMayFly(settingsView(), ctx)
		local function onOff(v: boolean): string
			return if v then "ON" else "off"
		end
		btnFly.Text = "First-person / free-fly camera: " .. onOff(freeFlyEngaged)
		btnFly.TextTransparency = if mayFly then 0 else 0.6
		btnCollision.Text = "Show hidden collision geometry: " .. onOff(collisionWanted)
		btnCheck.Text = "Check Debug (--check-debug): " .. onOff(eff.checkDebug)
		btnTrack.Text = "Track Debug (--track-debug): " .. onOff(eff.trackDebug)
		btnRaceNow.Text = "Race now (-R, skip countdown): " .. onOff(quickRaceNow)
		status.Text = if mayFly
			then "Solo: I / K fly the kart. Free-fly camera: W A S D move, Q / E turn, I / K up / down, right-drag looks, Shift fast."
			else "Multiplayer or spectating: flight and the free-fly camera are disabled."
		if toggleButton ~= nil then
			toggleButton.Visible = eff.enabled
		end
	end

	local toggle = Instance.new("TextButton")
	toggle.Name = "OpenKartArtistDebugToggle"
	toggle.AnchorPoint = Vector2.new(1, 0)
	toggle.Position = UDim2.new(1, -10, 0, 8)
	toggle.Size = UDim2.fromOffset(96, 24)
	toggle.BackgroundColor3 = Color3.fromRGB(70, 56, 20)
	toggle.BorderSizePixel = 0
	toggle.Font = Enum.Font.GothamBold
	toggle.TextSize = 12
	toggle.TextColor3 = Color3.fromRGB(255, 220, 110)
	toggle.Text = "ARTIST (F7)"
	toggle.Visible = false
	toggle.ZIndex = 5
	toggle.Parent = gui
	toggleButton = toggle
	toggle.Activated:Connect(function()
		menuOpen = not menuOpen
	end)
end

-- Frame step --------------------------------------------------------------------------------------------------------

-- Flight-key action: bound only while a solo Artist Debug flight / free-fly session is active and unbound on exit, menu
-- (TextBox focus) or multiplayer, so Roblox's I / O camera zoom works normally again. Priority High + 100 beats the
-- default camera's RbxCameraKeypress (2000). Only I and K: W A S D / Q / E / Shift stay with the kart.
local FLIGHT_ACTION = "OpenKartArtistDebugKeys"
local flightActionBound = false

local function flightActionHandler(
	_name: string,
	state: Enum.UserInputState,
	input: InputObject
): Enum.ContextActionResult
	if state == Enum.UserInputState.Begin then
		DebugKeys.record(keyTracker, "action", input.KeyCode.Name, true)
	elseif state == Enum.UserInputState.End or state == Enum.UserInputState.Cancel then
		DebugKeys.record(keyTracker, "action", input.KeyCode.Name, false)
	end
	if UserInputService:GetFocusedTextBox() ~= nil then
		return Enum.ContextActionResult.Pass
	end
	return Enum.ContextActionResult.Sink
end

local function syncFlightAction(active: boolean)
	if active and not flightActionBound then
		flightActionBound = true
		ContextActionService:BindActionAtPriority(
			FLIGHT_ACTION,
			flightActionHandler,
			false,
			Enum.ContextActionPriority.High.Value + 100,
			Enum.KeyCode.I,
			Enum.KeyCode.K
		)
	elseif not active and flightActionBound then
		flightActionBound = false
		ContextActionService:UnbindAction(FLIGHT_ACTION)
	end
end

local function heldKeys(mayFly: boolean): { [string]: boolean }
	local names: { string } = {}
	local polled: { [string]: boolean } = {}
	for _, keyName in FreeFlyMath.KEYS do
		local name: string = keyName
		table.insert(names, name)
		local code = (Enum.KeyCode :: any)[name]
		if code ~= nil and UserInputService:IsKeyDown(code) then
			polled[name] = true
		end
	end
	return DebugKeys.held(keyTracker, names, polled, UserInputService:GetFocusedTextBox() ~= nil, mayFly)
end

local function engageCamera(camera: Camera)
	local cf = camera.CFrame
	local look = cf.LookVector
	local yaw = math.atan2(look.X, -look.Z)
	local pitch = math.asin(math.clamp(look.Y, -1, 1))
	camState = FreeFlyMath.newCamera({ x = cf.Position.X, y = cf.Position.Y, z = cf.Position.Z }, yaw, pitch)
end

local function frame(dt: number)
	local session = ClientSessionState.get()
	local racing = session.phase == "RACING"
	local eff = effective()
	local ctx = currentContext()
	local mayFly = ArtistDebug.clientMayFly(settingsView(), ctx)

	-- Dropping out: multiplayer, Artist Debug off, or no race. This runs every frame, so entering multiplayer ends the
	-- free-fly camera and the flight request on the very next frame.
	if not (racing and mayFly) then
		if freeFlyEngaged and UserInputService.MouseBehavior == Enum.MouseBehavior.LockCurrentPosition then
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
		end
		freeFlyWanted = false
		freeFlyEngaged = false
		flyAxis = 0
		camState = nil
	end

	syncFlightAction(racing and mayFly and eff.enabled)
	local keys = if racing and mayFly then heldKeys(true) else heldKeys(false)
	if racing and mayFly then
		if freeFlyWanted then
			local camera = Workspace.CurrentCamera
			if camera ~= nil then
				if camState == nil then
					engageCamera(camera)
				end
				freeFlyEngaged = true
				local axes = FreeFlyMath.axesFromKeys(keys)
				local cs = camState :: FreeFlyMath.CameraState
				local pitchDelta: number? = nil
				if UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2) then
					UserInputService.MouseBehavior = Enum.MouseBehavior.LockCurrentPosition
					local delta = UserInputService:GetMouseDelta()
					pitchDelta = -delta.Y * 0.004
					cs.yaw += delta.X * 0.004
				elseif UserInputService.MouseBehavior == Enum.MouseBehavior.LockCurrentPosition then
					UserInputService.MouseBehavior = Enum.MouseBehavior.Default
				end
				FreeFlyMath.stepCamera(cs, axes, dt, keys[FreeFlyMath.KEYS.fast] == true, pitchDelta)
				if camera.CameraType ~= Enum.CameraType.Scriptable then
					camera.CameraType = Enum.CameraType.Scriptable
				end
				local look = FreeFlyMath.lookVector(cs)
				local pos = Vector3.new(cs.pos.x, cs.pos.y, cs.pos.z)
				camera.CFrame = CFrame.lookAt(pos, pos + Vector3.new(look.x, look.y, look.z))
			end
		else
			if freeFlyEngaged and UserInputService.MouseBehavior == Enum.MouseBehavior.LockCurrentPosition then
				UserInputService.MouseBehavior = Enum.MouseBehavior.Default
			end
			freeFlyEngaged = false
			camState = nil
		end
		flyAxis = FreeFlyMath.kartFlyAxis(keys, freeFlyEngaged)
	end

	-- Views
	local d = deps
	local track = if d ~= nil and racing then d.getTrack() else nil
	local race = if d ~= nil and racing then d.getLocalRace() else nil
	if eff.checkDebug and track ~= nil and race ~= nil then
		updateCheckView(track, race)
	elseif checkBuiltFor ~= nil then
		clearCheckView()
	end
	if eff.trackDebug and track ~= nil then
		if trackBuiltFor ~= track then
			buildTrackView(track)
		end
	elseif trackBuiltFor ~= nil then
		clearTrackView()
	end
	if collisionWanted and eff.enabled and racing then
		stepCollisionView()
	elseif next(collisionOriginals) ~= nil then
		restoreCollision()
		collisionWanted = collisionWanted and eff.enabled
	end

	-- Menu
	if menuGui ~= nil then
		if not eff.enabled then
			menuOpen = false
		end
		menuGui.Enabled = eff.enabled
		local panel = menuGui:FindFirstChild("Panel")
		if panel ~= nil and panel:IsA("GuiObject") then
			panel.Visible = menuOpen and eff.enabled
		end
		if menuRefresh ~= nil then
			menuRefresh()
		end
	end
end

-- Quick launch ------------------------------------------------------------------------------------------------------

local function runAutoQuickLaunch()
	local lp = Players.LocalPlayer
	if lp == nil then
		return
	end
	local playerGui = lp:WaitForChild("PlayerGui")
	-- Wait for the boot screen to finish and the saved settings to arrive; then the menu is up.
	while playerGui:FindFirstChild("OpenKartBootGui") ~= nil do
		task.wait(0.25)
	end
	task.wait(1.5)
	if ClientSessionState.get().phase ~= "MENU" then
		return
	end
	local req = ArtistDebug.readQuickLaunch(readAttribute)
	if req == nil then
		return
	end
	if not ArtistDebug.quickLaunchAllowed(IS_STUDIO, settingsView(), currentContext()) then
		warn("[OpenKart][ArtistDebug] quick-launch flags ignored: solo-only, and they need Studio or Artist Debug mode")
		return
	end
	print(
		string.format(
			"[OpenKart][ArtistDebug] quick launch: track=%s karts=%s raceNow=%s cutscene=%s",
			tostring(req.trackId),
			tostring(req.kartCount),
			tostring(req.raceNow),
			tostring(req.cutscene)
		)
	)
	sendQuickLaunch(req)
end

function ArtistDebugClient.init(d: Deps)
	if initialized then
		return
	end
	initialized = true
	deps = d
	buildMenu()
	-- After the main client frame (Camera + 1) and the watchdog (Camera + 2): the free-fly camera writes last.
	RunService:BindToRenderStep("OpenKartArtistDebug", Enum.RenderPriority.Camera.Value + 3, frame)
	-- Flight keys: tracked on every route, regardless of gameProcessedEvent (Roblox's camera claims I as zoom).
	local trackedNames: { [string]: boolean } = {}
	for _, keyName in FreeFlyMath.KEYS do
		trackedNames[keyName] = true
	end
	local function trackKey(input: InputObject, isDown: boolean, processed: boolean)
		if input.UserInputType == Enum.UserInputType.Keyboard and trackedNames[input.KeyCode.Name] == true then
			DebugKeys.record(keyTracker, "event", input.KeyCode.Name, isDown, processed)
		end
	end
	UserInputService.InputEnded:Connect(function(input: InputObject, processed: boolean)
		trackKey(input, false, processed)
	end)
	UserInputService.WindowFocusReleased:Connect(function()
		DebugKeys.clear(keyTracker)
	end)
	-- Third route: a high-priority action on I / K, bound only while solo flight / free-fly is active (see
	-- syncFlightAction in frame()) so it also keeps the default camera's I / O zoom off them only then.
	UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
		trackKey(input, true, processed)
		if processed then
			return
		end
		if input.KeyCode == MENU_HOTKEY and effective().enabled then
			menuOpen = not menuOpen
		elseif
			input.KeyCode == Enum.KeyCode.F2
			and (UserInputService:IsKeyDown(Enum.KeyCode.LeftControl) or UserInputService:IsKeyDown(
				Enum.KeyCode.RightControl
			))
			and effective().enabled
		then
			-- STK: Ctrl+F2 first-person camera, Ctrl+F1 back to the normal camera (debug.cpp:L1475-L1496)
			freeFlyWanted = not freeFlyWanted
		elseif
			input.KeyCode == Enum.KeyCode.F1
			and (
				UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
				or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
			)
		then
			freeFlyWanted = false
		end
	end)
	task.spawn(runAutoQuickLaunch)
end

return ArtistDebugClient
