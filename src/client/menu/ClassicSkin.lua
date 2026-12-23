--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported from data/skins/{classic,cartoon}*/stkskin.xml and data/stk_config.xml:L539-L541 (STK 1.5).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)
local SkinVariantPalette = require(Shared.settings.SkinVariantPalette)

export type VariantPalette = {
	headerTop: Color3,
	headerBottom: Color3,
	textNeutral: Color3,
	textFocused: Color3,
	textBright: Color3,
	textEmphasis: Color3,
	textCredits: Color3,
	boxTint: Color3,
	buttonTint: Color3,
	buttonFocusTint: Color3,
	bottomBarTint: Color3,
	backdropTint: Color3,
}

local function toColor3(c: SkinVariantPalette.RgbColor): Color3
	return Color3.fromRGB(c.r, c.g, c.b)
end

local VARIANT_PALETTES: { [string]: VariantPalette } = {}
for _, vName in ipairs(SkinVariantPalette.VARIANT_ORDER) do
	local spec = SkinVariantPalette.getPalette(vName)
	VARIANT_PALETTES[vName] = {
		headerTop = toColor3(spec.headerTop),
		headerBottom = toColor3(spec.headerBottom),
		textNeutral = toColor3(spec.textNeutral),
		textFocused = toColor3(spec.textFocused),
		textBright = toColor3(spec.textBright),
		textEmphasis = toColor3(spec.textEmphasis),
		textCredits = toColor3(spec.textCredits),
		boxTint = toColor3(spec.boxTint),
		buttonTint = toColor3(spec.buttonTint),
		buttonFocusTint = toColor3(spec.buttonFocusTint),
		bottomBarTint = toColor3(spec.bottomBarTint),
		backdropTint = toColor3(spec.backdropTint),
	}
end
local PEACH_PALETTE: VariantPalette = VARIANT_PALETTES["Peach"]

local ClassicSkin = {}

-- Closest Roblox built-in equivalents to STK's SigmarOne.otf (digit-ttf) & Cantarell-Regular.otf (normal-ttf).
-- Uploading raw .ttf/.otf is blocked by Roblox (logged in docs/divergences.md).
ClassicSkin.FONT_TITLE = Enum.Font.FredokaOne
ClassicSkin.FONT_BODY = Enum.Font.Ubuntu

ClassicSkin.COLOR_TEXT_NEUTRAL = PEACH_PALETTE.textNeutral
ClassicSkin.COLOR_TEXT_FOCUSED = PEACH_PALETTE.textFocused
ClassicSkin.COLOR_TEXT_BRIGHT = PEACH_PALETTE.textBright
ClassicSkin.COLOR_TEXT_CREDITS = PEACH_PALETTE.textCredits
ClassicSkin.COLOR_TEXT_EMPHASIS = PEACH_PALETTE.textEmphasis
ClassicSkin.COLOR_HEADER_TOP = PEACH_PALETTE.headerTop
ClassicSkin.COLOR_HEADER_BOTTOM = PEACH_PALETTE.headerBottom

local activePalette: VariantPalette = VARIANT_PALETTES["Peach"]
local activeBodyFont: Enum.Font = ClassicSkin.FONT_BODY
local activeSkinName: SettingsSchema.SkinName = "Classic"
local activeVariant: SettingsSchema.SkinVariantName = "Peach"

function ClassicSkin.getSkin(): SettingsSchema.SkinName
	return activeSkinName
end

-- Ruby's focused button is as light as its plain one (glassbutton_focused.png), so its text stays dark.
local function focusedButtonText(): Color3
	return if activeVariant == "Ruby" and activeSkinName == "Classic"
		then activePalette.textNeutral
		else activePalette.textFocused
end

local function chromeSliceScale(key: string, chrome: SkinIconResolver.Chrome, height: number?, width: number?): number
	if height == nil or height <= 0 then
		return 1
	end
	if width ~= nil and width > 0 and (key == "button" or key == "buttonFocus") then
		-- Square-ish cards: fit the side borders to the width as well
		height = math.min(height, width * chrome.size[2] / chrome.size[1])
	end
	local ratio = height / chrome.size[2]
	if key == "tabVert" or key == "tabVertFocus" then
		return ratio -- stkskin.xml preserve_h_aspect_ratios: borders scale with the widget height
	end
	if key == "progressFill" then
		return math.min(ratio, 1) -- the fill art has a transparent rim that must shrink with the bar
	end
	if key == "button" or key == "buttonFocus" then
		if activeSkinName == "Cartoon" then
			return math.clamp(ratio * 1.5, 0.15, 1) -- the 113 px cartoon art would otherwise swamp short buttons
		end
		return math.min(height / 34, 1) -- 34 px is the shortest height the glass borders fit at full size
	end
	return 1
end

