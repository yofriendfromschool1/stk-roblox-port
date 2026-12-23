--!strict
-- src/client/menu/SkinWidgets.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/guiengine/skin.cpp:L1837-L1851 (gauge), data/skins/classic/stkskin.xml:L122-L184
-- (spinner, gauge fill, checkbox) (STK 1.5)
-- STK spinner, gauge and checkbox widgets drawn with the active skin's art.

local UserInputService = game:GetService("UserInputService")

local ClassicSkin = require("./ClassicSkin")

export type Spinner = {
	root: Frame,
	setText: (string) -> (),
	setFraction: (number) -> (),
	setEnabled: (boolean) -> (),
}

export type Checkbox = {
	button: ImageButton,
	setChecked: (boolean) -> (),
	setEnabled: (boolean) -> (),
}

export type TabEntry = { id: string, label: string }
export type Tabs = {
	root: Frame,
	setEntries: ({ TabEntry }) -> (),
	select: (string) -> (),
}

-- An STK icon button: picture above its label, no background. The selection halo sits behind the picture, the focus glow
-- under it (skin.cpp:L1520-L1690 drawRibbonChild).
export type IconCell = {
	button: TextButton,
	icon: ImageLabel,
	label: TextLabel,
	setSelected: (boolean) -> (),
	setEnabled: (boolean) -> (),
}

-- glassspinner.png / spinner.png are 256 x 128: the art fills the top 92 rows (bottom_border 36),
-- the 110 px side borders hold an arrow and one edge of the value box, and only the 36 px between
-- them stretches. STK keeps the borders' aspect ratio (preserve_h_aspect_ratios), so the three
-- pieces are cut out with ImageRect; Roblox's 9-slice distorts a zero top border.
local ART_WIDTH = 256
local VISIBLE_HEIGHT = 92
local CAP_WIDTH = 110 -- stkskin.xml:L123 left_border / right_border
local DISABLED_TRANSPARENCY = 0.55
local HEART_IMAGE = "rbxassetid://122097687275006" -- data/gui/icons/heart.png

local SkinWidgets = {}

-- Label sizes are given for a 900 px high window; the boxes they shrink into are taller on most desktops.
SkinWidgets.TEXT_GROWTH = 1.2

