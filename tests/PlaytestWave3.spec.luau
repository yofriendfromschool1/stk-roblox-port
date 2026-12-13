--!strict
-- tests/PlaytestWave3.spec.luau
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Regressions of the Wave 3 playtest: add-on maps in the online vote, the pickup respawn marker, the sand-playground
-- lap line reach, fan's updrafts, tall add-on kart ride height and water-surface appearance. (Look-back animation:
-- KartAnimMath.spec.)

local AddonCatalog = require("../src/shared/addons/AddonCatalog")
local AddonRegistry = require("../src/shared/addons/AddonRegistry")
local AddonVisualPlan = require("../src/shared/addons/AddonVisualPlan")
local CheckManager = require("../src/shared/race/CheckManager")
local ItemWorld = require("../src/shared/items/ItemWorld")
local KartSolver = require("../src/shared/sim/KartSolver")
local KartTuning = require("../src/shared/KartTuning")
local LobbyState = require("../src/shared/net/LobbyState")
local OnlineTrackCells = require("../src/shared/menu/OnlineTrackCells")
local PickupHologramMath = require("../src/shared/items/PickupHologramMath")
local SoccerBall = require("../src/shared/sim/SoccerBall")
local TrackObjectWorld = require("../src/shared/sim/TrackObjectWorld")

