--!strict
-- src/client/menu/HelpPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/help/help{1,2,3,4,6,7}.stkgui (STK 1.5): vertical tabs on the left, a scrolling
-- page on the right. The text and tab list are shared/menu/HelpContent.lua. The back arrow and title belong to the
-- screen holding the panel (main menu Help screen, or the pause dialog's overlay).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./ClassicSkin")
local ClientSettingsState = require("../ClientSettingsState")
local HelpContent = require(Shared.menu.HelpContent)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)

export type Panel = {
	root: Frame,
	refresh: () -> (),
	destroy: () -> (),
}

local HelpPanel = {}

local ICON_PX = 48
local BODY_PX = 15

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

local function makeText(parent: Instance, order: number, text: string, role: string): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.LayoutOrder = order
	lbl.Size = UDim2.new(1, -14, 0, 0)
	lbl.AutomaticSize = Enum.AutomaticSize.Y
	lbl.BackgroundTransparency = 1
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextSize = BODY_PX
	lbl.TextWrapped = true
	lbl.RichText = true
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextYAlignment = Enum.TextYAlignment.Center
	lbl.TextColor3 = if role == "EmphasisText" then ClassicSkin.COLOR_TEXT_EMPHASIS else ClassicSkin.COLOR_TEXT_NEUTRAL
	lbl.Text = text
	lbl.ZIndex = 12
	lbl:SetAttribute("OpenKartSkinRole", role)
	lbl:SetAttribute("OpenKartBaseTextSize", BODY_PX)
	lbl.Parent = parent
	return lbl
end

local function escape(text: string): string
	return (string.gsub(text, "[<>&]", { ["<"] = "&lt;", [">"] = "&gt;", ["&"] = "&amp;" }))
end