-- A spinner shows a value between two arrows; with `gauge` it also draws the STK fill bar.
function SkinWidgets.makeSpinner(
	parent: Instance,
	name: string,
	position: UDim2,
	size: UDim2,
	gauge: boolean,
	trackConn: (RBXScriptConnection) -> (),
	onStep: (number) -> ()
): Spinner
	local height = size.Y.Offset
	local handle = math.round(CAP_WIDTH * height / VISIBLE_HEIGHT)

	local root = Instance.new("Frame")
	root.Name = name
	root.Position = position
	root.Size = size
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.ZIndex = 11
	root.Parent = parent

	local pieces: { ImageLabel } = {}
	local function piece(pieceName: string, x: UDim, width: UDim, column: number, columns: number)
		local image = Instance.new("ImageLabel")
		image.Name = pieceName
		image.Position = UDim2.new(x, UDim.new(0, 0))
		image.Size = UDim2.new(width, UDim.new(1, 0))
		image.BackgroundTransparency = 1
		image.BorderSizePixel = 0
		image.ImageRectOffset = Vector2.new(column, 0)
		image.ImageRectSize = Vector2.new(columns, VISIBLE_HEIGHT)
		image.ZIndex = 11
		ClassicSkin.applyChrome(image, "spinner")
		image.Parent = root
		table.insert(pieces, image)
	end
	piece("Left", UDim.new(0, 0), UDim.new(0, handle), 0, CAP_WIDTH)
	piece("Middle", UDim.new(0, handle), UDim.new(1, -2 * handle), CAP_WIDTH, ART_WIDTH - 2 * CAP_WIDTH)
	piece("Right", UDim.new(1, -handle), UDim.new(0, handle), ART_WIDTH - CAP_WIDTH, CAP_WIDTH)

	local fillClip = Instance.new("Frame")
	fillClip.Name = "FillClip"
	fillClip.Position = UDim2.new(0, handle, 0.12, 0)
	fillClip.Size = UDim2.new(1, -2 * handle, 0.76, 0)
	fillClip.BackgroundTransparency = 1
	fillClip.BorderSizePixel = 0
	fillClip.Visible = gauge
	fillClip.ZIndex = 12
	fillClip.Parent = root

	local fill = Instance.new("ImageLabel")
	fill.Name = "Fill"
	fill.Size = UDim2.fromScale(0, 1)
	fill.BackgroundTransparency = 1
	fill.ZIndex = 12
	ClassicSkin.applyChrome(fill, "gaugeFill")
	fill.Parent = fillClip

	local label = Instance.new("TextLabel")
	label.Name = "Value"
	label.Position = UDim2.fromOffset(handle, 0)
	label.Size = UDim2.new(1, -2 * handle, 1, 0)
	label.BackgroundTransparency = 1
	label.Font = ClassicSkin.FONT_BODY
	label.TextSize = 18
	label.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	label.TextTruncate = Enum.TextTruncate.AtEnd
	label.ZIndex = 13
	label:SetAttribute("OpenKartSkinRole", "BodyText")
	label:SetAttribute("OpenKartBaseTextSize", 18)
	label.Parent = root

	local enabled = true
	local function arrow(suffix: string, anchorRight: boolean, step: number)
		local button = Instance.new("TextButton")
		button.Name = name .. suffix
		button.Position = if anchorRight then UDim2.new(1, -handle, 0, 0) else UDim2.fromOffset(0, 0)
		button.Size = UDim2.new(0, handle, 1, 0)
		button.BackgroundTransparency = 1
		button.BorderSizePixel = 0
		button.Text = ""
		button.ZIndex = 14
		button.Parent = root
		trackConn(button.Activated:Connect(function()
			if enabled then
				onStep(step)
			end
		end))
		trackConn(button.MouseEnter:Connect(function()
			if enabled then
				for _, image in pieces do
					ClassicSkin.applyChrome(image, "spinnerFocus")
				end
			end
		end))
		trackConn(button.MouseLeave:Connect(function()
			for _, image in pieces do
				ClassicSkin.applyChrome(image, "spinner")
			end
		end))
	end
	arrow("Minus", false, -1)
	arrow("Plus", true, 1)

	return {
		root = root,
		setText = function(text: string)
			label.Text = text
		end,
		setFraction = function(fraction: number)
			fill.Size = UDim2.fromScale(math.clamp(fraction, 0, 1), 1)
		end,
		setEnabled = function(value: boolean)
			enabled = value
			local transparency = if value then 0 else DISABLED_TRANSPARENCY
			for _, image in pieces do
				image.ImageTransparency = transparency
			end
			fill.ImageTransparency = transparency
			label.TextTransparency = transparency
		end,
	}
end

function SkinWidgets.makeCheckbox(
	parent: Instance,
	name: string,
	position: UDim2,
	sizePx: number,
	trackConn: (RBXScriptConnection) -> (),
	onToggle: () -> ()
): Checkbox
	local button = Instance.new("ImageButton")
	button.Name = name
	button.Position = position
	button.Size = UDim2.fromOffset(sizePx, sizePx)
	button.BackgroundTransparency = 1
	button.BorderSizePixel = 0
	button.ZIndex = 12
	ClassicSkin.applyChrome(button, "checkbox")
	button.Parent = parent

	local enabled = true
	trackConn(button.Activated:Connect(function()
		if enabled then
			onToggle()
		end
	end))

	return {
		button = button,
		setChecked = function(checked: boolean)
			ClassicSkin.applyChrome(button, if checked then "checkboxChecked" else "checkbox")
		end,
		setEnabled = function(value: boolean)
			enabled = value
			button.ImageTransparency = if value then 0 else DISABLED_TRANSPARENCY
		end,
	}
end

-- Body text in the skin's text colour that shrinks to its box.
function SkinWidgets.label(
	parent: Instance,
	name: string,
	text: string,
	position: UDim2,
	size: UDim2,
	maxSize: number,
	align: Enum.TextXAlignment?
): TextLabel
	local label = Instance.new("TextLabel")
	label.Name = name
	label.Position = position
	label.Size = size
	label.BackgroundTransparency = 1
	label.Font = ClassicSkin.FONT_BODY
	label.Text = text
	label.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	label.TextScaled = true
	label.TextXAlignment = align or Enum.TextXAlignment.Left
	label.ZIndex = 12
	label:SetAttribute("OpenKartSkinRole", "BodyText")
	label.Parent = parent
	local limit = Instance.new("UITextSizeConstraint")
	limit.MaxTextSize = math.round(maxSize * SkinWidgets.TEXT_GROWTH)
	limit.MinTextSize = 8
	limit.Parent = label
	return label
