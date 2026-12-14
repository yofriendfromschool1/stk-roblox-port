--!strict
-- src/shared/race/TutorialState.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from STK 1.5 rev 18627: the tutorial is one kart on the internal "tutorial" track at the easy difficulty
-- (src/modes/tutorial_utils.cpp:L32-L39), its item boxes hold bowling balls (data/powerup.xml:L259-L265) and the
-- instructions are the track's own action triggers (stk-assets/tracks/tutorial/scene.xml) running
-- stk-assets/tracks/tutorial/scripting.as. Pure: the client feeds it the local kart's position every frame.

local CheckTrigger = require("./CheckTrigger")

export type MessageKind = "info" | "error" | "done"

-- What the player steers with; scripting.as words each message for it.
export type Controls = "keys" | "wheel" | "tilt" | "gyro"

export type Message = {
	kind: MessageKind,
	keys: string,
	touch: string?, -- nil: the same words on a touch screen
	wheel: string?,
	tilt: string?,
	gyro: string?,
}

export type State = {
	world: CheckTrigger.World,
	current: string?, -- MESSAGES key; nil = no banner
	finished: boolean, -- past the finish gate
}

export type Result = {
	changed: boolean, -- `current` differs from before
	exit: boolean, -- the exit trigger fired: leave the race (Track::exitRace)
}

local TutorialState = {}

TutorialState.TRACK_ID = "tutorial"
TutorialState.KART_ID = "pidgin"
TutorialState.DIFFICULTY = "novice"
TutorialState.LAPS = 20 -- never reached: the exit trigger ends the tutorial before the lap line

-- How long "Good luck!" stays up after the exit trigger has left the race.
TutorialState.FAREWELL_SEC = 5

-- Shown until "Go!" (data/gui/screens/help/help1.stkgui:L83); the script itself has no start boost line.
TutorialState.START_BOOST =
	"You can get a startup boost by pressing the accelerate button at 'Set!', before the race's start."

-- scripting.as, verbatim; <%s> became {action}. The mirror icon has no swipe gesture here (divergences.md).
local MESSAGES: { [string]: Message } = {
	onStart = {
		kind = "info",
		keys = "Accelerate with <{accelerate}>, and steer with <{steerLeft}> and <{steerRight}>.",
		wheel = "Accelerate by touching the upper part of the wheel, and steer by moving left or right.",
		tilt = "Accelerate by moving the accelerator upwards, and steer by tilting your device.",
		gyro = "Accelerate by moving the accelerator upwards, and steer by rotating your device.",
	},
	tutorial_bananas = { kind = "error", keys = "Avoid bananas!" },
	tutorial_giftboxes = {
		kind = "info",
		keys = "Collect gift boxes, and fire the weapon with <{fire}> to blow away these boxes!",
		touch = "Collect gift boxes, and fire by pressing the bowling icon to blow away these boxes!",
	},
	tutorial_backgiftboxes = {
		kind = "info",
		keys = "Press <{lookBack}> to look behind.\nFire the weapon with <{fire}> while pressing <{lookBack}> to fire behind!",
		touch = "Press the mirror icon to look behind.\nFire the weapon behind by holding the mirror icon and then pressing the bowling icon!",
	},
	tutorial_nitro_use = {
		kind = "info",
		keys = "Use the nitro you collected by pressing <{nitro}>!",
		touch = "Use the nitro you collected by pressing the nitro icon",
	},
	tutorial_nitro_collect = { kind = "info", keys = "Collect nitro bottles (we will use them after the curve)." },
	tutorial_rescue = {
		kind = "error",
		keys = "Oops! When you're in trouble, press <{rescue}> to be rescued.",
		touch = "Oops! When you're in trouble, press the bird icon to be rescued.",
	},
	tutorial_skidding = {
		kind = "info",
		keys = "Accelerate and press the <{drift}> key while turning to skid.\nSkidding for a short while can help you turn faster to take sharp turns.",
		touch = "Accelerate and press the skid icon while turning to skid.\nSkidding for a short while can help you turn faster to take sharp turns.",
	},
	tutorial_skidding2 = {
		kind = "info",
		keys = "Note that if you manage to skid for several seconds, you will receive a bonus speedup as a reward!",
	},
	tutorial_endmessage = { kind = "done", keys = "You are now ready to race. Good luck!" },
}
TutorialState.MESSAGES = table.freeze(MESSAGES)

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

-- `triggers` is the track's actionTriggers list.
function TutorialState.create(triggers: { CheckTrigger.TriggerSpec }): State
	return { world = CheckTrigger.create(triggers), current = "onStart", finished = false }
end

-- One frame: the kart moved from `prevPos` to `pos` (STK metres) at race tick `tick`.
function TutorialState.observe(
	state: State,
	prevPos: { x: number, y: number, z: number },
	pos: { x: number, y: number, z: number },
	tick: number
): Result
	local before = state.current
	local result: Result = { changed = false, exit = false }
	for _, event in CheckTrigger.stepKart(state.world, "tutorial", prevPos, pos, math.max(0, tick)) do
		if event.action == "tutorial_discard" then
			state.current = nil
		elseif event.action == "tutorial_exit" then
			result.exit = true
		elseif TutorialState.MESSAGES[event.action] ~= nil then
			state.current = event.action
			if event.action == "tutorial_endmessage" then
				state.finished = true
			end
		end
	end
	result.changed = state.current ~= before
	return result
end

-- The banner's words for one message. `keys` names the bound key of each {action}.
function TutorialState.text(id: string, controls: Controls, keys: { [string]: string }): string
	local message = TutorialState.MESSAGES[id]
	if message == nil then
		return ""
	end
	local template = message.keys
	if controls ~= "keys" then
		template = message.touch or message.keys
		local own = if controls == "wheel"
			then message.wheel
			elseif controls == "tilt" then message.tilt
			else message.gyro
		template = own or template
	end
	return (string.gsub(template, "{(%a+)}", keys))
end

return table.freeze(TutorialState)
