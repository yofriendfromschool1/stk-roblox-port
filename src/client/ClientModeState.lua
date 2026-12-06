--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Client mirror of the server's ModeState remote: Follow the Leader clock/eliminations, Easter Egg Hunt progress and
-- Grand Prix standings (see src/shared/race/modes/ModeDirector.lua). Read-only: the server is authoritative.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local GreyboxProtocol = require(Shared.net.GreyboxProtocol)

export type FtlState = {
	leaderId: string,
	timeLeft: number,
	running: boolean,
	aliveCount: number,
	eliminated: { string },
	over: boolean,
}

export type EggState = {
	total: number,
	found: number,
	collected: { number },
	time: number,
	running: boolean,
	complete: boolean,
	finishTime: number,
	set: string?,
	best: number?,
	newBest: boolean?,
}

export type GpRow = {
	id: string,
	name: string,
	score: number,
	delta: number,
	rank: number,
}

export type GpState = {
	cupId: string,
	cupName: string,
	raceIndex: number,
	raceCount: number,
	phase: string,
	rows: { GpRow },
	nextTrackId: string?,
	isFtl: boolean,
}

export type Snapshot = {
	raceType: string,
	sentAt: number,
	seq: number?,
	ftl: FtlState?,
	egg: EggState?,
	gp: GpState?,
	-- Battle / soccer match (ArenaSession.snapshot): kind, scores, teams, clock, flags, tires, names ...
	arena: { [string]: any }?,
}

local ClientModeState = {}

local current: Snapshot? = nil
local localEggCollected = 0
local listeners: { (snap: Snapshot?) -> () } = {}
local connected = false

local function notify()
	for _, cb in ipairs(listeners) do
		cb(current)
	end
end

function ClientModeState.get(): Snapshot?
	return current
end

function ClientModeState.clear(): ()
	current = nil
	localEggCollected = 0
	notify()
end

function ClientModeState.subscribe(cb: (snap: Snapshot?) -> ()): () -> ()
	table.insert(listeners, cb)
	cb(current)
	return function()
		local idx = table.find(listeners, cb)
		if idx then
			table.remove(listeners, idx)
		end
	end
end

function ClientModeState.isEliminated(id: string): boolean
	local snap = current
	if snap == nil or snap.ftl == nil then
		return false
	end
	return table.find(snap.ftl.eliminated, id) ~= nil
end

-- FTL countdown seconds left, extrapolated from the last server sample while the race clock runs.
function ClientModeState.ftlTimeLeft(): number?
	local snap = current
	if snap == nil or snap.ftl == nil then
		return nil
	end
	local left = snap.ftl.timeLeft
	if snap.ftl.running and not snap.ftl.over then
		left -= math.max(0, Workspace:GetServerTimeNow() - snap.sentAt)
	end
	return math.max(0, left)
end

-- Easter Egg Hunt chrono seconds, extrapolated while running.
function ClientModeState.eggElapsed(): number?
	local snap = current
	if snap == nil or snap.egg == nil then
		return nil
	end
	if snap.egg.complete then
		return snap.egg.finishTime
	end
	local t = snap.egg.time
	if snap.egg.running then
		t += math.max(0, Workspace:GetServerTimeNow() - snap.sentAt)
	end
	return t
end

function ClientModeState.init()
	if connected then
		return
	end
	connected = true
	task.spawn(function()
		local remotes = ReplicatedStorage:WaitForChild(GreyboxProtocol.REMOTES_FOLDER, 30)
		if remotes == nil then
			return
		end
		local remote = remotes:WaitForChild("ModeState", 30)
		if remote == nil or not remote:IsA("RemoteEvent") then
			return
		end
		remote.OnClientEvent:Connect(function(payload: any)
			if type(payload) ~= "table" then
				return
			end
			current = payload :: Snapshot
			notify()
		end)
	end)
end

function ClientModeState.getLocalEggCount(): number
	return localEggCollected
end

return ClientModeState
