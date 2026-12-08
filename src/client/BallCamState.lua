--!strict
-- src/client/BallCamState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The soccer ball camera toggle, shared by the key / gamepad binding, the touch button, the camera and
-- the HUD. Only exists during a soccer race; leaving one returns to the follow camera.
-- STK instead swaps it in for look-back (user_config.hpp:L1070-L1072, docs/divergences.md).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local BallCam = require(Shared.camera.BallCam)
local CameraNormal = require(Shared.camera.CameraNormal)
local KartTuning = require(Shared.KartTuning)
local Math3D = require(Shared.sim.Math3D)

local ClientArenaBall = require("./ClientArenaBall")
local ClientModeState = require("./ClientModeState")
local ClientSessionState = require("./ClientSessionState")

local BallCamState = {}

local on = false
local camera = BallCam.createState()

-- A soccer match is running.
function BallCamState.available(): boolean
	local session = ClientSessionState.get()
	return session.phase == "RACING" and session.config.raceType == "SOCCER"
end

function BallCamState.isOn(): boolean
	return on and BallCamState.available()
end

function BallCamState.toggle()
	on = BallCamState.available() and not on
end

-- Whether the camera should be on the ball right now: karts and ball are put back during the goal
-- phase, which is shown with the follow camera; the player's choice returns afterwards.
function BallCamState.wanted(): boolean
	if not BallCamState.isOn() then
		return false
	end
	local mode = ClientModeState.get()
	local arena = if mode ~= nil then mode.arena else nil
	return arena == nil or arena.goalPhase ~= true
end

-- Turns the follow camera's output into the ball camera's, blending while it toggles.
function BallCamState.applyCamera(
	car: CameraNormal.Output,
	kartPos: Math3D.Vec3,
	kartRot: Math3D.Quat,
	lookBack: boolean,
	exploding: boolean,
	raycast: ((origin: Math3D.Vec3, dir: Math3D.Vec3, length: number) -> BallCam.RayHit?)?,
	dt: number
): CameraNormal.Output
	if not BallCamState.available() then
		BallCam.reset(camera)
		return car
	end
	return BallCam.step(camera, car, {
		kartPos = kartPos,
		kartRot = kartRot,
		ballPos = ClientArenaBall.getSimRenderPos(),
		enabled = BallCamState.wanted() and not exploding,
		lookBack = lookBack,
		raycast = raycast,
	}, dt, KartTuning.camera.ballCam)
end

ClientSessionState.subscribe(function()
	if not BallCamState.available() then
		on = false
		BallCam.reset(camera)
	end
end)

if RunService:IsStudio() then
	local player = Players.LocalPlayer
	player:GetAttributeChangedSignal("OpenKartDebugBallCam"):Connect(function()
		on = BallCamState.available() and player:GetAttribute("OpenKartDebugBallCam") == true
	end)
end

return BallCamState
