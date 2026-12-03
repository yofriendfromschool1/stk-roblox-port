--!strict
-- src/client/menu/HelpPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/help/help{1,2,3}.stkgui (STK 1.5)
-- In-race and menu Help panel with Controls, Gameplay, and Powerups tabs.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./ClassicSkin")
local ClientSettingsState = require("../ClientSettingsState")
local ItemTuning = require(Shared.ItemTuning)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)

export type Panel = {
	root: Frame,
	refresh: () -> (),
	destroy: () -> (),
}

local HelpPanel = {}

local POWERUP_DESCRIPTIONS: { { id: number, name: string, desc: string } } = {
	{
		id = ItemTuning.POWERUP_BUBBLEGUM,
		name = "BubbleGum",
		desc = "Protect yourself with a shield, or use while looking back to leave a sticky pink puddle behind you.",
	},
	{
		id = ItemTuning.POWERUP_ZIPPER,
		name = "Zipper",
		desc = "Gives you a strong speed boost. Watch your steering so you stay on the track!",
	},
	{
		id = ItemTuning.POWERUP_CAKE,
		name = "Cake",
		desc = "Thrown at the closest rival; best on short ranges and long straights. Explodes on impact.",
	},
	{
		id = ItemTuning.POWERUP_PLUNGER,
		name = "Plunger",
		desc = "Throw forward to pull an opponent back, or throw while looking back to block their view.",
	},
	{
		id = ItemTuning.POWERUP_BOWLING,
		name = "Bowling Ball",
		desc = "Rolls straight until it strikes a kart and can bounce off walls. Looking back throws it behind you.",
	},
	{
		id = ItemTuning.POWERUP_PARACHUTE,
		name = "Parachute",
		desc = "Slows down all karts currently ahead of you.",
	},
	{
		id = ItemTuning.POWERUP_SWITCH,
		name = "Swapper",
		desc = "Transforms gift boxes into bananas, nitro cans into bubblegums, and vice versa for a short time.",
	},
	{
		id = ItemTuning.POWERUP_RUBBERBALL,
		name = "Basket Ball",
		desc = "Bounces after the race leader and squashes or slows down karts in its path.",
	},
	{
		id = ItemTuning.POWERUP_SWATTER,
		name = "Swatter",
		desc = "Squashes nearby karts to slow them down, and can swat away parachutes and bombs.",
	},
	{
		id = ItemTuning.POWERUP_ANVIL,
		name = "Anvil",
		desc = "Drops a heavy weight onto the leading kart to slow them down.",
	},
}

local GAMEPLAY_TIPS: { { title: string, iconKey: string, text: string } } = {
	{
		title = "Gift Boxes & Powerups",
		iconKey = "ModeNormal",
		text = "Collect blue gift boxes on the track to receive random powerups. You can stack multiple of the same item!",
	},
	{
		title = "Nitro Boost",
		iconKey = "StatNitro",
		text = "Collect nitro bottles to fill the nitro gauge at the bottom-right. Hold Nitro while accelerating for extra speed.",
	},
	{
		title = "Skidding & Drift Boosts",
		iconKey = "StatSpeed",
		text = "Hold Drift while turning to skid around corners. Holding a skid charges yellow (1s) and red (3s) drift boosts released when you straighten out.",
	},
	{
		title = "Startup Boost",
		iconKey = "StatAccel",
		text = "Press Accelerate right at 'Set!' before 'Go!' for a startup speed burst. Pressing too early causes a brief engine stall.",
	},
	{
		title = "Slipstreaming",
		iconKey = "ModeTimeTrial",
		text = "Draft closely behind another kart to charge a slipstream funnel, then pull out to gain a temporary speed boost.",
	},
}

local function makeScroll(parent: Instance, name: string): ScrollingFrame
	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = name
	scroll.Size = UDim2.fromScale(1, 1)
	scroll.CanvasSize = UDim2.fromOffset(0, 0)
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.ScrollBarThickness = 6
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ZIndex = 10
	scroll.Parent = parent
	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 8)
	layout.Parent = scroll
	return scroll
end

local function makeSectionHeading(parent: Instance, order: number, text: string): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.Name = "Heading_" .. order
	lbl.LayoutOrder = order
	lbl.Size = UDim2.new(1, -12, 0, 26)
	lbl.BackgroundTransparency = 1
	lbl.Font = ClassicSkin.FONT_TITLE
	lbl.TextSize = 18
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextColor3 = ClassicSkin.COLOR_TEXT_EMPHASIS
	lbl.Text = text
	lbl.ZIndex = 12
	lbl:SetAttribute("OpenKartSkinRole", "EmphasisText")
	lbl:SetAttribute("OpenKartBaseTextSize", 18)
	lbl.Parent = parent
	return lbl