end

-- stkskin.xml:L268-L274 text_field: a grey box with a thin edge that turns pink while it is typed in.
local FIELD_BACK, FIELD_EDGE = Color3.fromRGB(200, 200, 200), Color3.fromRGB(138, 138, 138)
local FIELD_BACK_FOCUS, FIELD_EDGE_FOCUS = Color3.fromRGB(245, 220, 235), Color3.fromRGB(240, 80, 110)

function SkinWidgets.makeTextField(
	parent: Instance,
	name: string,
	placeholder: string,
	position: UDim2,
	size: UDim2
): TextBox
	local box = Instance.new("TextBox")
	box.Name = name
	box.Position = position
	box.Size = size
	box.BackgroundColor3 = FIELD_BACK
	box.BackgroundTransparency = 0.25
	box.BorderSizePixel = 0
	box.Font = ClassicSkin.FONT_BODY
	box.TextSize = 17
	box.PlaceholderText = placeholder
	box.PlaceholderColor3 = Color3.fromRGB(95, 95, 95)
	box.TextColor3 = Color3.new(0, 0, 0)
	box.TextXAlignment = Enum.TextXAlignment.Left
	box.TextTruncate = Enum.TextTruncate.AtEnd
	box.ClearTextOnFocus = false
	box.Text = ""
	box.ZIndex = 13
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 6)
	pad.PaddingRight = UDim.new(0, 6)
	pad.Parent = box
	local edge = Instance.new("UIStroke")
	edge.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	edge.Color = FIELD_EDGE
	edge.Thickness = 1.5
	edge.Parent = box
	box.Focused:Connect(function()
		box.BackgroundColor3, edge.Color = FIELD_BACK_FOCUS, FIELD_EDGE_FOCUS
	end)
	box.FocusLost:Connect(function()
		box.BackgroundColor3, edge.Color = FIELD_BACK, FIELD_EDGE
	end)
	box.Parent = parent
	return box
end

