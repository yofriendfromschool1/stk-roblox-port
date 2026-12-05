--!strict
-- src/client/items/EasterEggPresenter.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/items/item.cpp:L458-L508 (spinning pickup, ITEM_EASTER_EGG), src/modes/easter_egg_hunt.cpp (STK 1.5)
-- Draws the Easter Egg Hunt eggs from the server's ModeState (collected indices). Collection itself is server-side
-- (ModeDirector / EasterEggHunt); this only renders eggs, spins them and plays a pop when one is taken.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local EasterEggData = require(Shared.track.EasterEggData)
local EasterEggHunt = require(Shared.race.modes.EasterEggHunt)
local ItemVisuals = require("./ItemVisuals")

type EggVisual = {
	model: Model,
	subparts: { ItemVisuals.VisualSubpart },
	pos: Vector3,
	collected: boolean,
	popStartSec: number?,
}

export type Controller = {
	folder: Folder,
	eggs: { EggVisual },
	key: string,
}

-- STK ItemState::rotating() 120/40 = 3.0 rad/s (item.hpp:L415, item.cpp:L492-L504); same as every other pickup.
local SPIN_RAD_PER_SEC = 3.0
local POP_SECONDS = 0.35
local POP_SCALE = 1.7

local EasterEggPresenter = {}

function EasterEggPresenter.create(): Controller
	local existing = Workspace:FindFirstChild("LocalEasterEggs")
	if existing then
		existing:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "LocalEasterEggs"
	folder.Parent = Workspace
	return { folder = folder, eggs = {}, key = "" }
end

function EasterEggPresenter.clear(ctrl: Controller)
	for _, egg in ctrl.eggs do
		egg.model:Destroy()
	end
	table.clear(ctrl.eggs)
	ctrl.key = ""
end

local function setPose(egg: EggVisual, spin: number, scale: number, transparency: number)
	local originCf = CFrame.new(egg.pos) * CFrame.Angles(0, spin, 0)
	for _, sp in egg.subparts do
		sp.part.Size = sp.baseSize * scale
		sp.part.CFrame = originCf * CFrame.new(sp.localPos * scale) * sp.baseRot
		sp.part.Transparency = transparency
	end
end

-- `snap` is ClientModeState.get(); `cfg` the replicated session config (raceType/trackId/difficulty).
function EasterEggPresenter.sync(
	ctrl: Controller,
	snap: { [string]: any }?,
	cfg: { raceType: string, trackId: string, difficulty: string },
	nowSec: number,
	onCollected: () -> ()
)
	if cfg.raceType ~= "EASTER_EGG_HUNT" or snap == nil or snap.egg == nil then
		if #ctrl.eggs > 0 then
			EasterEggPresenter.clear(ctrl)
		end
		return
	end
	local eggState = snap.egg
	local key = string.format("%s|%s|%s|%s", cfg.trackId, cfg.difficulty, tostring(snap.seq), tostring(eggState.total))
	if key ~= ctrl.key then
		EasterEggPresenter.clear(ctrl)
		ctrl.key = key
		local sets = (EasterEggData :: any)[cfg.trackId]
		local positions = if sets ~= nil then EasterEggHunt.selectSet(sets, cfg.difficulty) else nil
		if positions ~= nil then
			for i, p in positions do
				local created = ItemVisuals.create("easter_egg", "pickup")
				if created ~= nil then
					created.model.Name = string.format("Egg_%d", i)
					created.model.Parent = ctrl.folder
					ctrl.eggs[i] = {
						model = created.model,
						subparts = created.subparts,
						pos = Vector3.new(p[1], p[2], p[3]),
						collected = false,
						popStartSec = nil,
					}
				end
			end
		end
		-- A hunt joined mid-way (or a stale snapshot) hides taken eggs without a pop.
		for _, idx in eggState.collected do
			local egg = ctrl.eggs[idx]
			if egg ~= nil then
				egg.collected = true
				egg.model.Parent = nil
			end
		end
	end
	local taken: { [number]: boolean } = {}
	for _, idx in eggState.collected do
		taken[idx] = true
	end
	local spin = (nowSec * SPIN_RAD_PER_SEC) % (2.0 * math.pi)
	for i, egg in ctrl.eggs do
		if taken[i] and not egg.collected then
			egg.collected = true
			egg.popStartSec = nowSec
			onCollected()
		end
		if egg.collected then
			local start = egg.popStartSec
			if start ~= nil then
				local t = (nowSec - start) / POP_SECONDS
				if t >= 1.0 then
					egg.popStartSec = nil
					egg.model.Parent = nil
				else
					setPose(egg, spin * 3.0, 1.0 + (POP_SCALE - 1.0) * t, t)
				end
			end
		else
			setPose(egg, spin, 1.0, 0.0)
		end
	end
end

return table.freeze(EasterEggPresenter)
