--!strict
-- src/shared/debug/DebugKeys.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart-only helper (no STK counterpart): Artist Debug fly / free-fly keys (FreeFlyMath.KEYS) must not depend on a
-- single Roblox input route. Roblox's default camera script binds I / O (zoom) through ContextActionService, so a key
-- event for `I` reaches InputBegan with gameProcessedEvent = true and a poll can disagree with it; K has no such
-- binding. A held key is therefore the UNION of three sources (UserInputService:IsKeyDown polling, an
-- InputBegan/InputEnded tracker that ignores gameProcessedEvent, and a high-priority ContextActionService binding),
-- cleared while a TextBox has focus and always empty when flight is not allowed (multiplayer, spectating, Artist Debug
-- off). Pure Luau: the client feeds it key names, the tests feed it the same.

local DebugKeys = {}

export type Tracker = {
	events: { [string]: boolean? }, -- InputBegan / InputEnded (gameProcessedEvent ignored)
	action: { [string]: boolean? }, -- ContextActionService binding
}

export type Source = "event" | "action"

function DebugKeys.new(): Tracker
	return { events = {}, action = {} }
end

--- Records one key transition from `source`. `gameProcessed` is accepted only to make the contract explicit: it is
--- ignored, because Roblox marks I as processed (camera zoom) even though the key is held.
function DebugKeys.record(tracker: Tracker, source: Source, keyName: string, isDown: boolean, gameProcessed: boolean?)
	local _ = gameProcessed
	local map = if source == "action" then tracker.action else tracker.events
	if isDown then
		map[keyName] = true
	else
		map[keyName] = nil
	end
end

--- Forgets every tracked key (window focus lost, flight dropped, a TextBox took focus).
function DebugKeys.clear(tracker: Tracker)
	table.clear(tracker.events)
	table.clear(tracker.action)
end

--- The held debug keys this frame. `polled` is the IsKeyDown result per key name. Returns an empty set when a TextBox
--- has focus or flight is not allowed (the multiplayer / spectator / disabled block); the tracker is cleared then so a
--- missed key-up cannot leave a key stuck down afterwards.
function DebugKeys.held(
	tracker: Tracker,
	keyNames: { string },
	polled: { [string]: boolean },
	textBoxFocused: boolean,
	mayFly: boolean
): { [string]: boolean }
	local out: { [string]: boolean } = {}
	if textBoxFocused or not mayFly then
		DebugKeys.clear(tracker)
		return out
	end
	for _, name in keyNames do
		if polled[name] == true or tracker.events[name] == true or tracker.action[name] == true then
			out[name] = true
		end
	end
	return out
end

return table.freeze(DebugKeys)
