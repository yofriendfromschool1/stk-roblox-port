--!strict
-- src/shared/menu/LoadingModel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The loading screens' icon rows and rotating tip. The boot screen follows GUIEngine::renderLoading
-- (src/guiengine/engine.cpp: one icon per loaded kart and item, rows stacking upward above the tip); the race screen
-- shows one portrait per racer. Pure, so tests/LoadingScreenModel.spec.luau covers it.

export type KartInfo = { id: string, name: string, iconAssetId: string } -- digits only; "" = no thumbnail
export type CatalogKart = { id: string, name: string, iconId: string, addon: boolean? }
export type Portrait = { id: string, name: string, icon: string, isAddon: boolean }

local LoadingModel = {}

-- Seconds each tip stays up.
LoadingModel.TIP_SECONDS = 4.0

-- Driving, drift, startup boost and item tips from data/tips.xml (STK 1.5 rev 18627): tipsets general, race-powerup,
-- time-trial and soccer, without the website line (Roblox ToS) and the options-menu lines.
LoadingModel.TIPS = table.freeze({
	'You get a startup boost if you start accelerating during "Set".',
	"Skidding makes you much faster, do it whenever safe.",
	"You can't stop turning while skidding. Good kart orientation at the skid's start is paramount.",
	"The swatter can be used to remove bombs or parachutes.",
	"Braking allows to get rid of parachutes quicker.",
	"Short nitro boosts are more efficient.",
	"Only use zippers when it is safe. Long straight lines are ideal.",
	"Don't use multiple zippers quickly in row, instead, wait until the speed boost wears off.",
	"First and foremost, focus on where your kart is going.",
	"The rescue key (button) is very useful.",
	"Try to avoid crashing into the backs of other karts as this will slow you down.",
	"Be careful when close to other karts, they may attack you!",
	"Basketballs can be destroyed using precise backward shots with a bowling ball, cake, or plunger.",
	"In single-player, you can watch and challenge recorded time-trials.",
	"You can use bowling balls to push and block the ball in soccer.",
	"The help menu has lots of useful information.",
})

-- `step` 0 is the first tip shown; `offset` picks where the cycle starts.
function LoadingModel.tipAt(step: number, offset: number?): string
	local n = #LoadingModel.TIPS
	return LoadingModel.TIPS[((math.floor(step) + math.floor(offset or 0)) % n) + 1]
end

-- One portrait per racer of the match, in the order the server sent them. With no match list (no race set up yet),
-- every built-in kart followed by the catalogued add-on karts.
function LoadingModel.buildKartList(
	matchKarts: { string }?,
	catalog: { CatalogKart },
	addonKarts: { KartInfo }
): { Portrait }
	local byId: { [string]: Portrait } = {}
	for _, kart in addonKarts do
		byId[kart.id] = {
			id = kart.id,
			name = kart.name,
			icon = if kart.iconAssetId ~= "" then "rbxassetid://" .. kart.iconAssetId else "",
			isAddon = true,
		}
	end
	for _, kart in catalog do
		-- An installed add-on is in both lists: the registered entry wins, and keeps its add-on flag.
		byId[kart.id] = {
			id = kart.id,
			name = kart.name,
			icon = kart.iconId,
			isAddon = kart.addon == true or byId[kart.id] ~= nil,
		}
	end
	local out: { Portrait } = {}
	if matchKarts ~= nil and #matchKarts > 0 then
		for _, id in matchKarts do
			table.insert(out, byId[id] or { id = id, name = id, icon = "", isAddon = true })
		end
		return out
	end
	local listed: { [string]: boolean } = {}
	for _, kart in catalog do
		if not listed[kart.id] then
			listed[kart.id] = true
			table.insert(out, byId[kart.id])
		end
	end
	for _, kart in addonKarts do
		if not listed[kart.id] then
			listed[kart.id] = true
			table.insert(out, byId[kart.id])
		end
	end
	return out
end

-- How many of `count` portraits are lit at this preload fraction: the last one only when loading is done.
function LoadingModel.highlightedCount(fraction: number, count: number): number
	return math.clamp(math.floor(math.clamp(fraction, 0, 1) * count + 1e-9), 0, math.max(0, count))
end

export type Icon = { id: string, name: string, icon: string }

