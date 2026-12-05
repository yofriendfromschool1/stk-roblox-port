--!strict
-- src/client/menu/online/OnlineHubScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/lan.stkgui:L14-L19 (STK 1.5): two large icon tiles, Find Server and
-- Create Server. STK's hub also offers WAN / address / profile entries; OpenKart has only the two
-- (docs/divergences.md "Online screens").

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("../ClassicSkin")
local OnlineGamepad = require("./OnlineGamepad")
local OnlineWidgets = require("./OnlineWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local MenuIcons = require(Shared.menu.MenuIcons)

local OnlineHubScreen = {}

export type Handle = {
	show: () -> (),
	hide: () -> (),
}

function OnlineHubScreen.build(
	frame: Frame,
	ctx: OnlineWidgets.Ctx,
	onBack: () -> (),
	onFind: () -> (),
	onCreate: () -> ()
): Handle
	ctx.makeBack(frame, onBack)
	ctx.makeHeader(frame, "Online Networking")

	-- OpenKart logo under the header (branding stays OpenKart, never a third-party logo)
	local logo = Instance.new("TextLabel")
	logo.Name = "OpenKartLogo"
	logo.BackgroundTransparency = 1
	logo.AnchorPoint = Vector2.new(0.5, 0)
	logo.Position = UDim2.fromScale(0.5, 0.095)
	logo.Size = UDim2.fromScale(0.34, 0.12)
	logo.TextScaled = true
	logo.Text = "OpenKart"
	logo.ZIndex = 12
	ClassicSkin.applyHeaderGradient(logo)
	logo.Parent = frame
	local logoLimit = Instance.new("UITextSizeConstraint")
	logoLimit.MaxTextSize = 44
	logoLimit.Parent = logo

	local find = OnlineWidgets.tile(
		frame,
		"FindServerTile",
		MenuIcons.FindServer,
		"Find Server",
		UDim2.fromScale(0.30, 0.24),
		UDim2.fromScale(0.5, 0.5),
		ctx,
		onFind
	)
	OnlineWidgets.tile(
		frame,
		"CreateServerTile",
		MenuIcons.CreateServer,
		"Create Server",
		UDim2.fromScale(0.70, 0.24),
		UDim2.fromScale(0.5, 0.5),
		ctx,
		onCreate
	)

	local unbindBack: (() -> ())? = nil
	return {
		show = function()
			if unbindBack == nil then
				unbindBack = OnlineGamepad.bindBack("OpenKartOnlineHubBack", onBack)
			end
			OnlineGamepad.focus(find)
		end,
		hide = function()
			if unbindBack ~= nil then
				unbindBack()
				unbindBack = nil
			end
		end,
	}
end

return OnlineHubScreen
