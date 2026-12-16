--!strict
-- src/shared/vr/VRHornPad.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only (docs/divergences.md "Kart horn button"). The horn pad at the hub of the VR steering wheel: a hand that
-- enters it, while not holding the rim, taps the horn. A hand has to leave the pad before it can tap again, and taps
-- are at least HORN_PAD_COOLDOWN_SECONDS apart, so a hand resting by the wheel never repeats the sound.

local VRTuning = require("./VRTuning")
local VRWheel = require("./VRWheel")

local VRHornPad = {}

export type Hand = {
	pos: VRWheel.Vec3,
	tracked: boolean,
	grabbing: boolean, -- this hand is holding the rim (VRWheel.State.grabs)
}

export type State = {
	inside: { [string]: boolean }, -- keyed "left" / "right"
	readyAt: number,
}

function VRHornPad.new(): State
	return { inside = {}, readyAt = 0 }
end

function VRHornPad.reset(state: State)
	table.clear(state.inside)
	state.readyAt = 0
end

-- Returns whether the left / right hand tapped the pad on this sample. An untracked hand keeps its last state, so a
-- tracking dropout on the hub is not a second tap.
function VRHornPad.step(state: State, frame: VRWheel.Frame, hands: { [string]: Hand? }, now: number): (boolean, boolean)
	local tapped: { [string]: boolean } = {}
	for _, side in { "left", "right" } do
		local hand = hands[side]
		if hand ~= nil and hand.tracked then
			local wasInside = state.inside[side] == true
			local margin = if wasInside then VRTuning.HORN_PAD_EXIT_MARGIN else 0
			local inside = VRWheel.inHub(frame, hand.pos, margin)
			state.inside[side] = inside
			tapped[side] = inside and not wasInside and not hand.grabbing
		end
	end
	if not (tapped.left or tapped.right) or now < state.readyAt then
		return false, false
	end
	state.readyAt = now + VRTuning.HORN_PAD_COOLDOWN_SECONDS
	return tapped.left == true, tapped.right == true
end

return VRHornPad
