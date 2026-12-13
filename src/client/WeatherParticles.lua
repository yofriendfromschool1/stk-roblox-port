--!strict
-- src/client/WeatherParticles.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/karts/controller/local_player_controller.cpp:L112-L130, L277-L289 (STK 1.5)
-- The camera-following box that rains or snows on this client. All the numbers come from shared/track/WeatherMath.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local VfxAssets = require(Shared.vfx.VfxAssets)
local WeatherController = require(Shared.track.WeatherController)
local WeatherMath = require(Shared.track.WeatherMath)

local PART_NAME = "OpenKartWeather"
local TELEPORT_SPEED = 150 -- studs/s: a faster camera jumped (rescue, respawn, new race)
local VELOCITY_SMOOTHING = 5 -- 1/s

local function vec(v: Vector3): WeatherMath.Vec
	return { x = v.X, y = v.Y, z = v.Z }
end

local function create(plan: WeatherMath.Plan): () -> ()
	local part = Instance.new("Part")
	part.Name = PART_NAME
	part.Size = Vector3.new(WeatherMath.BOX_STUDS, 1, WeatherMath.BOX_STUDS)
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1

	local emitter = Instance.new("ParticleEmitter")
	emitter.Texture = VfxAssets.get(plan.textureName)
	emitter.Color = ColorSequence.new(Color3.fromRGB(plan.color[1], plan.color[2], plan.color[3]))
	emitter.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, plan.size, plan.sizeEnvelope),
		NumberSequenceKeypoint.new(1, plan.size, plan.sizeEnvelope),
	})
	emitter.Shape = Enum.ParticleEmitterShape.Box
	emitter.ShapeStyle = Enum.ParticleEmitterShapeStyle.Volume
	emitter.EmissionDirection = Enum.NormalId.Bottom
	emitter.Speed = NumberRange.new(plan.speed)
	emitter.SpreadAngle = Vector2.new(plan.spreadDeg, plan.spreadDeg)
	emitter.Acceleration = Vector3.new(plan.accelX, 0, plan.accelZ)
	emitter.Lifetime = NumberRange.new(plan.lifetime * 0.9, plan.lifetime)
	emitter.Rate = plan.rate
	if plan.spins then
		emitter.Rotation = NumberRange.new(-180, 180)
		emitter.RotSpeed = NumberRange.new(-60, 60)
	end
	emitter.LightInfluence = 0.5
	emitter.Parent = part

	local lastPosition: Vector3? = nil
	local velocity = Vector3.zero
	local function follow(dt: number)
		local camera = Workspace.CurrentCamera
		if camera == nil then
			return
		end
		local cf = camera.CFrame
		local previous = lastPosition
		lastPosition = cf.Position
		if previous ~= nil and dt > 0 then
			local measured = (cf.Position - previous) / dt
			if measured.Magnitude > TELEPORT_SPEED then
				velocity = Vector3.zero
			else
				velocity = velocity:Lerp(measured, math.min(1, dt * VELOCITY_SMOOTHING))
			end
		end
		local center = WeatherMath.emitterCenter(vec(cf.Position), vec(velocity), vec(cf.LookVector), plan)
		part.CFrame = CFrame.new(center.x, center.y, center.z)
	end
	follow(0)
	part.Parent = Workspace
	local connection = RunService.Heartbeat:Connect(follow)

	return function()
		connection:Disconnect()
		part:Destroy()
	end
end

-- 2 = "Enabled", the SettingsSchema default, until the saved settings arrive.
return WeatherController.new({ create = create }, 2)