-- `onStartTutorial` nil hides the button (the in-race Help cannot leave the race from here).
function HelpPanel.create(parent: Instance, trackConn: (RBXScriptConnection) -> (), onStartTutorial: (() -> ())?): Panel
	local root = Instance.new("Frame")
	root.Name = "HelpPanel"
	root.Position = UDim2.fromScale(0.02, 0.11)
	root.Size = UDim2.fromScale(0.96, 0.87)
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.ZIndex = 8
	root.Parent = parent

	local tabCol = Instance.new("Frame")
	tabCol.Name = "TabBar"
	tabCol.Size = UDim2.fromScale(0.21, 1)
	tabCol.BackgroundTransparency = 1
	tabCol.ZIndex = 10
	tabCol.Parent = root
	local tabLayout = Instance.new("UIListLayout")
	tabLayout.SortOrder = Enum.SortOrder.LayoutOrder
	tabLayout.Padding = UDim.new(0.012, 0)
	tabLayout.Parent = tabCol

	local contentBox =
		ClassicSkin.makeGlassBox(root, "ContentBox", UDim2.fromScale(0.23, 0), UDim2.fromScale(0.77, 1), 9)

	local activeTab = HelpContent.TABS[1].id
	local tabButtons: { [string]: TextButton } = {}
	local tabBgs: { [string]: ImageLabel } = {}
	local pages: { [string]: Frame } = {}
	local powerupIcons: { { id: number, image: ImageLabel } } = {}

	for tabIndex, tab in HelpContent.TABS do
		local btn = Instance.new("TextButton")
		btn.Name = "Tab_" .. tab.id
		btn.LayoutOrder = tabIndex
		btn.Size = UDim2.fromScale(1, 0.155)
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
		ClassicSkin.applyChrome(bg, "tabVert", 50)
		bg.ZIndex = 11
		bg.Parent = btn

		local ico = Instance.new("ImageLabel")
		ico.BackgroundTransparency = 1
		ico.AnchorPoint = Vector2.new(0, 0.5)
		ico.Position = UDim2.new(0, 8, 0.5, 0)
		ico.Size = UDim2.fromScale(0.72, 0.72)
		ico.SizeConstraint = Enum.SizeConstraint.RelativeYY
		ClassicSkin.setMenuIcon(ico, tab.iconKey)
		ico.ScaleType = Enum.ScaleType.Fit
		ico.ZIndex = 13
		ico.Parent = btn

		local label = Instance.new("TextLabel")
		label.Name = "TabText"
		label.BackgroundTransparency = 1
		label.Position = UDim2.new(0, 46, 0.18, 0)
		label.Size = UDim2.new(1, -52, 0.64, 0)
		label.Font = ClassicSkin.FONT_BODY
		label.TextScaled = true
		label.TextWrapped = true
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		label.Text = tab.label
		label.ZIndex = 13
		label.Parent = btn
		local limit = Instance.new("UITextSizeConstraint")
		limit.MaxTextSize = 16
		limit.Parent = label

		local page = Instance.new("Frame")
		page.Name = "Page_" .. tab.id
		page.Position = UDim2.fromOffset(12, 10)
		page.Size = UDim2.new(1, -24, 1, -20)
		page.BackgroundTransparency = 1
		page.BorderSizePixel = 0
		page.Visible = tab.id == activeTab
		page.ZIndex = 10
		page.Parent = contentBox

		tabButtons[tab.id] = btn
		tabBgs[tab.id] = bg
		pages[tab.id] = page

		local scroll = makeScroll(page, "Scroll")
		local order = 0
		local function nextOrder(): number
			order += 1
			return order
		end

		if tab.id == "general" and onStartTutorial ~= nil then
			local holder = Instance.new("Frame")
			holder.Name = "TutorialRow"
			holder.LayoutOrder = nextOrder()
			holder.Size = UDim2.new(1, -14, 0, 52)
			holder.BackgroundTransparency = 1
			holder.ZIndex = 11
			holder.Parent = scroll
			local start = ClassicSkin.makeGlassButton(
				holder,
				"StartTutorial",
				HelpContent.TUTORIAL_BUTTON,
				UDim2.new(0.5, -130, 0, 2),
				UDim2.fromOffset(260, 48),
				trackConn
			)
			local text = start:FindFirstChild("BtnText")
			if text and text:IsA("TextLabel") then
				text.Position = UDim2.fromOffset(44, 0)
				text.Size = UDim2.new(1, -52, 1, 0)
			end
			local instructor = Instance.new("ImageLabel")
			instructor.Name = "Instructor"
			instructor.BackgroundTransparency = 1
			instructor.Position = UDim2.fromOffset(12, 4)
			instructor.Size = UDim2.fromOffset(40, 40)
			instructor.ScaleType = Enum.ScaleType.Fit
			ClassicSkin.setMenuIcon(instructor, "Tutorial")
			instructor.ZIndex = 14
			instructor.Parent = start
			trackConn(start.Activated:Connect(onStartTutorial))
		end

		if tab.intro ~= nil then
			makeText(scroll, nextOrder(), escape(tab.intro), "EmphasisText")
		end

		for rowIndex, row in tab.rows do
			local frame = Instance.new("Frame")
			frame.Name = "Row_" .. rowIndex
			frame.LayoutOrder = nextOrder()
			frame.Size = UDim2.new(1, -14, 0, 0)
			frame.AutomaticSize = Enum.AutomaticSize.Y
			frame.BackgroundTransparency = 1
			frame.ZIndex = 11
			frame.Parent = scroll
			local minHeight = Instance.new("UISizeConstraint")
			minHeight.MinSize = Vector2.new(0, ICON_PX + 6)
			minHeight.Parent = frame

			local rowIcon = Instance.new("ImageLabel")
			rowIcon.Name = "Icon"
			rowIcon.BackgroundTransparency = 1
			rowIcon.Position = UDim2.fromOffset(2, 3)
			rowIcon.Size = UDim2.fromOffset(ICON_PX, ICON_PX)
			rowIcon.ScaleType = Enum.ScaleType.Fit
			rowIcon.ZIndex = 12
			rowIcon.Parent = frame
			if row.powerupId ~= nil then
				rowIcon.Image = SkinIconResolver.getPowerupIcon(row.powerupId, ClassicSkin.getSkin() :: any)
				table.insert(powerupIcons, { id = row.powerupId, image = rowIcon })
			elseif row.iconKey ~= nil then
				ClassicSkin.setMenuIcon(rowIcon, row.iconKey)
			end

			local text = makeText(frame, 1, `<b>{escape(row.title)}</b>: {escape(row.text)}`, "BodyText")
			text.Name = "Text"
			text.Position = UDim2.fromOffset(ICON_PX + 14, 3)
			text.Size = UDim2.new(1, -(ICON_PX + 14), 0, ICON_PX)
		end

		if tab.footer ~= nil then
			local footer = makeText(scroll, nextOrder(), escape(tab.footer), "BodyText")
			footer.TextXAlignment = Enum.TextXAlignment.Center
		end
	end

	local function refresh()
		local s = ClientSettingsState.get()
		local skin = s.ui.skin :: SettingsSchema.SkinName
		local pal = ClassicSkin.getPalette(s.ui.skinVariant)
		for id, bg in tabBgs do
			local selected = id == activeTab
			ClassicSkin.applyChrome(bg, if selected then "tabVertFocus" else "tabVert", 50)
			bg.ImageColor3 = if selected then pal.buttonFocusTint else pal.buttonTint
			pages[id].Visible = selected
			local label = tabButtons[id]:FindFirstChild("TabText")
			if label and label:IsA("TextLabel") then
				label.TextColor3 = if selected then pal.textFocused else pal.textNeutral
			end
		end
		for _, entry in powerupIcons do
			entry.image.Image = SkinIconResolver.getPowerupIcon(entry.id, skin :: any)
		end
	end

	for id, btn in tabButtons do
		trackConn(btn.Activated:Connect(function()
			activeTab = id
			refresh()
		end))
	end

	local unsubscribe = ClientSettingsState.subscribe(refresh)
	refresh()

	return {
		root = root,
		refresh = refresh,
		destroy = function()
			unsubscribe()
			root:Destroy()
		end,
	}
end

return HelpPanel
