--!strict
-- src/client/menu/LobbyPanel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- STK classic-skin online lobby UI (create_server.stkgui + networking_lobby.stkgui).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CatalogData = require(Shared.menu.CatalogData)
local ClassicSkin = require("./ClassicSkin")
local LobbyState = require(Shared.net.LobbyState)
local MenuFlow = require(Shared.menu.MenuFlow)

local LobbyPanel = {}

local function fireLobby(cmd: string, payload: any?)
	local remotes = ReplicatedStorage:FindFirstChild("OpenKartRemotes")
	local ev = if remotes then remotes:FindFirstChild("LobbyCommand") else nil
	if ev and ev:IsA("RemoteEvent") then
		ev:FireServer(cmd, payload)
	end
end

local function makeRowLabel(parent: Instance, text: string, x: number, y: number, w: number): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.BackgroundTransparency = 1
	lbl.Position = UDim2.fromOffset(x, y)
	lbl.Size = UDim2.fromOffset(w, 28)
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextSize = 15
	lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.Text = text
	lbl.ZIndex = 12
	lbl.Parent = parent
	return lbl
end

-- Height reserved at the bottom of a box for its pinned primary-action bar (unscaled units).
local ACTION_BAR_HEIGHT = 56

-- Box children are placed with fixed offsets that exceed a phone's safe height, so each box gets
-- a scrolling body: desktop looks identical (everything fits), phones scroll instead of clipping.
local function makeScrollBody(box: GuiObject, bottomReserve: number): ScrollingFrame
	local body = Instance.new("ScrollingFrame")
	body.Name = "ScrollBody"
	body.BackgroundTransparency = 1
	body.BorderSizePixel = 0
	body.Position = UDim2.fromOffset(0, 4)
	body.Size = UDim2.new(1, 0, 1, -(bottomReserve + 8))
	body.CanvasSize = UDim2.fromOffset(0, 0)
	body.AutomaticCanvasSize = Enum.AutomaticSize.Y
	body.ScrollingDirection = Enum.ScrollingDirection.Y
	body.ScrollBarThickness = 6
	body.ElasticBehavior = Enum.ElasticBehavior.Never
	body.ZIndex = box.ZIndex
	body.Parent = box
	return body
end

local function makeValueBox(parent: Instance, name: string, x: number, y: number, w: number): TextLabel
	local lbl = Instance.new("TextLabel")
	lbl.Name = name
	lbl.BackgroundColor3 = Color3.fromRGB(240, 244, 250)
	lbl.BackgroundTransparency = 0.15
	lbl.BorderSizePixel = 1
	lbl.BorderColor3 = Color3.fromRGB(90, 100, 120)
	lbl.Position = UDim2.fromOffset(x, y)
	lbl.Size = UDim2.fromOffset(w, 28)
	lbl.Font = ClassicSkin.FONT_BODY
	lbl.TextSize = 15
	lbl.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	lbl.Text = ""
	lbl.ZIndex = 12
	lbl.Parent = parent
	return lbl
end

