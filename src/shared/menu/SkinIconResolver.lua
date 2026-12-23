--!strict
-- src/shared/menu/SkinIconResolver.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from src/guiengine/skin.cpp:L3129-L3163 (Skin::getThemedIcon, STK 1.5)
-- Routes powerup, menu, HUD highlight, and kart portrait icons through the active skin ("Classic" | "Cartoon").

local AddonCatalog = require("../addons/AddonCatalog")
local CatalogData = require("./CatalogData")
local ItemTuning = require("../ItemTuning")
local MenuIcons = require("./MenuIcons")
local SettingsSchema = require("../settings/SettingsSchema")

-- 9-slice art for one skin element. `slice` is { left, top, right, bottom } of the stretchable
-- centre in source pixels (SliceCenter); nil = the image is stretched whole, as upstream does.
export type Chrome = {
	image: string,
	size: { number },
	slice: { number }?,
}

export type ChromeKey =
	"button"
	| "buttonFocus"
	| "section"
	| "roundedSection"
	| "spinner"
	| "spinnerFocus"
	| "gaugeFill"
	| "progressFill"
	| "tabVert"
	| "tabVertFocus"
	| "checkbox"
	| "checkboxChecked"
	| "background"
	| "tab"
	| "tabFocus"
	| "tabDown"
	| "checkboxFocus"
	| "checkboxCheckedFocus"
	| "selectionHalo"
	| "focusHalo"
	| "squareFocus"
	| "listSelect"
	| "listHeader"
	| "progressBg"

export type MissingCartoonReport = {
	kartPortraits: { string },
	hudGauges: { string },
}

local CLASSIC_POWERUP_ICONS: { [number]: string } = {
	[ItemTuning.POWERUP_BUBBLEGUM] = "rbxassetid://101181393814939",
	[ItemTuning.POWERUP_CAKE] = "rbxassetid://79582540802688",
	[ItemTuning.POWERUP_BOWLING] = "rbxassetid://130692326246436",
	[ItemTuning.POWERUP_ZIPPER] = "rbxassetid://105041309293311",
	[ItemTuning.POWERUP_PLUNGER] = "rbxassetid://101469144956890",
	[ItemTuning.POWERUP_SWITCH] = "rbxassetid://106092822459296",
	[ItemTuning.POWERUP_SWATTER] = "rbxassetid://126762223468459",
	[ItemTuning.POWERUP_RUBBERBALL] = "rbxassetid://73902710731702",
	[ItemTuning.POWERUP_PARACHUTE] = "rbxassetid://84448883940909",
	[ItemTuning.POWERUP_ANVIL] = "rbxassetid://85031117296474",
}

-- Audited CC-BY-SA 4.0 Cartoon powerup icons (data/skins/cartoon/data/gui/icons/, data/skins/cartoon/licenses.txt:L34-L37)
local CARTOON_POWERUP_ICONS: { [number]: string } = {
	[ItemTuning.POWERUP_BUBBLEGUM] = "rbxassetid://121600662169081",
	[ItemTuning.POWERUP_CAKE] = "rbxassetid://110662253813446",
	[ItemTuning.POWERUP_BOWLING] = "rbxassetid://119324307084867",
	[ItemTuning.POWERUP_ZIPPER] = "rbxassetid://86637055373560",
	[ItemTuning.POWERUP_PLUNGER] = "rbxassetid://77613246298554",
	[ItemTuning.POWERUP_SWITCH] = "rbxassetid://116793754892643",
	[ItemTuning.POWERUP_SWATTER] = "rbxassetid://76939093867050",
	[ItemTuning.POWERUP_RUBBERBALL] = "rbxassetid://132549530959588",
	[ItemTuning.POWERUP_PARACHUTE] = "rbxassetid://99923863653466",
	[ItemTuning.POWERUP_ANVIL] = "rbxassetid://98377453830223",
}

-- Attachment badge icons (src/items/attachment_manager.cpp:L56-L63), themed per skin (L96-L106).
-- These are STK's *-attach-icon.png files, not the powerup icons; the swatter reuses swatter-icon.png.
local CLASSIC_ATTACHMENT_ICONS: { [number]: string } = {
	[ItemTuning.ATTACHMENT_PARACHUTE] = "rbxassetid://119219793225174",
	[ItemTuning.ATTACHMENT_ANVIL] = "rbxassetid://89598076680653",
	[ItemTuning.ATTACHMENT_BOMB] = "rbxassetid://131292505327308",
	[ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD] = "rbxassetid://101756567571259",
	[ItemTuning.ATTACHMENT_SWATTER] = CLASSIC_POWERUP_ICONS[ItemTuning.POWERUP_SWATTER],
}

