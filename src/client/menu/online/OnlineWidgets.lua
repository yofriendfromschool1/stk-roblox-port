--!strict
-- src/client/menu/online/OnlineWidgets.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from data/gui/screens/online/*.stkgui widget set (STK 1.5): the skin's light grey boxes with black
-- text, icon buttons, icon ribbons with a glow behind the chosen one, striped lists, progress bar, dialogs.
-- Every button is Selectable (gamepad) and at least 44 screen px once enforceMinTarget has run.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClassicSkin = require("../ClassicSkin")
local OnlineGamepad = require("./OnlineGamepad")
local SkinWidgets = require("../SkinWidgets")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ResponsiveMath = require(Shared.ui.ResponsiveMath)

export type Ctx = {
	deviceClass: () -> ResponsiveMath.DeviceClass,
	uiScale: () -> number,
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

export type RibbonEntry = { id: string, label: string, icon: string } -- icon: a MenuIcons key
export type Ribbon = {
	root: Frame,
	select: (string?) -> (),
	setEnabled: (boolean) -> (),
}

export type TimerBar = {
	root: ImageLabel,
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
OnlineWidgets.INK = Color3.fromRGB(0, 0, 0) -- stkskin.xml text neutral: text on the grey boxes
OnlineWidgets.PANEL = Color3.fromRGB(205, 205, 205)
OnlineWidgets.GOLD = Color3.fromRGB(130, 82, 0)
OnlineWidgets.DIM = Color3.fromRGB(72, 72, 72)
OnlineWidgets.ERROR = Color3.fromRGB(170, 16, 16)
OnlineWidgets.BAR = Color3.fromRGB(0, 84, 170)

-- The skin variant's own colour (orange in Peach, red in Ruby), for frames and badges.
function OnlineWidgets.accent(): Color3
	return ClassicSkin.COLOR_HEADER_BOTTOM
end

-- Screens keep this strip free at the bottom (action buttons / timer) and start panels below the header.
OnlineWidgets.TOP = 0.11
OnlineWidgets.BOTTOM_BAR_PX = 62

-- Panel size that fills the area between the header and the bottom bar.
function OnlineWidgets.bodySize(widthScale: number): UDim2
	return UDim2.new(widthScale, 0, 1 - OnlineWidgets.TOP, -OnlineWidgets.BOTTOM_BAR_PX)
end

-- Smallest design-pixel diameter of a circular icon button: 50 x the phone UIScale (>= 0.9) stays > 44 px.
OnlineWidgets.CIRCLE_PX = 50

-- <box>: the skin's translucent grey section.
function OnlineWidgets.panel(parent: Instance, name: string, pos: UDim2, size: UDim2, z: number?): Frame
	local frame = Instance.new("Frame")
	frame.Name = name
	frame.Position = pos
	frame.Size = size
	frame.BackgroundTransparency = 1
	frame.BorderSizePixel = 0
	frame.ZIndex = z or 8
	ClassicSkin.makeGlassBox(frame, "SkinBox", UDim2.fromScale(0, 0), UDim2.fromScale(1, 1), 1) -- behind every child
	frame.Parent = parent
	return frame
end

-- Text that always shrinks to fit its box (no clipped or overlapping strings).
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
	if o.color ~= nil then
		lbl.TextColor3 = o.color
	else
		lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		lbl:SetAttribute("OpenKartSkinRole", "BodyText")
	end
	lbl.TextScaled = true
	lbl.TextXAlignment = o.align or Enum.TextXAlignment.Left
	lbl.TextYAlignment = Enum.TextYAlignment.Center
	lbl.ZIndex = o.z or 12
	local limit = Instance.new("UITextSizeConstraint")
	limit.MaxTextSize = math.round((o.maxSize or 20) * SkinWidgets.TEXT_GROWTH)
	limit.MinTextSize = 8
	limit.Parent = lbl
	lbl.Parent = parent
	return lbl
end

-- Text that stands on the background picture instead of a grey box: white with an outline, like STK's small headers.
OnlineWidgets.ON_BACKGROUND = {
	plain = Color3.fromRGB(255, 255, 255),
	notice = Color3.fromRGB(255, 205, 80),
	good = Color3.fromRGB(130, 235, 130),
	error = Color3.fromRGB(255, 140, 130),
}
function OnlineWidgets.onBackground(label: TextLabel)
	label:SetAttribute("OpenKartSkinRole", nil)
	label.TextColor3 = OnlineWidgets.ON_BACKGROUND.plain
	label.TextStrokeColor3 = Color3.new(0, 0, 0)
	label.TextStrokeTransparency = 0.2
end

-- Icon button with a caption to its right (e.g. the green check "Create" / red cross "Cancel").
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
	button.BackgroundTransparency = 1
	button.BorderSizePixel = 0
	button.AutoButtonColor = false
	button.ZIndex = 14
	button.Parent = root
	local art = Instance.new("ImageLabel")
	art.Name = "Icon"
	art.AnchorPoint = Vector2.new(0.5, 0.5)
	art.Position = UDim2.fromScale(0.5, 0.5)
	art.Size = UDim2.fromScale(0.92, 0.92)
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
	local cells: { [string]: SkinWidgets.IconCell } = {}
	local enabled = true
	for i, entry in entries do
		local cell = SkinWidgets.makeIconCell(root, "Option_" .. entry.id, entry.icon, entry.label, 0.3, 17)
		cell.button.LayoutOrder = i
		cell.button.Size = UDim2.fromScale((1 - 0.02 * (count - 1)) / count, 1)
		ctx.enforceMinTarget(cell.button)
		cells[entry.id] = cell
		ctx.trackConn(cell.button.Activated:Connect(function()
			if enabled then
				onSelect(entry.id)
			end
		end))
	end

	return {
		root = root,
		select = function(id: string?)
			for entryId, cell in cells do
				cell.setSelected(entryId == id)
			end
		end,
		setEnabled = function(value: boolean)
			enabled = value
			for _, cell in cells do
				cell.button.Selectable = value
				cell.button.Active = value
			end
			root.Visible = true
		end,
	}
end

function OnlineWidgets.textBox(parent: Instance, name: string, placeholder: string, pos: UDim2, size: UDim2): TextBox
	return SkinWidgets.makeTextField(parent, name, placeholder, pos, size)
end

-- STK progress bar with "Remaining time: N" (network_karts.stkgui:L70, tracks.stkgui:L47).
function OnlineWidgets.timerBar(parent: Instance, name: string, pos: UDim2, size: UDim2): TimerBar
	local root = Instance.new("ImageLabel")
	root.Name = name
	root.Position = pos
	root.Size = size
	root.BackgroundTransparency = 1
	root.ClipsDescendants = true
	root.ZIndex = 14
	ClassicSkin.applyChrome(root, "progressBg")
	root.Parent = parent

	local fill = Instance.new("ImageLabel")
	fill.Name = "Fill"
	fill.Size = UDim2.fromScale(1, 1)
	fill.BackgroundTransparency = 1
	fill.ZIndex = 15
	ClassicSkin.applyChrome(fill, "progressFill", size.Y.Offset)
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
	onSelect: (string) -> (),
	reservePx: number?, -- kept free under the rows, for the caller
	rowIcon: string? -- drawn in front of every row
): Table
	local root = OnlineWidgets.panel(parent, name, pos, size, 8)

	local header = Instance.new("ImageLabel")
	header.Name = "Header"
	header.Position = UDim2.new(0.01, 0, 0, 7)
	header.Size = UDim2.new(0.98, -8, 0, 30)
	header.BackgroundTransparency = 1
	header.ZIndex = 10
	ClassicSkin.applyChrome(header, "listHeader")
	header.Parent = root

	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "Rows"
	scroll.Position = UDim2.new(0.01, 0, 0, 38)
	scroll.Size = UDim2.new(0.98, 0, 1, -46 - (reservePx or 0))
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
		local indent = if rowIcon ~= nil then 34 else 0
		for i, col in ipairs(columns) do
			local w = col.weight / sum
			local customColor = if not isHeader and cellColors ~= nil then cellColors[i] else nil
			local isBold = isHeader or (cellBold ~= nil and cellBold[i] == true)
			local lbl = OnlineWidgets.label(
				container,
				"Cell_" .. col.id,
				texts[i] or "",
				UDim2.new(x, 6 + (if i == 1 then indent else 0), 0, 0),
				UDim2.new(w, (if i == 1 and locked == true then -30 else -10) - (if i == 1 then indent else 0), 1, 0),
				{
					maxSize = if isHeader then 15 else 16,
					title = isBold,
					color = if dim == true then OnlineWidgets.DIM else (customColor or OnlineWidgets.INK),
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
			button:SetAttribute("Selected", isSel)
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
				local button = SkinWidgets.addListRow(scroll, i, ROW_HEIGHT, function()
					selectedId = row.id
					highlight()
					onSelect(row.id)
				end) :: TextButton
				button.Name = "Row_" .. row.id
				if rowIcon ~= nil then
					local icon = Instance.new("ImageLabel")
					icon.Name = "RowIcon"
					icon.AnchorPoint = Vector2.new(0, 0.5)
					icon.Position = UDim2.new(0, 6, 0.5, 0)
					icon.Size = UDim2.fromOffset(28, 28)
					icon.BackgroundTransparency = 1
					icon.Image = rowIcon
					icon.ScaleType = Enum.ScaleType.Fit
					icon.ZIndex = 12
					icon.Parent = button
				end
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
	dimmer.BackgroundTransparency = 1
	dimmer.BorderSizePixel = 0
	dimmer.Text = ""
	dimmer.AutoButtonColor = false
	dimmer.Selectable = false
	dimmer.Visible = false
	dimmer.ZIndex = 40
	dimmer.Parent = scope
	-- the shade also covers the strips outside the safe area (top bar, notch)
	local shade = Instance.new("Frame")
	shade.Name = "Shade"
	shade.Position = UDim2.fromOffset(-200, -200)
	shade.Size = UDim2.new(1, 400, 1, 400)
	shade.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
	shade.BackgroundTransparency = 0.45
	shade.BorderSizePixel = 0
	shade.ZIndex = 1
	shade.Parent = dimmer

	local card = OnlineWidgets.panel(dimmer, "Card", UDim2.fromScale(0.5, 0.5), size, 41)
	card.AnchorPoint = Vector2.new(0.5, 0.5)
	card.BackgroundColor3 = Color3.fromRGB(226, 226, 226) -- readable over whatever is behind it
	card.BackgroundTransparency = 0.08
	card.Active = true -- clicks on the card do not reach the dimmer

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
