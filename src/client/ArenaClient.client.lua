--!strict
-- src/client/ArenaClient.client.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Entry point for the battle / soccer presentation: ball, flags, spare tires, team arrows and the match HUD.

local RunService = game:GetService("RunService")

local ArenaHud = require("./arena/ArenaHud")
local ArenaPresenter = require("./arena/ArenaPresenter")

local presenter = ArenaPresenter.create()
ArenaPresenter.connect(presenter)
local hud = ArenaHud.create()

RunService.RenderStepped:Connect(function(dt: number)
	ArenaPresenter.step(presenter, dt)
	ArenaHud.step(hud)
end)
