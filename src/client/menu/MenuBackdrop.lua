--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported from data/skins/classic/stkskin.xml, src/states_screens/main_menu_screen.cpp and the kart view of
-- src/guiengine/widgets/{player_kart_widget,model_view_widget}.cpp (STK 1.5): the menu background and the turning kart,
-- which plays its own selection or winning animation (KartPreviewClip).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local AddonKartPreview = require(Shared.addons.AddonKartPreview)
local AddonClient = require("../AddonClient")
local ClientSettingsState = require("../ClientSettingsState")
local KartAnimator = require("../kart/KartAnimator")
local KartPreviewClip = require(Shared.kart.KartPreviewClip)

export type Backdrop = {
	frame: Frame,
	viewport: ViewportFrame,
	setActive: (active: boolean, showKart: boolean?) -> (),
	setViewportRect: (pos: UDim2, size: UDim2) -> (),
	setKart: (kartId: string) -> (),
	setTint: (color: Color3) -> (),
	setSkin: (skin: SettingsSchema.SkinName) -> (),
	destroy: () -> (),
}

local MenuBackdrop = {}

local TURN_RAD_PER_SEC = math.rad(35) -- setRotateContinuously(35.0f)
local CAMERA_FOV = 34
local CAMERA_PITCH = math.rad(13)
local MARGIN = 1.1 -- around the kart; arms and wings reach past the pose it is measured in

