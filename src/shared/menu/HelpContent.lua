--!strict
-- src/shared/menu/HelpContent.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ported from data/gui/screens/help/help{1,2,3,4,6,7}.stkgui (STK 1.5 rev 18627). Story Mode (help5) is left out:
-- OpenKart has no story mode. Text describes what OpenKart does where it differs (docs/divergences.md "Help screen").

local ItemTuning = require("../ItemTuning")

export type Row = {
	title: string,
	text: string,
	iconKey: string?, -- MenuIcons / SkinIconResolver.getMenuIcon key
	powerupId: number?, -- or a powerup icon (SkinIconResolver.getPowerupIcon)
}

export type Tab = {
	id: string,
	label: string,
	iconKey: string,
	intro: string?,
	rows: { Row },
	footer: string?,
}

local HelpContent = {}

HelpContent.TITLE = "OpenKart Help"
HelpContent.TUTORIAL_BUTTON = "Start the tutorial"

HelpContent.TABS = {
	{
		id = "general",
		label = "General",
		iconKey = "OptionsGeneral",
		rows = {
			{
				title = "Blue Gift Boxes",
				iconKey = "GiftBox",
				text = "Collect blue gift boxes, they will give you powerups.",
			},
			{ title = "Avoid Bananas", iconKey = "Banana", text = "Avoid bananas!" },
			{
				title = "Nitro Boost & Gauge",
				iconKey = "StatNitro",
				text = "Collecting nitro allows you to get speed boosts whenever you wish by pressing the nitro key or button. Your current level of nitro is shown in the gauge at the bottom-right of the race screen.",
			},
			{
				title = "Unlockables / Badges",
				iconKey = "Lock",
				text = "Every kart and track is open. Achievements and cups are earned by playing: see the Achievements screen on the main menu.",
			},
			{
				title = "Skidding & Drift Boosts",
				iconKey = "SkidDrift",
				text = "Skid by holding the drift key or button. Short skids help to take sharp turns; longer skids also give you a boost when you let go. You can't stop turning while skidding, so orient your kart carefully before!",
			},
			{
				title = "Startup Boost on 'Set!'",
				iconKey = "StatSpeed",
				text = "You can get a startup boost by pressing the accelerate button at 'Set!', before the race's start.",
			},
		},
		footer = "* Current key bindings can be seen/changed in the Options menu",
	},
	{
		id = "modes",
		label = "Game Modes",
		iconKey = "ModeFTL",
		intro = "OpenKart features several game modes:",
		rows = {
			{
				title = "Regular Race",
				iconKey = "ModeNormal",
				text = "All blows allowed, so collect powerups and use them smartly!",
			},
			{
				title = "Time Trial",
				iconKey = "ModeTimeTrial",
				text = "Contains no powerups, so only your driving skills matter!",
			},
			{
				title = "Follow the Leader",
				iconKey = "ModeFTL",
				text = "Run for second place, as the last kart will be disqualified every time the counter hits zero. Beware: going in front of the leader will get you eliminated too!",
			},
			{
				title = "3 Strikes Battle / Free-For-All",
				iconKey = "Mode3Strikes",
				text = "In 3 Strikes Battle, hit others with weapons until they lose all their lives. In Free-For-All, whoever hits others the most wins within a hit or time limit. In Capture The Flag, bring the other team's flag to your base while yours is still there.",
			},
			{
				title = "Soccer",
				iconKey = "ModeSoccer",
				text = "Use your kart to push the ball into the goal.",
			},
			{ title = "Egg Hunt", iconKey = "ModeEaster", text = "Explore tracks to find all hidden eggs." },
			{
				title = "Ghost Replay",
				iconKey = "ModeGhost",
				text = "Race against ghost replays in time trial, and record your own!",
			},
			{
				title = "Grand Prix",
				iconKey = "ModeGP",
				text = "Play many races in a row. The better you rank, the more points you get; the player with the most points wins the cup.",
			},
		},
	},
	{
		id = "powerups",
		label = "Powerups",
		iconKey = "GiftBox",
		intro = "To help you win, there are some powerups you can collect:",
		rows = {
			{
				title = "BubbleGum",
				powerupId = ItemTuning.POWERUP_BUBBLEGUM,
				text = "Protect yourself with a shield, or use while looking back to leave a sticky pink puddle behind you.",
			},
			{
				title = "Zipper",
				powerupId = ItemTuning.POWERUP_ZIPPER,
				text = "Will give you a strong speed boost. But beware of not losing control of your kart!",
			},
			{
				title = "Cake",
				powerupId = ItemTuning.POWERUP_CAKE,
				text = "Thrown at the closest rival, best on short ranges and long straights. It also affects other karts close to the explosion.",
			},
			{
				title = "Plunger",
				powerupId = ItemTuning.POWERUP_PLUNGER,
				text = "Throw straight to pull an opponent back, or throw while looking back to make one lose sight.",
			},
			{
				title = "Bowling Ball",
				powerupId = ItemTuning.POWERUP_BOWLING,
				text = "Goes straight until it strikes, it can bounce off walls. If you are looking back, it will be thrown backwards.",
			},
			{
				title = "Parachute",
				powerupId = ItemTuning.POWERUP_PARACHUTE,
				text = "Slows down all karts in a better position.",
			},
			{
				title = "Swapper",
				powerupId = ItemTuning.POWERUP_SWITCH,
				text = "Gift boxes are transformed into bananas, nitro cans into bubblegums, and vice versa for a short time.",
			},
			{
				title = "Basket Ball",
				powerupId = ItemTuning.POWERUP_RUBBERBALL,
				text = "Bounces after the leader, and might squash and slow down karts on the way.",
			},
			{
				title = "Swatter",
				powerupId = ItemTuning.POWERUP_SWATTER,
				text = "Will squash karts close by, slowing them down. Can also be used to remove parachutes and bombs.",
			},
		},
	},
	{
		id = "bananas",
		label = "Bananas",
		iconKey = "Banana",
		intro = "Hitting a banana can result in one of the following being attached to the kart:",
		rows = {
			{ title = "Anchor", powerupId = ItemTuning.POWERUP_ANVIL, text = "Slows down the kart suddenly." },
			{
				title = "Parachute",
				powerupId = ItemTuning.POWERUP_PARACHUTE,
				text = "Slows down the kart, more progressively than the anchor. The faster you go, the stronger it slows you down.",
			},
			{
				title = "Bomb",
				iconKey = "BombIcon",
				text = "Detonates after some amount of time, throwing the kart up in the air. Bump into another kart to transfer the bomb to it.",
			},
		},
	},
	{
		id = "classes",
		label = "Kart classes",
		iconKey = "StatMass",
		intro = "Not all karts drive the same! They belong to classes with several differences:",
		rows = {
			{
				title = "Mass (kg)",
				iconKey = "StatMass",
				text = "There are three classes of karts, depending on their mass: light, medium and heavy. Heavier karts are less affected by parachutes and are more resistant to explosions.",
			},
			{
				title = "Acceleration",
				iconKey = "StatAccel",
				text = "Especially useful at start, after an accident, or in tracks with a lot of sharp curves. The lighter the kart, the faster it accelerates, especially at low speeds.",
			},
			{
				title = "Max speed",
				iconKey = "StatSpeed",
				text = "The higher it is, the faster the kart can go. Especially useful in tracks with straight lines and gentle curves. Heavier karts have a higher top speed.",
			},
			{
				title = "Nitro efficiency",
				iconKey = "StatNitro",
				text = "The higher it is, the more speed you get from a can of nitro. A lighter kart will have higher nitro efficiency.",
			},
			{
				title = "Slipstream drafting",
				iconKey = "Slipstream",
				text = "If you follow closely another kart for a few seconds, you'll get a slipstream speed bonus when you overtake it. The lighter your kart, the easier it is.",
			},
		},
	},
	{
		id = "multiplayer",
		label = "Multiplayer",
		iconKey = "OptionsInput",
		rows = {
			{
				title = "Online Lobbies",
				iconKey = "Networking",
				text = "Select Online on the main menu, then create your own server with custom options or join one from the server list. Some servers run ranked races.",
			},
			{
				title = "Lobby Host Crown",
				iconKey = "Crown",
				text = "The host of a server, marked with the crown, decides when the race starts. Everyone then chooses a kart and votes for the track.",
			},
			{
				title = "Add-On Tracks & Karts",
				iconKey = "Addons",
				text = "Install add-ons from the Add-Ons screen; installed karts appear in kart select. An add-on track can be voted for in a lobby: the server streams it to every player.",
			},
			{
				title = "Controls / Split-View",
				iconKey = "OptionsInput",
				text = "Local 2P lets two players share one device: player 1 on the keyboard or a gamepad, player 2 on a gamepad. Both share one camera view; there is no split screen.",
			},
		},
	},
} :: { Tab }

return table.freeze(HelpContent)