-- data/skins/cartoon/data/gui/icons/ (assets/gui/cartoon/roblox_assets.json). Upstream's parachute,
-- anvil and shield art is byte-identical to its powerup icons, so those ids repeat.
local CARTOON_ATTACHMENT_ICONS: { [number]: string } = {
	[ItemTuning.ATTACHMENT_PARACHUTE] = "rbxassetid://99923863653466",
	[ItemTuning.ATTACHMENT_ANVIL] = "rbxassetid://98377453830223",
	[ItemTuning.ATTACHMENT_BOMB] = "rbxassetid://127808868624729",
	[ItemTuning.ATTACHMENT_BUBBLEGUM_SHIELD] = "rbxassetid://121600662169081",
	[ItemTuning.ATTACHMENT_SWATTER] = CARTOON_POWERUP_ICONS[ItemTuning.POWERUP_SWATTER],
}

-- data/gui/icons/lap_flag.png (race_gui_base.cpp:L124). "racing flag" by Alina Oleynik, CC BY 3.0.
-- The Cartoon skin ships no override, so both skins use it.
local LAP_FLAG_ICON = "rbxassetid://78513474542902"

-- Music credit note (race_gui_base.cpp:L86): data/gui/icons/notes.png (CC-BY-SA 3.0+) and the Cartoon
-- skin's data/skins/cartoon/data/gui/icons/notes.png (CC-BY-SA 4.0).
local CLASSIC_MUSIC_NOTE_ICON = "rbxassetid://87377841047563"
local CARTOON_MUSIC_NOTE_ICON = "rbxassetid://92326727486256"

-- Audited CC-BY-SA 4.0 Cartoon menu icons (data/skins/cartoon/data/gui/icons/)
local CARTOON_MENU_ICONS: { [string]: string } = {
	MenuRace = "rbxassetid://111364134416550",
	MenuRaceFocus = "rbxassetid://122617309791620",
	MenuMulti = "rbxassetid://76815172805895",
	MenuMultiFocus = "rbxassetid://85615691449700",
	MenuOnline = "rbxassetid://136381494034870",
	MenuOnlineFocus = "rbxassetid://97757548319377",
	MainOptions = "rbxassetid://82149468088722",
	MainAbout = "rbxassetid://134458060342526",
	MainQuit = "rbxassetid://76857417887368",
	MainRace = "rbxassetid://90542484572159",
	MainHelp = "rbxassetid://124195306558363",
	Restart = "rbxassetid://97784309370799",
	OptionsVideo = "rbxassetid://110772880775759",
	OptionsAudio = "rbxassetid://113816242397725",
	OptionsUi = "rbxassetid://125146732135185",
	OptionsInput = "rbxassetid://117571835967912",
	Back = "rbxassetid://89971227532159",
	DifficultyEasy = "rbxassetid://108749385276865",
	DifficultyMedium = "rbxassetid://117871506943299",
	DifficultyHard = "rbxassetid://79726787100026",
	DifficultyBest = "rbxassetid://84138586238863",
	ModeNormal = "rbxassetid://84158196020544",
	ModeTimeTrial = "rbxassetid://105843026187192",
	ModeFTL = "rbxassetid://128442425254437",
	ModeEaster = "rbxassetid://112940868570601",
	ModeGP = "rbxassetid://127281196671657",
	ModeSoccer = "rbxassetid://107692331116063",
	Mode3Strikes = "rbxassetid://104687601097776",
	ModeWeapons = "rbxassetid://127040549476113",
	GreenCheck = "rbxassetid://82467681825570",
	StatMass = "rbxassetid://114568132043160",
	StatSpeed = "rbxassetid://86223127635551",
	StatAccel = "rbxassetid://108762846649734",
	StatNitro = "rbxassetid://114833176408350",
	RandomKart = "rbxassetid://127924971247771",
	SoccerBallRed = "rbxassetid://100446128055211",
	SoccerBallBlue = "rbxassetid://82710297581565",
	FlagRed = "rbxassetid://128102432226866",
	FlagBlue = "rbxassetid://117149491237439",
	TrackRandom = "rbxassetid://83302759376157",
	GpNew = "rbxassetid://131415376353632",
	Player = "rbxassetid://78762373924042",
	OnlineProfile = "rbxassetid://133493253576357",
	OnlineProfileFocus = "rbxassetid://138109993972261",
}

