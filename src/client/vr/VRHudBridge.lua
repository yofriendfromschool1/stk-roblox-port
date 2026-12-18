--!strict
-- src/client/vr/VRHudBridge.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- OpenKart glue for the VR cockpit (docs/divergences.md "VR support"). The race HUD is a LocalScript, so it and the
-- cockpit meet here: in Dash mode the instruments are built into the kart (VRDash), the HUD keeps only its centre
-- messages, pause and results, and its mini-map moves onto the dashboard's map screen. As in stk-vr-1.5
-- src/vr/vr_hud.cpp:L81-L120 (compose, head up) and vr_dash.cpp:L652-L716 (drawMap).

local VRHudBridge = {}

export type HudMode = "flat" | "dash" | "floating" | "off"

export type Readout = {
	rank: number?, -- nil: this mode shows no place
	lapText: string?,
	timeText: string?,
	nitro: number, -- 0..1
	item: number, -- powerup id
	itemCount: number,
	speedMps: number,
	finished: boolean,
	skin: any,
}

local state = {
	mode = "flat" :: HudMode,
	minimapHost = nil :: Frame?,
	generation = 0, -- bumped when the HUD has to lay itself out again
	rearFire = false,
	readout = nil :: Readout?,
	readoutListeners = {} :: { (Readout) -> () },
	minimap = nil :: GuiObject?,
	minimapHome = nil :: Instance?,
}

function VRHudBridge.set(mode: HudMode, minimapHost: Frame?)
	if state.mode == mode and state.minimapHost == minimapHost then
		return
	end
	state.mode = mode
	state.minimapHost = minimapHost
	-- Moved here and now: the dashboard may be destroyed right after, and must not take the map with it.
	local map = state.minimap
	if map ~= nil then
		map.Parent = minimapHost or state.minimapHome
	end
	state.generation += 1
end

-- The HUD hands over its mini-map so the dashboard's map screen can borrow it.
function VRHudBridge.registerMinimap(map: GuiObject, home: Instance)
	state.minimap, state.minimapHome = map, home
end

function VRHudBridge.mode(): HudMode
	return state.mode
end

function VRHudBridge.minimapHost(): Frame?
	return state.minimapHost
end

function VRHudBridge.generation(): number
	return state.generation
end

function VRHudBridge.setRearFire(armed: boolean)
	state.rearFire = armed
end

function VRHudBridge.rearFire(): boolean
	return state.rearFire
end

function VRHudBridge.setReadout(readout: Readout)
	state.readout = readout
	for _, cb in state.readoutListeners do
		cb(readout)
	end
end

function VRHudBridge.onReadout(cb: (Readout) -> ()): () -> ()
	table.insert(state.readoutListeners, cb)
	return function()
		local idx = table.find(state.readoutListeners, cb)
		if idx ~= nil then
			table.remove(state.readoutListeners, idx)
		end
	end
end

function VRHudBridge.readout(): Readout?
	return state.readout
end

return VRHudBridge