-- <tabs> along the bottom edge of a box: equal widths, the open one taller (skin.cpp:L1430-L1500).
function SkinWidgets.makeTabs(
	parent: Instance,
	name: string,
	position: UDim2,
	size: UDim2,
	onSelect: (string) -> ()
): Tabs
	local root = Instance.new("Frame")
	root.Name = name
	root.Position = position
	root.Size = size
	root.BackgroundTransparency = 1
	root.ZIndex = 9
	root.Parent = parent
	local layout = Instance.new("UIListLayout")
	layout.FillDirection = Enum.FillDirection.Horizontal
	layout.VerticalAlignment = Enum.VerticalAlignment.Top
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0.004, 0)
	layout.Parent = root

	local buttons: { [string]: { button: TextButton, art: ImageLabel } } = {}
	local selected = ""
	local shown = ""

	local function restyle()
		for id, tab in buttons do
			local open = id == selected
			tab.art.Size = UDim2.fromScale(1, if open then 1 else 0.84)
			ClassicSkin.applyChrome(tab.art, if open then "tabDown" else "tab")
		end
	end

	return {
		root = root,
		setEntries = function(entries: { TabEntry })
			local ids = {}
			for _, e in entries do
				table.insert(ids, e.id .. "=" .. e.label)
			end
			local key = table.concat(ids, "|")
			if key == shown then
				return
			end
			shown = key
			for _, tab in buttons do
				tab.button:Destroy()
			end
			table.clear(buttons)
			for i, e in entries do
				local button = Instance.new("TextButton")
				button.Name = "Tab_" .. e.id
				button.LayoutOrder = i
				button.Size = UDim2.fromScale((1 - 0.004 * (#entries - 1)) / #entries, 1)
				button.BackgroundTransparency = 1
				button.Text = ""
				button.ZIndex = 9
				button.Parent = root
				local art = Instance.new("ImageLabel")
				art.Name = "TabArt"
				art.BackgroundTransparency = 1
				art.ZIndex = 9
				art.Parent = button
				local label = SkinWidgets.label(
					art,
					"TabText",
					e.label,
					UDim2.fromScale(0.05, 0.1),
					UDim2.fromScale(0.9, 0.76),
					20,
					Enum.TextXAlignment.Center
				)
				label.ZIndex = 10
				local function focus(on: boolean)
					if e.id ~= selected then
						ClassicSkin.applyChrome(art, if on then "tabFocus" else "tab")
					end
				end
				button.MouseEnter:Connect(function()
					focus(true)
				end)
				button.MouseLeave:Connect(function()
					focus(false)
				end)
				button.Activated:Connect(function()
					onSelect(e.id)
				end)
				buttons[e.id] = { button = button, art = art }
			end
			restyle()
		end,
		select = function(id: string)
			selected = id
			restyle()
		end,
	}
end

function SkinWidgets.makeIconCell(
	parent: Instance,
	name: string,
	iconKey: string,
	text: string,
	labelShare: number?,
	maxText: number?
): IconCell
	local share = labelShare or 0.26
	local iconShare = 1 - share
	local button = Instance.new("TextButton")
	button.Name = name
	button.BackgroundTransparency = 1
	button.BorderSizePixel = 0
	button.AutoButtonColor = false
	button.Text = ""
	button.ZIndex = 10

	local function halo(haloName: string, key: string, y: number, w: number, h: number): ImageLabel
		local image = Instance.new("ImageLabel")
		image.Name = haloName
		image.AnchorPoint = Vector2.new(0.5, 0.5)
		image.Position = UDim2.fromScale(0.5, y)
		image.Size = UDim2.fromScale(w, h)
		image.SizeConstraint = Enum.SizeConstraint.RelativeYY
		image.BackgroundTransparency = 1
		image.Visible = false
		image.ZIndex = 10
		ClassicSkin.applyChrome(image, key :: any)
		image.Parent = button
		return image
	end
	local selection = halo("SelectionHalo", "selectionHalo", iconShare * 0.5, iconShare * 1.36, iconShare * 1.36)
	local glow = halo("FocusGlow", "focusHalo", iconShare, iconShare * 1.5, iconShare * 0.62)

	local icon = Instance.new("ImageLabel")
	icon.Name = "Icon"
	icon.AnchorPoint = Vector2.new(0.5, 0)
	icon.Position = UDim2.fromScale(0.5, 0)
	icon.Size = UDim2.fromScale(1, iconShare)
	icon.BackgroundTransparency = 1
	icon.ScaleType = Enum.ScaleType.Fit
	icon.ZIndex = 11
	ClassicSkin.setMenuIcon(icon, iconKey)
	icon.Parent = button

	local label = SkinWidgets.label(
		button,
		"Title",
		text,
		UDim2.fromScale(0, iconShare + 0.02),
		UDim2.fromScale(1, share - 0.02),
		maxText or 20,
		Enum.TextXAlignment.Center
	)
	label.TextWrapped = true
	button.Parent = parent

	local enabled = true
	local function setFocus(on: boolean)
		glow.Visible = on and enabled
	end
	button.MouseEnter:Connect(function()
		setFocus(true)
	end)
	button.MouseLeave:Connect(function()
		setFocus(false)
	end)
	button.SelectionGained:Connect(function()
		setFocus(true)
	end)
	button.SelectionLost:Connect(function()
		setFocus(false)
	end)
	return {
		button = button,
		icon = icon,
		label = label,
		setSelected = function(on: boolean)
			selection.Visible = on
		end,
		setEnabled = function(on: boolean)
			enabled = on
			button.Active = on
			button.Selectable = on
			icon.ImageTransparency = if on then 0 else 0.6
			label.TextTransparency = if on then 0 else 0.5
			if not on then
				glow.Visible = false
			end
		end,
	}
end

-- Entries of a picture grid: pointing at one (mouse, gamepad focus) previews it, clicking picks it. A finger cannot hover,
-- so the first tap previews and a tap on the previewed entry picks (karts.stkgui:L42 has a Continue button for this).
function SkinWidgets.bindPreviewPick(
	button: GuiButton,
	trackConn: (RBXScriptConnection) -> (),
	isPreviewed: () -> boolean,
	preview: () -> (),
	pick: () -> ()
)
	local function usingTouch(): boolean
		return UserInputService.PreferredInput == Enum.PreferredInput.Touch
			or UserInputService:GetLastInputType() == Enum.UserInputType.Touch
	end
	trackConn(button.MouseEnter:Connect(function()
		if not usingTouch() then -- a tap also raises MouseEnter
			preview()
		end
	end))
	trackConn(button.SelectionGained:Connect(preview))
	trackConn(button.Activated:Connect(function(input: InputObject?)
		local touched = input ~= nil and input.UserInputType == Enum.UserInputType.Touch
		if touched and not isPreviewed() then
			preview()
		else
			pick()
		end
	end))
end

-- <list alternate_bg="true">: a scrolling column of rows, every other one lighter.
local ROW_LIGHT, ROW_DARK = 0.62, 0.86

function SkinWidgets.makeList(parent: Instance, name: string, position: UDim2, size: UDim2): ScrollingFrame
	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = name
	scroll.Position = position
	scroll.Size = size
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 8
	scroll.ScrollBarImageColor3 = Color3.fromRGB(90, 90, 90)
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.new()
	scroll.ZIndex = 10
	scroll.Parent = parent
	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Parent = scroll
	return scroll
end

function SkinWidgets.clearList(scroll: ScrollingFrame)
	for _, child in scroll:GetChildren() do
		if child:IsA("GuiObject") then
			child:Destroy()
		end
	end
end

-- One row; with `onClick` it is a button that shows the skin's selection bar while focused.
function SkinWidgets.addListRow(
	scroll: ScrollingFrame,
	index: number,
	heightPx: number,
	onClick: (() -> ())?
): GuiObject
	local row: GuiObject
	if onClick ~= nil then
		local button = Instance.new("TextButton")
		button.Text = ""
		button.AutoButtonColor = false
		row = button
	else
		row = Instance.new("Frame")
	end
	row.Name = "Row_" .. index
	row.LayoutOrder = index
	row.Size = UDim2.new(1, -10, 0, heightPx)
	row.BackgroundColor3 = Color3.new(1, 1, 1)
	row.BackgroundTransparency = if index % 2 == 1 then ROW_LIGHT else ROW_DARK
	row.BorderSizePixel = 0
	row.ZIndex = 10
	if onClick ~= nil then
		local bar = Instance.new("ImageLabel")
		bar.Name = "SelectBar"
		bar.Size = UDim2.fromScale(1, 1)
		bar.BackgroundTransparency = 1
		bar.Visible = false
		bar.ZIndex = 10
		ClassicSkin.applyChrome(bar, "listSelect")
		bar.Parent = row
		local function show(on: boolean)
			bar.Visible = on or row:GetAttribute("Selected") == true
		end
		row.MouseEnter:Connect(function()
			show(true)
		end)
		row.MouseLeave:Connect(function()
			show(false)
		end)
		row.SelectionGained:Connect(function()
			show(true)
		end)
		row.SelectionLost:Connect(function()
			show(false)
		end)
		row:GetAttributeChangedSignal("Selected"):Connect(function()
			show(false)
		end);
		(row :: TextButton).Activated:Connect(onClick)
	end
	row.Parent = scroll
	return row
end

-- The badge of a favourite (dynamic_ribbon_widget.cpp: ICON_BADGE_HEART in the lower left corner).
function SkinWidgets.makeHeart(parent: Instance): ImageLabel
	local heart = Instance.new("ImageLabel")
	heart.Name = "FavoriteHeart"
	heart.AnchorPoint = Vector2.new(0, 1)
	heart.Position = UDim2.fromScale(0.03, 0.97)
	heart.Size = UDim2.fromScale(0.3, 0.3)
	heart.SizeConstraint = Enum.SizeConstraint.RelativeYY
	heart.BackgroundTransparency = 1
	heart.Image = HEART_IMAGE
	heart.ZIndex = 17
	heart.Parent = parent
	return heart
end

-- The frame around the focused entry of a grid (squareFocusHalo1), with a faint tint inside.
function SkinWidgets.makeGridFocus(parent: Instance): ImageLabel
	local frame = Instance.new("ImageLabel")
	frame.Name = "GridFocus"
	frame.AnchorPoint = Vector2.new(0.5, 0.5)
	frame.Position = UDim2.fromScale(0.5, 0.5)
	frame.Size = UDim2.new(1, 8, 1, 8)
	frame.BackgroundTransparency = 1
	frame.Visible = false
	frame.ZIndex = 16
	ClassicSkin.applyChrome(frame, "squareFocus")
	frame.Parent = parent
	return frame
end

return SkinWidgets