local function check(cond: any, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local DT = 1 / 120

local function entry(id: string, kind: string): any
	return { id = id, type = kind, name = "Name " .. id, designer = "", modelAssetId = "1", iconAssetId = "42" }
end

local CATALOG = assert(AddonCatalog.normalize({
	addons = {
		entry("addon_w3_track", "track"),
		entry("addon_w3_arena", "arena"),
		entry("addon_w3_soccer", "soccer"),
		entry("addon_w3_kart", "kart"),
	},
}))

local function candidates(raceType: string): { string }
	local lobby = LobbyState.create({ raceType = raceType })
	LobbyState.addPlayer(lobby, 1, "Host")
	local ok = LobbyState.beginVoting(lobby, 1, 0.0)
	check(ok, "voting did not start")
	return lobby.voting.candidates
end

-- No ground anywhere: only gravity and the updraft act.
local EMPTY_QUERY: KartSolver.WorldQuery = {
	raycast = function()
		return nil
	end,
}

local function fanQuery(): KartSolver.WorldQuery
	local objects = TrackObjectWorld.create({
		{
			id = "Air",
			kind = "mover",
			shape = "box",
			pos = { 0, -0.5, 0 },
			half = { 45, 0.1, 9.375 },
			center = { 0, -3, 0 },
			hpr = { 0, 0, 0 },
		},
		{
			id = "updraft_1",
			kind = "visual",
			updraft = true,
			replaces = "Air",
			shape = "box",
			pos = { 36.3, -0.75, 0 },
			half = { 8.7, 2.75, 9.375 },
			center = { 0, 0, 0 },
			hpr = { 0, 0, 0 },
			accel = 24,
			riseSpeed = 5,
		},
	} :: any)
	check(#objects.bodies == 1 and #objects.updrafts == 1, "an updraft is air, not a body")
	check(#objects.collidable == 0, "the bouncing box it replaces is switched off")
	return TrackObjectWorld.wrapQuery(EMPTY_QUERY, function()
		return objects
	end)
end

local function puck(x: number): SoccerBall.Ball
	local ball = SoccerBall.create({
		id = "Puck",
		shape = "cylinderY",
		mass = 20,
		friction = 0.5,
		restitution = 0.6,
		linearDamping = 0.0,
		angularDamping = 0.9,
		linearFactor = { x = 1, y = 1, z = 1 },
		angularFactor = { x = 0, y = 1, z = 0 },
		pos = { x = x, y = -2.6, z = 0 },
		halfExtents = { x = 0.894, y = 0.359, z = 0.896 },
	})
	SoccerBall.setEnabled(ball, true) -- SoccerWorld enables it at GO
	return ball
end

local tests = {}

table.insert(tests, {
	name = "online vote: every catalog track, arena and soccer field is offered for its mode, karts never",
	fn = function()
		local maps = AddonCatalog.trackEntries(CATALOG)
		check(#maps == 3, "tracks, arenas and soccer fields only")
		for _, map in maps do
			AddonRegistry.registerTrack(map, 3)
		end
		local ok, err = pcall(function()
			local race, soccer, battle = candidates("NORMAL_RACE"), candidates("SOCCER"), candidates("FREE_FOR_ALL")
			check(table.find(race, "addon_w3_track") ~= nil, "add-on race track missing")
			check(table.find(race, "addon_w3_soccer") == nil, "soccer field offered in a race")
			check(table.find(soccer, "addon_w3_soccer") ~= nil, "add-on soccer field missing")
			check(table.find(battle, "addon_w3_arena") ~= nil, "add-on arena missing")
		end)
		for _, map in maps do
			AddonRegistry.unregister(map.id)
		end
		check(ok, tostring(err))
	end,
})

table.insert(tests, {
	name = "online vote: an add-on candidate this client has not installed shows its catalog name and thumbnail",
	fn = function()
		local cells = OnlineTrackCells.build(
			{ "sandtrack", "addon_w3_soccer", "addon_unknown", "random" },
			{ { id = "sandtrack", name = "Shifting Sands", screenshotId = "rbxassetid://1" } },
			CATALOG,
			"random",
			"rbxassetid://2"
		)
		check(#cells == 3, "an id neither side knows is left out")
		check(cells[2].name == "Name addon_w3_soccer" and cells[2].image == "rbxassetid://42", "catalog data")
		check(cells[3].name == "Random Track", "random stays last")
	end,
})

table.insert(tests, {
	name = "pickup marker: appears on collection, grows while the timer runs, gone the tick the item returns",
	fn = function()
		for _, itemType in { "item", "small-nitro", "big-nitro" } do
			local world = ItemWorld.createEmpty("NORMAL_RACE")
			local added = assert(ItemWorld.addTrackItem(world, 1, itemType :: any, { x = 0, y = 0, z = 0 }))
			local total = ItemWorld.returnTicks(added.itemType, world.isBattle)
			local function pose()
				return PickupHologramMath.pose(added.ticksTillReturn, total, 0)
			end
			check(pose() == nil, "no marker on an item that is there")
			check(#ItemWorld.checkHits(world, { x = 0, y = 0, z = 0 }, 1) == 1, "collected")
			local first = assert(pose(), "marker after collection")
			for _ = 1, total - 1 do
				ItemWorld.tick(world)
			end
			check(assert(pose(), "still away").diameterM > first.diameterM, "grows towards the return")
			ItemWorld.tick(world)
			check(pose() == nil, "marker goes when the item returns")
		end
		check(PickupHologramMath.kindFor("bubblegum") == nil, "a dropped gum never respawns: no marker")
	end,
})

table.insert(tests, {
	name = "sand-playground: a kart 12 m over the lap line counts with overHeight, not with STK's 4 m",
	fn = function()
		local line: any = {
			id = 0,
			kind = "lap",
			otherIds = { 1 },
			sameGroup = { 0 },
			p1 = { x = 0, y = 26, z = 0 },
			p2 = { x = 25, y = 26, z = 0 },
		}
		local function crosses(x: number, y: number): boolean
			return CheckManager.crossesCheckLine(x, y, -1, x, y, 1, line)
		end
		check(crosses(10, 27) and not crosses(10, 38), "STK reach")
		line.overHeight = 20
		check(crosses(10, 38), "airborne pass counts")
		check(not crosses(10, 47) and not crosses(30, 27), "still bounded above and at the ends")
	end,
})

table.insert(tests, {
	name = "fan: the updraft lifts the puck out of the pit, keeps its horizontal speed, and lets it fall again",
	fn = function()
		local query = fanQuery()
		local ball = puck(30)
		ball.linVel.x = 3
		local highest = ball.pos.y
		for _ = 1, 180 do
			SoccerBall.step(ball, query, DT)
			highest = math.max(highest, ball.pos.y)
		end
		check(highest > 1.5, "lifted above the pitch")
		check(math.abs(ball.linVel.x - 3) < 1e-6, "horizontal momentum kept")
		for _ = 1, 600 do
			SoccerBall.step(ball, query, DT)
		end
		check(ball.pos.x > 45.1 and ball.linVel.y < -1, "past the fan gravity takes over")
		local outside = puck(0)
		SoccerBall.step(outside, query, DT)
		check(outside.linVel.y < 0, "no lift over the middle of the pitch")
	end,
})

table.insert(tests, {
	name = "fan: a kart in the airflow is pushed up through the same solver step the client predicts",
	fn = function()
		local profile = KartTuning.buildProfile("medium", "best")
		local input = { accel = 0, brake = false, steer = 0, drift = false }
		local function fall(query: KartSolver.WorldQuery): KartSolver.KartState
			local state = KartSolver.createState(profile, { x = 36, y = -2, z = 0 }, 0)
			state.linVel.z = 6
			for _ = 1, 60 do
				KartSolver.step(state, input, query, DT)
			end
			return state
		end
		local plain, lifted = fall(EMPTY_QUERY), fall(fanQuery())
		check(plain.linVel.y < -3, "falls without the fan")
		check(lifted.linVel.y > 3 and lifted.pos.y > -2, "rises in the fan")
		check(math.abs(lifted.linVel.z - plain.linVel.z) < 1e-6, "forward momentum untouched")
	end,
})

table.insert(tests, {
	name = "tall add-on kart: the wheels attach at the kart origin, not above it",
	fn = function()
		local dims =
			assert(AddonRegistry.dimsFromKartData({ dims = { width = 0.712, height = 1.102, length = 1.188 } }))
		check(math.abs(dims.cogShiftY - 0.3564) < 1e-4, "kart_properties.cpp:L363-L373")
		local profile = KartTuning.buildProfile("heavy", "best", dims, "addon_bea_1")
		check(math.abs(profile.wheelHardpoints[1].y) < 1e-9, "hardpoint at the origin like every official kart")
		local short = assert(AddonRegistry.dimsFromKartData({ dims = { width = 1, height = 0.6, length = 1.4 } }))
		check(math.abs(short.cogShiftY - 0.3) < 1e-9, "unchanged for a low kart")
	end,
})

table.insert(tests, {
	name = "water surface placeholders make the hydrated mesh clear",
	fn = function()
		local resolver = { cache = {} } :: any
		check(AddonVisualPlan.build({ SurfaceTransparency = 0.6 }, resolver).transparency == 0.6, "water")
		check(AddonVisualPlan.build({ AlphaMode = 1 }, resolver).transparency == nil, "other meshes untouched")
	end,
})

return tests