local CLASSIC_MENU_ICONS: { [string]: string } = {
	MenuRace = MenuIcons.MenuRace,
	MenuRaceFocus = MenuIcons.MenuRaceFocus,
	MenuMulti = MenuIcons.MenuMulti,
	MenuMultiFocus = MenuIcons.MenuMultiFocus,
	MenuOnline = MenuIcons.MenuOnline,
	MenuOnlineFocus = MenuIcons.MenuOnlineFocus,
	MainOptions = MenuIcons.MainOptions,
	MainAbout = MenuIcons.MainAbout,
	MainQuit = MenuIcons.MainQuit,
	MainRace = MenuIcons.MainRace,
	MainHelp = MenuIcons.MainHelp,
	Restart = MenuIcons.Restart,
	OptionsVideo = MenuIcons.OptionsVideo,
	OptionsAudio = MenuIcons.OptionsAudio,
	OptionsUi = MenuIcons.OptionsUi,
	OptionsInput = MenuIcons.OptionsInput,
	Back = MenuIcons.Back,
	DifficultyEasy = MenuIcons.DifficultyEasy,
	DifficultyMedium = MenuIcons.DifficultyMedium,
	DifficultyHard = MenuIcons.DifficultyHard,
	DifficultyBest = MenuIcons.DifficultyBest,
	ModeNormal = MenuIcons.ModeNormal,
	ModeTimeTrial = MenuIcons.ModeTimeTrial,
	ModeFTL = MenuIcons.ModeFTL,
	ModeEaster = MenuIcons.ModeEaster,
	ModeGP = MenuIcons.ModeGP,
	CupBronze = MenuIcons.CupBronze,
	CupSilver = MenuIcons.CupSilver,
	CupGold = MenuIcons.CupGold,
	CupPlatinum = MenuIcons.CupPlatinum,
	ModeSoccer = MenuIcons.ModeSoccer,
	Mode3Strikes = MenuIcons.Mode3Strikes,
	ModeWeapons = MenuIcons.ModeWeapons,
	GreenCheck = MenuIcons.GreenCheck,
	FindServer = MenuIcons.FindServer,
	CreateServer = MenuIcons.CreateServer,
	Crown = MenuIcons.Crown,
	RedX = MenuIcons.RedX,
	Lock = MenuIcons.Lock,
	Hourglass = MenuIcons.Hourglass,
	SoccerBallRed = MenuIcons.SoccerBallRed,
	SoccerBallBlue = MenuIcons.SoccerBallBlue,
	FlagRed = MenuIcons.FlagRed,
	FlagBlue = MenuIcons.FlagBlue,
	TrackRandom = MenuIcons.TrackRandom,
	GpNew = MenuIcons.GpNew,
	Player = MenuIcons.Player,
	News = MenuIcons.News,
	NewsHeadline = MenuIcons.NewsHeadline,
	OnlineProfile = MenuIcons.OnlineProfile,
	OnlineProfileFocus = MenuIcons.OnlineProfileFocus,
	StatMass = MenuIcons.StatMass,
	StatSpeed = MenuIcons.StatSpeed,
	StatAccel = MenuIcons.StatAccel,
	StatNitro = MenuIcons.StatNitro,
	RandomKart = MenuIcons.RandomKart,
	Addons = MenuIcons.Addons,
	MenuAddons = MenuIcons.MenuAddons,
	MenuAddonsFocus = MenuIcons.MenuAddonsFocus,
	ModeLapTrial = MenuIcons.ModeLapTrial,
	Achievements = MenuIcons.Achievements,
	Tutorial = MenuIcons.Tutorial,
	GiftBox = MenuIcons.GiftBox,
	Banana = MenuIcons.Banana,
	BombIcon = MenuIcons.BombIcon,
	ModeGhost = MenuIcons.ModeGhost,
	OptionsGeneral = MenuIcons.OptionsGeneral,
	Slipstream = MenuIcons.Slipstream,
	Networking = MenuIcons.Networking,
	SkidDrift = MenuIcons.SkidDrift,
}

local HUD_HIGHLIGHT_CLASSIC = "rbxassetid://128866264800446" -- karts/tux/icons-frame.png
local HUD_HIGHLIGHT_CARTOON = "rbxassetid://73586125092974" -- data/skins/cartoon/bubble.png

