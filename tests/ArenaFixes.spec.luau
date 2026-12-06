--!strict
-- tests/ArenaFixes.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Regression tests for the 4 Battle & Soccer playtesting fixes:
--   1. Responsive centered Singleplayer mode grid layout (9 modes, zero horizontal clipping)
--   2. Centralized ArenaHudState teardown on Menu / Lobby exit (no lingering scoreboards/timers/lists)
--   3. Solid 120 Hz kart-vs-puck collision (zero overlap/clipping at 20 m/s, puck launched ahead)
--   4. Forward bowling ball -> puck/ball impulse across +Z, -Z, +X, -X, diagonal, and glancing hits

local ArenaHudState = require("../src/shared/hud/ArenaHudState")
local BallWorld = require("./support/BallWorld")
local ContactWorld = require("./support/ContactWorld")
local FixedStep = require("../src/shared/sim/FixedStep")
local Flyable = require("../src/shared/sim/Flyable")
local ItemTuning = require("../src/shared/ItemTuning")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local ResponsiveMath = require("../src/shared/ui/ResponsiveMath")
local SoccerBall = require("../src/shared/sim/SoccerBall")

export type TestCase = {
	name: string,
	fn: () -> (),
}

local function check(cond: any, msg: string?)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

local DT = FixedStep.FIXED_DT
local WORLD = BallWorld.pitch(60, 90, 8)

local function puckSpec(x: number, y: number, z: number): SoccerBall.Spec
	return {
		id = "Puck",
		shape = "cylinderY",
		mass = 20,
		friction = 0.5,
		restitution = 0.6,
		linearDamping = 0.0,
		angularDamping = 0.9,
		linearFactor = { x = 1, y = 1, z = 1 },
		angularFactor = { x = 0, y = 1, z = 0 },
		pos = { x = x, y = y, z = z },
		halfExtents = { x = 0.893745, y = 0.359111, z = 0.893745 },
	}
end

local function makeWidgetStub()
	return {
		gui = { Enabled = false },
		bar = { Visible = false },
		redBox = { Visible = false },
		blueBox = { Visible = false },
		list = { Visible = false },
		clockLabel = { Visible = false, Text = "" },
		infoLabel = { Visible = false, Text = "" },
		banner = { Visible = false, Text = "" },
		redLabel = { Text = "" },
		blueLabel = { Text = "" },
		listLabel = { Text = "" },
		clockCentered = false,
		setClockLayout = nil :: any,
		setBannerColor = nil :: any,
	}
end

