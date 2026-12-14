--!strict
-- src/server/trackdata/TrackCollisionRegistry.lua
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Lazy loaders for the generated `<Id>CollisionData` modules (tools/stk2rbx). These live under
-- ServerScriptService only, so the megabytes of chunk vertices never replicate to clients, and a
-- module is only required when its track is loaded.

export type CollisionChunk = {
	material: string,
	materialStem: string,
	center: { number },
	verts: { number },
	tris: { number },
}

local loaders: { [string]: () -> { CollisionChunk } } = {
	sandtrack = function()
		return require("./SandtrackCollisionData")
	end,
	zengarden = function()
		return require("./ZengardenCollisionData")
	end,
	abyss = function()
		return require("./AbyssCollisionData")
	end,
	lighthouse = function()
		return require("./LighthouseCollisionData")
	end,
	snowmountain = function()
		return require("./SnowmountainCollisionData")
	end,
	xr591 = function()
		return require("./Xr591CollisionData")
	end,
	scotland = function()
		return require("./ScotlandCollisionData")
	end,
	ravenbridge_mansion = function()
		return require("./RavenbridgeMansionCollisionData")
	end,
	snowtuxpeak = function()
		return require("./SnowtuxpeakCollisionData")
	end,
	olivermath = function()
		-- Its chunks also carry `modeCond` (race-mode-gated objects), a superset of CollisionChunk.
		return require("./OlivermathCollisionData") :: any
	end,
	mines = function()
		return require("./MinesCollisionData")
	end,
	fortmagma = function()
		return require("./FortmagmaCollisionData")
	end,
	minigolf = function()
		return require("./MinigolfCollisionData")
	end,
	stk_enterprise = function()
		return require("./StkEnterpriseCollisionData")
	end,
	volcano_island = function()
		return require("./VolcanoIslandCollisionData")
	end,
	black_forest = function()
		return require("./BlackForestCollisionData")
	end,
	hacienda = function()
		return require("./HaciendaCollisionData")
	end,
	cornfield_crossing = function()
		return require("./CornfieldCrossingCollisionData")
	end,
	gran_paradiso_island = function()
		return require("./GranParadisoIslandCollisionData")
	end,
	candela_city = function()
		return require("./CandelaCityCollisionData")
	end,
	cocoa_temple = function()
		return require("./CocoaTempleCollisionData")
	end,
	icy_soccer_field = function()
		return require("./IcySoccerFieldCollisionData")
	end,
	alien_signal = function()
		-- Its chunks also carry `modeCond` (race-mode-gated objects), a superset of CollisionChunk.
		return require("./AlienSignalCollisionData") :: any
	end,
	ancient_colosseum_labyrinth = function()
		-- Its chunks also carry `modeCond` (race-mode-gated objects), a superset of CollisionChunk.
		return require("./AncientColosseumLabyrinthCollisionData") :: any
	end,
	arena_candela_city = function()
		-- Its chunks also carry `modeCond` (race-mode-gated objects), a superset of CollisionChunk.
		return require("./ArenaCandelaCityCollisionData") :: any
	end,
	battleisland = function()
		return require("./BattleislandCollisionData")
	end,
	cave = function()
		return require("./CaveCollisionData")
	end,
	lasdunasarena = function()
		-- Its chunks also carry `modeCond` (race-mode-gated objects), a superset of CollisionChunk.
		return require("./LasdunasarenaCollisionData") :: any
	end,
	pumpkin_park = function()
		return require("./PumpkinParkCollisionData") :: any
	end,
	stadium = function()
		return require("./StadiumCollisionData") :: any
	end,
	temple = function()
		return require("./TempleCollisionData") :: any
	end,
	hole_drop = function()
		return require("./HoleDropCollisionData") :: any
	end,
	lasdunassoccer = function()
		return require("./LasdunassoccerCollisionData") :: any
	end,
	oasis = function()
		return require("./OasisCollisionData") :: any
	end,
	soccer_field = function()
		return require("./SoccerFieldCollisionData") :: any
	end,
	xr_soccer = function()
		return require("./XrSoccerCollisionData") :: any
	end,
	tutorial = function()
		return require("./TutorialCollisionData") :: any
	end,
}

local TrackCollisionRegistry = {}

function TrackCollisionRegistry.has(trackId: string): boolean
	return loaders[trackId] ~= nil
end

function TrackCollisionRegistry.trackIds(): { string }
	local ids: { string } = {}
	for id in loaders do
		table.insert(ids, id)
	end
	table.sort(ids)
	return ids
end

-- Add-on tracks hand over the collision chunks parsed from their Model's `Collision` folder (src/server/AddonService.lua).
local dynamicChunks: { [string]: { CollisionChunk } } = {}

function TrackCollisionRegistry.registerDynamic(trackId: string, chunks: { CollisionChunk }): boolean
	if loaders[trackId] ~= nil then
		return false
	end
	dynamicChunks[trackId] = chunks
	return true
end

function TrackCollisionRegistry.unregisterDynamic(trackId: string)
	dynamicChunks[trackId] = nil
end

function TrackCollisionRegistry.load(trackId: string): { CollisionChunk }?
	local dynamic = dynamicChunks[trackId]
	if dynamic ~= nil then
		return dynamic
	end
	local loader = loaders[trackId]
	if loader == nil then
		return nil
	end
	return loader()
end

return table.freeze(TrackCollisionRegistry)
