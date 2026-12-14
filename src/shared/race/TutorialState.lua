--!strict
-- src/shared/race/TutorialState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported conceptually from STK 1.5 rev 18627: the tutorial is one kart, no opponents, on the easy difficulty
-- (src/modes/tutorial_utils.cpp:L32-L39) and its item boxes hold bowling balls (data/powerup.xml:L259-L265).
-- OpenKart runs it on Hacienda with Pidgin instead of the upstream "tutorial" track (docs/divergences.md "Tutorial").
-- Pure state machine: the client feeds it one observation per frame.

export type Point = { x: number, y: number?, z: number }

export type StepId = "DRIVE" | "DRIFT" | "ITEM" | "NITRO" | "LAP"

export type Step = { id: StepId, title: string, text: string }

export type Observation = {
	lapDistanceM: number, -- distance along the main driveline
	skidAccumulating: boolean,
	skidTier: number, -- >= 1 once the sparks show
	skidBoosting: boolean, -- the skid was just let go (SKID_SHOW_GFX_*)
	heldCount: number,
	nitroEnergy: number,
	nitroActive: boolean,
	hasAttachment: boolean, -- anchor, parachute or bomb on the kart: here it can only come from a banana
}

export type State = {
	index: number, -- into STEPS
	done: boolean,
	lapLengthM: number,
	firstCurveM: number,
	travelledM: number,
	stepStartM: number,
	lastLapDistanceM: number?,
	sawSparks: boolean,
	hadItem: boolean,
	lastHeldCount: number,
	gotNitro: boolean,
	usedNitro: boolean,
	bananaAtM: number?, -- travelledM at which the placed banana lies
	bananaCleared: boolean,
	hadAttachment: boolean,
}

export type Result = {
	advanced: boolean, -- a step was completed by this observation
	wantsBanana: boolean, -- ask the server to drop a banana BANANA_AHEAD_M ahead
}

local TutorialState = {}

TutorialState.TRACK_ID = "hacienda"
TutorialState.KART_ID = "pidgin"
TutorialState.DIFFICULTY = "novice"
TutorialState.LAPS = 20 -- never reached: the tutorial ends on its own objectives

TutorialState.BANANA_AHEAD_M = 30
TutorialState.BANANA_CLEAR_M = 6 -- past the peel by this much without hitting it
TutorialState.CURVE_ANGLE_RAD = math.rad(45)
TutorialState.CURVE_EXIT_M = 15
-- A larger jump in one frame is a rescue or a reset, not driving.
local MAX_STEP_M = 30

TutorialState.STEPS = table.freeze({
	{
		id = "DRIVE",
		title = "Steering and accelerating",
		text = "Welcome! Hold {accelerate} to drive forward, and steer through the first curve.",
	},
	{
		id = "DRIFT",
		title = "Skidding",
		text = "Hold {drift} while turning until sparks appear, then let go for a boost.",
	},
	{
		id = "ITEM",
		title = "Gift boxes and powerups",
		text = "Drive through a blue gift box, then press {fire} to use your powerup.",
	},
	{
		id = "NITRO",
		title = "Nitro and bananas",
		text = "Collect a blue nitro bottle, hold {nitro} to boost, and steer around the banana peel ahead.",
	},
	{
		id = "LAP",
		title = "Practice lap",
		text = "Great! Now drive one full lap to finish the tutorial.",
	},
} :: { Step })

-- The session the Help screen's "Start the tutorial" button asks the server for.
function TutorialState.sessionConfig(): { [string]: any }
	return {
		playMode = "SINGLEPLAYER",
		raceType = "NORMAL_RACE",
		trackId = TutorialState.TRACK_ID,
		kartId = TutorialState.KART_ID,
		difficulty = TutorialState.DIFFICULTY,
		laps = TutorialState.LAPS,
		aiCount = 0,
		reverse = false,
		tutorial = true,
	}
end

local function nearestIndex(points: { Point }, pos: Point): number
	local best, bestD = 1, math.huge
	for i, p in points do
		local dx, dy, dz = p.x - pos.x, (p.y or 0) - (pos.y or 0), p.z - pos.z
		local d = dx * dx + dy * dy + dz * dz
		if d < bestD then
			best, bestD = i, d
		end
	end
	return best
end