-- The boot screen: every kart (built-in, then catalogued add-on karts), then the item icons, as STK adds kart,
-- powerup and attachment icons while it loads them (kart_properties_manager.cpp:L220, irr_driver.cpp:L1175-L1203).
function LoadingModel.buildBootGrid(catalog: { CatalogKart }, addonKarts: { KartInfo }, items: { Icon }): { Portrait }
	local out = LoadingModel.buildKartList(nil, catalog, addonKarts)
	for _, item in items do
		table.insert(out, { id = item.id, name = item.name, icon = item.icon, isAddon = false })
	end
	return out
end

-- Boot loading plan (OpenKart-only, docs/divergences.md "VR support"). A Quest 2 standalone must never sit on a loading
-- screen waiting for ~70 add-on kart icons: in VR only the core UI textures (loading clock, powerup / attachment
-- icons) are preloaded, with a hard cap, the kart / add-on portraits stream in lazily (the Add-Ons screen loads its own
-- thumbnails when opened) and the live add-on catalog never blocks the screen.
LoadingModel.BOOT_TIMEOUT_SEC = 20
LoadingModel.VR_BOOT_TIMEOUT_SEC = 2.0

export type BootPlan = {
	timeoutSec: number,
	preloadKartIcons: boolean, -- false: only the core UI textures are fetched
	waitForCatalog: boolean, -- false: the live add-on catalog is fetched in the background, never awaited
}

function LoadingModel.bootPlan(vrEnabled: boolean): BootPlan
	if vrEnabled then
		return { timeoutSec = LoadingModel.VR_BOOT_TIMEOUT_SEC, preloadKartIcons = false, waitForCatalog = false }
	end
	return { timeoutSec = LoadingModel.BOOT_TIMEOUT_SEC, preloadKartIcons = true, waitForCatalog = true }
end

-- Item (powerup / attachment) tiles are core UI; everything else on the grid is a kart or add-on portrait.
function LoadingModel.isCoreBootIcon(id: string): boolean
	return string.sub(id, 1, 8) == "powerup_" or string.sub(id, 1, 11) == "attachment_"
end

-- Images the boot screen must fetch before it may close, in grid order, without repeats or empty strings.
function LoadingModel.bootPreloadList(grid: { Portrait }, plan: BootPlan): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, portrait in grid do
		local icon = portrait.icon
		if icon ~= "" and not seen[icon] and (plan.preloadKartIcons or LoadingModel.isCoreBootIcon(portrait.id)) then
			seen[icon] = true
			table.insert(out, icon)
		end
	end
	return out
end

export type BootLayout = { size: number, margin: number, columns: number, bottom: number }

LoadingModel.BOOT_ICON_MARGIN = 6

-- engine.cpp renderLoading: icons are a twelfth of the short screen side, shrunk until `count` fit in the rows
-- allowed below the logo. `bottom` is the y the lowest row ends at (above the tip line of height `tipHeight`).
function LoadingModel.bootLayout(count: number, width: number, height: number, tipHeight: number): BootLayout
	local margin = LoadingModel.BOOT_ICON_MARGIN
	local floor = height - tipHeight * 0.3 - tipHeight * 1.2
	local function capacity(size: number): number
		local rows = math.floor(floor / (size + margin)) - 1
		local columns = math.floor((width - margin) / (size + margin))
		return math.max(0, (rows * 4 + 9) // 10) * math.max(0, columns)
	end
	local size = math.floor(math.min(width, height) / 12)
	if capacity(size) < count then
		local low, high = margin, size
		while high - low > 1 do
			local mid = (low + high) // 2
			if capacity(mid) >= count then
				low = mid
			else
				high = mid
			end
		end
		size = low
	end
	return {
		size = size,
		margin = margin,
		columns = math.max(1, math.floor((width - margin) / (size + margin))),
		bottom = math.floor(floor),
	}
end

-- Top-left corner of the icon at `index` (1-based): left to right, then the next row above.
function LoadingModel.bootPosition(layout: BootLayout, index: number): (number, number)
	local column = (index - 1) % layout.columns
	local row = (index - 1) // layout.columns
	local step = layout.size + layout.margin
	return layout.margin + column * step, layout.bottom - (row + 1) * step
end

return table.freeze(LoadingModel)
