--!strict
-- src/client/menu/online/OnlineHubScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/online/online.stkgui, src/states_screens/online/online_screen.cpp and the news list of
-- src/addons/news_manager.cpp (STK 1.5): "News From OK Blog" with its dates, and below it the icon buttons. STK splits
-- servers into local, global and by address; OpenKart has one list (docs/divergences.md "Menus like STK 1.5"). A post opens in
-- a larger reader; STK opens the web page of the post, which Roblox does not allow.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("../ClassicSkin")
local OnlineGamepad = require("./OnlineGamepad")
local OnlineWidgets = require("./OnlineWidgets")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local NewsData = require(Shared.menu.NewsData)

local OnlineHubScreen = {}

export type Handle = {
	show: () -> (),
	hide: () -> (),
	openPost: (index: number) -> (),
}

local ROW_PX = 46

function OnlineHubScreen.build(
	frame: Frame,
	ctx: OnlineWidgets.Ctx,
	onBack: () -> (),
	onFind: () -> (),
	onCreate: () -> (),
	onProfile: () -> ()
): Handle
	ctx.makeBack(frame, onBack)
	ctx.makeHeader(frame, "Online")

	-- online.stkgui:L9-L20: news on the left, the logo on the right
	local box = OnlineWidgets.panel(frame, "NewsPanel", UDim2.fromScale(0.05, 0.12), UDim2.fromScale(0.9, 0.55))
	local header = Instance.new("ImageLabel")
	header.Name = "NewsHeader"
	header.Position = UDim2.fromOffset(10, 9)
	header.Size = UDim2.new(0.68, -18, 0, 32)
	header.BackgroundTransparency = 1
	header.ZIndex = 10
	ClassicSkin.applyChrome(header, "listHeader")
	header.Parent = box
	SkinWidgets.label(header, "Title", NewsData.HEADING, UDim2.fromScale(0.02, 0.08), UDim2.fromScale(0.72, 0.84), 20)
	SkinWidgets.label(
		header,
		"Date",
		"Date",
		UDim2.fromScale(0.76, 0.08),
		UDim2.fromScale(0.22, 0.84),
		20,
		Enum.TextXAlignment.Right
	)
	local list = SkinWidgets.makeList(box, "NewsList", UDim2.fromOffset(10, 43), UDim2.new(0.68, -10, 1, -54))

	local logo = Instance.new("TextLabel")
	logo.Name = "OpenKartLogo"
	logo.BackgroundTransparency = 1
	logo.Position = UDim2.fromScale(0.71, 0.25)
	logo.Size = UDim2.fromScale(0.26, 0.5)
	logo.TextScaled = true
	logo.Text = "OpenKart"
	logo.ZIndex = 12
	ClassicSkin.applyHeaderGradient(logo)
	logo.Parent = box
	local logoLimit = Instance.new("UITextSizeConstraint")
	logoLimit.MaxTextSize = 64
	logoLimit.Parent = logo

	-- The reader: the whole post on a larger sheet
	local reader = OnlineWidgets.modal(frame, "NewsReader", UDim2.fromScale(0.82, 0.86))
	local postTitle = OnlineWidgets.label(
		reader.card,
		"PostTitle",
		"",
		UDim2.fromScale(0.04, 0.03),
		UDim2.fromScale(0.92, 0.1),
		{ title = true, maxSize = 30, align = Enum.TextXAlignment.Center }
	)
	local postDate = OnlineWidgets.label(
		reader.card,
		"PostDate",
		"",
		UDim2.fromScale(0.04, 0.13),
		UDim2.fromScale(0.92, 0.06),
		{ maxSize = 18, align = Enum.TextXAlignment.Center, color = OnlineWidgets.DIM }
	)
	local sheet = Instance.new("ScrollingFrame")
	sheet.Name = "PostScroll"
	sheet.Position = UDim2.fromScale(0.05, 0.2)
	sheet.Size = UDim2.new(0.9, 0, 0.8, -92)
	sheet.BackgroundTransparency = 1
	sheet.BorderSizePixel = 0
	sheet.ScrollBarThickness = 8
	sheet.ScrollBarImageColor3 = Color3.fromRGB(90, 90, 90)
	sheet.ScrollingDirection = Enum.ScrollingDirection.Y
	sheet.AutomaticCanvasSize = Enum.AutomaticSize.Y
	sheet.CanvasSize = UDim2.new()
	sheet.ZIndex = 12
	sheet.Parent = reader.card
	local body = Instance.new("TextLabel")
	body.Name = "PostBody"
	body.AutomaticSize = Enum.AutomaticSize.Y
	body.Size = UDim2.new(1, -14, 0, 0)
	body.BackgroundTransparency = 1
	body.Font = ClassicSkin.FONT_BODY
	body.TextSize = 20
	body.LineHeight = 1.15
	body.TextWrapped = true
	body.TextXAlignment = Enum.TextXAlignment.Left
	body.TextYAlignment = Enum.TextYAlignment.Top
	body.TextColor3 = OnlineWidgets.INK
	body.ZIndex = 12
	body:SetAttribute("OpenKartBaseTextSize", 20)
	body.Parent = sheet
	local ok = SkinWidgets.makeIconCell(reader.card, "ReaderOk", "GreenCheck", "OK", 0.28, 18)
	ok.button.Position = UDim2.new(0.5, -50, 1, -88)
	ok.button.Size = UDim2.fromOffset(100, 82)
	ctx.trackConn(ok.button.Activated:Connect(reader.hide))
	ctx.trackConn(reader.dimmer.Activated:Connect(reader.hide)) -- a click beside the sheet closes it too

	local function openPost(index: number)
		local post = NewsData.POSTS[index]
		if post == nil then
			return
		end
		postTitle.Text = post.title
		postDate.Text = post.date
		body.Text = (string.gsub(post.body, "%f[^\n%z]%- ", "•  "))
		sheet.CanvasPosition = Vector2.zero
		reader.show(ok.button)
	end

	for index, post in NewsData.POSTS do
		local row = SkinWidgets.addListRow(list, index, ROW_PX, function()
			openPost(index)
		end)
		row.Name = "Post_" .. index
		local icon = Instance.new("ImageLabel")
		icon.Name = "Icon"
		icon.AnchorPoint = Vector2.new(0, 0.5)
		icon.Position = UDim2.new(0, 6, 0.5, 0)
		icon.Size = UDim2.fromOffset(32, 32)
		icon.BackgroundTransparency = 1
		icon.ScaleType = Enum.ScaleType.Fit
		icon.ZIndex = 11
		ClassicSkin.setMenuIcon(icon, if post.headline == true then "NewsHeadline" else "News")
		icon.Parent = row
		SkinWidgets.label(row, "Title", post.title, UDim2.new(0, 48, 0.12, 0), UDim2.new(0.76, -52, 0.76, 0), 19)
		SkinWidgets.label(
			row,
			"Date",
			post.date,
			UDim2.fromScale(0.76, 0.12),
			UDim2.fromScale(0.22, 0.76),
			18,
			Enum.TextXAlignment.Right
		)
	end

	-- online.stkgui:L22-L39: the icon buttons, white captions on the background
	local tiles: { { name: string, caption: string, icon: string, focus: string, click: () -> () } } = {
		{ name = "FindServerTile", caption = "Find Server", icon = "FindServer", focus = "FindServer", click = onFind },
		{
			name = "CreateServerTile",
			caption = "Create Server",
			icon = "CreateServer",
			focus = "CreateServer",
			click = onCreate,
		},
		{
			name = "ProfileTile",
			caption = "Your Profile",
			icon = "OnlineProfile",
			focus = "OnlineProfileFocus",
			click = onProfile,
		},
	}
	local first: TextButton? = nil
	for index, tile in tiles do
		local cell = SkinWidgets.makeIconCell(frame, tile.name, tile.icon, tile.caption, 0.22, 22)
		cell.button.AnchorPoint = Vector2.new(0.5, 0)
		cell.button.Position = UDim2.fromScale(0.5 + (index - 2) * 0.24, 0.7)
		cell.button.Size = UDim2.fromScale(0.2, 0.27)
		cell.label:SetAttribute("OpenKartSkinRole", "FocusedText")
		cell.label.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
		cell.label.TextStrokeTransparency = 0.2
		ctx.trackConn(cell.button.Activated:Connect(tile.click))
		if tile.focus ~= tile.icon then
			ctx.trackConn(cell.button.MouseEnter:Connect(function()
				ClassicSkin.setMenuIcon(cell.icon, tile.focus)
			end))
			ctx.trackConn(cell.button.MouseLeave:Connect(function()
				ClassicSkin.setMenuIcon(cell.icon, tile.icon)
			end))
		end
		first = first or cell.button
	end

	local unbindBack: (() -> ())? = nil
	return {
		show = function()
			if unbindBack == nil then
				unbindBack = OnlineGamepad.bindBack("OpenKartOnlineHubBack", function()
					if reader.isOpen() then
						reader.hide()
					else
						onBack()
					end
				end)
			end
			OnlineGamepad.focus(first)
		end,
		hide = function()
			reader.hide()
			if unbindBack ~= nil then
				unbindBack()
				unbindBack = nil
			end
		end,
		openPost = openPost,
	}
end

return OnlineHubScreen