function MenuBackdrop.create(parent: Instance): Backdrop
	local frame = Instance.new("Frame")
	frame.Name = "StkMenuBackdrop"
	frame.Size = UDim2.fromScale(1, 1)
	frame.BackgroundColor3 = Color3.fromRGB(28, 72, 134)
	frame.BorderSizePixel = 0
	frame.ZIndex = 1
	frame.Parent = parent

	-- Skin background (data/skins/classic/stkskin.xml:L18, data/skins/cartoon/stkskin.xml:L17)
	local bgImg = Instance.new("ImageLabel")
	bgImg.Name = "ClassicBackground"
	bgImg.Size = UDim2.fromScale(1, 1)
	bgImg.BackgroundTransparency = 1
	bgImg.BorderSizePixel = 0
	bgImg.Image = SkinIconResolver.getChrome("Classic", "background").image
	bgImg.ScaleType = Enum.ScaleType.Crop
	bgImg.ZIndex = 1
	bgImg.Parent = frame

	local viewport = Instance.new("ViewportFrame")
	viewport.Name = "TuxViewport"
	viewport.Size = UDim2.fromScale(0.46, 0.46)
	viewport.Position = UDim2.fromScale(0.50, 0.04)
	viewport.BackgroundTransparency = 1
	viewport.Ambient = Color3.fromRGB(190, 200, 220)
	viewport.LightColor = Color3.fromRGB(255, 245, 225)
	viewport.LightDirection = Vector3.new(-0.5, -1, -0.4)
	viewport.ZIndex = 3
	viewport.Parent = frame

	local world = Instance.new("WorldModel")
	world.Parent = viewport

	local cam = Instance.new("Camera")
	cam.FieldOfView = CAMERA_FOV
	cam.Parent = viewport
	viewport.CurrentCamera = cam

	local kartPivot: Model? = nil
	local kartRest = CFrame.identity -- pivot of the kart before it turns
	local kartCenter = Vector3.zero
	local kartRadius, kartHeight = 1, 1
	local animator: KartAnimator.Animator? = nil
	local clip: KartPreviewClip.Clip? = nil
	local clipSeconds = 0.0
	local yaw = 0.0
	local currentKartId = ""
	local previewSeq = 0

	local function findKartTemplate(kartId: string): Instance?
		local assets = ReplicatedStorage:FindFirstChild("Assets") or ReplicatedStorage:WaitForChild("Assets", 5)
		local kartsFolder = if assets then assets:FindFirstChild("Karts") else nil
		return if kartsFolder then kartsFolder:FindFirstChild(kartId) else nil
	end

	local function isHydrated(template: Instance?): boolean
		return template ~= nil and template:IsA("Model") and template:GetAttribute("MeshesHydrated") == true
	end

	-- Stock karts hydrate their meshes on demand through the server.
	local function hydrateStockKart(kartId: string, template: Instance)
		if template:GetAttribute("MeshesHydrated") == true then
			return
		end
		local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
		local hydrateRf = if remotes then remotes:FindFirstChild("HydrateKart") else nil
		if hydrateRf and hydrateRf:IsA("RemoteFunction") then
			pcall(function()
				(hydrateRf :: RemoteFunction):InvokeServer(kartId)
			end)
		end
	end

	-- Far enough back for the whole turning circle, whatever the shape of the viewport.
	local function frameKart()
		local size = viewport.AbsoluteSize
		local aspect = if size.Y > 0 then size.X / size.Y else 1.5
		local tanV = math.tan(math.rad(CAMERA_FOV) / 2)
		local halfHeight = kartHeight / 2 + kartRadius * math.sin(CAMERA_PITCH)
		local dist = kartRadius + MARGIN * math.max(halfHeight / tanV, kartRadius / (tanV * aspect))
		local offset = Vector3.new(0, math.sin(CAMERA_PITCH), -math.cos(CAMERA_PITCH)) * dist
		cam.CFrame = CFrame.lookAt(kartCenter + offset, kartCenter)
	end
	viewport:GetPropertyChangedSignal("AbsoluteSize"):Connect(frameKart)

	-- Puts `template` on the turntable (replacing whatever is shown) unless the player already moved on.
	local function showTemplate(template: Instance, mySeq: number)
		if mySeq ~= previewSeq or not isHydrated(template) or not template:IsA("Model") then
			return
		end
		if kartPivot ~= nil then
			kartPivot:Destroy()
			kartPivot, animator, clip = nil, nil, nil
		end
		local clone = template:Clone()
		for _, desc in clone:GetDescendants() do
			if desc:IsA("BasePart") then
				desc.Anchored = true
				desc.CanCollide = false
				desc.CanQuery = false
			end
		end
		clone.Parent = world

		-- The driver's own animation. Without one (or with animations off) the kart holds its driving pose.
		local anim = KartAnimator.create(clone, template.Name)
		animator, clip, clipSeconds = anim, nil, 0
		local skeleton = if anim ~= nil then anim.skeleton else nil
		if anim ~= nil and skeleton ~= nil then
			clip = KartPreviewClip.pick(skeleton.data.frames, skeleton.data.tracks :: any)
			KartAnimator.poseAtFrame(anim, skeleton.data.frames.straight or 0)
		end

		-- Measured over what can be seen: karts carry invisible parts (hit boxes, props of other modes).
		local low, high = Vector3.one * math.huge, -Vector3.one * math.huge
		for _, part in clone:GetDescendants() do
			if part:IsA("BasePart") and part.Transparency < 0.98 then
				local half = part.Size / 2
				for _, sx in { -1, 1 } do
					for _, sy in { -1, 1 } do
						for _, sz in { -1, 1 } do
							local corner = part.CFrame * (half * Vector3.new(sx, sy, sz))
							low, high = low:Min(corner), high:Max(corner)
						end
					end
				end
			end
		end
		if low.X > high.X then
			low, high = -Vector3.one, Vector3.one
		end
		kartCenter = (low + high) / 2
		kartRadius = Vector2.new(high.X - low.X, high.Z - low.Z).Magnitude / 2
		kartHeight = high.Y - low.Y
		kartRest = clone:GetPivot()
		kartPivot = clone
		frameKart()
	end

	local function loadKartIntoViewport(kartId: string)
		previewSeq += 1
		local mySeq = previewSeq
		currentKartId = kartId
		task.spawn(function()
			local template = findKartTemplate(kartId)
			if not AddonKartPreview.isAddonKart(kartId) then
				if template == nil then
					return
				end
				hydrateStockKart(kartId, template)
				showTemplate(template, mySeq)
				return
			end
			-- Add-on kart: its own model once hydrated; otherwise Tux is only a placeholder while it streams in.
			if not isHydrated(template) then
				local tux = findKartTemplate(AddonKartPreview.PLACEHOLDER_ID)
				if tux ~= nil then
					hydrateStockKart(AddonKartPreview.PLACEHOLDER_ID, tux)
					showTemplate(tux, mySeq)
				end
				local ready = AddonKartPreview.hydrate({
					isHydrated = function(id: string): boolean
						return isHydrated(findKartTemplate(id))
					end,
					prepare = function(id: string): (boolean, string?)
						return AddonClient.prepare(id)
					end,
					wait = function(seconds: number)
						task.wait(seconds)
					end,
					isCurrent = function(): boolean
						return mySeq == previewSeq
					end,
				}, kartId)
				if not ready then
					return -- Tux stays up; the kart tile still works and the add-on kart is used in the race
				end
				template = findKartTemplate(kartId)
			end
			if template ~= nil then
				showTemplate(template, mySeq)
			end
		end)
	end

	loadKartIntoViewport("tux")

	local active = true
	local showViewport = true
	local renderConn: RBXScriptConnection? = nil

	renderConn = RunService.RenderStepped:Connect(function(dt: number)
		if not active or not showViewport or kartPivot == nil then
			return
		end
		yaw = (yaw + dt * TURN_RAD_PER_SEC) % (math.pi * 2)
		kartPivot:PivotTo(CFrame.new(kartCenter) * CFrame.Angles(0, yaw, 0) * CFrame.new(-kartCenter) * kartRest)
		local anim, loop = animator, clip
		if anim ~= nil and loop ~= nil and ClientSettingsState.get().graphics.kartAnimations then
			clipSeconds += dt
			KartAnimator.poseAtFrame(anim, KartPreviewClip.frameAt(loop, anim.anim.fps, clipSeconds))
		end
	end)

	local function setActive(isActive: boolean, showKart: boolean?)
		active = isActive == true
		showViewport = if showKart ~= nil then showKart else active
		frame.Visible = active
		viewport.Visible = active and showViewport
	end

	local function setViewportRect(pos: UDim2, size: UDim2)
		viewport.Position = pos
		viewport.Size = size
	end

	local function destroy()
		if renderConn ~= nil then
			renderConn:Disconnect()
			renderConn = nil
		end
		frame:Destroy()
	end

	local function setKart(kartId: string)
		if kartId == currentKartId and kartPivot ~= nil then
			return
		end
		loadKartIntoViewport(kartId)
	end

	local function setTint(color: Color3)
		bgImg.ImageColor3 = color
	end

	local function setSkin(skin: SettingsSchema.SkinName)
		bgImg.Image = SkinIconResolver.getChrome(skin, "background").image
	end

	return {
		frame = frame,
		viewport = viewport,
		setActive = setActive :: any,
		setViewportRect = setViewportRect,
		setKart = setKart,
		setTint = setTint,
		setSkin = setSkin,
		destroy = destroy,
	}
end

return MenuBackdrop