-- Points an image at the active skin's art for one element and remembers the element, so that
-- applyTheme can swap it when the skin changes. `height` is the image's on-screen pixel height.
function ClassicSkin.applyChrome(image: ImageLabel | ImageButton, key: SkinIconResolver.ChromeKey, height: number?)
	local chrome = SkinIconResolver.getChrome(activeSkinName, key, activeVariant)
	image:SetAttribute("OpenKartChromeKey", key)
	if height ~= nil then
		image:SetAttribute("OpenKartChromeHeight", height)
	end
	local storedHeight = image:GetAttribute("OpenKartChromeHeight")
	local target = image :: any
	target.Image = chrome.image
	local slice = chrome.slice
	if slice then
		target.ScaleType = Enum.ScaleType.Slice
		target.SliceCenter = Rect.new(slice[1], slice[2], slice[3], slice[4])
		local storedWidth = image:GetAttribute("OpenKartChromeWidth")
		target.SliceScale = chromeSliceScale(
			key,
			chrome,
			if type(storedHeight) == "number" then storedHeight else nil,
			if type(storedWidth) == "number" then storedWidth else nil
		)
	else
		target.ScaleType = Enum.ScaleType.Stretch
	end
end

-- For images sized by layout rather than offsets: keeps the slice borders fitted to the size
function ClassicSkin.trackChromeSize(image: ImageLabel, trackConn: (RBXScriptConnection) -> ())
	local function refresh()
		local size = image.AbsoluteSize
		local key = image:GetAttribute("OpenKartChromeKey")
		if size.Y > 0 and type(key) == "string" then
			image:SetAttribute("OpenKartChromeWidth", size.X)
			ClassicSkin.applyChrome(image, key :: any, size.Y)
		end
	end
	trackConn(image:GetPropertyChangedSignal("AbsoluteSize"):Connect(refresh))
	refresh()
end

-- Menu icon that follows the active skin (src/guiengine/skin.cpp:L3129-L3163)
function ClassicSkin.setMenuIcon(image: ImageLabel | ImageButton, key: string)
	image:SetAttribute("OpenKartMenuIconKey", key)
	local target = image :: any
	target.Image = SkinIconResolver.getMenuIcon(key, activeSkinName)
end

function ClassicSkin.getPalette(variant: SettingsSchema.SkinVariantName?): VariantPalette
	if variant ~= nil and VARIANT_PALETTES[variant] ~= nil then
		return VARIANT_PALETTES[variant]
	end
	return PEACH_PALETTE
end

function ClassicSkin.applyHeaderGradient(label: TextLabel)
	label.Font = ClassicSkin.FONT_TITLE
	label.TextColor3 = Color3.fromRGB(255, 255, 255)
	label.TextStrokeColor3 = Color3.new(0, 0, 0) -- the title face has a black border (font_with_face.cpp:L784-L790)
	label.TextStrokeTransparency = 0
	label:SetAttribute("OpenKartSkinRole", "Header")
	local existing = label:FindFirstChildOfClass("UIGradient")
	local grad = if existing then existing else Instance.new("UIGradient")
	grad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, activePalette.headerTop),
		ColorSequenceKeypoint.new(1, activePalette.headerBottom),
	})
	grad.Rotation = 90
	grad.Parent = label
end

function ClassicSkin.makeGlassBox(parent: Instance, name: string, pos: UDim2, size: UDim2, zIndex: number?): ImageLabel
	local box = Instance.new("ImageLabel")
	box.Name = name
	box.Position = pos
	box.Size = size
	box.BackgroundTransparency = 1
	box.BorderSizePixel = 0
	ClassicSkin.applyChrome(box, "section")
	box.ImageColor3 = activePalette.boxTint
	box.ZIndex = zIndex or 8
	box:SetAttribute("OpenKartSkinRole", "Box")
	box.Parent = parent
	return box
end

function ClassicSkin.makeGlassButton(
	parent: Instance,
	name: string,
	text: string,
	pos: UDim2,
	size: UDim2,
	trackConn: (RBXScriptConnection) -> ()
): TextButton
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Position = pos
	btn.Size = size
	btn.BackgroundTransparency = 1
	btn.BorderSizePixel = 0
	btn.Text = ""
	btn.ZIndex = 12
	btn:SetAttribute("OpenKartSkinRole", "Button")
	btn.Parent = parent

	local bg = Instance.new("ImageLabel")
	bg.Name = "SkinBg"
	bg.Size = UDim2.fromScale(1, 1)
	bg.BackgroundTransparency = 1
	local height = if size.Y.Scale == 0 then size.Y.Offset else nil
	ClassicSkin.applyChrome(bg, "button", height)
	bg.ImageColor3 = activePalette.buttonTint
	bg.ZIndex = 11
	bg.Parent = btn
	if height == nil then
		ClassicSkin.trackChromeSize(bg, trackConn)
	end

	local label = Instance.new("TextLabel")
	label.Name = "BtnText"
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.Font = activeBodyFont
	label.TextSize = 15
	label.TextColor3 = activePalette.textNeutral
	label.Text = text
	label.ZIndex = 13
	label:SetAttribute("OpenKartBaseTextSize", 15)
	label:SetAttribute("OpenKartSkinRole", "ButtonText")
	label.Parent = btn

	trackConn(btn.MouseEnter:Connect(function()
		ClassicSkin.applyChrome(bg, "buttonFocus")
		bg.ImageColor3 = activePalette.buttonFocusTint
		label.TextColor3 = focusedButtonText()
	end))
	trackConn(btn.MouseLeave:Connect(function()
		if not btn:GetAttribute("Selected") then
			ClassicSkin.applyChrome(bg, "button")
			bg.ImageColor3 = activePalette.buttonTint
			label.TextColor3 = activePalette.textNeutral
		end
	end))

	return btn
