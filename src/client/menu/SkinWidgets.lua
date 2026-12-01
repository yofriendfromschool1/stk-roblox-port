--!strict
-- src/client/menu/SkinWidgets.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/guiengine/skin.cpp:L1837-L1851 (gauge), data/skins/classic/stkskin.xml:L122-L184
-- (spinner, gauge fill, checkbox) (STK 1.5)
-- STK spinner, gauge and checkbox widgets drawn with the active skin's art.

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

-- glassspinner.png / spinner.png are 256 x 128: the art fills the top 92 rows (bottom_border 36),
-- the 110 px side borders hold an arrow and one edge of the value box, and only the 36 px between
-- them stretches. STK keeps the borders' aspect ratio (preserve_h_aspect_ratios), so the three
-- pieces are cut out with ImageRect; Roblox's 9-slice distorts a zero top border.
local ART_WIDTH = 256
local VISIBLE_HEIGHT = 92
local CAP_WIDTH = 110 -- stkskin.xml:L123 left_border / right_border
local DISABLED_TRANSPARENCY = 0.55

local SkinWidgets = {}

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
	label.TextSize = 15
	label.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	label.TextTruncate = Enum.TextTruncate.AtEnd
	label.ZIndex = 13
	label:SetAttribute("OpenKartSkinRole", "BodyText")
	label:SetAttribute("OpenKartBaseTextSize", 15)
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

return SkinWidgets