local function segment(points: { Point }, i: number): (Point, Point, number)
	local a = points[i]
	local b = points[(i % #points) + 1]
	local dx, dy, dz = b.x - a.x, (b.y or 0) - (a.y or 0), b.z - a.z
	return a, b, math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- How far from `startPos` the first curve has been driven through.
function TutorialState.firstCurveDistance(points: { Point }, startPos: Point): number
	local n = #points
	if n < 3 then
		return TutorialState.CURVE_EXIT_M
	end
	local start = nearestIndex(points, startPos)
	local travelled, turned = 0, 0
	local heading: number? = nil
	for step = 0, n - 1 do
		local a, b, length = segment(points, ((start - 1 + step) % n) + 1)
		if length > 1e-6 then
			local now = math.atan2(b.x - a.x, b.z - a.z)
			if heading ~= nil then
				turned += (now - heading + math.pi) % (2 * math.pi) - math.pi
			end
			heading = now
			travelled += length
			if math.abs(turned) >= TutorialState.CURVE_ANGLE_RAD then
				break
			end
		end
	end
	return travelled + TutorialState.CURVE_EXIT_M
end

-- The point `aheadM` along the closed driveline from `pos`; nil without a driveline.
function TutorialState.pointAhead(points: { Point }, pos: Point, aheadM: number): Point?
	local n = #points
	if n < 2 then
		return nil
	end
	local index = nearestIndex(points, pos)
	local left = aheadM
	for _ = 1, n * 2 do
		local a, b, length = segment(points, index)
		if length >= left and length > 1e-6 then
			local t = left / length
			return {
				x = a.x + (b.x - a.x) * t,
				y = (a.y or 0) + ((b.y or 0) - (a.y or 0)) * t,
				z = a.z + (b.z - a.z) * t,
			}
		end
		left -= length
		index = (index % n) + 1
	end
	return nil
end

function TutorialState.create(lapLengthM: number, firstCurveM: number): State
	return {
		index = 1,
		done = false,
		lapLengthM = lapLengthM,
		firstCurveM = firstCurveM,
		travelledM = 0,
		stepStartM = 0,
		lastLapDistanceM = nil,
		sawSparks = false,
		hadItem = false,
		lastHeldCount = 0,
		gotNitro = false,
		usedNitro = false,
		bananaAtM = nil,
		bananaCleared = false,
		hadAttachment = false,
	}
end

-- The open step, nil once the tutorial is finished.
function TutorialState.current(state: State): Step?
	return if state.done then nil else TutorialState.STEPS[state.index]
end

local function travel(state: State, lapDistanceM: number)
	local last = state.lastLapDistanceM
	state.lastLapDistanceM = lapDistanceM
	if last == nil then
		return
	end
	local delta = lapDistanceM - last
	if state.lapLengthM > 0 then
		delta = (delta + state.lapLengthM / 2) % state.lapLengthM - state.lapLengthM / 2
	end
	if math.abs(delta) <= MAX_STEP_M then
		state.travelledM += delta
	end
end

function TutorialState.observe(state: State, obs: Observation): Result
	local result: Result = { advanced = false, wantsBanana = false }
	travel(state, obs.lapDistanceM)
	local fired = obs.heldCount < state.lastHeldCount
	state.lastHeldCount = obs.heldCount
	local hit = obs.hasAttachment and not state.hadAttachment
	state.hadAttachment = obs.hasAttachment

	local step = TutorialState.current(state)
	if step == nil then
		return result
	end
	local complete = false
	if step.id == "DRIVE" then
		complete = state.travelledM >= state.firstCurveM
	elseif step.id == "DRIFT" then
		if obs.skidAccumulating then
			state.sawSparks = state.sawSparks or obs.skidTier >= 1
		elseif obs.skidBoosting then
			complete = state.sawSparks
		else
			state.sawSparks = false
		end
	elseif step.id == "ITEM" then
		state.hadItem = state.hadItem or obs.heldCount > 0 or fired
		complete = state.hadItem and fired
	elseif step.id == "NITRO" then
		state.gotNitro = state.gotNitro or obs.nitroEnergy > 0
		state.usedNitro = state.usedNitro or obs.nitroActive
		if not state.bananaCleared then
			if state.bananaAtM == nil then
				-- A new peel only once the kart is free of the last one.
				if not obs.hasAttachment then
					state.bananaAtM = state.travelledM + TutorialState.BANANA_AHEAD_M
					result.wantsBanana = true
				end
			elseif hit then
				state.bananaAtM = nil
			elseif state.travelledM >= state.bananaAtM + TutorialState.BANANA_CLEAR_M then
				state.bananaCleared = true
			end
		end
		complete = state.gotNitro and state.usedNitro and state.bananaCleared
	elseif step.id == "LAP" then
		complete = state.travelledM - state.stepStartM >= state.lapLengthM
	end
	if complete then
		result.advanced = true
		state.stepStartM = state.travelledM
		if state.index >= #TutorialState.STEPS then
			state.done = true
		else
			state.index += 1
		end
	end
	return result
end

return table.freeze(TutorialState)
