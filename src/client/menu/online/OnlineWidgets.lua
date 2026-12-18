--!strict
-- src/client/menu/online/OnlineWidgets.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from data/gui/screens/online/*.stkgui widget set (STK 1.5): dark translucent
-- panels, circular icon buttons, icon ribbons with a highlight ring, list/table, progress bar, dialogs.
-- Every button is Selectable (gamepad) and at least 44 screen px once enforceMinTarget has run.

local GuiService = game:GetService("GuiService")

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("../ClassicSkin")
local OnlineGamepad = require("./OnlineGamepad")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ResponsiveMath = require(Shared.ui.ResponsiveMath)

export type Ctx = {
	deviceClass: () -> ResponsiveMath.DeviceClass,
	trackConn: (RBXScriptConnection) -> (),
	enforceMinTarget: (GuiObject) -> (),
	makeBack: (Instance, () -> ()) -> ImageButton,
	makeHeader: (Instance, string) -> TextLabel,
}

export type LabelOpts = {
	align: Enum.TextXAlignment?,
	maxSize: number?,
	color: Color3?,
	title: boolean?,
	wrap: boolean?,
	z: number?,
}

export type CircleButton = {
	root: Frame,
	button: ImageButton,
	caption: TextLabel,
	setEnabled: (boolean) -> (),
}

export type RibbonEntry = { id: string, label: string, icon: string }
export type Ribbon = {
	root: Frame,
	select: (string?) -> (),
	setEnabled: (boolean) -> (),
}

export type TimerBar = {
	root: Frame,
	update: (remainingSec: number, durationSec: number) -> (),
}

export type Column = { id: string, label: string, weight: number }
export type Row = {
	id: string,
	cells: { string },
	locked: boolean?,
	dim: boolean?,
	cellColors: { [number]: Color3 }?,
	cellBold: { [number]: boolean }?,
}
export type Table = {
	root: Frame,
	setColumns: ({ Column }) -> (),
	setRows: ({ Row }) -> (),
	setSelected: (string?) -> (),
	getSelected: () -> string?,
	setEmptyText: (string) -> (),
}

export type Modal = {
	dimmer: TextButton,
	card: Frame,
	show: (GuiObject?) -> (),
	hide: () -> (),
	isOpen: () -> boolean,
}

local OnlineWidgets = {}

OnlineWidgets.WHITE = Color3.fromRGB(255, 255, 255)
OnlineWidgets.PANEL = Color3.fromRGB(8, 12, 22)
OnlineWidgets.PANEL_TRANSPARENCY = 0.35
OnlineWidgets.ACCENT = Color3.fromRGB(255, 196, 60)
OnlineWidgets.DIM = Color3.fromRGB(176, 188, 206)
OnlineWidgets.ERROR = Color3.fromRGB(255, 120, 110)
OnlineWidgets.BAR = Color3.fromRGB(64, 168, 255)

-- Screens keep this strip free at the bottom (action buttons / timer) and start panels below the header.
OnlineWidgets.TOP = 0.11
OnlineWidgets.BOTTOM_BAR_PX = 62

-- Panel size that fills the area between the header and the bottom bar.
function OnlineWidgets.bodySize(widthScale: number): UDim2
	return UDim2.new(widthScale, 0, 1 - OnlineWidgets.TOP, -OnlineWidgets.BOTTOM_BAR_PX)
end

-- Smallest design-pixel diameter of a circular icon button: 50 x the phone UIScale (>= 0.9) stays > 44 px.
OnlineWidgets.CIRCLE_PX = 50

-- Ribbon cell: the label (up to two wrapped lines) sits RIBBON_LABEL_GAP_PX under its round icon.
OnlineWidgets.RIBBON_LABEL_HEIGHT_PX = 32
OnlineWidgets.RIBBON_LABEL_MIN_PX = 18 -- short cells (phones) shrink the label so the icon keeps the space
OnlineWidgets.RIBBON_LABEL_GAP_PX = 6

local function addCorner(parent: Instance, radius: UDim)
	local corner = Instance.new("UICorner")
	corner.CornerRadius = radius
	corner.Parent = parent
end

local function addStroke(parent: Instance, color: Color3, thickness: number, transparency: number): UIStroke
	local stroke = Instance.new("UIStroke")
	stroke.Color = color
	stroke.Thickness = thickness
	stroke.Transparency = transparency
	stroke.Parent = parent
	return stroke
end

-- Dark translucent STK-style panel.
function OnlineWidgets.panel(parent: Instance, name: string, pos: UDim2, size: UDim2, z: number?): Frame
	local frame = Instance.new("Frame")
	frame.Name = name
	frame.Position = pos
	frame.Size = size
	frame.BackgroundColor3 = OnlineWidgets.PANEL
	frame.BackgroundTransparency = OnlineWidgets.PANEL_TRANSPARENCY
	frame.BorderSizePixel = 0
	frame.ZIndex = z or 8
	addCorner(frame, UDim.new(0, 10))
	addStroke(frame, OnlineWidgets.WHITE, 1.5, 0.55)
	frame.Parent = parent
	return frame
end

-- Crisp white text that always shrinks to fit its box (no clipped or overlapping strings).
function OnlineWidgets.label(
	parent: Instance,
	name: string,
	text: string,
	pos: UDim2,
	size: UDim2,
	opts: LabelOpts?
): TextLabel
	local o: LabelOpts = opts or {}
	local lbl = Instance.new("TextLabel")
	lbl.Name = name
	lbl.Position = pos
	lbl.Size = size
	lbl.BackgroundTransparency = 1
	lbl.BorderSizePixel = 0
	lbl.Font = if o.title then ClassicSkin.FONT_TITLE else ClassicSkin.FONT_BODY
	lbl.Text = text
	lbl.TextColor3 = o.color or OnlineWidgets.WHITE
	lbl.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
	lbl.TextStrokeTransparency = 0.6
	lbl.TextScaled = true
	lbl.TextWrapped = o.wrap == true
	lbl.TextXAlignment = o.align or Enum.TextXAlignment.Left
	lbl.TextYAlignment = Enum.TextYAlignment.Center
	lbl.ZIndex = o.z or 12
	local limit = Instance.new("UITextSizeConstraint")
	limit.MaxTextSize = o.maxSize or 20
	limit.MinTextSize = 8
	limit.Parent = lbl
	lbl.Parent = parent
	return lbl
end

-- Round icon button with a caption to its right (e.g. the green check "Create" / red cross "Cancel").
function OnlineWidgets.circleButton(
	parent: Instance,
	name: string,
	icon: string,
	caption: string,
	pos: UDim2,
	captionWidthPx: number,
	ctx: Ctx,
	onClick: () -> ()
): CircleButton
	local d = OnlineWidgets.CIRCLE_PX
	local root = Instance.new("Frame")
	root.Name = name
	root.Position = pos
	root.Size = UDim2.fromOffset(d + 8 + captionWidthPx, d)
	root.BackgroundTransparency = 1
	root.ZIndex = 12
	root.Parent = parent

	local button = Instance.new("ImageButton")
	button.Name = name .. "Btn"
	button.Size = UDim2.fromOffset(d, d)
	button.BackgroundColor3 = OnlineWidgets.PANEL
	button.BackgroundTransparency = 0.2
	button.BorderSizePixel = 0
	button.AutoButtonColor = true
	button.ZIndex = 14
	addCorner(button, UDim.new(1, 0))
	addStroke(button, OnlineWidgets.WHITE, 2, 0.35)
	button.Parent = root
	-- The art is a child so the round button frames it with a margin.
	local art = Instance.new("ImageLabel")
	art.Name = "Icon"
	art.AnchorPoint = Vector2.new(0.5, 0.5)
	art.Position = UDim2.fromScale(0.5, 0.5)
	art.Size = UDim2.fromScale(0.68, 0.68)
	art.BackgroundTransparency = 1
	art.Image = icon
	art.ScaleType = Enum.ScaleType.Fit
	art.ZIndex = 15
	art.Parent = button
	local isEnabled = true
	ctx.enforceMinTarget(button)
	ctx.trackConn(button.Activated:Connect(function()
		if isEnabled then
			onClick()
		end
	end))

	local cap = OnlineWidgets.label(
		root,
		"Caption",
		caption,
		UDim2.fromOffset(d + 8, 0),
		UDim2.fromOffset(captionWidthPx, d),
		{ maxSize = 17, z = 13 }
	)
	return {
		root = root,
		button = button,
		caption = cap,
		setEnabled = function(enabled: boolean)
			isEnabled = enabled
			button.Active = enabled
			button.Selectable = enabled
			button.ImageTransparency = if enabled then 0 else 0.6
			art.ImageTransparency = if enabled then 0 else 0.6
			cap.TextTransparency = if enabled then 0 else 0.55
		end,
	}
end

-- A big square icon tile with a caption underneath (hub: Find Server / Create Server).
function OnlineWidgets.tile(
	parent: Instance,
	name: string,
	icon: string,
	caption: string,
	pos: UDim2,
	size: UDim2,
	ctx: Ctx,
	onClick: () -> ()
): ImageButton
	local button = Instance.new("ImageButton")
	button.Name = name
	button.AnchorPoint = Vector2.new(0.5, 0)
	button.Position = pos
	button.Size = size
	button.SizeConstraint = Enum.SizeConstraint.RelativeYY
	button.BackgroundTransparency = 1
	button.BorderSizePixel = 0
	button.Image = icon
	button.ScaleType = Enum.ScaleType.Fit
	button.ZIndex = 14
	button.Parent = parent
	ctx.enforceMinTarget(button)
	ctx.trackConn(button.Activated:Connect(onClick))
	-- focus ring that shows for mouse hover and gamepad selection alike
	local ring = addStroke(button, OnlineWidgets.ACCENT, 3, 1)
	ctx.trackConn(button.MouseEnter:Connect(function()
		ring.Transparency = 0
	end))
	ctx.trackConn(button.MouseLeave:Connect(function()
		if GuiService.SelectedObject ~= button then
			ring.Transparency = 1
		end
	end))
	ctx.trackConn(button.SelectionGained:Connect(function()
		ring.Transparency = 0
	end))
	ctx.trackConn(button.SelectionLost:Connect(function()
		ring.Transparency = 1
	end))
	local captionLabel = OnlineWidgets.label(
		parent,
		name .. "Caption",
		caption,
		UDim2.fromScale(pos.X.Scale, pos.Y.Scale + size.Y.Scale + 0.01),
		UDim2.fromScale(0.34, 0.1),
		{ align = Enum.TextXAlignment.Center, title = true, maxSize = 26 }
	)
	captionLabel.AnchorPoint = Vector2.new(0.5, 0)
	return button
end

-- Icon row with a circular highlight ring around the selected entry (difficulty / game mode ribbons).
function OnlineWidgets.ribbon(
	parent: Instance,
	name: string,
	entries: { RibbonEntry },
	pos: UDim2,
	size: UDim2,
	ctx: Ctx,
	onSelect: (string) -> ()
): Ribbon
	local root = Instance.new("Frame")
	root.Name = name
	root.Position = pos
	root.Size = size
	root.BackgroundTransparency = 1
	root.ZIndex = 11
	root.Parent = parent
	local layout = Instance.new("UIListLayout")
	layout.FillDirection = Enum.FillDirection.Horizontal
	layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	layout.VerticalAlignment = Enum.VerticalAlignment.Center
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0.02, 0)
	layout.Parent = root

	local count = math.max(#entries, 1)
	local rings: { [string]: UIStroke } = {}
	local buttons: { [string]: TextButton } = {}
	local cellParts: { { circle: Frame, caption: TextLabel } } = {}
	local enabled = true
	for i, entry in ipairs(entries) do
		-- One cell per entry: a vertical column that pairs the round icon with its label (tight gap, both
		-- centred), so the label always sits directly under its own icon whatever the cell width.
		local button = Instance.new("TextButton")
		button.Name = "Option_" .. entry.id
		button.LayoutOrder = i
		button.Size = UDim2.fromScale((1 - 0.02 * (count - 1)) / count, 1)
		button.BackgroundTransparency = 1
		button.BorderSizePixel = 0
		button.Text = ""
		button.ZIndex = 12
		button.ClipsDescendants = true
		button.Parent = root
		ctx.enforceMinTarget(button)

		local column = Instance.new("UIListLayout")
		column.FillDirection = Enum.FillDirection.Vertical
		column.HorizontalAlignment = Enum.HorizontalAlignment.Center
		column.VerticalAlignment = Enum.VerticalAlignment.Center
		column.SortOrder = Enum.SortOrder.LayoutOrder
		column.Padding = UDim.new(0, OnlineWidgets.RIBBON_LABEL_GAP_PX)
		column.Parent = button

		local circle = Instance.new("Frame")
		circle.Name = "Circle"
		circle.LayoutOrder = 1
		circle.Size = UDim2.new(1, 0, 1, -(OnlineWidgets.RIBBON_LABEL_HEIGHT_PX + OnlineWidgets.RIBBON_LABEL_GAP_PX))
		circle.BackgroundColor3 = OnlineWidgets.PANEL
		circle.BackgroundTransparency = 0.25
		circle.BorderSizePixel = 0
		circle.ZIndex = 13
		addCorner(circle, UDim.new(1, 0))
		local aspect = Instance.new("UIAspectRatioConstraint")
		aspect.AspectRatio = 1
		aspect.AspectType = Enum.AspectType.FitWithinMaxSize
		aspect.Parent = circle
		rings[entry.id] = addStroke(circle, OnlineWidgets.ACCENT, 3, 1)
		circle.Parent = button

		local art = Instance.new("ImageLabel")
		art.Name = "Icon"
		art.AnchorPoint = Vector2.new(0.5, 0.5)
		art.Position = UDim2.fromScale(0.5, 0.5)
		art.Size = UDim2.fromScale(0.74, 0.74)
		art.BackgroundTransparency = 1
		art.Image = entry.icon
		art.ScaleType = Enum.ScaleType.Fit
		art.ZIndex = 14
		art.Parent = circle

		local caption = OnlineWidgets.label(
			button,
			"Caption",
			entry.label,
			UDim2.fromScale(0, 0),
			UDim2.new(1, 0, 0, OnlineWidgets.RIBBON_LABEL_HEIGHT_PX),
			{ align = Enum.TextXAlignment.Center, maxSize = 14, wrap = true, z = 14 }
		)
		caption.LayoutOrder = 2
		caption.TextYAlignment = Enum.TextYAlignment.Top
		table.insert(cellParts, { circle = circle, caption = caption })
		buttons[entry.id] = button
		ctx.trackConn(button.Activated:Connect(function()
			if enabled then
				onSelect(entry.id)
			end
		end))
	end

	-- The label slot is 30% of the cell height, between RIBBON_LABEL_MIN_PX and RIBBON_LABEL_HEIGHT_PX; the icon takes
	-- the rest, so a tall desktop cell keeps big icons and a short phone cell is not left with a dot.
	local function relayoutCells()
		local labelPx = math.clamp(
			math.floor(root.AbsoluteSize.Y * 0.30),
			OnlineWidgets.RIBBON_LABEL_MIN_PX,
			OnlineWidgets.RIBBON_LABEL_HEIGHT_PX
		)
		for _, part in cellParts do
			part.circle.Size = UDim2.new(1, 0, 1, -(labelPx + OnlineWidgets.RIBBON_LABEL_GAP_PX))
			part.caption.Size = UDim2.new(1, 0, 0, labelPx)
		end
	end
	ctx.trackConn(root:GetPropertyChangedSignal("AbsoluteSize"):Connect(relayoutCells))
	relayoutCells()

	return {
		root = root,
		select = function(id: string?)
			for entryId, ring in pairs(rings) do
				ring.Transparency = if entryId == id then 0 else 1
			end
		end,
		setEnabled = function(value: boolean)
			enabled = value
			for _, button in pairs(buttons) do
				button.Selectable = value
				button.Active = value
			end
			root.Visible = true
		end,
	}
end

function OnlineWidgets.textBox(parent: Instance, name: string, placeholder: string, pos: UDim2, size: UDim2): TextBox
	local box = Instance.new("TextBox")
	box.Name = name
	box.Position = pos
	box.Size = size
	box.BackgroundColor3 = Color3.fromRGB(240, 244, 250)
	box.BackgroundTransparency = 0.12
	box.BorderSizePixel = 0
	box.Font = ClassicSkin.FONT_BODY
	box.TextSize = 16
	box.PlaceholderText = placeholder
	box.PlaceholderColor3 = Color3.fromRGB(95, 105, 120)
	box.TextColor3 = Color3.fromRGB(20, 24, 32)
	box.TextXAlignment = Enum.TextXAlignment.Left
	box.ClearTextOnFocus = false
	box.Text = ""
	box.ZIndex = 13
	addCorner(box, UDim.new(0, 6))
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 8)
	pad.PaddingRight = UDim.new(0, 8)
	pad.Parent = box
	box.Parent = parent
	return box
end

-- STK progress bar with "Remaining time: N" (network_karts.stkgui:L70, tracks.stkgui:L47).
function OnlineWidgets.timerBar(parent: Instance, name: string, pos: UDim2, size: UDim2): TimerBar
	local root = Instance.new("Frame")
	root.Name = name
	root.Position = pos
	root.Size = size
	root.BackgroundColor3 = OnlineWidgets.PANEL
	root.BackgroundTransparency = 0.25
	root.BorderSizePixel = 0
	root.ClipsDescendants = true
	root.ZIndex = 14
	addCorner(root, UDim.new(0, 8))
	addStroke(root, OnlineWidgets.WHITE, 1.5, 0.5)
	root.Parent = parent

	local fill = Instance.new("Frame")
	fill.Name = "Fill"
	fill.Size = UDim2.fromScale(1, 1)
	fill.BackgroundColor3 = OnlineWidgets.BAR
	fill.BackgroundTransparency = 0.2
	fill.BorderSizePixel = 0
	fill.ZIndex = 15
	fill.Parent = root

	local text = OnlineWidgets.label(
		root,
		"Text",
		"Remaining time: --",
		UDim2.fromScale(0, 0),
		UDim2.fromScale(1, 1),
		{ align = Enum.TextXAlignment.Center, maxSize = 16, z = 16 }
	)
	return {
		root = root,
		update = function(remainingSec: number, durationSec: number)
			local remaining = math.max(remainingSec, 0)
			fill.Size = UDim2.fromScale(math.clamp(remaining / math.max(durationSec, 0.001), 0, 1), 1)
			text.Text = string.format("Remaining time: %d", math.ceil(remaining))
		end,
	}
end

local ROW_HEIGHT = 40

-- Selectable table with weighted columns (server_selection.stkgui list: alternate_bg, small lines).
function OnlineWidgets.table(
	parent: Instance,
	name: string,
	pos: UDim2,
	size: UDim2,
	ctx: Ctx,
	lockIcon: string,
	onSelect: (string) -> ()
): Table
	local root = OnlineWidgets.panel(parent, name, pos, size, 8)

	local header = Instance.new("Frame")
	header.Name = "Header"
	header.Position = UDim2.fromScale(0.01, 0.015)
	header.Size = UDim2.new(0.98, 0, 0, 30)
	header.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	header.BackgroundTransparency = 0.88
	header.BorderSizePixel = 0
	header.ZIndex = 10
	addCorner(header, UDim.new(0, 6))
	header.Parent = root

	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "Rows"
	scroll.Position = UDim2.new(0.01, 0, 0, 36)
	scroll.Size = UDim2.new(0.98, 0, 1, -42)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 6
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.fromScale(0, 0)
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.ZIndex = 10
	scroll.Parent = root
	local list = Instance.new("UIListLayout")
	list.SortOrder = Enum.SortOrder.LayoutOrder
	list.Padding = UDim.new(0, 2)
	list.Parent = scroll

	local empty = OnlineWidgets.label(
		root,
		"EmptyText",
		"",
		UDim2.fromScale(0.05, 0.40),
		UDim2.fromScale(0.9, 0.18),
		{ align = Enum.TextXAlignment.Center, color = OnlineWidgets.DIM, maxSize = 18, wrap = true, z = 11 }
	)

	local columns: { Column } = {}
	local selectedId: string? = nil
	local rowButtons: { [string]: TextButton } = {}
	local rowCount = 0

	local function totalWeight(): number
		local sum = 0
		for _, col in ipairs(columns) do
			sum += col.weight
		end
		return math.max(sum, 1)
	end

	local function placeCells(
		container: GuiObject,
		texts: { string },
		isHeader: boolean,
		locked: boolean?,
		dim: boolean?,
		cellColors: { [number]: Color3 }?,
		cellBold: { [number]: boolean }?
	)
		local sum = totalWeight()
		local x = 0
		for i, col in ipairs(columns) do
			local w = col.weight / sum
			local customColor = if not isHeader and cellColors ~= nil then cellColors[i] else nil
			local isBold = isHeader or (cellBold ~= nil and cellBold[i] == true)
			local lbl = OnlineWidgets.label(
				container,
				"Cell_" .. col.id,
				texts[i] or "",
				UDim2.new(x, 6, 0, 0),
				UDim2.new(w, if i == 1 and locked == true then -30 else -10, 1, 0),
				{
					maxSize = if isHeader then 15 else 16,
					title = isBold,
					color = if dim == true then OnlineWidgets.DIM else (customColor or OnlineWidgets.WHITE),
					z = 12,
				}
			)
			lbl.TextTruncate = Enum.TextTruncate.AtEnd
			x += w
		end
	end

	local function refreshHeader()
		for _, child in ipairs(header:GetChildren()) do
			if child:IsA("TextLabel") then
				child:Destroy()
			end
		end
		local labels: { string } = {}
		for i, col in ipairs(columns) do
			labels[i] = col.label
		end
		placeCells(header, labels, true, false, false)
	end

	local function highlight()
		for id, button in pairs(rowButtons) do
			local isSel = id == selectedId
			button.BackgroundColor3 = if isSel then OnlineWidgets.ACCENT else Color3.fromRGB(255, 255, 255)
			button.BackgroundTransparency = if isSel then 0.55 else button:GetAttribute("BaseTransparency") :: number
		end
	end

	return {
		root = root,
		setColumns = function(cols: { Column })
			columns = cols
			refreshHeader()
		end,
		setRows = function(rows: { Row })
			for _, child in ipairs(scroll:GetChildren()) do
				if child:IsA("GuiButton") then
					child:Destroy()
				end
			end
			rowButtons = {}
			rowCount = #rows
			local stillThere = false
			for i, row in ipairs(rows) do
				local button = Instance.new("TextButton")
				button.Name = "Row_" .. row.id
				button.LayoutOrder = i
				button.Size = UDim2.new(1, -8, 0, ROW_HEIGHT)
				button.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
				local base = if i % 2 == 0 then 0.9 else 0.95
				button:SetAttribute("BaseTransparency", base)
				button.BackgroundTransparency = base
				button.BorderSizePixel = 0
				button.Text = ""
				button.AutoButtonColor = false
				button.ZIndex = 11
				addCorner(button, UDim.new(0, 6))
				button.Parent = scroll
				ctx.enforceMinTarget(button)
				placeCells(button, row.cells, false, row.locked, row.dim, row.cellColors, row.cellBold)
				if row.locked == true then
					local lock = Instance.new("ImageLabel")
					lock.Name = "LockIcon"
					lock.AnchorPoint = Vector2.new(0, 0.5)
					local sum = totalWeight()
					local firstW = if #columns > 0 then columns[1].weight / sum else 0.5
					lock.Position = UDim2.new(firstW, -26, 0.5, 0)
					lock.Size = UDim2.fromOffset(20, 20)
					lock.BackgroundTransparency = 1
					lock.Image = lockIcon
					lock.ScaleType = Enum.ScaleType.Fit
					lock.ZIndex = 13
					lock.Parent = button
				end
				rowButtons[row.id] = button
				if row.id == selectedId then
					stillThere = true
				end
				ctx.trackConn(button.Activated:Connect(function()
					selectedId = row.id
					highlight()
					onSelect(row.id)
				end))
			end
			if not stillThere then
				selectedId = nil
			end
			highlight()
			empty.Visible = rowCount == 0
		end,
		setSelected = function(id: string?)
			selectedId = id
			highlight()
		end,
		getSelected = function(): string?
			return selectedId
		end,
		setEmptyText = function(text: string)
			empty.Text = text
		end,
	}
end

-- Centered dialog over a dimmer (server_configuration_dialog.stkgui). While it is open the buttons
-- behind it are not gamepad-selectable, and focus goes to `defaultFocus`.
function OnlineWidgets.modal(scope: GuiObject, name: string, size: UDim2): Modal
	local dimmer = Instance.new("TextButton")
	dimmer.Name = name
	dimmer.Size = UDim2.fromScale(1, 1)
	dimmer.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
	dimmer.BackgroundTransparency = 0.45
	dimmer.BorderSizePixel = 0
	dimmer.Text = ""
	dimmer.AutoButtonColor = false
	dimmer.Selectable = false
	dimmer.Visible = false
	dimmer.ZIndex = 40
	dimmer.Parent = scope

	local card = OnlineWidgets.panel(dimmer, "Card", UDim2.fromScale(0.5, 0.5), size, 41)
	card.AnchorPoint = Vector2.new(0.5, 0.5)
	card.BackgroundTransparency = 0.12

	local suspended: { GuiObject } = {}
	local open = false
	local function suspendBackground()
		table.clear(suspended)
		for _, item in ipairs(scope:GetDescendants()) do
			if item:IsA("GuiButton") or item:IsA("TextBox") then
				local gui = item :: GuiObject
				if gui.Selectable and not gui:IsDescendantOf(dimmer) then
					gui.Selectable = false
					table.insert(suspended, gui)
				end
			end
		end
	end
	local function restoreBackground()
		for _, item in ipairs(suspended) do
			if item.Parent ~= nil then
				item.Selectable = true
			end
		end
		table.clear(suspended)
	end
	return {
		dimmer = dimmer,
		card = card,
		show = function(defaultFocus: GuiObject?)
			if open then
				return
			end
			open = true
			suspendBackground()
			dimmer.Visible = true
			OnlineGamepad.focus(defaultFocus)
		end,
		hide = function()
			if not open then
				return
			end
			open = false
			dimmer.Visible = false
			restoreBackground()
		end,
		isOpen = function(): boolean
			return open
		end,
	}
end

return OnlineWidgets