local function chrome(image: string, width: number, height: number, slice: { number }?): Chrome
	return table.freeze({
		image = image,
		size = table.freeze({ width, height }),
		slice = if slice then table.freeze(slice) else nil,
	}) :: Chrome
end

-- data/skins/classic/stkskin.xml:L38-L48, L83-L96, L122-L184, L216-L228. The button centre keeps
-- the wider OpenKart inset so the glass corners stay round at Roblox's 1:1 slice scale.
local CLASSIC_CHROME: { [string]: Chrome } = {
	button = chrome(MenuIcons.SkinGlassButton, 256, 89, { 40, 12, 216, 77 }),
	buttonFocus = chrome(MenuIcons.SkinGlassButtonFocused, 256, 89, { 40, 12, 216, 77 }),
	section = chrome(MenuIcons.SkinGlassSection, 64, 63, { 15, 15, 49, 48 }),
	roundedSection = chrome(MenuIcons.SkinGlassRSection, 128, 128, { 15, 15, 113, 113 }),
	spinner = chrome(MenuIcons.SkinGlassSpinner, 256, 128, nil),
	spinnerFocus = chrome(MenuIcons.SkinGlassSpinnerFocus, 256, 128, nil),
	gaugeFill = chrome(MenuIcons.SkinGlassGaugeFill, 64, 64, nil),
	progressFill = chrome(MenuIcons.SkinGlassGaugeFill, 64, 64, { 10, 10, 54, 54 }),
	tabVert = chrome(MenuIcons.SkinGlassTabVert, 256, 64, { 45, 28, 211, 36 }),
	tabVertFocus = chrome(MenuIcons.SkinGlassTabVertFocus, 256, 64, { 45, 28, 211, 36 }),
	checkbox = chrome(MenuIcons.SkinGlassCheckbox, 64, 64, nil),
	checkboxChecked = chrome(MenuIcons.SkinGlassCheckboxChecked, 64, 64, nil),
	background = chrome(MenuIcons.SkinBackground, 1920, 1080, nil),
	-- stkskin.xml:L69-L83 tabs, L104-L122 halos, L173-L176 checkbox focus, L190 list item, L212 list header, L65 progress
	tab = chrome("rbxassetid://119094815888612", 256, 64, { 11, 6, 245, 54 }),
	tabFocus = chrome("rbxassetid://76264615076866", 256, 64, { 11, 6, 245, 54 }),
	tabDown = chrome("rbxassetid://134243924532718", 256, 64, { 11, 6, 245, 54 }),
	checkboxFocus = chrome("rbxassetid://133803900474511", 64, 64, nil),
	checkboxCheckedFocus = chrome("rbxassetid://90400721810809", 64, 64, nil),
	selectionHalo = chrome("rbxassetid://104948323889248", 256, 256, nil),
	focusHalo = chrome(MenuIcons.SkinGlassIconFocusHalo, 256, 256, nil),
	squareFocus = chrome("rbxassetid://78854612092765", 64, 32, { 6, 6, 58, 26 }),
	listSelect = chrome("rbxassetid://123155949179835", 32, 64, nil),
	listHeader = chrome("rbxassetid://114712381506630", 32, 64, nil),
	progressBg = chrome("rbxassetid://116961245097961", 64, 32, { 31, 15, 33, 17 }),
}

