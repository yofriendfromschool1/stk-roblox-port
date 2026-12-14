--!strict
-- src/shared/menu/LoadingModel.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- The loading screen's kart showcase and rotating tip (src/states_screens/loading_screen: STK shows one icon per
-- loaded resource; OpenKart shows one per racer). Pure, so tests/LoadingScreenModel.spec.luau covers it.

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

return table.freeze(LoadingModel)