end

function ClassicSkin.setButtonText(btn: TextButton, text: string)
	local lbl = btn:FindFirstChild("BtnText")
	if lbl and lbl:IsA("TextLabel") then
		lbl.Text = text
	end
end

function ClassicSkin.setButtonSelected(btn: TextButton, selected: boolean)
	btn:SetAttribute("Selected", selected)
	local bg = btn:FindFirstChild("SkinBg")
	if bg and bg:IsA("ImageLabel") then
		ClassicSkin.applyChrome(bg, if selected then "buttonFocus" else "button")
		bg.ImageColor3 = if selected then activePalette.buttonFocusTint else activePalette.buttonTint
	end
	local lbl = btn:FindFirstChild("BtnText")
	if lbl and lbl:IsA("TextLabel") then
		lbl.TextColor3 = if selected then focusedButtonText() else activePalette.textNeutral
	end
end

function ClassicSkin.applyTheme(
	root: Instance,
	skin: SettingsSchema.SkinName,
	variant: SettingsSchema.SkinVariantName,
	fontScale: number
): VariantPalette
	local pal = ClassicSkin.getPalette(variant)
	activePalette = pal
	activeSkinName = skin
	activeVariant = variant
	activeBodyFont = if skin == "Cartoon" then Enum.Font.Cartoon else Enum.Font.Ubuntu
	ClassicSkin.COLOR_TEXT_NEUTRAL = pal.textNeutral
	ClassicSkin.COLOR_TEXT_FOCUSED = pal.textFocused
	ClassicSkin.COLOR_TEXT_BRIGHT = pal.textBright
	ClassicSkin.COLOR_TEXT_CREDITS = pal.textCredits
	ClassicSkin.COLOR_TEXT_EMPHASIS = pal.textEmphasis
	ClassicSkin.COLOR_HEADER_TOP = pal.headerTop
	ClassicSkin.COLOR_HEADER_BOTTOM = pal.headerBottom

	local scale = math.clamp(fontScale, 0.75, 1.35)
	for _, desc in ipairs(root:GetDescendants()) do
		local role = desc:GetAttribute("OpenKartSkinRole")
		if desc:IsA("ImageLabel") or desc:IsA("ImageButton") then
			local chromeKey = desc:GetAttribute("OpenKartChromeKey")
			-- A button's own background is restyled by setButtonSelected below
			if type(chromeKey) == "string" and desc.Name ~= "SkinBg" then
				ClassicSkin.applyChrome(desc, chromeKey :: any)
			end
			local iconKey = desc:GetAttribute("OpenKartMenuIconKey")
			if type(iconKey) == "string" and #iconKey > 0 then
				local resolved = SkinIconResolver.getMenuIcon(iconKey, skin)
				if resolved ~= "" then
					(desc :: any).Image = resolved
				end
			end
		end
		if role == "Header" and desc:IsA("TextLabel") then
			ClassicSkin.applyHeaderGradient(desc)
		elseif role == "Box" and desc:IsA("ImageLabel") then
			desc.ImageColor3 = pal.boxTint
		elseif role == "BottomBar" and desc:IsA("ImageLabel") then
			desc.ImageColor3 = pal.bottomBarTint
		elseif role == "Button" and desc:IsA("TextButton") then
			local sel = desc:GetAttribute("Selected") == true
			ClassicSkin.setButtonSelected(desc, sel)
		elseif desc:IsA("TextLabel") then
			if desc.Font ~= Enum.Font.Code and desc.Font ~= ClassicSkin.FONT_TITLE then
				desc.Font = activeBodyFont
			end
			if role == "BodyText" then
				desc.TextColor3 = pal.textNeutral
			elseif role == "EmphasisText" then
				desc.TextColor3 = pal.textEmphasis
			elseif role == "CreditsText" then
				desc.TextColor3 = pal.textCredits
			elseif role == "FocusedText" then
				desc.TextColor3 = pal.textFocused
			end
			local baseSz = desc:GetAttribute("OpenKartBaseTextSize")
			if type(baseSz) ~= "number" and not desc.TextScaled then
				baseSz = desc.TextSize
				desc:SetAttribute("OpenKartBaseTextSize", baseSz)
			end
			if type(baseSz) == "number" and not desc.TextScaled then
				desc.TextSize = math.max(10, math.round(baseSz * scale))
			end
		end
	end
	return pal
end

return ClassicSkin
