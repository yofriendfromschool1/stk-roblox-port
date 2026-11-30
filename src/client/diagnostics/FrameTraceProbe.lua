--!strict
-- src/client/diagnostics/FrameTraceProbe.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Studio-only capture of render frames and fixed ticks for judder diagnosis.
-- Set Workspace attribute "OpenKartFrameTrace" = true on the client to start; the capture ends when
-- the buffer fills or the attribute is cleared. Results are written to the Workspace attribute
-- "OpenKartFrameTraceSummary" (JSON). The raw capture is split into numbered StringValues under
-- Workspace.OpenKartFrameTraceDump (concatenate in numeric order, then JSON decode).

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local FrameTrace = require(Shared.camera.FrameTrace)

local REQUEST_ATTRIBUTE = "OpenKartFrameTrace"
local SUMMARY_ATTRIBUTE = "OpenKartFrameTraceSummary"
local DUMP_NAME = "OpenKartFrameTraceDump"
local MAX_FRAMES = 4000
local MAX_TICKS = 2400
local MIN_SPEED_STUDS_PER_SEC = 5.0
local CHUNK_CHARS = 190000 -- StringValue.Value is capped below 200000 characters

local IS_STUDIO = RunService:IsStudio()

local FrameTraceProbe = {}

local recorder: FrameTrace.Recorder? = nil

local function finish(done: FrameTrace.Recorder)
	local summary = HttpService:JSONEncode(FrameTrace.summarize(done, MIN_SPEED_STUDS_PER_SEC))
	Workspace:SetAttribute(SUMMARY_ATTRIBUTE, summary)
	print("[OpenKart][FrameTrace] " .. summary)
	local previous = Workspace:FindFirstChild(DUMP_NAME)
	if previous ~= nil then
		previous:Destroy()
	end
	local dump = Instance.new("Folder")
	dump.Name = DUMP_NAME
	local raw = HttpService:JSONEncode({ frames = done.frames, ticks = done.ticks })
	for index = 1, math.ceil(#raw / CHUNK_CHARS) do
		local chunk = Instance.new("StringValue")
		chunk.Name = tostring(index)
		chunk.Value = string.sub(raw, (index - 1) * CHUNK_CHARS + 1, index * CHUNK_CHARS)
		chunk.Parent = dump
	end
	dump.Parent = Workspace
end

-- Call once at the start of every render frame. Returns true while this frame should be recorded.
function FrameTraceProbe.beginFrame(): boolean
	if not IS_STUDIO then
		return false
	end
	local requested = Workspace:GetAttribute(REQUEST_ATTRIBUTE) == true
	local active = recorder
	if active ~= nil and (not requested or FrameTrace.isFull(active)) then
		recorder = nil
		Workspace:SetAttribute(REQUEST_ATTRIBUTE, false)
		finish(active)
		return false
	end
	if requested and active == nil then
		recorder = FrameTrace.new(MAX_FRAMES, MAX_TICKS)
		Workspace:SetAttribute(SUMMARY_ATTRIBUTE, nil)
	end
	return recorder ~= nil
end

function FrameTraceProbe.pushTick(sample: FrameTrace.TickSample)
	if recorder ~= nil then
		FrameTrace.pushTick(recorder, sample)
	end
end

function FrameTraceProbe.pushFrame(sample: FrameTrace.FrameSample)
	if recorder ~= nil then
		FrameTrace.pushFrame(recorder, sample)
	end
end

return table.freeze(FrameTraceProbe)
