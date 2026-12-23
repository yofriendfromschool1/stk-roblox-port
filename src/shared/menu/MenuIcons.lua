--!strict
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Ported from data/gui/screens/main_menu.stkgui, race_setup.stkgui, and options/*.stkgui (STK 1.5).

local MenuIcons = {
	MenuRace = "rbxassetid://128822035972659",
	MenuRaceFocus = "rbxassetid://86289472156967",
	MenuMulti = "rbxassetid://71115678740296",
	MenuMultiFocus = "rbxassetid://114872165443732",
	MenuOnline = "rbxassetid://130007552690178",
	MenuOnlineFocus = "rbxassetid://76205869725132",
	MainOptions = "rbxassetid://90455345827377",
	MainAbout = "rbxassetid://120560886618909",
	MainQuit = "rbxassetid://70537566749193",
	MainRace = "rbxassetid://128991839858816",
	MainHelp = "rbxassetid://134344956405994",
	Restart = "rbxassetid://104418238410948",
	OptionsVideo = "rbxassetid://116198066611940",
	OptionsAudio = "rbxassetid://82651475883470",
	OptionsUi = "rbxassetid://95794656677552",
	OptionsInput = "rbxassetid://138743238575769",
	Back = "rbxassetid://106274513479988",
	DifficultyEasy = "rbxassetid://124312037963754",
	DifficultyMedium = "rbxassetid://107338938584696",
	DifficultyHard = "rbxassetid://122745299381821",
	DifficultyBest = "rbxassetid://84428181383979",
	ModeNormal = "rbxassetid://78129347904500",
	ModeTimeTrial = "rbxassetid://122583436777351",
	-- data/gui/icons/{mode_ftl,mode_easter,cup_gold}.png (Grand Prix has no mode icon upstream; the cup is its emblem)
	ModeFTL = "rbxassetid://70671060539265",
	ModeEaster = "rbxassetid://119291893306826",
	ModeGP = "rbxassetid://104235313237827",
	-- Achievement / cup tiers (data/gui/icons/cup_*.png); CupGold is the same art as ModeGP
	CupBronze = "rbxassetid://71417335208956",
	CupSilver = "rbxassetid://122053665194805",
	CupGold = "rbxassetid://104235313237827",
	CupPlatinum = "rbxassetid://125878415557938",
	-- Arena modes (race_manager.hpp:L174-L178): soccer, 3 strikes, and mode_weapons for both Free For All and CTF
	ModeSoccer = "rbxassetid://100660771420299",
	Mode3Strikes = "rbxassetid://125720336519084",
	ModeWeapons = "rbxassetid://133969761112915",
	-- Minimap soccer ball (race_gui.cpp:L105, data/gui/icons/soccer_ball_normal.png)
	SoccerBall = "rbxassetid://76420960721174",
	GreenCheck = "rbxassetid://89540791355659",
	-- Online networking screens (data/gui/icons/{online/menu_find_server,online/menu_create_server,crown,red_x,gui_lock,hourglass}.png)
	FindServer = "rbxassetid://97424624463404",
	CreateServer = "rbxassetid://115556894113418",
	Crown = "rbxassetid://132601350346112",
	RedX = "rbxassetid://87017765992738",
	Lock = "rbxassetid://116088193330469",
	Hourglass = "rbxassetid://71480417715865",
	-- Results screen team icons, track-screen random tiles, profile and news
	-- (data/gui/icons/{soccer_ball_red,soccer_ball_blue,red_flag,blue_flag,track_random,gp_new,player,news,
	-- news_headline,online/menu_online_player,online/menu_online_player_focus}.png)
	SoccerBallRed = "rbxassetid://109143215253050",
	SoccerBallBlue = "rbxassetid://93823478285515",
	FlagRed = "rbxassetid://92856819679541",
	FlagBlue = "rbxassetid://111870325233401",
	TrackRandom = "rbxassetid://118509190694160",
	GpNew = "rbxassetid://134344744139448",
	Player = "rbxassetid://137743854498736",
	News = "rbxassetid://106090654239637",
	NewsHeadline = "rbxassetid://90382082253937",
	OnlineProfile = "rbxassetid://79552496774598",
	OnlineProfileFocus = "rbxassetid://95181018960962",
	SandtrackScreenshot = "rbxassetid://92416856454068",
	TuxIcon = "rbxassetid://106784086588016",
	StatMass = "rbxassetid://83202121137921",
	StatSpeed = "rbxassetid://131800057210071",
	StatAccel = "rbxassetid://75003417981493",
	StatNitro = "rbxassetid://90535008544816",
	RandomKart = "rbxassetid://139486669216604",
	-- Main menu bottom bar, Help tabs and the tutorial instructor
	-- (data/gui/icons/{addons,gp_copy,tutorial,gift,banana,bomb_icon,mode_ghost,options_general,slipstream_icon,
	-- networking_icon}.png; main_menu.stkgui:L56-L63, help/help1-7.stkgui)
	Addons = "rbxassetid://111045086294178",
	-- The main menu's square Add-Ons tile (main_menu.stkgui:L18) and the boot loading clock (engine.cpp
	-- renderLoading): data/gui/icons/{menu_addons,menu_addons_focus,loading}.png
	MenuAddons = "rbxassetid://104394139591836",
	MenuAddonsFocus = "rbxassetid://102876643766154",
	Loading = "rbxassetid://88965588867738",
	-- Highscores screen "Lap Trial" tab (data/gui/icons/mode_laptrial.png)
	ModeLapTrial = "rbxassetid://94920628222711",
	Achievements = "rbxassetid://74840469031347",
	Tutorial = "rbxassetid://111907691079195",
	GiftBox = "rbxassetid://134101764700168",
	Banana = "rbxassetid://97883857032435",
	BombIcon = "rbxassetid://94156483270807",
	ModeGhost = "rbxassetid://75843165936452",
	OptionsGeneral = "rbxassetid://83068941569998",
	Slipstream = "rbxassetid://71576924841882",
	Networking = "rbxassetid://111405195783103",
	-- data/gui/icons/android/drift.png (CC-BY-SA 4.0), the same upload TouchControls uses (help1.stkgui)
	SkidDrift = "rbxassetid://130967942117194",
	-- Classic skin assets (data/skins/classic/stkskin.xml, common/)
	SkinBackground = "rbxassetid://84866299725968",
	SkinBottomBar = "rbxassetid://124443261362862",
	SkinGlassSection = "rbxassetid://117168955968235",
	SkinGlassRSection = "rbxassetid://81959774570466",
	SkinGlassButton = "rbxassetid://70617283103205",
	SkinGlassButtonFocused = "rbxassetid://79565143195005",
	SkinGlassTabVert = "rbxassetid://74882422845315",
	SkinGlassTabVertFocus = "rbxassetid://138839672976302",
	SkinGlassCheckbox = "rbxassetid://134322600301249",
	SkinGlassCheckboxChecked = "rbxassetid://75889787303494",
	SkinGlassSpinner = "rbxassetid://136014332954048",
	SkinGlassSpinnerFocus = "rbxassetid://137812189671913",
	SkinGlassSpinnerHalo = "rbxassetid://106200183265406",
	SkinGlassGaugeFill = "rbxassetid://90411775199223",
	SkinGlassIconFocusHalo = "rbxassetid://75723856105060",
}

return MenuIcons