function LobbyPanel.build(
	parent: Frame,
	trackConn: (RBXScriptConnection) -> (),
	onBack: () -> ()
): { refresh: () -> () }
	local localPlayer = Players.LocalPlayer
	local myUserId = if localPlayer then localPlayer.UserId else 0
	if myUserId == 0 and localPlayer then
		myUserId = 1
	end

	local backBtn = Instance.new("ImageButton")
	backBtn.Name = "LobbyBackBtn"
	backBtn.BackgroundTransparency = 1
	backBtn.BorderSizePixel = 0
	backBtn.Position = UDim2.fromScale(0.01, 0.005)
	backBtn.Size = UDim2.fromOffset(64, 64) -- >= 44 screen px even at the phone UIScale floor
	ClassicSkin.setMenuIcon(backBtn, "Back")
	backBtn.ScaleType = Enum.ScaleType.Fit
	backBtn.ZIndex = 14
	backBtn.Parent = parent
	trackConn(backBtn.Activated:Connect(function()
		fireLobby("LEAVE_LOBBY")
		onBack()
	end))

	local headerLbl = Instance.new("TextLabel")
	headerLbl.Name = "LobbyHeader"
	headerLbl.BackgroundTransparency = 1
	headerLbl.Position = UDim2.fromScale(0.15, 0.005)
	headerLbl.Size = UDim2.fromScale(0.70, 0.085)
	headerLbl.Font = Enum.Font.FredokaOne
	headerLbl.TextScaled = true
	headerLbl.Text = "Online Lobby"
	headerLbl.ZIndex = 12
	headerLbl.Parent = parent
	ClassicSkin.applyHeaderGradient(headerLbl)

	local statusBanner = Instance.new("TextLabel")
	statusBanner.Name = "LobbyStatusLbl"
	statusBanner.BackgroundTransparency = 1
	statusBanner.Position = UDim2.fromScale(0.04, 0.095)
	statusBanner.Size = UDim2.fromScale(0.92, 0.045)
	statusBanner.Font = ClassicSkin.FONT_BODY
	statusBanner.TextSize = 16
	statusBanner.TextColor3 = ClassicSkin.COLOR_TEXT_FOCUSED
	statusBanner.TextStrokeTransparency = 0.35
	statusBanner.Text = "Connecting to lobby..."
	statusBanner.ZIndex = 12
	statusBanner.Parent = parent

	local settingsFrame = ClassicSkin.makeGlassBox(
		parent,
		"LobbySettingsBox",
		UDim2.fromScale(0.03, 0.145),
		UDim2.fromScale(0.51, 0.81),
		10
	)
	local rosterFrame = ClassicSkin.makeGlassBox(
		parent,
		"LobbyRosterBox",
		UDim2.fromScale(0.56, 0.145),
		UDim2.fromScale(0.41, 0.81),
		10
	)
	local settingsBox = makeScrollBody(settingsFrame, 0)
	local rosterBox = makeScrollBody(rosterFrame, ACTION_BAR_HEIGHT)

	-- Settings controls (Left box)
	makeRowLabel(settingsBox, "Track:", 16, 14, 110)
	local trackValLbl = makeValueBox(settingsBox, "LobbyTrackVal", 130, 14, 240)
	trackValLbl.Text = ""

	makeRowLabel(settingsBox, "Mode:", 16, 52, 110)
	local modeNormalBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyModeNormalBtn",
		"Normal Race",
		UDim2.fromOffset(130, 50),
		UDim2.fromOffset(122, 32),
		trackConn
	)
	local modeTtBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyModeTTBtn",
		"Time Trial",
		UDim2.fromOffset(260, 50),
		UDim2.fromOffset(110, 32),
		trackConn
	)

	makeRowLabel(settingsBox, "Difficulty:", 16, 94, 110)
	local diffDefs: { { id: MenuFlow.Difficulty, label: string } } = {
		{ id = "novice", label = "Novice" },
		{ id = "intermediate", label = "Interm." },
		{ id = "expert", label = "Expert" },
		{ id = "best", label = "SuperTux" },
	}
	local diffBtns: { [string]: TextButton } = {}
	for i, d in ipairs(diffDefs) do
		local btn = ClassicSkin.makeGlassButton(
			settingsBox,
			"LobbyDiff_" .. d.id,
			d.label,
			UDim2.fromOffset(130 + (i - 1) * 76, 92),
			UDim2.fromOffset(72, 32),
			trackConn
		)
		diffBtns[d.id] = btn
	end

	makeRowLabel(settingsBox, "Laps:", 16, 138, 110)
	local lapsMinusBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyLapsMinus",
		"-",
		UDim2.fromOffset(130, 136),
		UDim2.fromOffset(36, 30),
		trackConn
	)
	local lapsValLbl = makeValueBox(settingsBox, "LobbyLapsVal", 172, 137, 64)
	local lapsPlusBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyLapsPlus",
		"+",
		UDim2.fromOffset(242, 136),
		UDim2.fromOffset(36, 30),
		trackConn
	)

	makeRowLabel(settingsBox, "Max Players:", 16, 178, 110)
	local maxMinusBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyMaxMinus",
		"-",
		UDim2.fromOffset(130, 176),
		UDim2.fromOffset(36, 30),
		trackConn
	)
	local maxValLbl = makeValueBox(settingsBox, "LobbyMaxVal", 172, 177, 64)
	local maxPlusBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyMaxPlus",
		"+",
		UDim2.fromOffset(242, 176),
		UDim2.fromOffset(36, 30),
		trackConn
	)

	makeRowLabel(settingsBox, "AI Karts:", 16, 218, 110)
	local aiMinusBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyAiMinus",
		"-",
		UDim2.fromOffset(130, 216),
		UDim2.fromOffset(36, 30),
		trackConn
	)
	local aiValLbl = makeValueBox(settingsBox, "LobbyAiVal", 172, 217, 64)
	local aiPlusBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyAiPlus",
		"+",
		UDim2.fromOffset(242, 216),
		UDim2.fromOffset(36, 30),
		trackConn
	)

	makeRowLabel(settingsBox, "Password:", 16, 260, 110)
	local hostPwBox = Instance.new("TextBox")
	hostPwBox.Name = "HostPasswordBox"
	hostPwBox.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	hostPwBox.BorderColor3 = Color3.fromRGB(90, 100, 120)
	hostPwBox.Position = UDim2.fromOffset(130, 258)
	hostPwBox.Size = UDim2.fromOffset(148, 30)
	hostPwBox.Font = ClassicSkin.FONT_BODY
	hostPwBox.TextSize = 14
	hostPwBox.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	hostPwBox.PlaceholderText = "(optional)"
	hostPwBox.ClearTextOnFocus = false
	hostPwBox.Text = ""
	hostPwBox.ZIndex = 12
	hostPwBox.Parent = settingsBox

	local applyPwBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"ApplyPasswordBtn",
		"Set PW",
		UDim2.fromOffset(284, 257),
		UDim2.fromOffset(72, 32),
		trackConn
	)
	local clearPwBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"ClearPasswordBtn",
		"Clear",
		UDim2.fromOffset(362, 257),
		UDim2.fromOffset(64, 32),
		trackConn
	)

	local reservedBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"CreateReservedBtn",
		"Publish Reserved Lobby",
		UDim2.fromOffset(16, 312),
		UDim2.fromOffset(195, 34),
		trackConn
	)
	local lobbyRevBtn = ClassicSkin.makeGlassButton(
		settingsBox,
		"LobbyReverseBtn",
		"Reverse: Off",
		UDim2.fromOffset(220, 312),
		UDim2.fromOffset(140, 34),
		trackConn
	)
	local reservedLbl = makeRowLabel(settingsBox, "In-server lobby active", 16, 354, 420)
	reservedLbl.Name = "ReservedStatusLbl"
	reservedLbl.TextColor3 = ClassicSkin.COLOR_TEXT_CREDITS
	reservedLbl.TextSize = 13

	-- Roster & Ready/Start (Right box)
	local rosterTitle = makeRowLabel(rosterBox, "Players in Lobby:", 16, 12, 240)
	rosterTitle.TextSize = 17

	local rosterList = Instance.new("ScrollingFrame")
	rosterList.Name = "LobbyRosterList"
	rosterList.CanvasSize = UDim2.fromOffset(0, 0)
	rosterList.AutomaticCanvasSize = Enum.AutomaticSize.Y
	rosterList.ScrollingDirection = Enum.ScrollingDirection.Y
	rosterList.ScrollBarThickness = 6
	rosterList.ElasticBehavior = Enum.ElasticBehavior.Never
	rosterList.BorderSizePixel = 1
	rosterList.BackgroundColor3 = Color3.fromRGB(235, 240, 248)
	rosterList.BackgroundTransparency = 0.25
	rosterList.BorderColor3 = Color3.fromRGB(110, 120, 140)
	rosterList.Position = UDim2.fromOffset(16, 44)
	rosterList.Size = UDim2.new(1, -32, 0, 210)
	rosterList.ZIndex = 12
	rosterList.Parent = rosterBox

	local rosterLayout = Instance.new("UIListLayout")
	rosterLayout.Padding = UDim.new(0, 4)
	rosterLayout.SortOrder = Enum.SortOrder.LayoutOrder
	rosterLayout.Parent = rosterList

	local kartLbl = makeRowLabel(rosterBox, "Selected Kart: Tux", 16, 266, 200)
	kartLbl.Name = "LobbyKartLbl"

	local readyBtn = ClassicSkin.makeGlassButton(
		rosterFrame,
		"LobbyReadyBtn",
		"Ready",
		UDim2.new(0, 16, 1, -50),
		UDim2.fromOffset(150, 44),
		trackConn
	)
	local startBtn = ClassicSkin.makeGlassButton(
		rosterFrame,
		"LobbyStartBtn",
		"Start Race",
		UDim2.new(0, 178, 1, -50),
		UDim2.fromOffset(170, 44),
		trackConn
	)

	-- Password Gate Overlay (for non-host clients when hasPassword == true and not yet admitted)
	local pwGate = ClassicSkin.makeGlassBox(
		parent,
		"LobbyPasswordGate",
		UDim2.fromScale(0.22, 0.18),
		UDim2.fromScale(0.56, 0.62),
		20
	)
	pwGate.Visible = false

	local pwGateTitle = makeRowLabel(pwGate, "Private Lobby — Enter Password", 24, 22, 340)
	pwGateTitle.TextSize = 18
	pwGateTitle.ZIndex = 21

	local pwInput = Instance.new("TextBox")
	pwInput.Name = "PasswordInput"
	pwInput.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	pwInput.BorderColor3 = Color3.fromRGB(80, 90, 110)
	pwInput.Position = UDim2.fromOffset(24, 68)
	pwInput.Size = UDim2.new(1, -48, 0, 36)
	pwInput.Font = ClassicSkin.FONT_BODY
	pwInput.TextSize = 16
	pwInput.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
	pwInput.PlaceholderText = "Server password..."
	pwInput.ClearTextOnFocus = false
	pwInput.Text = ""
	pwInput.ZIndex = 21
	pwInput.Parent = pwGate

	local pwSubmitBtn = ClassicSkin.makeGlassButton(
		pwGate,
		"SubmitPasswordBtn",
		"Join Lobby",
		UDim2.fromOffset(24, 120),
		UDim2.fromOffset(150, 36),
		trackConn
	)
	pwSubmitBtn.ZIndex = 21

	local pwErrLbl = makeRowLabel(pwGate, "", 24, 168, 360)
	pwErrLbl.Name = "PasswordErrorLbl"
	pwErrLbl.TextColor3 = Color3.fromRGB(190, 30, 30)
	pwErrLbl.ZIndex = 21

	-- Server-authoritative Voting Overlay (track + laps + reverse, matching All Tracks voting)
	local votingFrame =
		ClassicSkin.makeGlassBox(parent, "LobbyVotingBox", UDim2.fromScale(0.06, 0.14), UDim2.fromScale(0.88, 0.80), 18)
	votingFrame.Visible = false
	local votingBox = makeScrollBody(votingFrame, ACTION_BAR_HEIGHT)

	local voteTitle = makeRowLabel(votingBox, "Vote: Track, Laps & Reverse", 20, 14, 380)
	voteTitle.TextSize = 20
	voteTitle.ZIndex = 19

	local voteTimerLbl = makeRowLabel(votingBox, "Remaining time: 25", 20, 48, 300)
	voteTimerLbl.Name = "VoteTimerLbl"
	voteTimerLbl.TextColor3 = Color3.fromRGB(200, 75, 10)
	voteTimerLbl.TextSize = 17
	voteTimerLbl.ZIndex = 19

	-- Scrollable thumbnail grid: one card per playable track plus Random, so 21+ tracks stay reachable.
	local voteTrackRow = Instance.new("ScrollingFrame")
	voteTrackRow.Name = "VoteTrackRow"
	voteTrackRow.Position = UDim2.fromOffset(20, 86)
	voteTrackRow.Size = UDim2.new(1, -40, 0, 196)
	voteTrackRow.BackgroundTransparency = 1
	voteTrackRow.BorderSizePixel = 0
	voteTrackRow.ScrollBarThickness = 8
	voteTrackRow.ScrollingDirection = Enum.ScrollingDirection.Y
	voteTrackRow.AutomaticCanvasSize = Enum.AutomaticSize.Y
	voteTrackRow.CanvasSize = UDim2.fromOffset(0, 0)
	voteTrackRow.ZIndex = 19
	voteTrackRow.Parent = votingBox
	local voteGrid = Instance.new("UIGridLayout")
	voteGrid.CellSize = UDim2.fromOffset(200, 56)
	voteGrid.CellPadding = UDim2.fromOffset(8, 8)
	voteGrid.SortOrder = Enum.SortOrder.LayoutOrder
	voteGrid.Parent = voteTrackRow

	local voteSelectedTrack = if CatalogData.tracks[1] ~= nil then CatalogData.tracks[1].id else "sandtrack"
	local voteSelectedLaps = if CatalogData.tracks[1] ~= nil then CatalogData.tracks[1].defaultLaps else 3
	local voteSelectedReverse = false
	local voteTrackButtons: { [string]: TextButton } = {}
	local vLapsVal: TextLabel

	local function addVoteCard(
		id: string,
		title: string,
		subtitle: string,
		image: string,
		defaultLaps: number?,
		order: number
	)
		local btn = ClassicSkin.makeGlassButton(
			voteTrackRow,
			"VoteTrack_" .. id,
			"",
			UDim2.fromOffset(0, 0),
			UDim2.fromOffset(200, 56),
			trackConn
		)
		btn.LayoutOrder = order
		btn.ZIndex = 20
		local thumb = Instance.new("ImageLabel")
		thumb.Name = "Thumb"
		thumb.BackgroundColor3 = Color3.fromRGB(16, 24, 38)
		thumb.BorderSizePixel = 0
		thumb.Position = UDim2.fromOffset(6, 6)
		thumb.Size = UDim2.fromOffset(56, 44)
		thumb.Image = image
		thumb.ScaleType = Enum.ScaleType.Crop
		thumb.ZIndex = 21
		thumb.Parent = btn
		if image == "" then
			local mark = Instance.new("TextLabel")
			mark.BackgroundTransparency = 1
			mark.Size = UDim2.fromScale(1, 1)
			mark.Font = ClassicSkin.FONT_BODY
			mark.TextSize = 28
			mark.TextColor3 = Color3.fromRGB(240, 240, 240)
			mark.Text = "?"
			mark.ZIndex = 22
			mark.Parent = thumb
		end
		local name = Instance.new("TextLabel")
		name.Name = "TrackName"
		name.BackgroundTransparency = 1
		name.Position = UDim2.fromOffset(68, 6)
		name.Size = UDim2.new(1, -72, 0, 24)
		name.Font = ClassicSkin.FONT_BODY
		name.TextSize = 15
		name.TextXAlignment = Enum.TextXAlignment.Left
		name.TextTruncate = Enum.TextTruncate.AtEnd
		name.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		name.Text = title
		name.ZIndex = 21
		name.Parent = btn
		local sub = Instance.new("TextLabel")
		sub.Name = "TrackMeta"
		sub.BackgroundTransparency = 1
		sub.Position = UDim2.fromOffset(68, 30)
		sub.Size = UDim2.new(1, -72, 0, 18)
		sub.Font = ClassicSkin.FONT_BODY
		sub.TextSize = 12
		sub.TextXAlignment = Enum.TextXAlignment.Left
		sub.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
		sub.Text = subtitle
		sub.ZIndex = 21
		sub.Parent = btn
		voteTrackButtons[id] = btn
		trackConn(btn.Activated:Connect(function()
			voteSelectedTrack = id
			if defaultLaps ~= nil then
				voteSelectedLaps = defaultLaps
				vLapsVal.Text = tostring(voteSelectedLaps)
			end
			for otherId, b in pairs(voteTrackButtons) do
				ClassicSkin.setButtonSelected(b, otherId == voteSelectedTrack)
			end
		end))
	end

	local voteOrder = 0
	for _, tEntry in ipairs(CatalogData.tracks) do
		if tEntry.playable then
			voteOrder += 1
			addVoteCard(
				tEntry.id,
				tEntry.name,
				string.format("%d laps", tEntry.defaultLaps),
				tEntry.screenshotId,
				tEntry.defaultLaps,
				voteOrder
			)
		end
	end
	addVoteCard(MenuFlow.RANDOM_TRACK_ID, "Random Track", "Server picks", "", nil, voteOrder + 1)
	ClassicSkin.setButtonSelected(voteTrackButtons[voteSelectedTrack], true)

	makeRowLabel(votingBox, "Number of laps:", 20, 298, 150).ZIndex = 19
	local vLapsMinus = ClassicSkin.makeGlassButton(
		votingBox,
		"VoteLapsMinus",
		"-",
		UDim2.fromOffset(180, 296),
		UDim2.fromOffset(38, 32),
		trackConn
	)
	vLapsVal = makeValueBox(votingBox, "VoteLapsVal", 224, 297, 60)
	vLapsVal.Text = tostring(voteSelectedLaps)
	vLapsVal.ZIndex = 19
	local vLapsPlus = ClassicSkin.makeGlassButton(
		votingBox,
		"VoteLapsPlus",
		"+",
		UDim2.fromOffset(290, 296),
		UDim2.fromOffset(38, 32),
		trackConn
	)
	local vRevBtn = ClassicSkin.makeGlassButton(
		votingBox,
		"VoteReverseBtn",
		"Drive in reverse: Off",
		UDim2.fromOffset(20, 346),
		UDim2.fromOffset(220, 36),
		trackConn
	)
	local vCastBtn = ClassicSkin.makeGlassButton(
		votingFrame,
		"VoteCastBtn",
		"Cast Vote",
		UDim2.new(0, 20, 1, -50),
		UDim2.fromOffset(180, 44),
		trackConn
	)
	local voteTallyLbl = makeRowLabel(votingFrame, "Votes: 0", 212, 0, 420)
	voteTallyLbl.Position = UDim2.new(0, 212, 1, -42)
	voteTallyLbl.Name = "VoteTallyLbl"
	voteTallyLbl.ZIndex = 19

	trackConn(vLapsMinus.Activated:Connect(function()
		voteSelectedLaps = math.clamp(voteSelectedLaps - 1, 1, 20)
		vLapsVal.Text = tostring(voteSelectedLaps)
	end))
	trackConn(vLapsPlus.Activated:Connect(function()
		voteSelectedLaps = math.clamp(voteSelectedLaps + 1, 1, 20)
		vLapsVal.Text = tostring(voteSelectedLaps)
	end))
	trackConn(vRevBtn.Activated:Connect(function()
		voteSelectedReverse = not voteSelectedReverse
		ClassicSkin.setButtonText(
			vRevBtn,
			if voteSelectedReverse then "Drive in reverse: On" else "Drive in reverse: Off"
		)
		ClassicSkin.setButtonSelected(vRevBtn, voteSelectedReverse)
	end))
	trackConn(vCastBtn.Activated:Connect(function()
		fireLobby("SUBMIT_VOTE", {
			trackId = voteSelectedTrack,
			laps = voteSelectedLaps,
			reverse = voteSelectedReverse,
		})
	end))

	local latestSnap: LobbyState.PublicLobbySnapshot? = nil

	local function isHostAndUnlocked(): boolean
		if latestSnap == nil then
			return false
		end
		return latestSnap.hostUserId == myUserId and not latestSnap.settingsLocked and latestSnap.phase == "LOBBY"
	end

	local function renderSnap()
		local snap = latestSnap
		if snap == nil then
			statusBanner.Text = "Connecting to server lobby..."
			pwGate.Visible = false
			return
		end

		local s = snap.settings
		local hostName = "None"
		local me: LobbyState.LobbyPlayer? = nil
		local allReady = true
		local admittedCount = 0
		for _, p in ipairs(snap.players) do
			if p.userId == snap.hostUserId then
				hostName = p.name
			end
			if p.userId == myUserId then
				me = p
			end
			if p.admitted then
				admittedCount += 1
				if not p.ready then
					allReady = false
				end
			end
		end

		local lockTag = if snap.settingsLocked then "LOCKED (Racing)" else "Open"
		local pwTag = if s.hasPassword then "Private (Password)" else "Public"
		statusBanner.Text = string.format(
			"%s  |  Host: %s  |  %s  |  %s  |  %d/%d Players",
			s.serverName,
			hostName,
			lockTag,
			pwTag,
			admittedCount,
			s.maxPlayers
		)

		local needsPw = (me ~= nil and not me.admitted and s.hasPassword)
		local isVoting = (snap.phase == "VOTING" and snap.voting ~= nil and snap.voting.active)
		pwGate.Visible = needsPw
		votingFrame.Visible = (not needsPw) and isVoting
		settingsFrame.Visible = (not needsPw) and not isVoting
		rosterFrame.Visible = (not needsPw) and not isVoting
		if isVoting and snap.voting ~= nil then
			voteTimerLbl.Text = string.format("Remaining time: %d", snap.voting.remainingSec)
			local tallyCount = 0
			for _ in pairs(snap.voting.votes) do
				tallyCount += 1
			end
			voteTallyLbl.Text = string.format("Votes cast: %d / %d", tallyCount, admittedCount)
			for id, b in pairs(voteTrackButtons) do
				ClassicSkin.setButtonSelected(b, id == voteSelectedTrack)
			end
		end
		ClassicSkin.setButtonText(lobbyRevBtn, if s.reverse then "Reverse: On" else "Reverse: Off")
		ClassicSkin.setButtonSelected(lobbyRevBtn, s.reverse == true)

		ClassicSkin.setButtonSelected(modeNormalBtn, s.raceType == "NORMAL_RACE")
		ClassicSkin.setButtonSelected(modeTtBtn, s.raceType == "TIME_TRIAL")
		for diffId, btn in pairs(diffBtns) do
			ClassicSkin.setButtonSelected(btn, s.difficulty == diffId)
		end

		local trackName = s.trackId
		for _, tEntry in ipairs(CatalogData.tracks) do
			if tEntry.id == s.trackId then
				trackName = tEntry.name
			end
		end
		trackValLbl.Text = trackName
		lapsValLbl.Text = tostring(s.laps)
		maxValLbl.Text = tostring(s.maxPlayers)
		aiValLbl.Text = tostring(s.aiCount)

		local hostEdit = isHostAndUnlocked()
		hostPwBox.TextEditable = hostEdit
		applyPwBtn.Visible = hostEdit
		clearPwBtn.Visible = hostEdit

		for _, child in ipairs(rosterList:GetChildren()) do
			if child:IsA("TextLabel") then
				child:Destroy()
			end
		end
		for idx, p in ipairs(snap.players) do
			local row = Instance.new("TextLabel")
			row.Name = "PlayerRow_" .. tostring(p.userId)
			row.LayoutOrder = idx
			row.Size = UDim2.new(1, -8, 0, 28)
			row.BackgroundTransparency = 0.35
			row.BackgroundColor3 = if p.userId == snap.hostUserId
				then Color3.fromRGB(255, 240, 200)
				else Color3.fromRGB(255, 255, 255)
			row.BorderSizePixel = 0
			row.Font = ClassicSkin.FONT_BODY
			row.TextSize = 14
			row.TextXAlignment = Enum.TextXAlignment.Left
			row.TextColor3 = ClassicSkin.COLOR_TEXT_NEUTRAL
			local role = if p.userId == snap.hostUserId then "[HOST] " else ""
			local readyTxt = if not p.admitted then "[PW PENDING]" elseif p.ready then "[READY]" else "[WAITING]"
			row.Text = string.format("  %s%s  (%s)  %s", role, p.name, p.kartId, readyTxt)
			row.ZIndex = 13
			row.Parent = rosterList
		end

		local amReady = me ~= nil and me.ready
		ClassicSkin.setButtonText(readyBtn, if amReady then "Ready (On)" else "Ready")
		ClassicSkin.setButtonSelected(readyBtn, amReady)

		local isHost = (snap.hostUserId == myUserId)
		startBtn.Visible = isHost
		if isHost then
			local readyToStart = admittedCount > 0 and allReady and not snap.settingsLocked
			ClassicSkin.setButtonText(startBtn, if readyToStart then "Start Race" else "Wait Ready...")
			ClassicSkin.setButtonSelected(startBtn, readyToStart)
		end
	end

	trackConn(modeNormalBtn.Activated:Connect(function()
		if isHostAndUnlocked() then
			fireLobby("UPDATE_SETTINGS", { raceType = "NORMAL_RACE" })
		end
	end))
	trackConn(modeTtBtn.Activated:Connect(function()
		if isHostAndUnlocked() then
			fireLobby("UPDATE_SETTINGS", { raceType = "TIME_TRIAL" })
		end
	end))
	for diffId, btn in pairs(diffBtns) do
		trackConn(btn.Activated:Connect(function()
			if isHostAndUnlocked() then
				fireLobby("UPDATE_SETTINGS", { difficulty = diffId })
			end
		end))
	end
	trackConn(lapsMinusBtn.Activated:Connect(function()
		if isHostAndUnlocked() and latestSnap then
			fireLobby("UPDATE_SETTINGS", { laps = latestSnap.settings.laps - 1 })
		end
	end))
	trackConn(lapsPlusBtn.Activated:Connect(function()
		if isHostAndUnlocked() and latestSnap then
			fireLobby("UPDATE_SETTINGS", { laps = latestSnap.settings.laps + 1 })
		end
	end))
	trackConn(maxMinusBtn.Activated:Connect(function()
		if isHostAndUnlocked() and latestSnap then
			fireLobby("UPDATE_SETTINGS", { maxPlayers = latestSnap.settings.maxPlayers - 1 })
		end
	end))
	trackConn(maxPlusBtn.Activated:Connect(function()
		if isHostAndUnlocked() and latestSnap then
			fireLobby("UPDATE_SETTINGS", { maxPlayers = latestSnap.settings.maxPlayers + 1 })
		end
	end))
	trackConn(aiMinusBtn.Activated:Connect(function()
		if isHostAndUnlocked() and latestSnap then
			fireLobby("UPDATE_SETTINGS", { aiCount = latestSnap.settings.aiCount - 1 })
		end
	end))
	trackConn(aiPlusBtn.Activated:Connect(function()
		if isHostAndUnlocked() and latestSnap then
			fireLobby("UPDATE_SETTINGS", { aiCount = latestSnap.settings.aiCount + 1 })
		end
	end))
	trackConn(applyPwBtn.Activated:Connect(function()
		if isHostAndUnlocked() then
			fireLobby("UPDATE_SETTINGS", { password = hostPwBox.Text })
		end
	end))
	trackConn(clearPwBtn.Activated:Connect(function()
		if isHostAndUnlocked() then
			hostPwBox.Text = ""
			fireLobby("UPDATE_SETTINGS", { password = "" })
		end
	end))
	trackConn(readyBtn.Activated:Connect(function()
		if latestSnap == nil or latestSnap.settingsLocked then
			return
		end
		local amReady = false
		for _, p in ipairs(latestSnap.players) do
			if p.userId == myUserId then
				amReady = p.ready
				break
			end
		end
		fireLobby("SET_READY", { ready = not amReady })
	end))
	trackConn(startBtn.Activated:Connect(function()
		if isHostAndUnlocked() then
			fireLobby("START_LOBBY_RACE")
		end
	end))
	trackConn(pwSubmitBtn.Activated:Connect(function()
		fireLobby("SUBMIT_PASSWORD", { password = pwInput.Text })
	end))
	trackConn(reservedBtn.Activated:Connect(function()
		fireLobby("CREATE_RESERVED_SERVER")
	end))
	trackConn(lobbyRevBtn.Activated:Connect(function()
		if isHostAndUnlocked() and latestSnap then
			fireLobby("UPDATE_SETTINGS", { reverse = not latestSnap.settings.reverse })
		end
	end))

	task.spawn(function()
		local remotes = ReplicatedStorage:WaitForChild("OpenKartRemotes", 10)
		if not remotes then
			return
		end
		local lobbyEv = remotes:WaitForChild("LobbyState", 10)
		if lobbyEv and lobbyEv:IsA("RemoteEvent") then
			trackConn(lobbyEv.OnClientEvent:Connect(function(msg: any)
				if type(msg) ~= "table" then
					return
				end
				if msg.type == "SNAPSHOT" and type(msg.snapshot) == "table" then
					latestSnap = msg.snapshot :: LobbyState.PublicLobbySnapshot
					renderSnap()
				elseif msg.type == "PASSWORD_RESULT" then
					if msg.ok then
						pwErrLbl.Text = ""
					else
						pwErrLbl.Text = "Rejected: " .. tostring(msg.reason or "WRONG_PASSWORD")
					end
				elseif msg.type == "RESERVED_RESULT" then
					if msg.ok and type(msg.entry) == "table" then
						reservedLbl.Text = "Reserved: " .. tostring(msg.entry.lobbyId)
					else
						reservedLbl.Text = "Reserved: " .. tostring(msg.reason or "UNAVAILABLE")
					end
				elseif msg.type == "TELEPORT_ERROR" or msg.type == "RESERVED_JOIN_RESULT" then
					if msg.ok == false then
						reservedLbl.Text = tostring(msg.message or msg.reason or "TELEPORT_FAILED")
						reservedLbl.TextColor3 = Color3.fromRGB(195, 35, 35)
					end
				end
			end))
			fireLobby("REQUEST_LOBBY_STATE")
		end
	end)

	renderSnap()
	return { refresh = renderSnap }
end

return LobbyPanel
