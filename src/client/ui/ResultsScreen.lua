--!strict
-- src/client/ui/ResultsScreen.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/race_result.stkgui, src/states_screens/race_result_gui.cpp:L84-L105, L678-L808,
-- L1125-L1350, L1450-L1698, L2050-L2160 and src/guiengine/skin.cpp:L1643-L1683 (STK 1.5 rev 18627)
-- The results screen: text and icons drawn straight over the 3D scene, plus the icon-button bar. No panel behind them
-- (docs/divergences.md "Results screen"). Geometry: ResultsLayout. Wording: ResultsContent.

local GuiService = game:GetService("GuiService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TextService = game:GetService("TextService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local ClassicSkin = require("../menu/ClassicSkin")
local MenuIcons = require(Shared.menu.MenuIcons)
local OnlineGamepad = require("../menu/online/OnlineGamepad")
local ResultsContent = require(Shared.hud.ResultsContent)
local ResultsLayout = require(Shared.hud.ResultsLayout)
local SettingsSchema = require(Shared.settings.SettingsSchema)
local SkinIconResolver = require(Shared.menu.SkinIconResolver)

export type View = {
	vw: number,
	vh: number,
	skin: SettingsSchema.SkinName,
	fontScale: number,
	elapsed: number, -- seconds since the screen opened
	kartCount: number,
	showBody: boolean, -- false while another panel (Grand Prix standings) covers the table
	rows: { ResultsContent.Row }?,
	showRank: boolean,
	teams: ResultsContent.TeamView?,
	stats: { ResultsContent.StatLine },
	notes: { string }, -- rich-text lines under the stats (ranked match, ghost saved, ...)
	buttons: { ResultsContent.Button },
}

export type Handle = {
	root: Frame,
	update: (view: View) -> (),
	hide: () -> (),
	invalidate: () -> (),
}

type Outlined = { root: Frame, main: TextLabel, shadow: TextLabel, stroke: UIStroke }
type Icon = { root: Frame, main: ImageLabel, shadow: ImageLabel }
type RowWidget = { root: Frame, rank: Outlined, icon: Icon, name: Outlined, time: Outlined, note: Outlined }
type LineWidget = { root: Frame, text: Outlined, icon: Icon }
type ButtonWidget = { btn: TextButton, halo: ImageLabel, icon: Icon, label: Outlined, hovered: boolean }

local WHITE = Color3.fromRGB(255, 255, 255)
local RED = Color3.fromRGB(255, 0, 0) -- displayOneEntry: SColor(255, 255, 0, 0) for the player's own kart
local GAIN = Color3.fromRGB(92, 232, 122)
local LOSS = Color3.fromRGB(255, 107, 107)
local SHADOW_TRANSPARENCY = 0.45

local ResultsScreen = {}

local function makeTextLabel(parent: Instance, name: string, zIndex: number): TextLabel
	local label = Instance.new("TextLabel")
	label.Name = name
	label.BackgroundTransparency = 1
	label.Size = UDim2.fromScale(1, 1)
	label.Font = ClassicSkin.FONT_BODY
	label.TextColor3 = WHITE
	label.TextXAlignment = Enum.TextXAlignment.Left
	label.Text = ""
	label.ZIndex = zIndex
	label.Parent = parent
	return label
end

-- White text with STK's 2 px black border (font_with_face.cpp:L784-L835) and a soft drop shadow, readable on any track.
local function makeOutlined(parent: Instance, name: string): Outlined
	local root = Instance.new("Frame")
	root.Name = name
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.ZIndex = 27
	root.Parent = parent
	local shadow = makeTextLabel(root, "Shadow", 27)
	shadow.TextColor3 = Color3.new(0, 0, 0)
	shadow.TextTransparency = SHADOW_TRANSPARENCY
	local main = makeTextLabel(root, "Text", 28)
	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.new(0, 0, 0)
	stroke.LineJoinMode = Enum.LineJoinMode.Round
	stroke.Parent = main
	return { root = root, main = main, shadow = shadow, stroke = stroke }
end

local function setText(o: Outlined, text: string)
	if o.main.Text ~= text then
		o.main.Text = text
		o.shadow.Text = if o.main.RichText then (string.gsub(text, "<[^>]+>", "")) else text
	end
end

local function styleText(o: Outlined, font: Enum.Font, px: number, align: Enum.TextXAlignment)
	local offset = math.max(1.5, px * 0.09)
	for _, label in { o.main, o.shadow } do
		label.Font = font
		label.TextSize = px
		label.TextXAlignment = align
	end
	o.shadow.Position = UDim2.fromOffset(offset, offset)
	o.stroke.Thickness = math.clamp(px * 0.07, 1.25, 2.5)
end

local function place(gui: GuiObject, x: number, y: number, w: number, h: number)
	gui.Position = UDim2.fromOffset(math.round(x), math.round(y))
	gui.Size = UDim2.fromOffset(math.ceil(w), math.ceil(h))
end

local function makeIcon(parent: Instance, name: string): Icon
	local root = Instance.new("Frame")
	root.Name = name .. "Root"
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.ZIndex = 27
	root.Parent = parent
	local function image(n: string, zIndex: number): ImageLabel
		local img = Instance.new("ImageLabel")
		img.Name = n
		img.BackgroundTransparency = 1
		img.Size = UDim2.fromScale(1, 1)
		img.ScaleType = Enum.ScaleType.Fit
		img.ZIndex = zIndex
		img.Parent = root
		return img
	end
	local shadow = image("Shadow", 27)
	shadow.ImageColor3 = Color3.new(0, 0, 0)
	shadow.ImageTransparency = SHADOW_TRANSPARENCY
	return { root = root, main = image(name, 28), shadow = shadow }
end

local function setIcon(icon: Icon, asset: string?)
	local image = asset or ""
	icon.root.Visible = image ~= ""
	if icon.main.Image ~= image then
		icon.main.Image = image
		icon.shadow.Image = image
	end
end

local function placeIcon(icon: Icon, x: number, y: number, w: number, h: number)
	place(icon.root, x, y, w, h)
	local offset = math.max(1.5, h * 0.05)
	icon.shadow.Position = UDim2.fromOffset(offset, offset)
end

local function textWidth(text: string, px: number, font: Enum.Font): number
	if text == "" then
		return 0
	end
	return TextService:GetTextSize(text, px, font, Vector2.new(4096, 256)).X
end

local function makeScroller(parent: Instance, name: string): ScrollingFrame
	local scroller = Instance.new("ScrollingFrame")
	scroller.Name = name
	scroller.BackgroundTransparency = 1
	scroller.BorderSizePixel = 0
	scroller.ScrollingDirection = Enum.ScrollingDirection.Y
	scroller.ElasticBehavior = Enum.ElasticBehavior.Never
	scroller.CanvasSize = UDim2.fromOffset(0, 0)
	scroller.ZIndex = 26
	scroller.Parent = parent
	return scroller
end

local function setScroll(scroller: ScrollingFrame, scrolls: boolean, contentHeight: number)
	scroller.ClipsDescendants = scrolls
	scroller.ScrollingEnabled = scrolls
	scroller.ScrollBarThickness = if scrolls then 5 else 0
	scroller.CanvasSize = UDim2.fromOffset(0, if scrolls then contentHeight else 0)
end

function ResultsScreen.create(parent: Instance, onButton: (id: string) -> ()): Handle
	local root = Instance.new("Frame")
	root.Name = "FinishBanner"
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.Size = UDim2.fromScale(1, 1)
	root.Visible = false
	root.ZIndex = 25
	root.Parent = parent

	local body = Instance.new("Frame")
	body.Name = "Body"
	body.BackgroundTransparency = 1
	body.Size = UDim2.fromScale(1, 1)
	body.ZIndex = 25
	body.Parent = root

	local rowsArea = makeScroller(body, "RowsArea")
	local rows: { RowWidget } = {}
	local function rowAt(i: number): RowWidget
		local existing = rows[i]
		if existing ~= nil then
			return existing
		end
		local frame = Instance.new("Frame")
		frame.Name = "ResultRow_" .. tostring(i)
		frame.BackgroundTransparency = 1
		frame.ZIndex = 26
		frame.Parent = rowsArea
		local row: RowWidget = {
			root = frame,
			rank = makeOutlined(frame, "Rank"),
			icon = makeIcon(frame, "KartIcon"),
			name = makeOutlined(frame, "RacerName"),
			time = makeOutlined(frame, "FinishTime"),
			note = makeOutlined(frame, "RatingDelta"),
		}
		row.name.main.TextTruncate = Enum.TextTruncate.AtEnd
		row.name.shadow.TextTruncate = Enum.TextTruncate.AtEnd
		rows[i] = row
		return row
	end

	local function makeLine(host: Instance, name: string): LineWidget
		local frame = Instance.new("Frame")
		frame.Name = name
		frame.BackgroundTransparency = 1
		frame.ZIndex = 26
		frame.Parent = host
		return { root = frame, text = makeOutlined(frame, "Label"), icon = makeIcon(frame, "KartIcon") }
	end

	local statsArea = Instance.new("Frame")
	statsArea.Name = "Stats"
	statsArea.BackgroundTransparency = 1
	statsArea.ZIndex = 26
	statsArea.Parent = body
	local statLines: { LineWidget } = {}
	local noteLines: { Outlined } = {}

	local teamsArea = Instance.new("Frame")
	teamsArea.Name = "TeamResults"
	teamsArea.BackgroundTransparency = 1
	teamsArea.Size = UDim2.fromScale(1, 1)
	teamsArea.Visible = false
	teamsArea.ZIndex = 25
	teamsArea.Parent = body
	local teamTitle = makeOutlined(teamsArea, "WinText")
	local teamDash = makeOutlined(teamsArea, "Dash")
	ClassicSkin.applyHeaderGradient(teamTitle.main)
	ClassicSkin.applyHeaderGradient(teamDash.main)
	local sides: { { icon: Icon, score: Outlined, scroller: ScrollingFrame, lines: { LineWidget } } } = {}
	for i, name in { "Red", "Blue" } do
		local score = makeOutlined(teamsArea, name .. "Score")
		ClassicSkin.applyHeaderGradient(score.main)
		sides[i] = {
			icon = makeIcon(teamsArea, name .. "TeamIcon"),
			score = score,
			scroller = makeScroller(teamsArea, name .. "Players"),
			lines = {},
		}
	end

	local bar = Instance.new("Frame")
	bar.Name = "BottomButtons"
	bar.BackgroundTransparency = 1
	bar.Size = UDim2.fromScale(1, 1)
	bar.Visible = false
	bar.ZIndex = 26
	bar.Parent = root
	-- The glow marks the focused button, so Roblox's own blue selection box is switched off.
	local noSelectionBox = Instance.new("Frame")
	noSelectionBox.Name = "NoSelectionBox"
	noSelectionBox.BackgroundTransparency = 1

	local buttonNames: { [string]: string } =
		{ menu = "FinishBackToMenuBtn", setup = "FinishSetupNewRaceBtn", restart = "FinishRestartBtn" }
	local buttons: { [string]: ButtonWidget } = {}
	for id, name in buttonNames do
		local btn = Instance.new("TextButton")
		btn.Name = name
		btn.BackgroundTransparency = 1
		btn.BorderSizePixel = 0
		btn.AutoButtonColor = false
		btn.Text = ""
		btn.SelectionImageObject = noSelectionBox
		btn.ZIndex = 26
		btn.Parent = bar
		local halo = Instance.new("ImageLabel")
		halo.Name = "FocusHalo"
		halo.BackgroundTransparency = 1
		halo.AnchorPoint = Vector2.new(0.5, 0.5)
		halo.Image = MenuIcons.SkinGlassIconFocusHalo
		halo.Visible = false
		halo.ZIndex = 26
		halo.Parent = btn
		local widget: ButtonWidget = {
			btn = btn,
			halo = halo,
			icon = makeIcon(btn, "Icon"),
			label = makeOutlined(btn, "BtnText"),
			hovered = false,
		}
		btn.MouseEnter:Connect(function()
			widget.hovered = true
		end)
		btn.MouseLeave:Connect(function()
			widget.hovered = false
		end)
		btn.Activated:Connect(function()
			onButton(id)
		end)
		buttons[id] = widget
	end

	local bodyKey, barKey = "", ""
	local bodyLayout = { step = 0, leftX = 0 }

	local function layoutRows(view: View, frame: ResultsLayout.Frame, font: Enum.Font, list: { ResultsContent.Row })
		local metrics = ResultsLayout.rows(frame.table.height, #list, frame.fontPx)
		local px, step = metrics.fontPx, metrics.step
		local widestName, widestTime = 0, 0
		for _, r in list do
			widestName = math.max(widestName, textWidth(r.name, px, font))
			local note = if r.note ~= nil then "  " .. r.note else ""
			widestTime = math.max(widestTime, textWidth(r.timeText .. note, px, font))
		end
		local rightEdge = (if #view.stats > 0 then frame.statsX else frame.table.x + frame.table.width)
			- frame.table.x
			- px
		local cols = ResultsLayout.columns(metrics, view.showRank, widestName, widestTime, rightEdge)
		place(rowsArea, frame.table.x, frame.table.y, rightEdge + 8, frame.table.height)
		setScroll(rowsArea, metrics.scrolls, #list * step)
		bodyLayout.step = step
		bodyLayout.leftX = frame.table.x
		for i, r in list do
			local row = rowAt(i)
			local color = if r.isLocal then RED else WHITE
			row.root.Visible = true
			row.root.Size = UDim2.fromOffset(math.ceil(rightEdge), step)
			for _, o in { row.rank, row.name, row.time, row.note } do
				styleText(o, font, px, Enum.TextXAlignment.Left)
				o.main.TextColor3 = color
			end
			row.rank.root.Visible = view.showRank
			setText(row.rank, tostring(r.rank))
			place(row.rank.root, cols.rankX, 0, cols.iconX, step)
			setIcon(row.icon, SkinIconResolver.getKartIcon(r.kartId, view.skin))
			placeIcon(row.icon, cols.iconX, (step - metrics.icon) * 0.5, metrics.icon, metrics.icon)
			setText(row.name, r.name)
			place(row.name.root, cols.nameX, 0, cols.nameWidth, step)
			setText(row.time, r.timeText)
			place(row.time.root, cols.timeX, 0, cols.timeWidth, step)
			row.note.root.Visible = r.note ~= nil
			if r.note ~= nil then
				local sign = r.noteSign or 0
				row.note.main.TextColor3 = if sign > 0 then GAIN elseif sign < 0 then LOSS else WHITE
				setText(row.note, r.note)
				local x = cols.timeX + textWidth(r.timeText .. "  ", px, font)
				place(row.note.root, x, 0, textWidth(r.note, px, font) + 4, step)
			end
		end
		for i = #list + 1, #rows do
			rows[i].root.Visible = false
		end
	end

	local function layoutStats(view: View, frame: ResultsLayout.Frame, font: Enum.Font)
		local px = frame.fontPx
		-- The longest line has to fit beside the table on a narrow screen.
		local widest = 1
		for _, s in view.stats do
			widest = math.max(widest, textWidth(s.text, px, font) + (if s.iconKey ~= nil then px * 2.2 else px * 1.6))
		end
		px = math.max(11, math.floor(px * math.min(1, frame.statsWidth / widest)))
		local step = math.floor(px * 1.55)
		place(statsArea, frame.statsX, frame.table.y, frame.statsWidth, frame.table.height)
		local y = 0
		for i, s in view.stats do
			local line = statLines[i]
			if line == nil then
				line = makeLine(statsArea, "Stat_" .. tostring(i))
				statLines[i] = line
			end
			line.root.Visible = true
			local isKartLine = s.kartId ~= nil
			local height = if s.iconKey ~= nil then math.floor(px * 2.1) else step
			place(line.root, 0, y, frame.statsWidth, height)
			styleText(line.text, font, px, Enum.TextXAlignment.Left)
			setText(line.text, s.text)
			local w = textWidth(s.text, px, font) + 4
			if isKartLine then
				-- "by <name>", closer to the time above, led by that racer's kart
				local size = math.floor(px * 1.35)
				setIcon(line.icon, SkinIconResolver.getKartIcon(s.kartId, view.skin))
				placeIcon(line.icon, 0, (height - size) * 0.5, size, size)
				place(line.text.root, size + px * 0.4, 0, w, height)
			else
				setIcon(line.icon, if s.iconKey ~= nil then SkinIconResolver.getMenuIcon(s.iconKey, view.skin) else nil)
				place(line.text.root, 0, 0, w, height)
				placeIcon(line.icon, w + px * 0.3, 0, height, height)
			end
			y += height
		end
		for i = #view.stats + 1, #statLines do
			statLines[i].root.Visible = false
		end
		y += px * 0.6
		local notePx = math.max(11, math.floor(px * 0.72))
		for i, note in view.notes do
			local o = noteLines[i]
			if o == nil then
				o = makeOutlined(statsArea, "Note_" .. tostring(i))
				o.main.RichText = true
				noteLines[i] = o
			end
			o.root.Visible = true
			styleText(o, ClassicSkin.FONT_TITLE, notePx, Enum.TextXAlignment.Left)
			for _, label in { o.main, o.shadow } do
				label.TextWrapped = true
				label.TextYAlignment = Enum.TextYAlignment.Top
			end
			setText(o, note)
			local plain = string.gsub(note, "<[^>]+>", "")
			local bounds =
				TextService:GetTextSize(plain, notePx, ClassicSkin.FONT_TITLE, Vector2.new(frame.statsWidth, 1000))
			place(o.root, 0, y, frame.statsWidth, bounds.Y + 4)
			y += bounds.Y + notePx * 0.4
		end
		for i = #view.notes + 1, #noteLines do
			noteLines[i].root.Visible = false
		end
	end

	local function layoutTeams(view: View, frame: ResultsLayout.Frame, font: Enum.Font, teams: ResultsContent.TeamView)
		local titlePx, small = frame.titleFontPx, frame.smallFontPx
		local center = Enum.TextXAlignment.Center
		local y = frame.table.y
		styleText(teamTitle, ClassicSkin.FONT_TITLE, titlePx, center)
		setText(teamTitle, teams.title)
		place(teamTitle.root, 0, y, view.vw, titlePx * 1.2)
		y += titlePx * 1.2
		local iconSize = titlePx * 1.5
		local scoreY = y + iconSize
		styleText(teamDash, ClassicSkin.FONT_TITLE, titlePx, center)
		setText(teamDash, "-")
		place(teamDash.root, view.vw * 0.4, scoreY, view.vw * 0.2, titlePx * 1.15)
		local listY = scoreY + titlePx * 1.3
		local listHeight = frame.table.y + frame.table.height - listY
		for i, col in { teams.red, teams.blue } do
			local side = sides[i]
			local centerX = view.vw * (if i == 1 then 0.25 else 0.75)
			setIcon(side.icon, SkinIconResolver.getMenuIcon(col.iconKey, view.skin))
			placeIcon(side.icon, centerX - iconSize, y, iconSize * 2, iconSize)
			styleText(side.score, ClassicSkin.FONT_TITLE, titlePx, center)
			setText(side.score, tostring(col.score))
			place(side.score.root, centerX - view.vw * 0.1, scoreY, view.vw * 0.2, titlePx * 1.15)
			local metrics = ResultsLayout.rows(listHeight, #col.lines, small)
			local areaW = view.vw * 0.46
			place(side.scroller, centerX - areaW * 0.5, listY, areaW, listHeight)
			setScroll(side.scroller, metrics.scrolls, #col.lines * metrics.step)
			for n, l in col.lines do
				local line = side.lines[n]
				if line == nil then
					line = makeLine(side.scroller, "Player_" .. tostring(n))
					side.lines[n] = line
				end
				line.root.Visible = true
				place(line.root, 0, (n - 1) * metrics.step, areaW, metrics.step)
				local gap = metrics.fontPx * 0.5
				local maxText = areaW - metrics.icon - gap - 12
				local w = math.min(maxText, textWidth(l.text, metrics.fontPx, font) + 4)
				local x = (areaW - w - metrics.icon - gap) * 0.5
				setIcon(line.icon, SkinIconResolver.getKartIcon(l.kartId, view.skin))
				placeIcon(line.icon, x, (metrics.step - metrics.icon) * 0.5, metrics.icon, metrics.icon)
				styleText(line.text, font, metrics.fontPx, Enum.TextXAlignment.Left)
				line.text.main.TextTruncate = Enum.TextTruncate.AtEnd
				line.text.shadow.TextTruncate = Enum.TextTruncate.AtEnd
				line.text.main.TextColor3 = if l.red then RED else WHITE
				setText(line.text, l.text)
				place(line.text.root, x + metrics.icon + gap, 0, w, metrics.step)
			end
			for n = #col.lines + 1, #side.lines do
				side.lines[n].root.Visible = false
			end
		end
	end

	local function layoutButtons(view: View, frame: ResultsLayout.Frame, font: Enum.Font)
		for _, w in buttons do
			w.btn.Visible = false
		end
		for _, spec in view.buttons do
			local w = buttons[spec.id]
			local slot = ResultsLayout.buttonSlot(frame.buttonBar, spec.slot)
			w.btn.Visible = true
			place(w.btn, slot.x, slot.y, slot.width, slot.height)
			local px = math.floor(math.min(frame.fontPx, slot.height * 0.26))
			-- a long caption shrinks to its slot instead of running into the next button
			px = math.max(11, math.floor(px * math.min(1, (slot.width - 8) / textWidth(spec.label, px, font))))
			local labelH = math.ceil(px * 1.3)
			local iconH = slot.height - labelH - 2
			setIcon(w.icon, SkinIconResolver.getMenuIcon(spec.iconKey, view.skin))
			placeIcon(w.icon, (slot.width - iconH * 1.4) * 0.5, 0, iconH * 1.4, iconH)
			styleText(w.label, font, px, Enum.TextXAlignment.Center)
			setText(w.label, spec.label)
			place(w.label.root, 0, slot.height - labelH, slot.width, labelH)
			w.halo.Position = UDim2.fromOffset(math.round(slot.width * 0.5), math.round(iconH))
		end
	end

	-- Everything that moves text or images; per-frame work is limited to the slide-in and the focus glow.
	local function contentKey(view: View): string
		local parts = {
			tostring(view.vw),
			tostring(view.vh),
			view.skin :: string,
			tostring(view.fontScale),
			tostring(view.showRank),
		}
		for _, r in (view.rows or {}) :: { ResultsContent.Row } do
			table.insert(parts, table.concat({ r.id, r.kartId, r.name, r.timeText, r.note or "" }, "\1"))
		end
		local teams = view.teams
		if teams ~= nil then
			table.insert(parts, teams.title .. teams.red.score .. ":" .. teams.blue.score)
			for _, col in { teams.red, teams.blue } do
				for _, l in col.lines do
					table.insert(parts, l.kartId .. "\1" .. l.text)
				end
				table.insert(parts, "|")
			end
		end
		for _, s in view.stats do
			table.insert(parts, s.text .. (s.kartId or "") .. (s.iconKey or ""))
		end
		for _, n in view.notes do
			table.insert(parts, n)
		end
		return table.concat(parts, "\2")
	end

	local function update(view: View)
		root.Visible = true
		body.Visible = view.showBody
		local font = if (view.skin :: string) == "Cartoon" then Enum.Font.Cartoon else ClassicSkin.FONT_BODY
		local frame = ResultsLayout.frame(view.vw, view.vh, view.fontScale)
		local rowList = view.rows

		local key = contentKey(view)
		if key ~= bodyKey then
			bodyKey = key
			rowsArea.Visible = rowList ~= nil
			teamsArea.Visible = view.teams ~= nil
			statsArea.Visible = #view.stats > 0 or #view.notes > 0
			if rowList ~= nil then
				layoutRows(view, frame, font, rowList)
			end
			if view.teams ~= nil then
				layoutTeams(view, frame, font, view.teams)
			end
			layoutStats(view, frame, font)
		end
		if rowList ~= nil then
			for i in rowList do
				local x = ResultsLayout.rowOffsetX(view.elapsed, i, view.vw, bodyLayout.leftX)
				rows[i].root.Position = UDim2.fromOffset(math.round(x), (i - 1) * bodyLayout.step)
			end
		end

		if view.elapsed < ResultsLayout.buttonsDelay(view.kartCount) and not bar.Visible then
			return
		end
		local bKey = string.format("%d %d %s %s", view.vw, view.vh, view.skin :: string, tostring(view.fontScale))
		for _, b in view.buttons do
			bKey ..= b.id .. b.label
		end
		if bKey ~= barKey then
			barKey = bKey
			layoutButtons(view, frame, font)
		end
		if not bar.Visible then
			bar.Visible = true
			-- enableAllButtons: operations->select("right")
			OnlineGamepad.focus(buttons[view.buttons[#view.buttons].id].btn)
		end
		local glowW, glowH = ResultsLayout.focusGlowSize(os.clock(), view.vw, view.vh)
		for _, w in buttons do
			local focused = w.hovered or GuiService.SelectedObject == w.btn
			w.halo.Visible = focused
			if focused then
				w.halo.Size = UDim2.fromOffset(glowW, glowH)
			end
		end
	end

	local function hide()
		if not root.Visible then
			return
		end
		root.Visible = false
		bar.Visible = false
		local selected = GuiService.SelectedObject
		for _, w in buttons do
			w.hovered = false
			if selected == w.btn then
				GuiService.SelectedObject = nil
			end
		end
	end

	return {
		root = root,
		update = update,
		hide = hide,
		invalidate = function()
			bodyKey, barKey = "", ""
		end,
	}
end

return table.freeze(ResultsScreen)