local tests: { TestCase } = {
	{
		name = "kart at 20 m/s into stationary puck: zero overlap on every tick and puck launches ahead",
		fn = function()
			local puck = SoccerBall.create(puckSpec(0, 0.359, 6.0))
			SoccerBall.setEnabled(puck, true)
			local kart = ContactWorld.makeKart(0, 0.0, 0, 20.0) -- facing +Z
			kart.pos.y = 0.3
			kart.linVel = { x = 0, y = 0, z = 20.0 }
			local kartHalfLen = 0.5 * kart.profile.length
			local minAllowed = kartHalfLen + puck.radius - 0.05

			local touched = false
			for _ = 1, 60 do
				kart.prevPos = { x = kart.pos.x, y = kart.pos.y, z = kart.pos.z }
				kart.pos.z += kart.linVel.z * DT
				SoccerBall.step(puck, WORLD, DT)
				if SoccerBall.collideKart(puck, 1, kart, WORLD) then
					touched = true
				end
				local dist = math.abs(puck.pos.z - kart.pos.z)
				check(
					dist >= minAllowed,
					string.format("kart clipped into puck: dist=%.4f < minAllowed=%.4f", dist, minAllowed)
				)
			end
			check(touched, "kart must collide with the puck")
			check(
				puck.linVel.z > kart.linVel.z,
				string.format("puckVel.z (%.3f) must exceed kartVel.z (%.3f)", puck.linVel.z, kart.linVel.z)
			)
		end,
	},
	{
		name = "bowling ball fired along +Z, -Z, +X, -X, diagonal, and glancing always launches puck forward",
		fn = function()
			local profile = KartTuning.buildProfile("medium", "best")
			local shooter = KartSolver.createState(profile, { x = 0, y = 0.3, z = -30 }, 0)
			local owner = KartSolver.makeFlyableProxy(1, shooter, 1, "best")

			local cases = {
				{ name = "+Z", dir = { x = 0, y = 0, z = 1 }, offset = { x = 0, y = 0, z = -5 } },
				{ name = "-Z", dir = { x = 0, y = 0, z = -1 }, offset = { x = 0, y = 0, z = 5 } },
				{ name = "+X", dir = { x = 1, y = 0, z = 0 }, offset = { x = -5, y = 0, z = 0 } },
				{ name = "-X", dir = { x = -1, y = 0, z = 0 }, offset = { x = 5, y = 0, z = 0 } },
				{
					name = "diagonal",
					dir = { x = math.sqrt(0.5), y = 0, z = -math.sqrt(0.5) },
					offset = { x = -4, y = 0, z = 4 },
				},
				{ name = "glancing", dir = { x = 0, y = 0, z = -1 }, offset = { x = 0.75, y = 0, z = 5 } },
			}

			for _, c in cases do
				local puck = SoccerBall.create(puckSpec(0, 0.359, 0))
				SoccerBall.setEnabled(puck, true)
				local world = Flyable.createWorld()
				local bowl = Flyable.spawnBowling(world, owner, false)
				bowl.pos = { x = c.offset.x, y = ItemTuning.bowling.RADIUS, z = c.offset.z }
				bowl.vel = { x = c.dir.x * 40, y = 0, z = c.dir.z * 40 }
				local bVel = { x = bowl.vel.x, y = bowl.vel.y, z = bowl.vel.z }

				local obj: Flyable.ObjectProxy = {
					pos = puck.pos,
					prevPos = puck.prevPos,
					radius = puck.radius,
					halfHeight = puck.halfHeight,
					isSphere = puck.isSphere,
					onHit = function() end,
					onExplosion = function(centre, directHit, impactVel)
						SoccerBall.handleExplosion(puck, centre, directHit, impactVel)
					end,
				}
				for t = 1, 40 do
					SoccerBall.step(puck, WORLD, DT)
					Flyable.step(world, { owner }, WORLD, DT, nil, t, { obj })
					if #world.entries == 0 then
						break
					end
				end
				check(#world.entries == 0, c.name .. ": bowling ball must hit the puck")
				local dot = puck.linVel.x * bVel.x + puck.linVel.z * bVel.z
				local spd = math.sqrt(puck.linVel.x * puck.linVel.x + puck.linVel.z * puck.linVel.z)
				check(dot > 0, string.format("%s: puck knocked backwards (dot=%.3f)", c.name, dot))
				check(spd > 10, string.format("%s: puck speed too low (%.3f m/s)", c.name, spd))
			end
		end,
	},
	{
		name = "ArenaHudState hides and clears all Battle & Soccer HUD widgets on Menu and Lobby return",
		fn = function()
			local hudState = ArenaHudState.createState()
			local widgets = makeWidgetStub()
			widgets.setClockLayout = function(centered: boolean)
				widgets.clockCentered = centered
			end

			-- 1) Active Free For All match shows timer + top-left SCORE list + centered clock
			local ffaSnap = {
				sentAt = 10,
				arena = {
					kind = "FREE_FOR_ALL",
					clock = 150,
					timed = true,
					running = true,
					over = false,
					hitLimit = 20,
					values = { ["1"] = 3, ["2"] = 1 },
					names = { ["1"] = "Player1", ["2"] = "Tux" },
				},
			}
			local ffaView = ArenaHudState.compute("RACING", ffaSnap, "1", 10, 10, hudState)
			ArenaHudState.applyToWidgets(widgets, ffaView)
			check(widgets.gui.Enabled == true and widgets.bar.Visible == true and widgets.list.Visible == true)
			check(widgets.clockCentered == true and string.find(widgets.listLabel.Text, "SCORE") ~= nil)

			-- Return to MENU: every Battle HUD element must be hidden & cleared
			local menuView = ArenaHudState.compute("MENU", ffaSnap, "1", 12, 12, hudState)
			ArenaHudState.applyToWidgets(widgets, menuView)
			check(widgets.gui.Enabled == false, "ArenaHud disabled on MENU")
			check(widgets.bar.Visible == false and widgets.list.Visible == false and widgets.infoLabel.Visible == false)
			check(widgets.clockLabel.Visible == false and widgets.banner.Visible == false)
			check(widgets.listLabel.Text == "" and widgets.clockLabel.Text == "")

			-- 2) Active Soccer match shows Red | Time | Blue and resets FFA clock layout
			local soccerSnap = {
				sentAt = 20,
				arena = {
					kind = "SOCCER",
					clock = 42,
					timed = false,
					running = true,
					over = false,
					goalTarget = 3,
					redScore = 2,
					blueScore = 1,
				},
			}
			local soccerView = ArenaHudState.compute("RACING", soccerSnap, "1", 20, 20, hudState)
			ArenaHudState.applyToWidgets(widgets, soccerView)
			check(widgets.gui.Enabled == true and widgets.redBox.Visible == true and widgets.blueBox.Visible == true)
			check(widgets.clockCentered == false, "Soccer restores clock between Red and Blue boxes")
			check(widgets.redLabel.Text == "2" and widgets.blueLabel.Text == "1")

			-- Return to LOBBY (or MENU): Soccer scoreboard & timer must be completely hidden
			local lobbyView = ArenaHudState.compute("LOBBY", soccerSnap, "1", 21, 21, hudState)
			ArenaHudState.applyToWidgets(widgets, lobbyView)
			check(widgets.gui.Enabled == false, "ArenaHud disabled on LOBBY")
			check(widgets.bar.Visible == false and widgets.redBox.Visible == false and widgets.blueBox.Visible == false)
			check(widgets.clockLabel.Visible == false and widgets.infoLabel.Visible == false)
		end,
	},
	{
		name = "ResponsiveMath.computeModeGridLayout fits all 9 modes with zero horizontal clipping across viewports",
		fn = function()
			local viewports = {
				{ w = 1800, h = 500 }, -- 1080p GameModeBox
				{ w = 1180, h = 340 }, -- 720p GameModeBox
				{ w = 960, h = 320 }, -- iPad landscape
				{ w = 720, h = 420 }, -- Tablet portrait
				{ w = 340, h = 220 }, -- Tiny phone
			}
			for _, vp in viewports do
				local layout = ResponsiveMath.computeModeGridLayout(vp.w, vp.h, 9)
				local innerW = math.max(120, vp.w - 24)
				local totalW = layout.cols * layout.cellW + (layout.cols - 1) * layout.padX
				check(
					totalW <= innerW,
					string.format("horizontal overflow at %dx%d: %d > %d", vp.w, vp.h, totalW, innerW)
				)
				check(layout.cols * layout.rows >= 9, "all 9 mode cards placed")
			end
		end,
	},
}

return tests