-- data/skins/classic-ruby/stkskin.xml: the classic layout in Ruby's own pink art (the shared pieces are the same files).
local RUBY_CHROME: { [string]: Chrome } = table.clone(CLASSIC_CHROME)
RUBY_CHROME.button = chrome("rbxassetid://134566802678386", 256, 89, { 40, 12, 216, 77 })
RUBY_CHROME.buttonFocus = chrome("rbxassetid://95009078228764", 256, 89, { 40, 12, 216, 77 })
RUBY_CHROME.spinnerFocus = chrome("rbxassetid://111550058332278", 256, 128, nil)
RUBY_CHROME.gaugeFill = chrome("rbxassetid://93487259790033", 64, 64, nil)
RUBY_CHROME.progressFill = chrome("rbxassetid://93487259790033", 64, 64, { 10, 10, 54, 54 })
RUBY_CHROME.tabVert = chrome("rbxassetid://75131132157817", 256, 64, { 45, 28, 211, 36 })
RUBY_CHROME.tabVertFocus = chrome("rbxassetid://81777363768301", 256, 64, { 45, 28, 211, 36 })
RUBY_CHROME.checkbox = chrome("rbxassetid://112080740707289", 64, 64, nil)
RUBY_CHROME.checkboxChecked = chrome("rbxassetid://138028205746486", 64, 64, nil)
RUBY_CHROME.checkboxFocus = chrome("rbxassetid://110740253785765", 64, 64, nil)
RUBY_CHROME.checkboxCheckedFocus = chrome("rbxassetid://121441623723666", 64, 64, nil)
RUBY_CHROME.tab = chrome("rbxassetid://82013554650885", 256, 64, { 11, 6, 245, 54 })
RUBY_CHROME.tabFocus = chrome("rbxassetid://73470344972693", 256, 64, { 11, 6, 245, 54 })
RUBY_CHROME.tabDown = chrome("rbxassetid://119746947202505", 256, 64, { 11, 6, 245, 54 })
RUBY_CHROME.selectionHalo = chrome("rbxassetid://103651692344989", 256, 256, nil)
RUBY_CHROME.focusHalo = chrome("rbxassetid://124997939303661", 256, 256, nil)
RUBY_CHROME.squareFocus = chrome("rbxassetid://125942492415455", 64, 32, { 6, 6, 58, 26 })
RUBY_CHROME.listSelect = chrome("rbxassetid://115669741121479", 32, 64, nil)

-- data/skins/cartoon/stkskin.xml:L17, L37-L50, L66-L68, L87-L100, L126-L184, L217-L232
-- (uploaded ids: assets/gui/cartoon/roblox_assets.json "skin")
local CARTOON_CHROME: { [string]: Chrome } = {
	button = chrome("rbxassetid://96734492229780", 448, 113, { 40, 12, 408, 101 }),
	buttonFocus = chrome("rbxassetid://85568608422662", 448, 113, { 40, 12, 408, 101 }),
	section = chrome("rbxassetid://123586417205234", 64, 64, { 15, 15, 49, 49 }),
	roundedSection = chrome("rbxassetid://105837909908859", 64, 64, { 15, 15, 49, 49 }),
	spinner = chrome("rbxassetid://139284309842001", 256, 128, nil),
	spinnerFocus = chrome("rbxassetid://137261596571547", 256, 128, nil),
	gaugeFill = chrome("rbxassetid://91756540619983", 64, 64, nil),
	progressFill = chrome("rbxassetid://104581828745169", 64, 64, { 7, 7, 57, 57 }),
	tabVert = chrome("rbxassetid://112879414126479", 512, 128, { 45, 28, 467, 100 }),
	tabVertFocus = chrome("rbxassetid://137782932619537", 512, 128, { 45, 28, 467, 100 }),
	checkbox = chrome("rbxassetid://81584785758371", 64, 64, nil),
	checkboxChecked = chrome("rbxassetid://122421623559117", 64, 64, nil),
	background = chrome("rbxassetid://105681632866071", 1920, 1080, nil),
	tab = chrome("rbxassetid://126190972797388", 512, 128, { 22, 12, 490, 108 }),
	tabFocus = chrome("rbxassetid://80893184528303", 512, 128, { 22, 12, 490, 108 }),
	tabDown = chrome("rbxassetid://80893184528303", 512, 128, { 22, 12, 490, 108 }),
	checkboxFocus = chrome("rbxassetid://81584785758371", 64, 64, nil),
	checkboxCheckedFocus = chrome("rbxassetid://122421623559117", 64, 64, nil),
	selectionHalo = chrome("rbxassetid://73586125092974", 256, 256, nil),
	focusHalo = CLASSIC_CHROME.focusHalo,
	squareFocus = CLASSIC_CHROME.squareFocus,
	listSelect = chrome("rbxassetid://80394813466851", 32, 64, nil),
	listHeader = CLASSIC_CHROME.listHeader,
	progressBg = CLASSIC_CHROME.progressBg,
}

local KART_ICON_BY_ID: { [string]: string } = {}
local MISSING_CARTOON_KART_PORTRAITS: { string } = {}
for _, kEntry in ipairs(CatalogData.karts) do
	KART_ICON_BY_ID[kEntry.id] = kEntry.iconId
	table.insert(MISSING_CARTOON_KART_PORTRAITS, kEntry.id)
end

-- Add-on kart thumbnails by id, from the catalog: another player's add-on kart shows its icon even when this client has
-- not installed it (AddonRegistry drops such karts from CatalogData on its next sync).
local CATALOG_KART_ICONS: { [string]: string } = {}