end

function HelpPanel.create(parent: Instance, trackConn: (RBXScriptConnection) -> ()): Panel
	local root = Instance.new("Frame")
	root.Name = "HelpPanel"
	root.Position = UDim2.fromScale(0.02, 0.11)
	root.Size = UDim2.fromScale(0.96, 0.86)
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.ZIndex = 8
	root.Parent = parent

	local tabCol = Instance.new("Frame")
	tabCol.Name = "TabBar"
	tabCol.Position = UDim2.fromScale(0, 0)
	tabCol.Size = UDim2.fromScale(0.20, 1)
	tabCol.BackgroundTransparency = 1
	tabCol.ZIndex = 10
	tabCol.Parent = root
	local tabLayout = Instance.new("UIListLayout")
	tabLayout.SortOrder = Enum.SortOrder.LayoutOrder
	tabLayout.Padding = UDim.new(0, 8)
	tabLayout.Parent = tabCol

	local contentBox =
		ClassicSkin.makeGlassBox(root, "ContentBox", UDim2.fromScale(0.22, 0), UDim2.fromScale(0.78, 1), 9)

	local tabs = {
		{ id = "controls", label = "Controls", icon = "OptionsInput" },
		{ id = "gameplay", label = "Gameplay", icon = "ModeNormal" },
		{ id = "powerups", label = "Powerups", icon = "ModeTimeTrial" },
	}
	local activeTab = "controls"
	local tabButtons: { [string]: TextButton } = {}
	local tabBgs: { [string]: ImageLabel } = {}
	local pages: { [string]: Frame } = {}

	for idx, t in ipairs(tabs) do
		local btn = Instance.new("TextButton")
		btn.Name = "Tab_" .. t.id
		btn.LayoutOrder = idx
		btn.Size = UDim2.fromScale(1, 0.22)
		btn.BackgroundTransparency = 1
		btn.BorderSizePixel = 0
		btn.Text = ""
		btn.ZIndex = 12
		btn.Parent = tabCol
		local maxHeight = Instance.new("UISizeConstraint")
		maxHeight.MaxSize = Vector2.new(math.huge, 66)
		maxHeight.Parent = btn

		local bg = Instance.new("ImageLabel")
		bg.Size = UDim2.fromScale(1, 1)
		bg.BackgroundTransparency = 1
		ClassicSkin.applyChrome(bg, "tabVert", 66)
		bg.ZIndex = 11
		bg.Parent = btn

		local ico = Instance.new("ImageLabel")
		ico.BackgroundTransparency = 1
		ico.AnchorPoint = Vector2.new(0, 0.5)
		ico.Position = UDim2.new(0, 10, 0.5, 0)
		ico.Size = UDim2.fromScale(0.6, 0.6)
		ico.SizeConstraint = Enum.SizeConstraint.RelativeYY
		ClassicSkin.setMenuIcon(ico, t.icon)
		ico.ZIndex = 13
		ico.Parent = btn

		local tabLbl = Instance.new("TextLabel")
		tabLbl.Name = "TabText"
		tabLbl.BackgroundTransparency = 1
		tabLbl.Position = UDim2.new(0, 50, 0.2, 0)
		tabLbl.Size = UDim2.new(1, -70, 0.6, 0)
		tabLbl.Font = ClassicSkin.FONT_BODY
		tabLbl.TextScaled = true
		tabLbl.TextXAlignment = Enum.TextXAlignment.Left
		tabLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		tabLbl.Text = t.label
		tabLbl.ZIndex = 13
		tabLbl.Parent = btn
		local tabTextLimit = Instance.new("UITextSizeConstraint")
		tabTextLimit.MaxTextSize = 16
		tabTextLimit.Parent = tabLbl

		local page = Instance.new("Frame")
		page.Name = "Page_" .. t.id
		page.Position = UDim2.fromOffset(14, 14)
		page.Size = UDim2.new(1, -28, 1, -28)
		page.BackgroundTransparency = 1
		page.BorderSizePixel = 0
		page.Visible = (t.id == activeTab)
		page.ZIndex = 10
		page.Parent = contentBox

		tabButtons[t.id] = btn
		tabBgs[t.id] = bg
		pages[t.id] = page
	end

	-- Page 1: Controls
	local controlsScroll = makeScroll(pages.controls, "ControlsScroll")
	makeSectionHeading(controlsScroll, 1, "Keyboard Controls")
	local kbLinesLabel = Instance.new("TextLabel")
	kbLinesLabel.Name = "KeyboardBindingsText"
	kbLinesLabel.LayoutOrder = 2
	kbLinesLabel.Size = UDim2.new(1, -12, 0, 0)
	kbLinesLabel.AutomaticSize = Enum.AutomaticSize.Y
	kbLinesLabel.BackgroundTransparency = 1
	kbLinesLabel.Font = ClassicSkin.FONT_BODY
	kbLinesLabel.TextSize = 15
	kbLinesLabel.TextWrapped = true
	kbLinesLabel.TextXAlignment = Enum.TextXAlignment.Left
	kbLinesLabel.TextYAlignment = Enum.TextYAlignment.Top
	kbLinesLabel.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	kbLinesLabel.Text = ""
	kbLinesLabel.ZIndex = 12
	kbLinesLabel:SetAttribute("OpenKartSkinRole", "BodyText")
	kbLinesLabel:SetAttribute("OpenKartBaseTextSize", 15)
	kbLinesLabel.Parent = controlsScroll

	makeSectionHeading(controlsScroll, 3, "Gamepad & Touch Controls")
	local gpLinesLabel = Instance.new("TextLabel")
	gpLinesLabel.Name = "GamepadTouchText"
	gpLinesLabel.LayoutOrder = 4
	gpLinesLabel.Size = UDim2.new(1, -12, 0, 0)
	gpLinesLabel.AutomaticSize = Enum.AutomaticSize.Y
	gpLinesLabel.BackgroundTransparency = 1
	gpLinesLabel.Font = ClassicSkin.FONT_BODY
	gpLinesLabel.TextSize = 15
	gpLinesLabel.TextWrapped = true
	gpLinesLabel.TextXAlignment = Enum.TextXAlignment.Left
	gpLinesLabel.TextYAlignment = Enum.TextYAlignment.Top
	gpLinesLabel.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	gpLinesLabel.Text = ""
	gpLinesLabel.ZIndex = 12
	gpLinesLabel:SetAttribute("OpenKartSkinRole", "BodyText")
	gpLinesLabel:SetAttribute("OpenKartBaseTextSize", 15)
	gpLinesLabel.Parent = controlsScroll

	-- Page 2: Gameplay
	local gameplayScroll = makeScroll(pages.gameplay, "GameplayScroll")
	makeSectionHeading(gameplayScroll, 1, "Racing Basics")
	for idx, tip in ipairs(GAMEPLAY_TIPS) do
		local row = Instance.new("Frame")
		row.Name = "TipRow_" .. idx
		row.LayoutOrder = idx + 1
		row.Size = UDim2.new(1, -12, 0, 62)
		row.BackgroundTransparency = 1
		row.ZIndex = 11
		row.Parent = gameplayScroll

		local ico = Instance.new("ImageLabel")
		ico.Name = "Icon"
		ico.BackgroundTransparency = 1
		ico.Position = UDim2.fromOffset(4, 7)
		ico.Size = UDim2.fromOffset(48, 48)
		ClassicSkin.setMenuIcon(ico, tip.iconKey)
		ico.ScaleType = Enum.ScaleType.Fit
		ico.ZIndex = 12
		ico.Parent = row

		local lbl = Instance.new("TextLabel")
		lbl.Name = "Text"
		lbl.BackgroundTransparency = 1
		lbl.Position = UDim2.fromOffset(64, 2)
		lbl.Size = UDim2.new(1, -68, 1, -4)
		lbl.Font = ClassicSkin.FONT_BODY
		lbl.TextSize = 14
		lbl.TextWrapped = true
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextYAlignment = Enum.TextYAlignment.Center
		lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		lbl.Text = string.format("%s: %s", tip.title, tip.text)
		lbl.ZIndex = 12
		lbl:SetAttribute("OpenKartSkinRole", "BodyText")
		lbl:SetAttribute("OpenKartBaseTextSize", 14)
		lbl.Parent = row
	end

	-- Page 3: Powerups
	local powerupsScroll = makeScroll(pages.powerups, "PowerupsScroll")
	makeSectionHeading(powerupsScroll, 1, "Collected Powerups")
	local powerupIcons: { { id: number, image: ImageLabel } } = {}
	for idx, item in ipairs(POWERUP_DESCRIPTIONS) do
		local row = Instance.new("Frame")
		row.Name = "PowerupRow_" .. item.id
		row.LayoutOrder = idx + 1
		row.Size = UDim2.new(1, -12, 0, 56)
		row.BackgroundTransparency = 1
		row.ZIndex = 11
		row.Parent = powerupsScroll

		local ico = Instance.new("ImageLabel")
		ico.Name = "Icon"
		ico.BackgroundTransparency = 1
		ico.Position = UDim2.fromOffset(4, 4)
		ico.Size = UDim2.fromOffset(48, 48)
		ico.Image = SkinIconResolver.getPowerupIcon(item.id, ClassicSkin.getSkin())
		ico.ScaleType = Enum.ScaleType.Fit
		ico.ZIndex = 12
		ico.Parent = row
		table.insert(powerupIcons, { id = item.id, image = ico })

		local lbl = Instance.new("TextLabel")
		lbl.Name = "Desc"
		lbl.BackgroundTransparency = 1
		lbl.Position = UDim2.fromOffset(64, 2)
		lbl.Size = UDim2.new(1, -68, 1, -4)
		lbl.Font = ClassicSkin.FONT_BODY
		lbl.TextSize = 14
		lbl.TextWrapped = true
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextYAlignment = Enum.TextYAlignment.Center
		lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		lbl.Text = string.format("%s - %s", item.name, item.desc)
		lbl.ZIndex = 12
		lbl:SetAttribute("OpenKartSkinRole", "BodyText")
		lbl:SetAttribute("OpenKartBaseTextSize", 14)
		lbl.Parent = row
	end

	local function refresh()
		local s = ClientSettingsState.get()
		local skin = s.ui.skin :: SettingsSchema.SkinName
		local pal = ClassicSkin.getPalette(s.ui.skinVariant)
		for id, bg in pairs(tabBgs) do
			local selected = (id == activeTab)
			ClassicSkin.applyChrome(bg, if selected then "tabVertFocus" else "tabVert", 66)
			bg.ImageColor3 = if selected then pal.buttonFocusTint else pal.buttonTint
			pages[id].Visible = selected
			local tabLbl = tabButtons[id]:FindFirstChild("TabText")
			if tabLbl and tabLbl:IsA("TextLabel") then
				tabLbl.TextColor3 = if selected then pal.textFocused else pal.textNeutral
			end
		end

		local kb = s.input.keyboard
		kbLinesLabel.Text = table.concat({
			string.format("Accelerate: %s   |   Brake / Reverse: %s", kb.accelerate, kb.brake),
			string.format("Steer Left: %s   |   Steer Right: %s", kb.steerLeft, kb.steerRight),
			string.format("Drift / Skid: %s   |   Fire Powerup: %s", kb.drift, kb.fire),
			string.format("Nitro Boost: %s   |   Look Back: %s", kb.nitro, kb.lookBack),
			string.format("Rescue Kart: %s   |   Pause Race: P", kb.rescue),
		}, "\n")

		local gp = s.input.gamepad
		gpLinesLabel.Text = table.concat({
			string.format("Gamepad: Left Stick Steer, %s Accel, %s Brake", gp.accelerate, gp.brake),
			string.format(
				"Drift: %s  |  Fire: %s  |  Nitro: %s  |  Look Back: %s",
				gp.drift,
				gp.fire,
				gp.nitro,
				gp.lookBack
			),
			string.format("Rescue: %s (or Select)  |  Pause: Start", gp.rescue),
			"Touchscreen: Steering wheel / Arrow buttons / Tilt controls with on-screen Drift, Nitro, Fire, Look Back & Pause.",
			"Key bindings can be customized anytime in the Options menu.",
		}, "\n")

		for _, entry in ipairs(powerupIcons) do
			entry.image.Image = SkinIconResolver.getPowerupIcon(entry.id, skin :: any)
		end
	end

	for id, btn in pairs(tabButtons) do
		trackConn(btn.Activated:Connect(function()
			activeTab = id
			refresh()
		end))
	end

	local unsub = ClientSettingsState.subscribe(function()
		refresh()
	end)
	refresh()

	return {
		root = root,
		refresh = refresh,
		destroy = function()
			unsub()
			root:Destroy()
		end,
	}
end

return HelpPanel
