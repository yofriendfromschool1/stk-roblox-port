--!strict
-- src/client/track/BillboardPresenter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/tracks/track_object_presentation.cpp:L802-L865 (STK 1.5).
-- Renders camera-facing track billboards with STK's linear close-range fadeout ramp and
-- tears down cleanly on track switch.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local TrackRegistry = require(Shared.track.TrackRegistry)

type Entry = {
	part: Part,
	image: ImageLabel,
	fadeout: boolean,
	fadeStart: number,
	fadeEnd: number,
}

export type State = {
	folder: Folder?,
	entries: { Entry },
}

local FOLDER_NAME = "OpenKartTrackBillboards"

local BillboardPresenter = {}

function BillboardPresenter.create(): State
	return {
		folder = nil,
		entries = {},
	}
end

function BillboardPresenter.teardown(state: State): ()
	if state.folder ~= nil then
		state.folder:Destroy()
		state.folder = nil
	end
	table.clear(state.entries)
end

-- Pure alpha helper matching track_object_presentation.cpp:L844-L857:
-- returns alpha in [0, 1] (0 = fully transparent when dist < fadeStart, 1 = opaque when dist > fadeEnd).
function BillboardPresenter.computeFadeAlpha(dist: number, fadeStart: number, fadeEnd: number): number
	if dist < fadeStart then
		return 0.0
	elseif dist > fadeEnd then
		return 1.0
	end
	local span = fadeEnd - fadeStart
	if span <= 1e-6 then
		return 1.0
	end
	return math.clamp((dist - fadeStart) / span, 0.0, 1.0)
end

function BillboardPresenter.mount(state: State, specs: { TrackRegistry.BillboardSpec }?): ()
	BillboardPresenter.teardown(state)
	if specs == nil or #specs == 0 then
		return
	end
	local folder = Instance.new("Folder")
	folder.Name = FOLDER_NAME

	for _, spec in specs do
		if spec.imageId == "" then
			continue
		end
		local part = Instance.new("Part")
		part.Name = "Billboard_" .. spec.id
		part.Size = Vector3.new(0.2, 0.2, 0.2)
		-- S = diag(1, 1, -1): STK (+X, +Y, +Z) -> Roblox (+X, +Y, -Z)
		part.CFrame = CFrame.new(spec.pos[1] or 0, spec.pos[2] or 0, -(spec.pos[3] or 0))
		part.Anchored = true
		part.CanCollide = false
		part.CanQuery = false
		part.CanTouch = false
		part.Transparency = 1
		part.Parent = folder

		local gui = Instance.new("BillboardGui")
		gui.Name = "BillboardGui"
		gui.Size = UDim2.fromScale(math.max(0.1, spec.width), math.max(0.1, spec.height))
		gui.AlwaysOnTop = false
		gui.LightInfluence = 0
		gui.Adornee = part
		gui.Parent = part

		local img = Instance.new("ImageLabel")
		img.Name = "Image"
		img.Size = UDim2.fromScale(1, 1)
		img.BackgroundTransparency = 1
		img.Image = spec.imageId
		img.ImageTransparency = 0
		img.Parent = gui

		table.insert(state.entries, {
			part = part,
			image = img,
			fadeout = spec.fadeout == true,
			fadeStart = spec.fadeStart,
			fadeEnd = spec.fadeEnd,
		})
	end

	if #state.entries > 0 then
		folder.Parent = Workspace
		state.folder = folder
	else
		folder:Destroy()
	end
end

function BillboardPresenter.update(state: State, cameraPos: Vector3): ()
	for _, entry in state.entries do
		if entry.fadeout then
			local dist = (entry.part.Position - cameraPos).Magnitude
			local alpha = BillboardPresenter.computeFadeAlpha(dist, entry.fadeStart, entry.fadeEnd)
			entry.image.ImageTransparency = 1.0 - alpha
		end
	end
end

return BillboardPresenter