local MISSING_CARTOON_GAUGES: { string } = {
	"speedback.png",
	"speedfore.png",
	"gauge_empty.png",
	"gauge_full.png",
	"gauge_full_bright.png",
}

local SkinIconResolver = {}

SkinIconResolver.CHROME_KEYS = table.freeze({
	"button",
	"buttonFocus",
	"section",
	"roundedSection",
	"spinner",
	"spinnerFocus",
	"gaugeFill",
	"progressFill",
	"tabVert",
	"tabVertFocus",
	"checkbox",
	"checkboxChecked",
	"background",
} :: { ChromeKey })

function SkinIconResolver.getChrome(
	skin: SettingsSchema.SkinName?,
	key: ChromeKey,
	variant: SettingsSchema.SkinVariantName?
): Chrome
	local set = if skin == "Cartoon" then CARTOON_CHROME elseif variant == "Ruby" then RUBY_CHROME else CLASSIC_CHROME
	return set[key]
end

function SkinIconResolver.getPowerupIcon(powerupId: number, skin: SettingsSchema.SkinName?): string
	if skin == "Cartoon" then
		return CARTOON_POWERUP_ICONS[powerupId] or ""
	end
	return CLASSIC_POWERUP_ICONS[powerupId] or ""
end

-- AttachmentManager::getIcon (attachment_manager.hpp:L51). "" for ATTACHMENT_NONE or unknown ids.
function SkinIconResolver.getAttachmentIcon(attachmentType: number, skin: SettingsSchema.SkinName?): string
	if skin == "Cartoon" then
		return CARTOON_ATTACHMENT_ICONS[attachmentType] or ""
	end
	return CLASSIC_ATTACHMENT_ICONS[attachmentType] or ""
end

function SkinIconResolver.getLapFlagIcon(_skin: SettingsSchema.SkinName?): string
	return LAP_FLAG_ICON
end

function SkinIconResolver.getMusicNoteIcon(skin: SettingsSchema.SkinName?): string
	return if skin == "Cartoon" then CARTOON_MUSIC_NOTE_ICON else CLASSIC_MUSIC_NOTE_ICON
end

function SkinIconResolver.getMenuIcon(key: string, skin: SettingsSchema.SkinName?): string
	if skin == "Cartoon" then
		return CARTOON_MENU_ICONS[key] or CLASSIC_MENU_ICONS[key] or ""
	end
	return CLASSIC_MENU_ICONS[key] or ""
end

function SkinIconResolver.rememberAddonKartIcons(entries: { AddonCatalog.AddonEntry })
	for _, entry in entries do
		if entry.type == "kart" and entry.iconAssetId ~= "" then
			CATALOG_KART_ICONS[entry.id] = "rbxassetid://" .. entry.iconAssetId
		end
	end
end

-- Per STK 1.5 kart_properties.cpp:L321, L342 + data/skins/cartoon/data/:
-- STK 1.5 Cartoon skin ships no data/karts/ portrait overrides, so getThemedIcon falls back to canonical kart icons.
function SkinIconResolver.getKartIcon(kartId: string?, _skin: SettingsSchema.SkinName?): string
	if kartId ~= nil and KART_ICON_BY_ID[kartId] ~= nil then
		return KART_ICON_BY_ID[kartId]
	end
	if kartId ~= nil then
		-- Add-on karts join CatalogData.karts after this module loaded (AddonRegistry.registerKart): use the thumbnail
		-- the add-on published (`iconAssetId`), and only fall back to Tux while it has none.
		for _, kart in ipairs(CatalogData.karts) do
			if kart.id == kartId and kart.iconId ~= "" then
				return kart.iconId
			end
		end
		if CATALOG_KART_ICONS[kartId] ~= nil then
			return CATALOG_KART_ICONS[kartId]
		end
	end
	return KART_ICON_BY_ID["tux"] or MenuIcons.TuxIcon
end

function SkinIconResolver.getHudHighlightAsset(skin: SettingsSchema.SkinName?): string
	if skin == "Cartoon" then
		return HUD_HIGHLIGHT_CARTOON
	end
	return HUD_HIGHLIGHT_CLASSIC
end

function SkinIconResolver.getMissingCartoonReport(): MissingCartoonReport
	return {
		kartPortraits = table.clone(MISSING_CARTOON_KART_PORTRAITS),
		hudGauges = table.clone(MISSING_CARTOON_GAUGES),
	}
end

return table.freeze(SkinIconResolver)
