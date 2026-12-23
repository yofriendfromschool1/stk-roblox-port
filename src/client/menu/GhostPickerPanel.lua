--!strict
-- src/client/menu/GhostPickerPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/states_screens/ghost_replay_selection.cpp (STK 1.5)
-- Time Trial Ghost Replay selector (No Ghost / My PB / Global Top 10, up to 2 simultaneous ghosts).

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CatalogData = require(Shared.menu.CatalogData)
local ClassicSkin = require("./ClassicSkin")
local GhostStoreCore = require(Shared.replay.GhostStoreCore)
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)
local MenuFlow = require(Shared.menu.MenuFlow)
local RaceHudMath = require(Shared.hud.RaceHudMath)

export type Handle = {
	frame: ImageLabel,
	setVisible: (visible: boolean) -> (),
	refresh: (config: MenuFlow.SessionConfig, force: boolean?) -> (),
}

type TrackConnFn = (conn: RBXScriptConnection) -> ()

local GhostPickerPanel = {}

local function kartDisplayName(kartId: string): string
	for _, k in ipairs(CatalogData.karts) do
		if k.id == kartId then
			return k.name
		end
	end
	return kartId
end

function GhostPickerPanel.create(
	parent: Instance,
	trackConn: TrackConnFn,
	onSelectionChanged: (slots: { MenuFlow.GhostSlotSelection }) -> ()
): Handle
	local box =
		ClassicSkin.makeGlassBox(parent, "GhostPickerPanel", UDim2.new(0, 16, 0.41, 0), UDim2.new(1, -32, 0.56, 0), 10)
	box.Visible = false

	local titleLbl = Instance.new("TextLabel")
	titleLbl.Name = "Title"
	titleLbl.BackgroundTransparency = 1
	titleLbl.Position = UDim2.fromOffset(10, 6)
	titleLbl.Size = UDim2.new(0.65, -10, 0, 22)
	titleLbl.Font = ClassicSkin.FONT_BODY
	titleLbl.TextSize = 17
	titleLbl.TextXAlignment = Enum.TextXAlignment.Left
	titleLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	titleLbl:SetAttribute("OpenKartSkinRole", "BodyText")
	titleLbl.Text = "Ghost Replay (up to 2)"
	titleLbl.ZIndex = 12
	titleLbl.Parent = box

	local statusLbl = Instance.new("TextLabel")
	statusLbl.Name = "StatusBadge"
	statusLbl.BackgroundTransparency = 1
	statusLbl.Position = UDim2.new(0.65, 0, 0, 6)
	statusLbl.Size = UDim2.new(0.35, -10, 0, 22)
	statusLbl.Font = ClassicSkin.FONT_BODY
	statusLbl.TextSize = 12
	statusLbl.TextXAlignment = Enum.TextXAlignment.Right
	statusLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	statusLbl:SetAttribute("OpenKartSkinRole", "BodyText")
	statusLbl.Text = ""
	statusLbl.ZIndex = 12
	statusLbl.Parent = box

	local noGhostBtn = ClassicSkin.makeGlassButton(
		box,
		"NoGhostBtn",
		"No Ghost",
		UDim2.fromOffset(10, 32),
		UDim2.new(0.34, -14, 0, 32),
		trackConn
	)
	noGhostBtn.ZIndex = 12

	local pbBtn = ClassicSkin.makeGlassButton(
		box,
		"PersonalBestBtn",
		"My PB: None",
		UDim2.new(0.34, 4, 0, 32),
		UDim2.new(0.66, -14, 0, 32),
		trackConn
	)
	pbBtn.ZIndex = 12

	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "GlobalGhostScroll"
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ClipsDescendants = true
	scroll.ScrollingDirection = Enum.ScrollingDirection.Y
	scroll.ScrollBarThickness = 5
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.fromOffset(0, 0)
	scroll.Position = UDim2.fromOffset(10, 70)
	scroll.Size = UDim2.new(1, -20, 1, -76)
	scroll.ZIndex = 11
	scroll.Parent = box

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 4)
	layout.Parent = scroll

	local emptyLbl = Instance.new("TextLabel")
	emptyLbl.Name = "EmptyLabel"
	emptyLbl.BackgroundTransparency = 1
	emptyLbl.Size = UDim2.new(1, -8, 0, 44)
	emptyLbl.Font = ClassicSkin.FONT_BODY
	emptyLbl.TextSize = 16
	emptyLbl.TextWrapped = true
	emptyLbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	emptyLbl:SetAttribute("OpenKartSkinRole", "BodyText")
	emptyLbl.Text = "No global ghosts yet — finish a Time Trial to set #1!"
	emptyLbl.ZIndex = 12
	emptyLbl.Parent = scroll

	local rowButtons: { { btn: TextButton, entry: GhostStoreCore.GlobalGhostEntry } } = {}
	local currentSlots: { MenuFlow.GhostSlotSelection } = {}
	local currentPbMeta: { userId: number, displayName: string, kartId: string, totalTimeMs: number }? = nil
	local lastKey = ""
	local lastFetchAt = 0.0
	local fetchGen = 0

	local function isSlotSelected(kind: "pb" | "global", userId: number): boolean
		for _, s in ipairs(currentSlots) do
			if s.kind == kind and s.userId == userId then
				return true
			end
		end
		return false
	end

	local function syncHighlights()
		ClassicSkin.setButtonSelected(noGhostBtn, #currentSlots == 0)
		local pbSel = currentPbMeta ~= nil and isSlotSelected("pb", currentPbMeta.userId)
		ClassicSkin.setButtonSelected(pbBtn, pbSel)
		for _, r in ipairs(rowButtons) do
			ClassicSkin.setButtonSelected(r.btn, isSlotSelected("global", r.entry.userId))
		end
	end

	local function toggleSlot(slot: MenuFlow.GhostSlotSelection)
		local nextList: { MenuFlow.GhostSlotSelection } = {}
		local removed = false
		for _, s in ipairs(currentSlots) do
			if s.kind == slot.kind and s.userId == slot.userId then
				removed = true
			else
				table.insert(nextList, s)
			end
		end
		if not removed then
			if #nextList >= 2 then
				table.remove(nextList, 2)
			end
			table.insert(nextList, slot)
		end
		currentSlots = nextList
		syncHighlights()
		onSelectionChanged(currentSlots)
	end

	trackConn(noGhostBtn.Activated:Connect(function()
		currentSlots = {}
		syncHighlights()
		onSelectionChanged({})
	end))

	trackConn(pbBtn.Activated:Connect(function()
		if currentPbMeta == nil then
			return
		end
		toggleSlot({
			kind = "pb",
			userId = currentPbMeta.userId,
			displayName = currentPbMeta.displayName,
			kartId = currentPbMeta.kartId,
			totalTimeMs = currentPbMeta.totalTimeMs,
		})
	end))

	local function rebuildRows(list: { GhostStoreCore.GlobalGhostEntry })
		for _, r in ipairs(rowButtons) do
			r.btn:Destroy()
		end
		table.clear(rowButtons)
		emptyLbl.Visible = (#list == 0)

		for idx, entry in ipairs(list) do
			local timeText = RaceHudMath.formatStkTime(entry.totalTimeMs / 1000.0)
			local label = string.format(
				"#%d  %s  (%s)  —  %s",
				entry.rank,
				entry.displayName,
				kartDisplayName(entry.kartId),
				timeText
			)
			local rowBtn = ClassicSkin.makeGlassButton(
				scroll,
				"GlobalGhost_" .. tostring(idx),
				label,
				UDim2.fromOffset(0, 0),
				UDim2.new(1, -6, 0, 28),
				trackConn
			)
			rowBtn.LayoutOrder = idx
			rowBtn.ZIndex = 12
			local rowEntry = entry
			trackConn(rowBtn.Activated:Connect(function()
				toggleSlot({
					kind = "global",
					userId = rowEntry.userId,
					displayName = rowEntry.displayName,
					kartId = rowEntry.kartId,
					totalTimeMs = rowEntry.totalTimeMs,
				})
			end))
			table.insert(rowButtons, { btn = rowBtn, entry = entry })
		end
		syncHighlights()
	end

	local handle: Handle = {
		frame = box,
		setVisible = function(visible: boolean)
			box.Visible = visible
		end,
		refresh = function(config: MenuFlow.SessionConfig, force: boolean?)
			currentSlots = if config.ghostSlots ~= nil then table.clone(config.ghostSlots) else {}
			syncHighlights()
			if config.raceType ~= "TIME_TRIAL" or config.trackId == MenuFlow.RANDOM_TRACK_ID then
				return
			end
			local key = GhostStoreCore.makeConfigKey(config.trackId, config.laps, config.reverse == true)
			local now = os.clock()
			if not force and key == lastKey and (now - lastFetchAt) < 15.0 then
				return
			end
			lastKey = key
			lastFetchAt = now
			fetchGen += 1
			local myGen = fetchGen
			statusLbl.Text = "Loading..."

			task.spawn(function()
				local remotes = ReplicatedStorage:FindFirstChild(GreyboxProtocol.REMOTES_FOLDER)
				local rf = if remotes then remotes:FindFirstChild("GhostSync") else nil
				if not (rf and rf:IsA("RemoteFunction")) then
					if myGen == fetchGen then
						statusLbl.Text = "Offline"
					end
					return
				end
				local ok, resp = pcall(function()
					return (rf :: RemoteFunction):InvokeServer("LIST", {
						trackId = config.trackId,
						laps = config.laps,
						reverse = config.reverse == true,
					})
				end)
				if myGen ~= fetchGen then
					return
				end
				if not ok or type(resp) ~= "table" then
					statusLbl.Text = "Unavailable"
					return
				end
				statusLbl.Text = if resp.persisted == true then "Cloud" else "Local Session"
				if type(resp.personalBest) == "table" then
					currentPbMeta = resp.personalBest
					local pbTime = RaceHudMath.formatStkTime((resp.personalBest.totalTimeMs or 0) / 1000.0)
					ClassicSkin.setButtonText(
						pbBtn,
						string.format("My PB: %s (%s)", pbTime, kartDisplayName(resp.personalBest.kartId or "tux"))
					)
				else
					currentPbMeta = nil
					ClassicSkin.setButtonText(pbBtn, "My PB: None")
				end
				local globals = if type(resp.globalTop10) == "table" then resp.globalTop10 else {}
				rebuildRows(globals)
			end)
		end,
	}

	return handle
end

return GhostPickerPanel
