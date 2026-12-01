--!strict
-- src/client/MusicCreditPopup.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/race_gui_base.cpp:L606-L718 (STK 1.5).
-- The race music's "title" / by composer popup with its pulsing note. Presentation only: timing and
-- layout come from RaceHudMath, the text from MusicCatalog.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TextService = game:GetService("TextService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("./menu/ClassicSkin")
local MusicCatalog = require(Shared.audio.MusicCatalog)
local MusicDirector = require(Shared.audio.MusicDirector)
local RaceHudMath = require(Shared.hud.RaceHudMath)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)

export type Popup = {
	root: Frame,
	title: TextLabel,
	composer: TextLabel,
	icon: ImageLabel,
	measuredKey: string,
	titleWidth: number,
	composerWidth: number,
}

export type UpdateParams = {
	racePhase: string,
	raceTick: number,
	musicId: string?,
	audio: { masterMuted: boolean, musicVolume: number },
	skin: SettingsSchema.SkinName,
	fontScale: number,
	viewport: Vector2,
}

local MusicCreditPopup = {}

local TEXT_BORDER_PX = 2 -- font_with_face.cpp:L824

local function makeText(parent: Instance, name: string): TextLabel
	local label = Instance.new("TextLabel")
	label.Name = name
	label.BackgroundTransparency = 1
	label.BorderSizePixel = 0
	label.TextColor3 = Color3.new(1, 1, 1) -- race_gui_base.cpp:L681
	label.TextTruncate = Enum.TextTruncate.AtEnd
	label.ZIndex = 18
	label.Parent = parent
	-- STK's black text border, as on its race HUD text (font_with_face.cpp:L784-L826). Upstream draws
	-- this popup without it, but plain white washes out over the sand here (docs/divergences.md).
	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.new(0, 0, 0)
	stroke.Thickness = TEXT_BORDER_PX
	stroke.Parent = label
	return label
end

-- `parent` must span the whole screen: STK anchors the popup to the real bottom edge.
function MusicCreditPopup.create(parent: Instance): Popup
	local root = Instance.new("Frame")
	root.Name = "MusicCredit"
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.Size = UDim2.fromScale(1, 1)
	root.Visible = false
	root.ZIndex = 18
	root.Parent = parent
	local icon = Instance.new("ImageLabel")
	icon.Name = "NoteIcon"
	icon.BackgroundTransparency = 1
	icon.BorderSizePixel = 0
	icon.ZIndex = 18
	icon.Parent = root
	return {
		root = root,
		title = makeText(root, "Title"),
		composer = makeText(root, "Composer"),
		icon = icon,
		measuredKey = "",
		titleWidth = 0,
		composerWidth = 0,
	}
end

function MusicCreditPopup.hide(popup: Popup)
	popup.root.Visible = false
end

local function applyRect(object: GuiObject, rect: RaceHudMath.HudRect)
	object.Position = UDim2.fromOffset(math.floor(rect.x), math.floor(rect.y))
	object.Size = UDim2.fromOffset(math.ceil(rect.width), math.ceil(rect.height))
end

function MusicCreditPopup.update(popup: Popup, params: UpdateParams)
	local entry = MusicCatalog.get(params.musicId)
	local musicEnabled = MusicDirector.groupVolume(params.audio.masterMuted, params.audio.musicVolume) > 0
	local state = RaceHudMath.computeMusicDescription(params.racePhase, params.raceTick, musicEnabled, entry ~= nil)
	if not state.visible or entry == nil then
		popup.root.Visible = false
		return
	end
	local vw = math.max(1, math.floor(params.viewport.X))
	local vh = math.max(1, math.floor(params.viewport.Y))
	local fh = RaceHudMath.computeStkFontHeight(vw, vh, params.fontScale)
	local font = if params.skin == "Cartoon" then Enum.Font.Cartoon else ClassicSkin.FONT_BODY
	local titleText = '"' .. entry.title .. '"' -- race_gui_base.cpp:L646
	local composerText = if entry.composer ~= "" then "by " .. entry.composer else "" -- L653-L658
	local key = string.format("%s|%d|%s", entry.id, fh, font.Name)
	if popup.measuredKey ~= key then
		popup.measuredKey = key
		local bounds = Vector2.new(10000, fh * 2)
		-- Padded so Roblox's rounding cannot truncate the measured line
		popup.titleWidth = TextService:GetTextSize(titleText, fh, font, bounds).X + 4
		popup.composerWidth = TextService:GetTextSize(composerText, fh, font, bounds).X + 4
		popup.title.Text = titleText
		popup.composer.Text = composerText
		for _, label in { popup.title, popup.composer } do
			label.Font = font
			label.TextSize = fh
		end
	end
	popup.icon.Image = SkinIconResolver.getMusicNoteIcon(params.skin)
	local layout = RaceHudMath.computeMusicDescriptionLayout(
		vw,
		vh,
		fh,
		state.t,
		state.resize,
		popup.titleWidth,
		popup.composerWidth
	)
	applyRect(popup.title, layout.title)
	applyRect(popup.composer, layout.composer)
	applyRect(popup.icon, layout.icon)
	popup.root.Visible = true
end

return MusicCreditPopup
